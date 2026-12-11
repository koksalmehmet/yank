// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import com.thepatientzero.yank.sync.SyncCrypto
import java.io.File

/**
 * Where the files of Saved live on this phone: `saved/<record id>/<file name>`, where the file name is `text`,
 * `transcript` or `content`. A file here is the unsealed bytes; they are sealed only on the way to the server.
 */
class SavedFileStore(filesDir: File) {
    private val root: File = File(filesDir, ROOT_NAME).apply { mkdirs() }

    /** The path of a file of a record. It need not exist. */
    fun fileFor(id: String, name: String): File {
        require(ID_PATTERN.matches(id) && name in FILE_NAMES) { "Not a file of Saved: $id/$name" }
        return File(File(root, id), name)
    }

    /** Whether this phone holds the file with exactly this length and SHA-256 (lower case hex). */
    fun has(id: String, name: String, length: Long, sha256Hex: String): Boolean {
        val file = fileFor(id, name)
        if (!file.isFile || file.length() != length) return false
        return SyncCrypto.hexEncode(SyncCrypto.sha256File(file).first) == sha256Hex
    }

    /** Whether this phone holds the file at all. */
    fun exists(id: String, name: String): Boolean = fileFor(id, name).isFile

    /** Takes a downloaded, verified file. */
    fun receive(temp: File, id: String, name: String) {
        val destination = fileFor(id, name)
        destination.parentFile?.mkdirs()
        if (destination.exists()) destination.delete()
        if (!temp.renameTo(destination)) {
            temp.copyTo(destination, overwrite = true)
            temp.delete()
        }
    }

    /** Writes [bytes] as a file of a record. */
    fun write(id: String, name: String, bytes: ByteArray): File {
        val destination = fileFor(id, name)
        destination.parentFile?.mkdirs()
        destination.writeBytes(bytes)
        return destination
    }

    /** Removes every file of a record. */
    fun deleteAll(id: String) {
        File(root, id).takeIf { ID_PATTERN.matches(id) }?.deleteRecursively()
    }

    /** Removes every file of every record, as when the person clears the history. */
    fun deleteEverything() {
        root.listFiles()?.forEach { it.deleteRecursively() }
    }

    companion object {
        private const val ROOT_NAME = "saved"
        private val ID_PATTERN = Regex("[0-9a-f]{32}")
        private val FILE_NAMES = setOf(SavedRecord.FILE_TEXT, SavedRecord.FILE_TRANSCRIPT, SavedRecord.FILE_CONTENT)
    }
}
