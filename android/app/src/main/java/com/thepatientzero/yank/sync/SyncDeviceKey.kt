// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec

class SyncDeviceKeyStore {
    private val lock = Any()
    private val loaded = HashMap<String, DeviceKey>()

    fun coordinates(serverAddress: String): Pair<ByteArray, ByteArray> {
        val key = load(serverAddress)
        return key.x to key.y
    }

    fun sign(serverAddress: String, message: ByteArray): ByteArray {
        val key = load(serverAddress)
        val signature = Signature.getInstance(SIGNATURE)
        signature.initSign(key.privateKey)
        signature.update(message)
        return SyncCrypto.ecdsaDerToP256Raw(signature.sign())
    }

    private fun load(serverAddress: String): DeviceKey {
        synchronized(lock) {
            loaded[serverAddress]?.let { return it }
            val created = loadOrCreate(alias(serverAddress))
            loaded[serverAddress] = created
            return created
        }
    }

    private fun loadOrCreate(alias: String): DeviceKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val existing = keyStore.getEntry(alias, null) as? KeyStore.PrivateKeyEntry
        val entry = existing ?: generate(keyStore, alias)
        return deviceKey(entry)
    }

    private fun generate(keyStore: KeyStore, alias: String): KeyStore.PrivateKeyEntry {
        val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, ANDROID_KEYSTORE)
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec(CURVE))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setUserAuthenticationRequired(false)
            .build()
        generator.initialize(spec)
        generator.generateKeyPair()
        return keyStore.getEntry(alias, null) as? KeyStore.PrivateKeyEntry
            ?: throw SyncCryptoException("Device key was not stored")
    }

    private fun deviceKey(entry: KeyStore.PrivateKeyEntry): DeviceKey {
        val publicKey = entry.certificate.publicKey as? ECPublicKey
            ?: throw SyncCryptoException("Device key is missing EC coordinates")
        return DeviceKey(
            privateKey = entry.privateKey,
            x = SyncCrypto.unsignedFixed32(publicKey.w.affineX),
            y = SyncCrypto.unsignedFixed32(publicKey.w.affineY),
        )
    }

    private fun alias(serverAddress: String): String {
        if (serverAddress.any { it.code > 0x7f }) throw SyncCryptoException("Server address must be ASCII")
        val digest = SyncCrypto.sha256(serverAddress.toByteArray(Charsets.US_ASCII))
        return ALIAS_PREFIX + SyncCrypto.hexEncode(digest)
    }

    private class DeviceKey(
        val privateKey: PrivateKey,
        val x: ByteArray,
        val y: ByteArray,
    )

    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val ALIAS_PREFIX = "yank_sync_dpop_"
        private const val CURVE = "secp256r1"
        private const val SIGNATURE = "SHA256withECDSA"
    }
}
