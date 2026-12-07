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
     * for the person in the vault.
     */
    suspend fun renewRecovery(config: StoredSyncConfig) {
        storeRecovery(config, first = !http.listDevices(config.serverAddress, config.accountKeys).recovery)
    }

    /**
     * Makes a recovery key and stores it on the server, as the first one of the account or in place of the old one.
     * The new key is kept before the call, so an answer that gets lost cannot leave the server on a key nobody
     * holds. When the server turns the change down, the earlier state is put back.
     */
    private suspend fun storeRecovery(config: StoredSyncConfig, first: Boolean) {
        val recovery = SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH)
        val upload = recoveryUpload(config.accountKeys, recovery)
        val earlier = vault.loadStoredRecovery()
        vault.setRecoveryState(recovery, confirmed = false)
        try {
            if (first) {
                http.createRecovery(config.serverAddress, config.accountKeys, upload)
            } else {
                http.replaceRecovery(config.serverAddress, config.accountKeys, upload)
            }
        } catch (error: SyncHttpException) {
            vault.setRecoveryState(earlier, config.recoveryKeyConfirmed)
            throw error
        }
    }

    /**
     * Removes [removedId] and changes the account key, so the removed device can no longer sign in even though
     * it knew the old key. The recovery key does not change: the new chain is sealed again to its seal key, which
     * the account's data key vouches for. An account that has none yet gets its recovery key first, in the same
     * action; it waits for the person in the vault. Returns the names of devices that could not take the new key
     * and must pair again.
     */
    suspend fun removeDevice(start: StoredSyncConfig, removedId: String): List<String> {
        var config = start
        if (maintain(config)) config = vault.loadConfig() ?: throw IllegalStateException(NOT_CONNECTED)
        val keys = config.accountKeys
        val address = config.serverAddress
        val pair = vault.wrapKeys()
        var list = registerWrapKey(config)
        check(list.epoch == keys.epoch) { KEY_CHANGE_RACE }
        check(keys.seed.size < SyncCrypto.SEED_LENGTH * SyncCrypto.KEY_CHAIN_MAX_KEYS) { KEY_CHAIN_FULL }
        check(list.devices.firstOrNull { it.current }?.id != removedId) { REMOVE_OWN_DEVICE }
        check(list.devices.any { it.id == removedId }) { DEVICE_ALREADY_GONE }
        if (list.recoveryData == null) {
            storeRecovery(config, first = true)
            list = http.listDevices(address, keys)
        }
        val recoveryData = list.recoveryData ?: throw SyncCryptoException(RECOVERY_NOT_TRUSTED)
        val own = list.devices.firstOrNull { it.current } ?: throw IllegalStateException(NOT_CONNECTED)

        val epoch = keys.epoch + 1
        val chain = keys.seed + SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH)
        val newKeys = SyncCrypto.deriveAccountKeys(chain)
        val ownThumbprint = http.deviceKeyThumbprint(address)
        val sender = ServerWrapSender(
            thumbprint = SyncCrypto.base64UrlEncode(ownThumbprint),
            wrapKey = SyncCrypto.base64UrlEncode(pair.publicKey),
            // One mac per earlier epoch, oldest first, so a device that missed some rotations can still check it.
            macs = keys.dataKeys.asReversed().map { dataKey ->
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
        val rotation = ServerRotation(
            from = keys.epoch,
            to = epoch,
            remove = removedId,
            authority = SyncCrypto.base64UrlEncode(SyncCrypto.x25519PublicFromPrivate(newKeys.authorityKey)),
            recovery = resealedRecovery(recoveryData, keys, newKeys),
            sender = sender,
            wraps = wraps,
            drop = dropped.map { it.id },
        )
        // A crash between sending and noting the result loses nothing: the next sync settles it.
        vault.saveNextRotation(chain)
        http.rotateAccount(address, keys, rotation)
        vault.saveChain(chain)
        return dropped.map { it.name }
    }

    /**
     * The recovery change of a rotation: the new chain sealed to the seal key the server holds, and the mac made
     * again under the new data key. The stored mac is checked first, so a server cannot make this device seal the
     * chain to a key of its own.
     */
    private fun resealedRecovery(data: ServerRecoveryData, keys: AccountKeys, newKeys: AccountKeys): ServerRotationRecovery {
        val handle = decodeFixed(data.handle, RECOVERY_HANDLE_LENGTH)
        val authority = decodeFixed(data.key, SyncCrypto.KEY_LENGTH)
        val sealKey = decodeFixed(data.sealKey, SyncCrypto.KEY_LENGTH)
        val mac = decodeFixed(data.mac, SyncCrypto.KEY_LENGTH)
        if (handle == null || authority == null || sealKey == null || mac == null) throw SyncCryptoException(RECOVERY_NOT_TRUSTED)
        val stored = SyncCrypto.recoveryMac(keys.dataKey, keys.accountId, handle, authority, sealKey)
        if (!MessageDigest.isEqual(stored, mac)) throw SyncCryptoException(RECOVERY_NOT_TRUSTED)
        return ServerRotationRecovery(
            mac = SyncCrypto.base64UrlEncode(SyncCrypto.recoveryMac(newKeys.dataKey, newKeys.accountId, handle, authority, sealKey)),
            blob = SyncCrypto.base64UrlEncode(SyncCrypto.sealRecoveryBlob(newKeys.seed, handle, sealKey)),
        )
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

    /** Takes the wrap of a newer key epoch that another device made for this one. False when none waits. */
    private suspend fun collectWrap(config: StoredSyncConfig): Boolean {
        val address = config.serverAddress
        val keys = config.accountKeys
        val wrap = http.fetchWrap(address, keys) ?: return false
        if (wrap.epoch <= keys.epoch) {
            http.acknowledgeWrap(address, keys)
            return false
        }
        val pair = vault.wrapKeys()
        val chain = try {
            val received = openSentWrap(wrap, keys, pair)
            if (received.size <= keys.seed.size || !received.copyOfRange(0, keys.seed.size).contentEquals(keys.seed)) {
                throw SyncCryptoException("The new key chain does not continue this account's")
            }
            checkOwnMac(received, config, pair)
            received
        } catch (error: SyncCryptoException) {
            http.acknowledgeWrap(address, keys)
            throw IllegalStateException(WRAP_NOT_TRUSTED, error)
        }
        vault.saveChain(chain)
        http.acknowledgeWrap(address, keys)
        return true
    }

    /**
     * Opens a wrap after checking that the sender is a device of this account. The sender carries one mac per
     * earlier epoch; the one for this device's newest data key must match what that key makes over the entry.
     */
    private fun openSentWrap(wrap: ServerSelfWrap, keys: AccountKeys, pair: DeviceWrapKeys): ByteArray {
        val thumbprint = decodeFixed(wrap.sender.thumbprint, SyncCrypto.KEY_LENGTH)
        val senderKey = decodeFixed(wrap.sender.wrapKey, SyncCrypto.KEY_LENGTH)
        if (thumbprint == null || senderKey == null || wrap.sender.macs.size != wrap.epoch) {
            throw SyncCryptoException("Invalid key wrap sender")
        }
        val senderMac = decodeFixed(wrap.sender.macs[keys.epoch], SyncCrypto.KEY_LENGTH)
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
     * After a rotation that this device sent but did not see finish: adopts the new chain if the server is at the
     * next epoch and holds this device's entry made with the new key, and drops it otherwise.
     */
    private suspend fun settleRotation(config: StoredSyncConfig): Boolean {
        val chain = vault.loadNextRotation() ?: return false
        val keys = config.accountKeys
        val list = http.listDevices(config.serverAddress, keys)
        var adopted = false
        if (chain.size == keys.seed.size + SyncCrypto.SEED_LENGTH &&
            chain.copyOfRange(0, keys.seed.size).contentEquals(keys.seed) &&
            list.epoch == keys.epoch + 1
        ) {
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

    /** Uploads a recovery key that was made but did not reach the server, such as after a crash. */
    private suspend fun uploadPendingRecovery(config: StoredSyncConfig) {
        val recovery = vault.loadStoredRecovery() ?: return
        if (http.listDevices(config.serverAddress, config.accountKeys).recovery) return
        http.setRecovery(config.serverAddress, config.accountKeys, recoveryUpload(config.accountKeys, recovery))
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
        private const val KEY_CHANGE_RACE = "Another device is changing the account key. Try again in a moment."
        private const val RECOVERY_HANDLE_LENGTH = 16
        private const val KEY_CHAIN_FULL = "The account key has changed as often as it can."
        private const val RECOVERY_NOT_TRUSTED = "The recovery key data on the server could not be checked."
        private const val REMOVE_OWN_DEVICE = "This device cannot remove itself."
        private const val DEVICE_ALREADY_GONE = "That device is already gone."
        private const val WRAP_NOT_TRUSTED = "A new account key arrived that this device could not check."
        private const val NO_ACCOUNT_FOR_KEY = "No account was found for this key on this server."
    }
}
