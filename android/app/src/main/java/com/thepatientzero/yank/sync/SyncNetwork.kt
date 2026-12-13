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
    Cloudflare("cloudflare", "Cloudflare");

    companion object {
        val available = entries.filter { it != Cloudflare || BuildConfig.YANK_CLOUDFLARE_CLIENT_ID.isNotEmpty() }
    }
}

/** The account and all of its proofs keep using the original server address. */
internal class SyncNetwork(context: Context) {
    private val stateRoot = File(context.noBackupFilesDir, "sync-network")
    private val preferences = context.getSharedPreferences("sync-network", Context.MODE_PRIVATE)
    private val lock = Mutex()
    private var active: Bridge? = null

    fun providerFor(address: String): SyncNetworkProvider {
        val host = privateNetworkHost(URI(address)) ?: return SyncNetworkProvider.Direct
        return SyncNetworkProvider.entries.firstOrNull { it.id == preferences.getString(host, null) }
            ?: SyncNetworkProvider.Direct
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
                require(!isMeshPeer(origin)) { "Choose Tailscale or NetBird for this server." }
                if (host != null) saveProvider(host, provider)
                return@withLock
            }
            require(host != null) { "Enter an HTTPS server name on port 443." }
            require(provider in SyncNetworkProvider.available) { "This connection is unavailable in this app." }
            require(provider != SyncNetworkProvider.Cloudflare || !isMeshPeer(origin)) {
                "Choose Tailscale or NetBird for this server."
            }
            connectNative(host, provider, openSignIn)
            saveProvider(host, provider)
        }
    }

    suspend fun bridgeFor(origin: URI): Bridge? = lock.withLock {
        val provider = providerFor(origin.toString())
        if (provider == SyncNetworkProvider.Direct || provider == SyncNetworkProvider.Cloudflare) {
            if (isMeshPeer(origin)) throw IOException("Choose Tailscale or NetBird for this server.")
            return@withLock null
        }
        val host = privateNetworkHost(origin) ?: throw IOException("Invalid private server address.")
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
        val events = Channel<JSONObject>(Channel.UNLIMITED)
        val failed = AtomicBoolean()
        val state = File(stateRoot, provider.id)
        val connection = try {
            Yanknet.connect(provider.id, state.absolutePath, host, BuildConfig.YANK_CLOUDFLARE_CLIENT_ID) { payload ->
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
            if (provider == SyncNetworkProvider.Cloudflare) return null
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
            val bridge = Bridge(host, provider, local, session, pinnedClient(pin), connection, failed)
            active = bridge
            return bridge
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

    private companion object {
        const val HTTPS_PORT = 443
        const val LOOPBACK_AUTHORITY = "127.0.0.1:"
        const val MAX_PORT = 65535
        const val CONNECT_MS = 180_000L
        const val RECONNECT_MS = 35_000L
        val meshName = Regex("^yank-sync-[a-f0-9]{32}\\.")
        val dnsName = Regex("[a-z0-9-]+(?:\\.[a-z0-9-]+)*")
        val numericHost = Regex("[0-9.]+")

        fun isMeshPeer(uri: URI): Boolean = uri.host?.let(meshName::containsMatchIn) == true

        fun privateNetworkHost(uri: URI): String? {
            if (uri.scheme != "https" || (uri.port != -1 && uri.port != HTTPS_PORT) || uri.userInfo != null) return null
            return uri.host?.takeIf { dnsName.matches(it) && !numericHost.matches(it) && it != "localhost" }
        }

        fun pinnedClient(leaf: ByteArray): OkHttpClient {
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
