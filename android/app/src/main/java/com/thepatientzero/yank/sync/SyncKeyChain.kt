// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.util.Log
import com.thepatientzero.yank.data.StoredSyncConfig
import com.thepatientzero.yank.data.SyncSeedVault
import kotlinx.coroutines.CancellationException
import java.io.IOException
import java.security.MessageDigest

/** A recovery key's chain, with the key that signs a device in with it. */
class RecoveredChain(val chain: ByteArray, val authorityKey: ByteArray)

/**
 * The account key chain: collecting a key that another device sent, keeping this device's wrap key on the
 * server, changing the key when a device is removed, and opening an account with its recovery key.
 * Callers hold the sync lock, so one of these runs at a time.
 */
class SyncKeyChain(
    private val http: SyncHttpClient,
    private val vault: SyncSeedVault,
) {
    /**
     * Settles an unfinished rotation, collects a waiting wrap, makes sure the server holds this device's wrap key
     * and puts an unconfirmed recovery key in order with the server. Returns true when the key chain or the recovery
     * state changed, so the caller loads the configuration again. A network failure is skipped; the next sync tries again.
     */
    suspend fun maintain(start: StoredSyncConfig): Boolean {
        var changed = false
        try {
            var config = start
            if (settleRotation(config)) {
                changed = true
                config = vault.loadConfig() ?: return true
            }
            if (collectWrap(config)) {
                changed = true
                config = vault.loadConfig() ?: return true
            }
            registerWrapKey(config)
            if (settleRecoveryKey(config)) changed = true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: SyncHttpException) {
            throw error
        } catch (error: IOException) {
            Log.w(TAG, "Could not check the account key yet: ${error.message}")
        }
        return changed
    }

    /** Gives a new account its own recovery key. Returns it, or null when the server did not take it. */
    suspend fun establishRecovery(config: StoredSyncConfig): ByteArray? {
        val recovery = SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH)
        vault.savePendingRecovery(recovery)
        try {
            http.setRecovery(config.serverAddress, config.accountKeys, recoveryUpload(config.accountKeys, recovery))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: IOException) {
            Log.w(TAG, "Could not store the recovery key: ${error.message}")
            vault.discardPendingRecovery()
            return null
        }
        return recovery
    }

    /**
     * Makes a new recovery key. An account that has a separate one swaps it, and the old one stops working. An
     * account that still uses its account key as the recovery key gets its first separate one. The new key waits
     * for the person in the vault. This device first collects any newer account key and checks that its own key
     * chain is the newest, so it cannot put an old chain back into the recovery data; when another device changes
     * the key in between, it collects again and tries once more.
     */
    suspend fun renewRecovery(start: StoredSyncConfig) {
        var config = start
        for (attempt in 1..RENEW_ATTEMPTS) {
            val (current, list) = collectAndCheck(config)
            config = current
            try {
                storeRecovery(config, replaceAtEpoch = list.epoch.takeIf { list.recovery })
                return
            } catch (error: SyncHttpException) {
                if (error.errorCode != EPOCH_MISMATCH || attempt == RENEW_ATTEMPTS) throw error
            }
        }
    }

    /**
     * Collects any newer account key that waits for this device and checks that this device's own entry carries a mac
     * under the newest data key, so the key chain held here is the newest. Returns the configuration to go on with.
     * Throws when the chain is behind, which a short wait mends.
     */
    suspend fun ensureCurrent(start: StoredSyncConfig): StoredSyncConfig = collectAndCheck(start).first

    private suspend fun collectAndCheck(start: StoredSyncConfig): Pair<StoredSyncConfig, ServerDeviceList> {
        var config = start
        if (maintain(config)) config = vault.loadConfig() ?: throw IllegalStateException(NOT_CONNECTED)
        val list = registerWrapKey(config)
        requireNewestKey(config, vault.wrapKeys(), list)
        return config to list
    }

    /** The entry of this device in [list], when its mac proves that the key chain held here is the newest. */
    private suspend fun requireNewestKey(config: StoredSyncConfig, pair: DeviceWrapKeys, list: ServerDeviceList): ServerDevice {
        val keys = config.accountKeys
        val own = list.devices.firstOrNull { it.current } ?: throw IllegalStateException(NOT_CONNECTED)
        val ownMac = SyncCrypto.deviceMac(
            keys.dataKey,
            keys.accountId,
            http.deviceKeyThumbprint(config.serverAddress),
            pair.publicKey,
            own.name,
            own.kind,
        )
        check(decodeFixed(own.mac, SyncCrypto.KEY_LENGTH)?.let { MessageDigest.isEqual(it, ownMac) } == true) { CATCHING_UP }
        return own
    }

    /**
     * Makes a recovery key and stores it on the server, as the first one of the account when [replaceAtEpoch] is null,
     * and otherwise in place of the old one, for the chain of that epoch. The new key is kept before the call, so an
     * answer that gets lost cannot leave the server on a key nobody holds. When the write fails, the new key is kept
     * only if the server holds it, and the earlier state is put back otherwise.
     */
    private suspend fun storeRecovery(config: StoredSyncConfig, replaceAtEpoch: Int?) {
        val recovery = SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH)
        try {
            val upload = recoveryUpload(config.accountKeys, recovery)
            val earlier = heldRecovery()
            vault.setRecoveryState(recovery, confirmed = false)
            try {
                if (replaceAtEpoch == null) {
                    http.createRecovery(config.serverAddress, config.accountKeys, upload)
                } else {
                    http.replaceRecovery(config.serverAddress, config.accountKeys, upload, replaceAtEpoch)
                }
            } catch (error: IOException) {
                restoreUnlessServerHolds(config, recovery, earlier)
                throw error
            }
        } finally {
            recovery.fill(0)
        }
    }

    /** The recovery key kept for the person, and whether they have confirmed saving it. */
    private class RecoveryState(val key: ByteArray?, val confirmed: Boolean)

    private fun heldRecovery(): RecoveryState = RecoveryState(vault.loadStoredRecovery(), vault.loadConfig()?.recoveryKeyConfirmed == true)

    /**
     * After a write of recovery data that failed or whose answer is unknown: asks the server for its recovery handle.
     * The new [pending] key stays only when that is its handle; otherwise the server never took it and [earlier] is
     * put back. Offline, nothing changes here and [maintain] settles it at the next sync.
     */
    private suspend fun restoreUnlessServerHolds(config: StoredSyncConfig, pending: ByteArray, earlier: RecoveryState) {
        val held = try {
            http.listDevices(config.serverAddress, config.accountKeys).recoveryData?.handle
        } catch (error: IOException) {
            Log.w(TAG, "Could not ask which recovery key the server holds: ${error.message}")
            return
        }
        if (held != handleOf(pending)) vault.setRecoveryState(earlier.key, earlier.confirmed)
    }

    private fun handleOf(recovery: ByteArray): String = SyncCrypto.base64UrlEncode(SyncCrypto.recoveryKeys(recovery).handle)

    /**
     * Removes [removedId] and changes the account key, so the removed device can no longer sign in even though
     * it knew the old key. The recovery key changes too: a removed device may still hold the old one, which would
     * sign it back in. This device makes a new recovery key before it sends the change and keeps it in the vault
     * until the person has saved it. An account that has no separate recovery key yet gets one first, as the server
     * needs recovery data to change the key. Returns the names of devices that could not take the new key and must pair again.
     */
    suspend fun removeDevice(start: StoredSyncConfig, removedId: String): List<String> {
        var config = start
        if (maintain(config)) config = vault.loadConfig() ?: throw IllegalStateException(NOT_CONNECTED)
        val keys = config.accountKeys
        val address = config.serverAddress
        val pair = vault.wrapKeys()
        var list = registerWrapKey(config)
        // This device's entry carries a mac under the newest data key only if the key chain here is the newest.
        val own = requireNewestKey(config, pair, list)
        check(own.id != removedId) { REMOVE_OWN_DEVICE }
        check(list.devices.any { it.id == removedId }) { DEVICE_ALREADY_GONE }
        val ownThumbprint = http.deviceKeyThumbprint(address)
        if (list.recoveryData == null) {
            try {
                storeRecovery(config, replaceAtEpoch = null)
            } catch (error: SyncHttpException) {
                // Another device made the first recovery data meanwhile; the state is back as it was, and this goes on with theirs.
                if (error.statusCode != HTTP_CONFLICT || error.errorCode != EXISTS) throw error
            }
            list = http.listDevices(address, keys)
        }
        val recoveryData = list.recoveryData ?: throw SyncCryptoException(RECOVERY_NOT_TRUSTED)
        checkStoredRecovery(recoveryData, keys)

        val epoch = list.epoch + 1
        // A full chain slides: the key after the first is dropped, and the records only it opens are written again first.
        val slides = keys.seed.size == SyncCrypto.SEED_LENGTH * SyncCrypto.KEY_CHAIN_MAX_KEYS
        val resealed = HashMap<String, Long>()
        if (slides) resealDroppedRecords(address, keys, resealed)
        val chain = SyncCrypto.nextChain(keys.seed, SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH))
        val newKeys = SyncCrypto.deriveAccountKeys(chain)
        val recovery = SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH)
        try {
            val sender = ServerWrapSender(
                thumbprint = SyncCrypto.base64UrlEncode(ownThumbprint),
                wrapKey = SyncCrypto.base64UrlEncode(pair.publicKey),
                // The mac of this device's entry under the data key of every key of the new chain but the last, by position.
                macs = SyncCrypto.chainDataKeys(chain).dropLast(1).map { dataKey ->
                    SyncCrypto.base64UrlEncode(
                        SyncCrypto.deviceMac(dataKey, keys.accountId, ownThumbprint, pair.publicKey, own.name, own.kind),
                    )
                },
                name = own.name,
                kind = own.kind,
            )
            val wraps = ArrayList<ServerRotationWrap>()
            val dropped = ArrayList<ServerDevice>()
            for (device in list.devices) {
                if (device.id == removedId) continue
                val entry = if (device.current) {
                    DeviceEntry(ownThumbprint, pair.publicKey)
                } else {
                    verifiedEntry(device, keys)
                }
                if (entry == null) {
                    dropped.add(device)
                    continue
                }
                val mac = SyncCrypto.deviceMac(
                    dataKey = newKeys.dataKey,
                    accountId = newKeys.accountId,
                    thumbprint = entry.thumbprint,
                    wrapKey = entry.wrapKey,
                    name = device.name,
                    kind = device.kind,
                )
                val wrapped = if (device.current) {
                    ""
                } else {
                    SyncCrypto.base64UrlEncode(SyncCrypto.sealKeyWrap(chain, epoch, newKeys.accountId, entry.wrapKey, pair))
                }
                wraps.add(
                    ServerRotationWrap(
                        id = device.id,
                        wrapKey = SyncCrypto.base64UrlEncode(entry.wrapKey),
                        mac = SyncCrypto.base64UrlEncode(mac),
                        wrapped = wrapped,
                    ),
                )
            }
            // The second pass fetches only the records that were added or changed since the first.
            if (slides) resealDroppedRecords(address, keys, resealed)
            val rotation = ServerRotation(
                from = list.epoch,
                to = epoch,
                remove = removedId,
                authority = SyncCrypto.base64UrlEncode(SyncCrypto.x25519PublicFromPrivate(newKeys.authorityKey)),
                // The new recovery key, with the new chain sealed to its seal key and a mac under the new data key.
                recovery = recoveryUpload(newKeys, recovery),
                sender = sender,
                wraps = wraps,
                drop = dropped.map { it.id },
            )
            val earlier = heldRecovery()
            // A crash between sending and noting the result loses nothing: the next sync settles it.
            vault.saveNextRotation(chain)
            vault.setRecoveryState(recovery, confirmed = false)
            try {
                http.rotateAccount(address, keys, rotation)
            } catch (error: IOException) {
                restoreUnlessServerHolds(config, recovery, earlier)
                throw error
            }
            vault.saveChain(chain)
            return dropped.map { it.name }
        } finally {
            chain.fill(0)
            recovery.fill(0)
        }
    }

    /**
     * A chain of 16 keys drops the key after the first one at the next rotation, and with it that key's data key.
     * This writes every record that only that data key opens again under the newest data key, before the rotation
     * is sent. The pass keeps no state on disk: after a crash it starts again, and a record it already wrote back
     * opens under the newest key and is left alone. [settled] holds the position of each record seen to be safe,
     * so a second pass fetches only records that were added or changed since. A record that another device writes
     * under the dropped key after the last pass, or that opens under no key, is unreadable once the key is gone; a
     * device that holds its plaintext writes it again at its next sync.
     */
    private suspend fun resealDroppedRecords(address: String, keys: AccountKeys, settled: MutableMap<String, Long>) {
        // The data keys run newest first, so the key after the first one is the second from the end.
        val droppedIndex = keys.dataKeys.size - 2
        var after: String? = null
        do {
            val page = http.listRecords(address, keys, after)
            for (entry in page.records) {
                val name = entry.collection + "/" + entry.id
                if (settled[name] == entry.position) continue
                val position = resealIfSealedUnderDroppedKey(address, keys, entry, droppedIndex)
                if (position != null) settled[name] = position else settled.remove(name)
            }
            after = if (page.more) page.next else null
        } while (after != null)
    }

    /**
     * Writes the record back under the newest data key if only the dropped key opens it. Returns the position the
     * record has afterwards, or null if it is gone, was changed by another device meanwhile or opens under no key.
     */
    private suspend fun resealIfSealedUnderDroppedKey(
        address: String,
        keys: AccountKeys,
        entry: RecordInventoryEntry,
        droppedIndex: Int,
    ): Long? {
        val record = try {
            http.getRecord(address, keys, entry.collection, entry.id)
        } catch (error: SyncHttpException) {
            if (error.statusCode == HTTP_NOT_FOUND) return null
            throw error
        }
        val (recordId, salt, ciphertext) = try {
            Triple(
                SyncCrypto.hexDecode(record.id),
                SyncCrypto.base64UrlDecode(record.salt),
                SyncCrypto.base64UrlDecode(record.ciphertext),
            )
        } catch (error: SyncCryptoException) {
            return null
        }
        for ((index, dataKey) in keys.dataKeys.withIndex()) {
            val plain = try {
                SyncCrypto.openRecord(salt, ciphertext, keys.accountId, dataKey, record.collection, recordId)
            } catch (error: SyncCryptoException) {
                continue
            }
            try {
                if (index != droppedIndex) return record.position
                val sealed = SyncCrypto.sealRecord(plain, keys.accountId, keys.dataKey, record.collection, recordId)
                return try {
                    http.putRecord(address, keys, record.collection, record.id, sealed.writeSalt, sealed.ciphertext, record.position)
                } catch (error: SyncHttpException) {
                    if (error.statusCode == HTTP_PRECONDITION_FAILED || error.statusCode == HTTP_CONFLICT) null else throw error
                }
            } finally {
                plain.fill(0)
            }
        }
        return null
    }

    /**
     * Checks the recovery data the server holds against its mac under this device's data key, so a server cannot pass
     * off recovery data of its own before the key changes.
     */
    private fun checkStoredRecovery(data: ServerRecoveryData, keys: AccountKeys) {
        val handle = decodeFixed(data.handle, RECOVERY_HANDLE_LENGTH)
        val authority = decodeFixed(data.key, SyncCrypto.KEY_LENGTH)
        val sealKey = decodeFixed(data.sealKey, SyncCrypto.KEY_LENGTH)
        val mac = decodeFixed(data.mac, SyncCrypto.KEY_LENGTH)
        if (handle == null || authority == null || sealKey == null || mac == null) throw SyncCryptoException(RECOVERY_NOT_TRUSTED)
        val stored = SyncCrypto.recoveryMac(keys.dataKey, keys.accountId, handle, authority, sealKey)
        if (!MessageDigest.isEqual(stored, mac)) throw SyncCryptoException(RECOVERY_NOT_TRUSTED)
    }

    /**
     * The key chain that [recovery] opens on the server, with the key that signs this device in. Null when no
     * account has this recovery key, which is the case for an account whose recovery key is its account key.
     */
    suspend fun recoveredChain(address: String, recovery: ByteArray): RecoveredChain? {
        val keys = SyncCrypto.recoveryKeys(recovery)
        val stored = http.fetchRecoveryBlob(address, keys.handle) ?: return null
        val chain = SyncCrypto.openRecoveryBlob(SyncCrypto.base64UrlDecode(stored.blob), keys)
        val account = SyncCrypto.hexDecode(stored.account)
        if (!MessageDigest.isEqual(SyncCrypto.deriveAccountKeys(chain).accountId, account)) {
            throw IllegalStateException(NO_ACCOUNT_FOR_KEY)
        }
        return RecoveredChain(chain, keys.authorityKey)
    }

    private class DeviceEntry(val thumbprint: ByteArray, val wrapKey: ByteArray)

    /** The recovery data of [recovery] for the account's current key chain, with its mac under the current data key. */
    private fun recoveryUpload(keys: AccountKeys, recovery: ByteArray): ServerRecovery {
        val recoveryKeys = SyncCrypto.recoveryKeys(recovery)
        val authority = recoveryKeys.authorityPublicKey
        return ServerRecovery(
            handle = SyncCrypto.base64UrlEncode(recoveryKeys.handle),
            key = SyncCrypto.base64UrlEncode(authority),
            sealKey = SyncCrypto.base64UrlEncode(recoveryKeys.sealPublicKey),
            mac = SyncCrypto.base64UrlEncode(
                SyncCrypto.recoveryMac(keys.dataKey, keys.accountId, recoveryKeys.handle, authority, recoveryKeys.sealPublicKey),
            ),
            blob = SyncCrypto.base64UrlEncode(SyncCrypto.sealRecoveryBlob(keys.seed, recoveryKeys.handle, recoveryKeys.sealPublicKey)),
        )
    }

    /** Makes sure the server holds this device's wrap key with a mac that the account's data key vouches for. */
    private suspend fun registerWrapKey(config: StoredSyncConfig): ServerDeviceList {
        val pair = vault.wrapKeys()
        val address = config.serverAddress
        val keys = config.accountKeys
        val list = http.listDevices(address, keys)
        val own = list.devices.firstOrNull { it.current } ?: throw SyncHttpException(statusCode = 404, errorCode = "not-found")
        if (own.wrapKey == SyncCrypto.base64UrlEncode(pair.publicKey) && own.mac != null) return list
        val mac = SyncCrypto.deviceMac(
            dataKey = keys.dataKey,
            accountId = keys.accountId,
            thumbprint = http.deviceKeyThumbprint(address),
            wrapKey = pair.publicKey,
            name = own.name,
            kind = own.kind,
        )
        http.setWrapKey(address, keys, pair.publicKey, mac, SyncCrypto.deviceRef(vault.deviceIdBytes()))
        return http.listDevices(address, keys)
    }

    /** Takes the wrap of a newer key chain that another device made for this one. False when none waits. */
    private suspend fun collectWrap(config: StoredSyncConfig): Boolean {
        val address = config.serverAddress
        val keys = config.accountKeys
        val wrap = http.fetchWrap(address, keys) ?: return false
        val pair = vault.wrapKeys()
        val chain = try {
            openSentWrap(wrap, keys, pair)?.also { checkOwnMac(it, config, pair) }
        } catch (error: SyncCryptoException) {
            http.acknowledgeWrap(address, keys)
            throw IllegalStateException(WRAP_NOT_TRUSTED, error)
        }
        if (chain != null) vault.saveChain(chain)
        http.acknowledgeWrap(address, keys)
        return chain != null
    }

    /**
     * Opens a wrap and returns its chain, or null when it is to be acknowledged and ignored: a chain that does not
     * start with this account's first key, which only a holder of the account's seed could make, or one that holds
     * nothing newer than this device's newest key, such as a wrap sent again. Only then does a newest key that
     * the chain lacks mean that this device left more than a dozen rotations behind, so it pairs again. The sender
     * is checked by position: its mac under the data key of the key where this device's newest key sits in the new
     * chain must match what that key makes over the sender's entry.
     */
    private fun openSentWrap(wrap: ServerSelfWrap, keys: AccountKeys, pair: DeviceWrapKeys): ByteArray? {
        val thumbprint = decodeFixed(wrap.sender.thumbprint, SyncCrypto.KEY_LENGTH)
        val senderKey = decodeFixed(wrap.sender.wrapKey, SyncCrypto.KEY_LENGTH)
        if (thumbprint == null || senderKey == null) throw SyncCryptoException("Invalid key wrap sender")
        val chain = SyncCrypto.openKeyWrap(SyncCrypto.base64UrlDecode(wrap.wrapped), wrap.epoch, keys.accountId, pair, senderKey)
        val received = SyncCrypto.chainKeys(chain)
        val held = SyncCrypto.chainKeys(keys.seed)
        if (!MessageDigest.isEqual(received.first(), held.first())) return null
        if (received.all { key -> held.any { MessageDigest.isEqual(it, key) } }) return null
        if (wrap.sender.macs.size != received.size - 1) throw SyncCryptoException("Invalid key wrap sender")
        val position = received.indexOfFirst { it.contentEquals(held.last()) }
        if (position < 0) throw IllegalStateException(PAIR_AGAIN)
        if (position == received.lastIndex) return null
        val senderMac = decodeFixed(wrap.sender.macs[position], SyncCrypto.KEY_LENGTH)
            ?: throw SyncCryptoException("Invalid key wrap sender")
        val expected = SyncCrypto.deviceMac(
            dataKey = keys.dataKey,
            accountId = keys.accountId,
            thumbprint = thumbprint,
            wrapKey = senderKey,
            name = wrap.sender.name,
            kind = wrap.sender.kind,
        )
        if (!MessageDigest.isEqual(expected, senderMac)) throw SyncCryptoException("The key came from a device this account does not know")
        if (!continuesHeldChain(received.take(position + 1), held)) {
            throw SyncCryptoException("The new key chain does not continue this account's")
        }
        return chain
    }

    /** True when [received] starts with the first held key and every key of it is a held key, in the order held. */
    private fun continuesHeldChain(received: List<ByteArray>, held: List<ByteArray>): Boolean {
        if (received.isEmpty() || !received.first().contentEquals(held.first())) return false
        var next = 0
        for (key in received) {
            val index = (next until held.size).firstOrNull { held[it].contentEquals(key) } ?: return false
            next = index + 1
        }
        return true
    }

    /**
     * The rotating device made this device's entry with the new data key. Seeing that mac proves that the key
     * just opened is the one the account now uses.
     */
    private suspend fun checkOwnMac(chain: ByteArray, config: StoredSyncConfig, pair: DeviceWrapKeys) {
        val newKeys = SyncCrypto.deriveAccountKeys(chain)
        val list = http.listDevices(config.serverAddress, config.accountKeys)
        val own = list.devices.firstOrNull { it.current } ?: throw SyncCryptoException("This device has no entry on the server")
        val mac = decodeFixed(own.mac, SyncCrypto.KEY_LENGTH) ?: throw SyncCryptoException("This device's entry has no mac")
        val expected = SyncCrypto.deviceMac(
            dataKey = newKeys.dataKey,
            accountId = newKeys.accountId,
            thumbprint = http.deviceKeyThumbprint(config.serverAddress),
            wrapKey = pair.publicKey,
            name = own.name,
            kind = own.kind,
        )
        if (!MessageDigest.isEqual(expected, mac)) throw SyncCryptoException("The new key was not made for this device")
    }

    /**
     * After a rotation that this device sent but did not see finish: adopts the new chain if the server holds this
     * device's entry made with the new key, and drops it otherwise.
     */
    private suspend fun settleRotation(config: StoredSyncConfig): Boolean {
        val chain = vault.loadNextRotation() ?: return false
        var adopted = false
        val held = SyncCrypto.chainKeys(config.accountKeys.seed)
        val next = SyncCrypto.chainKeys(chain)
        // A rotation appends one key to the chain this device held, so that key sits second to last in the new one.
        if (next.size >= 2 && next[next.size - 2].contentEquals(held.last())) {
            try {
                checkOwnMac(chain, config, vault.wrapKeys())
                vault.saveChain(chain)
                adopted = true
            } catch (error: SyncCryptoException) {
                Log.w(TAG, "The unfinished key change did not reach the server: ${error.message}")
            }
        }
        if (!adopted) vault.discardNextRotation()
        return adopted
    }

    /**
     * Puts the recovery key that waits for the person in order with the server, such as after a crash. When the account
     * has no recovery data, the key is uploaded. When the server holds recovery data with another handle, the key opens
     * nothing and is forgotten, so the person is never asked to save a key the server does not hold. Returns true when
     * the key was forgotten.
     */
    private suspend fun settleRecoveryKey(config: StoredSyncConfig): Boolean {
        val recovery = vault.loadStoredRecovery() ?: return false
        try {
            val list = http.listDevices(config.serverAddress, config.accountKeys)
            if (!list.recovery) {
                http.setRecovery(config.serverAddress, config.accountKeys, recoveryUpload(config.accountKeys, recovery))
                return false
            }
            val held = list.recoveryData?.handle ?: return false
            if (held == handleOf(recovery)) return false
            vault.setRecoveryState(null, confirmed = true)
            return true
        } finally {
            recovery.fill(0)
        }
    }

    /**
     * The device's thumbprint and wrap key, when its mac is valid under the account's current data key. Null for
     * a device that has no wrap key or whose mac does not hold, which cannot be trusted to receive a new key.
     */
    private fun verifiedEntry(device: ServerDevice, keys: AccountKeys): DeviceEntry? {
        val thumbprint = decodeFixed(device.thumbprint, SyncCrypto.KEY_LENGTH) ?: return null
        val wrapKey = decodeFixed(device.wrapKey, SyncCrypto.KEY_LENGTH) ?: return null
        val mac = decodeFixed(device.mac, SyncCrypto.KEY_LENGTH) ?: return null
        val expected = SyncCrypto.deviceMac(
            dataKey = keys.dataKey,
            accountId = keys.accountId,
            thumbprint = thumbprint,
            wrapKey = wrapKey,
            name = device.name,
            kind = device.kind,
        )
        return if (MessageDigest.isEqual(expected, mac)) DeviceEntry(thumbprint, wrapKey) else null
    }

    private fun decodeFixed(text: String?, length: Int): ByteArray? {
        if (text == null) return null
        val bytes = try {
            SyncCrypto.base64UrlDecode(text)
        } catch (error: SyncCryptoException) {
            return null
        }
        return bytes.takeIf { it.size == length }
    }

    private companion object {
        private const val TAG = "YankSyncKeyChain"
        private const val NOT_CONNECTED = "Sync is not connected."
        private const val CATCHING_UP = "Sync is catching up. Try again in a moment."
        private const val EPOCH_MISMATCH = "epoch-mismatch"
        private const val EXISTS = "exists"
        private const val RENEW_ATTEMPTS = 2
        private const val RECOVERY_HANDLE_LENGTH = 16
        private const val HTTP_NOT_FOUND = 404
        private const val HTTP_CONFLICT = 409
        private const val HTTP_PRECONDITION_FAILED = 412
        private const val PAIR_AGAIN = "This device missed too many changes of the account key. Pair it again."
        private const val RECOVERY_NOT_TRUSTED = "The recovery key data on the server could not be checked."
        private const val REMOVE_OWN_DEVICE = "This device cannot remove itself."
        private const val DEVICE_ALREADY_GONE = "That device is already gone."
        private const val WRAP_NOT_TRUSTED = "A new account key arrived that this device could not check."
        private const val NO_ACCOUNT_FOR_KEY = "No account was found for this key on this server."
    }
}
