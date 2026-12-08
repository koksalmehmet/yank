// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The `saved` collection on this computer: notes, pages, meetings and files. A record's files are kept in a
//! folder next to the database, named by the SHA-256 of what they hold, so two records with the same file share it.

use super::Storage;
use crate::sync::crypto::FileDescriptor;
use crate::sync::saved::SavedRecord;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

pub(super) const FILES_DIRECTORY: &str = "saved-files";
const PRIVATE_FILE_MODE: u32 = 0o600;

pub(super) const SCHEMA: &str = "
    CREATE TABLE IF NOT EXISTS saved (
        id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        record_json TEXT NOT NULL,
        files_json TEXT NOT NULL DEFAULT '{}',
        deleted INTEGER NOT NULL DEFAULT 0,
        newest_change_ms INTEGER NOT NULL DEFAULT 0,
        remote_position INTEGER,
        needs_sync INTEGER NOT NULL DEFAULT 0,
        account_scope TEXT
    );
";

/// A file a record carries, as this computer has it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocalFile {
    /// 64 lowercase hex digits of the file.
    pub sha256: String,
    pub length: u64,
    /// How the server holds it, once it is there. A change to the file clears this.
    #[serde(default)]
    pub descriptor: Option<FileDescriptor>,
}

pub type LocalFiles = BTreeMap<String, LocalFile>;

/// A record with its files and where the server's copy is.
#[derive(Debug, Clone, PartialEq)]
pub struct StoredSaved {
    pub record: SavedRecord,
    pub files: LocalFiles,
    pub remote_position: Option<u64>,
    /// Whether the server lacks a change made here.
    pub needs_sync: bool,
}

/// A record from the server, with how the server holds its files. Its files are on this computer already.
#[derive(Debug, Clone)]
pub struct PulledSaved {
    pub record: SavedRecord,
    pub files: BTreeMap<String, FileDescriptor>,
    pub position: u64,
}

impl Storage {
    /// The folder for the files of Saved records that belongs to the database at `database`.
    pub fn saved_files_dir_for(database: &Path) -> PathBuf {
        database
            .parent()
            .map_or_else(|| PathBuf::from(FILES_DIRECTORY), |parent| parent.join(FILES_DIRECTORY))
    }

    /// Keeps a record changed here, so it goes to the server. Its files stay as they are.
    pub fn save_record(&self, record: &SavedRecord) -> Result<(), rusqlite::Error> {
        store_saved(&self.conn, record, None, None, true, None)
    }

    /// Keeps a record with one file it carries, written to disk. Returns how the file is held here.
    pub fn save_record_with_file(
        &self,
        record: &SavedRecord,
        name: &str,
        bytes: &[u8],
    ) -> Result<LocalFile, String> {
        let file = self.write_saved_blob(bytes).map_err(|err| format!("could not keep the file: {err}"))?;
        let mut files = self
            .saved(&record.id)
            .map_err(|err| err.to_string())?
            .map(|stored| stored.files)
            .unwrap_or_default();
        files.insert(name.to_string(), file.clone());
        store_saved(&self.conn, record, Some(&files), None, true, None).map_err(|err| err.to_string())?;
        Ok(file)
    }

    /// Writes bytes to the files folder under their hash. Returns how they are held.
    pub fn write_saved_blob(&self, bytes: &[u8]) -> std::io::Result<LocalFile> {
        write_blob(&self.files_dir, bytes)
    }

    pub fn saved(&self, id: &str) -> Result<Option<StoredSaved>, rusqlite::Error> {
        self.conn
            .query_row(
                "SELECT record_json, files_json, remote_position, needs_sync FROM saved WHERE id = ?1",
                params![id],
                row_to_stored,
            )
            .optional()?
            .map(stored_or_error)
            .transpose()
    }

    /// The records that are not deleted, newest change first.
    pub fn live_saved(&self) -> Result<Vec<SavedRecord>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(
            "SELECT record_json, files_json, remote_position, needs_sync FROM saved WHERE deleted = 0
             ORDER BY newest_change_ms DESC",
        )?;
        let rows = stmt.query_map([], row_to_stored)?;
        let mut records = Vec::new();
        for row in rows {
            match stored_or_error(row?) {
                Ok(stored) => records.push(stored.record),
                Err(err) => eprintln!("yank: a Saved item could not be read: {err}"),
            }
        }
        Ok(records)
    }

    /// The bytes of one of a record's files, or `None` when this computer does not have them.
    pub fn saved_file(&self, id: &str, name: &str) -> Result<Option<Vec<u8>>, String> {
        let Some(path) = self.saved_file_path(id, name).map_err(|err| err.to_string())? else {
            return Ok(None);
        };
        match fs::read(&path) {
            Ok(bytes) => Ok(Some(bytes)),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(err) => Err(format!("could not read the file: {err}")),
        }
    }

    pub fn saved_file_path(&self, id: &str, name: &str) -> Result<Option<PathBuf>, rusqlite::Error> {
        Ok(self
            .saved(id)?
            .and_then(|stored| stored.files.get(name).map(|file| self.files_dir.join(&file.sha256)))
            .filter(|path| path.is_file()))
    }

    /// Deletes a record, keeping its change times so other devices learn of it.
    pub fn delete_saved(&self, id: &str, now_ms: i64) -> Result<(), rusqlite::Error> {
        let Some(mut stored) = self.saved(id)? else {
            return Ok(());
        };
        stored.record.delete(now_ms);
        store_saved(&self.conn, &stored.record, Some(&BTreeMap::new()), None, true, None)
    }

    pub fn list_dirty_saved(&self) -> Result<Vec<StoredSaved>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(
            "SELECT record_json, files_json, remote_position, needs_sync FROM saved WHERE needs_sync = 1 ORDER BY newest_change_ms ASC",
        )?;
        let rows = stmt.query_map([], row_to_stored)?;
        let mut dirty = Vec::new();
        for row in rows {
            match stored_or_error(row?) {
                Ok(stored) => dirty.push(stored),
                Err(err) => eprintln!("yank: a Saved item could not be read: {err}"),
            }
        }
        Ok(dirty)
    }

    /// Remembers how the server holds a file, so the next upload of the record does not send it again.
    pub fn set_saved_descriptor(&self, id: &str, name: &str, descriptor: FileDescriptor) -> Result<(), rusqlite::Error> {
        let Some(mut stored) = self.saved(id)? else {
            return Ok(());
        };
        if let Some(file) = stored.files.get_mut(name) {
            file.descriptor = Some(descriptor);
        }
        store_saved(&self.conn, &stored.record, Some(&stored.files), stored.remote_position, true, None)
    }

    /// Marks a record as on the server, unless it changed here meanwhile.
    pub fn mark_saved_synced(&self, record: &SavedRecord, position: u64, scope: &str) -> Result<(), rusqlite::Error> {
        self.conn.execute(
            "UPDATE saved SET needs_sync = 0, remote_position = ?2, account_scope = ?3
             WHERE id = ?1 AND newest_change_ms = ?4",
            params![record.id, position as i64, scope, record.newest_change_ms()],
        )?;
        Ok(())
    }

    /// Removes the files no record names any more. Run when Yank starts.
    pub fn collect_saved_files(&self) -> Result<usize, rusqlite::Error> {
        let mut referenced = HashSet::new();
        let mut stmt = self.conn.prepare("SELECT files_json FROM saved")?;
        for json in stmt.query_map([], |row| row.get::<_, String>(0))? {
            if let Ok(files) = serde_json::from_str::<LocalFiles>(&json?) {
                referenced.extend(files.into_values().map(|file| file.sha256));
            }
        }
        let Ok(entries) = fs::read_dir(&self.files_dir) else {
            return Ok(0);
        };
        let mut removed = 0;
        for entry in entries.filter_map(Result::ok) {
            let name = entry.file_name().to_string_lossy().into_owned();
            if referenced.contains(&name) {
                continue;
            }
            match fs::remove_file(entry.path()) {
                Ok(()) => removed += 1,
                Err(err) => eprintln!("yank: could not remove an unused Saved file: {err}"),
            }
        }
        Ok(removed)
    }
}

/// Writes bytes into `directory` under the hex SHA-256 of their content. Bytes that are there already are kept.
pub fn write_blob(directory: &Path, bytes: &[u8]) -> std::io::Result<LocalFile> {
    let sha256 = hex::encode(Sha256::digest(bytes));
    let path = directory.join(&sha256);
    if !path.is_file() {
        crate::config::ensure_private_dir(directory)?;
        let temporary = directory.join(format!("{sha256}.part"));
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(PRIVATE_FILE_MODE)
            .open(&temporary)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(&temporary, &path)?;
    }
    Ok(LocalFile {
        sha256,
        length: bytes.len() as u64,
        descriptor: None,
    })
}

/// Merges the records the server sent into the ones held here, inside the transaction that applies a pull.
pub(super) fn apply_remote_saved(conn: &Connection, scope: &str, pulled: &[PulledSaved]) -> Result<(), rusqlite::Error> {
    for incoming in pulled {
        let local = conn
            .query_row(
                "SELECT record_json, files_json, remote_position, needs_sync FROM saved WHERE id = ?1",
                params![incoming.record.id],
                row_to_stored,
            )
            .optional()?
            .map(stored_or_error)
            .transpose()?;
        let remote_files: LocalFiles = incoming
            .files
            .iter()
            .filter_map(|(name, descriptor)| {
                let sha256 = hex::encode(URL_SAFE_NO_PAD.decode(&descriptor.sha256).ok()?);
                Some((
                    name.clone(),
                    LocalFile {
                        sha256,
                        length: descriptor.length as u64,
                        descriptor: Some(descriptor.clone()),
                    },
                ))
            })
            .collect();
        let (merged, files) = match local {
            None => (incoming.record.clone(), remote_files.clone()),
            Some(local) => {
                let merged = SavedRecord::reconcile(&local.record, &incoming.record);
                // The files come with the side that changed last; an equal change keeps what is here.
                let remote_is_newer = incoming.record.newest_change_ms() > local.record.newest_change_ms();
                let files = if remote_is_newer && !remote_files.is_empty() {
                    remote_files.clone()
                } else if local.files.is_empty() {
                    remote_files.clone()
                } else {
                    local.files
                };
                (merged, files)
            }
        };
        let needs_sync = merged != incoming.record || files_differ(&files, &remote_files);
        store_saved(conn, &merged, Some(&files), Some(incoming.position), needs_sync, Some(scope))?;
    }
    Ok(())
}

fn files_differ(local: &LocalFiles, remote: &LocalFiles) -> bool {
    local.len() != remote.len()
        || local
            .iter()
            .any(|(name, file)| remote.get(name).is_none_or(|other| other.sha256 != file.sha256))
}

type Row = (String, String, Option<i64>, bool);

fn row_to_stored(row: &rusqlite::Row<'_>) -> rusqlite::Result<Row> {
    Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
}

fn stored_or_error((record_json, files_json, position, needs_sync): Row) -> Result<StoredSaved, rusqlite::Error> {
    let invalid = |err: serde_json::Error| rusqlite::Error::FromSqlConversionFailure(0, rusqlite::types::Type::Text, Box::new(err));
    Ok(StoredSaved {
        record: serde_json::from_str(&record_json).map_err(invalid)?,
        files: serde_json::from_str(&files_json).map_err(invalid)?,
        remote_position: position.and_then(|position| u64::try_from(position).ok()),
        needs_sync,
    })
}

/// Writes a record. `files` and `remote_position` that are `None` keep what the row holds.
fn store_saved(
    conn: &Connection,
    record: &SavedRecord,
    files: Option<&LocalFiles>,
    remote_position: Option<u64>,
    needs_sync: bool,
    scope: Option<&str>,
) -> Result<(), rusqlite::Error> {
    let record_json = serde_json::to_string(record)
        .map_err(|err| rusqlite::Error::ToSqlConversionFailure(Box::new(err)))?;
    let files_json = files
        .map(serde_json::to_string)
        .transpose()
        .map_err(|err| rusqlite::Error::ToSqlConversionFailure(Box::new(err)))?;
    conn.execute(
        "INSERT INTO saved (id, kind, record_json, files_json, deleted, newest_change_ms, remote_position, needs_sync, account_scope)
         VALUES (?1, ?2, ?3, COALESCE(?4, '{}'), ?5, ?6, ?7, ?8, ?9)
         ON CONFLICT(id) DO UPDATE SET
            kind = excluded.kind,
            record_json = excluded.record_json,
            files_json = COALESCE(?4, saved.files_json),
            deleted = excluded.deleted,
            newest_change_ms = excluded.newest_change_ms,
            remote_position = COALESCE(excluded.remote_position, saved.remote_position),
            needs_sync = excluded.needs_sync,
            account_scope = COALESCE(excluded.account_scope, saved.account_scope)",
        params![
            record.id,
            record.kind,
            record_json,
            files_json,
            record.is_deleted(),
            record.newest_change_ms(),
            remote_position.map(|position| position as i64),
            needs_sync,
            scope,
        ],
    )?;
    Ok(())
}
