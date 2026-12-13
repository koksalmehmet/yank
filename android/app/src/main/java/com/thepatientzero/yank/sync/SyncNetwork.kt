// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.content.Context
import android.util.Base64
import com.thepatientzero.yank.BuildConfig
import java.io.File
import java.io.IOException
import java.net.Proxy
import java.net.URI
import java.net.URISyntaxException
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import org.json.JSONException
import org.json.JSONObject
import yanknet.Connection
import yanknet.Yanknet

internal enum class SyncNetworkProvider(val id: String, val label: String) {
    Direct("direct", "Direct"),
    Tailscale("tailscale", "Tailscale"),
    NetBird("netbird", "NetBird"),
    Cloudflare("cloudflare", "Cloudflare")
}

/** The account and all of its proofs keep using the original server address. */
internal class SyncNetwork(context: Context) {
    private val stateRoot = File(context.noBackupFilesDir, "sync-network")
    private val preferences = context.getSharedPreferences("sync-network", Context.MODE_PRIVATE)
    private val lock = Mutex()
    private var active: Bridge? = null

    fun cloudflareClientId(): String = preferences.getString(CLOUDFLARE_CLIENT_ID, null).orEmpty()

    suspend fun setCloudflareClientId(value: String) = withContext(Dispatchers.IO) {
        val clientId = value.trim()
        require(clientId.isEmpty() || cloudflareClientIdPattern.matches(clientId)) {
            "Enter 32 characters using 0–9 and A–F."
        }
        lock.withLock {
            val edit = preferences.edit()
            if (clientId.isEmpty()) edit.remove(CLOUDFLARE_CLIENT_ID)
            else edit.putString(CLOUDFLARE_CLIENT_ID, clientId.lowercase())
            if (!edit.commit()) throw IOException("Could not save the Cloudflare client ID.")
        }
    }

    fun providerFor(address: String, hint: String? = null): SyncNetworkProvider {
        val host = privateNetworkHost(URI(address)) ?: return SyncNetworkProvider.Direct
        val stored = SyncNetworkProvider.entries.firstOrNull { it.id == preferences.getString(host, null) }
        return stored?.takeUnless { it == SyncNetworkProvider.Direct && isMeshPeer(host) }
            ?: SyncNetworkProvider.entries.firstOrNull { it.id == hint }
            ?: inferredProvider(host)
            ?: SyncNetworkProvider.Direct
    }

    suspend fun discoverCloudflareInvite(openSignIn: (String) -> Unit): SyncInviteLink = withContext(Dispatchers.IO) {
        val provider = SyncNetworkProvider.Cloudflare
        lock.withLock {
            withNativeConnection("", provider, openSignIn) { event, _, _ ->
                val host = event.opt("host") as? String
                val rawInvite = event.opt("invite") as? String
                val invite = rawInvite?.let { SyncLinks.parse(it) as? SyncInviteLink }
                if (host == null || !isCloudflareHost(host) || invite?.serverAddress != "https://$host:$HTTPS_PORT") {
                    throw IOException("Cloudflare returned an invalid invite. Paste your invite link to connect.")
                }
                saveProvider(host, provider)
                invite
            }
        }
    }

    suspend fun connect(
        address: String,
        provider: SyncNetworkProvider,
        openSignIn: (String) -> Unit,
    ) = withContext(Dispatchers.IO) {
        val origin = URI(address)
        val host = privateNetworkHost(origin)
        lock.withLock {
            if (provider == SyncNetworkProvider.Direct) {
                require(!isMeshPeer(origin.host)) { "Choose Tailscale or NetBird for this server." }
                if (host != null) saveProvider(host, provider)
                return@withLock
            }
            require(host != null) { "Enter an HTTPS server name on port 443." }
            require(provider != SyncNetworkProvider.Cloudflare || !isMeshPeer(origin.host)) {
                "Choose Tailscale or NetBird for this server."
            }
            require(provider == SyncNetworkProvider.Cloudflare || meshName.containsMatchIn(host)) {
                "Enter a private Yank server name."
            }
            connectNative(host, provider, openSignIn)
            saveProvider(host, provider)
        }
    }

    suspend fun bridgeFor(origin: URI): Bridge? = lock.withLock {
        val provider = providerFor(origin.toString())
        if (provider == SyncNetworkProvider.Direct || provider == SyncNetworkProvider.Cloudflare) {
            if (isMeshPeer(origin.host)) throw IOException("Choose Tailscale or NetBird for this server.")
            return@withLock null
        }
        val host = privateNetworkHost(origin)?.takeIf(meshName::containsMatchIn)
            ?: throw IOException("Invalid private server address.")
        connectNative(host, provider, openSignIn = null)
    }

    private fun saveProvider(host: String, provider: SyncNetworkProvider) {
        if (!preferences.edit().putString(host, provider.id).commit()) {
            throw IOException("Could not save the server connection.")
        }
        if (provider == SyncNetworkProvider.Direct && active?.host == host) closeActive()
    }

    private fun closeActive() {
        val previous = active
        active = null
        previous?.close()
    }

    private suspend fun connectNative(
        host: String,
        provider: SyncNetworkProvider,
        openSignIn: ((String) -> Unit)?,
    ): Bridge? {
        active?.takeIf { it.host == host && it.provider == provider && !it.failed.get() }?.let { return it }
        closeActive()
        return withNativeConnection(host, provider, openSignIn) { event, connection, failed ->
            if (provider == SyncNetworkProvider.Cloudflare) return@withNativeConnection null
            val localAddress = event.getString("local")
            val localPort = localAddress.removePrefix(LOOPBACK_AUTHORITY).toIntOrNull()
            if (!localAddress.startsWith(LOOPBACK_AUTHORITY) || localPort == null || localPort !in 1..MAX_PORT) {
                throw IOException("Invalid local server address.")
            }
            val local = "https://$LOOPBACK_AUTHORITY$localPort".toHttpUrl()
            val session = event.getString("session")
            val pin = Base64.decode(event.getString("leaf"), Base64.NO_WRAP)
            if (session.isEmpty() || !session.all { it in '!'..'~' } || pin.isEmpty()) {
                throw IOException("Invalid private server session.")
            }
            Bridge(host, provider, local, session, pinnedClient(pin), connection, failed).also { active = it }
        }
    }

    private suspend fun <T> withNativeConnection(
        host: String,
        provider: SyncNetworkProvider,
        openSignIn: ((String) -> Unit)?,
        use: (JSONObject, Connection, AtomicBoolean) -> T,
    ): T {
        val clientId = if (provider == SyncNetworkProvider.Cloudflare) {
            cloudflareClientId().ifEmpty { BuildConfig.YANK_CLOUDFLARE_CLIENT_ID }
        } else {
            ""
        }
        val events = Channel<JSONObject>(Channel.UNLIMITED)
        val failed = AtomicBoolean()
        val state = File(stateRoot, provider.id)
        val connection = try {
            Yanknet.connect(provider.id, state.absolutePath, host, clientId) { payload ->
                val event = try {
                    JSONObject(payload)
                } catch (_: JSONException) {
                    JSONObject().put("error", "connection")
                }
                if (event.has("error")) failed.set(true)
                events.trySend(event)
            }
        } catch (_: LinkageError) {
            events.cancel()
            throw IOException("Private connections are unavailable on this device.")
        }
        try {
            val timeout = if (openSignIn == null) RECONNECT_MS else CONNECT_MS
            val event = withTimeoutOrNull(timeout) { awaitReady(events, host, provider, openSignIn) }
                ?: throw IOException("Connection timed out. Try again.")
            return use(event, connection, failed)
        } finally {
            events.cancel()
            if (active?.connection !== connection) connection.close()
        }
    }

    private suspend fun awaitReady(
        events: Channel<JSONObject>,
        host: String,
        provider: SyncNetworkProvider,
        openSignIn: ((String) -> Unit)?,
    ): JSONObject {
        while (true) {
            val event = events.receive()
            when {
                event.optString("error") == "notFound" -> throw IOException("Yank server not found on ${provider.label}.")
                event.optString("error") == "noInvite" ->
                    throw IOException("No setup invite found. Paste your invite link to connect.")
                event.optString("error") == "multiple" ->
                    throw IOException("More than one Yank server found. Paste the invite link for yours.")
                event.has("error") -> throw IOException("Could not connect through ${provider.label}.")
                event.has("signIn") -> {
                    if (openSignIn == null) throw IOException("Sign in to ${provider.label} to reconnect.")
                    val signIn = try {
                        URI(event.getString("signIn"))
                    } catch (_: URISyntaxException) {
                        throw IOException("Invalid sign-in address.")
                    }
                    if (signIn.scheme != "https" || signIn.host == null || signIn.userInfo != null) {
                        throw IOException("Invalid sign-in address.")
                    }
                    try {
                        withContext(Dispatchers.Main) { openSignIn(signIn.toASCIIString()) }
                    } catch (_: IllegalArgumentException) {
                        throw IOException("Could not open the sign-in page.")
                    }
                }
                host.isEmpty() && provider == SyncNetworkProvider.Cloudflare -> return event
                event.optString("host") == host -> return event
                else -> throw IOException("Unexpected private server.")
            }
        }
    }

    internal class Bridge(
        val host: String,
        val provider: SyncNetworkProvider,
        val local: HttpUrl,
        val session: String,
        val client: OkHttpClient,
        val connection: Connection,
        val failed: AtomicBoolean,
    ) {
        fun close() {
            client.dispatcher.cancelAll()
            client.connectionPool.evictAll()
            connection.close()
        }
    }

    companion object {
        private const val HTTPS_PORT = 443
        private const val LOOPBACK_AUTHORITY = "127.0.0.1:"
        private const val MAX_PORT = 65535
        private const val CONNECT_MS = 180_000L
        private const val RECONNECT_MS = 35_000L
        private const val CLOUDFLARE_CLIENT_ID = "cloudflare_client_id"
        private val cloudflareClientIdPattern = Regex("[0-9a-fA-F]{32}")
        private val meshName = Regex("^yank-sync-[a-f0-9]{32}\\.")
        private val dnsName = Regex("[a-z0-9-]+(?:\\.[a-z0-9-]+)*")
        private val numericHost = Regex("[0-9.]+")

        private val cloudflareHost = Regex("yank-sync\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.workers\\.dev")

        private fun isCloudflareHost(host: String): Boolean = cloudflareHost.matches(host)

        private fun meshProvider(host: String): SyncNetworkProvider? = when {
            !isMeshPeer(host) -> null
            host.endsWith(".ts.net") -> SyncNetworkProvider.Tailscale
            host.endsWith(".netbird.cloud") -> SyncNetworkProvider.NetBird
            else -> null
        }

        private fun isMeshPeer(host: String?): Boolean = host?.trimEnd('.')?.let(meshName::containsMatchIn) == true

        private fun inferredProvider(host: String): SyncNetworkProvider? =
            meshProvider(host) ?: SyncNetworkProvider.Cloudflare.takeIf { isCloudflareHost(host) }

        fun acceptsLink(address: String): Boolean {
            val uri = URI(address)
            if (!isMeshPeer(uri.host)) return true
            return privateNetworkHost(uri)?.let(meshName::containsMatchIn) == true
        }

        fun acceptsHint(address: String, hint: String): Boolean {
            val host = privateNetworkHost(URI(address)) ?: return false
            return when (hint) {
                SyncNetworkProvider.Cloudflare.id -> !isMeshPeer(host)
                SyncNetworkProvider.Tailscale.id, SyncNetworkProvider.NetBird.id ->
                    meshName.containsMatchIn(host) && (meshProvider(host)?.id ?: hint) == hint
                else -> false
            }
        }

        private fun privateNetworkHost(uri: URI): String? {
            if (uri.scheme != "https" || (uri.port != -1 && uri.port != HTTPS_PORT) || uri.userInfo != null) return null
            return uri.host?.takeIf { dnsName.matches(it) && !numericHost.matches(it) && it != "localhost" }
        }

        private fun pinnedClient(leaf: ByteArray): OkHttpClient {
            val trust = object : X509TrustManager {
                override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()

                override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {
                    throw CertificateException("Client TLS is not supported.")
                }

                override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
                    val certificate = chain.singleOrNull() ?: throw CertificateException("Unexpected TLS chain.")
                    if (!MessageDigest.isEqual(certificate.encoded, leaf)) throw CertificateException("Unexpected local TLS certificate.")
                    certificate.checkValidity()
                }
            }
            val ssl = SSLContext.getInstance("TLS").apply { init(null, arrayOf(trust), null) }
            return OkHttpClient.Builder()
                .sslSocketFactory(ssl.socketFactory, trust)
                .proxy(Proxy.NO_PROXY)
                .cookieJar(CookieJar.NO_COOKIES)
                .followRedirects(false)
                .followSslRedirects(false)
                .retryOnConnectionFailure(false)
                .build()
        }
    }
}
