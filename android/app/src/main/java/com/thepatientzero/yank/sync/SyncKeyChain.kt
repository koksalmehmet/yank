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
     * and uploads a recovery key that is not on the server yet. Returns true when the key chain changed, so the
     * caller loads the configuration again. A network failure is skipped; the next sync tries again.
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
            uploadPendingRecovery(config)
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
            http.setRecovery(config.serverAddress, config.accountKeys, recoveryUpload(config.accountKeys.seed, recovery))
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
     * account that still uses its account key as the recovery key gets its first separate one. The new key is kept
     * before the call, so an answer that gets lost cannot leave the server on a key nobody holds. When the server
     * turns the change down, the earlier state is put back. The new key waits for the person in the vault.
     */
    suspend fun renewRecovery(config: StoredSyncConfig) {
        val first = !http.listDevices(config.serverAddress, config.accountKeys).recovery
        val recovery = SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH)
        val upload = recoveryUpload(config.accountKeys.seed, recovery)
        val earlier = vault.loadStoredRecovery()
        vault.setRecoveryState(recovery, confirmed = false, changed = true)
        try {
            if (first) {
                http.createRecovery(config.serverAddress, config.accountKeys, upload)
            } else {
                http.replaceRecovery(config.serverAddress, config.accountKeys, upload)
            }
        } catch (error: SyncHttpException) {
            vault.setRecoveryState(earlier, config.recoveryKeyConfirmed, config.recoveryKeyChanged)
            throw error
        }
    }

    /**
     * Removes [removedId] and changes the account key, so the removed device can no longer sign in even though
     * it knew the old key. Returns the names of devices that could not take the new key and must pair again.
     */
    suspend fun removeDevice(start: StoredSyncConfig, removedId: String): List<String> {
        var config = start
        if (maintain(config)) config = vault.loadConfig() ?: throw IllegalStateException(NOT_CONNECTED)
        val keys = config.accountKeys
        val address = config.serverAddress
        val pair = vault.wrapKeys()
        val list = registerWrapKey(config)
        check(list.epoch == keys.epoch) { KEY_CHANGE_RACE }
        check(keys.seed.size < SyncCrypto.SEED_LENGTH * SyncCrypto.KEY_CHAIN_MAX_KEYS) { KEY_CHAIN_FULL }
        val own = list.devices.firstOrNull { it.current } ?: throw IllegalStateException(NOT_CONNECTED)
        check(own.id != removedId) { REMOVE_OWN_DEVICE }
        check(list.devices.any { it.id == removedId }) { DEVICE_ALREADY_GONE }

        val epoch = keys.epoch + 1
        val newSeed = SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH)
        val recovery = SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH)
        val chain = keys.seed + newSeed
        val newKeys = SyncCrypto.deriveAccountKeys(chain)
        val ownThumbprint = http.deviceKeyThumbprint(address)
        val ownMac = decodeFixed(own.mac) ?: throw SyncCryptoException("This device has no valid entry on the server")
        val sender = ServerWrapSender(
            thumbprint = SyncCrypto.base64UrlEncode(ownThumbprint),
            wrapKey = SyncCrypto.base64UrlEncode(pair.publicKey),
            mac = SyncCrypto.base64UrlEncode(ownMac),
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
                SyncCrypto.base64UrlEncode(SyncCrypto.sealKeyWrap(newSeed, epoch, newKeys.accountId, entry.wrapKey, pair))
            }
            wraps.add(
                ServerRotationWrap(
                    id = device.id,
                    wrapKey = SyncCrypto.base64UrlEncode(entry.wrapKey),
                    mac = SyncCrypto.base64UrlEncode(mac),
                    sender = if (device.current) null else sender,
                    wrapped = wrapped,
                ),
            )
        }
        val rotation = ServerRotation(
            from = keys.epoch,
            to = epoch,
            remove = removedId,
            authority = SyncCrypto.base64UrlEncode(SyncCrypto.x25519PublicFromPrivate(newKeys.authorityKey)),
            recovery = recoveryUpload(chain, recovery),
            wraps = wraps,
            drop = dropped.map { it.id },
        )
        // A crash between sending and noting the result loses nothing: the next sync settles it.
        vault.saveNextRotation(chain, recovery)
        http.rotateAccount(address, keys, rotation)
        vault.completeRotation(chain, recovery)
        return dropped.map { it.name }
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

    private fun recoveryUpload(chain: ByteArray, recovery: ByteArray): ServerRecovery {
        val keys = SyncCrypto.recoveryKeys(recovery)
        return ServerRecovery(
            handle = SyncCrypto.base64UrlEncode(keys.handle),
            key = SyncCrypto.base64UrlEncode(SyncCrypto.x25519PublicFromPrivate(keys.authorityKey)),
            blob = SyncCrypto.base64UrlEncode(SyncCrypto.sealRecoveryBlob(chain, keys)),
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

    /** Takes the wrap of the next key epoch that another device made for this one. False when none waits. */
    private suspend fun collectWrap(config: StoredSyncConfig): Boolean {
        val address = config.serverAddress
        val keys = config.accountKeys
        val wrap = http.fetchWrap(address, keys) ?: return false
        if (wrap.epoch <= keys.epoch) {
            http.acknowledgeWrap(address, keys)
            return false
        }
        if (wrap.epoch != keys.epoch + 1) throw IllegalStateException(PAIR_AGAIN)
        val pair = vault.wrapKeys()
        val chain = try {
            val extended = keys.seed + openSentWrap(wrap, keys, pair)
            checkOwnMac(extended, config, pair)
            extended
        } catch (error: SyncCryptoException) {
            http.acknowledgeWrap(address, keys)
            throw IllegalStateException(WRAP_NOT_TRUSTED, error)
        }
        vault.saveChain(chain)
        http.acknowledgeWrap(address, keys)
        return true
    }

    /** Opens a wrap after checking that the sender is a device of this account, by the mac its entry carries. */
    private fun openSentWrap(wrap: ServerSelfWrap, keys: AccountKeys, pair: DeviceWrapKeys): ByteArray {
        val thumbprint = decodeFixed(wrap.sender.thumbprint)
        val senderKey = decodeFixed(wrap.sender.wrapKey)
        val senderMac = decodeFixed(wrap.sender.mac)
        if (thumbprint == null || senderKey == null || senderMac == null) throw SyncCryptoException("Invalid key wrap sender")
        val expected = SyncCrypto.deviceMac(
            dataKey = keys.dataKey,
            accountId = keys.accountId,
            thumbprint = thumbprint,
            wrapKey = senderKey,
            name = wrap.sender.name,
            kind = wrap.sender.kind,
        )
        if (!MessageDigest.isEqual(expected, senderMac)) throw SyncCryptoException("The key came from a device this account does not know")
        return SyncCrypto.openKeyWrap(SyncCrypto.base64UrlDecode(wrap.wrapped), wrap.epoch, keys.accountId, pair, senderKey)
    }

    /**
     * The rotating device made this device's entry with the new data key. Seeing that mac proves that the key
     * just opened is the one the account now uses.
     */
    private suspend fun checkOwnMac(chain: ByteArray, config: StoredSyncConfig, pair: DeviceWrapKeys) {
        val newKeys = SyncCrypto.deriveAccountKeys(chain)
        val list = http.listDevices(config.serverAddress, config.accountKeys)
        val own = list.devices.firstOrNull { it.current } ?: throw SyncCryptoException("This device has no entry on the server")
        val mac = decodeFixed(own.mac) ?: throw SyncCryptoException("This device's entry has no mac")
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
     * After a rotation that this device sent but did not see finish: adopts the new chain if the server is at the
     * next epoch and holds this device's entry made with the new key, and drops it otherwise.
     */
    private suspend fun settleRotation(config: StoredSyncConfig): Boolean {
        val next = vault.loadNextRotation() ?: return false
        val keys = config.accountKeys
        val list = http.listDevices(config.serverAddress, keys)
        val (chain, recovery) = next
        var adopted = false
        if (chain.size == keys.seed.size + SyncCrypto.SEED_LENGTH &&
            chain.copyOfRange(0, keys.seed.size).contentEquals(keys.seed) &&
            list.epoch == keys.epoch + 1
        ) {
            try {
                checkOwnMac(chain, config, vault.wrapKeys())
                vault.completeRotation(chain, recovery)
                adopted = true
            } catch (error: SyncCryptoException) {
                Log.w(TAG, "The unfinished key change did not reach the server: ${error.message}")
            }
        }
        if (!adopted) vault.discardNextRotation()
        return adopted
    }

    /** Uploads a recovery key that was made but did not reach the server, such as after a crash. */
    private suspend fun uploadPendingRecovery(config: StoredSyncConfig) {
        val recovery = vault.loadStoredRecovery() ?: return
        if (http.listDevices(config.serverAddress, config.accountKeys).recovery) return
        http.setRecovery(config.serverAddress, config.accountKeys, recoveryUpload(config.accountKeys.seed, recovery))
    }

    /**
     * The device's thumbprint and wrap key, when its mac is valid under the account's current data key and it
     * has collected the previous wrap. Null for a device that cannot be trusted to receive a new key.
     */
    private fun verifiedEntry(device: ServerDevice, keys: AccountKeys): DeviceEntry? {
        if (device.wrapPending) return null
        val thumbprint = decodeFixed(device.thumbprint) ?: return null
        val wrapKey = decodeFixed(device.wrapKey) ?: return null
        val mac = decodeFixed(device.mac) ?: return null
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

    private fun decodeFixed(text: String?): ByteArray? {
        if (text == null) return null
        val bytes = try {
            SyncCrypto.base64UrlDecode(text)
        } catch (error: SyncCryptoException) {
            return null
        }
        return bytes.takeIf { it.size == SyncCrypto.KEY_LENGTH }
    }

    private companion object {
        private const val TAG = "YankSyncKeyChain"
        private const val NOT_CONNECTED = "Sync is not connected."
        private const val KEY_CHANGE_RACE = "Another device is changing the account key. Try again in a moment."
        private const val KEY_CHAIN_FULL = "The account key has changed too many times. Use Change account key instead."
        private const val REMOVE_OWN_DEVICE = "This device cannot remove itself."
        private const val DEVICE_ALREADY_GONE = "That device is already gone."
        private const val PAIR_AGAIN = "This device missed a change of the account key. Pair it again."
        private const val WRAP_NOT_TRUSTED = "A new account key arrived that this device could not check."
        private const val NO_ACCOUNT_FOR_KEY = "No account was found for this key on this server."
    }
}
