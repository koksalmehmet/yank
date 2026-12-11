// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Removing a device always changes the account key and the recovery key: the removing device makes the next key
//! and a new recovery key, seals the whole new chain to every remaining device that can take it and to the new
//! recovery key, and sends everything in one request. The old recovery key stops working when the server takes it.

use super::{SyncError, SyncSession, decode_fixed_b64};
use crate::sync::client::SyncApiError;
use crate::sync::crypto::{
    AccountKeys, CryptoError, DeviceWrapKeys, KEY_CHAIN_MAX_KEYS, KEY_SIZE, SEED_SIZE,
    chain_after, chain_data_keys, constant_time_equals, derive_account_keys, device_mac, device_wrap_keys,
    encode_recovery_key, random_bytes, recovery_keys, recovery_mac, seal_key_wrap, seal_recovery_blob,
};
use crate::sync::models::{RecoveryBody, RotateBody, RotateSender, RotateWrap, ServerDevice, ServerDeviceList};
use crate::sync::secret_store::{self, SecretStoreError};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};

/// The code of the 409 that a server answers when an account already has recovery data.
const RECOVERY_EXISTS_CODE: &str = "exists";
/// The code of the 409 that a server answers when a recovery key was sealed to a chain of another epoch.
const EPOCH_MISMATCH_CODE: &str = "epoch-mismatch";
const ROTATION_UNSUPPORTED: &str = "This server cannot change the account key.";
const DEVICE_NOT_LISTED: &str = "That device is no longer on the account.";
const OWN_WRAP_UNREGISTERED: &str = "This device has not registered its key yet. Wait for sync to finish, then try again.";
const CANNOT_KEEP_RECOVERY: &str = "The new recovery key could not be saved on this device, so nothing was changed.";
const RECOVERY_NOT_SAVED: &str = "Save your recovery key first.";
/// The answers that say the server did not take what was sent. Any other failure may have come after it did.
const DEFINITE_REFUSALS: [u16; 3] = [400, 404, 409];
const CANNOT_KEEP_KEY: &str = "The new account key could not be saved on this device, so nothing was changed.";

/// How a removal ended: the recovery key made along the way, which the person must be shown whatever else
/// happened, and the names of the devices that cannot take the new key and must pair again.
pub struct RemovalOutcome {
    pub recovery_key: Option<String>,
    pub result: Result<Vec<String>, SyncError>,
}

/// A remaining device whose entry carries a valid mac and a wrap key.
struct Remaining {
    thumbprint: [u8; KEY_SIZE],
    wrap_key: [u8; KEY_SIZE],
}

/// The change of key that is being made: who leaves, who sends it, and the new chain.
struct Rotation<'a> {
    removed_id: &'a str,
    own_id: &'a str,
    chain: &'a [u8],
    epoch: u32,
    new_keys: &'a AccountKeys,
    wrap_keys: &'a DeviceWrapKeys,
}

impl SyncSession {
    /// Removes a device by changing the account key. Nothing is sent unless every check passed, and a recovery key
    /// that the person has not confirmed saving yet stops the removal.
    pub async fn remove_device(&mut self, device_id: &str) -> RemovalOutcome {
        let mut created = None;
        let result = self.rotate_without(device_id, &mut created).await;
        RemovalOutcome {
            recovery_key: created.map(|key| encode_recovery_key(&key)),
            result,
        }
    }

    /// Makes the recovery key of an account that has none and stores its data on the server. The caller shows it once.
    pub async fn establish_recovery(&self) -> Result<[u8; SEED_SIZE], SyncError> {
        self.put_new_recovery(None).await
    }

    /// Makes a new recovery key for an account that has one, so the old one stops working. The account key stays.
    /// A recovery key that the person has not confirmed saving yet stops it.
    /// Any newer account key is collected first, and the key is refused as stale by the server if another device
    /// changes the account key in between, in which case it is collected and tried once more.
    pub async fn replace_recovery(&mut self) -> Result<[u8; SEED_SIZE], SyncError> {
        let secret = secret_store::load_or_create_wrap_secret(self.client.base_url()).await?;
        let wrap_keys = device_wrap_keys(&secret)?;
        let list = self.collect_current_list(&wrap_keys).await?;
        if self.holds_unsaved_recovery(&list).await? {
            return Err(SyncError::KeyChain(RECOVERY_NOT_SAVED));
        }
        match self.put_new_recovery(Some(list.epoch)).await {
            Err(SyncError::Api(SyncApiError::Status { status: 409, code, .. })) if code == EPOCH_MISMATCH_CODE => {
                let list = self.collect_current_list(&wrap_keys).await?;
                self.put_new_recovery(Some(list.epoch)).await
            }
            result => result,
        }
    }

    /// The new key goes to the keyring before the server hears of it, and stays there until the person confirms
    /// having saved it, so a crash cannot leave the server trusting a key that nobody holds. `replaces_at` is the
    /// epoch of the chain a replacement seals; `None` stores the first recovery data of an account.
    async fn put_new_recovery(&self, replaces_at: Option<u32>) -> Result<[u8; SEED_SIZE], SyncError> {
        let recovery = random_bytes::<SEED_SIZE>();
        let previous = self.keep_new_recovery(&recovery).await?;
        let body = recovery_record(&self.keys, &self.keys.chain, &recovery, replaces_at)?;
        let sent = if replaces_at.is_some() {
            self.client.replace_recovery(&self.keys, &body).await
        } else {
            self.client.set_recovery(&self.keys, &body).await
        };
        match sent {
            Ok(()) => Ok(recovery),
            Err(err) => {
                // A definite refusal means the server does not trust the key, so no one needs it. Any other failure
                // may have come after the server took it, so the server is asked which handle it holds. When that
                // cannot be told, the copy stays until the person confirms a key or the device list shows another handle.
                if matches!(&err, SyncApiError::Status { status, .. } if DEFINITE_REFUSALS.contains(status)) {
                    self.put_back_unsaved_recovery(previous).await;
                } else {
                    match self.server_holds_recovery(&recovery).await {
                        Some(true) => return Ok(recovery),
                        Some(false) => self.put_back_unsaved_recovery(previous).await,
                        None => {}
                    }
                }
                Err(err.into())
            }
        }
    }

    /// Whether the server holds the recovery data of `recovery`, by its handle, or `None` when it cannot be asked.
    async fn server_holds_recovery(&self, recovery: &[u8; SEED_SIZE]) -> Option<bool> {
        let list = match self.client.list_devices(&self.keys).await {
            Ok(list) => list,
            Err(err) => {
                eprintln!("yank: could not tell whether the server took the new recovery key: {err}");
                return None;
            }
        };
        match recovery_keys(recovery) {
            Ok(keys) => Some(
                list.recovery_data
                    .is_some_and(|data| data.handle == URL_SAFE_NO_PAD.encode(keys.handle)),
            ),
            Err(err) => {
                eprintln!("yank: could not derive the new recovery key's handle: {err}");
                None
            }
        }
    }

    /// True when a recovery key waits in the keyring for the person to confirm saving it. A key whose data the
    /// server does not hold is deleted: a rotation by another device replaced it, and nobody needs it.
    async fn holds_unsaved_recovery(&self, list: &ServerDeviceList) -> Result<bool, SyncError> {
        let server = self.client.base_url();
        let Some(unsaved) = secret_store::load_unsaved_recovery(server).await? else {
            return Ok(false);
        };
        let held = URL_SAFE_NO_PAD.encode(recovery_keys(&unsaved)?.handle);
        if list.recovery_data.as_ref().is_some_and(|data| data.handle == held) {
            return Ok(true);
        }
        secret_store::delete_unsaved_recovery(server).await?;
        Ok(false)
    }

    /// Puts `recovery` in the keyring's slot for a key not yet confirmed saved, and returns what the slot held.
    async fn keep_new_recovery(&self, recovery: &[u8; SEED_SIZE]) -> Result<Option<[u8; SEED_SIZE]>, SyncError> {
        let server = self.client.base_url();
        let previous = secret_store::load_unsaved_recovery(server).await.map_err(|err| {
            eprintln!("yank: could not read the recovery key kept so far: {err}");
            SyncError::KeyChain(CANNOT_KEEP_RECOVERY)
        })?;
        secret_store::store_unsaved_recovery(server, recovery).await.map_err(|err| {
            eprintln!("yank: could not keep the new recovery key: {err}");
            SyncError::KeyChain(CANNOT_KEEP_RECOVERY)
        })?;
        Ok(previous)
    }

    /// The server did not take the key made last, so the slot holds what it held before, if anything.
    async fn put_back_unsaved_recovery(&self, previous: Option<[u8; SEED_SIZE]>) {
        let server = self.client.base_url();
        let put_back = match previous {
            Some(earlier) => secret_store::store_unsaved_recovery(server, &earlier).await,
            None => secret_store::delete_unsaved_recovery(server).await,
        };
        if let Err(err) = put_back {
            eprintln!("yank: could not put back the earlier recovery key: {err}");
        }
    }

    /// The first recovery data of an account that has none, which the server wants before it takes a rotation. The
    /// key made is returned, or `None` when another device stored recovery data first.
    async fn establish_first_recovery(&self) -> Result<Option<[u8; SEED_SIZE]>, SyncError> {
        match self.establish_recovery().await {
            Ok(recovery) => Ok(Some(recovery)),
            Err(SyncError::Api(SyncApiError::Status { status: 409, code, .. })) if code == RECOVERY_EXISTS_CODE => Ok(None),
            Err(err) => Err(err),
        }
    }

    async fn rotate_without(
        &mut self,
        device_id: &str,
        created: &mut Option<[u8; SEED_SIZE]>,
    ) -> Result<Vec<String>, SyncError> {
        if !self.server_info.rotates_keys() {
            return Err(SyncError::KeyChain(ROTATION_UNSUPPORTED));
        }
        let secret = secret_store::load_or_create_wrap_secret(self.client.base_url()).await?;
        let wrap_keys = device_wrap_keys(&secret)?;
        let list = self.collect_current_list(&wrap_keys).await?;
        let key_count = self.keys.chain.len() / SEED_SIZE;
        let own = list
            .devices
            .iter()
            .find(|device| device.current)
            .ok_or(SyncError::KeyChain(DEVICE_NOT_LISTED))?;
        let removed = list
            .devices
            .iter()
            .find(|device| !device.current && device.id == device_id)
            .ok_or(SyncError::KeyChain(DEVICE_NOT_LISTED))?;
        if self.holds_unsaved_recovery(&list).await? {
            return Err(SyncError::KeyChain(RECOVERY_NOT_SAVED));
        }
        let own_thumbprint = self.client.device_thumbprint().await?;
        let own_entry = self
            .remaining(own)
            .filter(|entry| entry.thumbprint == own_thumbprint && entry.wrap_key == wrap_keys.public_key)
            .ok_or(SyncError::KeyChain(OWN_WRAP_UNREGISTERED))?;

        // The server takes a rotation only for an account that has recovery data, so an account that has none gets
        // its first key here, and the rotation then replaces it. If the removal fails, that first key is the one
        // that counts, so the person is shown it.
        if list.recovery_data.is_none() {
            *created = self.establish_first_recovery().await?;
        }

        let next_epoch = list.epoch + 1;
        let slides = key_count >= KEY_CHAIN_MAX_KEYS;
        if slides {
            self.reseal_before_slide().await?;
        }
        let chain = chain_after(&self.keys.chain, &random_bytes::<SEED_SIZE>())?;
        let new_keys = derive_account_keys(&chain)?;
        let new_recovery = random_bytes::<SEED_SIZE>();
        let rotation = Rotation {
            removed_id: &removed.id,
            own_id: &own.id,
            chain: &chain,
            epoch: next_epoch,
            new_keys: &new_keys,
            wrap_keys: &wrap_keys,
        };
        let (wraps, dropped) = self.seal_wraps(&list.devices, &rotation)?;
        let body = RotateBody {
            from: list.epoch,
            to: next_epoch,
            remove: removed.id.clone(),
            authority: URL_SAFE_NO_PAD.encode(new_keys.authority_public_key()),
            recovery: recovery_record(&new_keys, &chain, &new_recovery, None)?,
            sender: self.rotation_sender(own, &own_entry, &rotation)?,
            wraps,
            drop: dropped.iter().map(|device| device.id.clone()).collect(),
        };

        if slides {
            // The records are listed once more just before sending, to catch what another device wrote under the key that goes.
            self.reseal_before_slide().await?;
        }
        if let Err(err) = secret_store::store_pending_chain(self.client.base_url(), &chain).await {
            eprintln!("yank: could not keep the new account key before changing it: {err}");
            return Err(SyncError::KeyChain(CANNOT_KEEP_KEY));
        }
        let previous = match self.keep_new_recovery(&new_recovery).await {
            Ok(previous) => previous,
            Err(err) => {
                if let Err(delete_err) = secret_store::delete_pending_chain(self.client.base_url()).await {
                    eprintln!("yank: could not clear the pending account key: {delete_err}");
                }
                return Err(err);
            }
        };
        let sent = self.client.rotate_account(&self.keys, &body).await;
        match sent {
            Ok(()) => {
                *created = Some(new_recovery);
                self.finish_rotation(chain, new_keys).await;
            }
            Err(err) => match self.settle_rotation(&wrap_keys).await {
                Ok(true) => *created = Some(new_recovery),
                Ok(false) => {
                    self.put_back_unsaved_recovery(previous).await;
                    return Err(err.into());
                }
                // Not known whether the server took it: the new key stays in the keyring, and the next device list
                // keeps it only if the server's recovery handle is its own.
                Err(settle_err) => {
                    eprintln!("yank: could not tell whether the account key changed: {settle_err}");
                    return Err(err.into());
                }
            },
        }
        Ok(dropped.iter().map(|device| device.name.clone()).collect())
    }

    /// The device's entry as a rotation may use it: its thumbprint and wrap key decode, and its mac is the one the
    /// current data key makes. A device that fails this cannot be trusted to receive a key.
    fn remaining(&self, device: &ServerDevice) -> Option<Remaining> {
        let thumbprint = decode_fixed_b64::<KEY_SIZE>(device.thumbprint.as_deref()?).ok()?;
        let wrap_key = decode_fixed_b64::<KEY_SIZE>(device.wrap_key.as_deref()?).ok()?;
        let listed = decode_fixed_b64::<KEY_SIZE>(device.mac.as_deref()?).ok()?;
        let expected = device_mac(
            &self.keys.data_key,
            &self.keys.account_id,
            &thumbprint,
            &wrap_key,
            &device.name,
            &device.kind,
        )
        .ok()?;
        constant_time_equals(&listed, &expected).then_some(Remaining { thumbprint, wrap_key })
    }

    /// One wrap for every remaining device with a valid entry, and the devices that have none and must pair again.
    /// The rotating device's own wrap carries its new mac and nothing sealed.
    fn seal_wraps<'a>(
        &self,
        devices: &'a [ServerDevice],
        rotation: &Rotation<'_>,
    ) -> Result<(Vec<RotateWrap>, Vec<&'a ServerDevice>), SyncError> {
        let mut wraps = Vec::new();
        let mut dropped = Vec::new();
        for device in devices.iter().filter(|device| device.id != rotation.removed_id) {
            let Some(entry) = self.remaining(device) else {
                dropped.push(device);
                continue;
            };
            let mac = device_mac(
                &rotation.new_keys.data_key,
                &rotation.new_keys.account_id,
                &entry.thumbprint,
                &entry.wrap_key,
                &device.name,
                &device.kind,
            )?;
            let wrapped = if device.id == rotation.own_id {
                String::new()
            } else {
                URL_SAFE_NO_PAD.encode(seal_key_wrap(
                    rotation.chain,
                    rotation.epoch,
                    &rotation.new_keys.account_id,
                    &entry.wrap_key,
                    rotation.wrap_keys,
                )?)
            };
            wraps.push(RotateWrap {
                id: device.id.clone(),
                wrap_key: URL_SAFE_NO_PAD.encode(entry.wrap_key),
                mac: URL_SAFE_NO_PAD.encode(mac),
                wrapped,
            });
        }
        Ok((wraps, dropped))
    }

    /// The rotating device's entry with its device mac under the data key of every key of the new chain but the
    /// newest, in the order of the chain, so that each remaining device can check the one for its own newest key.
    fn rotation_sender(
        &self,
        own: &ServerDevice,
        own_entry: &Remaining,
        rotation: &Rotation<'_>,
    ) -> Result<RotateSender, SyncError> {
        let data_keys = chain_data_keys(rotation.chain)?;
        let (_, earlier) = data_keys.split_last().ok_or(CryptoError::InvalidLength)?;
        let macs = earlier
            .iter()
            .map(|data_key| {
                device_mac(
                    data_key,
                    &self.keys.account_id,
                    &own_entry.thumbprint,
                    &rotation.wrap_keys.public_key,
                    &own.name,
                    &own.kind,
                )
                .map(|mac| URL_SAFE_NO_PAD.encode(mac))
            })
            .collect::<Result<Vec<String>, CryptoError>>()?;
        Ok(RotateSender {
            thumbprint: URL_SAFE_NO_PAD.encode(own_entry.thumbprint),
            wrap_key: URL_SAFE_NO_PAD.encode(rotation.wrap_keys.public_key),
            macs,
            name: own.name.clone(),
            kind: own.kind.clone(),
        })
    }

    /// The server took the rotation: this device now holds the new chain. It is kept in the keyring before the
    /// pending copy is dropped, and a failure to keep it leaves the pending copy for the next sync to finish.
    async fn finish_rotation(&mut self, chain: Vec<u8>, new_keys: AccountKeys) {
        self.keys = new_keys;
        self.keep_chain(&chain).await;
    }

    /// Stores the chain as the account key and then forgets the pending copy.
    pub(super) async fn keep_chain(&self, chain: &[u8]) {
        let server = self.client.base_url();
        match secret_store::store_seed(server, &self.keys.account_header(), chain).await {
            Ok(()) => {}
            Err(SecretStoreError::Backend(reason)) if secret_store::is_session_only(server) => {
                eprintln!("yank: the new account key is kept for this session only: {reason}");
            }
            Err(err) => {
                eprintln!("yank: could not store the new account key yet: {err}");
                return;
            }
        }
        if let Err(err) = secret_store::delete_pending_chain(server).await {
            eprintln!("yank: could not clear the pending account key: {err}");
        }
    }
}

/// The recovery data that `recovery` makes: its public keys, the mac under the data key of `keys`, and `chain` sealed
/// to it. `epoch` is the epoch of that chain, for a replacement; a rotation and a first upload send none.
fn recovery_record(
    keys: &AccountKeys,
    chain: &[u8],
    recovery: &[u8; SEED_SIZE],
    epoch: Option<u32>,
) -> Result<RecoveryBody, SyncError> {
    let made = recovery_keys(recovery)?;
    Ok(RecoveryBody {
        handle: URL_SAFE_NO_PAD.encode(made.handle),
        key: URL_SAFE_NO_PAD.encode(made.authority_public),
        seal_key: URL_SAFE_NO_PAD.encode(made.seal_public),
        mac: URL_SAFE_NO_PAD.encode(recovery_mac(
            &keys.data_key,
            &keys.account_id,
            &made.handle,
            &made.authority_public,
            &made.seal_public,
        )?),
        blob: URL_SAFE_NO_PAD.encode(seal_recovery_blob(chain, &made.seal_public, &made.handle)?),
        epoch,
    })
}
