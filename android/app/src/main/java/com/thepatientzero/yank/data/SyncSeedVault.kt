// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Log
import com.thepatientzero.yank.sync.AccountKeys
import com.thepatientzero.yank.sync.DeviceWrapKeys
import com.thepatientzero.yank.sync.SyncCrypto
import com.thepatientzero.yank.sync.SyncRequestHeader
import com.thepatientzero.yank.sync.SyncRequestHeaders
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.Json
import java.security.KeyStore
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

data class StoredSyncConfig(
    val serverAddress: String,
    val accountKeys: AccountKeys,
    val deviceIdHex: String,
    val bookmark: Long,
    val recoveryKeyConfirmed: Boolean,
    val inboxRecordRegistered: Boolean,
    val inboxXWingRegistered: Boolean,
    val lastSyncedAtMs: Long,
    val needsInventory: Boolean,
    val lastInventoryAtMs: Long,
    val pendingMarkerWrite: Boolean,
    val pendingDeviceRegistration: Boolean,
    val pendingRequestHashBase64: String?,
    val pendingClearHistoryAtMs: Long,
    /** The recovery key the person has not yet confirmed saving, or null. It lives here and nowhere else. */
    val pendingRecovery: ByteArray?,
) {
    val accountIdHex: String get() = accountKeys.accountHeader
}

data class PendingAccountDraft(
    val serverAddress: String,
    val accountKeys: AccountKeys,
)

@Serializable
data class StoredGrant(
    val accountIdHex: String,
    val accessToken: String,
    val expiresAtEpochSeconds: Long,
    val refreshToken: String,
    val grantId: String,
    val deviceName: String,
    val serverAddress: String,
    val keyThumbprintHex: String,
)

class SyncSeedVault(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val json = Json { ignoreUnknownKeys = true }
    private val mapSerializer = MapSerializer(String.serializer(), Long.serializer())
    private val grantMapSerializer = MapSerializer(String.serializer(), String.serializer())
    private val grantLock = Any()
    private val accountGeneration = AtomicLong(0)

    fun generation(): Long = accountGeneration.get()

    fun beginAccountWork(): Pair<StoredSyncConfig, Long>? {
        synchronized(grantLock) {
            val generation = accountGeneration.get()
            val config = loadConfig() ?: return null
            if (generation != accountGeneration.get()) return null
            return config to generation
        }
    }

    fun deviceIdBytes(): ByteArray {
        val existing = prefs.getString(KEY_DEVICE_ID, null)
        if (existing != null && existing.length == SyncCrypto.ID_LENGTH * 2) {
            return SyncCrypto.hexDecode(existing)
        }
        val created = SyncCrypto.randomBytes(SyncCrypto.ID_LENGTH)
        prefs.edit().putString(KEY_DEVICE_ID, SyncCrypto.hexEncode(created)).commit()
        return created
    }

    fun deviceIdHex(): String = SyncCrypto.hexEncode(deviceIdBytes())

    fun activeAccountIdHex(): String? = loadConfig()?.accountIdHex

    fun loadWebClientAddress(): String = prefs.getString(KEY_WEB_CLIENT_ADDRESS, null).orEmpty()

    fun saveWebClientAddress(address: String) {
        val editor = prefs.edit()
        if (address.isEmpty()) {
            editor.remove(KEY_WEB_CLIENT_ADDRESS)
        } else {
            editor.putString(KEY_WEB_CLIENT_ADDRESS, address)
        }
        editor.commit()
    }

    /** Keeps [value] sealed under the vault's key, apart from the account; an empty value removes it. */
    fun saveSecret(name: String, value: String) {
        val editor = prefs.edit()
        if (value.isEmpty()) {
            editor.remove(SECRET_PREFIX + name)
        } else {
            editor.putString(SECRET_PREFIX + name, SyncCrypto.base64UrlEncode(sealBytes(value.toByteArray(Charsets.UTF_8))))
        }
        editor.commit()
    }

    /** What [saveSecret] kept under [name], or an empty string when nothing is kept or it can no longer be opened. */
    fun loadSecret(name: String): String {
        val sealed = prefs.getString(SECRET_PREFIX + name, null) ?: return ""
        return try {
            String(unsealBytes(SyncCrypto.base64UrlDecode(sealed)), Charsets.UTF_8)
        } catch (error: Exception) {
            Log.w(TAG, "A kept secret could not be opened: ${error.message}")
            ""
        }
    }

    fun loadConfig(): StoredSyncConfig? {
        if (prefs.getBoolean(KEY_PENDING_ACCOUNT_CREATION, false)) return null
        val address = prefs.getString(KEY_SERVER_ADDRESS, null) ?: return null
        val sealedSeed = prefs.getString(KEY_SEALED_SEED, null) ?: return null
        val seed = unsealBytes(SyncCrypto.base64UrlDecode(sealedSeed))
        if (!SyncCrypto.isKeyChainSize(seed.size)) return null
        val keys = SyncCrypto.deriveAccountKeys(seed)
        val recoveryConfirmed = prefs.getBoolean(KEY_RECOVERY_CONFIRMED, false)
        // An account whose recovery key was never separated from its account key shows that key.
        val pendingRecovery = loadSealed(KEY_SEALED_PENDING_RECOVERY, SyncCrypto.SEED_LENGTH)
            ?: seed.takeIf { !recoveryConfirmed && it.size == SyncCrypto.SEED_LENGTH }
        return StoredSyncConfig(
            serverAddress = address,
            accountKeys = keys,
            deviceIdHex = deviceIdHex(),
            bookmark = prefs.getLong(KEY_BOOKMARK, 0L),
            recoveryKeyConfirmed = recoveryConfirmed,
            inboxRecordRegistered = prefs.getBoolean(KEY_INBOX_RECORD_REGISTERED, false),
            inboxXWingRegistered = prefs.getBoolean(KEY_INBOX_XWING_REGISTERED, false),
            lastSyncedAtMs = prefs.getLong(KEY_LAST_SYNCED_MS, 0L),
            needsInventory = prefs.getBoolean(KEY_NEEDS_INVENTORY, false) ||
                prefs.getInt(KEY_INVENTORY_COLLECTIONS, 0) < INVENTORY_COLLECTIONS_VERSION,
            lastInventoryAtMs = prefs.getLong(KEY_LAST_INVENTORY_MS, 0L),
            pendingMarkerWrite = prefs.getBoolean(KEY_PENDING_MARKER_WRITE, false),
            pendingDeviceRegistration = prefs.getBoolean(KEY_PENDING_DEVICE_REG, false),
            pendingRequestHashBase64 = prefs.getString(KEY_PENDING_REQUEST_HASH, null),
            pendingClearHistoryAtMs = prefs.getLong(KEY_PENDING_CLEAR_HISTORY_MS, 0L),
            pendingRecovery = pendingRecovery,
        )
    }

    fun loadPendingDraft(): PendingAccountDraft? {
        if (!prefs.getBoolean(KEY_PENDING_ACCOUNT_CREATION, false)) return null
        val address = prefs.getString(KEY_SERVER_ADDRESS, null) ?: return null
        val sealedSeed = prefs.getString(KEY_SEALED_SEED, null) ?: return null
        val seed = unsealBytes(SyncCrypto.base64UrlDecode(sealedSeed))
        if (!SyncCrypto.isKeyChainSize(seed.size)) return null
        return PendingAccountDraft(
            serverAddress = address,
            accountKeys = SyncCrypto.deriveAccountKeys(seed),
        )
    }

    fun savePendingAccountDraft(serverAddress: String, seed: ByteArray): Boolean {
        val sealed = sealBytes(seed)
        synchronized(grantLock) {
            if (prefs.getBoolean(KEY_PENDING_ACCOUNT_CREATION, false)) return false
            return prefs.edit()
                .putString(KEY_SERVER_ADDRESS, serverAddress)
                .putString(KEY_SEALED_SEED, SyncCrypto.base64UrlEncode(sealed))
                .putLong(KEY_BOOKMARK, 0L)
                .putBoolean(KEY_RECOVERY_CONFIRMED, false)
                .remove(KEY_SEALED_PENDING_RECOVERY)
                .remove(KEY_SEALED_NEXT_CHAIN)
                .remove(KEY_RETIRED)
                .putBoolean(KEY_INBOX_RECORD_REGISTERED, false)
                .putBoolean(KEY_INBOX_XWING_REGISTERED, false)
                .remove(KEY_INBOX_KEY_REGISTERED)
                .putLong(KEY_LAST_SYNCED_MS, 0L)
                .putBoolean(KEY_NEEDS_INVENTORY, false)
                .putLong(KEY_LAST_INVENTORY_MS, 0L)
                .putBoolean(KEY_PENDING_ACCOUNT_CREATION, true)
                .putBoolean(KEY_PENDING_MARKER_WRITE, true)
                .putBoolean(KEY_PENDING_DEVICE_REG, true)
                .remove(KEY_PENDING_REQUEST_HASH)
                .putLong(KEY_PENDING_CLEAR_HISTORY_MS, 0L)
                .remove(KEY_GRANTS)
                .commit()
        }
    }

    fun markAccountCreated() {
        prefs.edit()
            .putBoolean(KEY_PENDING_ACCOUNT_CREATION, false)
            .commit()
    }

    fun saveAccount(
        serverAddress: String,
        seed: ByteArray,
        recoveryKeyConfirmed: Boolean,
        pendingMarkerWrite: Boolean = false,
        pendingDeviceRegistration: Boolean = true,
        pendingRequestHashBase64: String? = null,
    ) {
        val sealed = sealBytes(seed)
        val accountIdHex = SyncCrypto.deriveAccountKeys(seed).accountHeader
        synchronized(grantLock) {
            val kept = readGrantMap()[accountIdHex]
            val editor = prefs.edit()
                .putString(KEY_SERVER_ADDRESS, serverAddress)
                .putString(KEY_SEALED_SEED, SyncCrypto.base64UrlEncode(sealed))
                .putLong(KEY_BOOKMARK, 0L)
                .putBoolean(KEY_RECOVERY_CONFIRMED, recoveryKeyConfirmed)
                .remove(KEY_SEALED_PENDING_RECOVERY)
                .remove(KEY_SEALED_NEXT_CHAIN)
                .remove(KEY_RETIRED)
                .putBoolean(KEY_INBOX_RECORD_REGISTERED, false)
                .putBoolean(KEY_INBOX_XWING_REGISTERED, false)
                .remove(KEY_INBOX_KEY_REGISTERED)
                .putLong(KEY_LAST_SYNCED_MS, 0L)
                .putBoolean(KEY_NEEDS_INVENTORY, true)
                .putLong(KEY_LAST_INVENTORY_MS, 0L)
                .putBoolean(KEY_PENDING_ACCOUNT_CREATION, false)
                .putBoolean(KEY_PENDING_MARKER_WRITE, pendingMarkerWrite)
                .putBoolean(KEY_PENDING_DEVICE_REG, pendingDeviceRegistration)
                .putLong(KEY_PENDING_CLEAR_HISTORY_MS, 0L)
            if (pendingRequestHashBase64 != null) {
                editor.putString(KEY_PENDING_REQUEST_HASH, pendingRequestHashBase64)
            } else {
                editor.remove(KEY_PENDING_REQUEST_HASH)
            }
            if (kept == null) {
                editor.remove(KEY_GRANTS)
            } else {
                editor.putString(KEY_GRANTS, json.encodeToString(grantMapSerializer, mapOf(accountIdHex to kept)))
            }
            editor.commit()
        }
    }

    fun updateBookmark(bookmark: Long, syncedAtMs: Long) {
        prefs.edit()
            .putLong(KEY_BOOKMARK, bookmark)
            .putLong(KEY_LAST_SYNCED_MS, syncedAtMs)
            .commit()
    }

    fun updateLastSyncedAt(syncedAtMs: Long) {
        prefs.edit()
            .putLong(KEY_LAST_SYNCED_MS, syncedAtMs)
            .commit()
    }

    fun markNeedsInventory(needed: Boolean) {
        prefs.edit().putBoolean(KEY_NEEDS_INVENTORY, needed).commit()
    }

    fun markInventoryCompleted(completedAtMs: Long, fullyComplete: Boolean) {
        val editor = prefs.edit()
            .putLong(KEY_LAST_INVENTORY_MS, completedAtMs)
            .putBoolean(KEY_NEEDS_INVENTORY, !fullyComplete)
        if (fullyComplete) editor.putInt(KEY_INVENTORY_COLLECTIONS, INVENTORY_COLLECTIONS_VERSION)
        editor.commit()
    }

    fun markMarkerWritten() {
        prefs.edit().putBoolean(KEY_PENDING_MARKER_WRITE, false).commit()
    }

    fun markDeviceRegistered() {
        prefs.edit()
            .putBoolean(KEY_PENDING_DEVICE_REG, false)
            .remove(KEY_PENDING_REQUEST_HASH)
            .commit()
    }

    fun markRecoveryConfirmed() {
        prefs.edit()
            .putBoolean(KEY_RECOVERY_CONFIRMED, true)
            .remove(KEY_SEALED_PENDING_RECOVERY)
            .commit()
    }

    /** Keeps a new account's recovery key until the person confirms saving it. */
    fun savePendingRecovery(recovery: ByteArray) {
        prefs.edit()
            .putString(KEY_SEALED_PENDING_RECOVERY, SyncCrypto.base64UrlEncode(sealBytes(recovery)))
            .putBoolean(KEY_RECOVERY_CONFIRMED, false)
            .commit()
    }

    /**
     * Sets the recovery key that waits for the person. A null [recovery] with [confirmed] true means they hold the
     * current one. This also puts an earlier state back.
     */
    fun setRecoveryState(recovery: ByteArray?, confirmed: Boolean) {
        val edit = prefs.edit()
        if (recovery == null) {
            edit.remove(KEY_SEALED_PENDING_RECOVERY)
        } else {
            edit.putString(KEY_SEALED_PENDING_RECOVERY, SyncCrypto.base64UrlEncode(sealBytes(recovery)))
        }
        edit.putBoolean(KEY_RECOVERY_CONFIRMED, confirmed).commit()
    }

    /** True once the server has said this device is no longer in the account. */
    fun isRetired(): Boolean = prefs.getBoolean(KEY_RETIRED, false)

    /**
     * Called when the server says this device is no longer in the account. The device keeps only the first key of its
     * chain, which names the account, and deletes the rest of the chain, the recovery key that waits for the person, the
     * chain of an unfinished rotation and its wrap secret, so a removed device holds nothing that opens the account's
     * newer data or signs back in.
     */
    fun retire() {
        synchronized(grantLock) {
            val chain = loadSealedChain(KEY_SEALED_SEED)
            val editor = prefs.edit()
                .putBoolean(KEY_RETIRED, true)
                .putBoolean(KEY_RECOVERY_CONFIRMED, true)
                .remove(KEY_SEALED_PENDING_RECOVERY)
                .remove(KEY_SEALED_NEXT_CHAIN)
                .remove(KEY_SEALED_WRAP_SECRET)
            if (chain != null) {
                val first = chain.copyOfRange(0, SyncCrypto.SEED_LENGTH)
                editor.putString(KEY_SEALED_SEED, SyncCrypto.base64UrlEncode(sealBytes(first)))
                first.fill(0)
                chain.fill(0)
            }
            editor.commit()
        }
    }

    /** The recovery key kept until the person confirms saving it, or null. Unlike the config, it never falls back to the account key. */
    fun loadStoredRecovery(): ByteArray? = loadSealed(KEY_SEALED_PENDING_RECOVERY, SyncCrypto.SEED_LENGTH)

    /** Forgets a recovery key that never reached the server, so the account key stays its recovery key. */
    fun discardPendingRecovery() {
        prefs.edit()
            .remove(KEY_SEALED_PENDING_RECOVERY)
            .putBoolean(KEY_RECOVERY_CONFIRMED, false)
            .commit()
    }

    /** This device's wrap key pair. Its secret is made once and sealed by the Keystore like the account key. */
    fun wrapKeys(): DeviceWrapKeys = synchronized(grantLock) {
        val secret = loadSealed(KEY_SEALED_WRAP_SECRET, SyncCrypto.SEED_LENGTH) ?: SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH).also {
            prefs.edit().putString(KEY_SEALED_WRAP_SECRET, SyncCrypto.base64UrlEncode(sealBytes(it))).commit()
        }
        SyncCrypto.deviceWrapKeys(secret)
    }

    /** The key chain of a rotation that was sent and not yet seen to succeed, or null. */
    fun loadNextRotation(): ByteArray? = loadSealedChain(KEY_SEALED_NEXT_CHAIN)

    fun saveNextRotation(chain: ByteArray) {
        prefs.edit().putString(KEY_SEALED_NEXT_CHAIN, SyncCrypto.base64UrlEncode(sealBytes(chain))).commit()
    }

    fun discardNextRotation() {
        prefs.edit().remove(KEY_SEALED_NEXT_CHAIN).commit()
    }

    /** Takes a longer key chain, from a rotation or from a wrap another device sent, and lists every record again under it. */
    fun saveChain(chain: ByteArray) {
        prefs.edit()
            .putString(KEY_SEALED_SEED, SyncCrypto.base64UrlEncode(sealBytes(chain)))
            .putBoolean(KEY_NEEDS_INVENTORY, true)
            .remove(KEY_SEALED_NEXT_CHAIN)
            .commit()
    }

    private fun loadSealed(key: String, size: Int): ByteArray? {
        val sealed = prefs.getString(key, null) ?: return null
        return unsealBytes(SyncCrypto.base64UrlDecode(sealed)).takeIf { it.size == size }
    }

    private fun loadSealedChain(key: String): ByteArray? {
        val sealed = prefs.getString(key, null) ?: return null
        return unsealBytes(SyncCrypto.base64UrlDecode(sealed)).takeIf { SyncCrypto.isKeyChainSize(it.size) }
    }

    fun markInboxKeyRegistered(xwingRegistered: Boolean) {
        prefs.edit()
            .putBoolean(KEY_INBOX_RECORD_REGISTERED, true)
            .putBoolean(KEY_INBOX_XWING_REGISTERED, xwingRegistered)
            .commit()
    }

    fun setPendingClearHistoryAt(clearAtMs: Long) {
        prefs.edit()
            .putLong(KEY_PENDING_CLEAR_HISTORY_MS, clearAtMs)
            .apply {
                if (clearAtMs > 0L) putBoolean(KEY_NEEDS_INVENTORY, true)
            }
            .commit()
    }

    fun claimPairingCode(pairingIdHex: String, expiresAtSec: Long, nowSec: Long): Boolean {
        if (expiresAtSec <= nowSec) return false
        val current = loadClaimedPairingCodes().filterValues { it > nowSec }.toMutableMap()
        if ((current[pairingIdHex] ?: 0L) > nowSec) return false
        current[pairingIdHex] = expiresAtSec
        saveClaimedPairingCodes(current)
        return true
    }

    fun isPairingCodeClaimed(pairingIdHex: String, nowSec: Long): Boolean {
        val current = loadClaimedPairingCodes()
        return (current[pairingIdHex] ?: 0L) > nowSec
    }

    private fun loadClaimedPairingCodes(): Map<String, Long> {
        val raw = prefs.getString(KEY_CLAIMED_PAIRING_CODES, null) ?: return emptyMap()
        return try {
            json.decodeFromString(mapSerializer, raw)
        } catch (error: Exception) {
            Log.w(TAG, "Ignoring malformed claimed pairing codes: ${error.message}")
            emptyMap()
        }
    }

    private fun saveClaimedPairingCodes(codes: Map<String, Long>) {
        val encoded = json.encodeToString(mapSerializer, codes)
        prefs.edit().putString(KEY_CLAIMED_PAIRING_CODES, encoded).commit()
    }

    fun loadGrant(accountIdHex: String): StoredGrant? {
        synchronized(grantLock) {
            val sealed = readGrantMap()[accountIdHex] ?: return null
            val plain = try {
                unsealBytes(SyncCrypto.base64UrlDecode(sealed))
            } catch (error: Exception) {
                Log.w(TAG, "Could not open stored grant: ${error.message}")
                return null
            }
            val grant = try {
                json.decodeFromString(StoredGrant.serializer(), String(plain, Charsets.UTF_8))
            } catch (error: Exception) {
                Log.w(TAG, "Ignoring malformed grant: ${error.message}")
                return null
            }
            if (grant.accountIdHex != accountIdHex) return null
            return grant
        }
    }

    fun saveGrant(grant: StoredGrant, generation: Long) {
        val plain = json.encodeToString(StoredGrant.serializer(), grant).toByteArray(Charsets.UTF_8)
        val sealed = SyncCrypto.base64UrlEncode(sealBytes(plain))
        synchronized(grantLock) {
            if (generation == accountGeneration.get()) {
                val map = readGrantMap()
                map[grant.accountIdHex] = sealed
                writeGrantMap(map)
            }
        }
    }

    fun deleteGrant(accountIdHex: String) {
        synchronized(grantLock) {
            val map = readGrantMap()
            if (map.remove(accountIdHex) == null) return
            writeGrantMap(map)
        }
    }

    fun loadRequestHeaders(): Pair<String, List<SyncRequestHeader>>? {
        synchronized(grantLock) {
            val sealed = prefs.getString(KEY_REQUEST_HEADERS, null) ?: return null
            val plain = try {
                unsealBytes(SyncCrypto.base64UrlDecode(sealed))
            } catch (error: Exception) {
                Log.w(TAG, "Could not open stored request headers")
                return null
            }
            try {
                val stored = json.decodeFromString(
                    StoredRequestHeaders.serializer(),
                    String(plain, Charsets.UTF_8),
                )
                val usable = stored.serverAddress.isNotEmpty() &&
                    stored.headers.size <= SyncRequestHeaders.MAX_COUNT &&
                    stored.headers.all(SyncRequestHeaders::canSend)
                if (!usable) {
                    prefs.edit().remove(KEY_REQUEST_HEADERS).commit()
                    return null
                }
                return stored.serverAddress to stored.headers
            } catch (error: Exception) {
                Log.w(TAG, "Ignoring malformed request headers")
                prefs.edit().remove(KEY_REQUEST_HEADERS).commit()
                return null
            } finally {
                plain.fill(0)
            }
        }
    }

    fun saveRequestHeaders(serverAddress: String, headers: List<SyncRequestHeader>) {
        val plain = json.encodeToString(
            StoredRequestHeaders.serializer(),
            StoredRequestHeaders(serverAddress, headers),
        ).toByteArray(Charsets.UTF_8)
        try {
            val sealed = SyncCrypto.base64UrlEncode(sealBytes(plain))
            synchronized(grantLock) {
                prefs.edit().putString(KEY_REQUEST_HEADERS, sealed).commit()
            }
        } finally {
            plain.fill(0)
        }
    }

    fun clearRequestHeaders() {
        synchronized(grantLock) {
            prefs.edit().remove(KEY_REQUEST_HEADERS).commit()
        }
    }

    fun clearAccount(dropRequestHeaders: Boolean = false) {
        synchronized(grantLock) {
            accountGeneration.incrementAndGet()
            val editor = prefs.edit()
                .remove(KEY_SERVER_ADDRESS)
                .remove(KEY_SEALED_SEED)
                .remove(KEY_BOOKMARK)
                .remove(KEY_RECOVERY_CONFIRMED)
                .remove(KEY_SEALED_PENDING_RECOVERY)
                .remove(KEY_SEALED_NEXT_CHAIN)
                .remove(KEY_RETIRED)
                .remove(KEY_INBOX_KEY_REGISTERED)
                .remove(KEY_INBOX_RECORD_REGISTERED)
                .remove(KEY_INBOX_XWING_REGISTERED)
                .remove(KEY_LAST_SYNCED_MS)
                .remove(KEY_NEEDS_INVENTORY)
                .remove(KEY_LAST_INVENTORY_MS)
                .remove(KEY_PENDING_ACCOUNT_CREATION)
                .remove(KEY_PENDING_MARKER_WRITE)
                .remove(KEY_PENDING_DEVICE_REG)
                .remove(KEY_PENDING_REQUEST_HASH)
                .remove(KEY_PENDING_CLEAR_HISTORY_MS)
                .remove(KEY_CLAIMED_PAIRING_CODES)
                .remove(KEY_GRANTS)
            if (dropRequestHeaders) editor.remove(KEY_REQUEST_HEADERS)
            editor.commit()
        }
    }

    private fun readGrantMap(): MutableMap<String, String> {
        val raw = prefs.getString(KEY_GRANTS, null) ?: return mutableMapOf()
        return try {
            json.decodeFromString(grantMapSerializer, raw).toMutableMap()
        } catch (error: Exception) {
            Log.w(TAG, "Ignoring malformed grants: ${error.message}")
            mutableMapOf()
        }
    }

    private fun writeGrantMap(map: Map<String, String>) {
        val editor = prefs.edit()
        if (map.isEmpty()) {
            editor.remove(KEY_GRANTS)
        } else {
            editor.putString(KEY_GRANTS, json.encodeToString(grantMapSerializer, map))
        }
        editor.commit()
    }

    private fun getOrCreateKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val existing = keyStore.getKey(KEY_ALIAS, null) as? SecretKey
        if (existing != null) return existing
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        val spec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(KEYSTORE_AES_BITS)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }

    private fun sealBytes(plaintext: ByteArray): ByteArray {
        val cipher = Cipher.getInstance(KEYSTORE_TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        val iv = cipher.iv
        val ciphertext = cipher.doFinal(plaintext)
        return SyncCrypto.concat(byteArrayOf(iv.size.toByte()), iv, ciphertext)
    }

    private fun unsealBytes(blob: ByteArray): ByteArray {
        if (blob.size < 2) return ByteArray(0)
        val ivLen = blob[0].toInt() and 0xff
        if (blob.size <= 1 + ivLen + SyncCrypto.GCM_TAG_LENGTH) return ByteArray(0)
        val iv = blob.copyOfRange(1, 1 + ivLen)
        val ciphertext = blob.copyOfRange(1 + ivLen, blob.size)
        val cipher = Cipher.getInstance(KEYSTORE_TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, getOrCreateKey(), GCMParameterSpec(SyncCrypto.GCM_TAG_BITS, iv))
        return cipher.doFinal(ciphertext)
    }

    companion object {
        private const val TAG = "YankSyncSeedVault"
        private const val PREFS_NAME = "yank_sync_vault"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val KEY_ALIAS = "yank_sync_seed_v1"
        private const val SECRET_PREFIX = "secret_"
        private const val KEYSTORE_TRANSFORMATION = "AES/GCM/NoPadding"
        private const val KEYSTORE_AES_BITS = 256
        private const val KEY_DEVICE_ID = "device_id"
        private const val KEY_SERVER_ADDRESS = "server_address"
        private const val KEY_WEB_CLIENT_ADDRESS = "web_client_address"
        private const val KEY_SEALED_SEED = "sealed_seed"
        private const val KEY_SEALED_PENDING_RECOVERY = "sealed_pending_recovery"
        private const val KEY_SEALED_NEXT_CHAIN = "sealed_next_chain"
        private const val KEY_SEALED_WRAP_SECRET = "sealed_wrap_secret"
        private const val KEY_RETIRED = "retired"
        private const val KEY_BOOKMARK = "bookmark"
        private const val KEY_RECOVERY_CONFIRMED = "recovery_confirmed"
        private const val KEY_INBOX_KEY_REGISTERED = "inbox_key_registered"
        private const val KEY_INBOX_RECORD_REGISTERED = "inbox_record_registered"
        private const val KEY_INBOX_XWING_REGISTERED = "inbox_xwing_registered"
        private const val KEY_LAST_SYNCED_MS = "last_synced_ms"
        private const val KEY_NEEDS_INVENTORY = "needs_inventory"
        private const val KEY_LAST_INVENTORY_MS = "last_inventory_ms"
        private const val KEY_INVENTORY_COLLECTIONS = "inventory_collections"
        private const val KEY_PENDING_ACCOUNT_CREATION = "pending_account_creation"
        private const val KEY_PENDING_MARKER_WRITE = "pending_marker_write"
        private const val KEY_PENDING_DEVICE_REG = "pending_device_reg"
        private const val KEY_PENDING_REQUEST_HASH = "pending_request_hash"
        private const val KEY_PENDING_CLEAR_HISTORY_MS = "pending_clear_history_ms"
        private const val KEY_CLAIMED_PAIRING_CODES = "claimed_pairing_codes"
        private const val KEY_GRANTS = "grants"
        private const val KEY_REQUEST_HEADERS = "request_headers"

        /** Raise it when sync starts reading a new collection or field, so the next sync lists every record again. */
        private const val INVENTORY_COLLECTIONS_VERSION = 1
    }
}

@Serializable
private class StoredRequestHeaders(
    val serverAddress: String,
    val headers: List<SyncRequestHeader>,
)
