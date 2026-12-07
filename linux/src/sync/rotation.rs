// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Removing a device always changes the account key: the removing device makes the next key, seals the whole new
//! chain to every remaining device that can take it, and sends everything in one request. The recovery key stays
//! the same; an account that has none gets one first.

use super::{SyncError, SyncSession, decode_fixed_b64};
use crate::sync::client::SyncApiError;
use crate::sync::crypto::{
    AccountKeys, CryptoError, DeviceWrapKeys, ID_SIZE, KEY_CHAIN_MAX_KEYS, KEY_SIZE, SEED_SIZE,
    chain_after, chain_data_keys, constant_time_equals, derive_account_keys, device_mac, device_wrap_keys,
    encode_recovery_key, random_bytes, recovery_keys, recovery_mac, seal_key_wrap, seal_recovery_blob,
};
use crate::sync::models::{
    RecoveryBody, RotateBody, RotateRecovery, RotateSender, RotateWrap, ServerDevice, ServerDeviceList,
    ServerRecoveryData,
};
use crate::sync::secret_store::{self, SecretStoreError};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};

/// The code of the 409 that a server answers when an account already has recovery data.
const RECOVERY_EXISTS_CODE: &str = "exists";
const ROTATION_UNSUPPORTED: &str = "This server cannot change the account key.";
const CHAIN_BEHIND: &str = "Another device changed the account key. Let this device sync, then try again.";
const DEVICE_NOT_LISTED: &str = "That device is no longer on the account.";
const OWN_WRAP_UNREGISTERED: &str = "This device has not registered its key yet. Wait for sync to finish, then try again.";
const RECOVERY_UNVERIFIED: &str = "The recovery key stored on the server does not belong to this account.";
const CANNOT_KEEP_RECOVERY: &str = "The new recovery key could not be saved on this device, so nothing was changed.";
const CANNOT_KEEP_KEY: &str = "The new account key could not be saved on this device, so nothing was changed.";

/// How a removal ended: the recovery key made along the way, which the person must be shown whatever else
/// happened, and the names of the devices that cannot take the new key and must pair again.
pub struct RemovalOutcome {
    pub recovery_key: Option<String>,
    pub result: Result<Vec<String>, SyncError>,
}

/// The public recovery data a rotation keeps, as raw bytes.
struct RecoveryTarget {
    handle: [u8; ID_SIZE],
    authority_public: [u8; KEY_SIZE],
    seal_public: [u8; KEY_SIZE],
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
    /// Removes a device by changing the account key. Nothing is sent unless every check passed.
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
        self.put_new_recovery(false).await
    }

    /// Makes a new recovery key for an account that has one, so the old one stops working. The account key stays.
    pub async fn replace_recovery(&self) -> Result<[u8; SEED_SIZE], SyncError> {
        let list = self.client.list_devices(&self.keys).await?;
        self.ensure_chain_current(&list)?;
        self.put_new_recovery(true).await
    }

    /// The new key goes to the keyring before the server hears of it, and stays there until the person confirms
    /// having saved it, so a crash cannot leave the server trusting a key that nobody holds.
    async fn put_new_recovery(&self, replace: bool) -> Result<[u8; SEED_SIZE], SyncError> {
        let recovery = random_bytes::<SEED_SIZE>();
        if let Err(err) = secret_store::store_unsaved_recovery(self.client.base_url(), &recovery).await {
            eprintln!("yank: could not keep the new recovery key: {err}");
            return Err(SyncError::KeyChain(CANNOT_KEEP_RECOVERY));
        }
        let keys = recovery_keys(&recovery)?;
        let body = RecoveryBody {
            handle: URL_SAFE_NO_PAD.encode(keys.handle),
            key: URL_SAFE_NO_PAD.encode(keys.authority_public),
            seal_key: URL_SAFE_NO_PAD.encode(keys.seal_public),
            mac: URL_SAFE_NO_PAD.encode(recovery_mac(
                &self.keys.data_key,
                &self.keys.account_id,
                &keys.handle,
                &keys.authority_public,
                &keys.seal_public,
            )?),
            blob: URL_SAFE_NO_PAD.encode(seal_recovery_blob(&self.keys.chain, &keys.seal_public, &keys.handle)?),
        };
        let sent = if replace {
            self.client.replace_recovery(&self.keys, &body).await
        } else {
            self.client.set_recovery(&self.keys, &body).await
        };
        match sent {
            Ok(()) => Ok(recovery),
            Err(err) => {
                // A refusal means the server does not trust the key, so no one needs it. After a lost connection it
                // might, so the copy stays until the person confirms a key or a later attempt replaces it.
                if matches!(err, SyncApiError::Status { .. }) {
                    if let Err(delete_err) = secret_store::delete_unsaved_recovery(self.client.base_url()).await {
                        eprintln!("yank: could not clear the refused recovery key: {delete_err}");
                    }
                }
                Err(err.into())
            }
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
        let list = self.client.list_devices(&self.keys).await?;
        self.ensure_chain_current(&list)?;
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
        let own_thumbprint = self.client.device_thumbprint().await?;
        let own_entry = self
            .remaining(own)
            .filter(|entry| entry.thumbprint == own_thumbprint && entry.wrap_key == wrap_keys.public_key)
            .ok_or(SyncError::KeyChain(OWN_WRAP_UNREGISTERED))?;

        let target = match &list.recovery_data {
            Some(data) => self.checked_recovery(data)?,
            None => match self.establish_recovery().await {
                Ok(recovery) => {
                    *created = Some(recovery);
                    let keys = recovery_keys(&recovery)?;
                    RecoveryTarget {
                        handle: keys.handle,
                        authority_public: keys.authority_public,
                        seal_public: keys.seal_public,
                    }
                }
                // Another device stored recovery data first: the key made here is gone, and the removal goes on
                // with the data the server holds.
                Err(SyncError::Api(SyncApiError::Status { status: 409, code, .. })) if code == RECOVERY_EXISTS_CODE => {
                    let current = self.client.list_devices(&self.keys).await?;
                    let data = current
                        .recovery_data
                        .as_ref()
                        .ok_or(SyncError::KeyChain(RECOVERY_UNVERIFIED))?;
                    self.checked_recovery(data)?
                }
                Err(err) => return Err(err),
            },
        };

        let next_epoch = list.epoch + 1;
        let slides = key_count >= KEY_CHAIN_MAX_KEYS;
        if slides {
            self.reseal_before_slide().await?;
        }
        let chain = chain_after(&self.keys.chain, &random_bytes::<SEED_SIZE>())?;
        let new_keys = derive_account_keys(&chain)?;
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
            recovery: RotateRecovery {
                mac: URL_SAFE_NO_PAD.encode(recovery_mac(
                    &new_keys.data_key,
                    &new_keys.account_id,
                    &target.handle,
                    &target.authority_public,
                    &target.seal_public,
                )?),
                blob: URL_SAFE_NO_PAD.encode(seal_recovery_blob(&chain, &target.seal_public, &target.handle)?),
            },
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
        let sent = self.client.rotate_account(&self.keys, &body).await;
        match sent {
            Ok(()) => self.finish_rotation(chain, new_keys).await,
            Err(err) => match self.settle_rotation(&wrap_keys).await {
                Ok(true) => {}
                Ok(false) => return Err(err.into()),
                Err(settle_err) => {
                    eprintln!("yank: could not tell whether the account key changed: {settle_err}");
                    return Err(err.into());
                }
            },
        }
        Ok(dropped.iter().map(|device| device.name.clone()).collect())
    }

    /// The chain held here must be the one the server's epoch names, or another device changed the key meanwhile.
    fn ensure_chain_current(&self, list: &ServerDeviceList) -> Result<(), SyncError> {
        let listed_keys = usize::try_from(list.epoch)
            .unwrap_or(usize::MAX)
            .saturating_add(1)
            .min(KEY_CHAIN_MAX_KEYS);
        if self.keys.chain.len() / SEED_SIZE == listed_keys {
            Ok(())
        } else {
            Err(SyncError::KeyChain(CHAIN_BEHIND))
        }
    }

    /// Checks the recovery data on the server against the mac that only a holder of the data key can make.
    fn checked_recovery(&self, data: &ServerRecoveryData) -> Result<RecoveryTarget, SyncError> {
        let handle = decode_fixed_b64::<ID_SIZE>(&data.handle)?;
        let authority_public = decode_fixed_b64::<KEY_SIZE>(&data.key)?;
        let seal_public = decode_fixed_b64::<KEY_SIZE>(&data.seal_key)?;
        let stored = decode_fixed_b64::<KEY_SIZE>(&data.mac)?;
        let expected = recovery_mac(
            &self.keys.data_key,
            &self.keys.account_id,
            &handle,
            &authority_public,
            &seal_public,
        )?;
        if !constant_time_equals(&stored, &expected) {
            return Err(SyncError::KeyChain(RECOVERY_UNVERIFIED));
        }
        Ok(RecoveryTarget {
            handle,
            authority_public,
            seal_public,
        })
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
