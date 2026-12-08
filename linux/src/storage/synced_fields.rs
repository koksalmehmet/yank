// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use super::{Storage, now_millis};
use crate::sync::fields::SyncedFields;
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use serde_json::Value;

const FIELDS_KEY: &str = "fields:local";

impl Storage {
    /// The synced settings this device holds. Read failures are logged and read as nothing chosen.
    pub fn synced_fields(&self) -> SyncedFields {
        read_fields(&self.conn).unwrap_or_else(|err| {
            eprintln!("yank: could not read the synced settings: {err}");
            SyncedFields::default()
        })
    }

    /// Chooses a value for one synced setting. Returns false when the value is outside what the setting allows.
    pub fn set_synced_field(&self, key: &str, value: Value) -> Result<bool, rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        let mut fields = read_fields(&tx)?;
        if fields.set(key, value, now_millis()).is_err() {
            return Ok(false);
        }
        write_fields(&tx, &fields)?;
        tx.commit()?;
        Ok(true)
    }

    /// Takes the settings fields of the record the server holds that win over the ones held here.
    pub fn merge_remote_fields(&self, record_json: &str) -> Result<(), rusqlite::Error> {
        let Ok(Value::Object(record)) = serde_json::from_str::<Value>(record_json) else {
            return Ok(());
        };
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        let mut fields = read_fields(&tx)?;
        if fields.adopt_remote(&record) {
            write_fields(&tx, &fields)?;
        }
        tx.commit()
    }
}

fn read_fields(conn: &Connection) -> Result<SyncedFields, rusqlite::Error> {
    let raw: Option<String> = conn
        .query_row(
            "SELECT value FROM sync_state WHERE key = ?1",
            params![FIELDS_KEY],
            |row| row.get(0),
        )
        .optional()?;
    Ok(raw.map(|raw| SyncedFields::from_json(&raw)).unwrap_or_default())
}

fn write_fields(conn: &Connection, fields: &SyncedFields) -> Result<(), rusqlite::Error> {
    conn.execute(
        "INSERT INTO sync_state (key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![FIELDS_KEY, fields.to_json()],
    )?;
    Ok(())
}
