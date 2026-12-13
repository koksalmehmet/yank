// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.content.Context
import android.os.Build
import android.util.Log
import androidx.room.withTransaction
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import com.thepatientzero.yank.BuildConfig
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.NoticeEntity
import com.thepatientzero.yank.data.PendingFileRemovalEntity
import com.thepatientzero.yank.data.QuicklinkEntity
import com.thepatientzero.yank.data.RetentionPeriod
import com.thepatientzero.yank.data.SavedFields
import com.thepatientzero.yank.data.SavedFileStore
import com.thepatientzero.yank.data.SavedRecord
import com.thepatientzero.yank.data.SettingsStore
import com.thepatientzero.yank.data.SnippetEntity
import com.thepatientzero.yank.data.StagedUploadEntity
import com.thepatientzero.yank.data.StoredSyncConfig
import com.thepatientzero.yank.data.SyncDeviceEntity
import com.thepatientzero.yank.data.SyncSeedVault
import com.thepatientzero.yank.data.YankDatabase
import com.thepatientzero.yank.data.characterCount
import com.thepatientzero.yank.data.takeCharacters
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import java.io.File
import java.io.IOException
import java.security.GeneralSecurityException
import java.util.Base64
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/** How typed text left this phone: straight to the computer over the network, with the next sync, or not at all because sync is off. */
enum class TypedTextPath { Network, NextSync, NotSent }

/** A share link: it opens once and stops working at [expiresAtSeconds], in seconds since 1970. */
data class ShareLink(val url: String, val expiresAtSeconds: Long, val idHex: String)

sealed interface PairingApprovalResult {
    data object NoMatchingRequest : PairingApprovalResult
    data object WaitingForDevice : PairingApprovalResult
    data class Paired(val deviceName: String) : PairingApprovalResult
}

/** A device asking to join through this phone's code. */
data class PairingCandidate(val id: String, val name: String, val platform: String)

/** How far a phone that scanned a code has come. */
sealed interface PairingJoinProgress {
    data object Waiting : PairingJoinProgress

    /** The other device answered and proved itself; the person compares these six digits with the ones it shows. */
    data class Check(val digits: String) : PairingJoinProgress
    data object Joined : PairingJoinProgress
}

class PairingExpiredException(message: String = "Pairing code expired. Start again.") : Exception(message)

data class SyncDeviceEntry(
    val idHex: String,
    val name: String,
    val platform: String,
    val isCurrentDevice: Boolean,
    /** True when idHex is the server's id for the device, so the server can end it. */
    val canRemove: Boolean = false,
    /** When the server last saw the device, in seconds since 1970; 0 when unknown. */
    val lastSeenAtSeconds: Long = 0L,
    /** When the device was added, in seconds since 1970; 0 when unknown. */
    val createdAtSeconds: Long = 0L,
    /** The device cannot take a new account key, so removing another device makes it pair again. */
    val needsPairAgain: Boolean = false,
)

data class SyncUiState(
    val connected: Boolean = false,
    val serverAddress: String = "",
    val webClientAddress: String = "",
    val accountIdHex: String = "",
    val accountIdShort: String = "",
    val isSyncing: Boolean = false,
    val lastSyncedAtMs: Long = 0L,
    val statusText: String = "Off",
    val errorMessage: String? = null,
    /** True when the server says this phone is no longer in the account; the only way on is to turn sync off. */
    val accountRemoved: Boolean = false,
    val pendingRecoveryKey: String? = null,
    /** The account's recovery key as the server reports it; null when it is not known or the server cannot change it. */
    val recovery: RecoveryStatus? = null,
    val devices: List<SyncDeviceEntry> = emptyList(),
)

/**
 * What the server says about the recovery key. [separate] is false for an account whose recovery key is still its
 * account key. [savedAtSeconds] is when the server stored it, in seconds since 1970, or 0.
 */
data class RecoveryStatus(val separate: Boolean, val savedAtSeconds: Long)

/** The device list with the facts that come with it. */
private class DeviceListing(val devices: List<SyncDeviceEntry>, val recovery: RecoveryStatus?)

private data class ActiveOutgoingPairing(
    val offer: PairingOffer,
    val approvedRequestHashBase64: String? = null,
    val approvedResponseBytes: ByteArray? = null,
    val responseSent: Boolean = false,
    val hellos: List<PairingHello> = emptyList(),
    val ackedHelloId: String? = null,
    val ackDigits: String? = null,
)

private data class PreparedClipUpload(
    val envelopeJson: String,
    val filesJson: String?,
    val remoteClipJson: String?,
    val fileIds: Set<String>,
)

private data class ParsedClipRecord(
    val type: String,
    val timestampMs: Long,
    val modifiedAtMs: Long,
    val pinnedAtMs: Long,
    val bookmarkedAtMs: Long,
    val tagsAtMs: Long,
    val isPinned: Boolean,
    val isBookmarked: Boolean,
    val tags: List<String>,
    val textContent: String?,
    val sourceApp: String?,
    val deviceOrigin: String,
    val hasTextFile: Boolean,
    val hasImageFile: Boolean,
    val hasRichFile: Boolean,
    val hasRichContent: Boolean,
    val ocrText: String?,
    val isTruncated: Boolean,
    val originalSizeBytes: Long?,
    val searchIndex: String?,
    val aiTags: List<String>,
    val aiTitle: String?,
    val aiEnrichedAtMs: Long?,
    val sourceObj: JsonObject?,
    val sourceChangedAtMs: Long?,
    val rawClipObj: JsonObject,
    val rawFilesObj: JsonObject,
)

private data class PreparedInboxClip(
    val idBytes: ByteArray,
    val idHex: String,
    val clipJson: JsonObject,
    val textFileBytes: ByteArray? = null,
    val imageFileBytes: ByteArray? = null,
    val displayText: String? = null,
    val isImage: Boolean = false,
    val sourceApp: String,
    val receivedAtMs: Long,
)

class SyncEngine(
    private val context: Context,
    private val database: YankDatabase,
    private val repository: ClipRepository,
    private val settingsStore: SettingsStore,
    private val vault: SyncSeedVault,
    private val http: SyncHttpClient = SyncHttpClient(vault, SyncNetwork(context), deviceName = { repository.deviceName }),
) {
    private val clipDao = database.clipDao()
    private val snippetDao = database.snippetDao()
    private val quicklinkDao = database.quicklinkDao()
    private val deviceDao = database.syncDeviceDao()
    private val stagedUploadDao = database.stagedUploadDao()
    private val pendingFileRemovalDao = database.pendingFileRemovalDao()
    private val savedItemDao = database.savedItemDao()
    private val noticeDao = database.noticeDao()
    private val savedSync = SavedCollectionSync(this, database, http, SavedFileStore(context.filesDir))
    private val noticesSync = NoticesCollectionSync(this, database, http)
    private val lan = LanTypeOn(context)
    private val syncMutex = Mutex()
    private val pairingMutex = Mutex()
    private val syncScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val json = Json { ignoreUnknownKeys = true }
    private val keyChain = SyncKeyChain(http, vault)

    private val _state = MutableStateFlow(initialState())
    val state: StateFlow<SyncUiState> = _state.asStateFlow()

    @Volatile
    private var activeOutgoingPairing: ActiveOutgoingPairing? = null
    private val pairingJoinGeneration = AtomicLong(0L)
    private val reportedUnopenableInboxIds = HashSet<String>()
    @Volatile
    private var serverEndedAccount = vault.isRetired()

    /** True when the server turned a write away because the account is full, during the sync that is running. */
    @Volatile
    private var serverOutOfSpace = false

    private fun initialState(): SyncUiState {
        val webClient = vault.loadWebClientAddress()
        val config = vault.loadConfig() ?: return SyncUiState(webClientAddress = webClient)
        return SyncUiState(
            connected = true,
            serverAddress = config.serverAddress,
            webClientAddress = webClient,
            accountIdHex = config.accountIdHex,
            accountIdShort = config.accountIdHex.take(8),
            lastSyncedAtMs = config.lastSyncedAtMs,
            statusText = if (config.lastSyncedAtMs > 0L) "Synced" else "Connected",
            pendingRecoveryKey = pendingRecoveryText(config),
            accountRemoved = vault.isRetired(),
        )
    }

    private fun pendingRecoveryText(config: StoredSyncConfig): String? =
        if (config.recoveryKeyConfirmed) null else config.pendingRecovery?.let(SyncCrypto::encodeRecoveryKey)

    suspend fun loadPersistedDevices() {
        val config = vault.loadConfig() ?: return
        val devices = readDeviceEntries(config)
        _state.value = _state.value.copy(devices = devices)
    }

    /** Reads the account's device list from the server. Offline it shows the names other devices synced, which cannot be removed. */
    suspend fun refreshDevices() {
        val started = vault.beginAccountWork() ?: return
        withContext(AccountGenerationElement(started.second)) {
            _state.value = _state.value.withListing(loadDeviceEntries(started.first))
        }
    }

    /**
     * Removes one device and changes the account key, so the removed device cannot sign in again. The other
     * devices keep working and collect the new key at their next sync. Returns the names of devices that could
     * not take the new key and must pair again. The recovery key is replaced too, and the new one waits for the person in the state.
     */
    suspend fun removeDevice(deviceId: String): List<String> = syncMutex.withLock {
        val started = vault.beginAccountWork() ?: throw IllegalStateException("Sync is not connected.")
        withContext(AccountGenerationElement(started.second)) {
            val config = started.first
            check(http.getInfo(config.serverAddress).rotatesKeys) { REMOVAL_NEEDS_NEWER_SERVER }
            val toPairAgain = try {
                keyChain.removeDevice(config, deviceId)
            } catch (error: SyncHttpException) {
                throw IllegalStateException(removalFailureMessage(error), error)
            }
            val changed = vault.loadConfig() ?: throw IllegalStateException("Sync is not connected.")
            _state.value = _state.value.copy(pendingRecoveryKey = pendingRecoveryText(changed))
                .withListing(loadDeviceEntries(changed))
            toPairAgain
        }
    }

    /**
     * Makes a new recovery key, or the first separate one for an account that still uses its account key. The old
     * one stops working at once. The new key waits for the person in the state, where the save screen shows it.
     */
    suspend fun makeNewRecoveryKey() = syncMutex.withLock {
        val started = vault.beginAccountWork() ?: throw IllegalStateException("Sync is not connected.")
        withContext(AccountGenerationElement(started.second)) {
            val config = started.first
            check(http.getInfo(config.serverAddress).rotatesKeys) { RECOVERY_NEEDS_NEWER_SERVER }
            try {
                keyChain.renewRecovery(config)
            } catch (error: SyncHttpException) {
                throw IllegalStateException(recoveryFailureMessage(error), error)
            }
            val changed = vault.loadConfig() ?: throw IllegalStateException("Sync is not connected.")
            _state.value = _state.value.copy(pendingRecoveryKey = pendingRecoveryText(changed))
                .withListing(loadDeviceEntries(changed))
        }
    }

    private fun recoveryFailureMessage(error: SyncHttpException): String =
        if (error.statusCode == STATUS_CONFLICT) RECOVERY_CHANGED_ELSEWHERE else syncFailureMessage(error)

    private fun SyncUiState.withListing(listing: DeviceListing): SyncUiState =
        copy(devices = listing.devices, recovery = listing.recovery)

    private fun removalFailureMessage(error: SyncHttpException): String = when (error.errorCode) {
        "epoch-mismatch" -> "Another device changed the account key at the same time. Try again."
        "recovery-required" -> "This account has no recovery key yet. Make one first, then try again."
        "devices-mismatch" -> "The device list changed while Yank was working. Try again."
        "current-device" -> "This device cannot remove itself."
        else -> syncFailureMessage(error)
    }

    fun isConnected(): Boolean = vault.loadConfig() != null

    fun parseAddress(raw: String): SyncServerAddress =
        SyncServerAddress.parse(raw, allowEmulatorHost = BuildConfig.DEBUG)

    internal fun networkProvider(address: String): SyncNetworkProvider = http.network.providerFor(address)

    internal fun networkProvider(link: SyncLink): SyncNetworkProvider =
        http.network.providerFor(link.serverAddress, (link as? SyncInviteLink)?.networkHint)

    internal fun cloudflareClientId(): String = http.network.cloudflareClientId()

    internal suspend fun setCloudflareClientId(value: String) = http.network.setCloudflareClientId(value)

    internal suspend fun connectFirstDevice(
        invite: SyncInviteLink?,
        provider: SyncNetworkProvider,
        openSignIn: (String) -> Unit,
    ) {
        check(vault.loadConfig() == null) { "This device already has an account." }
        val link = if (invite == null) {
            require(provider == SyncNetworkProvider.Cloudflare) { "Enter an invite link." }
            http.network.discoverCloudflareInvite(openSignIn)
        } else {
            connectNetwork(invite.serverAddress, provider, openSignIn)
            invite
        }
        createAccountFromInvite(link)
    }

    internal suspend fun connectNetwork(address: String, provider: SyncNetworkProvider, openSignIn: (String) -> Unit) {
        http.network.connect(parseAddress(address).canonical, provider, openSignIn)
    }

    /** Sets up the first device of a server from its single-use invite link, so nothing is typed. */
    suspend fun createAccountFromInvite(link: SyncInviteLink): String {
        check(vault.loadConfig() == null) { "This device already has an account." }
        // The headers go out with the request itself, so they are saved first and dropped again if no account results.
        if (link.headers.isNotEmpty()) commitRequestHeaders(link.serverAddress, link.headers)
        val recoveryKey = try {
            createAccount(link.serverAddress, link.token)
        } catch (error: Exception) {
            if (link.headers.isNotEmpty() && vault.loadConfig() == null) vault.clearRequestHeaders()
            throw error
        }
        link.webClientAddress?.let { address ->
            updateWebClientAddress(address)?.let { problem -> Log.w(TAG, "Ignored the web address of the invite: $problem") }
        }
        return recoveryKey
    }

    private suspend fun createAccount(rawAddress: String, enrolToken: String): String = syncMutex.withLock {
        val address = parseAddress(rawAddress).canonical
        val token = enrolToken.trim()
        require(token.isNotEmpty()) { "Enter the enrolment token." }

        if (vault.loadConfig() != null) {
            throw IllegalStateException("This device already has an account.")
        }

        val pending = vault.loadPendingDraft()
        if (pending != null && pending.serverAddress != address) {
            throw IllegalStateException("An account creation is already pending for another server. Disconnect first.")
        }
        val existingDraft = pending?.takeIf { it.serverAddress == address }
        val keys = if (existingDraft != null) {
            existingDraft.accountKeys
        } else {
            val freshSeed = SyncCrypto.randomBytes(SyncCrypto.SEED_LENGTH)
            if (!vault.savePendingAccountDraft(address, freshSeed)) {
                throw IllegalStateException("Could not save the account key before creating it.")
            }
            val stored = vault.loadPendingDraft()
            if (stored == null || stored.serverAddress != address) {
                throw IllegalStateException("Could not save the account key before creating it.")
            }
            stored.accountKeys
        }

        val info = http.getInfo(address)
        require(1 in info.versions) { "This server version is not supported." }

        var accepted = false
        try {
            http.createAccount(address, keys, token) {
                withContext(Dispatchers.IO) { vault.markAccountCreated() }
                accepted = true
            }
        } catch (error: Exception) {
            if (accepted) {
                try {
                    adoptOfflineClipsIntoAccount(keys.accountHeader)
                } catch (cancelled: CancellationException) {
                    publishCreatedAccountProblem(address, keys, error)
                    throw cancelled
                } catch (adoptError: Exception) {
                    Log.w(TAG, "Could not adopt offline clips: ${adoptError.message}", adoptError)
                }
                publishCreatedAccountProblem(address, keys, error)
                schedulePeriodicSync()
            } else if (
                existingDraft == null &&
                vault.loadPendingDraft()?.serverAddress == address &&
                error is SyncHttpException &&
                (error.statusCode == 403 || (error.statusCode == 400 && error.errorCode == "bad-request"))
            ) {
                vault.clearAccount()
            }
            if (error is CancellationException) throw error
            if (error is SyncHttpException && error.errorCode == "oidc-required") {
                throw IllegalStateException("This server requires a separate sign-in.")
            }
            throw error
        }

        adoptOfflineClipsIntoAccount(keys.accountHeader)

        // On a server that changes the key on removal the recovery key is its own secret; on an older one it is the account key.
        val created = vault.loadConfig() ?: throw IllegalStateException("Could not save the account key before creating it.")
        val recoveryBytes = if (info.rotatesKeys) keyChain.establishRecovery(created) else null
        val recoveryKey = SyncCrypto.encodeRecoveryKey(recoveryBytes ?: keys.seed)
        _state.value = SyncUiState(
            connected = true,
            serverAddress = address,
            webClientAddress = vault.loadWebClientAddress(),
            accountIdHex = keys.accountHeader,
            accountIdShort = keys.accountHeader.take(8),
            statusText = "Syncing…",
            isSyncing = true,
            pendingRecoveryKey = recoveryKey,
        )
        schedulePeriodicSync()
        runSyncUnlocked()
        recoveryKey
    }

    suspend fun recoverAccount(rawAddress: String, recoveryKeyInput: String) = syncMutex.withLock {
        val address = parseAddress(rawAddress).canonical
        val typed = SyncCrypto.decodeRecoveryKey(recoveryKeyInput)
        // A recovery key that is its own secret opens the chain on the server; an older account's key is the chain.
        val recovered = if (http.getInfo(address).rotatesKeys) keyChain.recoveredChain(address, typed) else null
        val seed = recovered?.chain ?: typed
        val keys = SyncCrypto.deriveAccountKeys(seed)
        signInAndCheckMarker(address, keys, recovered?.authorityKey)
        serverEndedAccount = false

        vault.saveAccount(
            serverAddress = address,
            seed = seed,
            recoveryKeyConfirmed = true,
            pendingMarkerWrite = false,
            pendingDeviceRegistration = true,
            pendingRequestHashBase64 = null,
        )
        schedulePeriodicSync()

        _state.value = SyncUiState(
            connected = true,
            serverAddress = address,
            webClientAddress = vault.loadWebClientAddress(),
            accountIdHex = keys.accountHeader,
            accountIdShort = keys.accountHeader.take(8),
            statusText = "Syncing…",
            isSyncing = true,
        )
        runSyncUnlocked()
    }

    fun beginPairingJoin(): Long = pairingJoinGeneration.incrementAndGet()

    fun cancelPairingJoin() {
        pairingJoinGeneration.incrementAndGet()
    }

    suspend fun startPairingJoin(rawAddress: String, pairingCode: String): PairingRequestState {
        val address = parseAddress(rawAddress).canonical
        val now = System.currentTimeMillis() / 1000L
        val (_, capability) = SyncCrypto.decodePairingCode(pairingCode)
        require(!SyncCrypto.isScannedCode(capability)) { SCANNED_CODE_ON_NEW_DEVICE }
        val request = if (SyncCrypto.isPairing2(capability)) {
            SyncCrypto.createPairingHello(
                code = pairingCode,
                serverAddress = address,
                nowSeconds = now,
                thumbprint = http.deviceKeyThumbprint(address),
                platform = PLATFORM_ANDROID,
                name = SyncCrypto.deviceLabel(repository.deviceName),
                wrapKey = vault.wrapKeys().publicKey,
            )
        } else {
            SyncCrypto.createPairingRequest(pairingCode, address, now)
        }
        http.postPairingRequest(address, request.pairingIdHex, request.message)
        return request
    }

    suspend fun pollPairingJoin(request: PairingRequestState, generation: Long): PairingJoinProgress = syncMutex.withLock {
        if (generation != pairingJoinGeneration.get()) return PairingJoinProgress.Waiting
        val nowBefore = System.currentTimeMillis() / 1000L
        if (nowBefore >= request.expiresAt) {
            throw PairingExpiredException("Pairing code expired. Ask for a new code.")
        }
        val responses = http.fetchPairingMessages(request.serverAddress, request.pairingIdHex, "response")
        if (generation != pairingJoinGeneration.get()) return PairingJoinProgress.Waiting
        val nowAfter = System.currentTimeMillis() / 1000L
        if (nowAfter >= request.expiresAt) {
            throw PairingExpiredException("Pairing code expired. Ask for a new code.")
        }
        if (responses.isEmpty()) return PairingJoinProgress.Waiting
        val seedMessage = if (SyncCrypto.isPairing2(request.capability)) {
            val digits = SyncCrypto.openPairingAck(request, responses) ?: return PairingJoinProgress.Waiting
            if (responses.size < PAIRING_2_RESPONSES) return PairingJoinProgress.Check(digits)
            if (responses.size > PAIRING_2_RESPONSES) throw SyncCryptoException("Multiple pairing responses received")
            responses.last()
        } else {
            if (responses.size > 1) throw SyncCryptoException("Multiple pairing responses received")
            responses.first()
        }
        val seed = SyncCrypto.openPairingResponse(seedMessage, request, nowAfter)
        val keys = SyncCrypto.deriveAccountKeys(seed)
        signInAndCheckMarker(request.serverAddress, keys)
        currentCoroutineContext().ensureActive()
        val requestHashB64 = Base64.getEncoder().encodeToString(request.requestHash)
        if (generation != pairingJoinGeneration.get()) return PairingJoinProgress.Waiting
        serverEndedAccount = false

        vault.saveAccount(
            serverAddress = request.serverAddress,
            seed = seed,
            recoveryKeyConfirmed = true,
            pendingMarkerWrite = false,
            pendingDeviceRegistration = true,
            pendingRequestHashBase64 = requestHashB64,
        )
        schedulePeriodicSync()

        _state.value = SyncUiState(
            connected = true,
            serverAddress = request.serverAddress,
            webClientAddress = vault.loadWebClientAddress(),
            accountIdHex = keys.accountHeader,
            accountIdShort = keys.accountHeader.take(8),
            statusText = "Paired",
        )
        runSyncUnlocked()
        PairingJoinProgress.Joined
    }

    suspend fun startPairingOffer(): PairingOffer = pairingMutex.withLock {
        val config = vault.loadConfig() ?: throw IllegalStateException("Sync is not connected.")
        val now = System.currentTimeMillis() / 1000L
        val pairing2 = FEATURE_PAIRING_2 in http.getInfo(config.serverAddress).features
        val offer = SyncCrypto.createPairingOffer(config.serverAddress, now, pairing2)
        val pairingIdHex = SyncCrypto.hexEncode(offer.pairingKeys.pairingId)
        if (vault.isPairingCodeClaimed(pairingIdHex, now)) {
            throw IllegalStateException("This pairing code was already used.")
        }
        activeOutgoingPairing = ActiveOutgoingPairing(offer = offer)
        offer
    }

    /** An existing device scanned the code a new device shows: wait for that device's hello and compare digits. */
    suspend fun startScannedPairing(link: SyncPairingLink): PairingOffer = pairingMutex.withLock {
        val config = vault.loadConfig() ?: throw IllegalStateException("Sync is not connected.")
        require(link.serverAddress == config.serverAddress) { SCANNED_CODE_OTHER_SERVER }
        val now = System.currentTimeMillis() / 1000L
        val offer = SyncCrypto.createScannedOffer(link.pairingCode, config.serverAddress, now)
        val pairingIdHex = SyncCrypto.hexEncode(offer.pairingKeys.pairingId)
        if (vault.isPairingCodeClaimed(pairingIdHex, now)) {
            throw IllegalStateException("This pairing code was already used.")
        }
        activeOutgoingPairing = ActiveOutgoingPairing(offer = offer)
        offer
    }

    suspend fun cancelPairingOffer() = pairingMutex.withLock {
        activeOutgoingPairing = null
    }

    suspend fun approvePairingOffer(offer: PairingOffer, confirmationInput: String): PairingApprovalResult =
        pairingMutex.withLock {
            val started = vault.beginAccountWork() ?: throw IllegalStateException("Sync is not connected.")
            val config = started.first
            val generation = started.second
            val now = System.currentTimeMillis() / 1000L
            if (now >= offer.expiresAt) {
                activeOutgoingPairing = null
                throw PairingExpiredException("Pairing code expired. Start again.")
            }

            val pairingIdHex = SyncCrypto.hexEncode(offer.pairingKeys.pairingId)
            val current = activeOutgoingPairing
            if (current != null &&
                SyncCrypto.hexEncode(current.offer.pairingKeys.pairingId) == pairingIdHex &&
                current.approvedResponseBytes != null
            ) {
                if (!current.responseSent) {
                    withContext(AccountGenerationElement(generation)) {
                        http.postPairingResponse(offer.serverAddress, pairingIdHex, current.approvedResponseBytes)
                    }
                    activeOutgoingPairing = current.copy(responseSent = true)
                }
                return PairingApprovalResult.WaitingForDevice
            }

            val expected = confirmationInput.uppercase().filter { it.isLetterOrDigit() }
            val messages = withContext(AccountGenerationElement(generation)) {
                http.fetchPairingMessages(offer.serverAddress, pairingIdHex, "request")
            }
            val nowAfterFetch = System.currentTimeMillis() / 1000L
            if (nowAfterFetch >= offer.expiresAt) {
                activeOutgoingPairing = null
                throw PairingExpiredException("Pairing code expired. Start again.")
            }

            val matches = ArrayList<Pair<ByteArray, OpenedPairingRequest>>()
            for (raw in messages) {
                val opened = try {
                    SyncCrypto.openPairingRequest(offer, raw)
                } catch (error: Exception) {
                    Log.w(TAG, "Skipping unreadable pairing request: ${error.message}")
                    continue
                }
                val normalized = opened.confirmation.uppercase().filter { it.isLetterOrDigit() }
                if (normalized != expected) continue
                if (matches.any { !it.first.contentEquals(raw) }) {
                    throw SyncCryptoException("More than one device is asking to pair.")
                }
                if (matches.isEmpty()) matches.add(raw to opened)
            }
            val selected = matches.firstOrNull() ?: return PairingApprovalResult.NoMatchingRequest
            val (raw, opened) = selected
            postApprovedResponse(
                base = ActiveOutgoingPairing(offer = offer),
                config = config,
                generation = generation,
                requestHash = SyncCrypto.sha256(raw),
                recipientPublicKey = opened.recipientPublicKey,
                mlkemPublicKey = opened.mlkemPublicKey,
            )
        }

    /** The devices that asked to join through a pairing 2 code, as hellos this phone could open. */
    suspend fun pollPairingCandidates(offer: PairingOffer): List<PairingCandidate> = pairingMutex.withLock {
        val started = vault.beginAccountWork() ?: throw IllegalStateException("Sync is not connected.")
        val active = requireActivePairing(offer)
        val messages = withContext(AccountGenerationElement(started.second)) {
            http.fetchPairingMessages(offer.serverAddress, SyncCrypto.hexEncode(offer.pairingKeys.pairingId), "request")
        }
        val hellos = LinkedHashMap<String, PairingHello>()
        for (raw in messages) {
            try {
                val hello = SyncCrypto.openPairingHello(offer, raw)
                hellos.putIfAbsent(SyncCrypto.hexEncode(hello.requestHash), hello)
            } catch (error: SyncCryptoException) {
                Log.w(TAG, "Skipping unreadable pairing hello: ${error.message}")
            }
        }
        activeOutgoingPairing = active.copy(hellos = hellos.values.toList())
        hellos.map { (id, hello) -> PairingCandidate(id, hello.name, hello.platform) }
    }

    /**
     * Answers the device the person picked and returns the six digits to show. A code gets one answer, so
     * a second device is refused; asking again for the same device returns the same digits.
     */
    suspend fun showPairingCheck(offer: PairingOffer, candidateId: String): String = pairingMutex.withLock {
        val started = vault.beginAccountWork() ?: throw IllegalStateException("Sync is not connected.")
        val active = requireActivePairing(offer)
        val answered = active.ackedHelloId
        if (answered != null) {
            if (answered != candidateId) throw IllegalStateException(ANOTHER_DEVICE_ANSWERED)
            return checkNotNull(active.ackDigits)
        }
        val hello = active.hellos.firstOrNull { SyncCrypto.hexEncode(it.requestHash) == candidateId }
            ?: throw IllegalStateException("That device is no longer asking.")
        val ack = SyncCrypto.createPairingAck(offer, hello)
        withContext(AccountGenerationElement(started.second)) {
            http.postPairingResponse(offer.serverAddress, SyncCrypto.hexEncode(offer.pairingKeys.pairingId), ack.message)
        }
        activeOutgoingPairing = active.copy(ackedHelloId = candidateId, ackDigits = ack.digits)
        ack.digits
    }

    /** The person saw the same digits on both devices: admit the new device's key and send it the account seed. */
    suspend fun approvePairingCandidate(offer: PairingOffer, candidateId: String): PairingApprovalResult =
        pairingMutex.withLock {
            val started = vault.beginAccountWork() ?: throw IllegalStateException("Sync is not connected.")
            val active = requireActivePairing(offer)
            if (active.ackedHelloId != candidateId) throw IllegalStateException("Check the number on both devices first.")
            val hello = active.hellos.first { SyncCrypto.hexEncode(it.requestHash) == candidateId }
            val saved = active.approvedResponseBytes
            if (saved != null) {
                if (!active.responseSent) {
                    withContext(AccountGenerationElement(started.second)) {
                        http.postPairingResponse(offer.serverAddress, SyncCrypto.hexEncode(offer.pairingKeys.pairingId), saved)
                    }
                    activeOutgoingPairing = active.copy(responseSent = true)
                }
                return PairingApprovalResult.WaitingForDevice
            }
            // The new device gets this device's chain and a mac under its data key, so both must be the newest.
            val config = syncMutex.withLock {
                withContext(AccountGenerationElement(started.second)) {
                    if (http.getInfo(started.first.serverAddress).rotatesKeys) keyChain.ensureCurrent(started.first) else started.first
                }
            }
            claimPairingCode(offer)
            val kind = if (hello.platform == PLATFORM_WEB) SERVER_KIND_BROWSER else SERVER_KIND_APP
            val mac = SyncCrypto.deviceMac(
                dataKey = config.accountKeys.dataKey,
                accountId = config.accountKeys.accountId,
                thumbprint = hello.thumbprint,
                wrapKey = hello.wrapKey,
                name = hello.name,
                kind = kind,
            )
            withContext(AccountGenerationElement(started.second)) {
                http.approveDevice(
                    serverAddress = config.serverAddress,
                    keys = config.accountKeys,
                    thumbprint = hello.thumbprint,
                    name = hello.name,
                    kind = kind,
                    requestHash = hello.requestHash,
                    wrapKey = hello.wrapKey,
                    mac = mac,
                )
            }
            postApprovedResponse(
                base = active,
                config = config,
                generation = started.second,
                requestHash = hello.requestHash,
                recipientPublicKey = hello.publicKey,
                mlkemPublicKey = hello.mlkemPublicKey,
                codeClaimed = true,
            )
        }

    /** Records the code as used, so that no second device can be admitted through it. */
    private fun claimPairingCode(offer: PairingOffer) {
        val pairingIdHex = SyncCrypto.hexEncode(offer.pairingKeys.pairingId)
        if (!vault.claimPairingCode(pairingIdHex, offer.expiresAt, System.currentTimeMillis() / 1000L)) {
            activeOutgoingPairing = null
            throw IllegalStateException("This pairing code was already used or has expired.")
        }
    }

    private fun requireActivePairing(offer: PairingOffer): ActiveOutgoingPairing {
        val active = activeOutgoingPairing
        if (active == null ||
            !active.offer.pairingKeys.pairingId.contentEquals(offer.pairingKeys.pairingId)
        ) {
            throw IllegalStateException("Pairing session is no longer active.")
        }
        if (System.currentTimeMillis() / 1000L >= offer.expiresAt) {
            activeOutgoingPairing = null
            throw PairingExpiredException("Pairing code expired. Start again.")
        }
        return active
    }

    /**
     * Seals the account seed for the device behind [requestHash], marks the code used unless [codeClaimed] says it
     * already was, and posts the answer.
     */
    private suspend fun postApprovedResponse(
        base: ActiveOutgoingPairing,
        config: StoredSyncConfig,
        generation: Long,
        requestHash: ByteArray,
        recipientPublicKey: ByteArray,
        mlkemPublicKey: ByteArray,
        codeClaimed: Boolean = false,
    ): PairingApprovalResult {
        val offer = base.offer
        val pairingIdHex = SyncCrypto.hexEncode(offer.pairingKeys.pairingId)
        val response = SyncCrypto.createPairingResponse(
            offer,
            config.accountKeys.seed,
            recipientPublicKey,
            mlkemPublicKey,
            requestHash,
        )
        if (!codeClaimed) claimPairingCode(offer)
        val approved = base.copy(
            approvedRequestHashBase64 = Base64.getEncoder().encodeToString(requestHash),
            approvedResponseBytes = response,
            responseSent = false,
        )
        activeOutgoingPairing = approved
        withContext(AccountGenerationElement(generation)) {
            http.postPairingResponse(offer.serverAddress, pairingIdHex, response)
        }
        activeOutgoingPairing = approved.copy(responseSent = true)
        return PairingApprovalResult.WaitingForDevice
    }

    suspend fun pollPairingOfferCompletion(offer: PairingOffer): PairingApprovalResult = pairingMutex.withLock {
        val started = vault.beginAccountWork() ?: throw IllegalStateException("Sync is not connected.")
        val config = started.first
        val generation = started.second
        val now = System.currentTimeMillis() / 1000L
        if (now >= offer.expiresAt) {
            activeOutgoingPairing = null
            throw PairingExpiredException("Pairing code expired. Start again.")
        }
        val pairingIdHex = SyncCrypto.hexEncode(offer.pairingKeys.pairingId)
        val active = activeOutgoingPairing
        if (active == null || SyncCrypto.hexEncode(active.offer.pairingKeys.pairingId) != pairingIdHex) {
            throw IllegalStateException("Pairing session is no longer active.")
        }
        val expectedHash = active.approvedRequestHashBase64 ?: return PairingApprovalResult.NoMatchingRequest
        val savedResponse = active.approvedResponseBytes
        if (!active.responseSent && savedResponse != null) {
            withContext(AccountGenerationElement(generation)) {
                http.postPairingResponse(offer.serverAddress, pairingIdHex, savedResponse)
            }
            activeOutgoingPairing = active.copy(responseSent = true)
        }

        withContext(AccountGenerationElement(generation)) {
            pollRemoteDevices(config)
        }
        val nowAfter = System.currentTimeMillis() / 1000L
        if (nowAfter >= offer.expiresAt) {
            activeOutgoingPairing = null
            throw PairingExpiredException("Pairing code expired. Start again.")
        }

        val devices = deviceDao.getDevicesForAccount(config.accountIdHex)
        val matched = devices.firstOrNull {
            it.idHex != config.deviceIdHex && it.requestHashBase64 == expectedHash
        }
        if (matched != null) {
            activeOutgoingPairing = null
            _state.value = _state.value.copy(devices = readDeviceEntries(config))
            return PairingApprovalResult.Paired(matched.name)
        }
        PairingApprovalResult.WaitingForDevice
    }

    fun confirmRecoveryKeySaved() {
        vault.markRecoveryConfirmed()
        _state.value = _state.value.copy(pendingRecoveryKey = null)
    }

    suspend fun clearHistoryAcrossDevices() {
        val clearAtMs = System.currentTimeMillis()
        repository.clearAllHistory(clearAtMs)
        if (isConnected()) {
            vault.setPendingClearHistoryAt(clearAtMs)
            requestBackgroundSync()
        }
    }

    suspend fun disconnect() = syncMutex.withLock {
        val started = vault.beginAccountWork()
        var revokeCancelled: CancellationException? = null
        if (started != null && !serverEndedAccount) {
            try {
                withContext(AccountGenerationElement(started.second)) {
                    http.revokeOwnGrant(started.first.serverAddress, started.first.accountKeys)
                }
            } catch (cancelled: CancellationException) {
                revokeCancelled = cancelled
            }
        }
        serverEndedAccount = false
        val oldAccountId = vault.activeAccountIdHex()
        activeOutgoingPairing = null
        vault.clearAccount(dropRequestHeaders = true)
        if (oldAccountId != null) {
            withContext(Dispatchers.IO) {
                val staged = stagedUploadDao.getForAccount(oldAccountId)
                for (entry in staged) {
                    stagedSealedFile(entry.fileIdHex).delete()
                }
                database.withTransaction {
                    clipDao.deleteTombstonesForAccount(oldAccountId)
                    clipDao.clearSyncMetadataForLiveAccountClips(oldAccountId)
                    snippetDao.detachFromAccount(oldAccountId)
                    quicklinkDao.detachFromAccount(oldAccountId)
                    savedItemDao.detachFromAccount(oldAccountId)
                    noticeDao.deleteForAccount(oldAccountId)
                    deviceDao.deleteForAccount(oldAccountId)
                    stagedUploadDao.deleteForAccount(oldAccountId)
                    pendingFileRemovalDao.deleteForAccount(oldAccountId)
                }
            }
        }
        settingsStore.forgetSyncedSettings()
        WorkManager.getInstance(context).cancelUniqueWork(PERIODIC_WORK_NAME)
        _state.value = SyncUiState(webClientAddress = vault.loadWebClientAddress())
        revokeCancelled?.let { throw it }
    }

    private fun updateWebClientAddress(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) {
            vault.saveWebClientAddress("")
            _state.value = _state.value.copy(webClientAddress = "")
            return null
        }
        val withScheme = if (trimmed.contains("://")) trimmed else "https://$trimmed"
        val parsed = try {
            parseAddress(withScheme)
        } catch (error: IllegalArgumentException) {
            return error.message ?: "Enter a valid https address."
        }
        val canonical = stripDefaultPort(parsed.canonical)
        val serverAddress = vault.loadConfig()?.serverAddress
        if (!serverAddress.isNullOrBlank() && isApiHostCoveredByClient(canonical, serverAddress)) {
            return SEPARATE_WEB_CLIENT_HOST_ERROR
        }
        vault.saveWebClientAddress(canonical)
        _state.value = _state.value.copy(webClientAddress = canonical)
        return null
    }

    suspend fun createShareLink(
        clip: ClipEntity,
        shouldContinue: () -> Boolean = { true },
    ): ShareLink {
        if (!shouldContinue()) throw IllegalStateException("Unlock Yank to share clips.")
        val started = vault.beginAccountWork()
            ?: throw IllegalStateException("Set up sync first to create share links.")
        val config = started.first
        return withContext(AccountGenerationElement(started.second)) {
        // The server answers for the web client when the invite named no other address.
        val clientAddress = vault.loadWebClientAddress().trim()
        val clientOrigin = clientAddress.ifEmpty { config.serverAddress }
        if (clientAddress.isNotEmpty() && isApiHostCoveredByClient(clientAddress, config.serverAddress)) {
            throw IllegalStateException(SEPARATE_WEB_CLIENT_HOST_ERROR)
        }
        val payloadJson = if (clip.type == ClipRepository.TYPE_IMAGE && clip.imageFilename != null) {
            val file = repository.imageFileFor(clip.imageFilename)
            if (!file.exists()) throw IllegalStateException("Image file is missing.")
            val bytes = withContext(Dispatchers.IO) { file.readBytes() }
            val (mime, ext) = ClipRepository.detectImageMime(bytes)
            val name = clip.textContent?.takeIf { it.isNotBlank() } ?: "image.$ext"
            canonicalJson(
                JsonObject(
                    mapOf(
                        "v" to JsonPrimitive(1),
                        "kind" to JsonPrimitive("image"),
                        "name" to JsonPrimitive(name),
                        "mime" to JsonPrimitive(mime),
                        "data" to JsonPrimitive(SyncCrypto.base64UrlEncode(bytes)),
                    ),
                ),
            )
        } else {
            val text = repository.fullTextFor(clip) ?: throw IllegalStateException("Nothing to share.")
            canonicalJson(
                JsonObject(
                    mapOf(
                        "v" to JsonPrimitive(1),
                        "kind" to JsonPrimitive("text"),
                        "text" to JsonPrimitive(text),
                    ),
                ),
            )
        }

        if (!shouldContinue()) throw IllegalStateException("Unlock Yank to share clips.")
        val sealed = SyncCrypto.sealShare(payloadJson.toByteArray(Charsets.UTF_8))
        val expiresAt = (System.currentTimeMillis() / 1000L) + SHARE_LINK_LIFETIME_SECONDS
        http.createShare(
            serverAddress = config.serverAddress,
            keys = config.accountKeys,
            idHex = sealed.idHex,
            ciphertext = sealed.ciphertext,
            expiresAtSeconds = expiresAt,
            oneView = true,
        )
        if (!shouldContinue()) {
            withContext(kotlinx.coroutines.NonCancellable) {
                runCatching {
                    http.deleteShare(config.serverAddress, config.accountKeys, sealed.idHex)
                }
            }
            throw IllegalStateException("Unlock Yank to share clips.")
        }
        val serverOrigin = stripDefaultPort(config.serverAddress)
        val encodedServer = java.net.URLEncoder.encode(serverOrigin, Charsets.UTF_8.name()).replace("+", "%20")
        ShareLink("${stripDefaultPort(clientOrigin)}/#/s/$encodedServer/${sealed.idHex}/${sealed.keyFragment}", expiresAt, sealed.idHex)
        }
    }

    /** Takes a link back from the server when it could not be copied, so no link is left that nobody holds. */
    suspend fun deleteShareLink(link: ShareLink) {
        val started = vault.beginAccountWork() ?: return
        val config = started.first
        withContext(AccountGenerationElement(started.second) + kotlinx.coroutines.NonCancellable) {
            runCatching { http.deleteShare(config.serverAddress, config.accountKeys, link.idHex) }
                .onFailure { Log.w(TAG, "Could not delete a share link that was not copied: ${it.message}") }
        }
    }

    private fun stripDefaultPort(address: String): String {
        val trimmed = address.trim().removeSuffix("/")
        return when {
            trimmed.startsWith("https://") && trimmed.endsWith(":443") -> trimmed.removeSuffix(":443")
            trimmed.startsWith("http://") && trimmed.endsWith(":80") -> trimmed.removeSuffix(":80")
            else -> trimmed
        }
    }

    suspend fun listInboxTokens(): List<InboxTokenInfo> {
        val started = vault.beginAccountWork() ?: return emptyList()
        return withContext(AccountGenerationElement(started.second)) {
            http.listInboxTokens(started.first.serverAddress, started.first.accountKeys)
        }
    }

    suspend fun createInboxToken(name: String, kind: String): CreatedInboxTokenResponse {
        val started = vault.beginAccountWork() ?: throw IllegalStateException("Sync is not connected.")
        val config = started.first
        return withContext(AccountGenerationElement(started.second)) {
        val sendsKey = kind == "webhook" || kind == "agent"
        val registeredRecord = if (sendsKey) {
            putInboxRecord(config.serverAddress, config.accountKeys)
        } else {
            null
        }
        val created = http.createInboxToken(config.serverAddress, config.accountKeys, name, kind)
        if (!sendsKey) return@withContext created
        val payload = if (registeredRecord != null) {
            JsonObject(
                linkedMapOf(
                    "server" to JsonPrimitive(config.serverAddress),
                    "account" to JsonPrimitive(config.accountIdHex),
                    "token" to JsonPrimitive(created.token),
                    "name" to JsonPrimitive(name),
                    "kind" to JsonPrimitive(kind),
                    "inboxRecord" to JsonPrimitive(SyncCrypto.base64UrlEncode(registeredRecord)),
                ),
            )
        } else {
            JsonObject(
                linkedMapOf(
                    "server" to JsonPrimitive(config.serverAddress),
                    "account" to JsonPrimitive(config.accountIdHex),
                    "token" to JsonPrimitive(created.token),
                    "name" to JsonPrimitive(name),
                    "kind" to JsonPrimitive(kind),
                    "inboxKey" to JsonPrimitive(SyncCrypto.base64UrlEncode(config.accountKeys.inboxPublicKey)),
                ),
            )
        }
        val encoded = SyncCrypto.base64UrlEncode(
            json.encodeToString(JsonObject.serializer(), payload).toByteArray(Charsets.UTF_8),
        )
        val prefix = if (registeredRecord != null) SEND_KEY_V2_PREFIX else SEND_KEY_PREFIX
        created.copy(token = prefix + encoded)
        }
    }

    suspend fun deleteInboxToken(idHex: String) {
        val started = vault.beginAccountWork() ?: return
        withContext(AccountGenerationElement(started.second)) {
            http.deleteInboxToken(started.first.serverAddress, started.first.accountKeys, idHex)
        }
    }

    suspend fun syncNow(): Result<Unit> = syncMutex.withLock {
        runCatching { runSyncUnlocked() }
    }

    fun startLanBrowse() = lan.acquire()

    fun stopLanBrowse() = lan.release()

    /**
     * Sends [text] to be typed on the computer [deviceIdHex]. When the computer is on the local network and takes it there, that
     * is all. Otherwise it is a notice that goes with the next sync and runs out after five minutes, with the same id either
     * way. [TypedTextPath.NotSent] when sync is off.
     */
    suspend fun sendTypedText(deviceIdHex: String, text: String): TypedTextPath {
        val config = vault.loadConfig() ?: return TypedTextPath.NotSent
        val now = System.currentTimeMillis()
        val notice = NoticeEntity(
            id = SyncCrypto.hexEncode(SyncCrypto.randomBytes(SyncCrypto.ID_LENGTH)),
            syncAccountId = config.accountIdHex,
            deletedAtMs = null,
            type = NoticeEntity.TYPE_TYPED_TEXT,
            fromDevice = config.deviceIdHex,
            toDevice = deviceIdHex,
            createdAtMs = now,
            expiresAtMs = now + NoticeEntity.TYPED_TEXT_LIFETIME_MS,
            title = null,
            body = null,
            text = text.takeCharacters(NoticeEntity.MAX_TEXT),
            detailJson = null,
            syncPosition = 0L,
            dirty = true,
            shown = true,
        )
        if (lan.send(config, deviceIdHex, notice.id) { noticesSync.seal(config, notice) }) return TypedTextPath.Network
        noticesSync.create(config, notice)
        requestBackgroundSync()
        return TypedTextPath.NextSync
    }

    fun requestBackgroundSync() {
        if (!isConnected()) return
        val current = _state.value
        if (!current.isSyncing &&
            current.statusText != "Syncing…" &&
            current.statusText != STATUS_WAITING_FOR_BACKGROUND_SYNC
        ) {
            _state.value = current.copy(
                statusText = STATUS_WAITING_FOR_BACKGROUND_SYNC,
                errorMessage = null,
            )
        }
        syncScope.launch {
            if (vault.loadConfig() == null) {
                val latest = _state.value
                if (!latest.isSyncing && latest.statusText == STATUS_WAITING_FOR_BACKGROUND_SYNC) {
                    _state.value = latest.copy(statusText = "Off")
                }
                return@launch
            }
            syncNow()
        }
        val requestBuilder = OneTimeWorkRequestBuilder<SyncWorker>()
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            requestBuilder.setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
        }
        WorkManager.getInstance(context)
            .enqueueUniqueWork(IMMEDIATE_WORK_NAME, ExistingWorkPolicy.APPEND_OR_REPLACE, requestBuilder.build())
    }

    fun schedulePeriodicSync() {
        if (!isConnected()) return
        val request = PeriodicWorkRequestBuilder<SyncWorker>(15, TimeUnit.MINUTES)
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .build()
        WorkManager.getInstance(context)
            .enqueueUniquePeriodicWork(PERIODIC_WORK_NAME, ExistingPeriodicWorkPolicy.KEEP, request)
    }

    private suspend fun adoptOfflineClipsIntoAccount(accountId: String) = withContext(Dispatchers.IO) {
        database.withTransaction {
            val unowned = clipDao.getLiveClipsOutsideAccount(accountId).filter { it.syncAccountId == null }
            for (clip in unowned) {
                clipDao.upsert(
                    clip.copy(
                        syncAccountId = accountId,
                        syncPosition = 0L,
                        dirty = true,
                        localRevision = clip.localRevision + 1L,
                        fileDescriptorJson = null,
                        remoteClipJson = null,
                    ),
                )
            }
        }
    }

    private suspend fun runSyncUnlocked() {
        val generation = vault.beginAccountWork()?.second ?: return
        withContext(AccountGenerationElement(generation)) {
        var config = vault.loadConfig() ?: return@withContext
        _state.value = _state.value.copy(
            connected = true,
            serverAddress = config.serverAddress,
            accountIdHex = config.accountIdHex,
            accountIdShort = config.accountIdHex.take(8),
            isSyncing = true,
            statusText = "Syncing…",
            errorMessage = null,
        )
        try {
            withContext(Dispatchers.IO) { removeStalePartialDownloads() }
            val info = http.getInfo(config.serverAddress)
            if (1 !in info.versions) {
                throw IllegalStateException("This version of Yank cannot sync with your server.")
            }

            if (info.rotatesKeys) {
                if (keyChain.maintain(config)) config = vault.loadConfig() ?: return@withContext
                _state.value = _state.value.copy(pendingRecoveryKey = pendingRecoveryText(config))
            }

            if (config.pendingMarkerWrite) {
                writeAccountMarker(config.serverAddress, config.accountKeys)
                vault.markMarkerWritten()
                config = vault.loadConfig() ?: return@withContext
            }
            if (!config.inboxRecordRegistered ||
                (SyncPostQuantum.xwingWorks && !config.inboxXWingRegistered)
            ) {
                registerInboxKeySafe(config.serverAddress, config.accountKeys)
                config = vault.loadConfig() ?: return@withContext
            }
            if (config.pendingDeviceRegistration) {
                val requestHash = config.pendingRequestHashBase64?.let { Base64.getDecoder().decode(it) }
                registerOwnDevice(config, requestHash)
                vault.markDeviceRegistered()
                config = vault.loadConfig() ?: return@withContext
            }

            val unavailable = mutableSetOf<String>()
            serverOutOfSpace = false
            var hadRecordIssues = false
            var reportedUnopenable = false
            val nowMs = System.currentTimeMillis()
            val needsInventory = config.needsInventory ||
                config.pendingClearHistoryAtMs > 0L ||
                (nowMs - config.lastInventoryAtMs >= INVENTORY_INTERVAL_MS)

            if (needsInventory) {
                val invIssues = reconcileInventory(config, info, unavailable)
                if (invIssues) hadRecordIssues = true
                vault.markInventoryCompleted(System.currentTimeMillis(), fullyComplete = !invIssues)
                config = vault.loadConfig() ?: return@withContext
            }

            val (pullIssues, inboxCount) = pullChanges(config, info, unavailable)
            if (pullIssues) hadRecordIssues = true

            if (inboxCount > 0) {
                val inboxPass = pullAndImportInbox(config, info)
                if (inboxPass.reportedUnopenable) reportedUnopenable = true
                if (inboxPass.imported > 0) {
                    config = vault.loadConfig() ?: return@withContext
                    val (postPullIssues, _) = pullChanges(config, info, unavailable)
                    if (postPullIssues) hadRecordIssues = true
                }
            }

            if (config.pendingClearHistoryAtMs > 0L) {
                applyClearHistoryBoundary(config.accountIdHex, config.pendingClearHistoryAtMs)
            }

            if (pushSettingsReportingIssue(config)) hadRecordIssues = true

            repository.migrateProtectedClipsToSaved()
            if (pushDirtySaved(config, info)) hadRecordIssues = true
            if (savedSync.pushDirty(config, info)) hadRecordIssues = true
            noticesSync.deleteExpired(config, System.currentTimeMillis())
            if (noticesSync.pushDirty(config, info)) hadRecordIssues = true
            showNotices(config)

            val pushIssues = pushDirtyClips(config, info, unavailable)
            if (pushIssues) hadRecordIssues = true

            deleteRemovedFiles(config)

            if (config.pendingClearHistoryAtMs > 0L && !hadRecordIssues) {
                val remainingDirty = clipDao.getDirtyClipsForAccount(config.accountIdHex)
                if (remainingDirty.isEmpty()) {
                    vault.setPendingClearHistoryAt(0L)
                }
            }

            val syncedAt = System.currentTimeMillis()
            vault.updateLastSyncedAt(syncedAt)
            val listing = loadDeviceEntries(config)
            serverEndedAccount = false
            if (vault.isRetired()) vault.clearRetired()
            val notices = ArrayList<String>(2)
            if (reportedUnopenable) notices.add(InboxNeedsAnotherDeviceException.MESSAGE)
            if (serverOutOfSpace) notices.add(OUT_OF_SPACE_MESSAGE)
            if (hadRecordIssues) notices.add("Some records could not sync. Yank will try again.")
            _state.value = _state.value.copy(
                isSyncing = false,
                lastSyncedAtMs = syncedAt,
                statusText = if (hadRecordIssues) "Sync problem" else "Synced just now",
                errorMessage = notices.joinToString("\n").ifEmpty { null },
                accountRemoved = false,
            ).withListing(listing)
        } catch (cancelled: CancellationException) {
            _state.value = _state.value.copy(isSyncing = false)
            throw cancelled
        } catch (error: Exception) {
            if (error is SyncHttpException && error.accountGone) {
                serverEndedAccount = true
                vault.retire()
            }
            Log.w(TAG, "Sync failed: ${error.message}", error)
            vault.markNeedsInventory(true)
            _state.value = _state.value.copy(
                isSyncing = false,
                statusText = "Sync problem",
                errorMessage = syncFailureMessage(error),
                accountRemoved = serverEndedAccount,
            )
            throw error
        }
        }
    }

    private suspend fun applyClearHistoryBoundary(accountId: String, clearAtMs: Long) = withContext(Dispatchers.IO) {
        database.withTransaction {
            val liveClips = clipDao.getLiveClipsForAccount(accountId)
            for (clip in liveClips) {
                val newestClock = maxOf(
                    clip.timestampMs,
                    clip.modifiedAtMs,
                    clip.pinnedAtMs,
                    clip.bookmarkedAtMs,
                    clip.tagsAtMs,
                )
                if (newestClock <= clearAtMs) {
                    clip.imageFilename?.let { repository.removeUnreferencedImageFile(it, clip.id) }
                    clip.textFilename?.let { repository.removeUnreferencedTextFile(it, clip.id) }
                    val deletedAt = maxOf(clearAtMs, newestClock + 1L)
                    clipDao.upsert(
                        clip.copy(
                            textContent = null,
                            textFilename = null,
                            imageFilename = null,
                            imageSha256 = null,
                            sourceApp = null,
                            sourcePackage = null,
                            isPinned = false,
                            isBookmarked = false,
                            deletedAtMs = deletedAt,
                            pendingDeleteAtMs = null,
                            modifiedAtMs = deletedAt,
                            dirty = true,
                            localRevision = clip.localRevision + 1L,
                            remoteClipJson = null,
                        ),
                    )
                }
            }
        }
    }

    private suspend fun writeAccountMarker(address: String, keys: AccountKeys) {
        val markerJson = """{"v":1}""".toByteArray(Charsets.UTF_8)
        val sealed = SyncCrypto.sealRecord(
            jsonBytes = markerJson,
            accountId = keys.accountId,
            dataKey = keys.dataKey,
            collection = COLLECTION_ACCOUNT,
            recordId = SyncCrypto.FIXED_RECORD_ID,
        )
        try {
            http.putRecord(
                serverAddress = address,
                keys = keys,
                collection = COLLECTION_ACCOUNT,
                idHex = SyncCrypto.FIXED_RECORD_ID_HEX,
                writeSalt = sealed.writeSalt,
                ciphertext = sealed.ciphertext,
                basedOnPosition = null,
            )
        } catch (conflict: SyncHttpException) {
            if (conflict.statusCode != 412 || conflict.conflictRecord == null) throw conflict
            openAndValidateMarker(conflict.conflictRecord, keys)
        }
    }

    private suspend fun signInAndCheckMarker(address: String, keys: AccountKeys, recoveryAuthorityKey: ByteArray? = null) {
        try {
            http.signIn(address, keys, recoveryAuthorityKey)
        } catch (error: SyncHttpException) {
            if (error.errorCode == "oidc-required") {
                throw IllegalStateException("This server requires a separate sign-in.")
            }
            if (error.statusCode == 400 && error.errorCode == "invalid_grant" && !error.accountGone) {
                throw IllegalStateException("No account was found for this key on this server.")
            }
            throw error
        }
        try {
            verifyAccountMarker(address, keys)
        } catch (error: Exception) {
            withContext(Dispatchers.IO) { vault.deleteGrant(keys.accountHeader) }
            if (error is SyncHttpException && error.errorCode == "oidc-required") {
                throw IllegalStateException("This server requires a separate sign-in.")
            }
            if (error is SyncHttpException && error.statusCode == 401) {
                throw IllegalStateException("This device is no longer authorised.")
            }
            throw error
        }
    }

    private suspend fun verifyAccountMarker(address: String, keys: AccountKeys) {
        val record = try {
            http.getRecord(address, keys, COLLECTION_ACCOUNT, SyncCrypto.FIXED_RECORD_ID_HEX)
        } catch (error: SyncHttpException) {
            if (error.statusCode == 404) {
                throw IllegalStateException("No account was found for this key on this server.")
            }
            throw error
        }
        openAndValidateMarker(record, keys)
    }

    private fun openAndValidateMarker(record: RemoteRecord, keys: AccountKeys) {
        val plain = SyncCrypto.openRecordForAccount(
            writeSalt = SyncCrypto.base64UrlDecode(record.salt),
            ciphertext = SyncCrypto.base64UrlDecode(record.ciphertext),
            keys = keys,
            collection = COLLECTION_ACCOUNT,
            recordId = SyncCrypto.FIXED_RECORD_ID,
        )
        val obj = json.parseToJsonElement(String(plain, Charsets.UTF_8)).jsonObject
        if (obj["v"]?.jsonPrimitive?.intOrNull != 1) {
            throw IllegalStateException("Unsupported account marker version.")
        }
    }

    private suspend fun registerInboxKeySafe(address: String, keys: AccountKeys) {
        putInboxRecord(address, keys)
    }

    private suspend fun putInboxRecord(address: String, keys: AccountKeys): ByteArray? {
        val record = SyncCrypto.inboxKeyRecord(keys)
        val parsed = SyncCrypto.parseInboxKeyRecord(record)
        return try {
            http.putInboxKey(address, keys, record)
            vault.markInboxKeyRegistered(parsed.hasXWing)
            if (parsed.hasXWing) record else null
        } catch (error: SyncHttpException) {
            if (error.statusCode == 409 && error.errorCode == "inbox-key-downgrade" && !parsed.hasXWing) {
                vault.markInboxKeyRegistered(false)
                null
            } else {
                throw error
            }
        }
    }

    private suspend fun registerOwnDevice(config: StoredSyncConfig, requestHash: ByteArray?) {
        val deviceIdBytes = vault.deviceIdBytes()
        val deviceIdHex = SyncCrypto.hexEncode(deviceIdBytes)
        val nowMillis = System.currentTimeMillis()
        val stdBase64 = Base64.getEncoder()
        val requestHashB64 = requestHash?.let { stdBase64.encodeToString(it) }
        val existing = deviceDao.getById(config.accountIdHex, deviceIdHex)
        val nameChangedAt = maxOf(nowMillis, (existing?.nameChangedAt?.let(::deviceClockMillis) ?: 0L) + 1L)
        val platformChangedAt = maxOf(nowMillis, (existing?.platformChangedAt?.let(::deviceClockMillis) ?: 0L) + 1L)
        val requestHashChangedAt = maxOf(nowMillis, (existing?.requestHashChangedAt?.let(::deviceClockMillis) ?: 0L) + 1L)

        val deviceObj = JsonObject(
            mapOf(
                "v" to JsonPrimitive(1),
                "id" to JsonPrimitive(stdBase64.encodeToString(deviceIdBytes)),
                "name" to JsonObject(mapOf("value" to JsonPrimitive(repository.deviceName), "changedAt" to JsonPrimitive(nameChangedAt))),
                "platform" to JsonObject(mapOf("value" to JsonPrimitive("android"), "changedAt" to JsonPrimitive(platformChangedAt))),
                "pushHandle" to JsonObject(mapOf("value" to JsonNull, "changedAt" to JsonPrimitive(nowMillis))),
                "requestHash" to JsonObject(
                    mapOf(
                        "value" to (requestHashB64?.let { JsonPrimitive(it) } ?: JsonNull),
                        "changedAt" to JsonPrimitive(requestHashChangedAt),
                    ),
                ),
            ),
        )
        val envelope = JsonObject(
            mapOf(
                "v" to JsonPrimitive(1),
                "files" to JsonObject(emptyMap()),
                "item" to deviceObj,
            ),
        )
        val sealed = SyncCrypto.sealRecord(
            jsonBytes = canonicalJson(envelope).toByteArray(Charsets.UTF_8),
            accountId = config.accountKeys.accountId,
            dataKey = config.accountKeys.dataKey,
            collection = COLLECTION_DEVICES,
            recordId = deviceIdBytes,
        )
        var basedOn: Long? = existing?.syncPosition?.takeIf { it > 0L }
        repeat(3) {
            try {
                val pos = http.putRecord(
                    config.serverAddress,
                    config.accountKeys,
                    COLLECTION_DEVICES,
                    deviceIdHex,
                    sealed.writeSalt,
                    sealed.ciphertext,
                    basedOn,
                )
                deviceDao.upsert(
                    SyncDeviceEntity(
                        accountId = config.accountIdHex,
                        idHex = deviceIdHex,
                        name = repository.deviceName,
                        nameChangedAt = nameChangedAt,
                        platform = "android",
                        platformChangedAt = platformChangedAt,
                        requestHashBase64 = requestHashB64,
                        requestHashChangedAt = requestHashChangedAt,
                        syncPosition = pos,
                    ),
                )
                return
            } catch (conflict: SyncHttpException) {
                if (conflict.statusCode == 412 && conflict.conflictRecord != null) {
                    basedOn = conflict.conflictRecord.position
                } else if (conflict.statusCode == 412) {
                    basedOn = null
                } else {
                    throw conflict
                }
            }
        }
        throw IllegalStateException("Could not register this device after repeated conflicts.")
    }

    private suspend fun pollRemoteDevices(config: StoredSyncConfig) {
        var cursor: String? = null
        while (true) {
            val page = http.listRecords(config.serverAddress, config.accountKeys, after = cursor, limit = 100)
            for (entry in page.records) {
                if (entry.collection != COLLECTION_DEVICES) continue
                val existing = deviceDao.getById(config.accountIdHex, entry.id)
                if (existing != null && existing.syncPosition >= entry.position) continue
                val record = http.getRecord(config.serverAddress, config.accountKeys, COLLECTION_DEVICES, entry.id)
                val info = ServerInfo()
                applyRemoteRecord(config, info, record)
            }
            if (!page.more || page.next.isEmpty() || page.next == cursor) break
            cursor = page.next
        }
    }

    private suspend fun reconcileInventory(
        config: StoredSyncConfig,
        info: ServerInfo,
        unavailable: MutableSet<String>,
    ): Boolean {
        var cursor: String? = null
        var hadIssues = false
        while (true) {
            val page = http.listRecords(config.serverAddress, config.accountKeys, after = cursor, limit = 100)
            for (entry in page.records) {
                if (entry.collection !in SYNCED_COLLECTIONS) continue
                if (!needsInventoryFetch(config, entry)) continue
                val recordKey = "${entry.collection}/${entry.id}"
                try {
                    val record = http.getRecord(config.serverAddress, config.accountKeys, entry.collection, entry.id)
                    val ok = applyRemoteRecord(config, info, record)
                    if (!ok) {
                        hadIssues = true
                        unavailable.add(recordKey)
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: SyncHttpException) {
                    if (isFatalSyncHttpError(error)) throw error
                    Log.w(TAG, "Inventory fetch failed for $recordKey: ${error.message}")
                    hadIssues = true
                    unavailable.add(recordKey)
                } catch (error: Exception) {
                    Log.w(TAG, "Inventory apply failed for $recordKey: ${error.message}")
                    hadIssues = true
                    unavailable.add(recordKey)
                }
            }
            if (!page.more || page.next.isEmpty() || page.next == cursor) break
            cursor = page.next
        }
        return hadIssues
    }

    private suspend fun needsInventoryFetch(config: StoredSyncConfig, entry: RecordInventoryEntry): Boolean {
        return when (entry.collection) {
            COLLECTION_CLIPS -> {
                val local = clipDao.getById(entry.id) ?: return true
                if (local.syncAccountId != config.accountIdHex) return true
                if (local.syncPosition < entry.position) return true
                if (local.deletedAtMs == null) {
                    if (local.type == ClipRepository.TYPE_IMAGE && local.imageFilename != null &&
                        !repository.imageFileFor(local.imageFilename).exists()
                    ) {
                        return true
                    }
                    if (local.type == ClipRepository.TYPE_TEXT && local.textFilename != null &&
                        !repository.textFileFor(local.textFilename).exists()
                    ) {
                        return true
                    }
                }
                false
            }
            COLLECTION_SNIPPETS -> {
                val local = snippetDao.getById(entry.id) ?: return true
                local.syncAccountId != config.accountIdHex || local.syncPosition < entry.position
            }
            COLLECTION_QUICKLINKS -> {
                val local = quicklinkDao.getById(entry.id) ?: return true
                local.syncAccountId != config.accountIdHex || local.syncPosition < entry.position
            }
            COLLECTION_SAVED -> savedSync.needsFetch(config, entry)
            COLLECTION_NOTICES -> noticesSync.needsFetch(config, entry)
            COLLECTION_SETTINGS -> settingsStore.syncedSettingsPosition < entry.position
            COLLECTION_DEVICES -> {
                val local = deviceDao.getById(config.accountIdHex, entry.id) ?: return true
                local.syncPosition < entry.position
            }
            else -> false
        }
    }

    private suspend fun pullChanges(
        config: StoredSyncConfig,
        info: ServerInfo,
        unavailable: MutableSet<String>,
    ): Pair<Boolean, Int> {
        var cursor = config.bookmark
        var inboxCount = 0
        var canAdvanceBookmark = true
        var hadIssues = false
        while (true) {
            val page = http.getChanges(config.serverAddress, config.accountKeys, after = cursor, limit = 100, waitSeconds = 0)
            inboxCount = page.inbox
            var pageHadIssue = false
            for (remote in page.records) {
                val ok = applyRemoteRecord(config, info, remote)
                if (!ok) {
                    pageHadIssue = true
                    hadIssues = true
                    unavailable.add("${remote.collection}/${remote.id}")
                }
            }
            if (pageHadIssue) {
                canAdvanceBookmark = false
                vault.markNeedsInventory(true)
            }
            val nextCursor = maxOf(cursor, page.next)
            if (canAdvanceBookmark && nextCursor > cursor) {
                vault.updateBookmark(nextCursor, System.currentTimeMillis())
            }
            cursor = nextCursor
            if (!page.more) break
        }
        return hadIssues to inboxCount
    }

    internal suspend fun applyRemoteRecord(
        config: StoredSyncConfig,
        info: ServerInfo,
        remote: RemoteRecord,
    ): Boolean {
        if (remote.collection == COLLECTION_ACCOUNT) return true
        if (remote.collection !in SYNCED_COLLECTIONS) return true
        val plain = try {
            val recordId = SyncCrypto.hexDecode(remote.id)
            val ciphertext = SyncCrypto.base64UrlDecode(remote.ciphertext)
            if (ciphertext.size.toLong() > info.maxRecordBytes) {
                Log.w(TAG, "Record ${remote.collection}/${remote.id} exceeds maxRecordBytes")
                return false
            }
            SyncCrypto.openRecordForAccount(
                writeSalt = SyncCrypto.base64UrlDecode(remote.salt),
                ciphertext = ciphertext,
                keys = config.accountKeys,
                collection = remote.collection,
                recordId = recordId,
            )
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(TAG, "Unreadable record ${remote.collection}/${remote.id}: ${error.message}")
            return false
        }

        val envelope = try {
            json.parseToJsonElement(String(plain, Charsets.UTF_8)).jsonObject
        } catch (error: Exception) {
            Log.w(TAG, "Malformed JSON envelope for ${remote.collection}/${remote.id}: ${error.message}")
            return false
        }
        val item = envelope["item"]?.jsonObject ?: return false
        val filesObj = envelope["files"]?.jsonObject ?: JsonObject(emptyMap())

        return try {
            when (remote.collection) {
                COLLECTION_CLIPS -> mergeRemoteClip(config, info, remote.id, remote.position, item, filesObj)
                COLLECTION_SNIPPETS -> {
                    mergeRemoteSnippet(config.accountIdHex, remote.id, remote.position, item)
                    true
                }
                COLLECTION_QUICKLINKS -> {
                    mergeRemoteQuicklink(config.accountIdHex, remote.id, remote.position, item)
                    true
                }
                COLLECTION_SAVED -> savedSync.mergeRemote(config, info, remote.id, remote.position, item, filesObj)
                COLLECTION_NOTICES -> {
                    noticesSync.mergeRemote(config, remote.id, remote.position, item)
                    true
                }
                COLLECTION_SETTINGS -> {
                    mergeRemoteSettings(remote.position, item)
                    true
                }
                COLLECTION_DEVICES -> {
                    mergeRemoteDevice(config.accountIdHex, remote.id, remote.position, item)
                    true
                }
                else -> true
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: SyncHttpException) {
            if (isFatalSyncHttpError(error)) throw error
            Log.w(TAG, "Failed applying ${remote.collection}/${remote.id}: ${error.message}")
            false
        } catch (error: Exception) {
            Log.w(TAG, "Failed applying ${remote.collection}/${remote.id}: ${error.message}")
            false
        }
    }

    private suspend fun mergeRemoteClip(
        config: StoredSyncConfig,
        info: ServerInfo,
        idHex: String,
        position: Long,
        item: JsonObject,
        filesObj: JsonObject,
    ): Boolean {
        val remoteDeletedAt = item["deletedAt"]?.jsonPrimitive?.longOrNull
        val remoteClipObj = item["clip"]?.jsonObject
        if ((remoteDeletedAt == null) == (remoteClipObj == null)) return false

        if (remoteDeletedAt != null) {
            withContext(Dispatchers.IO) {
                database.withTransaction {
                    val freshLocal = clipDao.getById(idHex)
                    val sameAccountLocal = freshLocal?.takeIf { it.syncAccountId == config.accountIdHex }
                    if (sameAccountLocal != null && sameAccountLocal.deletedAtMs == null) {
                        val localParsed = parseLocalClip(sameAccountLocal)
                        if (!deleteOutranksLive(remoteDeletedAt, localParsed)) {
                            // Local live clip outranks the remote delete (e.g. pinned/reused after delete).
                            clipDao.upsert(
                                sameAccountLocal.copy(
                                    syncPosition = maxOf(sameAccountLocal.syncPosition, position),
                                    dirty = true,
                                ),
                            )
                            return@withTransaction
                        }
                        sameAccountLocal.imageFilename?.let { repository.removeUnreferencedImageFile(it, idHex) }
                        sameAccountLocal.textFilename?.let { repository.removeUnreferencedTextFile(it, idHex) }
                    }
                    val finalDeletedAt = maxOf(
                        remoteDeletedAt,
                        sameAccountLocal?.deletedAtMs ?: 0L,
                        sameAccountLocal?.modifiedAtMs ?: 0L,
                    )
                    val needsUpload = sameAccountLocal?.dirty == true && finalDeletedAt > remoteDeletedAt
                    val tombstone = ClipEntity(
                        id = idHex,
                        type = ClipRepository.TYPE_TEXT,
                        textContent = null,
                        textFilename = null,
                        imageFilename = null,
                        imageSha256 = null,
                        sourceApp = null,
                        sourcePackage = null,
                        timestampMs = finalDeletedAt,
                        modifiedAtMs = finalDeletedAt,
                        pinnedAtMs = finalDeletedAt,
                        bookmarkedAtMs = finalDeletedAt,
                        tagsAtMs = finalDeletedAt,
                        isPinned = false,
                        isBookmarked = false,
                        deletedAtMs = finalDeletedAt,
                        pendingDeleteAtMs = null,
                        deviceOrigin = "",
                        syncAccountId = config.accountIdHex,
                        syncPosition = maxOf(sameAccountLocal?.syncPosition ?: 0L, position),
                        dirty = needsUpload,
                        localRevision = (freshLocal?.localRevision ?: 0L) + 1L,
                        fileDescriptorJson = null,
                        remoteClipJson = null,
                    )
                    clipDao.upsert(tombstone)
                }
            }
            return true
        }

        val remote = remoteClipObj?.let { parseRemoteClip(it, filesObj) } ?: return false
        val textFileDesc = if (remote.hasTextFile) parseFileDescriptor(filesObj["text"]?.jsonObject) else null
        val imageFileDesc = if (remote.hasImageFile) parseFileDescriptor(filesObj["image"]?.jsonObject) else null
        if (remote.hasTextFile && textFileDesc == null) return false
        if (remote.hasImageFile && imageFileDesc == null) return false

        // Download remote files before the database transaction.
        val initialLocal = clipDao.getById(idHex)?.takeIf { it.syncAccountId == config.accountIdHex }
        val remoteMayWinCapture = shouldDownloadRemoteCapture(initialLocal, remote)

        var downloadedTextTemp: File? = null
        var downloadedImageTemp: File? = null
        var downloadedImageShaHex: String? = null
        var downloadedImageExt: String? = null

        try {
            if (remoteMayWinCapture && textFileDesc != null && remote.type == ClipRepository.TYPE_TEXT) {
                val expectedShaHex = SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(textFileDesc.sha256))
                val existingFile = initialLocal?.textFilename?.let { repository.textFileFor(it) }
                val alreadyHaveExact = existingFile != null && existingFile.exists() &&
                    existingFile.length() == textFileDesc.length &&
                    SyncCrypto.hexEncode(SyncCrypto.sha256File(existingFile).first) == expectedShaHex
                if (!alreadyHaveExact) {
                    downloadedTextTemp = downloadAndOpenFileToTemp(
                        config = config,
                        info = info,
                        descriptor = textFileDesc,
                        maxPlainBytes = MAX_TEXT_BLOB_BYTES,
                    )
                }
            }

            if (remoteMayWinCapture && imageFileDesc != null && remote.type == ClipRepository.TYPE_IMAGE) {
                val expectedShaHex = SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(imageFileDesc.sha256))
                val existingFile = initialLocal?.imageFilename?.let { repository.imageFileFor(it) }
                val alreadyHaveExact = existingFile != null && existingFile.exists() &&
                    initialLocal.imageSha256 == expectedShaHex &&
                    existingFile.length() == imageFileDesc.length
                if (!alreadyHaveExact) {
                    val tempFile = downloadAndOpenFileToTemp(
                        config = config,
                        info = info,
                        descriptor = imageFileDesc,
                        maxPlainBytes = MAX_IMAGE_BLOB_BYTES,
                    )
                    val header = ByteArray(16)
                    val read = tempFile.inputStream().use { it.read(header) }.coerceAtLeast(0)
                    downloadedImageTemp = tempFile
                    downloadedImageShaHex = expectedShaHex
                    downloadedImageExt = ClipRepository.detectImageExtension(header.copyOf(read))
                }
            }

            withContext(Dispatchers.IO) {
                database.withTransaction {
                    val freshAny = clipDao.getById(idHex)
                    val freshLocal = freshAny?.takeIf { it.syncAccountId == config.accountIdHex }

                    if (freshLocal?.deletedAtMs != null) {
                        if (deleteOutranksLive(freshLocal.deletedAtMs, remote)) {
                            val liftedDeletedAt = maxOf(freshLocal.deletedAtMs, remote.modifiedAtMs)
                            clipDao.upsert(
                                freshLocal.copy(
                                    deletedAtMs = liftedDeletedAt,
                                    modifiedAtMs = liftedDeletedAt,
                                    syncPosition = maxOf(freshLocal.syncPosition, position),
                                    dirty = true,
                                ),
                            )
                            return@withTransaction
                        }
                    }

                    val localParsed = freshLocal?.takeIf { it.deletedAtMs == null }?.let { parseLocalClip(it) }
                    val remoteWinsCapture = localParsed == null || remoteCaptureWins(localParsed, remote)

                    val (mergedPinned, mergedPinnedAt) = mergeBoolField(
                        localValue = localParsed?.isPinned,
                        localClock = localParsed?.pinnedAtMs,
                        localModified = localParsed?.modifiedAtMs,
                        remoteValue = remote.isPinned,
                        remoteClock = remote.pinnedAtMs,
                        remoteModified = remote.modifiedAtMs,
                    )
                    val (mergedBookmarked, mergedBookmarkedAt) = mergeBoolField(
                        localValue = localParsed?.isBookmarked,
                        localClock = localParsed?.bookmarkedAtMs,
                        localModified = localParsed?.modifiedAtMs,
                        remoteValue = remote.isBookmarked,
                        remoteClock = remote.bookmarkedAtMs,
                        remoteModified = remote.modifiedAtMs,
                    )
                    val (mergedTags, mergedTagsAt) = mergeTagsField(
                        localTags = localParsed?.tags,
                        localClock = localParsed?.tagsAtMs,
                        localModified = localParsed?.modifiedAtMs,
                        remoteTags = remote.tags,
                        remoteClock = remote.tagsAtMs,
                        remoteModified = remote.modifiedAtMs,
                    )

                    val winningCapture = if (remoteWinsCapture) remote else localParsed
                    val losingCapture = if (remoteWinsCapture) localParsed else remote

                    // Preserve rich attachment metadata from the losing side when the winner lacks it.
                    val mergedHasRichFile = winningCapture.hasRichFile || (losingCapture?.hasRichFile == true)
                    val mergedHasRichContent = winningCapture.hasRichContent || (losingCapture?.hasRichContent == true)

                    // Freshest AI enrichment wins on its own clock.
                    val useRemoteAi = when {
                        localParsed == null -> true
                        localParsed.aiEnrichedAtMs == null && remote.aiEnrichedAtMs == null -> remoteWinsCapture
                        localParsed.aiEnrichedAtMs == null -> true
                        remote.aiEnrichedAtMs == null -> false
                        remote.aiEnrichedAtMs != localParsed.aiEnrichedAtMs -> remote.aiEnrichedAtMs > localParsed.aiEnrichedAtMs
                        else -> canonicalJson(JsonArray(remote.aiTags.map { JsonPrimitive(it) })) >
                            canonicalJson(JsonArray(localParsed.aiTags.map { JsonPrimitive(it) }))
                    }
                    val mergedAiTags = if (useRemoteAi || localParsed == null) remote.aiTags else localParsed.aiTags
                    val mergedAiTitle = if (useRemoteAi || localParsed == null) remote.aiTitle else localParsed.aiTitle
                    val mergedAiEnrichedAt = if (useRemoteAi || localParsed == null) remote.aiEnrichedAtMs else localParsed.aiEnrichedAtMs

                    // Freshest source address wins on its own clock.
                    val useRemoteSource = when {
                        localParsed == null -> true
                        localParsed.sourceChangedAtMs == null && remote.sourceChangedAtMs == null -> remoteWinsCapture
                        localParsed.sourceChangedAtMs == null -> true
                        remote.sourceChangedAtMs == null -> false
                        remote.sourceChangedAtMs != localParsed.sourceChangedAtMs ->
                            remote.sourceChangedAtMs > localParsed.sourceChangedAtMs
                        else -> remoteSourceWinsOnTie(localParsed.sourceObj, remote.sourceObj)
                    }
                    val mergedSourceObj = if (useRemoteSource || localParsed == null) remote.sourceObj else localParsed.sourceObj

                    var finalTextFilename = freshLocal?.textFilename
                    var finalImageFilename = freshLocal?.imageFilename
                    var finalImageSha = freshLocal?.imageSha256

                    if (remoteWinsCapture) {
                        if (remote.type == ClipRepository.TYPE_TEXT) {
                            if (remote.hasTextFile && textFileDesc != null) {
                                val targetName = "$idHex.txt"
                                val textTemp = downloadedTextTemp
                                if (textTemp != null) {
                                    moveTempToClipFile(textTemp, repository.textFileFor(targetName))
                                    downloadedTextTemp = null
                                }
                                finalTextFilename = targetName
                            } else {
                                finalTextFilename?.let { repository.removeUnreferencedTextFile(it, idHex) }
                                finalTextFilename = null
                            }
                            finalImageFilename?.let { repository.removeUnreferencedImageFile(it, idHex) }
                            finalImageFilename = null
                            finalImageSha = null
                        } else if (remote.type == ClipRepository.TYPE_IMAGE) {
                            finalTextFilename?.let { repository.removeUnreferencedTextFile(it, idHex) }
                            finalTextFilename = null
                            val imageTemp = downloadedImageTemp
                            val imageExt = downloadedImageExt
                            val imageSha = downloadedImageShaHex
                            if (imageTemp != null && imageExt != null && imageSha != null) {
                                val targetName = "$idHex.$imageExt"
                                val oldImageName = finalImageFilename
                                if (oldImageName != null && oldImageName != targetName) {
                                    repository.removeUnreferencedImageFile(oldImageName, idHex)
                                }
                                moveTempToClipFile(imageTemp, repository.imageFileFor(targetName))
                                downloadedImageTemp = null
                                finalImageFilename = targetName
                                finalImageSha = imageSha
                            }
                        }
                    }

                    // Merge file descriptors, preserving rich and any unknown descriptors from both sides.
                    val mergedFilesMap = linkedMapOf<String, JsonElement>()
                    val baseFiles = if (remoteWinsCapture) remote.rawFilesObj else localParsed.rawFilesObj
                    val otherFiles = if (remoteWinsCapture) localParsed?.rawFilesObj else remote.rawFilesObj
                    for ((k, v) in baseFiles) mergedFilesMap[k] = v
                    if (mergedHasRichFile && "rich" !in mergedFilesMap) {
                        otherFiles?.get("rich")?.let { mergedFilesMap["rich"] = it }
                    }
                    if (otherFiles != null) {
                        for ((k, v) in otherFiles) {
                            if (k !in mergedFilesMap && k != "text" && k != "image" && k != "rich") {
                                mergedFilesMap[k] = v
                            }
                        }
                    }

                    // Build complete merged clip JSON preserving all Apple/future fields.
                    val mergedClipMap = linkedMapOf<String, JsonElement>()
                    if (losingCapture != null) {
                        for ((k, v) in losingCapture.rawClipObj) mergedClipMap[k] = v
                    }
                    for ((k, v) in winningCapture.rawClipObj) mergedClipMap[k] = v
                    val mergedTimestamp = maxOf(localParsed?.timestampMs ?: 0L, remote.timestampMs)
                    val mergedModified = maxOf(localParsed?.modifiedAtMs ?: 0L, remote.modifiedAtMs)
                    mergedClipMap["type"] = JsonPrimitive(winningCapture.type)
                    mergedClipMap["timestamp"] = JsonPrimitive(mergedTimestamp)
                    mergedClipMap["modifiedAt"] = JsonPrimitive(mergedModified)
                    mergedClipMap["hasTextFile"] = JsonPrimitive("text" in mergedFilesMap)
                    mergedClipMap["hasImageFile"] = JsonPrimitive("image" in mergedFilesMap)
                    mergedClipMap["hasRichFile"] = JsonPrimitive("rich" in mergedFilesMap)
                    mergedClipMap["hasRichContent"] = JsonPrimitive(mergedHasRichContent)
                    mergedClipMap["isPinned"] = JsonPrimitive(mergedPinned)
                    mergedClipMap["isBookmarked"] = JsonPrimitive(mergedBookmarked)
                    mergedClipMap["tags"] = JsonArray(mergedTags.map { JsonPrimitive(it) })
                    mergedClipMap["isTruncated"] = JsonPrimitive(winningCapture.isTruncated)
                    mergedClipMap["aiTags"] = JsonArray(mergedAiTags.map { JsonPrimitive(it) })
                    mergedClipMap["deviceOrigin"] = JsonPrimitive(winningCapture.deviceOrigin)
                    if (winningCapture.deviceOrigin.isNotBlank()) {
                        mergedClipMap["deviceName"] = JsonPrimitive(winningCapture.deviceOrigin)
                    }
                    mergedClipMap["annotationClocks"] = JsonObject(
                        mapOf(
                            "pinnedAt" to JsonPrimitive(mergedPinnedAt),
                            "bookmarkedAt" to JsonPrimitive(mergedBookmarkedAt),
                            "tagsAt" to JsonPrimitive(mergedTagsAt),
                        ),
                    )
                    if (winningCapture.sourceApp != null) {
                        mergedClipMap["sourceApp"] = JsonPrimitive(winningCapture.sourceApp)
                    } else {
                        mergedClipMap.remove("sourceApp")
                    }
                    if (winningCapture.textContent != null) {
                        mergedClipMap["textContent"] = JsonPrimitive(winningCapture.textContent)
                    } else {
                        mergedClipMap.remove("textContent")
                    }
                    if (winningCapture.ocrText != null) {
                        mergedClipMap["ocrText"] = JsonPrimitive(winningCapture.ocrText)
                    } else {
                        mergedClipMap.remove("ocrText")
                    }
                    if (winningCapture.originalSizeBytes != null) {
                        mergedClipMap["originalSizeBytes"] = JsonPrimitive(winningCapture.originalSizeBytes)
                    } else {
                        mergedClipMap.remove("originalSizeBytes")
                    }
                    if (winningCapture.searchIndex != null) {
                        mergedClipMap["searchIndex"] = JsonPrimitive(winningCapture.searchIndex)
                    } else {
                        mergedClipMap.remove("searchIndex")
                    }
                    if (mergedAiTitle != null) {
                        mergedClipMap["aiTitle"] = JsonPrimitive(mergedAiTitle)
                    } else {
                        mergedClipMap.remove("aiTitle")
                    }
                    if (mergedAiEnrichedAt != null) {
                        mergedClipMap["aiEnrichedAt"] = JsonPrimitive(mergedAiEnrichedAt)
                    } else {
                        mergedClipMap.remove("aiEnrichedAt")
                    }
                    if (mergedSourceObj != null) {
                        mergedClipMap["source"] = mergedSourceObj
                    } else {
                        mergedClipMap.remove("source")
                    }

                    val mergedClipJson = canonicalJson(JsonObject(mergedClipMap))
                    val mergedFilesJson = if (mergedFilesMap.isNotEmpty()) canonicalJson(JsonObject(mergedFilesMap)) else null

                    val localHadUnpublishedState = freshLocal?.dirty == true && (
                        !remoteWinsCapture ||
                            mergedPinned != remote.isPinned ||
                            mergedPinnedAt > remote.pinnedAtMs ||
                            mergedBookmarked != remote.isBookmarked ||
                            mergedBookmarkedAt > remote.bookmarkedAtMs ||
                            mergedTags != remote.tags ||
                            mergedTagsAt > remote.tagsAtMs ||
                            mergedTimestamp > remote.timestampMs
                        )

                    val entity = ClipEntity(
                        id = idHex,
                        type = winningCapture.type,
                        textContent = winningCapture.textContent,
                        textFilename = finalTextFilename,
                        imageFilename = finalImageFilename,
                        imageSha256 = finalImageSha,
                        sourceApp = winningCapture.sourceApp,
                        sourcePackage = freshLocal?.sourcePackage,
                        timestampMs = mergedTimestamp,
                        modifiedAtMs = mergedModified,
                        pinnedAtMs = mergedPinnedAt,
                        bookmarkedAtMs = mergedBookmarkedAt,
                        tagsAtMs = mergedTagsAt,
                        isPinned = mergedPinned,
                        isBookmarked = mergedBookmarked,
                        deletedAtMs = null,
                        pendingDeleteAtMs = freshLocal?.pendingDeleteAtMs,
                        deviceOrigin = winningCapture.deviceOrigin,
                        syncAccountId = config.accountIdHex,
                        syncPosition = maxOf(freshLocal?.syncPosition ?: 0L, position),
                        dirty = localHadUnpublishedState,
                        localRevision = freshLocal?.localRevision ?: 0L,
                        rejectedRevision = freshLocal?.rejectedRevision,
                        rejectedMaxRecordBytes = freshLocal?.rejectedMaxRecordBytes ?: 0L,
                        rejectedMaxFileBytes = freshLocal?.rejectedMaxFileBytes ?: 0L,
                        fileDescriptorJson = mergedFilesJson,
                        remoteClipJson = mergedClipJson,
                    )
                    clipDao.upsert(entity)
                }
            }
            return true
        } finally {
            downloadedTextTemp?.delete()
            downloadedImageTemp?.delete()
        }
    }

    private suspend fun mergeRemoteSnippet(
        accountId: String,
        idHex: String,
        position: Long,
        item: JsonObject,
    ) {
        val createdAt = item["createdAt"]?.jsonPrimitive?.longOrNull ?: System.currentTimeMillis()
        val (remoteText, remoteTextAt) = remoteStringField(item, "text", createdAt) ?: return
        database.withTransaction {
            val existing = snippetDao.getById(idHex)?.takeIf { it.syncAccountId == accountId || it.syncAccountId.isEmpty() }
            val saved = mergeSavedFields(existing, item, createdAt) ?: return@withTransaction
            val (text, textAt) = mergeStringField(existing?.text, existing?.textChangedAtMs, remoteText.orEmpty(), remoteTextAt)
            snippetDao.upsert(
                SnippetEntity(
                    id = idHex,
                    syncAccountId = accountId,
                    name = saved.name,
                    nameChangedAtMs = saved.nameChangedAtMs,
                    keyword = saved.keyword,
                    keywordChangedAtMs = saved.keywordChangedAtMs,
                    group = saved.group,
                    groupChangedAtMs = saved.groupChangedAtMs,
                    text = text,
                    textChangedAtMs = textAt,
                    createdAtMs = minOf(existing?.createdAtMs ?: createdAt, createdAt),
                    deleted = saved.deleted,
                    deletedChangedAtMs = saved.deletedChangedAtMs,
                    syncPosition = maxOf(existing?.syncPosition ?: 0L, position),
                    dirty = existing?.dirty == true,
                ),
            )
        }
    }

    private suspend fun mergeRemoteQuicklink(
        accountId: String,
        idHex: String,
        position: Long,
        item: JsonObject,
    ) {
        val createdAt = item["createdAt"]?.jsonPrimitive?.longOrNull ?: System.currentTimeMillis()
        val (remoteAddress, remoteAddressAt) = remoteStringField(item, "address", createdAt) ?: return
        database.withTransaction {
            val existing = quicklinkDao.getById(idHex)?.takeIf { it.syncAccountId == accountId || it.syncAccountId.isEmpty() }
            val saved = mergeSavedFields(existing, item, createdAt) ?: return@withTransaction
            val (address, addressAt) = mergeStringField(
                existing?.address,
                existing?.addressChangedAtMs,
                remoteAddress.orEmpty(),
                remoteAddressAt,
            )
            quicklinkDao.upsert(
                QuicklinkEntity(
                    id = idHex,
                    syncAccountId = accountId,
                    name = saved.name,
                    nameChangedAtMs = saved.nameChangedAtMs,
                    keyword = saved.keyword,
                    keywordChangedAtMs = saved.keywordChangedAtMs,
                    group = saved.group,
                    groupChangedAtMs = saved.groupChangedAtMs,
                    address = address,
                    addressChangedAtMs = addressAt,
                    createdAtMs = minOf(existing?.createdAtMs ?: createdAt, createdAt),
                    deleted = saved.deleted,
                    deletedChangedAtMs = saved.deletedChangedAtMs,
                    syncPosition = maxOf(existing?.syncPosition ?: 0L, position),
                    dirty = existing?.dirty == true,
                ),
            )
        }
    }

    /** Merges the fields a text item and a link share. Null when the item has no name. */
    private fun mergeSavedFields(existing: SavedFields?, item: JsonObject, createdAt: Long): MergedSavedFields? {
        val (remoteName, remoteNameAt) = remoteStringField(item, "name", createdAt) ?: return null
        val (remoteKeyword, remoteKeywordAt) = remoteStringField(item, "keyword", createdAt) ?: (null to createdAt)
        val (remoteGroup, remoteGroupAt) = remoteStringField(item, "group", createdAt) ?: (null to createdAt)
        val (remoteDeleted, remoteDeletedAt) = remoteDeletedField(item, createdAt)
        val (name, nameAt) = mergeStringField(existing?.name, existing?.nameChangedAtMs, remoteName.orEmpty(), remoteNameAt)
        val (keyword, keywordAt) = mergeNullableStringField(
            existing?.keyword,
            existing?.keywordChangedAtMs,
            remoteKeyword,
            remoteKeywordAt,
        )
        val (group, groupAt) = mergeNullableStringField(
            existing?.group,
            existing?.groupChangedAtMs,
            remoteGroup,
            remoteGroupAt,
        )
        val (deleted, deletedAt) = mergeBoolField(
            localValue = existing?.deleted,
            localClock = existing?.deletedChangedAtMs,
            localModified = existing?.deletedChangedAtMs,
            remoteValue = remoteDeleted,
            remoteClock = remoteDeletedAt,
            remoteModified = remoteDeletedAt,
        )
        return MergedSavedFields(name, nameAt, keyword, keywordAt, group, groupAt, deleted, deletedAt)
    }

    private class MergedSavedFields(
        val name: String,
        val nameChangedAtMs: Long,
        val keyword: String?,
        val keywordChangedAtMs: Long,
        val group: String?,
        val groupChangedAtMs: Long,
        val deleted: Boolean,
        val deletedChangedAtMs: Long,
    )

    /** Reads a field object of an item. An absent object is null; a null or missing value is a null string. */
    private fun remoteStringField(item: JsonObject, key: String, fallbackClock: Long): Pair<String?, Long>? {
        val field = item[key]?.jsonObject ?: return null
        val value = field["value"]?.takeIf { it !is JsonNull }?.jsonPrimitive?.contentOrNull
        return value to (field["changedAt"]?.jsonPrimitive?.longOrNull ?: fallbackClock)
    }

    private fun remoteDeletedField(item: JsonObject, fallbackClock: Long): Pair<Boolean, Long> {
        val field = item["deleted"]?.jsonObject
        return (field?.get("value")?.jsonPrimitive?.booleanOrNull ?: false) to
            (field?.get("changedAt")?.jsonPrimitive?.longOrNull ?: fallbackClock)
    }

    private fun mergeRemoteSettings(position: Long, item: JsonObject) {
        // An absent or zero stamp is no opinion about retention: the other fields still merge.
        val updatedAt = item["updatedAt"]?.jsonPrimitive?.longOrNull ?: 0L
        val remote = RetentionPeriod.fromSyncedWindow(
            minutes = item["retentionMinutes"]?.jsonPrimitive?.longOrNull,
            days = item["retentionDays"]?.jsonPrimitive?.longOrNull,
        )
        if (remote != null && updatedAt > settingsStore.settings.value.retentionChosenAtMs) {
            settingsStore.applySyncedRetention(remote, updatedAt)
        }
        settingsStore.applySyncedFields(item)
        settingsStore.rememberSyncedSettings(position, json.encodeToString(JsonObject.serializer(), item))
    }

    private suspend fun pushSettingsReportingIssue(config: StoredSyncConfig): Boolean {
        return try {
            pushSettings(config)
            false
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: SyncHttpException) {
            if (isFatalSyncHttpError(error)) throw error
            Log.w(TAG, "Could not publish the settings: ${error.message}")
            true
        } catch (error: Exception) {
            Log.w(TAG, "Could not publish the settings: ${error.message}")
            true
        }
    }

    /**
     * Publishes "Keep clips for" and the other settings fields that the person chose after what the record on the
     * server holds. A phone that never chose the retention publishes the largest history limit, a zero stamp and no
     * retention keys, which every reader takes as no opinion.
     */
    private suspend fun pushSettings(config: StoredSyncConfig) {
        repeat(SETTINGS_PUSH_ATTEMPTS) {
            val local = settingsStore.settings.value
            val remoteItem = parseJsonObjectOrEmpty(settingsStore.syncedSettingsItemJson)
            val remoteUpdatedAt = remoteItem["updatedAt"]?.jsonPrimitive?.longOrNull ?: 0L
            val publishRetention = local.retentionChosenAtMs > 0L && local.retentionChosenAtMs > remoteUpdatedAt
            val newerFields = settingsStore.syncedFields.all().filterKeys { key ->
                settingsStore.syncedFields.beatsRemote(key, remoteItem[key] as? JsonObject)
            }
            if (!publishRetention && newerFields.isEmpty()) return
            val published = linkedMapOf<String, JsonElement>()
            published.putAll(remoteItem)
            if (publishRetention) {
                published["historyLimit"] = JsonPrimitive(PUBLISHED_HISTORY_LIMIT)
                published["retentionMinutes"] = JsonPrimitive(local.retention.minutes)
                published["retentionDays"] = JsonPrimitive(local.retention.days)
                published["updatedAt"] = JsonPrimitive(local.retentionChosenAtMs)
            } else if ("updatedAt" !in published) {
                published["historyLimit"] = JsonPrimitive(PUBLISHED_HISTORY_LIMIT)
                published["updatedAt"] = JsonPrimitive(0L)
            }
            published.putAll(newerFields)
            val item = JsonObject(published)
            val envelope = JsonObject(
                mapOf(
                    "v" to JsonPrimitive(1),
                    "files" to JsonObject(emptyMap()),
                    "item" to item,
                ),
            )
            val sealed = SyncCrypto.sealRecord(
                jsonBytes = canonicalJson(envelope).toByteArray(Charsets.UTF_8),
                accountId = config.accountKeys.accountId,
                dataKey = config.accountKeys.dataKey,
                collection = COLLECTION_SETTINGS,
                recordId = SyncCrypto.FIXED_RECORD_ID,
            )
            try {
                val position = http.putRecord(
                    config.serverAddress,
                    config.accountKeys,
                    COLLECTION_SETTINGS,
                    SyncCrypto.FIXED_RECORD_ID_HEX,
                    sealed.writeSalt,
                    sealed.ciphertext,
                    settingsStore.syncedSettingsPosition.takeIf { it > 0L },
                )
                settingsStore.rememberSyncedSettings(position, json.encodeToString(JsonObject.serializer(), item))
                return
            } catch (conflict: SyncHttpException) {
                if (conflict.statusCode != 412) throw conflict
                val current = conflict.conflictRecord
                    ?: http.getRecord(config.serverAddress, config.accountKeys, COLLECTION_SETTINGS, SyncCrypto.FIXED_RECORD_ID_HEX)
                applyRemoteRecord(config, ServerInfo(), current)
            }
        }
        throw IllegalStateException("Could not publish the settings after repeated conflicts.")
    }

    private suspend fun mergeRemoteDevice(
        accountId: String,
        idHex: String,
        position: Long,
        item: JsonObject,
    ) {
        val nameField = item["name"]?.jsonObject ?: return
        val platformField = item["platform"]?.jsonObject ?: return
        val requestHashField = item["requestHash"]?.jsonObject

        val remoteName = nameField["value"]?.jsonPrimitive?.contentOrNull ?: return
        val remoteNameAt = deviceClockMillis(nameField["changedAt"]?.jsonPrimitive?.longOrNull ?: 0L)
        val remotePlatform = platformField["value"]?.jsonPrimitive?.contentOrNull ?: "unknown"
        val remotePlatformAt = deviceClockMillis(platformField["changedAt"]?.jsonPrimitive?.longOrNull ?: 0L)
        val remoteRequestHash = requestHashField?.get("value")?.let {
            if (it is JsonNull) null else it.jsonPrimitive.contentOrNull
        }
        val remoteRequestHashAt = deviceClockMillis(requestHashField?.get("changedAt")?.jsonPrimitive?.longOrNull ?: 0L)

        database.withTransaction {
            val existing = deviceDao.getById(accountId, idHex)
            val (name, nameAt) = mergeStringField(
                existing?.name,
                existing?.nameChangedAt?.let(::deviceClockMillis),
                remoteName,
                remoteNameAt,
            )
            val (platform, platformAt) = mergeStringField(
                existing?.platform,
                existing?.platformChangedAt?.let(::deviceClockMillis),
                remotePlatform,
                remotePlatformAt,
            )
            val (requestHash, requestHashAt) = mergeNullableStringField(
                existing?.requestHashBase64,
                existing?.requestHashChangedAt?.let(::deviceClockMillis),
                remoteRequestHash,
                remoteRequestHashAt,
            )
            deviceDao.upsert(
                SyncDeviceEntity(
                    accountId = accountId,
                    idHex = idHex,
                    name = name,
                    nameChangedAt = nameAt,
                    platform = platform,
                    platformChangedAt = platformAt,
                    requestHashBase64 = requestHash,
                    requestHashChangedAt = requestHashAt,
                    syncPosition = maxOf(existing?.syncPosition ?: 0L, position),
                ),
            )
        }
    }

    private suspend fun loadDeviceEntries(config: StoredSyncConfig): DeviceListing {
        val (rotatesKeys, listed) = try {
            http.getInfo(config.serverAddress).rotatesKeys to http.listDevices(config.serverAddress, config.accountKeys)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(TAG, "Could not read the device list: ${error.message}")
            return DeviceListing(readDeviceEntries(config), _state.value.recovery)
        }
        val platformsByName = deviceDao.getDevicesForAccount(config.accountIdHex).associate { it.name to it.platform }
        val entries = listed.devices.map { device ->
            SyncDeviceEntry(
                idHex = device.id,
                name = device.name,
                platform = if (device.kind == SERVER_KIND_BROWSER) PLATFORM_WEB else platformsByName[device.name].orEmpty(),
                isCurrentDevice = device.current,
                canRemove = !device.current && rotatesKeys,
                lastSeenAtSeconds = device.lastSeenAt,
                createdAtSeconds = device.createdAt,
                needsPairAgain = rotatesKeys && !device.current && device.wrapKey == null,
            )
        }
        val recovery = RecoveryStatus(separate = listed.recovery, savedAtSeconds = listed.recoverySetAt).takeIf { rotatesKeys }
        return DeviceListing(entries, recovery)
    }

    private suspend fun readDeviceEntries(config: StoredSyncConfig): List<SyncDeviceEntry> {
        return deviceDao.getDevicesForAccount(config.accountIdHex).map { entity ->
            SyncDeviceEntry(
                idHex = entity.idHex,
                name = entity.name,
                platform = entity.platform,
                isCurrentDevice = entity.idHex == config.deviceIdHex,
            )
        }
    }

    private suspend fun pullAndImportInbox(config: StoredSyncConfig, info: ServerInfo): InboxImportPass {
        var after: String? = null
        var importedCount = 0
        var reportedUnopenable = false
        while (true) {
            val page = http.getInboxItems(config.serverAddress, config.accountKeys, after)
            for (wire in page.items) {
                try {
                    val outcome = importSingleInboxItem(config, info, wire)
                    if (outcome == InboxImportOutcome.IMPORTED) {
                        importedCount++
                        http.deleteInboxItem(config.serverAddress, config.accountKeys, wire.id)
                    } else if (outcome == InboxImportOutcome.ALREADY_PRESENT) {
                        http.deleteInboxItem(config.serverAddress, config.accountKeys, wire.id)
                    } else if (outcome == InboxImportOutcome.NEVER_IMPORTABLE) {
                        Log.w(TAG, "Inbox item ${wire.id} can never be imported on this device; deleting it from the server")
                        http.deleteInboxItem(config.serverAddress, config.accountKeys, wire.id)
                    } else if (outcome == InboxImportOutcome.NEEDS_ANOTHER_DEVICE) {
                        if (reportedUnopenableInboxIds.add(wire.id)) {
                            reportedUnopenable = true
                            Log.w(TAG, "Inbox item ${wire.id} needs another device")
                        }
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: SyncHttpException) {
                    if (isFatalSyncHttpError(error)) throw error
                    Log.w(TAG, "Failed importing inbox item ${wire.id}: ${error.message}")
                } catch (error: Exception) {
                    Log.w(TAG, "Failed importing inbox item ${wire.id}: ${error.message}")
                }
            }
            if (!page.more || page.next.isEmpty() || page.next == after) break
            after = page.next
        }
        return InboxImportPass(importedCount, reportedUnopenable)
    }

    private data class InboxImportPass(val imported: Int, val reportedUnopenable: Boolean)

    /**
     * What came of one inbox item. [NEVER_IMPORTABLE] is an item no retry can import (it does not open, parse or fit, or its
     * `save` is refused): it is deleted from the server. [SKIPPED] waits for something that can change, such as the network.
     */
    private enum class InboxImportOutcome { IMPORTED, ALREADY_PRESENT, NEVER_IMPORTABLE, SKIPPED, NEEDS_ANOTHER_DEVICE }

    private suspend fun importSingleInboxItem(
        config: StoredSyncConfig,
        info: ServerInfo,
        wire: InboxItemWire,
    ): InboxImportOutcome {
        val itemIdBytes = try {
            SyncCrypto.hexDecode(wire.id)
        } catch (_: SyncCryptoException) {
            return InboxImportOutcome.NEVER_IMPORTABLE
        }
        if (itemIdBytes.size != SyncCrypto.ID_LENGTH) return InboxImportOutcome.NEVER_IMPORTABLE

        val plain = try {
            SyncCrypto.openInboxItem(
                enc = SyncCrypto.base64UrlDecode(wire.enc),
                ciphertext = SyncCrypto.base64UrlDecode(wire.ciphertext),
                inboxPrivateKey = config.accountKeys.inboxPrivateKey,
                xwingSeed = config.accountKeys.xwingSeed,
                accountId = config.accountKeys.accountId,
                itemId = itemIdBytes,
            )
        } catch (_: InboxNeedsAnotherDeviceException) {
            return InboxImportOutcome.NEEDS_ANOTHER_DEVICE
        } catch (_: SyncCryptoException) {
            return InboxImportOutcome.NEVER_IMPORTABLE
        } catch (_: GeneralSecurityException) {
            return InboxImportOutcome.NEVER_IMPORTABLE
        }
        val obj = try {
            json.parseToJsonElement(String(plain, Charsets.UTF_8)).jsonObject
        } catch (_: SerializationException) {
            return InboxImportOutcome.NEVER_IMPORTABLE
        } catch (_: IllegalArgumentException) {
            return InboxImportOutcome.NEVER_IMPORTABLE
        }
        if (obj["save"].let { it != null && it !is JsonNull }) return importInboxSave(config, info, wire, obj)
        val clips = try {
            buildInboxClips(itemIdBytes, wire.receivedAt, obj, wire.source, wire.kind)
        } catch (_: IllegalArgumentException) {
            // A field that is not a plain value (`"text": {}`) cannot be read, and no retry changes that.
            return InboxImportOutcome.NEVER_IMPORTABLE
        }
        if (clips.isEmpty()) return InboxImportOutcome.NEVER_IMPORTABLE

        var anyCreated = false
        for (prepared in clips) {
            val uploadedFileIds = mutableListOf<String>()
            val filesMap = linkedMapOf<String, JsonElement>()
            var writeSent = false
            try {
                if (prepared.textFileBytes != null) {
                    val desc = uploadInboxBufferAsFile(config, info, prepared.idHex, "text", prepared.textFileBytes)
                    filesMap["text"] = desc
                    uploadedFileIds.add(stagedFileIdHex(desc))
                }
                if (prepared.imageFileBytes != null) {
                    val desc = uploadInboxBufferAsFile(config, info, prepared.idHex, "image", prepared.imageFileBytes)
                    filesMap["image"] = desc
                    uploadedFileIds.add(stagedFileIdHex(desc))
                }

                val envelope = JsonObject(
                    mapOf(
                        "v" to JsonPrimitive(1),
                        "files" to JsonObject(filesMap),
                        "item" to JsonObject(mapOf("clip" to prepared.clipJson)),
                    ),
                )
                val sealed = SyncCrypto.sealRecord(
                    jsonBytes = canonicalJson(envelope).toByteArray(Charsets.UTF_8),
                    accountId = config.accountKeys.accountId,
                    dataKey = config.accountKeys.dataKey,
                    collection = COLLECTION_CLIPS,
                    recordId = prepared.idBytes,
                )
                if (sealed.ciphertext.size.toLong() > info.maxRecordBytes) {
                    cleanupUploadedInboxFiles(config, uploadedFileIds)
                    return InboxImportOutcome.NEVER_IMPORTABLE
                }
                writeSent = true
                when (
                    val commit = putInboxRecordUntilKnown(
                        config = config,
                        prepared = prepared,
                        writeSalt = sealed.writeSalt,
                        ciphertext = sealed.ciphertext,
                        uploadedFileIds = uploadedFileIds,
                    )
                ) {
                    is InboxRecordCommit.Created -> {
                        anyCreated = true
                        forgetStagedInboxUploads(config, prepared.idHex)
                        try {
                            saveImportedInboxClipLocally(
                                config.accountIdHex,
                                prepared,
                                commit.position,
                                filesMap,
                            )
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (error: Exception) {
                            Log.w(
                                TAG,
                                "Inbox clip ${prepared.idHex} is on the server but could not be saved on this device: ${error.message}",
                                error,
                            )
                        }
                    }
                    is InboxRecordCommit.AlreadyPresent -> {
                        forgetStagedInboxUploads(config, prepared.idHex)
                        val existing = commit.existing
                        if (existing != null) {
                            try {
                                applyRemoteRecord(config, info, existing)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (applyError: Exception) {
                                Log.w(
                                    TAG,
                                    "Could not apply existing clip ${prepared.idHex}: ${applyError.message}",
                                    applyError,
                                )
                            }
                        }
                    }
                    InboxRecordCommit.Refused, InboxRecordCommit.Unresolved -> {
                        return InboxImportOutcome.SKIPPED
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: SyncHttpException) {
                val tooLarge = error.statusCode == TOO_LARGE_STATUS && error.errorCode == TOO_LARGE_CODE
                if (!writeSent || tooLarge) {
                    cleanupUploadedInboxFiles(config, uploadedFileIds)
                }
                if (isFatalSyncHttpError(error)) throw error
                Log.w(TAG, "Inbox clip ${prepared.idHex} failed: ${error.message}", error)
                // A full account (quota-exceeded) clears when space is freed, so only an item the server calls too large is given up.
                return if (tooLarge) InboxImportOutcome.NEVER_IMPORTABLE else InboxImportOutcome.SKIPPED
            } catch (error: Exception) {
                if (!writeSent) {
                    cleanupUploadedInboxFiles(config, uploadedFileIds)
                } else {
                    Log.w(
                        TAG,
                        "Leaving uploaded files for inbox clip ${prepared.idHex} in place; the record write result is unknown",
                    )
                }
                Log.w(TAG, "Inbox clip ${prepared.idHex} failed: ${error.message}", error)
                return InboxImportOutcome.SKIPPED
            }
        }
        return if (anyCreated) InboxImportOutcome.IMPORTED else InboxImportOutcome.ALREADY_PRESENT
    }

    /**
     * Imports a webhook item that carries `save` into Saved instead of the clips, as `docs/SYNC-PROTOCOL.md` section 10 says:
     * a `page` (the address, the title, and the readable text as a `page.txt` attachment) or a `note`. The Saved record takes
     * the inbox item's id. The inbox item is deleted only once the record is on the server, so a failed upload leaves it queued.
     */
    private suspend fun importInboxSave(
        config: StoredSyncConfig,
        info: ServerInfo,
        wire: InboxItemWire,
        obj: JsonObject,
    ): InboxImportOutcome {
        val request = try {
            readInboxSave(wire, obj)
        } catch (_: IllegalArgumentException) {
            // A field that is not a plain value (`"text": {}`) cannot be read, and no retry changes that.
            return InboxImportOutcome.NEVER_IMPORTABLE
        } ?: return InboxImportOutcome.NEVER_IMPORTABLE
        val saved = repository.saved
        try {
            var local = saved.get(wire.id)
            if (local == null) {
                local = if (request.isNote) {
                    saved.createNote(cutToBytes(request.text, SavedRecord.MAX_NOTE_BYTES), id = wire.id)
                } else {
                    if (saved.existingPage(request.text) != null) return InboxImportOutcome.ALREADY_PRESENT
                    saved.savePage(request.text, request.title, request.pageText, id = wire.id)
                }
                if (local == null) return InboxImportOutcome.SKIPPED
            }
            if (!local.dirty) return InboxImportOutcome.ALREADY_PRESENT
            savedSync.pushDirty(config, info)
            val after = saved.get(wire.id)
            return if (after != null && !after.dirty) InboxImportOutcome.IMPORTED else InboxImportOutcome.SKIPPED
        } catch (error: IllegalArgumentException) {
            // The repository refused for a reason that may pass, so the item stays queued.
            Log.w(TAG, "Saving inbox item ${wire.id} failed: ${error.message}")
            return InboxImportOutcome.SKIPPED
        }
    }

    /**
     * What a `save` item asks for: a note, or a page whose [text] is the trimmed address. Null when the item is not a valid
     * one. Throws [IllegalArgumentException] when a field is not a plain value.
     */
    private class InboxSaveRequest(val isNote: Boolean, val text: String, val title: String, val pageText: String?)

    private fun readInboxSave(wire: InboxItemWire, obj: JsonObject): InboxSaveRequest? {
        val kind = wire.kind?.trim()?.takeIf { it.isNotEmpty() } ?: jsonStringOrNull(obj, "kind").orEmpty()
        val save = jsonStringOrNull(obj, "save")
        val text = jsonStringOrNull(obj, "text").orEmpty()
        val attachments = (obj["attachments"] as? JsonArray)?.toList().orEmpty()
        val invalid = (obj["v"] as? JsonPrimitive)?.intOrNull != 1 || kind == "agent" || kind == "email" || text.isBlank() ||
            (save != "page" && save != "note") || (save == "note" && attachments.isNotEmpty()) || attachments.size > 1
        if (invalid) return null
        if (save == "note") return InboxSaveRequest(isNote = true, text = text, title = "", pageText = null)
        val address = text.trim()
        if (address.characterCount() > SavedRecord.MAX_ADDRESS_CHARACTERS || !SavedRecord.isWebAddress(address)) return null
        // Readable text that is not the page text file, cannot be read or is too big is left out: the page is kept by
        // its address alone.
        val pageText = (attachments.firstOrNull() as? JsonObject)
            ?.takeIf { jsonStringOrNull(it, "name") == PAGE_TEXT_ATTACHMENT }
            ?.let { fields ->
                try {
                    SyncCrypto.base64UrlDecode(jsonStringOrNull(fields, "data").orEmpty())
                } catch (_: SyncCryptoException) {
                    null
                }
            }
            ?.takeIf { it.size <= SavedRecord.MAX_PAGE_TEXT_BYTES }
            ?.toString(Charsets.UTF_8)
        return InboxSaveRequest(isNote = false, text = address, title = jsonStringOrNull(obj, "title").orEmpty(), pageText = pageText)
    }

    private fun cutToBytes(text: String, maxBytes: Int): String {
        var bytes = 0
        var index = 0
        while (index < text.length) {
            val codePoint = text.codePointAt(index)
            val size = when {
                codePoint < ONE_BYTE_LIMIT -> 1
                codePoint < TWO_BYTE_LIMIT -> 2
                codePoint < THREE_BYTE_LIMIT -> 3
                else -> 4
            }
            if (bytes + size > maxBytes) break
            bytes += size
            index += Character.charCount(codePoint)
        }
        return text.substring(0, index)
    }

    private fun buildInboxClips(
        itemIdBytes: ByteArray,
        wireReceivedAtSec: Long,
        obj: JsonObject,
        listedSource: String?,
        listedKind: String?,
    ): List<PreparedInboxClip> {
        val version = obj["v"]?.jsonPrimitive?.intOrNull
        if (version != 1) return emptyList()
        val listedKindToken = listedKind?.trim()?.takeIf { it.isNotEmpty() }
        val listedSourceToken = listedSource?.trim()?.takeIf { it.isNotEmpty() }
        val listingOmitted = listedKindToken == null && listedSourceToken == null
        val sealedKind = jsonStringOrNull(obj, "kind").orEmpty()
        val sealedSource = jsonStringOrNull(obj, "source").orEmpty()
        val kind = if (listingOmitted) sealedKind else listedKindToken.orEmpty()
        val tokenName = if (listingOmitted) sealedSource else listedSourceToken.orEmpty()
        if (!listingOmitted && kind != "webhook" && kind != "agent" && kind != "email") {
            Log.w(TAG, "Inbox listing kind is not webhook, agent, or email; importing without that label")
        }
        val isEmail = kind == "email"

        val text = obj["text"]?.jsonPrimitive?.contentOrNull.orEmpty()
        if (text.toByteArray(Charsets.UTF_8).size > INBOX_TEXT_LIMIT_BYTES) return emptyList()

        val title = obj["title"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        if (title != null && title.toByteArray(Charsets.UTF_8).size > INBOX_TITLE_LIMIT_BYTES) return emptyList()

        val sender = obj["sender"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        if (sender != null && sender.toByteArray(Charsets.UTF_8).size > INBOX_SENDER_LIMIT_BYTES) return emptyList()

        val receivedAtSec = obj["receivedAt"]?.jsonPrimitive?.longOrNull ?: wireReceivedAtSec
        if (receivedAtSec < 0L || receivedAtSec > Long.MAX_VALUE / 1000L) return emptyList()
        val receivedAtMs = receivedAtSec * 1000L

        val displaySource = inboxClipLabel(kind, tokenName, sender)

        val rawAttachmentsElement = obj["attachments"]
        val rawAttachments = if (isEmail && rawAttachmentsElement is JsonArray) rawAttachmentsElement else null
        if (rawAttachments != null && rawAttachments.size > INBOX_ATTACHMENT_LIMIT) return emptyList()

        if (!isEmail) {
            if (text.isEmpty()) return emptyList()
            return listOf(buildInboxTextClip(itemIdBytes, text, displaySource, receivedAtMs))
        }

        val attachmentClips = mutableListOf<PreparedInboxClip>()
        val otherAttachmentNotes = mutableListOf<String>()

        if (rawAttachments != null) {
            for ((index, element) in rawAttachments.withIndex()) {
                val attObj = element as? JsonObject ?: return emptyList()
                val attName = attObj["name"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val attMime = attObj["mime"]?.jsonPrimitive?.contentOrNull.orEmpty()
                val attDataStr = attObj["data"]?.jsonPrimitive?.contentOrNull.orEmpty()
                if (attName.isEmpty() || attMime.isEmpty() || attDataStr.isEmpty()) return emptyList()
                val attBytes = try {
                    SyncCrypto.base64UrlDecode(attDataStr)
                } catch (_: Exception) {
                    return emptyList()
                }
                if (attBytes.isEmpty()) return emptyList()

                val clipIdBytes = SyncCrypto.inboxAttachmentId(itemIdBytes, index)
                val lowerMime = attMime.lowercase()
                if (lowerMime.startsWith("image/")) {
                    if (attBytes.size.toLong() <= MAX_IMAGE_BLOB_BYTES) {
                        attachmentClips.add(
                            buildInboxImageClip(clipIdBytes, attBytes, displaySource, receivedAtMs),
                        )
                    } else {
                        otherAttachmentNotes.add("[Attachment: $attName ($attMime)]")
                    }
                } else if (lowerMime.startsWith("text/") || lowerMime == "application/json") {
                    val decoded = try {
                        String(attBytes, Charsets.UTF_8)
                    } catch (_: Exception) {
                        null
                    }
                    if (!decoded.isNullOrBlank()) {
                        attachmentClips.add(buildInboxTextClip(clipIdBytes, decoded, displaySource, receivedAtMs))
                    } else {
                        otherAttachmentNotes.add("[Attachment: $attName ($attMime)]")
                    }
                } else {
                    otherAttachmentNotes.add("[Attachment: $attName ($attMime)]")
                }
            }
        }

        val sections = mutableListOf<String>()
        title?.trim()?.takeIf { it.isNotEmpty() }?.let { sections.add(it) }
        text.trim().takeIf { it.isNotEmpty() }?.let { sections.add(it) }
        if (otherAttachmentNotes.isNotEmpty()) {
            sections.add(otherAttachmentNotes.joinToString("\n"))
        }

        val result = mutableListOf<PreparedInboxClip>()
        if (sections.isNotEmpty()) {
            result.add(buildInboxTextClip(itemIdBytes, sections.joinToString("\n\n"), displaySource, receivedAtMs))
        }
        result.addAll(attachmentClips)
        return result
    }

    private fun buildInboxTextClip(
        idBytes: ByteArray,
        fullText: String,
        sourceApp: String,
        receivedAtMs: Long,
    ): PreparedInboxClip {
        val utf8 = fullText.toByteArray(Charsets.UTF_8)
        val preview: String
        val textFileBytes: ByteArray?
        val isTruncated: Boolean
        val originalSizeBytes: Long?

        if (utf8.size <= ClipRepository.INLINE_TEXT_LIMIT_BYTES) {
            preview = fullText
            textFileBytes = null
            isTruncated = false
            originalSizeBytes = null
        } else if (utf8.size.toLong() <= MAX_TEXT_BLOB_BYTES) {
            preview = fullText.take(ClipRepository.PREVIEW_TEXT_LENGTH)
            textFileBytes = utf8
            isTruncated = false
            originalSizeBytes = utf8.size.toLong()
        } else {
            preview = fullText.take(ClipRepository.PREVIEW_TEXT_LENGTH)
            textFileBytes = null
            isTruncated = true
            originalSizeBytes = utf8.size.toLong()
        }

        val clipMap = linkedMapOf<String, JsonElement>(
            "type" to JsonPrimitive(ClipRepository.TYPE_TEXT),
            "timestamp" to JsonPrimitive(receivedAtMs),
            "sourceApp" to JsonPrimitive(sourceApp),
            "textContent" to JsonPrimitive(preview),
            "hasTextFile" to JsonPrimitive(textFileBytes != null),
            "hasImageFile" to JsonPrimitive(false),
            "hasRichFile" to JsonPrimitive(false),
            "hasRichContent" to JsonPrimitive(false),
            "isPinned" to JsonPrimitive(false),
            "isBookmarked" to JsonPrimitive(false),
            "tags" to JsonArray(emptyList()),
            "isTruncated" to JsonPrimitive(isTruncated),
            "aiTags" to JsonArray(emptyList()),
            "modifiedAt" to JsonPrimitive(receivedAtMs),
            "deviceOrigin" to JsonPrimitive(""),
        )
        if (originalSizeBytes != null) {
            clipMap["originalSizeBytes"] = JsonPrimitive(originalSizeBytes)
        }
        return PreparedInboxClip(
            idBytes = idBytes,
            idHex = SyncCrypto.hexEncode(idBytes),
            clipJson = JsonObject(clipMap),
            textFileBytes = textFileBytes,
            imageFileBytes = null,
            displayText = preview,
            isImage = false,
            sourceApp = sourceApp,
            receivedAtMs = receivedAtMs,
        )
    }

    private fun buildInboxImageClip(
        idBytes: ByteArray,
        imageBytes: ByteArray,
        sourceApp: String,
        receivedAtMs: Long,
    ): PreparedInboxClip {
        val clipMap = linkedMapOf<String, JsonElement>(
            "type" to JsonPrimitive(ClipRepository.TYPE_IMAGE),
            "timestamp" to JsonPrimitive(receivedAtMs),
            "sourceApp" to JsonPrimitive(sourceApp),
            "hasTextFile" to JsonPrimitive(false),
            "hasImageFile" to JsonPrimitive(true),
            "hasRichFile" to JsonPrimitive(false),
            "hasRichContent" to JsonPrimitive(false),
            "isPinned" to JsonPrimitive(false),
            "isBookmarked" to JsonPrimitive(false),
            "tags" to JsonArray(emptyList()),
            "isTruncated" to JsonPrimitive(false),
            "aiTags" to JsonArray(emptyList()),
            "modifiedAt" to JsonPrimitive(receivedAtMs),
            "deviceOrigin" to JsonPrimitive(""),
        )
        return PreparedInboxClip(
            idBytes = idBytes,
            idHex = SyncCrypto.hexEncode(idBytes),
            clipJson = JsonObject(clipMap),
            textFileBytes = null,
            imageFileBytes = imageBytes,
            displayText = null,
            isImage = true,
            sourceApp = sourceApp,
            receivedAtMs = receivedAtMs,
        )
    }

    private suspend fun uploadInboxBufferAsFile(
        config: StoredSyncConfig,
        info: ServerInfo,
        clipIdHex: String,
        fieldName: String,
        bytes: ByteArray,
    ): JsonObject {
        val plainTemp = File(repository.stagingDirectory(), "inbox_plain_${UUID.randomUUID()}.tmp")
        try {
            withContext(Dispatchers.IO) { plainTemp.writeBytes(bytes) }
            return ensureFileDescriptorForUpload(config, info, clipIdHex, fieldName, plainTemp, existingDescObj = null)
        } finally {
            plainTemp.delete()
        }
    }

    private fun stagedFileIdHex(descriptor: JsonObject): String {
        val id = parseFileDescriptor(descriptor)?.id ?: throw SyncCryptoException("Invalid file descriptor")
        return SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(id))
    }

    private suspend fun forgetStagedInboxUploads(config: StoredSyncConfig, clipIdHex: String) {
        for (entry in stagedUploadDao.getForClip(config.accountIdHex, clipIdHex)) {
            stagedSealedFile(entry.fileIdHex).delete()
        }
        stagedUploadDao.deleteForClip(config.accountIdHex, clipIdHex)
    }

    private sealed class InboxRecordCommit {
        data class Created(val position: Long) : InboxRecordCommit()
        data class AlreadyPresent(val existing: RemoteRecord?) : InboxRecordCommit()
        data object Refused : InboxRecordCommit()
        data object Unresolved : InboxRecordCommit()
    }

    private enum class RecordWriteDisposition {
        CONFLICT,
        DEFINITE_REFUSAL,
        UNCERTAIN,
    }

    private fun recordWriteDisposition(statusCode: Int): RecordWriteDisposition = when {
        statusCode == 409 || statusCode == 412 -> RecordWriteDisposition.CONFLICT
        statusCode == 408 || statusCode >= 500 -> RecordWriteDisposition.UNCERTAIN
        statusCode in 400..499 -> RecordWriteDisposition.DEFINITE_REFUSAL
        else -> RecordWriteDisposition.UNCERTAIN
    }

    private suspend fun putInboxRecordUntilKnown(
        config: StoredSyncConfig,
        prepared: PreparedInboxClip,
        writeSalt: ByteArray,
        ciphertext: ByteArray,
        uploadedFileIds: List<String>,
    ): InboxRecordCommit {
        var attempt = 0
        while (true) {
            try {
                val position = http.putRecord(
                    serverAddress = config.serverAddress,
                    keys = config.accountKeys,
                    collection = COLLECTION_CLIPS,
                    idHex = prepared.idHex,
                    writeSalt = writeSalt,
                    ciphertext = ciphertext,
                    basedOnPosition = null,
                )
                return InboxRecordCommit.Created(position)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: SyncHttpException) {
                when (recordWriteDisposition(error.statusCode)) {
                    RecordWriteDisposition.CONFLICT -> {
                        releaseUnreferencedInboxUploads(
                            config,
                            prepared,
                            uploadedFileIds,
                            error.conflictRecord,
                        )
                        return InboxRecordCommit.AlreadyPresent(error.conflictRecord)
                    }
                    RecordWriteDisposition.DEFINITE_REFUSAL -> {
                        cleanupUploadedInboxFiles(config, uploadedFileIds)
                        if (isFatalSyncHttpError(error)) throw error
                        Log.w(
                            TAG,
                            "Inbox record write for ${prepared.idHex} was refused (${error.statusCode})",
                        )
                        return InboxRecordCommit.Refused
                    }
                    RecordWriteDisposition.UNCERTAIN -> {
                        if (!retryUncertainInboxRecordWrite(prepared.idHex, attempt, error.statusCode, error.message)) {
                            if (isFatalSyncHttpError(error)) throw error
                            return InboxRecordCommit.Unresolved
                        }
                        attempt++
                    }
                }
            } catch (error: IOException) {
                if (!retryUncertainInboxRecordWrite(prepared.idHex, attempt, null, error.message)) {
                    return InboxRecordCommit.Unresolved
                }
                attempt++
            }
        }
    }

    private suspend fun retryUncertainInboxRecordWrite(
        idHex: String,
        attempt: Int,
        statusCode: Int?,
        message: String?,
    ): Boolean {
        val status = statusCode?.let { " HTTP $it" }.orEmpty()
        if (attempt + 1 >= UNCERTAIN_INBOX_RECORD_WRITE_ATTEMPTS) {
            Log.w(
                TAG,
                "Leaving uploaded files for inbox clip $idHex in place; the record write result is still unknown$status: $message",
            )
            return false
        }
        Log.w(
            TAG,
            "Inbox record write for $idHex is uncertain$status; retrying the same record",
        )
        delay(UNCERTAIN_INBOX_RECORD_WRITE_BACKOFF_MS * (attempt + 1))
        return true
    }

    private suspend fun releaseUnreferencedInboxUploads(
        config: StoredSyncConfig,
        prepared: PreparedInboxClip,
        uploadedFileIds: List<String>,
        conflict: RemoteRecord?,
    ) {
        val referenced = if (conflict != null) {
            fileIdsInRemoteRecord(config, prepared.idBytes, conflict)
        } else {
            // A conflict without a record body is not proof the files are unused.
            Log.w(
                TAG,
                "Leaving uploaded files for inbox clip ${prepared.idHex} in place; the conflicting record was not returned",
            )
            null
        }
        if (referenced == null) return
        cleanupUploadedInboxFiles(config, uploadedFileIds.filter { it !in referenced })
    }

    private fun fileIdsInRemoteRecord(
        config: StoredSyncConfig,
        idBytes: ByteArray,
        record: RemoteRecord,
    ): Set<String>? {
        return try {
            val plain = SyncCrypto.openRecordForAccount(
                writeSalt = SyncCrypto.base64UrlDecode(record.salt),
                ciphertext = SyncCrypto.base64UrlDecode(record.ciphertext),
                keys = config.accountKeys,
                collection = COLLECTION_CLIPS,
                recordId = idBytes,
            )
            val envelope = json.parseToJsonElement(String(plain, Charsets.UTF_8)).jsonObject
            fileIdsReferencedByEnvelope(envelope)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(TAG, "Could not open inbox clip ${record.id} after a rejected write: ${error.message}", error)
            null
        }
    }

    private fun fileIdsReferencedByEnvelope(envelope: JsonObject): Set<String>? {
        val files = envelope["files"] as? JsonObject ?: return emptySet()
        val ids = mutableSetOf<String>()
        for (element in files.values) {
            val idB64 = (element as? JsonObject)?.get("id")?.jsonPrimitive?.contentOrNull ?: continue
            try {
                ids.add(SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(idB64)))
            } catch (error: Exception) {
                Log.w(TAG, "Committed inbox record has an unreadable file id: ${error.message}")
                return null
            }
        }
        return ids
    }

    private suspend fun cleanupUploadedInboxFiles(config: StoredSyncConfig, fileIds: List<String>) {
        if (fileIds.isEmpty()) return
        for (entry in stagedUploadDao.getForAccount(config.accountIdHex).filter { it.fileIdHex in fileIds }) {
            stagedSealedFile(entry.fileIdHex).delete()
            stagedUploadDao.deleteField(config.accountIdHex, entry.clipId, entry.fieldName)
        }
        for (fileIdHex in fileIds) {
            try {
                http.deleteFile(config.serverAddress, config.accountKeys, fileIdHex)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "Unable to remove unused inbox file $fileIdHex: ${error.message}", error)
            }
        }
    }

    private suspend fun saveImportedInboxClipLocally(
        accountId: String,
        prepared: PreparedInboxClip,
        position: Long,
        filesMap: Map<String, JsonElement>,
    ) = withContext(Dispatchers.IO) {
        var textFilename: String? = null
        var imageFilename: String? = null
        var imageSha: String? = null

        if (prepared.textFileBytes != null) {
            val name = "${prepared.idHex}.txt"
            repository.textFileFor(name).writeBytes(prepared.textFileBytes)
            textFilename = name
        }
        if (prepared.imageFileBytes != null) {
            val ext = ClipRepository.detectImageExtension(prepared.imageFileBytes)
            val name = "${prepared.idHex}.$ext"
            repository.imageFileFor(name).writeBytes(prepared.imageFileBytes)
            imageFilename = name
            imageSha = SyncCrypto.hexEncode(SyncCrypto.sha256(prepared.imageFileBytes))
        }

        val entity = ClipEntity(
            id = prepared.idHex,
            type = if (prepared.isImage) ClipRepository.TYPE_IMAGE else ClipRepository.TYPE_TEXT,
            textContent = prepared.displayText,
            textFilename = textFilename,
            imageFilename = imageFilename,
            imageSha256 = imageSha,
            sourceApp = prepared.sourceApp,
            sourcePackage = null,
            timestampMs = prepared.receivedAtMs,
            modifiedAtMs = prepared.receivedAtMs,
            pinnedAtMs = prepared.receivedAtMs,
            bookmarkedAtMs = prepared.receivedAtMs,
            tagsAtMs = prepared.receivedAtMs,
            isPinned = false,
            isBookmarked = false,
            deletedAtMs = null,
            pendingDeleteAtMs = null,
            deviceOrigin = "",
            syncAccountId = accountId,
            syncPosition = position,
            dirty = false,
            localRevision = 0L,
            fileDescriptorJson = if (filesMap.isNotEmpty()) canonicalJson(JsonObject(filesMap)) else null,
            remoteClipJson = canonicalJson(prepared.clipJson),
        )
        clipDao.upsert(entity)
    }

    /** Uploads the Saved items that were made or changed here, text items and links. True when one did not go. */
    private suspend fun pushDirtySaved(config: StoredSyncConfig, info: ServerInfo): Boolean {
        val accountId = config.accountIdHex
        database.withTransaction {
            snippetDao.adoptLocal(accountId)
            quicklinkDao.adoptLocal(accountId)
        }
        var hadIssues = false
        for (snippet in snippetDao.getDirtyForAccount(accountId)) {
            if (!pushSavedItem(config, info, COLLECTION_SNIPPETS, snippet.id) { snippetDao.getById(snippet.id) }) hadIssues = true
        }
        for (link in quicklinkDao.getDirtyForAccount(accountId)) {
            if (!pushSavedItem(config, info, COLLECTION_QUICKLINKS, link.id) { quicklinkDao.getById(link.id) }) hadIssues = true
        }
        return hadIssues
    }

    /**
     * Writes one Saved item. When another device wrote it first, the server's copy is merged in and the write is tried
     * again. False when it did not go; the next sync tries again.
     */
    private suspend fun pushSavedItem(
        config: StoredSyncConfig,
        info: ServerInfo,
        collection: String,
        idHex: String,
        load: suspend () -> SavedFields?,
    ): Boolean {
        try {
            repeat(SAVED_PUSH_ATTEMPTS) {
                val local = load() ?: return true
                if (!local.dirty) return true
                val sealed = SyncCrypto.sealRecord(
                    jsonBytes = canonicalJson(savedEnvelope(local)).toByteArray(Charsets.UTF_8),
                    accountId = config.accountKeys.accountId,
                    dataKey = config.accountKeys.dataKey,
                    collection = collection,
                    recordId = SyncCrypto.hexDecode(idHex),
                )
                if (sealed.ciphertext.size.toLong() > info.maxRecordBytes) {
                    Log.w(TAG, "Saved item $collection/$idHex is larger than the server takes")
                    return false
                }
                try {
                    val position = http.putRecord(
                        serverAddress = config.serverAddress,
                        keys = config.accountKeys,
                        collection = collection,
                        idHex = idHex,
                        writeSalt = sealed.writeSalt,
                        ciphertext = sealed.ciphertext,
                        basedOnPosition = local.syncPosition.takeIf { it > 0L },
                    )
                    markSavedUploaded(local, position)
                    return true
                } catch (conflict: SyncHttpException) {
                    if (recordWriteDisposition(conflict.statusCode) != RecordWriteDisposition.CONFLICT) throw conflict
                    val current = conflict.conflictRecord
                        ?: http.getRecord(config.serverAddress, config.accountKeys, collection, idHex)
                    if (!applyRemoteRecord(config, info, current)) return false
                }
            }
            return false
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: SyncHttpException) {
            if (isFatalSyncHttpError(error)) throw error
            noteUploadFailure(error)
            Log.w(TAG, "Saved upload failed for $collection/$idHex: ${error.message}")
            return false
        } catch (error: Exception) {
            Log.w(TAG, "Saved upload failed for $collection/$idHex: ${error.message}")
            return false
        }
    }

    /** The record of a Saved item: every field with its change time. Text items hold `text`, links hold `address`. */
    private fun savedEnvelope(item: SavedFields): JsonObject {
        fun field(value: String?, changedAt: Long) = JsonObject(
            mapOf(
                "value" to (value?.let { JsonPrimitive(it) } ?: JsonNull),
                "changedAt" to JsonPrimitive(changedAt),
            ),
        )
        val fields = linkedMapOf<String, JsonElement>(
            "name" to field(item.name, item.nameChangedAtMs),
            "keyword" to field(item.keyword, item.keywordChangedAtMs),
            "group" to field(item.group, item.groupChangedAtMs),
            "deleted" to JsonObject(
                mapOf("value" to JsonPrimitive(item.deleted), "changedAt" to JsonPrimitive(item.deletedChangedAtMs)),
            ),
        )
        when (item) {
            is SnippetEntity -> {
                fields["createdAt"] = JsonPrimitive(item.createdAtMs)
                fields["text"] = field(item.text, item.textChangedAtMs)
            }
            is QuicklinkEntity -> {
                fields["createdAt"] = JsonPrimitive(item.createdAtMs)
                fields["address"] = field(item.address, item.addressChangedAtMs)
            }
        }
        return JsonObject(
            mapOf(
                "v" to JsonPrimitive(1),
                "files" to JsonObject(emptyMap()),
                "item" to JsonObject(fields),
            ),
        )
    }

    /** Notes the position of an uploaded item, and clears its mark unless it changed again meanwhile. */
    private suspend fun markSavedUploaded(sent: SavedFields, position: Long) {
        database.withTransaction {
            when (sent) {
                is SnippetEntity -> {
                    val latest = snippetDao.getById(sent.id) ?: return@withTransaction
                    snippetDao.upsert(latest.copy(syncPosition = position, dirty = latest != sent))
                }
                is QuicklinkEntity -> {
                    val latest = quicklinkDao.getById(sent.id) ?: return@withTransaction
                    quicklinkDao.upsert(latest.copy(syncPosition = position, dirty = latest != sent))
                }
                else -> Unit
            }
        }
    }

    private suspend fun pushDirtyClips(
        config: StoredSyncConfig,
        info: ServerInfo,
        unavailable: Set<String>,
    ): Boolean {
        val dirty = clipDao.getDirtyClipsForAccount(config.accountIdHex)
        var hadIssues = false
        for (clip in dirty) {
            if ("$COLLECTION_CLIPS/${clip.id}" in unavailable) continue
            if (clip.rejectedRevision == clip.localRevision &&
                clip.rejectedMaxRecordBytes >= info.maxRecordBytes &&
                clip.rejectedMaxFileBytes >= info.maxFileBytes
            ) {
                continue
            }
            try {
                pushSingleClip(config, info, clip)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: SyncHttpException) {
                if (isFatalSyncHttpError(error)) throw error
                noteUploadFailure(error)
                if (error.statusCode == 413 && error.errorCode != QUOTA_EXCEEDED_CODE) {
                    markClipRejectedForLimits(clip.id, clip.localRevision, info)
                }
                Log.w(TAG, "Clip upload failed for ${clip.id}: ${error.message}")
                hadIssues = true
            } catch (error: Exception) {
                Log.w(TAG, "Clip upload failed for ${clip.id}: ${error.message}")
                hadIssues = true
            }
        }
        return hadIssues
    }

    private suspend fun markClipRejectedForLimits(clipId: String, revision: Long, info: ServerInfo) {
        withContext(Dispatchers.IO) {
            database.withTransaction {
                val latest = clipDao.getById(clipId) ?: return@withTransaction
                if (latest.localRevision != revision) return@withTransaction
                clipDao.upsert(
                    latest.copy(
                        rejectedRevision = revision,
                        rejectedMaxRecordBytes = info.maxRecordBytes,
                        rejectedMaxFileBytes = info.maxFileBytes,
                    ),
                )
            }
        }
    }

    private suspend fun pushSingleClip(
        config: StoredSyncConfig,
        info: ServerInfo,
        initial: ClipEntity,
    ) {
        var current = initial
        repeat(3) {
            val uploadedRevision = current.localRevision
            val priorAgreedFileIds = parseFileIdSet(current.fileDescriptorJson)
            val prepared = buildClipEnvelope(config, info, current)
            val recordId = SyncCrypto.hexDecode(current.id)
            val sealed = SyncCrypto.sealRecord(
                jsonBytes = prepared.envelopeJson.toByteArray(Charsets.UTF_8),
                accountId = config.accountKeys.accountId,
                dataKey = config.accountKeys.dataKey,
                collection = COLLECTION_CLIPS,
                recordId = recordId,
            )
            if (sealed.ciphertext.size.toLong() > info.maxRecordBytes) {
                markClipRejectedForLimits(current.id, uploadedRevision, info)
                throw SyncHttpException(statusCode = 413, errorCode = "too-large")
            }

            try {
                val position = http.putRecord(
                    serverAddress = config.serverAddress,
                    keys = config.accountKeys,
                    collection = COLLECTION_CLIPS,
                    idHex = current.id,
                    writeSalt = sealed.writeSalt,
                    ciphertext = sealed.ciphertext,
                    basedOnPosition = current.syncPosition.takeIf { it > 0L },
                )
                val retiredFileIds = priorAgreedFileIds - prepared.fileIds
                val stagedEntries = stagedUploadDao.getForClip(config.accountIdHex, current.id)
                val obsoleteStagedIds = stagedEntries
                    .filter { it.uploaded && it.fileIdHex !in prepared.fileIds }
                    .map { it.fileIdHex }
                val allToRetire = (retiredFileIds + obsoleteStagedIds).distinct()

                withContext(Dispatchers.IO) {
                    database.withTransaction {
                        if (allToRetire.isNotEmpty()) {
                            pendingFileRemovalDao.insertAll(
                                allToRetire.map { PendingFileRemovalEntity(config.accountIdHex, it) },
                            )
                        }
                        stagedUploadDao.deleteForClip(config.accountIdHex, current.id)
                        val latest = clipDao.getById(current.id) ?: return@withTransaction
                        if (latest.localRevision == uploadedRevision) {
                            clipDao.upsert(
                                latest.copy(
                                    syncPosition = position,
                                    dirty = false,
                                    rejectedRevision = null,
                                    rejectedMaxRecordBytes = 0L,
                                    rejectedMaxFileBytes = 0L,
                                    fileDescriptorJson = prepared.filesJson,
                                    remoteClipJson = prepared.remoteClipJson,
                                ),
                            )
                        } else {
                            // A local edit or delete happened during network I/O; keep it queued on the new position.
                            clipDao.upsert(
                                latest.copy(
                                    syncPosition = position,
                                    dirty = true,
                                    fileDescriptorJson = prepared.filesJson,
                                ),
                            )
                        }
                    }
                    for (entry in stagedEntries) {
                        stagedSealedFile(entry.fileIdHex).delete()
                    }
                }
                return
            } catch (conflict: SyncHttpException) {
                if (conflict.statusCode == 412) {
                    if (conflict.conflictRecord != null) {
                        val applied = applyRemoteRecord(config, info, conflict.conflictRecord)
                        if (!applied) throw conflict
                    } else {
                        // Server has no record at this ID (e.g. stale position); reset to create condition.
                        withContext(Dispatchers.IO) {
                            database.withTransaction {
                                val latest = clipDao.getById(current.id) ?: return@withTransaction
                                clipDao.upsert(latest.copy(syncPosition = 0L))
                            }
                        }
                    }
                    val reloaded = clipDao.getById(current.id) ?: return
                    if (!reloaded.dirty || reloaded.syncAccountId != config.accountIdHex) return
                    current = reloaded
                } else {
                    throw conflict
                }
            }
        }
        throw IllegalStateException("Too many conflicts uploading clip ${current.id}")
    }

    private suspend fun buildClipEnvelope(
        config: StoredSyncConfig,
        info: ServerInfo,
        clip: ClipEntity,
    ): PreparedClipUpload {
        if (clip.deletedAtMs != null) {
            val envelope = JsonObject(
                mapOf(
                    "v" to JsonPrimitive(1),
                    "files" to JsonObject(emptyMap()),
                    "item" to JsonObject(mapOf("deletedAt" to JsonPrimitive(clip.deletedAtMs))),
                ),
            )
            return PreparedClipUpload(
                envelopeJson = canonicalJson(envelope),
                filesJson = null,
                remoteClipJson = null,
                fileIds = emptySet(),
            )
        }

        val existingFilesMap = parseJsonObjectOrEmpty(clip.fileDescriptorJson).toMutableMap()
        val baseClipMap = parseJsonObjectOrEmpty(clip.remoteClipJson).toMutableMap()
        val keepRichFile = baseClipMap["hasRichFile"]?.jsonPrimitive?.booleanOrNull == true
        val filesMap = linkedMapOf<String, JsonElement>()
        // Preserve untouched descriptors (including rich when still referenced, or future attachments) verbatim.
        for ((k, v) in existingFilesMap) {
            if (k != "text" && k != "image" && (k != "rich" || keepRichFile)) {
                filesMap[k] = v
            }
        }

        if (clip.type == ClipRepository.TYPE_IMAGE && clip.imageFilename != null) {
            val file = repository.imageFileFor(clip.imageFilename)
            if (file.exists()) {
                val desc = ensureFileDescriptorForUpload(
                    config = config,
                    info = info,
                    clipId = clip.id,
                    fieldName = "image",
                    localFile = file,
                    existingDescObj = existingFilesMap["image"] as? JsonObject,
                )
                filesMap["image"] = desc
            } else {
                existingFilesMap["image"]?.let { filesMap["image"] = it }
            }
        }

        var textFileSizeBytes: Long? = null
        if (clip.type == ClipRepository.TYPE_TEXT && clip.textFilename != null) {
            val file = repository.textFileFor(clip.textFilename)
            if (file.exists()) {
                textFileSizeBytes = file.length()
                val desc = ensureFileDescriptorForUpload(
                    config = config,
                    info = info,
                    clipId = clip.id,
                    fieldName = "text",
                    localFile = file,
                    existingDescObj = existingFilesMap["text"] as? JsonObject,
                )
                filesMap["text"] = desc
            } else {
                existingFilesMap["text"]?.let { filesMap["text"] = it }
            }
        }

        val liveClipMap = linkedMapOf<String, JsonElement>()
        for ((k, v) in baseClipMap) {
            liveClipMap[k] = v
        }

        val hasTextFile = "text" in filesMap
        val hasImageFile = "image" in filesMap
        val hasRichFile = "rich" in filesMap
        val existingHasRichContent = liveClipMap["hasRichContent"]?.jsonPrimitive?.booleanOrNull ?: false

        liveClipMap["type"] = JsonPrimitive(clip.type)
        liveClipMap["timestamp"] = JsonPrimitive(clip.timestampMs)
        liveClipMap["hasTextFile"] = JsonPrimitive(hasTextFile)
        liveClipMap["hasImageFile"] = JsonPrimitive(hasImageFile)
        liveClipMap["hasRichFile"] = JsonPrimitive(hasRichFile)
        liveClipMap["hasRichContent"] = JsonPrimitive(existingHasRichContent || hasRichFile)
        liveClipMap["isPinned"] = JsonPrimitive(clip.isPinned)
        liveClipMap["isBookmarked"] = JsonPrimitive(clip.isBookmarked)
        if ("tags" !in liveClipMap) liveClipMap["tags"] = JsonArray(emptyList())
        if ("isTruncated" !in liveClipMap) liveClipMap["isTruncated"] = JsonPrimitive(false)
        if ("aiTags" !in liveClipMap) liveClipMap["aiTags"] = JsonArray(emptyList())
        liveClipMap["modifiedAt"] = JsonPrimitive(clip.modifiedAtMs)
        liveClipMap["deviceOrigin"] = JsonPrimitive(clip.deviceOrigin)
        if (clip.deviceOrigin.isNotBlank()) liveClipMap["deviceName"] = JsonPrimitive(clip.deviceOrigin)
        liveClipMap["annotationClocks"] = JsonObject(
            mapOf(
                "pinnedAt" to JsonPrimitive(clip.pinnedAtMs),
                "bookmarkedAt" to JsonPrimitive(clip.bookmarkedAtMs),
                "tagsAt" to JsonPrimitive(clip.tagsAtMs),
            ),
        )
        if (clip.sourceApp != null) {
            liveClipMap["sourceApp"] = JsonPrimitive(clip.sourceApp)
        } else {
            liveClipMap.remove("sourceApp")
        }
        if (clip.textContent != null) {
            liveClipMap["textContent"] = JsonPrimitive(clip.textContent)
        } else {
            liveClipMap.remove("textContent")
        }
        if (textFileSizeBytes != null && "originalSizeBytes" !in liveClipMap) {
            liveClipMap["originalSizeBytes"] = JsonPrimitive(textFileSizeBytes)
        }

        val filesObj = JsonObject(filesMap)
        val clipObj = JsonObject(liveClipMap)
        val envelope = JsonObject(
            mapOf(
                "v" to JsonPrimitive(1),
                "files" to filesObj,
                "item" to JsonObject(mapOf("clip" to clipObj)),
            ),
        )
        val fileIds = filesMap.values.mapNotNull { elem ->
            val idB64 = (elem as? JsonObject)?.get("id")?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            try {
                SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(idB64))
            } catch (_: Exception) {
                null
            }
        }.toSet()
        return PreparedClipUpload(
            envelopeJson = canonicalJson(envelope),
            filesJson = if (filesMap.isNotEmpty()) canonicalJson(filesObj) else null,
            remoteClipJson = canonicalJson(clipObj),
            fileIds = fileIds,
        )
    }

    internal suspend fun ensureFileDescriptorForUpload(
        config: StoredSyncConfig,
        info: ServerInfo,
        clipId: String,
        fieldName: String,
        localFile: File,
        existingDescObj: JsonObject?,
    ): JsonObject {
        val (shaBytes, fileLen) = withContext(Dispatchers.IO) { SyncCrypto.sha256File(localFile) }
        val shaHex = SyncCrypto.hexEncode(shaBytes)
        val sealedSize = SyncCrypto.sealedFileSize(fileLen)
        if (sealedSize > info.maxFileBytes) {
            throw SyncHttpException(statusCode = 413, errorCode = "too-large")
        }

        val existingDesc = parseFileDescriptor(existingDescObj)
        if (existingDescObj != null && existingDesc != null && existingDesc.length == fileLen) {
            val existingShaHex = try {
                SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(existingDesc.sha256))
            } catch (_: Exception) {
                null
            }
            if (existingShaHex == shaHex) {
                return existingDescObj
            }
        }

        val staged = stagedUploadDao.get(config.accountIdHex, clipId, fieldName)
        if (staged != null && staged.contentSha256Hex == shaHex && staged.contentLength == fileLen) {
            val stagedDescObj = json.parseToJsonElement(staged.descriptorJson).jsonObject
            if (staged.uploaded) {
                return stagedDescObj
            }
            val sealedFile = stagedSealedFile(staged.fileIdHex)
            if (info.resumableUpload && (!sealedFile.exists() || sealedFile.length() != sealedSize)) resealStagedFile(staged, stagedDescObj, localFile, sealedFile)
            if (sealedFile.exists() && sealedFile.length() == sealedSize) {
                uploadSealedFile(config, info, staged.fileIdHex, sealedFile)
                stagedUploadDao.upsert(staged.copy(uploaded = true))
                sealedFile.delete()
                return stagedDescObj
            }
        }

        // Discard any outdated staged upload for this field and retire it if it had already been uploaded.
        if (staged != null) {
            stagedSealedFile(staged.fileIdHex).delete()
            if (staged.uploaded) {
                pendingFileRemovalDao.insert(PendingFileRemovalEntity(config.accountIdHex, staged.fileIdHex))
            } else if (info.resumableUpload) {
                abandonPendingUpload(config, staged.fileIdHex)
            }
            stagedUploadDao.deleteField(config.accountIdHex, clipId, fieldName)
        }

        val fileIdBytes = SyncCrypto.randomBytes(SyncCrypto.ID_LENGTH)
        val fileIdHex = SyncCrypto.hexEncode(fileIdBytes)
        val sealedFile = stagedSealedFile(fileIdHex)
        val descriptor = withContext(Dispatchers.IO) {
            SyncCrypto.sealFileStreaming(localFile, sealedFile, fileId = fileIdBytes)
        }
        val descObj = descriptorToJson(descriptor)
        val newStaged = StagedUploadEntity(
            accountId = config.accountIdHex,
            clipId = clipId,
            fieldName = fieldName,
            contentSha256Hex = shaHex,
            contentLength = fileLen,
            fileIdHex = fileIdHex,
            descriptorJson = canonicalJson(descObj),
            uploaded = false,
        )
        stagedUploadDao.upsert(newStaged)
        uploadSealedFile(config, info, fileIdHex, sealedFile)
        stagedUploadDao.upsert(newStaged.copy(uploaded = true))
        sealedFile.delete()
        return descObj
    }

    private suspend fun uploadSealedFile(config: StoredSyncConfig, info: ServerInfo, fileIdHex: String, sealedFile: File) {
        if (info.resumableUpload) {
            http.uploadFileResumable(config.serverAddress, config.accountKeys, fileIdHex, sealedFile)
        } else {
            http.uploadFile(config.serverAddress, config.accountKeys, fileIdHex, sealedFile)
        }
    }

    private suspend fun resealStagedFile(staged: StagedUploadEntity, descriptorObj: JsonObject, plainFile: File, sealedFile: File) {
        val descriptor = parseFileDescriptor(descriptorObj) ?: return
        withContext(Dispatchers.IO) {
            SyncCrypto.sealFileStreaming(
                plainFile = plainFile,
                sealedOutFile = sealedFile,
                fileId = SyncCrypto.hexDecode(staged.fileIdHex),
                fileKey = SyncCrypto.base64UrlDecode(descriptor.key),
            )
        }
    }

    private suspend fun abandonPendingUpload(config: StoredSyncConfig, fileIdHex: String) {
        try {
            http.abandonUpload(config.serverAddress, config.accountKeys, fileIdHex)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: IOException) {
            Log.w(TAG, "Could not drop the pending upload $fileIdHex: ${error.message}")
        }
    }

    private suspend fun deleteRemovedFiles(config: StoredSyncConfig) {
        val removals = pendingFileRemovalDao.getForAccount(config.accountIdHex)
        for (removal in removals) {
            try {
                http.deleteFile(config.serverAddress, config.accountKeys, removal.fileIdHex)
                pendingFileRemovalDao.delete(config.accountIdHex, removal.fileIdHex)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: SyncHttpException) {
                if (isFatalSyncHttpError(error)) throw error
                Log.w(TAG, "Failed retiring server file ${removal.fileIdHex}: ${error.message}")
            } catch (error: Exception) {
                Log.w(TAG, "Failed retiring server file ${removal.fileIdHex}: ${error.message}")
            }
        }
    }

    internal suspend fun downloadAndOpenFileToTemp(
        config: StoredSyncConfig,
        info: ServerInfo,
        descriptor: FileDescriptor,
        maxPlainBytes: Long,
    ): File {
        if (descriptor.length < 0L || descriptor.length > maxPlainBytes) {
            throw SyncCryptoException("File exceeds maximum allowed size")
        }
        val expectedSealedSize = SyncCrypto.sealedFileSize(descriptor.length)
        if (expectedSealedSize > info.maxFileBytes) {
            throw SyncHttpException(statusCode = 413, errorCode = "too-large")
        }
        val fileIdHex = SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(descriptor.id))
        // The sealed part keeps a fixed name so a download that broke off carries on where it stopped.
        val sealedTemp = File(repository.stagingDirectory(), "$PARTIAL_DOWNLOAD_PREFIX$fileIdHex$PARTIAL_DOWNLOAD_SUFFIX")
        if (sealedTemp.isFile && isStalePartialDownload(sealedTemp)) sealedTemp.delete()
        val plainTemp = File(repository.stagingDirectory(), "dl_plain_${UUID.randomUUID()}.tmp")
        var opened = false
        try {
            http.downloadFileTo(
                serverAddress = config.serverAddress,
                keys = config.accountKeys,
                fileIdHex = fileIdHex,
                destFile = sealedTemp,
                maxBytes = expectedSealedSize,
            )
            withContext(Dispatchers.IO) {
                SyncCrypto.openFileStreaming(
                    sealedFile = sealedTemp,
                    plainOutFile = plainTemp,
                    descriptor = descriptor,
                    maxPlainBytes = maxPlainBytes,
                )
            }
            opened = true
            return plainTemp
        } catch (error: Exception) {
            plainTemp.delete()
            throw error
        } finally {
            // A part that downloaded but did not open is not worth resuming; a part cut short by the network is.
            if (opened || sealedTemp.length() >= expectedSealedSize) sealedTemp.delete()
        }
    }

    private fun moveTempToClipFile(tempFile: File, destFile: File) {
        if (destFile.exists()) destFile.delete()
        if (!tempFile.renameTo(destFile)) {
            tempFile.copyTo(destFile, overwrite = true)
            tempFile.delete()
        }
    }

    private fun isStalePartialDownload(part: File): Boolean =
        System.currentTimeMillis() - part.lastModified() > PARTIAL_DOWNLOAD_MAX_AGE_MS

    /** Removes half-downloaded files nobody came back for, such as those of a file the server no longer has. */
    private fun removeStalePartialDownloads() {
        repository.stagingDirectory().listFiles { file ->
            file.name.startsWith(PARTIAL_DOWNLOAD_PREFIX) && file.name.endsWith(PARTIAL_DOWNLOAD_SUFFIX) && isStalePartialDownload(file)
        }?.forEach { it.delete() }
    }

    internal fun stagedSealedFile(fileIdHex: String): File =
        File(repository.stagingDirectory(), "staged_$fileIdHex.bin")

    private fun shouldDownloadRemoteCapture(local: ClipEntity?, remote: ParsedClipRecord): Boolean {
        if (local == null) return true
        if (local.deletedAtMs != null) {
            return !deleteOutranksLive(local.deletedAtMs, remote)
        }
        val localParsed = parseLocalClip(local)
        if (remoteCaptureWins(localParsed, remote)) return true
        // Download when the local file is missing, even if the local record wins.
        if (remote.type == ClipRepository.TYPE_IMAGE && local.imageFilename != null &&
            !repository.imageFileFor(local.imageFilename).exists()
        ) {
            return true
        }
        if (remote.type == ClipRepository.TYPE_TEXT && local.textFilename != null &&
            !repository.textFileFor(local.textFilename).exists()
        ) {
            return true
        }
        return false
    }

    private fun parseRemoteClip(clipObj: JsonObject, filesObj: JsonObject): ParsedClipRecord? {
        val type = clipObj["type"]?.jsonPrimitive?.contentOrNull ?: return null
        val timestamp = clipObj["timestamp"]?.jsonPrimitive?.longOrNull ?: return null
        val modifiedAt = clipObj["modifiedAt"]?.jsonPrimitive?.longOrNull ?: timestamp
        val clocks = clipObj["annotationClocks"]?.jsonObject
        val pinnedAt = clocks?.get("pinnedAt")?.jsonPrimitive?.longOrNull ?: modifiedAt
        val bookmarkedAt = clocks?.get("bookmarkedAt")?.jsonPrimitive?.longOrNull ?: modifiedAt
        val tagsAt = clocks?.get("tagsAt")?.jsonPrimitive?.longOrNull ?: modifiedAt
        val isPinned = clipObj["isPinned"]?.jsonPrimitive?.booleanOrNull ?: false
        val isBookmarked = clipObj["isBookmarked"]?.jsonPrimitive?.booleanOrNull ?: false
        val tags = (clipObj["tags"] as? JsonArray)?.mapNotNull { it.jsonPrimitive.contentOrNull } ?: emptyList()
        val textContent = clipObj["textContent"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        val sourceApp = clipObj["sourceApp"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        val deviceOrigin = (clipObj["deviceName"] ?: clipObj["deviceOrigin"])
            ?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
            .orEmpty()
        val hasTextFile = clipObj["hasTextFile"]?.jsonPrimitive?.booleanOrNull ?: false
        val hasImageFile = clipObj["hasImageFile"]?.jsonPrimitive?.booleanOrNull ?: false
        val hasRichFile = clipObj["hasRichFile"]?.jsonPrimitive?.booleanOrNull ?: false
        val hasRichContent = clipObj["hasRichContent"]?.jsonPrimitive?.booleanOrNull ?: false
        val ocrText = clipObj["ocrText"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        val isTruncated = clipObj["isTruncated"]?.jsonPrimitive?.booleanOrNull ?: false
        val originalSizeBytes = clipObj["originalSizeBytes"]?.let { if (it is JsonNull) null else it.jsonPrimitive.longOrNull }
        val searchIndex = clipObj["searchIndex"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        val aiTags = (clipObj["aiTags"] as? JsonArray)?.mapNotNull { it.jsonPrimitive.contentOrNull } ?: emptyList()
        val aiTitle = clipObj["aiTitle"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        val aiEnrichedAt = clipObj["aiEnrichedAt"]?.let { if (it is JsonNull) null else it.jsonPrimitive.longOrNull }
        val sourceObj = clipObj["source"] as? JsonObject
        val sourceChangedAt = sourceObj?.get("changedAt")?.jsonPrimitive?.longOrNull

        return ParsedClipRecord(
            type = type,
            timestampMs = timestamp,
            modifiedAtMs = modifiedAt,
            pinnedAtMs = pinnedAt,
            bookmarkedAtMs = bookmarkedAt,
            tagsAtMs = tagsAt,
            isPinned = isPinned,
            isBookmarked = isBookmarked,
            tags = tags,
            textContent = textContent,
            sourceApp = sourceApp,
            deviceOrigin = deviceOrigin,
            hasTextFile = hasTextFile,
            hasImageFile = hasImageFile,
            hasRichFile = hasRichFile,
            hasRichContent = hasRichContent,
            ocrText = ocrText,
            isTruncated = isTruncated,
            originalSizeBytes = originalSizeBytes,
            searchIndex = searchIndex,
            aiTags = aiTags,
            aiTitle = aiTitle,
            aiEnrichedAtMs = aiEnrichedAt,
            sourceObj = sourceObj,
            sourceChangedAtMs = sourceChangedAt,
            rawClipObj = clipObj,
            rawFilesObj = filesObj,
        )
    }

    private fun parseLocalClip(local: ClipEntity): ParsedClipRecord {
        val rawClip = parseJsonObjectOrEmpty(local.remoteClipJson)
        val rawFiles = parseJsonObjectOrEmpty(local.fileDescriptorJson)
        val tags = (rawClip["tags"] as? JsonArray)?.mapNotNull { it.jsonPrimitive.contentOrNull } ?: emptyList()
        val ocrText = rawClip["ocrText"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        val isTruncated = rawClip["isTruncated"]?.jsonPrimitive?.booleanOrNull ?: false
        val originalSizeBytes = rawClip["originalSizeBytes"]?.let { if (it is JsonNull) null else it.jsonPrimitive.longOrNull }
        val searchIndex = rawClip["searchIndex"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        val aiTags = (rawClip["aiTags"] as? JsonArray)?.mapNotNull { it.jsonPrimitive.contentOrNull } ?: emptyList()
        val aiTitle = rawClip["aiTitle"]?.let { if (it is JsonNull) null else it.jsonPrimitive.contentOrNull }
        val aiEnrichedAt = rawClip["aiEnrichedAt"]?.let { if (it is JsonNull) null else it.jsonPrimitive.longOrNull }
        val sourceObj = rawClip["source"] as? JsonObject
        val sourceChangedAt = sourceObj?.get("changedAt")?.jsonPrimitive?.longOrNull
        val hasRichFile = "rich" in rawFiles || (rawClip["hasRichFile"]?.jsonPrimitive?.booleanOrNull ?: false)
        val hasRichContent = hasRichFile || (rawClip["hasRichContent"]?.jsonPrimitive?.booleanOrNull ?: false)

        return ParsedClipRecord(
            type = local.type,
            timestampMs = local.timestampMs,
            modifiedAtMs = local.modifiedAtMs,
            pinnedAtMs = local.pinnedAtMs,
            bookmarkedAtMs = local.bookmarkedAtMs,
            tagsAtMs = local.tagsAtMs,
            isPinned = local.isPinned,
            isBookmarked = local.isBookmarked,
            tags = tags,
            textContent = local.textContent,
            sourceApp = local.sourceApp,
            deviceOrigin = local.deviceOrigin,
            hasTextFile = local.textFilename != null || "text" in rawFiles,
            hasImageFile = local.imageFilename != null || "image" in rawFiles,
            hasRichFile = hasRichFile,
            hasRichContent = hasRichContent,
            ocrText = ocrText,
            isTruncated = isTruncated,
            originalSizeBytes = originalSizeBytes,
            searchIndex = searchIndex,
            aiTags = aiTags,
            aiTitle = aiTitle,
            aiEnrichedAtMs = aiEnrichedAt,
            sourceObj = sourceObj,
            sourceChangedAtMs = sourceChangedAt,
            rawClipObj = rawClip,
            rawFilesObj = rawFiles,
        )
    }

    private fun deleteOutranksLive(deletedAtMs: Long, live: ParsedClipRecord): Boolean {
        if (live.timestampMs > deletedAtMs) return false
        val protectedClocks = mutableListOf<Long>()
        if (live.isPinned) protectedClocks.add(live.pinnedAtMs)
        if (live.isBookmarked) protectedClocks.add(live.bookmarkedAtMs)
        if (live.tags.isNotEmpty()) protectedClocks.add(live.tagsAtMs)
        val maxProtection = protectedClocks.maxOrNull() ?: return true
        return maxProtection <= deletedAtMs
    }

    private fun remoteCaptureWins(local: ParsedClipRecord, remote: ParsedClipRecord): Boolean {
        if (remote.modifiedAtMs != local.modifiedAtMs) {
            return remote.modifiedAtMs > local.modifiedAtMs
        }
        return captureTieBreakKey(remote) > captureTieBreakKey(local)
    }

    private fun captureTieBreakKey(record: ParsedClipRecord): String {
        val obj = JsonObject(
            mapOf(
                "type" to JsonPrimitive(record.type),
                "textContent" to (record.textContent?.let { JsonPrimitive(it) } ?: JsonNull),
                "sourceApp" to (record.sourceApp?.let { JsonPrimitive(it) } ?: JsonNull),
                "hasTextFile" to JsonPrimitive(record.hasTextFile),
                "hasImageFile" to JsonPrimitive(record.hasImageFile),
                "hasRichFile" to JsonPrimitive(record.hasRichFile),
                "hasRichContent" to JsonPrimitive(record.hasRichContent),
                "deviceOrigin" to JsonPrimitive(record.deviceOrigin),
            ),
        )
        return canonicalJson(obj)
    }

    private fun mergeBoolField(
        localValue: Boolean?,
        localClock: Long?,
        localModified: Long?,
        remoteValue: Boolean,
        remoteClock: Long,
        remoteModified: Long,
    ): Pair<Boolean, Long> {
        if (localValue == null || localClock == null) return remoteValue to remoteClock
        if (remoteClock != localClock) {
            return if (remoteClock > localClock) remoteValue to remoteClock else localValue to localClock
        }
        if (localModified != null && remoteModified != localModified) {
            return if (remoteModified > localModified) remoteValue to remoteClock else localValue to localClock
        }
        return if (remoteValue && !localValue) remoteValue to remoteClock else localValue to localClock
    }

    private fun mergeTagsField(
        localTags: List<String>?,
        localClock: Long?,
        localModified: Long?,
        remoteTags: List<String>,
        remoteClock: Long,
        remoteModified: Long,
    ): Pair<List<String>, Long> {
        if (localTags == null || localClock == null) return remoteTags to remoteClock
        if (remoteClock != localClock) {
            return if (remoteClock > localClock) remoteTags to remoteClock else localTags to localClock
        }
        if (localModified != null && remoteModified != localModified) {
            return if (remoteModified > localModified) remoteTags to remoteClock else localTags to localClock
        }
        val localCanon = canonicalJson(JsonArray(localTags.map { JsonPrimitive(it) }))
        val remoteCanon = canonicalJson(JsonArray(remoteTags.map { JsonPrimitive(it) }))
        return if (remoteCanon > localCanon) remoteTags to remoteClock else localTags to localClock
    }

    private fun remoteSourceWinsOnTie(localSource: JsonObject?, remoteSource: JsonObject?): Boolean {
        val localClear = isSourceClear(localSource)
        val remoteClear = isSourceClear(remoteSource)
        if (localClear) return false
        if (remoteClear) return true
        return utf8BytesGreater(sourceAddressBytes(remoteSource), sourceAddressBytes(localSource))
    }

    private fun isSourceClear(source: JsonObject?): Boolean {
        if (source == null) return true
        val address = source["address"] ?: return true
        return address is JsonNull
    }

    private fun sourceAddressBytes(source: JsonObject?): ByteArray {
        val address = source?.get("address") ?: return ByteArray(0)
        if (address is JsonPrimitive && address.isString) {
            return address.content.toByteArray(Charsets.UTF_8)
        }
        return canonicalJson(address).toByteArray(Charsets.UTF_8)
    }

    private fun utf8BytesGreater(left: ByteArray, right: ByteArray): Boolean {
        val shared = minOf(left.size, right.size)
        for (index in 0 until shared) {
            val leftByte = left[index].toInt() and 0xff
            val rightByte = right[index].toInt() and 0xff
            if (leftByte != rightByte) return leftByte > rightByte
        }
        return left.size > right.size
    }

    /**
     * A device record's change time is in milliseconds. Records written before that rule hold seconds; a
     * value below the limit cannot be a millisecond time of this century, so it is read as seconds.
     */
    private fun deviceClockMillis(clock: Long): Long =
        if (clock < DEVICE_CLOCK_SECONDS_LIMIT) clock * MILLIS_PER_SECOND else clock

    private fun mergeStringField(
        localValue: String?,
        localClock: Long?,
        remoteValue: String,
        remoteClock: Long,
    ): Pair<String, Long> {
        if (localValue == null || localClock == null) return remoteValue to remoteClock
        if (remoteClock != localClock) {
            return if (remoteClock > localClock) remoteValue to remoteClock else localValue to localClock
        }
        return if (remoteValue > localValue) remoteValue to remoteClock else localValue to localClock
    }

    private fun mergeNullableStringField(
        localValue: String?,
        localClock: Long?,
        remoteValue: String?,
        remoteClock: Long,
    ): Pair<String?, Long> {
        if (localClock == null) return remoteValue to remoteClock
        if (remoteClock != localClock) {
            return if (remoteClock > localClock) remoteValue to remoteClock else localValue to localClock
        }
        val localKey = localValue.orEmpty()
        val remoteKey = remoteValue.orEmpty()
        return if (remoteKey > localKey) remoteValue to remoteClock else localValue to localClock
    }

    private fun jsonStringOrNull(obj: JsonObject, key: String): String? {
        val element = obj[key] ?: return null
        if (element is JsonNull) return null
        return element.jsonPrimitive.contentOrNull
    }

    private fun inboxClipLabel(kind: String, tokenName: String, sender: String?): String {
        if (kind == "email") {
            val trimmedSender = sender?.trim().orEmpty()
            return if (trimmedSender.isNotEmpty()) "From email · $trimmedSender" else "From email"
        }
        if (kind == "webhook" || kind == "agent") {
            return if (isValidInboxName(tokenName)) "From $kind · $tokenName" else "From $kind"
        }
        if (isValidInboxName(tokenName)) {
            return if (tokenName.startsWith("From ")) tokenName else "From $tokenName"
        }
        return "From inbox"
    }

    private fun isValidInboxName(name: String): Boolean {
        val bytes = name.toByteArray(Charsets.UTF_8)
        if (bytes.isEmpty() || bytes.size > INBOX_NAME_LIMIT_BYTES) return false
        return name.codePoints().allMatch { it >= 0x20 && it != 0x7f }
    }

    private fun publishCreatedAccountProblem(address: String, keys: AccountKeys, error: Exception) {
        _state.value = SyncUiState(
            connected = true,
            serverAddress = address,
            webClientAddress = vault.loadWebClientAddress(),
            accountIdHex = keys.accountHeader,
            accountIdShort = keys.accountHeader.take(8),
            statusText = "Sync problem",
            errorMessage = syncFailureMessage(error),
            pendingRecoveryKey = vault.loadConfig()?.let(::pendingRecoveryText) ?: SyncCrypto.encodeRecoveryKey(keys.seed),
        )
    }

    private fun commitRequestHeaders(address: String, headers: List<SyncRequestHeader>) {
        SyncRequestHeaders.validate(headers)
        if (headers.isEmpty()) vault.clearRequestHeaders() else vault.saveRequestHeaders(address, headers)
    }

    private fun syncFailureMessage(error: Exception): String = when (error) {
        is SyncHttpException -> when {
            error.accountGone -> "This phone is no longer in the account. Pair again to continue."
            error.errorCode == "oidc-required" -> "This server requires a separate sign-in."
            error.errorCode == DEVICE_NOT_APPROVED_CODE -> DEVICE_NOT_APPROVED_MESSAGE
            error.statusCode == 401 -> "This device is no longer authorised."
            error.errorCode == QUOTA_EXCEEDED_CODE -> OUT_OF_SPACE_MESSAGE
            else -> "Sync error (${error.errorCode})"
        }
        else -> error.message ?: "Can't reach the server"
    }

    /** Remembers that the server turned a write away because the account is full, to say so when the sync ends. */
    internal fun noteUploadFailure(error: SyncHttpException) {
        if (error.errorCode == QUOTA_EXCEEDED_CODE) serverOutOfSpace = true
    }

    /**
     * Fetches a file of a Saved item that sync left on the server, such as a large file, when the person opens it.
     * Throws when sync is off or the server cannot be reached.
     */
    suspend fun downloadSavedFile(idHex: String, name: String) {
        val started = vault.beginAccountWork() ?: throw IllegalStateException("Sync is not connected.")
        withContext(AccountGenerationElement(started.second)) {
            val config = started.first
            savedSync.download(config, http.getInfo(config.serverAddress), idHex, name)
        }
    }

    /** Puts the notices from other devices that are still current on the screen, once each. */
    private suspend fun showNotices(config: StoredSyncConfig) {
        for (notice in noticesSync.toShow(config, System.currentTimeMillis())) {
            if (NoticeNotifier.show(context, notice)) noticesSync.markShown(notice)
        }
    }

    internal fun isFatalSyncHttpError(error: SyncHttpException): Boolean {
        return error.accountGone ||
            (error.statusCode == 400 && error.errorCode in setOf("invalid_grant", "invalid_dpop_proof", "use_dpop_nonce")) ||
            error.statusCode in setOf(401, 403, 429) ||
            error.statusCode >= 500
    }

    private fun parseJsonObjectOrEmpty(raw: String?): JsonObject {
        if (raw.isNullOrBlank()) return JsonObject(emptyMap())
        return try {
            json.parseToJsonElement(raw).jsonObject
        } catch (error: Exception) {
            Log.w(TAG, "Ignoring malformed cached JSON object: ${error.message}")
            JsonObject(emptyMap())
        }
    }

    private fun parseFileIdSet(rawFilesJson: String?): Set<String> {
        val obj = parseJsonObjectOrEmpty(rawFilesJson)
        return obj.values.mapNotNull { elem ->
            val idB64 = (elem as? JsonObject)?.get("id")?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            try {
                SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(idB64))
            } catch (_: Exception) {
                null
            }
        }.toSet()
    }

    internal fun parseFileDescriptor(obj: JsonObject?): FileDescriptor? {
        if (obj == null) return null
        val id = obj["id"]?.jsonPrimitive?.contentOrNull ?: return null
        val key = obj["key"]?.jsonPrimitive?.contentOrNull ?: return null
        val length = obj["length"]?.jsonPrimitive?.longOrNull ?: return null
        val chunks = obj["chunks"]?.jsonPrimitive?.intOrNull ?: return null
        val sha256 = obj["sha256"]?.jsonPrimitive?.contentOrNull ?: return null
        return FileDescriptor(id = id, key = key, length = length, chunks = chunks, sha256 = sha256)
    }

    private fun descriptorToJson(desc: FileDescriptor): JsonObject = JsonObject(
        mapOf(
            "id" to JsonPrimitive(desc.id),
            "key" to JsonPrimitive(desc.key),
            "length" to JsonPrimitive(desc.length),
            "chunks" to JsonPrimitive(desc.chunks),
            "sha256" to JsonPrimitive(desc.sha256),
        ),
    )

    companion object {
        private const val TAG = "YankSyncEngine"
        private const val COLLECTION_ACCOUNT = "account"
        private const val SAVED_PUSH_ATTEMPTS = 3
        private const val COLLECTION_CLIPS = "clips"
        private const val COLLECTION_SNIPPETS = "snippets"
        private const val COLLECTION_QUICKLINKS = "quicklinks"
        private const val COLLECTION_SETTINGS = "settings"
        private const val STATUS_CONFLICT = 409
        private const val RECOVERY_NEEDS_NEWER_SERVER = "This server cannot make a new recovery key. Update it first."
        private const val RECOVERY_CHANGED_ELSEWHERE = "Another device changed the recovery key at the same time. Try again."
        private const val REMOVAL_NEEDS_NEWER_SERVER = "This server cannot change the account key. Update it to remove a device."
        private const val DEVICE_CLOCK_SECONDS_LIMIT = 100_000_000_000L
        private const val MILLIS_PER_SECOND = 1000L
        private const val BYTE_MASK = 0xFF
        private const val PLATFORM_ANDROID = "android"
        private const val PAIRING_2_RESPONSES = 2
        private const val SCANNED_CODE_ON_NEW_DEVICE = "Scan this code with Yank on a device that is already set up."
        private const val SCANNED_CODE_OTHER_SERVER = "That code is for a different server."
        private const val ANOTHER_DEVICE_ANSWERED = "Another device is already being added. Start again with a new code."
        private const val SERVER_KIND_BROWSER = "browser"
        private const val SERVER_KIND_APP = "app"
        private const val PLATFORM_WEB = "web"
        private const val SETTINGS_PUSH_ATTEMPTS = 3

        /** The server's answer to a write that is bigger than it takes. Nothing is stored. */
        const val TOO_LARGE_STATUS = 413
        const val TOO_LARGE_CODE = "too-large"

        /** The server's answer to a write when the account is full. */
        const val QUOTA_EXCEEDED_CODE = "quota-exceeded"
        const val OUT_OF_SPACE_MESSAGE = "Your server is out of space."

        /** The largest history limit older readers know. They read "Keep clips for" from the retention fields. */
        private const val PUBLISHED_HISTORY_LIMIT = 1000
        private const val COLLECTION_DEVICES = "devices"
        private const val PARTIAL_DOWNLOAD_MAX_AGE_MS = 24L * 60L * 60L * 1000L
        private const val PARTIAL_DOWNLOAD_PREFIX = "dl_sealed_"
        private const val PARTIAL_DOWNLOAD_SUFFIX = ".part"
        private const val COLLECTION_SAVED = SavedCollectionSync.COLLECTION
        private const val COLLECTION_NOTICES = NoticesCollectionSync.COLLECTION
        private val SYNCED_COLLECTIONS = setOf(
            COLLECTION_CLIPS,
            COLLECTION_SNIPPETS,
            COLLECTION_QUICKLINKS,
            COLLECTION_SAVED,
            COLLECTION_NOTICES,
            COLLECTION_SETTINGS,
            COLLECTION_DEVICES,
        )
        private const val PERIODIC_WORK_NAME = "yank_periodic_sync"
        private const val IMMEDIATE_WORK_NAME = "yank_immediate_sync"
        private const val STATUS_WAITING_FOR_BACKGROUND_SYNC = "Waiting for background sync"
        private const val SHARE_LINK_LIFETIME_SECONDS = 7L * 24L * 60L * 60L
        private const val SEND_KEY_PREFIX = "yank-send-key-1:"
        private const val SEND_KEY_V2_PREFIX = "yank-send-key-2:"
        private const val UNCERTAIN_INBOX_RECORD_WRITE_ATTEMPTS = 3
        private const val UNCERTAIN_INBOX_RECORD_WRITE_BACKOFF_MS = 400L
        private const val INVENTORY_INTERVAL_MS = 7L * 24L * 60L * 60L * 1000L
        private const val MAX_IMAGE_BLOB_BYTES = 32L * 1024L * 1024L
        private const val MAX_TEXT_BLOB_BYTES = 16L * 1024L * 1024L
        private const val INBOX_TEXT_LIMIT_BYTES = 1 shl 20
        private const val PAGE_TEXT_ATTACHMENT = "page.txt"
        private const val ONE_BYTE_LIMIT = 0x80
        private const val TWO_BYTE_LIMIT = 0x800
        private const val THREE_BYTE_LIMIT = 0x10000
        private const val INBOX_TITLE_LIMIT_BYTES = 1024
        private const val INBOX_NAME_LIMIT_BYTES = 64
        private const val INBOX_SENDER_LIMIT_BYTES = 256
        private const val INBOX_ATTACHMENT_LIMIT = 32
        private const val SEPARATE_WEB_CLIENT_HOST_ERROR =
            "Web client address must use a separate hostname outside your sync server’s domain."

        private fun normalizedHost(raw: String): String {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) return ""
            val withScheme = if (trimmed.contains("://")) trimmed else "https://$trimmed"
            val host = runCatching { java.net.URI(withScheme).host }.getOrNull() ?: return ""
            return host.trim('[', ']', '.').lowercase(java.util.Locale.ROOT)
        }

        fun isApiHostCoveredByClient(webClientOrigin: String, serverAddress: String): Boolean {
            val clientHost = normalizedHost(webClientOrigin)
            val apiHost = normalizedHost(serverAddress)
            if (clientHost.isEmpty() || apiHost.isEmpty()) return false
            return apiHost == clientHost || apiHost.endsWith(".$clientHost")
        }

        /** Whether [left] sorts after [right] by its UTF-8 bytes, the tie-break of every record merge. */
        fun utf8Greater(left: String, right: String): Boolean {
            val a = left.toByteArray(Charsets.UTF_8)
            val b = right.toByteArray(Charsets.UTF_8)
            for (i in 0 until minOf(a.size, b.size)) {
                val difference = (a[i].toInt() and BYTE_MASK) - (b[i].toInt() and BYTE_MASK)
                if (difference != 0) return difference > 0
            }
            return a.size > b.size
        }

        fun canonicalJson(element: JsonElement): String {
            return when (element) {
                is JsonObject -> {
                    val sorted = element.entries.sortedBy { it.key }
                    sorted.joinToString(prefix = "{", postfix = "}", separator = ",") { (k, v) ->
                        "${JsonPrimitive(k)}:${canonicalJson(v)}"
                    }
                }
                is JsonArray -> element.joinToString(prefix = "[", postfix = "]", separator = ",") { canonicalJson(it) }
                is JsonPrimitive -> element.toString()
            }
        }
    }
}
