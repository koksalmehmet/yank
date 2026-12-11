// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Before a rotation of a full key chain drops the key after the first one, every record that opens only under that
//! key's data key is written back under the newest data key, which every approved device holds. Files are sealed
//! under keys inside their records, so they are not touched. The pass keeps no state: records already written back
//! open under the newest key and are skipped, so it can simply run again after a crash.

use super::{SyncError, SyncSession, decode_fixed_b64};
use crate::sync::client::SyncApiError;
use crate::sync::crypto::{
    CryptoError, ID_SIZE, KEY_SIZE, chain_data_keys, open_record, seal_record,
};
use crate::sync::models::RecordIndexEntry;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};

/// The position in the chain of the key that the next rotation drops.
const DROPPED_POSITION: usize = 1;
const NOT_FOUND_STATUS: u16 = 404;
const PRECONDITION_FAILED_STATUS: u16 = 412;

impl SyncSession {
    /// Writes back every record that opens only under the data key of the key that goes.
    pub(super) async fn reseal_before_slide(&self) -> Result<(), SyncError> {
        let dropped = *chain_data_keys(&self.keys.chain)?
            .get(DROPPED_POSITION)
            .ok_or(CryptoError::InvalidLength)?;
        let mut cursor: Option<String> = None;
        loop {
            let page = self.client.list_records(&self.keys, cursor.as_deref()).await?;
            for entry in &page.records {
                self.write_back(entry, &dropped).await?;
            }
            if !page.more {
                return Ok(());
            }
            cursor = Some(page.next);
        }
    }

    async fn write_back(&self, entry: &RecordIndexEntry, dropped: &[u8; KEY_SIZE]) -> Result<(), SyncError> {
        let record = match self.client.get_record(&self.keys, &entry.collection, &entry.id).await {
            Ok(record) => record,
            Err(SyncApiError::Status { status: NOT_FOUND_STATUS, .. }) => return Ok(()),
            Err(err) => return Err(err.into()),
        };
        let id: [u8; ID_SIZE] = hex::decode(&record.id)
            .ok()
            .and_then(|bytes| bytes.try_into().ok())
            .ok_or(CryptoError::InvalidLength)?;
        let salt = decode_fixed_b64::<KEY_SIZE>(&record.salt)?;
        let ciphertext = URL_SAFE_NO_PAD
            .decode(&record.ciphertext)
            .map_err(|_| CryptoError::InvalidLength)?;
        let opens_under = |data_key: &[u8; KEY_SIZE]| {
            open_record(&salt, &ciphertext, &self.keys.account_id, data_key, &record.collection, &id)
        };
        if opens_under(&self.keys.data_key).is_ok() {
            return Ok(());
        }
        let Ok(json) = opens_under(dropped) else {
            return Ok(());
        };
        let sealed = seal_record(&json, &self.keys.account_id, &self.keys.data_key, &record.collection, &id)?;
        match self
            .client
            .put_record(
                &self.keys,
                &record.collection,
                &record.id,
                &sealed.write_salt,
                sealed.ciphertext,
                Some(record.position),
            )
            .await
        {
            Ok(_) => Ok(()),
            // Another device wrote the record after it was read. The pass that runs just before the rotation sees the new version.
            Err(SyncApiError::Status { status: PRECONDITION_FAILED_STATUS, .. }) => Ok(()),
            Err(err) => Err(err.into()),
        }
    }
}
