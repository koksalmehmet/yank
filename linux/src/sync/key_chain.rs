// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The account key chain on this device: registering the wrap key that another device seals a new key to, and
//! collecting a new key that another device sealed for this one.

use super::{SyncError, SyncSession, decode_fixed_b64};
use crate::sync::crypto::{
    AccountKeys, CryptoError, DeviceWrapKeys, KEY_SIZE, SEED_SIZE, chain_after, constant_time_equals,
    derive_account_keys, device_mac, device_ref, device_wrap_keys, key_wrap_anchor, open_key_wrap,
};
use crate::sync::models::{ServerDeviceList, ServerSelfWrap, WrapKeyBody};
use crate::sync::secret_store::{self, SecretStoreError};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};

const WRAP_REFUSED: &str = "A new account key arrived that this device could not check. Pair this device again.";
pub(super) const CHAIN_BEHIND: &str = "Sync is catching up. Try again in a moment.";
const OWN_DEVICE_UNLISTED: &str = "This device is not in the account's device list.";

impl SyncSession {
    /// Takes the key chain that the worker collected, if it carries on from the one this session holds.
    pub fn adopt_chain(&mut self, chain: &[u8]) -> Result<(), SyncError> {
        if chain != self.keys.chain && key_wrap_anchor(&self.keys.chain, chain).is_ok() {
            self.keys = derive_account_keys(chain)?;
        }
        Ok(())
    }

    /// Registers this device's wrap key and collects a new key chain that another device sealed for it.
    /// Returns true when the chain changed. A server that never changes the account key has nothing to do.
    pub async fn maintain_key_chain(&mut self) -> Result<bool, SyncError> {
        if !self.server_info.rotates_keys() {
            return Ok(false);
        }
        let secret = secret_store::load_or_create_wrap_secret(self.client.base_url()).await?;
        let wrap_keys = device_wrap_keys(&secret)?;
        let settled = self.settle_rotation(&wrap_keys).await?;
        let collected = self.collect_wrap(&wrap_keys).await?;
        if let Err(err) = self.register_wrap_key(&wrap_keys).await {
            eprintln!("yank: could not register this device's wrap key: {err}");
        }
        Ok(settled || collected)
    }

    /// The device list, checked: this device's own entry must carry the mac that the newest data key it holds
    /// makes, or another device has changed the account key since and what this device holds is behind.
    pub(super) async fn current_device_list(&self, wrap_keys: &DeviceWrapKeys) -> Result<ServerDeviceList, SyncError> {
        let list = self.client.list_devices(&self.keys).await?;
        if self.own_entry_has_new_mac(&list, &self.keys, wrap_keys).await? {
            Ok(list)
        } else {
            Err(SyncError::KeyChain(CHAIN_BEHIND))
        }
    }

    /// Refuses to go on while this device is behind the account key: a device approved with a stale chain could
    /// not sign in, because the account's authority key has changed.
    pub(super) async fn require_current_chain(&self) -> Result<(), SyncError> {
        if !self.server_info.rotates_keys() {
            return Ok(());
        }
        let secret = secret_store::load_or_create_wrap_secret(self.client.base_url()).await?;
        let wrap_keys = device_wrap_keys(&secret)?;
        self.current_device_list(&wrap_keys).await.map(|_| ())
    }

    /// Collects any newer account key that another device sealed for this one, then returns the checked device list.
    pub(super) async fn collect_current_list(&mut self, wrap_keys: &DeviceWrapKeys) -> Result<ServerDeviceList, SyncError> {
        self.maintain_key_chain().await?;
        self.current_device_list(wrap_keys).await
    }

    /// Finishes a rotation that this device sent and did not see end. The chain it kept is adopted when the server
    /// is at the next epoch and this device's own entry carries the mac that the new key makes, and dropped
    /// otherwise. Returns true when the chain changed.
    pub(super) async fn settle_rotation(&mut self, wrap_keys: &DeviceWrapKeys) -> Result<bool, SyncError> {
        let Some(pending) = secret_store::load_pending_chain(self.client.base_url()).await? else {
            return Ok(false);
        };
        if pending == self.keys.chain {
            self.keep_chain(&pending).await;
            return Ok(false);
        }
        let list = self.client.list_devices(&self.keys).await?;
        let newest: [u8; SEED_SIZE] = pending
            .last_chunk::<SEED_SIZE>()
            .copied()
            .ok_or(CryptoError::InvalidLength)?;
        let next_chain = chain_after(&self.keys.chain, &newest)? == pending;
        let new_keys = derive_account_keys(&pending)?;
        if next_chain && self.own_entry_has_new_mac(&list, &new_keys, wrap_keys).await? {
            self.keys = new_keys;
            self.keep_chain(&pending).await;
            return Ok(true);
        }
        secret_store::delete_pending_chain(self.client.base_url()).await?;
        Ok(false)
    }

    async fn register_wrap_key(&self, wrap_keys: &DeviceWrapKeys) -> Result<(), SyncError> {
        let list = self.client.list_devices(&self.keys).await?;
        let own = list
            .devices
            .iter()
            .find(|device| device.current)
            .ok_or(SyncError::KeyChain(OWN_DEVICE_UNLISTED))?;
        let wrap_key = URL_SAFE_NO_PAD.encode(wrap_keys.public_key);
        if own.wrap_key.as_deref() == Some(wrap_key.as_str()) && own.mac.is_some() {
            return Ok(());
        }
        let thumbprint = self.client.device_thumbprint().await?;
        let mac = device_mac(
            &self.keys.data_key,
            &self.keys.account_id,
            &thumbprint,
            &wrap_keys.public_key,
            &own.name,
            &own.kind,
        )?;
        let body = WrapKeyBody {
            wrap_key,
            mac: URL_SAFE_NO_PAD.encode(mac),
            r#ref: URL_SAFE_NO_PAD.encode(device_ref(&self.device_id)),
        };
        self.client.set_wrap_key(&self.keys, &body).await?;
        Ok(())
    }

    async fn collect_wrap(&mut self, wrap_keys: &DeviceWrapKeys) -> Result<bool, SyncError> {
        let Some(wrap) = self.client.fetch_self_wrap(&self.keys).await? else {
            return Ok(false);
        };
        let (chain, new_keys) = match self.open_wrap(&wrap, wrap_keys) {
            Ok(Some(opened)) => opened,
            Ok(None) => {
                self.client.acknowledge_self_wrap(&self.keys).await?;
                return Ok(false);
            }
            Err(err) => {
                eprintln!("yank: refused a new account key: {err}");
                self.refuse_wrap().await;
                return Err(SyncError::KeyChain(WRAP_REFUSED));
            }
        };
        let list = self.client.list_devices(&self.keys).await?;
        if !self.own_entry_has_new_mac(&list, &new_keys, wrap_keys).await? {
            self.refuse_wrap().await;
            return Err(SyncError::KeyChain(WRAP_REFUSED));
        }
        match secret_store::store_seed(self.client.base_url(), &self.keys.account_header(), &chain).await {
            Ok(()) => {}
            Err(SecretStoreError::Backend(reason)) if secret_store::is_session_only(self.client.base_url()) => {
                eprintln!("yank: the new account key is kept for this session only: {reason}");
            }
            Err(err) => return Err(err.into()),
        }
        self.keys = new_keys;
        if let Err(err) = self.client.acknowledge_self_wrap(&self.keys).await {
            eprintln!("yank: could not acknowledge the new account key: {err}");
        }
        Ok(true)
    }

    /// Opens a wrap after checking that its sender is a device of this account: the mac that the sender's entry
    /// carries for the newest key this device holds must be the one that key's data key makes. Returns the chain
    /// and the keys it makes, or None for a wrap to ignore and acknowledge: one whose first key is not this
    /// account's first key, or one that holds only keys this device already holds. That is decided before anything
    /// else, so a replayed or forged wrap can never make this device pair again.
    fn open_wrap(
        &self,
        wrap: &ServerSelfWrap,
        wrap_keys: &DeviceWrapKeys,
    ) -> Result<Option<(Vec<u8>, AccountKeys)>, SyncError> {
        let thumbprint = decode_fixed_b64::<KEY_SIZE>(&wrap.sender.thumbprint)?;
        let sender_wrap_key = decode_fixed_b64::<KEY_SIZE>(&wrap.sender.wrap_key)?;
        let wrapped = URL_SAFE_NO_PAD
            .decode(&wrap.wrapped)
            .map_err(|_| CryptoError::InvalidKeyWrap)?;
        let chain = open_key_wrap(
            &wrapped,
            wrap.epoch,
            &self.keys.account_id,
            wrap_keys,
            &sender_wrap_key,
        )?;
        let held: Vec<&[u8]> = self.keys.chain.chunks_exact(SEED_SIZE).collect();
        let first_key_differs = chain
            .chunks_exact(SEED_SIZE)
            .next()
            .is_none_or(|first| !constant_time_equals(first, held[0]));
        if first_key_differs
            || chain
                .chunks_exact(SEED_SIZE)
                .all(|key| held.iter().any(|own| constant_time_equals(own, key)))
        {
            return Ok(None);
        }
        let position = key_wrap_anchor(&self.keys.chain, &chain)?;
        if wrap.sender.macs.len() + 1 != chain.len() / SEED_SIZE {
            return Err(CryptoError::InvalidKeyWrap.into());
        }
        let announced = wrap
            .sender
            .macs
            .get(position)
            .ok_or(CryptoError::InvalidKeyWrap)?;
        let expected = device_mac(
            &self.keys.data_key,
            &self.keys.account_id,
            &thumbprint,
            &sender_wrap_key,
            &wrap.sender.name,
            &wrap.sender.kind,
        )?;
        if !constant_time_equals(&decode_fixed_b64::<KEY_SIZE>(announced)?, &expected) {
            return Err(CryptoError::InvalidKeyWrap.into());
        }
        let new_keys = derive_account_keys(&chain)?;
        Ok(Some((chain, new_keys)))
    }

    /// True when this device's own entry carries the mac that only a holder of the new key could have made.
    async fn own_entry_has_new_mac(
        &self,
        list: &ServerDeviceList,
        new_keys: &AccountKeys,
        wrap_keys: &DeviceWrapKeys,
    ) -> Result<bool, SyncError> {
        let Some(own) = list.devices.iter().find(|device| device.current) else {
            return Ok(false);
        };
        let Some(listed) = own
            .mac
            .as_deref()
            .and_then(|mac| decode_fixed_b64::<KEY_SIZE>(mac).ok())
        else {
            return Ok(false);
        };
        let thumbprint = self.client.device_thumbprint().await?;
        let expected = device_mac(
            &new_keys.data_key,
            &new_keys.account_id,
            &thumbprint,
            &wrap_keys.public_key,
            &own.name,
            &own.kind,
        )?;
        Ok(constant_time_equals(&listed, &expected))
    }

    async fn refuse_wrap(&self) {
        if let Err(err) = self.client.acknowledge_self_wrap(&self.keys).await {
            eprintln!("yank: could not clear the refused account key: {err}");
        }
    }
}
