// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.util.Log
import com.thepatientzero.yank.data.StoredGrant
import com.thepatientzero.yank.data.SyncSeedVault
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.SerialName
import kotlinx.serialization.SerializationException
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.net.URLEncoder
import java.util.Locale
import java.util.concurrent.TimeUnit
import okhttp3.MediaType
import okhttp3.Request
import okhttp3.RequestBody
import okio.BufferedSink
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.coroutineContext

internal class AccountGenerationElement(val generation: Long) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<AccountGenerationElement>
}

/** `GET /v1/info` lists this when the server runs pairing 2. */
const val FEATURE_PAIRING_2 = "pairing-2"

/** `GET /v1/info` lists this when the server changes the account key on removal and holds a recovery key apart. */
const val FEATURE_KEY_ROTATION = "key-rotation"

/** The answer of a gated account to a device that no existing device approved. */
const val DEVICE_NOT_APPROVED_CODE = "device-not-approved"
const val DEVICE_NOT_APPROVED_MESSAGE = "This phone isn't approved yet. Approve it on a device you already use."

class SyncHttpException(
    val statusCode: Int,
    val errorCode: String,
    val conflictRecord: RemoteRecord? = null,
    val accountGone: Boolean = false,
) : IOException(
    if (errorCode == DEVICE_NOT_APPROVED_CODE) DEVICE_NOT_APPROVED_MESSAGE else "Sync server error $statusCode ($errorCode)",
)

/** A device signed in to the account on the server: an app, or a browser that signed in with a passkey. */
@Serializable
data class ServerDevice(
    val id: String,
    val name: String,
    val kind: String,
    val current: Boolean = false,
    /** SHA-256 of the pairing request that admitted the device, as base64url. */
    val requestHash: String? = null,
    /** The device's key thumbprint, its wrap key and the mac that vouches for them, as base64url. */
    val thumbprint: String? = null,
    val wrapKey: String? = null,
    val mac: String? = null,
    /** When the device was added, in seconds since 1970; 0 when the server does not say. */
    val createdAt: Long = 0L,
    /** When the server last saw the device, in seconds since 1970; 0 when it never did. */
    val lastSeenAt: Long = 0L,
)

@Serializable
data class ServerDeviceList(
    /** Once true, the server signs in only devices that an existing device approved. */
    val gated: Boolean = false,
    /** How many times the account key has changed. */
    val epoch: Int = 0,
    /** True once the account has a recovery key that is separate from its account key. */
    val recovery: Boolean = false,
    /** When the recovery key was made or last replaced, in seconds since 1970; 0 when the account has none. */
    val recoverySetAt: Long = 0L,
    /** The public recovery data that a device checks against its mac before it seals a new chain to it. */
    val recoveryData: ServerRecoveryData? = null,
    val devices: List<ServerDevice> = emptyList(),
)

@Serializable
private data class ApproveDeviceBody(
    val thumbprint: String,
    val name: String,
    val kind: String,
    val requestHash: String? = null,
    val wrapKey: String,
    val mac: String,
)

@Serializable
private data class WrapKeyBody(
    val wrapKey: String,
    val mac: String,
    val ref: String,
)

@Serializable
private data class RecoveryHandleBody(
    val handle: String,
)

/** The recovery data of an account as a device uploads it: the public keys, their mac and the sealed chain (unpadded base64url). */
@Serializable
data class ServerRecovery(
    val handle: String,
    /** The public recovery authority key. */
    val key: String,
    val sealKey: String,
    val mac: String,
    val blob: String,
)

/** The recovery data the server keeps besides the blob. */
@Serializable
data class ServerRecoveryData(
    val handle: String,
    val key: String,
    val sealKey: String,
    val mac: String,
)

/** New recovery data with the epoch of the chain its blob seals, for `POST /v1/recovery/replace`. */
@Serializable
data class ServerRecoveryReplacement(
    val handle: String,
    val key: String,
    val sealKey: String,
    val mac: String,
    val blob: String,
    val epoch: Int,
)

/**
 * The entry of the device that rotated the key, as the receiving device checks it. [macs] holds that device's mac
 * under the data key of each earlier epoch, oldest first, so a device at any earlier epoch can check it.
 */
@Serializable
data class ServerWrapSender(
    val thumbprint: String,
    val wrapKey: String,
    val macs: List<String>,
    val name: String,
    val kind: String,
)

/** One device that stays through a rotation: its new mac and, unless it rotates, the whole new chain wrapped to it. */
@Serializable
data class ServerRotationWrap(
    val id: String,
    val wrapKey: String,
    val mac: String,
    val wrapped: String,
)

@Serializable
data class ServerRotation(
    val from: Int,
    val to: Int,
    val remove: String,
    val authority: String,
    val recovery: ServerRecovery,
    val sender: ServerWrapSender,
    val wraps: List<ServerRotationWrap>,
    val drop: List<String>,
)

/** A wrap of a new account key chain, addressed to this device. */
@Serializable
data class ServerSelfWrap(
    val epoch: Int,
    val sender: ServerWrapSender,
    val wrapped: String,
)

@Serializable
data class ServerRecoveryBlob(
    val account: String,
    val epoch: Int,
    val blob: String,
)

@Serializable
data class ServerInfo(
    val versions: List<Int> = emptyList(),
    val maxRecordBytes: Long = 1048576L,
    val maxFileBytes: Long = 268435456L,
    val maxWaitSeconds: Int = 30,
    val push: Boolean = false,
    val features: List<String> = emptyList(),
    val resumableUpload: Boolean = false,
) {
    val rotatesKeys: Boolean get() = FEATURE_KEY_ROTATION in features
}

@Serializable
data class RemoteRecord(
    val collection: String,
    val id: String,
    val position: Long,
    val salt: String,
    val ciphertext: String,
)

@Serializable
data class RecordInventoryEntry(
    val collection: String,
    val id: String,
    val position: Long,
)

@Serializable
data class RecordInventoryPage(
    val records: List<RecordInventoryEntry> = emptyList(),
    val next: String = "",
    val more: Boolean = false,
)

@Serializable
data class ChangePage(
    val records: List<RemoteRecord> = emptyList(),
    val next: Long = 0L,
    val more: Boolean = false,
    val inbox: Int = 0,
)

@Serializable
data class PutRecordResponse(
    val position: Long,
)

@Serializable
data class UploadState(
    val offset: Long,
    val done: Boolean = false,
)

@Serializable
data class ErrorBody(
    val error: String = "unknown",
    val record: RemoteRecord? = null,
)

@Serializable
data class PairingFetchResponse(
    val messages: List<String> = emptyList(),
)

@Serializable
data class InboxItemWire(
    val id: String,
    val enc: String,
    val ciphertext: String,
    val receivedAt: Long,
    val source: String? = null,
    val kind: String? = null,
)

@Serializable
data class InboxPage(
    val items: List<InboxItemWire> = emptyList(),
    val next: String = "",
    val more: Boolean = false,
)

@Serializable
data class InboxTokenInfo(
    val id: String,
    val name: String,
    val kind: String,
    val created: Long,
    val lastUsed: Long? = null,
)

@Serializable
data class InboxTokenListResponse(
    val tokens: List<InboxTokenInfo> = emptyList(),
)

@Serializable
data class CreatedInboxTokenResponse(
    val id: String,
    val token: String,
)

@Serializable
internal data class OauthChallengeBody(
    val challengeId: String = "",
    val serverKey: String = "",
    val expiresAt: Long = 0L,
)

@Serializable
internal data class OauthTokenBody(
    @SerialName("access_token") val accessToken: String = "",
    @SerialName("token_type") val tokenType: String = "",
    @SerialName("expires_in") val expiresIn: Int = 0,
    @SerialName("refresh_token") val refreshToken: String? = null,
    @SerialName("grant_id") val grantId: String = "",
)

class SyncHttpClient internal constructor(
    private val vault: SyncSeedVault,
    internal val network: SyncNetwork,
    private val deviceName: () -> String,
    private val deviceKeys: SyncDeviceKeyStore = SyncDeviceKeyStore(),
) {
    private val json = Json { ignoreUnknownKeys = true }
    private val flightLock = Mutex()
    private val flights = HashMap<String, CompletableDeferred<StoredGrant>>()
    private val authorizationScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val nonceLock = Mutex()
    private val nonces = HashMap<String, String>()

    suspend fun getInfo(serverAddress: String): ServerInfo {
        val response = execute(
            method = "GET",
            url = "$serverAddress/v1/info",
            headers = emptyMap(),
            body = null,
        )
        ensureOk(response.status, response.body)
        return decodeJson(ServerInfo.serializer(), response.body)
    }

    suspend fun createAccount(
        serverAddress: String,
        keys: AccountKeys,
        enrolToken: String,
        onAccepted: suspend () -> Unit,
    ) {
        if (enrolToken.any { it == '\r' || it == '\n' || it == '\u0000' }) {
            throw IllegalArgumentException("Enter the enrolment token.")
        }
        val generation = boundGeneration()
        val name = SyncCrypto.deviceLabel(deviceName())
        val body = formBody(
            "account" to keys.accountHeader,
            "authority_key" to SyncCrypto.base64UrlEncode(keys.authorityPublicKey),
            "name" to name,
        )
        val response = executeNonce(
            method = "POST",
            serverAddress = serverAddress,
            path = "/v1/accounts",
            token = null,
            extraHeaders = mapOf(
                "Content-Type" to FORM_CONTENT_TYPE,
                "Yank-Enrol" to enrolToken,
            ),
            body = body,
        )
        if (response.status == 200 || response.status == 201) onAccepted()
        when (response.status) {
            201 -> storeIssued(
                body = response.body,
                accountIdHex = keys.accountHeader,
                name = name,
                existingRefresh = null,
                serverAddress = serverAddress,
                generation = generation,
            )
            200 -> singleFlight(keys.accountHeader) {
                signInReplacing(
                    serverAddress = serverAddress,
                    keys = keys,
                    name = name,
                    accountGone = false,
                    generation = generation,
                )
            }
            else -> throw parseError(response.status, response.body)
        }
    }

    /**
     * Signs this device in. With [recoveryAuthorityKey] the proof is made with the recovery key's authority
     * key and sent with `recovery=1`, which a server accepts from a device that holds the recovery key.
     */
    suspend fun signIn(serverAddress: String, keys: AccountKeys, recoveryAuthorityKey: ByteArray? = null) {
        val generation = boundGeneration()
        val name = SyncCrypto.deviceLabel(deviceName())
        singleFlight(keys.accountHeader) {
            signInReplacing(
                serverAddress = serverAddress,
                keys = keys,
                name = name,
                accountGone = false,
                generation = generation,
                recoveryAuthorityKey = recoveryAuthorityKey,
            )
        }
    }

    suspend fun getRecord(
        serverAddress: String,
        keys: AccountKeys,
        collection: String,
        idHex: String,
    ): RemoteRecord {
        val response = account(
            method = "GET",
            serverAddress = serverAddress,
            path = "/v1/records/$collection/$idHex",
            keys = keys,
        )
        ensureOk(response.status, response.body)
        return decodeJson(RemoteRecord.serializer(), response.body)
    }

    suspend fun listRecords(
        serverAddress: String,
        keys: AccountKeys,
        after: String? = null,
        limit: Int = 100,
    ): RecordInventoryPage {
        val query = buildString {
            append("?limit=$limit")
            if (!after.isNullOrEmpty()) {
                append("&after=${URLEncoder.encode(after, Charsets.UTF_8.name())}")
            }
        }
        val response = account(
            method = "GET",
            serverAddress = serverAddress,
            path = "/v1/records",
            keys = keys,
            query = query.removePrefix("?"),
        )
        ensureOk(response.status, response.body)
        return decodeJson(RecordInventoryPage.serializer(), response.body)
    }

    suspend fun putRecord(
        serverAddress: String,
        keys: AccountKeys,
        collection: String,
        idHex: String,
        writeSalt: ByteArray,
        ciphertext: ByteArray,
        basedOnPosition: Long?,
    ): Long {
        val headers = mutableMapOf(
            "Yank-Salt" to SyncCrypto.base64UrlEncode(writeSalt),
            "Content-Type" to "application/octet-stream",
        )
        if (basedOnPosition == null || basedOnPosition <= 0L) {
            headers["If-None-Match"] = "*"
        } else {
            headers["If-Match"] = "\"$basedOnPosition\""
        }
        val response = account(
            method = "PUT",
            serverAddress = serverAddress,
            path = "/v1/records/$collection/$idHex",
            keys = keys,
            extraHeaders = headers,
            body = ciphertext,
        )
        ensureOk(response.status, response.body)
        return decodeJson(PutRecordResponse.serializer(), response.body).position
    }

    suspend fun getChanges(
        serverAddress: String,
        keys: AccountKeys,
        after: Long,
        limit: Int = 100,
        waitSeconds: Int = 0,
    ): ChangePage {
        val response = account(
            method = "GET",
            serverAddress = serverAddress,
            path = "/v1/changes",
            keys = keys,
            query = "after=$after&limit=$limit&wait=$waitSeconds",
            readTimeoutMs = (waitSeconds + 15) * 1000,
        )
        ensureOk(response.status, response.body)
        return decodeJson(ChangePage.serializer(), response.body)
    }

    suspend fun uploadFile(
        serverAddress: String,
        keys: AccountKeys,
        fileIdHex: String,
        sourceFile: File,
    ) = withAccountAttempt(serverAddress, "PUT", "/v1/files/$fileIdHex", keys) { headers, _ ->
        withContext(Dispatchers.IO) {
            val body = OutgoingBody(sourceFile.length()) { output ->
                FileInputStream(sourceFile).use { input -> input.copyTo(output, STREAM_BUFFER_SIZE) }
            }
            exchange(
                method = "PUT",
                url = "$serverAddress/v1/files/$fileIdHex",
                headers = headers + ("Content-Type" to "application/octet-stream"),
                readTimeoutMs = FILE_TRANSFER_TIMEOUT_MS,
                body = body,
            ) { response ->
                val errorBody = response.body?.let { readBounded(it, MAX_ERROR_BODY_BYTES) } ?: ByteArray(0)
                if (isHtmlContentType(response.header("Content-Type")) || bodyLooksLikeHtml(errorBody)) {
                    throw IOException(UNREACHABLE)
                }
                if (response.status != 200 && response.status != 201) throw parseError(response.status, errorBody)
            }
        }
    }

    suspend fun uploadFileResumable(
        serverAddress: String,
        keys: AccountKeys,
        fileIdHex: String,
        sourceFile: File,
    ) {
        val length = sourceFile.length()
        var restarts = 0
        while (true) {
            try {
                var state = startUpload(serverAddress, keys, fileIdHex, length)
                while (!state.done) {
                    state = sendUploadPart(serverAddress, keys, fileIdHex, sourceFile, length, state.offset)
                }
                return
            } catch (error: IOException) {
                val refused = error is SyncHttpException && error.statusCode < STATUS_SERVER_ERROR &&
                    error.statusCode != STATUS_REQUEST_TIMEOUT && error.statusCode != STATUS_TOO_MANY_REQUESTS
                restarts++
                if (refused || restarts > MAX_UPLOAD_RESTARTS) throw error
                Log.w(TAG, "Upload of $fileIdHex stopped, asking the server where to continue: ${error.message}")
                delay(UPLOAD_RETRY_DELAY_MS * restarts)
            }
        }
    }

    suspend fun abandonUpload(serverAddress: String, keys: AccountKeys, fileIdHex: String) {
        val response = account(
            method = "DELETE",
            serverAddress = serverAddress,
            path = "/v1/files/$fileIdHex/upload",
            keys = keys,
        )
        if (response.status != 204 && response.status != STATUS_NOT_FOUND) throw parseError(response.status, response.body)
    }

    private suspend fun startUpload(serverAddress: String, keys: AccountKeys, fileIdHex: String, length: Long): UploadState {
        val response = sendJson(
            serverAddress,
            keys,
            "POST",
            "/v1/files/$fileIdHex/upload",
            """{"length":$length}""".toByteArray(Charsets.UTF_8),
        )
        if (response.status == STATUS_PAYLOAD_TOO_LARGE && yankErrorCode(response.body) == FILE_TOO_LARGE_CODE) {
            throw SyncHttpException(statusCode = STATUS_PAYLOAD_TOO_LARGE, errorCode = SyncEngine.TOO_LARGE_CODE)
        }
        ensureOk(response.status, response.body)
        return decodeJson(UploadState.serializer(), response.body)
    }

    private suspend fun sendUploadPart(
        serverAddress: String,
        keys: AccountKeys,
        fileIdHex: String,
        sourceFile: File,
        length: Long,
        offset: Long,
    ): UploadState {
        val onBoundary = offset == 0L || (offset - 1L) % SEALED_CHUNK_BYTES == 0L
        if (!onBoundary || offset >= length) throw IOException("The server asked for an upload offset that is not a chunk boundary")
        val chunksStart = if (offset == 0L) 1L else offset
        val end = minOf(length, chunksStart + UPLOAD_PART_CHUNKS * SEALED_CHUNK_BYTES)
        val part = withContext(Dispatchers.IO) {
            ByteArray((end - offset).toInt()).also { bytes ->
                RandomAccessFile(sourceFile, "r").use { file ->
                    file.seek(offset)
                    file.readFully(bytes)
                }
            }
        }
        val response = account(
            method = "PATCH",
            serverAddress = serverAddress,
            path = "/v1/files/$fileIdHex/upload",
            keys = keys,
            extraHeaders = mapOf(
                "Content-Type" to "application/octet-stream",
                UPLOAD_OFFSET_HEADER to offset.toString(),
            ),
            body = part,
            readTimeoutMs = FILE_TRANSFER_TIMEOUT_MS,
        )
        if (response.status != STATUS_CONFLICT) ensureOk(response.status, response.body)
        val state = try {
            decodeJson(UploadState.serializer(), response.body)
        } catch (error: SerializationException) {
            throw parseError(response.status, response.body)
        }
        if (!state.done && state.offset <= offset) throw IOException("The server did not take the part of the upload")
        return state
    }

    /**
     * Downloads the sealed file to [destFile]. When [destFile] already holds the first part of the same file, only the rest is
     * asked for (a Range request), so a large download that broke off carries on where it stopped. The part is kept when the
     * connection fails and removed when the file is gone from the server or the data is too big.
     */
    suspend fun downloadFileTo(
        serverAddress: String,
        keys: AccountKeys,
        fileIdHex: String,
        destFile: File,
        maxBytes: Long,
    ) = withAccountAttempt(serverAddress, "GET", "/v1/files/$fileIdHex", keys) { firstHeaders, newProof ->
        withContext(Dispatchers.IO) {
            var headers = firstHeaders
            var restarted = false
            while (true) {
                val have = destFile.takeIf { it.isFile }?.length() ?: 0L
                val resumeFrom = have.takeIf { it in 1 until maxBytes } ?: 0L
                val requestHeaders = if (resumeFrom > 0L) headers + (RANGE_HEADER to "bytes=$resumeFrom-") else headers
                val downloaded = exchange(
                    method = "GET",
                    url = "$serverAddress/v1/files/$fileIdHex",
                    headers = requestHeaders,
                    readTimeoutMs = FILE_TRANSFER_TIMEOUT_MS,
                ) { response ->
                    val status = response.status
                    if (status == STATUS_RANGE_NOT_SATISFIABLE && resumeFrom > 0L && !restarted) {
                        destFile.delete()
                        return@exchange false
                    }
                    if (status != 200 && status != STATUS_PARTIAL_CONTENT) {
                        val errorBody = response.body?.takeIf { status >= 400 }
                            ?.let { readBounded(it, MAX_ERROR_BODY_BYTES) } ?: ByteArray(0)
                        if (status == STATUS_NOT_FOUND && yankErrorCode(errorBody) != null) destFile.delete()
                        throw parseError(status, errorBody)
                    }
                    if (isHtmlContentType(response.header("Content-Type"))) throw IOException(UNREACHABLE)
                    val appending = status == STATUS_PARTIAL_CONTENT && resumeFrom > 0L &&
                        response.header(CONTENT_RANGE_HEADER)?.startsWith("bytes $resumeFrom-") == true
                    val already = if (appending) resumeFrom else 0L
                    val declaredLength = response.header("Content-Length")?.toLongOrNull() ?: -1L
                    if (declaredLength >= 0L && already + declaredLength > maxBytes) {
                        destFile.delete()
                        throw SyncHttpException(statusCode = 413, errorCode = "too-large")
                    }
                    var total = already
                    val input = response.body ?: throw IOException(UNREACHABLE)
                    FileOutputStream(destFile, appending).use { output ->
                        val buffer = ByteArray(STREAM_BUFFER_SIZE)
                        while (true) {
                            val read = input.read(buffer)
                            if (read <= 0) break
                            total += read
                            if (total > maxBytes) {
                                destFile.delete()
                                throw SyncHttpException(statusCode = 413, errorCode = "too-large")
                            }
                            output.write(buffer, 0, read)
                        }
                        output.fd.sync()
                    }
                    true
                }
                if (downloaded) return@withContext
                restarted = true
                headers = newProof()
            }
        }
    }

    suspend fun deleteFile(serverAddress: String, keys: AccountKeys, fileIdHex: String) {
        val response = account(
            method = "DELETE",
            serverAddress = serverAddress,
            path = "/v1/files/$fileIdHex",
            keys = keys,
        )
        if (response.status != 204 && response.status != 404) throw parseError(response.status, response.body)
    }

    suspend fun putInboxKey(serverAddress: String, keys: AccountKeys, record: ByteArray) {
        val payload = """{"record":"${SyncCrypto.base64UrlEncode(record)}"}""".toByteArray(Charsets.UTF_8)
        val response = account(
            method = "PUT",
            serverAddress = serverAddress,
            path = "/v1/inbox/key",
            keys = keys,
            extraHeaders = mapOf("Content-Type" to "application/json"),
            body = payload,
        )
        if (response.status !in 200..204) throw parseError(response.status, response.body)
    }

    suspend fun getInboxItems(serverAddress: String, keys: AccountKeys, after: String? = null): InboxPage {
        val query = buildString {
            append("?limit=100")
            if (!after.isNullOrEmpty()) append("&after=$after")
        }
        val response = account(
            method = "GET",
            serverAddress = serverAddress,
            path = "/v1/inbox",
            keys = keys,
            query = query.removePrefix("?"),
        )
        ensureOk(response.status, response.body)
        return decodeJson(InboxPage.serializer(), response.body)
    }

    suspend fun deleteInboxItem(serverAddress: String, keys: AccountKeys, itemIdHex: String) {
        val response = account(
            method = "DELETE",
            serverAddress = serverAddress,
            path = "/v1/inbox/$itemIdHex",
            keys = keys,
        )
        if (response.status != 204 && response.status != 404) throw parseError(response.status, response.body)
    }

    suspend fun listDevices(serverAddress: String, keys: AccountKeys): ServerDeviceList {
        val response = account(
            method = "GET",
            serverAddress = serverAddress,
            path = "/v1/devices",
            keys = keys,
        )
        ensureOk(response.status, response.body)
        return decodeJson(ServerDeviceList.serializer(), response.body)
    }

    /**
     * Admits the DPoP key of a device that is about to join, with the wrap key and mac that let a later key
     * change reach it. Do this before the device signs in.
     */
    suspend fun approveDevice(
        serverAddress: String,
        keys: AccountKeys,
        thumbprint: ByteArray,
        name: String,
        kind: String,
        requestHash: ByteArray?,
        wrapKey: ByteArray,
        mac: ByteArray,
    ) {
        val payload = json.encodeToString(
            ApproveDeviceBody.serializer(),
            ApproveDeviceBody(
                thumbprint = SyncCrypto.base64UrlEncode(thumbprint),
                name = name,
                kind = kind,
                requestHash = requestHash?.let(SyncCrypto::base64UrlEncode),
                wrapKey = SyncCrypto.base64UrlEncode(wrapKey),
                mac = SyncCrypto.base64UrlEncode(mac),
            ),
        ).toByteArray(Charsets.UTF_8)
        expectNoContent(sendJson(serverAddress, keys, "POST", "/v1/devices/approve", payload))
    }

    /** Records this device's own wrap key and the mac an approving device made for it. */
    suspend fun setWrapKey(serverAddress: String, keys: AccountKeys, wrapKey: ByteArray, mac: ByteArray, ref: ByteArray) {
        val payload = json.encodeToString(
            WrapKeyBody.serializer(),
            WrapKeyBody(
                wrapKey = SyncCrypto.base64UrlEncode(wrapKey),
                mac = SyncCrypto.base64UrlEncode(mac),
                ref = SyncCrypto.base64UrlEncode(ref),
            ),
        ).toByteArray(Charsets.UTF_8)
        expectNoContent(sendJson(serverAddress, keys, "POST", "/v1/devices/wrap-key", payload))
    }

    /** The wrap of the newest account key addressed to this device, or null when none waits. */
    suspend fun fetchWrap(serverAddress: String, keys: AccountKeys): ServerSelfWrap? {
        val response = account(method = "GET", serverAddress = serverAddress, path = "/v1/devices/self/wrap", keys = keys)
        if (response.status == 404) return null
        ensureOk(response.status, response.body)
        return decodeJson(ServerSelfWrap.serializer(), response.body)
    }

    suspend fun acknowledgeWrap(serverAddress: String, keys: AccountKeys) {
        val response = account(method = "DELETE", serverAddress = serverAddress, path = "/v1/devices/self/wrap", keys = keys)
        if (response.status != 204 && response.status != 404) throw parseError(response.status, response.body)
    }

    /** Changes the account to its next key epoch in one step. */
    suspend fun rotateAccount(serverAddress: String, keys: AccountKeys, rotation: ServerRotation) {
        val payload = json.encodeToString(ServerRotation.serializer(), rotation).toByteArray(Charsets.UTF_8)
        expectNoContent(sendJson(serverAddress, keys, "POST", "/v1/account/rotate", payload))
    }

    /** Stores the first recovery data of an account that has none. The server answers 409 when it has some. */
    suspend fun createRecovery(serverAddress: String, keys: AccountKeys, recovery: ServerRecovery) {
        val payload = json.encodeToString(ServerRecovery.serializer(), recovery).toByteArray(Charsets.UTF_8)
        expectNoContent(sendJson(serverAddress, keys, "POST", "/v1/recovery", payload))
    }

    /** Like [createRecovery], but an account that has recovery data already is left as it is. */
    suspend fun setRecovery(serverAddress: String, keys: AccountKeys, recovery: ServerRecovery) {
        try {
            createRecovery(serverAddress, keys, recovery)
        } catch (error: SyncHttpException) {
            if (error.statusCode != STATUS_CONFLICT) throw error
        }
    }

    /**
     * Swaps the recovery data of an account that has some, for a blob that seals the chain of [epoch]. The server answers
     * 404 when there is none to replace and 409 `epoch-mismatch` when the account is at another epoch.
     */
    suspend fun replaceRecovery(serverAddress: String, keys: AccountKeys, recovery: ServerRecovery, epoch: Int) {
        val replacement = ServerRecoveryReplacement(recovery.handle, recovery.key, recovery.sealKey, recovery.mac, recovery.blob, epoch)
        val payload = json.encodeToString(ServerRecoveryReplacement.serializer(), replacement).toByteArray(Charsets.UTF_8)
        expectNoContent(sendJson(serverAddress, keys, "POST", "/v1/recovery/replace", payload))
    }

    /** The recovery blob filed under a recovery handle, or null for an unknown handle. Needs no sign-in. */
    suspend fun fetchRecoveryBlob(serverAddress: String, handle: ByteArray): ServerRecoveryBlob? {
        val payload = json.encodeToString(
            RecoveryHandleBody.serializer(),
            RecoveryHandleBody(SyncCrypto.base64UrlEncode(handle)),
        ).toByteArray(Charsets.UTF_8)
        val response = execute(
            method = "POST",
            url = "$serverAddress/v1/recovery/fetch",
            headers = mapOf("Content-Type" to "application/json"),
            body = payload,
        )
        if (response.status == 404) return null
        ensureOk(response.status, response.body)
        return decodeJson(ServerRecoveryBlob.serializer(), response.body)
    }

    private suspend fun sendJson(serverAddress: String, keys: AccountKeys, method: String, path: String, payload: ByteArray): RawHttp =
        account(
            method = method,
            serverAddress = serverAddress,
            path = path,
            keys = keys,
            extraHeaders = mapOf("Content-Type" to "application/json"),
            body = payload,
        )

    private fun expectNoContent(response: RawHttp) {
        if (response.status != 204) throw parseError(response.status, response.body)
    }

    /** The thumbprint of the key this phone signs in with on [serverAddress]. */
    suspend fun deviceKeyThumbprint(serverAddress: String): ByteArray = withContext(Dispatchers.IO) {
        val (x, y) = deviceKeys.coordinates(serverAddress)
        SyncCrypto.jwkThumbprint(x, y)
    }

    suspend fun listInboxTokens(serverAddress: String, keys: AccountKeys): List<InboxTokenInfo> {
        val response = account(
            method = "GET",
            serverAddress = serverAddress,
            path = "/v1/inbox/tokens",
            keys = keys,
        )
        ensureOk(response.status, response.body)
        return decodeJson(InboxTokenListResponse.serializer(), response.body).tokens
    }

    suspend fun createInboxToken(
        serverAddress: String,
        keys: AccountKeys,
        name: String,
        kind: String,
    ): CreatedInboxTokenResponse {
        val escapedName = escapeJsonString(name)
        val payload = """{"name":$escapedName,"kind":"$kind"}""".toByteArray(Charsets.UTF_8)
        val response = account(
            method = "POST",
            serverAddress = serverAddress,
            path = "/v1/inbox/tokens",
            keys = keys,
            extraHeaders = mapOf("Content-Type" to "application/json"),
            body = payload,
        )
        if (response.status != 200 && response.status != 201) throw parseError(response.status, response.body)
        return decodeJson(CreatedInboxTokenResponse.serializer(), response.body)
    }

    suspend fun deleteInboxToken(serverAddress: String, keys: AccountKeys, tokenIdHex: String) {
        val response = account(
            method = "DELETE",
            serverAddress = serverAddress,
            path = "/v1/inbox/tokens/$tokenIdHex",
            keys = keys,
        )
        if (response.status != 204 && response.status != 404) throw parseError(response.status, response.body)
    }

    suspend fun postPairingRequest(serverAddress: String, pairingIdHex: String, message: ByteArray) {
        val payload = """{"id":"$pairingIdHex","message":"${SyncCrypto.base64UrlEncode(message)}"}"""
            .toByteArray(Charsets.UTF_8)
        val response = execute(
            method = "POST",
            url = "$serverAddress/v1/pairing/request",
            headers = mapOf("Content-Type" to "application/json"),
            body = payload,
        )
        if (response.status !in 200..204) throw parseError(response.status, response.body)
    }

    suspend fun postPairingResponse(serverAddress: String, pairingIdHex: String, message: ByteArray) {
        val payload = """{"id":"$pairingIdHex","message":"${SyncCrypto.base64UrlEncode(message)}"}"""
            .toByteArray(Charsets.UTF_8)
        val response = execute(
            method = "POST",
            url = "$serverAddress/v1/pairing/response",
            headers = mapOf("Content-Type" to "application/json"),
            body = payload,
        )
        if (response.status !in 200..204) throw parseError(response.status, response.body)
    }

    suspend fun fetchPairingMessages(serverAddress: String, pairingIdHex: String, kind: String): List<ByteArray> {
        val payload = """{"id":"$pairingIdHex","kind":"$kind"}""".toByteArray(Charsets.UTF_8)
        val response = execute(
            method = "POST",
            url = "$serverAddress/v1/pairing/fetch",
            headers = mapOf("Content-Type" to "application/json"),
            body = payload,
        )
        ensureOk(response.status, response.body)
        val parsed = decodeJson(PairingFetchResponse.serializer(), response.body)
        return parsed.messages.map { SyncCrypto.base64UrlDecode(it) }
    }

    suspend fun createShare(
        serverAddress: String,
        keys: AccountKeys,
        idHex: String,
        ciphertext: ByteArray,
        expiresAtSeconds: Long,
        oneView: Boolean,
    ) {
        val payload =
            """{"id":"$idHex","ciphertext":"${SyncCrypto.base64UrlEncode(ciphertext)}","expiresAt":$expiresAtSeconds,"oneView":$oneView}"""
                .toByteArray(Charsets.UTF_8)
        val response = account(
            method = "POST",
            serverAddress = serverAddress,
            path = "/v1/shares",
            keys = keys,
            extraHeaders = mapOf("Content-Type" to "application/json"),
            body = payload,
        )
        if (response.status != 200 && response.status != 201) throw parseError(response.status, response.body)
    }

    suspend fun deleteShare(
        serverAddress: String,
        keys: AccountKeys,
        idHex: String,
    ) {
        val response = account(
            method = "DELETE",
            serverAddress = serverAddress,
            path = "/v1/shares/$idHex",
            keys = keys,
        )
        if (response.status != 204 && response.status != 404) throw parseError(response.status, response.body)
    }

    suspend fun revokeOwnGrant(serverAddress: String, keys: AccountKeys) {
        try {
            withTimeout(REVOKE_TIMEOUT_MS.toLong()) {
                revokeOwnGrantWithin(serverAddress, keys)
            }
        } catch (timeout: TimeoutCancellationException) {
            Log.w(TAG, "Grant revocation timed out")
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(TAG, "Could not revoke this device's grant: ${error.message}")
        }
    }

    private suspend fun revokeOwnGrantWithin(serverAddress: String, keys: AccountKeys) {
        val grant = loadGrantForUse(serverAddress, keys) ?: return
        val current = if (accessTokenUsable(grant, rejected = null, now = nowSeconds())) {
            grant
        } else {
            try {
                refresh(
                    serverAddress,
                    keys,
                    grant,
                    boundGeneration(),
                    readTimeoutMs = REVOKE_TIMEOUT_MS,
                    connectTimeoutMs = REVOKE_TIMEOUT_MS,
                )
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "Could not refresh the grant before revocation: ${error.message}")
                return
            }
        }
        val response = sendAccount(
            method = "DELETE",
            serverAddress = serverAddress,
            path = "/v1/grants/${current.grantId}",
            query = null,
            token = current.accessToken,
            extraHeaders = emptyMap(),
            body = null,
            readTimeoutMs = REVOKE_TIMEOUT_MS,
            connectTimeoutMs = REVOKE_TIMEOUT_MS,
        )
        if (response.status != 204 && response.status != 404) {
            Log.w(TAG, "Grant revocation was not accepted (${response.status})")
        }
    }

    private class RawHttp(
        val status: Int,
        val body: ByteArray,
        val dpopNonce: String?,
        val retryAfter: String?,
    )

    private suspend fun account(
        method: String,
        serverAddress: String,
        path: String,
        keys: AccountKeys,
        query: String? = null,
        extraHeaders: Map<String, String> = emptyMap(),
        body: ByteArray? = null,
        readTimeoutMs: Int = DEFAULT_READ_TIMEOUT_MS,
    ): RawHttp {
        requirePath(path)
        val token = tokenFor(serverAddress, keys, rejected = null)
        var response = sendAccount(method, serverAddress, path, query, token, extraHeaders, body, readTimeoutMs)
        if (response.status == 401 && !isGatewayResponse(response.status, response.body)) {
            val code = yankErrorCode(response.body)
            if (code != null && code != "oidc-required" && code != "invalid_dpop_proof") {
                val next = tokenFor(serverAddress, keys, rejected = token)
                if (next != token) {
                    response = sendAccount(method, serverAddress, path, query, next, extraHeaders, body, readTimeoutMs)
                }
            }
        }
        return response
    }

    private suspend fun <T> withAccountAttempt(
        serverAddress: String,
        method: String,
        path: String,
        keys: AccountKeys,
        block: suspend (headers: Map<String, String>, newProof: suspend () -> Map<String, String>) -> T,
    ): T {
        requirePath(path)
        val token = tokenFor(serverAddress, keys, rejected = null)
        try {
            return block(proofHeaders(serverAddress, method, path, token)) { proofHeaders(serverAddress, method, path, token) }
        } catch (error: SyncHttpException) {
            if (error.statusCode != 401 || error.errorCode == "oidc-required" || error.errorCode == "invalid_dpop_proof") {
                throw error
            }
            val next = tokenFor(serverAddress, keys, rejected = token)
            if (next == token) throw error
            return block(proofHeaders(serverAddress, method, path, next)) { proofHeaders(serverAddress, method, path, next) }
        }
    }

    private suspend fun sendAccount(
        method: String,
        serverAddress: String,
        path: String,
        query: String?,
        token: String,
        extraHeaders: Map<String, String>,
        body: ByteArray?,
        readTimeoutMs: Int,
        connectTimeoutMs: Int = DEFAULT_CONNECT_TIMEOUT_MS,
    ): RawHttp {
        val headers = extraHeaders + proofHeaders(serverAddress, method, path, token)
        return execute(
            method,
            url(serverAddress, path, query),
            headers,
            body,
            readTimeoutMs,
            connectTimeoutMs = connectTimeoutMs,
        )
    }

    private suspend fun proofHeaders(
        serverAddress: String,
        method: String,
        path: String,
        token: String,
    ): Map<String, String> = mapOf(
        "Authorization" to "DPoP $token",
        "DPoP" to dpop(serverAddress, method, path, token, nonce = null),
    )

    private suspend fun boundGeneration(): Long =
        coroutineContext[AccountGenerationElement]?.generation ?: vault.generation()

    private suspend fun tokenFor(serverAddress: String, keys: AccountKeys, rejected: String?): String {
        val generation = boundGeneration()
        val now = nowSeconds()
        val grant = loadGrantForUse(serverAddress, keys)
        if (grant != null && grant.accessToken != rejected && accessTokenUsable(grant, rejected, now)) {
            return grant.accessToken
        }
        val renewed = singleFlight(keys.accountHeader) {
            val current = loadGrantForUse(serverAddress, keys)
            val again = nowSeconds()
            if (current != null && current.accessToken != rejected && accessTokenUsable(current, rejected, again)) {
                current
            } else {
                renew(serverAddress, keys, current, generation)
            }
        }
        return renewed.accessToken
    }

    private suspend fun renew(
        serverAddress: String,
        keys: AccountKeys,
        grant: StoredGrant?,
        generation: Long,
    ): StoredGrant {
        if (grant != null && usable(grant, keys.accountHeader, serverAddress)) {
            try {
                return refresh(serverAddress, keys, grant, generation)
            } catch (error: SyncHttpException) {
                if (!isInvalidGrant(error)) throw error
                withContext(Dispatchers.IO) { vault.deleteGrant(keys.accountHeader) }
            }
        }
        val name = grant?.deviceName?.takeIf { it.isNotEmpty() } ?: deviceName()
        return signInReplacing(serverAddress, keys, name, accountGone = true, generation = generation)
    }

    private suspend fun refresh(
        serverAddress: String,
        keys: AccountKeys,
        grant: StoredGrant,
        generation: Long,
        readTimeoutMs: Int = DEFAULT_READ_TIMEOUT_MS,
        connectTimeoutMs: Int = DEFAULT_CONNECT_TIMEOUT_MS,
    ): StoredGrant {
        val response = executeNonce(
            method = "POST",
            serverAddress = serverAddress,
            path = "/v1/oauth/token",
            token = null,
            extraHeaders = mapOf("Content-Type" to FORM_CONTENT_TYPE),
            body = formBody(
                "grant_type" to "refresh_token",
                "refresh_token" to grant.refreshToken,
            ),
            readTimeoutMs = readTimeoutMs,
            connectTimeoutMs = connectTimeoutMs,
        )
        if (response.status != 200) throw parseError(response.status, response.body)
        return storeIssued(
            response.body,
            keys.accountHeader,
            grant.deviceName,
            existingRefresh = grant.refreshToken,
            serverAddress = serverAddress,
            generation = generation,
        )
    }

    private suspend fun signInReplacing(
        serverAddress: String,
        keys: AccountKeys,
        name: String,
        accountGone: Boolean,
        generation: Long,
        recoveryAuthorityKey: ByteArray? = null,
    ): StoredGrant {
        val label = SyncCrypto.deviceLabel(name)
        try {
            return signInOnce(serverAddress, keys, label, generation, recoveryAuthorityKey)
        } catch (error: SyncHttpException) {
            if (!isInvalidGrant(error)) throw error
        }
        try {
            return signInOnce(serverAddress, keys, label, generation, recoveryAuthorityKey)
        } catch (error: SyncHttpException) {
            if (isInvalidGrant(error) && accountGone) {
                throw SyncHttpException(statusCode = 400, errorCode = "invalid_grant", accountGone = true)
            }
            throw error
        }
    }

    private suspend fun signInOnce(
        serverAddress: String,
        keys: AccountKeys,
        name: String,
        generation: Long,
        recoveryAuthorityKey: ByteArray? = null,
    ): StoredGrant {
        if (serverAddress.any { it.code > 0x7f }) throw SyncCryptoException("Server address must be ASCII")
        val challenge = executeNonce(
            method = "POST",
            serverAddress = serverAddress,
            path = "/v1/oauth/challenge",
            token = null,
            extraHeaders = mapOf("Content-Type" to FORM_CONTENT_TYPE),
            body = formBody("account" to keys.accountHeader),
        )
        if (challenge.status != 200) throw parseError(challenge.status, challenge.body)
        val parsed = try {
            decodeJson(OauthChallengeBody.serializer(), challenge.body)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: IOException) {
            throw error
        } catch (error: Exception) {
            throw SyncHttpException(challenge.status, "bad-response")
        }
        val challengeId = decodeFixed(parsed.challengeId, SyncCrypto.ID_LENGTH)
            ?: throw SyncHttpException(challenge.status, "bad-response")
        val serverKey = decodeFixed(parsed.serverKey, SyncCrypto.KEY_LENGTH)
            ?: throw SyncHttpException(challenge.status, "bad-response")
        val proof = withContext(Dispatchers.IO) {
            val (x, y) = deviceKeys.coordinates(serverAddress)
            SyncCrypto.authorityProof(
                authorityKey = recoveryAuthorityKey ?: keys.authorityKey,
                serverPublicKey = serverKey,
                accountId = keys.accountId,
                challengeId = challengeId,
                thumbprint = SyncCrypto.jwkThumbprint(x, y),
                serverAddress = serverAddress.toByteArray(Charsets.US_ASCII),
            )
        }
        val token = executeNonce(
            method = "POST",
            serverAddress = serverAddress,
            path = "/v1/oauth/token",
            token = null,
            extraHeaders = mapOf("Content-Type" to FORM_CONTENT_TYPE),
            body = formBody(
                "grant_type" to AUTHORITY_GRANT,
                "challenge_id" to parsed.challengeId,
                "proof" to SyncCrypto.base64UrlEncode(proof),
                "name" to name,
                "kind" to "app",
                *(if (recoveryAuthorityKey != null) arrayOf("recovery" to "1") else emptyArray()),
            ),
        )
        if (token.status != 200) throw parseError(token.status, token.body)
        return storeIssued(
            token.body,
            keys.accountHeader,
            name,
            existingRefresh = null,
            serverAddress = serverAddress,
            generation = generation,
        )
    }

    private suspend fun executeNonce(
        method: String,
        serverAddress: String,
        path: String,
        token: String?,
        extraHeaders: Map<String, String>,
        body: ByteArray?,
        readTimeoutMs: Int = DEFAULT_READ_TIMEOUT_MS,
        connectTimeoutMs: Int = DEFAULT_CONNECT_TIMEOUT_MS,
    ): RawHttp {
        val first = exchangeNonce(
            method, serverAddress, path, token, extraHeaders, body, readTimeoutMs, connectTimeoutMs,
        )
        if (first.status != 429) return first
        val wait = retryAfterMillis(first.retryAfter) ?: return first
        delay(wait)
        return exchangeNonce(
            method, serverAddress, path, token, extraHeaders, body, readTimeoutMs, connectTimeoutMs,
        )
    }

    private suspend fun exchangeNonce(
        method: String,
        serverAddress: String,
        path: String,
        token: String?,
        extraHeaders: Map<String, String>,
        body: ByteArray?,
        readTimeoutMs: Int = DEFAULT_READ_TIMEOUT_MS,
        connectTimeoutMs: Int = DEFAULT_CONNECT_TIMEOUT_MS,
    ): RawHttp {
        val first = postNonceOnce(
            method, serverAddress, path, token, extraHeaders, body, readTimeoutMs, connectTimeoutMs,
        )
        if (!isUseNonce(first)) return first
        return postNonceOnce(
            method, serverAddress, path, token, extraHeaders, body, readTimeoutMs, connectTimeoutMs,
        )
    }

    private suspend fun postNonceOnce(
        method: String,
        serverAddress: String,
        path: String,
        token: String?,
        extraHeaders: Map<String, String>,
        body: ByteArray?,
        readTimeoutMs: Int = DEFAULT_READ_TIMEOUT_MS,
        connectTimeoutMs: Int = DEFAULT_CONNECT_TIMEOUT_MS,
    ): RawHttp {
        requirePath(path)
        val proof = dpop(serverAddress, method, path, token, currentNonce(serverAddress))
        val headers = extraHeaders + buildMap {
            put("DPoP", proof)
            if (token != null) put("Authorization", "DPoP $token")
        }
        val response = execute(
            method,
            url(serverAddress, path, null),
            headers,
            body,
            readTimeoutMs,
            connectTimeoutMs = connectTimeoutMs,
        )
        rememberNonce(serverAddress, response.dpopNonce)
        return response
    }

    private suspend fun dpop(
        serverAddress: String,
        method: String,
        path: String,
        token: String?,
        nonce: String?,
    ): String = withContext(Dispatchers.IO) {
        val (x, y) = deviceKeys.coordinates(serverAddress)
        SyncCrypto.dpopProof(
            x = x,
            y = y,
            method = method,
            htu = serverAddress + path,
            iat = nowSeconds(),
            accessToken = token,
            nonce = nonce,
            sign = { message -> deviceKeys.sign(serverAddress, message) },
        )
    }

    private suspend fun singleFlight(accountIdHex: String, block: suspend () -> StoredGrant): StoredGrant {
        val (flight, owner) = flightLock.withLock {
            val existing = flights[accountIdHex]
            if (existing != null) {
                existing to false
            } else {
                val created = CompletableDeferred<StoredGrant>()
                flights[accountIdHex] = created
                created to true
            }
        }
        if (owner) {
            authorizationScope.launch {
                try {
                    flight.complete(block())
                } catch (error: Throwable) {
                    flight.completeExceptionally(error)
                    if (error is CancellationException) throw error
                } finally {
                    flightLock.withLock {
                        if (flights[accountIdHex] === flight) flights.remove(accountIdHex)
                    }
                }
            }
        }
        return flight.await()
    }

    private suspend fun storeIssued(
        body: ByteArray,
        accountIdHex: String,
        name: String,
        existingRefresh: String?,
        serverAddress: String,
        generation: Long,
    ): StoredGrant {
        val parsed = try {
            decodeJson(OauthTokenBody.serializer(), body)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: IOException) {
            throw error
        } catch (error: Exception) {
            throw SyncHttpException(200, "bad-response")
        }
        if (parsed.tokenType != "DPoP" || parsed.expiresIn !in 1..MAX_EXPIRES_IN_SECONDS) {
            throw SyncHttpException(200, "bad-response")
        }
        if (!isRawToken(parsed.accessToken) || !isHexId(parsed.grantId) || !isHexId(accountIdHex)) {
            throw SyncHttpException(200, "bad-response")
        }
        val refresh = parsed.refreshToken ?: existingRefresh
        if (refresh == null || !isRawToken(refresh)) throw SyncHttpException(200, "bad-response")
        val grant = StoredGrant(
            accountIdHex = accountIdHex,
            accessToken = parsed.accessToken,
            expiresAtEpochSeconds = nowSeconds() + parsed.expiresIn.toLong(),
            refreshToken = refresh,
            grantId = parsed.grantId,
            deviceName = SyncCrypto.deviceLabel(name),
            serverAddress = serverAddress,
            keyThumbprintHex = deviceThumbprintHex(serverAddress),
        )
        withContext(Dispatchers.IO) { vault.saveGrant(grant, generation) }
        return grant
    }

    private suspend fun loadGrantForUse(serverAddress: String, keys: AccountKeys): StoredGrant? {
        val stored = withContext(Dispatchers.IO) { vault.loadGrant(keys.accountHeader) } ?: return null
        if (!grantShapeUsable(stored, keys.accountHeader)) return null
        if (stored.serverAddress != serverAddress || stored.keyThumbprintHex != deviceThumbprintHex(serverAddress)) {
            withContext(Dispatchers.IO) { vault.deleteGrant(keys.accountHeader) }
            return null
        }
        return stored
    }

    private fun accessTokenUsable(grant: StoredGrant, rejected: String?, now: Long): Boolean {
        val fresh = grant.expiresAtEpochSeconds > now + REFRESH_WINDOW_SECONDS
        val replaced = rejected != null && grant.expiresAtEpochSeconds > now
        return fresh || replaced
    }

    private suspend fun usable(grant: StoredGrant, accountIdHex: String, serverAddress: String): Boolean {
        return grantShapeUsable(grant, accountIdHex) &&
            grant.serverAddress == serverAddress &&
            grant.keyThumbprintHex == deviceThumbprintHex(serverAddress)
    }

    private fun grantShapeUsable(grant: StoredGrant, accountIdHex: String): Boolean {
        return grant.accountIdHex == accountIdHex &&
            isHexId(grant.accountIdHex) &&
            isHexId(grant.grantId) &&
            isRawToken(grant.accessToken) &&
            isRawToken(grant.refreshToken) &&
            grant.deviceName.isNotEmpty() &&
            isThumbprintHex(grant.keyThumbprintHex)
    }

    private suspend fun deviceThumbprintHex(serverAddress: String): String = withContext(Dispatchers.IO) {
        val (x, y) = deviceKeys.coordinates(serverAddress)
        SyncCrypto.hexEncode(SyncCrypto.jwkThumbprint(x, y))
    }

    private fun isThumbprintHex(text: String): Boolean {
        return text.length == THUMBPRINT_HEX_LENGTH && text.all { it in '0'..'9' || it in 'a'..'f' }
    }

    private fun formBody(vararg fields: Pair<String, String>): ByteArray {
        val encoded = StringBuilder()
        for ((index, field) in fields.withIndex()) {
            if (index > 0) encoded.append('&')
            encoded.append(formEscape(field.first))
            encoded.append('=')
            encoded.append(formEscape(field.second))
        }
        return encoded.toString().toByteArray(Charsets.UTF_8)
    }

    private fun formEscape(value: String): String {
        val bytes = value.toByteArray(Charsets.UTF_8)
        val encoded = StringBuilder(bytes.size)
        for (byte in bytes) {
            val c = byte.toInt() and 0xff
            val unreserved = c in 'A'.code..'Z'.code ||
                c in 'a'.code..'z'.code ||
                c in '0'.code..'9'.code ||
                c == '-'.code || c == '.'.code || c == '_'.code || c == '~'.code
            if (unreserved) {
                encoded.append(c.toChar())
            } else {
                encoded.append('%')
                encoded.append(FORM_HEX[c ushr 4])
                encoded.append(FORM_HEX[c and 0x0f])
            }
        }
        return encoded.toString()
    }

    private fun isRawToken(text: String): Boolean = decodeFixed(text, SyncCrypto.KEY_LENGTH) != null

    private fun isCanonicalNonce(text: String): Boolean = decodeFixed(text, SyncCrypto.KEY_LENGTH) != null

    private fun isHexId(text: String): Boolean {
        return text.length == SyncCrypto.ID_LENGTH * 2 && text.all { it in '0'..'9' || it in 'a'..'f' }
    }

    private fun decodeFixed(text: String, size: Int): ByteArray? {
        if (size <= 0 || text.any { it == '=' || it == '+' || it == '/' || it <= ' ' || it.code > 0x7e }) return null
        val raw = try {
            SyncCrypto.base64UrlDecode(text)
        } catch (error: Exception) {
            return null
        }
        if (raw.size != size || SyncCrypto.base64UrlEncode(raw) != text) return null
        return raw
    }

    private fun responseError(body: ByteArray): String {
        return try {
            json.decodeFromString(ErrorBody.serializer(), String(body, Charsets.UTF_8)).error
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            ""
        }
    }

    private fun isInvalidGrant(error: SyncHttpException): Boolean {
        return error.statusCode == 400 && error.errorCode == "invalid_grant"
    }

    private fun isUseNonce(response: RawHttp): Boolean {
        return response.status == 400 && responseError(response.body) == "use_dpop_nonce"
    }

    private fun retryAfterMillis(header: String?): Long? {
        val seconds = header?.trim()?.toLongOrNull() ?: return null
        if (seconds < 0L) return null
        return minOf(seconds, MAX_RETRY_AFTER_SECONDS) * 1000L
    }

    private fun requirePath(path: String) {
        if (!path.startsWith("/") || path.contains('?') || path.contains('#')) {
            throw IllegalArgumentException("Invalid sync path")
        }
    }

    private fun url(serverAddress: String, path: String, query: String?): String {
        return if (query.isNullOrEmpty()) "$serverAddress$path" else "$serverAddress$path?$query"
    }

    private suspend fun currentNonce(serverAddress: String): String? = nonceLock.withLock { nonces[serverAddress] }

    private suspend fun rememberNonce(serverAddress: String, header: String?) {
        if (header == null || !isCanonicalNonce(header)) return
        nonceLock.withLock { nonces[serverAddress] = header }
    }

    private fun nowSeconds(): Long = System.currentTimeMillis() / 1000L

    private fun ensureOk(status: Int, body: ByteArray) {
        if (status !in 200..299) throw parseError(status, body)
    }

    private fun <T> decodeJson(deserializer: DeserializationStrategy<T>, body: ByteArray): T {
        if (bodyLooksLikeHtml(body)) throw IOException(UNREACHABLE)
        return json.decodeFromString(deserializer, String(body, Charsets.UTF_8))
    }

    private fun parseError(status: Int, body: ByteArray): IOException {
        if (isGatewayResponse(status, body)) return IOException(UNREACHABLE)
        val parsed = try {
            json.decodeFromString(ErrorBody.serializer(), String(body, Charsets.UTF_8))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(TAG, "Non-JSON error response (HTTP $status)")
            return SyncHttpException(statusCode = status, errorCode = "http-$status")
        }
        return SyncHttpException(
            statusCode = status,
            errorCode = parsed.error,
            conflictRecord = parsed.record,
        )
    }

    private fun isGatewayResponse(status: Int, body: ByteArray): Boolean {
        if (bodyLooksLikeHtml(body) || status in 300..399) return true
        if (status != 401 && status != 403) return false
        val code = yankErrorCode(body) ?: return true
        return code !in YANK_AUTH_ERRORS
    }

    private fun yankErrorCode(body: ByteArray): String? {
        if (body.isEmpty() || bodyLooksLikeHtml(body)) return null
        val obj = try {
            json.parseToJsonElement(String(body, Charsets.UTF_8)) as? JsonObject
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return null
        } ?: return null
        val primitive = obj["error"] as? JsonPrimitive ?: return null
        if (!primitive.isString) return null
        val code = primitive.content
        if (code.isEmpty()) return null
        return code
    }

    private fun isHtmlContentType(contentType: String?): Boolean {
        val mediaType = contentType?.substringBefore(';')?.trim()?.lowercase(Locale.ROOT) ?: return false
        return mediaType == "text/html" || mediaType == "application/xhtml+xml"
    }

    private fun bodyLooksLikeHtml(body: ByteArray): Boolean {
        var start = 0
        if (
            body.size >= 3 &&
            body[0] == 0xEF.toByte() &&
            body[1] == 0xBB.toByte() &&
            body[2] == 0xBF.toByte()
        ) {
            start = 3
        }
        while (start < body.size) {
            val b = body[start]
            if (b != ' '.code.toByte() && b != '\t'.code.toByte() && b != '\n'.code.toByte() && b != '\r'.code.toByte()) {
                break
            }
            start++
        }
        val end = minOf(body.size, start + HTML_SNIFF_BYTES)
        if (start >= end || body[start] != '<'.code.toByte()) return false
        val sample = String(body.copyOfRange(start, end), Charsets.ISO_8859_1).lowercase(Locale.ROOT)
        return sample.startsWith("<!doctype html") ||
            sample.startsWith("<html") ||
            sample.startsWith("<head") ||
            sample.startsWith("<body")
    }

    private class OutgoingBody(val size: Long, val write: (OutputStream) -> Unit)

    private class WireResponse(
        val status: Int,
        val header: (String) -> String?,
        val body: InputStream?,
    )

    private suspend fun <T> exchange(
        method: String,
        url: String,
        headers: Map<String, String>,
        readTimeoutMs: Int,
        connectTimeoutMs: Int = DEFAULT_CONNECT_TIMEOUT_MS,
        body: OutgoingBody? = null,
        consume: (WireResponse) -> T,
    ): T {
        val original = URI(url)
        val bridge = network.bridgeFor(original)
        val configuredHeaders = configuredHeaders(url, headers.keys)
        if (bridge != null) {
            val local = bridge.local.newBuilder()
                .encodedPath(original.rawPath)
                .encodedQuery(original.rawQuery)
                .build()
            val outgoing = body ?: when (method) {
                "POST", "PUT", "PATCH" -> OutgoingBody(0) {}
                else -> null
            }
            val requestBody = outgoing?.let {
                object : RequestBody() {
                    override fun contentType(): MediaType? = null
                    override fun contentLength(): Long = it.size
                    override fun isOneShot(): Boolean = true
                    override fun writeTo(sink: BufferedSink) = it.write(sink.outputStream())
                }
            }
            val request = Request.Builder().url(local).method(method, requestBody).apply {
                for (header in configuredHeaders) addHeader(header.name, header.value)
                for ((name, value) in headers) header(name, value)
                header("Yank-Local-Session", bridge.session)
            }.build()
            val client = bridge.client.newBuilder()
                .connectTimeout(connectTimeoutMs.toLong(), TimeUnit.MILLISECONDS)
                .readTimeout(readTimeoutMs.toLong(), TimeUnit.MILLISECONDS)
                .writeTimeout(readTimeoutMs.toLong(), TimeUnit.MILLISECONDS)
                .build()
            try {
                return client.newCall(request).execute().use { response ->
                    if (response.code == HttpURLConnection.HTTP_BAD_GATEWAY) bridge.failed.set(true)
                    consume(WireResponse(response.code, { response.header(it) }, response.body?.byteStream()))
                }
            } catch (error: IOException) {
                bridge.failed.set(true)
                throw error
            }
        }

        val connection = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = method
            instanceFollowRedirects = false
            connectTimeout = connectTimeoutMs
            readTimeout = readTimeoutMs
            useCaches = false
            for (header in configuredHeaders) addRequestProperty(header.name, header.value)
            for ((name, value) in headers) setRequestProperty(name, value)
            if (body != null) {
                doOutput = true
                setFixedLengthStreamingMode(body.size)
            }
        }
        try {
            if (body != null) connection.outputStream.use(body.write)
            val status = connection.responseCode
            val stream = if (status in 200..399) connection.inputStream else connection.errorStream
            return stream.use { consume(WireResponse(status, connection::getHeaderField, it)) }
        } finally {
            connection.disconnect()
        }
    }

    private fun configuredHeaders(url: String, protocolHeaders: Set<String>): List<SyncRequestHeader> {
        val stored = try {
            vault.loadRequestHeaders()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(TAG, "Could not read request headers")
            return emptyList()
        } ?: return emptyList()
        if (!requestMatchesServer(url, stored.first)) return emptyList()
        val taken = protocolHeaders.mapTo(HashSet()) { it.lowercase(Locale.ROOT) }
        return stored.second.asSequence()
            .filter { SyncRequestHeaders.canSend(it) && it.name.lowercase(Locale.ROOT) !in taken }
            .take(SyncRequestHeaders.MAX_COUNT)
            .toList()
    }

    private fun requestMatchesServer(requestUrl: String, serverAddress: String): Boolean {
        val request = originKey(requestUrl) ?: return false
        val server = originKey(serverAddress) ?: return false
        return request == server
    }

    private fun originKey(raw: String): String? {
        val uri = try {
            URI(raw)
        } catch (_: Exception) {
            return null
        }
        val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
        if (scheme != "https" && scheme != "http") return null
        val host = uri.host?.lowercase(Locale.ROOT) ?: return null
        if (host.isEmpty()) return null
        val port = when {
            uri.port != -1 -> uri.port
            scheme == "https" -> 443
            else -> 80
        }
        return "$scheme://$host:$port"
    }

    private suspend fun execute(
        method: String,
        url: String,
        headers: Map<String, String>,
        body: ByteArray?,
        readTimeoutMs: Int = DEFAULT_READ_TIMEOUT_MS,
        maxResponseBytes: Long = MAX_CONTROL_RESPONSE_BYTES,
        connectTimeoutMs: Int = DEFAULT_CONNECT_TIMEOUT_MS,
    ): RawHttp = withContext(Dispatchers.IO) {
        val outgoing = body?.let { OutgoingBody(it.size.toLong()) { output -> output.write(it) } }
        exchange(method, url, headers, readTimeoutMs, connectTimeoutMs, outgoing) { response ->
            val status = response.status
            val limit = if (status in 200..399) maxResponseBytes else MAX_ERROR_BODY_BYTES
            val responseBytes = response.body?.let { readBounded(it, limit) } ?: ByteArray(0)
            if (isHtmlContentType(response.header("Content-Type")) || bodyLooksLikeHtml(responseBytes)) {
                throw IOException(UNREACHABLE)
            }
            RawHttp(status, responseBytes, response.header("DPoP-Nonce"), response.header("Retry-After"))
        }
    }

    private fun readBounded(input: InputStream, maxBytes: Long): ByteArray {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(STREAM_BUFFER_SIZE)
        var total = 0L
        while (true) {
            val read = input.read(buffer)
            if (read <= 0) break
            total += read
            if (total > maxBytes) {
                throw SyncHttpException(statusCode = 413, errorCode = "response-too-large")
            }
            out.write(buffer, 0, read)
        }
        return out.toByteArray()
    }

    companion object {
        private const val TAG = "YankSyncHttp"
        private const val STATUS_CONFLICT = 409
        private const val STATUS_PAYLOAD_TOO_LARGE = 413
        private const val STATUS_SERVER_ERROR = 500
        private const val STATUS_REQUEST_TIMEOUT = 408
        private const val STATUS_TOO_MANY_REQUESTS = 429
        private const val UPLOAD_RETRY_DELAY_MS = 1_000L
        private const val FILE_TOO_LARGE_CODE = "file-too-large"
        private const val UPLOAD_OFFSET_HEADER = "Yank-Upload-Offset"
        private const val SEALED_CHUNK_BYTES = (SyncCrypto.FILE_CHUNK_SIZE + SyncCrypto.GCM_TAG_LENGTH).toLong()
        private const val UPLOAD_PART_CHUNKS = 3L
        private const val MAX_UPLOAD_RESTARTS = 5
        private const val DEFAULT_CONNECT_TIMEOUT_MS = 10_000
        private const val DEFAULT_READ_TIMEOUT_MS = 20_000
        private const val REVOKE_TIMEOUT_MS = 5_000
        private const val FILE_TRANSFER_TIMEOUT_MS = 60_000
        private const val STREAM_BUFFER_SIZE = 32 * 1024
        private const val RANGE_HEADER = "Range"
        private const val CONTENT_RANGE_HEADER = "Content-Range"
        private const val STATUS_PARTIAL_CONTENT = 206
        private const val STATUS_NOT_FOUND = 404
        private const val STATUS_RANGE_NOT_SATISFIABLE = 416
        private const val MAX_CONTROL_RESPONSE_BYTES = 16L * 1024L * 1024L
        private const val MAX_ERROR_BODY_BYTES = 2L * 1024L * 1024L
        private const val THUMBPRINT_HEX_LENGTH = SyncCrypto.KEY_LENGTH * 2
        private const val REFRESH_WINDOW_SECONDS = 30L
        private const val MAX_RETRY_AFTER_SECONDS = 60L
        private const val MAX_EXPIRES_IN_SECONDS = 86_400
        private const val FORM_CONTENT_TYPE = "application/x-www-form-urlencoded"
        private const val AUTHORITY_GRANT = "urn:yank:params:oauth:grant-type:authority"
        private const val FORM_HEX = "0123456789ABCDEF"
        private const val UNREACHABLE = "Can't reach the server"
        private const val HTML_SNIFF_BYTES = 128
        private val YANK_AUTH_ERRORS = setOf(
            "unauthorized",
            "invalid_dpop_proof",
            "oidc-required",
            "forbidden",
            DEVICE_NOT_APPROVED_CODE,
        )

        private fun escapeJsonString(text: String): String {
            val sb = StringBuilder(text.length + 2)
            sb.append('"')
            for (ch in text) {
                when (ch) {
                    '\\' -> sb.append("\\\\")
                    '"' -> sb.append("\\\"")
                    '\n' -> sb.append("\\n")
                    '\r' -> sb.append("\\r")
                    '\t' -> sb.append("\\t")
                    else -> sb.append(ch)
                }
            }
            sb.append('"')
            return sb.toString()
        }
    }
}
