// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use super::Storage;
use crate::sync::notices::{Notice, NoticeEntry};
use rusqlite::{Connection, OptionalExtension, params};

pub(super) const SCHEMA: &str = "
    CREATE TABLE IF NOT EXISTS notices (
        id TEXT PRIMARY KEY,
        item_json TEXT NOT NULL,
        deleted INTEGER NOT NULL DEFAULT 0,
        expires_at_ms INTEGER NOT NULL DEFAULT 0,
        remote_position INTEGER,
        needs_sync INTEGER NOT NULL DEFAULT 0,
        account_scope TEXT
    );
";

/// A notice that has to go to the server, with the position of the server's copy when there is one.
pub struct DirtyNotice {
    pub entry: NoticeEntry,
    pub remote_position: Option<u64>,
}

impl Storage {
    /// Keeps a notice made here, so it goes to the server.
    pub fn put_notice(&self, entry: &NoticeEntry) -> Result<(), rusqlite::Error> {
        store_notice(&self.conn, entry, None, true, None)
    }

    pub fn claim_notice(&self, id: &str, now_ms: i64) -> Result<bool, rusqlite::Error> {
        let entry = NoticeEntry::Deleted {
            id: id.to_string(),
            at_ms: now_ms,
        };
        let inserted = self.conn.execute(
            "INSERT OR IGNORE INTO notices (id, item_json, deleted, expires_at_ms, needs_sync) VALUES (?1, ?2, 1, 0, 0)",
            params![id, entry.to_item().to_string()],
        )?;
        Ok(inserted == 1)
    }

    /// Whether this computer already has the notice, live or already handled.
    pub fn has_notice(&self, id: &str) -> Result<bool, rusqlite::Error> {
        self.conn.query_row("SELECT EXISTS(SELECT 1 FROM notices WHERE id = ?1)", params![id], |row| row.get(0))
    }

    /// The notices that are live, oldest first.
    pub fn live_notices(&self) -> Result<Vec<Notice>, rusqlite::Error> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, item_json FROM notices WHERE deleted = 0 ORDER BY rowid ASC")?;
        let rows = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)))?;
        let mut notices = Vec::new();
        for row in rows {
            let (id, json) = row?;
            if let Some(NoticeEntry::Live(notice)) = entry_of(&id, &json) {
                notices.push(notice);
            }
        }
        Ok(notices)
    }

    /// Deletes the notices that have expired, which every device does. Returns how many.
    pub fn delete_expired_notices(&self, now_ms: i64) -> Result<usize, rusqlite::Error> {
        let mut stmt = self
            .conn
            .prepare("SELECT id FROM notices WHERE deleted = 0 AND expires_at_ms <= ?1")?;
        let ids: Vec<String> = stmt
            .query_map(params![now_ms], |row| row.get::<_, String>(0))?
            .collect::<Result<_, _>>()?;
        for id in &ids {
            self.delete_notice(id, now_ms)?;
        }
        Ok(ids.len())
    }

    /// Deletes one notice for good, keeping the deletion so other devices learn of it.
    pub fn delete_notice(&self, id: &str, now_ms: i64) -> Result<(), rusqlite::Error> {
        let entry = NoticeEntry::Deleted {
            id: id.to_string(),
            at_ms: now_ms,
        };
        store_notice(&self.conn, &entry, None, true, None)
    }

    pub fn list_dirty_notices(&self) -> Result<Vec<DirtyNotice>, rusqlite::Error> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, item_json, remote_position FROM notices WHERE needs_sync = 1 ORDER BY rowid ASC")?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<i64>>(2)?,
            ))
        })?;
        let mut dirty = Vec::new();
        for row in rows {
            let (id, json, position) = row?;
            if let Some(entry) = entry_of(&id, &json) {
                dirty.push(DirtyNotice {
                    entry,
                    remote_position: position.and_then(|position| u64::try_from(position).ok()),
                });
            }
        }
        Ok(dirty)
    }

    /// Marks a notice as on the server, unless it changed here meanwhile.
    pub fn mark_notice_synced(
        &self,
        entry: &NoticeEntry,
        position: u64,
        scope: &str,
    ) -> Result<(), rusqlite::Error> {
        self.conn.execute(
            "UPDATE notices SET needs_sync = 0, remote_position = ?2, account_scope = ?3
             WHERE id = ?1 AND item_json = ?4",
            params![entry.id(), position as i64, scope, entry.to_item().to_string()],
        )?;
        Ok(())
    }
}

/// Merges the notices the server sent into the ones held here, inside the transaction that applies a pull.
pub(super) fn apply_remote_notices(
    conn: &Connection,
    scope: &str,
    pulled: &[(NoticeEntry, u64)],
) -> Result<(), rusqlite::Error> {
    for (remote, position) in pulled {
        let local = conn
            .query_row(
                "SELECT item_json FROM notices WHERE id = ?1",
                params![remote.id()],
                |row| row.get::<_, String>(0),
            )
            .optional()?
            .and_then(|json| entry_of(remote.id(), &json));
        let merged = match &local {
            Some(local) => local.reconcile(remote),
            None => remote.clone(),
        };
        let needs_sync = &merged != remote;
        store_notice(conn, &merged, Some(*position), needs_sync, Some(scope))?;
    }
    Ok(())
}

fn entry_of(id: &str, json: &str) -> Option<NoticeEntry> {
    let item = match serde_json::from_str::<serde_json::Value>(json) {
        Ok(item) => item,
        Err(err) => {
            eprintln!("yank: a stored notice could not be read: {err}");
            return None;
        }
    };
    match NoticeEntry::from_item(id, &item) {
        Ok(entry) => Some(entry),
        Err(reason) => {
            eprintln!("yank: a stored notice is malformed: {reason}");
            None
        }
    }
}

fn store_notice(
    conn: &Connection,
    entry: &NoticeEntry,
    remote_position: Option<u64>,
    needs_sync: bool,
    scope: Option<&str>,
) -> Result<(), rusqlite::Error> {
    let (deleted, expires_at_ms) = match entry {
        NoticeEntry::Live(notice) => (0, notice.expires_at_ms),
        NoticeEntry::Deleted { .. } => (1, 0),
    };
    conn.execute(
        "INSERT INTO notices (id, item_json, deleted, expires_at_ms, remote_position, needs_sync, account_scope)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
         ON CONFLICT(id) DO UPDATE SET
            item_json = excluded.item_json,
            deleted = excluded.deleted,
            expires_at_ms = excluded.expires_at_ms,
            remote_position = COALESCE(excluded.remote_position, notices.remote_position),
            needs_sync = excluded.needs_sync,
            account_scope = COALESCE(excluded.account_scope, notices.account_scope)",
        params![
            entry.id(),
            entry.to_item().to_string(),
            deleted,
            expires_at_ms,
            remote_position.map(|position| position as i64),
            needs_sync,
            scope,
        ],
    )?;
    Ok(())
}
