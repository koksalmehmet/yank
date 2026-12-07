// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.math.BigInteger
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.NoSuchAlgorithmException
import java.security.SecureRandom
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

open class SyncCryptoException(message: String, cause: Throwable? = null) : Exception(message, cause)

class InboxNeedsAnotherDeviceException : SyncCryptoException(MESSAGE) {
    companion object {
        const val MESSAGE: String = "Another device can import some inbox items. Yank left them waiting."
    }
}

/**
 * The keys of an account. [seed] is the whole key chain: one 20-byte key per epoch, the first one made with
 * the account. [dataKey] and [authorityKey] follow the last key; [retiredDataKeys] are the earlier data keys,
 * newest first, which still open the records written under them.
 */
data class AccountKeys(
    val seed: ByteArray,
    val accountId: ByteArray,
    val authorityKey: ByteArray,
    val dataKey: ByteArray,
    val pushKey: ByteArray,
    val inboxPrivateKey: ByteArray,
    val inboxPublicKey: ByteArray,
    val xwingSeed: ByteArray,
    val retiredDataKeys: List<ByteArray> = emptyList(),
) {
    val dataKeys: List<ByteArray> get() = listOf(dataKey) + retiredDataKeys
    val accountHeader: String get() = SyncCrypto.hexEncode(accountId)
    val authorityPublicKey: ByteArray get() = SyncCrypto.x25519PublicFromPrivate(authorityKey)
}

data class SealedRecord(
    val writeSalt: ByteArray,
    val ciphertext: ByteArray,
)

data class FileDescriptor(
    val id: String,
    val key: String,
    val length: Long,
    val chunks: Int,
    val sha256: String,
)

data class PairingKeys(
    val pairingId: ByteArray,
    val requestKey: ByteArray,
    val responseKey: ByteArray,
    val ackKey: ByteArray,
)

data class PairingOffer(
    val senderPrivateKey: ByteArray,
    val senderPublicKey: ByteArray,
    val random: ByteArray,
    val commitment: ByteArray,
    val pairingCode: String,
    val pairingKeys: PairingKeys,
    val serverAddress: String,
    val expiresAt: Long,
    val capability: Byte,
)

data class PairingRequestState(
    val pairingId: ByteArray,
    val pairingIdHex: String,
    val message: ByteArray,
    val requestHash: ByteArray,
    val confirmation: String,
    val confirmationSpaced: String,
    val expiresAt: Long,
    val serverAddress: String,
    val recipientPrivateKey: ByteArray,
    val recipientPublicKey: ByteArray,
    val commitment: ByteArray,
    val requestKey: ByteArray,
    val responseKey: ByteArray,
    val capability: Byte,
    val mlkemSeed: ByteArray,
    val mlkemPublicKey: ByteArray,
)

/**
 * What a recovery key opens: the handle its blob is filed under, the key pair that every device seals a new chain to
 * and only the person's key opens, and the key that signs in.
 */
class RecoveryKeys(
    val handle: ByteArray,
    val sealPrivateKey: ByteArray,
    val sealPublicKey: ByteArray,
    val authorityKey: ByteArray,
) {
    val authorityPublicKey: ByteArray get() = SyncCrypto.x25519PublicFromPrivate(authorityKey)
}

/** A device's long-term key pair for receiving a new account key. */
class DeviceWrapKeys(
    val privateKey: ByteArray,
    val publicKey: ByteArray,
)

/** The first message of pairing 2, opened by the device that shows the code. */
class PairingHello(
    val message: ByteArray,
    val requestHash: ByteArray,
    val publicKey: ByteArray,
    val mlkemPublicKey: ByteArray,
    val thumbprint: ByteArray,
    val wrapKey: ByteArray,
    val name: String,
    val platform: String,
)

/** The host's answer to one hello and the six digits it shows. */
class PairingAck(
    val message: ByteArray,
    val digits: String,
)

data class OpenedPairingRequest(
    val recipientPublicKey: ByteArray,
    val mlkemPublicKey: ByteArray,
    val confirmation: String,
)

data class InboxKeyRecord(
    val x25519PublicKey: ByteArray,
    val xwingPublicKey: ByteArray,
) {
    val hasXWing: Boolean get() = xwingPublicKey.size == SyncPostQuantum.XWING_PUBLIC_SIZE
}

data class SealedShare(
    val id: ByteArray,
    val idHex: String,
    val key: ByteArray,
    val keyFragment: String,
    val ciphertext: ByteArray,
)

object SyncCrypto {
    const val PROTOCOL_VERSION: Byte = 0x01
    const val SEED_LENGTH: Int = 20
    const val KEY_CHAIN_MAX_KEYS: Int = 16
    const val ID_LENGTH: Int = 16
    const val KEY_LENGTH: Int = 32
    const val GCM_NONCE_LENGTH: Int = 12
    const val GCM_TAG_BITS: Int = 128
    const val GCM_TAG_LENGTH: Int = 16
    const val FILE_CHUNK_SIZE: Int = 1 shl 20
    const val PAIRING_WINDOW_SECONDS: Long = 600L

    /** Capability bit of a code that starts pairing 2: the same six digits on both devices, nothing typed. */
    const val PAIRING_V2_CAPABILITY: Byte = 2

    /** Capability bit of a code that the new device shows and an existing device scans; always set with pairing 2. */
    const val PAIRING_SCANNED_CAPABILITY: Byte = 4
    const val FIXED_RECORD_ID_HEX: String = "00000000000000000000000000000000"
    val FIXED_RECORD_ID: ByteArray = ByteArray(ID_LENGTH)

    private const val HASH_LENGTH: Int = 32
    private const val DPOP_HEADER_LIMIT: Int = 8 * 1024
    private const val DEVICE_LABEL_MAX_BYTES: Int = 64
    private const val RECORD_OKM_LENGTH: Int = 44
    private const val PADDING_STEP: Int = 256
    private const val PADDING_LINEAR_MAX: Int = 4096
    private const val HPKE_MODE_BASE: Byte = 0x00
    private const val HPKE_MODE_AUTH: Byte = 0x02
    private const val CLASSICAL_REQUEST_SIZE: Int = 1 + GCM_NONCE_LENGTH + KEY_LENGTH + GCM_TAG_LENGTH
    private const val HYBRID_REQUEST_PLAIN_SIZE: Int = 4 + KEY_LENGTH + 4 + SyncPostQuantum.MLKEM_PUBLIC_SIZE
    private const val HYBRID_REQUEST_SIZE: Int = 1 + GCM_NONCE_LENGTH + HYBRID_REQUEST_PLAIN_SIZE + GCM_TAG_LENGTH
    /** What a sealed key chain adds to its length: the length prefixes, the expiry and the GCM tag. */
    private const val SEED_PLAINTEXT_OVERHEAD: Int = 4 + 4 + 8
    private const val CLASSICAL_SEALED_OVERHEAD: Int = KEY_LENGTH + SEED_PLAINTEXT_OVERHEAD + GCM_TAG_LENGTH
    private const val HYBRID_SEED_OVERHEAD: Int = SEED_PLAINTEXT_OVERHEAD + GCM_TAG_LENGTH
    private const val RECOVERY_HANDLE_LENGTH: Int = 16
    private const val EPOCH_LENGTH: Int = 4
    private const val PAIRING_CODE_CHARACTERS: Int = 25
    private const val UINT32_MASK: Long = 0xFFFFFFFFL
    private const val PAIRING_HELLO_FIELDS: Int = 6
    private const val PAIRING_PLATFORM_MAX_BYTES: Int = 32
    private const val BYTE_MASK: Int = 0xff
    private const val CONTROL_LIMIT: Int = 0x20
    private const val DELETE_BYTE: Int = 0x7f
    private const val PAIRING_CHECK_BYTES: Int = 4
    private const val PAIRING_CHECK_DIGITS: Int = 6
    private const val PAIRING_CHECK_MODULUS: Long = 1_000_000L
    private const val PAIRING_VALID_CAPABILITY_MASK: Int = 7
    private const val PAIRING_SCANNED_HELLO_FIELDS: Int = 7
    private const val PAIRING_EXPORTER_CONTEXT: String = "yank-sync/1/pairing-pq"

    private val CROCKFORD_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    private val CROCKFORD_MAP: Map<Char, Int> =
        CROCKFORD_ALPHABET.withIndex().associate { (index, ch) -> ch to index }

    private val HPKE_PREFIX = "HPKE-v1".toByteArray(Charsets.US_ASCII)
    private val KEM_SUITE_ID = concat("KEM".toByteArray(Charsets.US_ASCII), u16be(0x0020))
    private val HPKE_SUITE_ID = concat(
        "HPKE".toByteArray(Charsets.US_ASCII),
        u16be(0x0020),
        u16be(0x0001),
        u16be(0x0002),
    )

    private val PKCS8_X25519_PREFIX = byteArrayOf(
        0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06,
        0x03, 0x2b, 0x65, 0x6e, 0x04, 0x22, 0x04, 0x20,
    )
    private val X509_X25519_PREFIX = byteArrayOf(
        0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65,
        0x6e, 0x03, 0x21, 0x00,
    )
    private val X25519_BASEPOINT = ByteArray(KEY_LENGTH).apply { this[0] = 9 }

    private val secureRandom = SecureRandom()
    private val base64UrlEncoder = Base64.getUrlEncoder().withoutPadding()
    private val base64UrlDecoder = Base64.getUrlDecoder()

    fun randomBytes(length: Int): ByteArray {
        val bytes = ByteArray(length)
        secureRandom.nextBytes(bytes)
        return bytes
    }

    fun hexEncode(bytes: ByteArray): String {
        val chars = CharArray(bytes.size * 2)
        val hex = "0123456789abcdef"
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xff
            chars[i * 2] = hex[v ushr 4]
            chars[i * 2 + 1] = hex[v and 0x0f]
        }
        return String(chars)
    }

    fun hexDecode(hex: String): ByteArray {
        if (hex.length % 2 != 0) throw SyncCryptoException("Invalid hex length")
        val out = ByteArray(hex.length / 2)
        for (i in out.indices) {
            val hi = Character.digit(hex[i * 2], 16)
            val lo = Character.digit(hex[i * 2 + 1], 16)
            if (hi < 0 || lo < 0) throw SyncCryptoException("Invalid hex character")
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }

    fun base64UrlEncode(bytes: ByteArray): String = base64UrlEncoder.encodeToString(bytes)

    fun base64UrlDecode(text: String): ByteArray {
        return try {
            base64UrlDecoder.decode(text)
        } catch (error: IllegalArgumentException) {
            throw SyncCryptoException("Invalid base64url encoding", error)
        }
    }

    fun u16be(value: Int): ByteArray = byteArrayOf(
        ((value ushr 8) and 0xff).toByte(),
        (value and 0xff).toByte(),
    )

    fun u32be(value: Int): ByteArray = ByteBuffer.allocate(4).order(ByteOrder.BIG_ENDIAN).putInt(value).array()

    fun u64be(value: Long): ByteArray = ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN).putLong(value).array()

    fun readU16be(bytes: ByteArray, offset: Int): Int {
        if (offset < 0 || offset + 2 > bytes.size) throw SyncCryptoException("Truncated integer")
        return ((bytes[offset].toInt() and 0xff) shl 8) or (bytes[offset + 1].toInt() and 0xff)
    }

    fun readU32be(bytes: ByteArray, offset: Int): Int {
        return ByteBuffer.wrap(bytes, offset, 4).order(ByteOrder.BIG_ENDIAN).int
    }

    fun readU64be(bytes: ByteArray, offset: Int): Long {
        return ByteBuffer.wrap(bytes, offset, 8).order(ByteOrder.BIG_ENDIAN).long
    }

    fun concat(vararg parts: ByteArray): ByteArray {
        val total = parts.sumOf { it.size }
        val out = ByteArray(total)
        var offset = 0
        for (part in parts) {
            System.arraycopy(part, 0, out, offset, part.size)
            offset += part.size
        }
        return out
    }

    fun frame(vararg fields: ByteArray): ByteArray {
        val total = fields.sumOf { 4 + it.size }
        val out = ByteArray(total)
        var offset = 0
        for (field in fields) {
            val len = u32be(field.size)
            System.arraycopy(len, 0, out, offset, 4)
            offset += 4
            System.arraycopy(field, 0, out, offset, field.size)
            offset += field.size
        }
        return out
    }

    fun unframe(bytes: ByteArray, expectedLengths: IntArray): List<ByteArray> {
        var offset = 0
        val result = ArrayList<ByteArray>(expectedLengths.size)
        for (expected in expectedLengths) {
            if (offset + 4 > bytes.size) throw SyncCryptoException("Truncated framed length")
            val len = readU32be(bytes, offset)
            offset += 4
            if (len != expected || len < 0 || offset + len > bytes.size) {
                throw SyncCryptoException("Unexpected framed field length")
            }
            result.add(bytes.copyOfRange(offset, offset + len))
            offset += len
        }
        if (offset != bytes.size) throw SyncCryptoException("Trailing bytes in framed payload")
        return result
    }

    fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)

    fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
        val effectiveKey = if (key.isEmpty()) ByteArray(HASH_LENGTH) else key
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(effectiveKey, "HmacSHA256"))
        return mac.doFinal(data)
    }

    fun hkdfExtract(salt: ByteArray, ikm: ByteArray): ByteArray {
        val effectiveSalt = if (salt.isEmpty()) ByteArray(HASH_LENGTH) else salt
        return hmacSha256(effectiveSalt, ikm)
    }

    fun hkdfExpand(prk: ByteArray, info: ByteArray, length: Int): ByteArray {
        val blocks = (length + HASH_LENGTH - 1) / HASH_LENGTH
        if (blocks > 255) throw SyncCryptoException("HKDF output length exceeded")
        val out = ByteArray(blocks * HASH_LENGTH)
        var previous = ByteArray(0)
        for (counter in 1..blocks) {
            val input = concat(previous, info, byteArrayOf(counter.toByte()))
            previous = hmacSha256(prk, input)
            System.arraycopy(previous, 0, out, (counter - 1) * HASH_LENGTH, HASH_LENGTH)
        }
        return out.copyOf(length)
    }

    fun hkdfDerive(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
        val prk = hkdfExtract(salt, ikm)
        return hkdfExpand(prk, info, length)
    }

    fun aesGcmSeal(key: ByteArray, nonce: ByteArray, plaintext: ByteArray, aad: ByteArray): ByteArray {
        if (key.size != KEY_LENGTH || nonce.size != GCM_NONCE_LENGTH) {
            throw SyncCryptoException("Invalid AES-GCM parameters")
        }
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(GCM_TAG_BITS, nonce))
            if (aad.isNotEmpty()) cipher.updateAAD(aad)
            cipher.doFinal(plaintext)
        } catch (error: Exception) {
            throw SyncCryptoException("AES-GCM seal failed", error)
        }
    }

    fun aesGcmOpen(key: ByteArray, nonce: ByteArray, ciphertext: ByteArray, aad: ByteArray): ByteArray {
        if (key.size != KEY_LENGTH || nonce.size != GCM_NONCE_LENGTH || ciphertext.size < GCM_TAG_LENGTH) {
            throw SyncCryptoException("Invalid AES-GCM parameters")
        }
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(GCM_TAG_BITS, nonce))
            if (aad.isNotEmpty()) cipher.updateAAD(aad)
            cipher.doFinal(ciphertext)
        } catch (error: Exception) {
            throw SyncCryptoException("AES-GCM open failed", error)
        }
    }

    fun x25519GeneratePrivateKey(): ByteArray {
        return try {
            val generator = KeyPairGenerator.getInstance("X25519")
            val encoded = generator.generateKeyPair().private.encoded
            if (encoded.size >= KEY_LENGTH) {
                encoded.copyOfRange(encoded.size - KEY_LENGTH, encoded.size)
            } else {
                randomBytes(KEY_LENGTH)
            }
        } catch (_: NoSuchAlgorithmException) {
            randomBytes(KEY_LENGTH)
        }
    }

    fun x25519PublicFromPrivate(privateKeyBytes: ByteArray): ByteArray {
        if (privateKeyBytes.size != KEY_LENGTH) throw SyncCryptoException("Invalid X25519 private key length")
        return try {
            x25519PlatformSharedSecret(privateKeyBytes, X25519_BASEPOINT)
        } catch (_: NoSuchAlgorithmException) {
            x25519TinkPublicFromPrivate(privateKeyBytes)
        }
    }

    fun x25519SharedSecret(privateKeyBytes: ByteArray, peerPublicKeyBytes: ByteArray): ByteArray {
        if (privateKeyBytes.size != KEY_LENGTH || peerPublicKeyBytes.size != KEY_LENGTH) {
            throw SyncCryptoException("Invalid X25519 key length")
        }
        val secret = try {
            x25519PlatformSharedSecret(privateKeyBytes, peerPublicKeyBytes)
        } catch (_: NoSuchAlgorithmException) {
            x25519TinkSharedSecret(privateKeyBytes, peerPublicKeyBytes)
        }
        if (secret.size != KEY_LENGTH || isAllZero(secret)) {
            throw SyncCryptoException("Invalid X25519 shared secret")
        }
        return secret
    }

    private fun x25519PlatformSharedSecret(privateKeyBytes: ByteArray, peerPublicKeyBytes: ByteArray): ByteArray {
        val keyFactory = KeyFactory.getInstance("X25519")
        val privateKey = keyFactory.generatePrivate(PKCS8EncodedKeySpec(concat(PKCS8_X25519_PREFIX, privateKeyBytes)))
        val publicKey = keyFactory.generatePublic(X509EncodedKeySpec(concat(X509_X25519_PREFIX, peerPublicKeyBytes)))
        val agreement = KeyAgreement.getInstance("X25519")
        agreement.init(privateKey)
        agreement.doPhase(publicKey, true)
        return agreement.generateSecret()
    }

    private fun x25519TinkPublicFromPrivate(privateKeyBytes: ByteArray): ByteArray {
        return try {
            val clazz = Class.forName("com.google.crypto.tink.subtle.X25519")
            val method = clazz.getMethod("publicFromPrivate", ByteArray::class.java)
            method.invoke(null, privateKeyBytes) as ByteArray
        } catch (error: Exception) {
            throw SyncCryptoException("X25519 public key derivation unavailable", error)
        }
    }

    private fun x25519TinkSharedSecret(privateKeyBytes: ByteArray, peerPublicKeyBytes: ByteArray): ByteArray {
        return try {
            val clazz = Class.forName("com.google.crypto.tink.subtle.X25519")
            val method = clazz.getMethod("computeSharedSecret", ByteArray::class.java, ByteArray::class.java)
            method.invoke(null, privateKeyBytes, peerPublicKeyBytes) as ByteArray
        } catch (error: Exception) {
            throw SyncCryptoException("X25519 key agreement unavailable", error)
        }
    }

    fun isKeyChainSize(size: Int): Boolean =
        size >= SEED_LENGTH && size <= SEED_LENGTH * KEY_CHAIN_MAX_KEYS && size % SEED_LENGTH == 0

    /**
     * Derives the keys of a key chain. The account id, push key, inbox key and X-Wing seed stay with the first
     * key; the authority key and the data key follow the last one.
     */
    fun deriveAccountKeys(chain: ByteArray): AccountKeys {
        if (!isKeyChainSize(chain.size)) throw SyncCryptoException("Invalid key chain length")
        val links = (chain.indices step SEED_LENGTH).map { chain.copyOfRange(it, it + SEED_LENGTH) }
        val first = deriveSeedKeys(links.first())
        if (links.size == 1) return first
        val last = deriveSeedKeys(links.last())
        return first.copy(
            seed = chain.copyOf(),
            authorityKey = last.authorityKey,
            dataKey = last.dataKey,
            retiredDataKeys = links.dropLast(1).asReversed().map { deriveSeedKeys(it).dataKey },
        )
    }

    /** The keys of a chain, oldest first. */
    fun chainKeys(chain: ByteArray): List<ByteArray> {
        if (!isKeyChainSize(chain.size)) throw SyncCryptoException("Invalid key chain length")
        return (chain.indices step SEED_LENGTH).map { chain.copyOfRange(it, it + SEED_LENGTH) }
    }

    /** The data key of each key of a chain, oldest first. */
    fun chainDataKeys(chain: ByteArray): List<ByteArray> = chainKeys(chain).map { deriveSeedKeys(it).dataKey }

    /** How many keys the chain of epoch [epoch] holds: all of them up to 16, then the first key and the newest 15. */
    fun keysInChain(epoch: Int): Int = minOf(epoch + 1, KEY_CHAIN_MAX_KEYS)

    /** The chain after one more rotation. A full chain keeps its first key and drops the one after it. */
    fun nextChain(chain: ByteArray, newKey: ByteArray): ByteArray {
        if (!isKeyChainSize(chain.size) || newKey.size != SEED_LENGTH) throw SyncCryptoException("Invalid key chain length")
        if (chain.size < SEED_LENGTH * KEY_CHAIN_MAX_KEYS) return concat(chain, newKey)
        return concat(chain.copyOfRange(0, SEED_LENGTH), chain.copyOfRange(SEED_LENGTH * 2, chain.size), newKey)
    }

    private fun deriveSeedKeys(seed: ByteArray): AccountKeys {
        val salt = "yank-sync/1/seed".toByteArray(Charsets.US_ASCII)
        val prk = hkdfExtract(salt, seed)
        val accountId = hkdfExpand(prk, frame("yank-sync/1/account-id".toByteArray(Charsets.US_ASCII)), ID_LENGTH)
        val authorityKey = hkdfExpand(prk, frame("yank-sync/1/authority-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH)
        val dataKey = hkdfExpand(prk, frame("yank-sync/1/data-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH)
        val pushKey = hkdfExpand(prk, frame("yank-sync/1/push-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH)
        val inboxPrivateKey = hkdfExpand(prk, frame("yank-sync/1/inbox-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH)
        val inboxPublicKey = x25519PublicFromPrivate(inboxPrivateKey)
        val xwingSeed = hkdfExpand(prk, frame("yank-sync/1/inbox-xwing-seed".toByteArray(Charsets.US_ASCII)), KEY_LENGTH)
        return AccountKeys(
            seed = seed.copyOf(),
            accountId = accountId,
            authorityKey = authorityKey,
            dataKey = dataKey,
            pushKey = pushKey,
            inboxPrivateKey = inboxPrivateKey,
            inboxPublicKey = inboxPublicKey,
            xwingSeed = xwingSeed,
        )
    }

    fun authorityProof(
        authorityKey: ByteArray,
        serverPublicKey: ByteArray,
        accountId: ByteArray,
        challengeId: ByteArray,
        thumbprint: ByteArray,
        serverAddress: ByteArray,
    ): ByteArray {
        if (authorityKey.size != KEY_LENGTH ||
            serverPublicKey.size != KEY_LENGTH ||
            accountId.size != ID_LENGTH ||
            challengeId.size != ID_LENGTH ||
            thumbprint.size != KEY_LENGTH ||
            serverAddress.isEmpty()
        ) {
            throw SyncCryptoException("Invalid authority proof input")
        }
        val shared = x25519SharedSecret(authorityKey, serverPublicKey)
        val prk = hkdfExtract("yank-sync/1/authority-proof".toByteArray(Charsets.US_ASCII), shared)
        val proofKey = hkdfExpand(
            prk,
            frame("yank-sync/1/authority-proof-key".toByteArray(Charsets.US_ASCII)),
            KEY_LENGTH,
        )
        val input = frame(
            "yank-sync/1/authority-proof".toByteArray(Charsets.US_ASCII),
            accountId,
            challengeId,
            thumbprint,
            serverAddress,
        )
        return hmacSha256(proofKey, input)
    }

    fun p256Jwk(x: ByteArray, y: ByteArray): String {
        if (x.size != KEY_LENGTH || y.size != KEY_LENGTH) throw SyncCryptoException("Invalid P-256 coordinate length")
        return """{"crv":"P-256","kty":"EC","x":"${base64UrlEncode(x)}","y":"${base64UrlEncode(y)}"}"""
    }

    fun jwkThumbprint(x: ByteArray, y: ByteArray): ByteArray {
        return sha256(p256Jwk(x, y).toByteArray(Charsets.UTF_8))
    }

    fun accessTokenAth(accessToken: String): String {
        if (accessToken.isEmpty() || accessToken.any { it.code !in 0x21..0x7e }) {
            throw SyncCryptoException("Invalid access token")
        }
        return base64UrlEncode(sha256(accessToken.toByteArray(Charsets.US_ASCII)))
    }

    fun dpopProof(
        x: ByteArray,
        y: ByteArray,
        method: String,
        htu: String,
        iat: Long,
        accessToken: String?,
        nonce: String?,
        sign: (ByteArray) -> ByteArray,
    ): String {
        if (method.isEmpty() || method.any { it !in 'A'..'Z' }) throw SyncCryptoException("Invalid DPoP method")
        if (iat < 0L) throw SyncCryptoException("Invalid DPoP time")
        requireJsonText(htu, "htu")
        if (accessToken != null) accessTokenAth(accessToken)
        if (nonce != null) requireJsonText(nonce, "nonce")
        val jti = randomBytes(ID_LENGTH)
        val header = """{"typ":"dpop+jwt","alg":"ES256","jwk":${p256Jwk(x, y)}}"""
        val payload = buildString {
            append("{\"jti\":\"")
            append(base64UrlEncode(jti))
            append("\",\"htm\":\"")
            append(method)
            append("\",\"htu\":\"")
            append(htu)
            append("\",\"iat\":")
            append(iat)
            if (accessToken != null) {
                append(",\"ath\":\"")
                append(accessTokenAth(accessToken))
                append('"')
            }
            if (nonce != null) {
                append(",\"nonce\":\"")
                append(nonce)
                append('"')
            }
            append('}')
        }
        val signingInput = base64UrlEncode(header.toByteArray(Charsets.UTF_8)) +
            "." +
            base64UrlEncode(payload.toByteArray(Charsets.UTF_8))
        val signature = sign(signingInput.toByteArray(Charsets.US_ASCII))
        if (signature.size != KEY_LENGTH * 2) throw SyncCryptoException("Invalid DPoP signature length")
        val compact = signingInput + "." + base64UrlEncode(signature)
        if (compact.length > DPOP_HEADER_LIMIT) throw SyncCryptoException("DPoP proof is too large")
        return compact
    }

    fun unsignedFixed32(value: BigInteger): ByteArray {
        if (value.signum() < 0) throw SyncCryptoException("Negative EC coordinate")
        return leftPadCoordinate(value.toByteArray())
    }

    fun ecdsaDerToP256Raw(der: ByteArray): ByteArray {
        var offset = 0
        fun need(count: Int) {
            if (count < 0 || offset + count > der.size) throw SyncCryptoException("Invalid ECDSA signature")
        }
        fun readLength(): Int {
            need(1)
            val first = der[offset].toInt() and 0xff
            offset += 1
            if (first and 0x80 == 0) return first
            val octets = first and 0x7f
            if (octets == 0 || octets > 2) throw SyncCryptoException("Invalid ECDSA signature")
            need(octets)
            var length = 0
            repeat(octets) {
                length = (length shl 8) or (der[offset].toInt() and 0xff)
                offset += 1
            }
            return length
        }
        need(1)
        if (der[offset] != 0x30.toByte()) throw SyncCryptoException("Invalid ECDSA signature")
        offset += 1
        val sequenceLength = readLength()
        val sequenceEnd = offset + sequenceLength
        if (sequenceEnd != der.size) throw SyncCryptoException("Invalid ECDSA signature")
        fun readInteger(): ByteArray {
            need(1)
            if (der[offset] != 0x02.toByte()) throw SyncCryptoException("Invalid ECDSA signature")
            offset += 1
            val length = readLength()
            if (length <= 0) throw SyncCryptoException("Invalid ECDSA signature")
            need(length)
            val bytes = der.copyOfRange(offset, offset + length)
            offset += length
            return leftPadCoordinate(bytes)
        }
        val raw = concat(readInteger(), readInteger())
        if (offset != sequenceEnd) throw SyncCryptoException("Invalid ECDSA signature")
        return raw
    }

    fun deviceLabel(raw: String): String {
        val cleaned = raw.trim().filter { it >= ' ' && it != '\u007F' }.trim()
        val base = cleaned.ifEmpty { "Android" }
        val bytes = base.toByteArray(Charsets.UTF_8)
        if (bytes.size <= DEVICE_LABEL_MAX_BYTES) return base
        var end = DEVICE_LABEL_MAX_BYTES
        while (end > 0 && (bytes[end].toInt() and 0xc0) == 0x80) end -= 1
        if (end == 0) return "Android"
        return String(bytes, 0, end, Charsets.UTF_8)
    }

    private fun leftPadCoordinate(bytes: ByteArray): ByteArray {
        val body = if (bytes.size == KEY_LENGTH + 1 && bytes[0] == 0.toByte()) {
            bytes.copyOfRange(1, bytes.size)
        } else {
            bytes
        }
        if (body.isEmpty() || body.size > KEY_LENGTH) throw SyncCryptoException("Invalid P-256 integer")
        if (body.size == KEY_LENGTH) return body
        val out = ByteArray(KEY_LENGTH)
        System.arraycopy(body, 0, out, KEY_LENGTH - body.size, body.size)
        return out
    }

    private fun requireJsonText(text: String, label: String) {
        if (text.isEmpty() || text.any { it < ' ' || it == '"' || it == '\\' || it == '\u007F' }) {
            throw SyncCryptoException("Invalid DPoP $label")
        }
    }

    fun bitsToDigits(bytes: ByteArray, count: Int): IntArray {
        val digits = IntArray(count)
        var outIndex = 0
        var buffer = 0
        var bits = 0
        for (byte in bytes) {
            buffer = (buffer shl 8) or (byte.toInt() and 0xff)
            bits += 8
            while (bits >= 5 && outIndex < count) {
                bits -= 5
                digits[outIndex++] = (buffer ushr bits) and 31
            }
            if (outIndex == count) break
        }
        return digits
    }

    fun packDigits(digits: IntArray): ByteArray {
        val out = ByteArrayOutputStream((digits.size * 5 + 7) / 8)
        var buffer = 0
        var bits = 0
        for (digit in digits) {
            buffer = (buffer shl 5) or (digit and 31)
            bits += 5
            if (bits >= 8) {
                bits -= 8
                out.write((buffer ushr bits) and 0xff)
            }
        }
        if (bits != 0) {
            out.write((buffer shl (8 - bits)) and 0xff)
        }
        return out.toByteArray()
    }

    private fun digitsToChars(digits: IntArray): String {
        val chars = CharArray(digits.size) { CROCKFORD_ALPHABET[digits[it]] }
        return String(chars)
    }

    fun group4(text: String, separator: String = "-"): String {
        val sb = StringBuilder(text.length + text.length / 4)
        for (i in text.indices step 4) {
            if (i > 0) sb.append(separator)
            sb.append(text, i, minOf(i + 4, text.length))
        }
        return sb.toString()
    }

    private fun readDigits(text: String, expectedCount: Int): IntArray {
        val digits = ArrayList<Int>(expectedCount)
        for (rawCh in text.uppercase()) {
            if (rawCh == ' ' || rawCh == '-' || rawCh == '\n' || rawCh == '\r' || rawCh == '\t' || rawCh == '·') {
                continue
            }
            val ch = when (rawCh) {
                'O' -> '0'
                'I', 'L' -> '1'
                else -> rawCh
            }
            val value = CROCKFORD_MAP[ch] ?: throw SyncCryptoException("Invalid code character")
            digits.add(value)
            if (digits.size > expectedCount) throw SyncCryptoException("Code too long")
        }
        if (digits.size != expectedCount) throw SyncCryptoException("Invalid code length")
        return digits.toIntArray()
    }

    private fun encodeCheckedCode(
        bytes: ByteArray,
        bodyChars: Int,
        checkLabel: String,
        checkChars: Int,
        separator: String = "-",
    ): String {
        val body = digitsToChars(bitsToDigits(bytes, bodyChars))
        val checkHash = sha256(frame("yank-sync/1/$checkLabel".toByteArray(Charsets.US_ASCII), bytes))
        val check = digitsToChars(bitsToDigits(checkHash, checkChars))
        return group4(body + check, separator)
    }

    private fun decodeCheckedCode(
        text: String,
        bodyChars: Int,
        checkLabel: String,
        checkChars: Int,
    ): ByteArray {
        val allDigits = readDigits(text, bodyChars + checkChars)
        val payloadDigits = allDigits.copyOfRange(0, bodyChars)
        val checkDigits = allDigits.copyOfRange(bodyChars, bodyChars + checkChars)
        val bytes = packDigits(payloadDigits)
        val checkHash = sha256(frame("yank-sync/1/$checkLabel".toByteArray(Charsets.US_ASCII), bytes))
        val expectedCheck = bitsToDigits(checkHash, checkChars)
        if (!checkDigits.contentEquals(expectedCheck)) {
            throw SyncCryptoException("Invalid code check group")
        }
        return bytes
    }

    fun encodeRecoveryKey(seed: ByteArray): String {
        if (seed.size != SEED_LENGTH) throw SyncCryptoException("Invalid seed length")
        return encodeCheckedCode(seed, 32, "recovery-check", 4)
    }

    fun decodeRecoveryKey(text: String): ByteArray = decodeCheckedCode(text, 32, "recovery-check", 4)

    fun encodePairingCode(commitment: ByteArray, capability: Byte): String {
        if (commitment.size != 13) throw SyncCryptoException("Invalid commitment length")
        requirePairingCapability(capability)
        val body = digitsToChars(bitsToDigits(commitment, 20))
        val capabilityChar = CROCKFORD_ALPHABET[capability.toInt()]
        val checkHash = sha256(pairingCheckInput(commitment, capability))
        val check = digitsToChars(bitsToDigits(checkHash, 4))
        return group4(body + capabilityChar + check)
    }

    fun decodePairingCode(text: String): Pair<ByteArray, Byte> {
        val digits = readDigits(text, PAIRING_CODE_CHARACTERS)
        val commitment = packDigits(digits.copyOfRange(0, 20))
        val capability = digits[20]
        requirePairingCapability(capability.toByte())
        val capabilityByte = capability.toByte()
        val expectedCheck = bitsToDigits(sha256(pairingCheckInput(commitment, capabilityByte)), 4)
        if (!digits.copyOfRange(21, PAIRING_CODE_CHARACTERS).contentEquals(expectedCheck)) {
            throw SyncCryptoException("Invalid code check group")
        }
        return commitment to capabilityByte
    }

    fun encodeConfirmation(
        pairingId: ByteArray,
        serverAddress: String,
        recipientPublicKey: ByteArray,
        mlkemPublicKey: ByteArray = ByteArray(0),
    ): String {
        val hash = sha256(confirmationInput(pairingId, serverAddress, recipientPublicKey, mlkemPublicKey))
        val bits = packDigits(bitsToDigits(hash, 12))
        return encodeCheckedCode(bits, 12, "confirm-check", 1)
    }

    fun pairingCommitment(senderPublicKey: ByteArray, random: ByteArray, capability: Byte): ByteArray {
        requirePairingCapability(capability)
        val hash = sha256(
            frame(
                "yank-sync/1/pairing-commit".toByteArray(Charsets.US_ASCII),
                senderPublicKey,
                random,
                byteArrayOf(capability),
            ),
        )
        return packDigits(bitsToDigits(hash, 20))
    }

    /**
     * Only the ML-KEM, pairing 2 and scanned-code bits are known, and the scanned-code bit needs the
     * pairing 2 bit. A code with any other bit is not one this app can use.
     */
    private fun requirePairingCapability(capability: Byte) {
        if (capability.toInt() and PAIRING_VALID_CAPABILITY_MASK.inv() != 0 ||
            (isScannedCode(capability) && !isPairing2(capability))
        ) {
            throw SyncCryptoException("Invalid pairing capability")
        }
    }

    /** A code that a new device shows for an existing device to scan. */
    fun isScannedCode(capability: Byte): Boolean = capability.toInt() and PAIRING_SCANNED_CAPABILITY.toInt() != 0

    fun isPairing2(capability: Byte): Boolean = capability.toInt() and PAIRING_V2_CAPABILITY.toInt() != 0

    private fun isHybrid(capability: Byte): Boolean = capability.toInt() and SyncPostQuantum.HYBRID_CAPABILITY.toInt() != 0

    private fun pairingCheckInput(commitment: ByteArray, capability: Byte): ByteArray {
        return frame(
            "yank-sync/1/pairing-check".toByteArray(Charsets.US_ASCII),
            commitment,
            byteArrayOf(capability),
        )
    }

    private fun confirmationInput(
        pairingId: ByteArray,
        serverAddress: String,
        recipientPublicKey: ByteArray,
        mlkemPublicKey: ByteArray,
    ): ByteArray {
        val server = serverAddress.toByteArray(Charsets.US_ASCII)
        return if (mlkemPublicKey.isEmpty()) {
            frame(
                "yank-sync/1/pairing-confirm".toByteArray(Charsets.US_ASCII),
                pairingId,
                server,
                recipientPublicKey,
            )
        } else {
            frame(
                "yank-sync/1/pairing-confirm-pq".toByteArray(Charsets.US_ASCII),
                pairingId,
                server,
                recipientPublicKey,
                mlkemPublicKey,
            )
        }
    }

    fun derivePairingKeys(commitment: ByteArray): PairingKeys {
        val salt = "yank-sync/1/pairing".toByteArray(Charsets.US_ASCII)
        val prk = hkdfExtract(salt, commitment)
        return PairingKeys(
            pairingId = hkdfExpand(prk, frame("yank-sync/1/pairing-id".toByteArray(Charsets.US_ASCII)), ID_LENGTH),
            requestKey = hkdfExpand(prk, frame("yank-sync/1/pairing-request-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH),
            responseKey = hkdfExpand(prk, frame("yank-sync/1/pairing-response-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH),
            ackKey = hkdfExpand(prk, frame("yank-sync/1/pairing-ack-envelope-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH),
        )
    }

    private fun hpkeLabeledExtract(suiteId: ByteArray, salt: ByteArray, label: String, ikm: ByteArray): ByteArray {
        val labeledIkm = concat(HPKE_PREFIX, suiteId, label.toByteArray(Charsets.US_ASCII), ikm)
        try {
            return hkdfExtract(salt, labeledIkm)
        } finally {
            labeledIkm.fill(0)
        }
    }

    private fun hpkeLabeledExpand(
        suiteId: ByteArray,
        prk: ByteArray,
        label: String,
        info: ByteArray,
        length: Int,
    ): ByteArray {
        val labeledInfo = concat(u16be(length), HPKE_PREFIX, suiteId, label.toByteArray(Charsets.US_ASCII), info)
        return hkdfExpand(prk, labeledInfo, length)
    }

    private fun hpkeKemExtractAndExpand(dh: ByteArray, kemContext: ByteArray): ByteArray {
        val eaePrk = hpkeLabeledExtract(KEM_SUITE_ID, ByteArray(0), "eae_prk", dh)
        try {
            return hpkeLabeledExpand(KEM_SUITE_ID, eaePrk, "shared_secret", kemContext, KEY_LENGTH)
        } finally {
            eaePrk.fill(0)
        }
    }

    private class HpkeSchedule(
        val key: ByteArray,
        val baseNonce: ByteArray,
        val exporterSecret: ByteArray,
    )

    private fun hpkeKeySchedule(mode: Byte, sharedSecret: ByteArray, info: ByteArray): HpkeSchedule {
        val pskIdHash = hpkeLabeledExtract(HPKE_SUITE_ID, ByteArray(0), "psk_id_hash", ByteArray(0))
        val infoHash = hpkeLabeledExtract(HPKE_SUITE_ID, ByteArray(0), "info_hash", info)
        val context = concat(byteArrayOf(mode), pskIdHash, infoHash)
        val secret = hpkeLabeledExtract(HPKE_SUITE_ID, sharedSecret, "secret", ByteArray(0))
        var key: ByteArray? = null
        var baseNonce: ByteArray? = null
        var exporterSecret: ByteArray? = null
        var published = false
        try {
            val derivedKey = hpkeLabeledExpand(HPKE_SUITE_ID, secret, "key", context, KEY_LENGTH)
            key = derivedKey
            val derivedNonce = hpkeLabeledExpand(HPKE_SUITE_ID, secret, "base_nonce", context, GCM_NONCE_LENGTH)
            baseNonce = derivedNonce
            val derivedExporter = hpkeLabeledExpand(HPKE_SUITE_ID, secret, "exp", context, KEY_LENGTH)
            exporterSecret = derivedExporter
            published = true
            return HpkeSchedule(derivedKey, derivedNonce, derivedExporter)
        } finally {
            secret.fill(0)
            if (!published) {
                key?.fill(0)
                baseNonce?.fill(0)
                exporterSecret?.fill(0)
            }
        }
    }

    private fun hpkeExport(exporterSecret: ByteArray, context: ByteArray): ByteArray {
        return hpkeLabeledExpand(HPKE_SUITE_ID, exporterSecret, "sec", context, KEY_LENGTH)
    }

    fun hpkeAuthSeal(
        plaintext: ByteArray,
        recipientPublicKey: ByteArray,
        senderPrivateKey: ByteArray,
        info: ByteArray,
        aad: ByteArray = ByteArray(0),
        ephemeralPrivateKey: ByteArray = x25519GeneratePrivateKey(),
    ): ByteArray {
        val senderPublicKey = x25519PublicFromPrivate(senderPrivateKey)
        val enc = x25519PublicFromPrivate(ephemeralPrivateKey)
        var dhE: ByteArray? = null
        var dhS: ByteArray? = null
        var dh: ByteArray? = null
        var sharedSecret: ByteArray? = null
        var schedule: HpkeSchedule? = null
        try {
            dhE = x25519SharedSecret(ephemeralPrivateKey, recipientPublicKey)
            dhS = x25519SharedSecret(senderPrivateKey, recipientPublicKey)
            dh = concat(dhE, dhS)
            val kemContext = concat(enc, recipientPublicKey, senderPublicKey)
            sharedSecret = hpkeKemExtractAndExpand(dh, kemContext)
            schedule = hpkeKeySchedule(HPKE_MODE_AUTH, sharedSecret, info)
            return concat(enc, aesGcmSeal(schedule.key, schedule.baseNonce, plaintext, aad))
        } finally {
            dhE?.fill(0)
            dhS?.fill(0)
            dh?.fill(0)
            sharedSecret?.fill(0)
            schedule?.key?.fill(0)
            schedule?.baseNonce?.fill(0)
            schedule?.exporterSecret?.fill(0)
        }
    }

    fun hpkeAuthOpen(
        sealed: ByteArray,
        recipientPrivateKey: ByteArray,
        senderPublicKey: ByteArray,
        info: ByteArray,
        aad: ByteArray = ByteArray(0),
    ): ByteArray {
        if (sealed.size < KEY_LENGTH + GCM_TAG_LENGTH) throw SyncCryptoException("Invalid HPKE payload length")
        val recipientPublicKey = x25519PublicFromPrivate(recipientPrivateKey)
        val enc = sealed.copyOfRange(0, KEY_LENGTH)
        val ciphertext = sealed.copyOfRange(KEY_LENGTH, sealed.size)
        var dhE: ByteArray? = null
        var dhS: ByteArray? = null
        var dh: ByteArray? = null
        var sharedSecret: ByteArray? = null
        var schedule: HpkeSchedule? = null
        try {
            dhE = x25519SharedSecret(recipientPrivateKey, enc)
            dhS = x25519SharedSecret(recipientPrivateKey, senderPublicKey)
            dh = concat(dhE, dhS)
            val kemContext = concat(enc, recipientPublicKey, senderPublicKey)
            sharedSecret = hpkeKemExtractAndExpand(dh, kemContext)
            schedule = hpkeKeySchedule(HPKE_MODE_AUTH, sharedSecret, info)
            return aesGcmOpen(schedule.key, schedule.baseNonce, ciphertext, aad)
        } finally {
            dhE?.fill(0)
            dhS?.fill(0)
            dh?.fill(0)
            sharedSecret?.fill(0)
            schedule?.key?.fill(0)
            schedule?.baseNonce?.fill(0)
            schedule?.exporterSecret?.fill(0)
        }
    }

    fun hpkeBaseOpen(
        enc: ByteArray,
        ciphertext: ByteArray,
        recipientPrivateKey: ByteArray,
        info: ByteArray,
        aad: ByteArray = ByteArray(0),
    ): ByteArray {
        if (enc.size != KEY_LENGTH || ciphertext.size < GCM_TAG_LENGTH) {
            throw SyncCryptoException("Invalid HPKE base payload")
        }
        val recipientPublicKey = x25519PublicFromPrivate(recipientPrivateKey)
        var dh: ByteArray? = null
        var sharedSecret: ByteArray? = null
        var schedule: HpkeSchedule? = null
        try {
            dh = x25519SharedSecret(recipientPrivateKey, enc)
            val kemContext = concat(enc, recipientPublicKey)
            sharedSecret = hpkeKemExtractAndExpand(dh, kemContext)
            schedule = hpkeKeySchedule(HPKE_MODE_BASE, sharedSecret, info)
            return aesGcmOpen(schedule.key, schedule.baseNonce, ciphertext, aad)
        } finally {
            dh?.fill(0)
            sharedSecret?.fill(0)
            schedule?.key?.fill(0)
            schedule?.baseNonce?.fill(0)
            schedule?.exporterSecret?.fill(0)
        }
    }

    fun recoveryKeys(recovery: ByteArray): RecoveryKeys {
        if (recovery.size != SEED_LENGTH) throw SyncCryptoException("Invalid recovery key length")
        val prk = hkdfExtract("yank-sync/1/recovery".toByteArray(Charsets.US_ASCII), recovery)
        val sealPrivateKey = hkdfExpand(prk, frame("yank-sync/1/recovery-seal-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH)
        return RecoveryKeys(
            handle = hkdfExpand(prk, frame("yank-sync/1/recovery-handle".toByteArray(Charsets.US_ASCII)), RECOVERY_HANDLE_LENGTH),
            sealPrivateKey = sealPrivateKey,
            sealPublicKey = x25519PublicFromPrivate(sealPrivateKey),
            authorityKey = hkdfExpand(prk, frame("yank-sync/1/recovery-authority-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH),
        )
    }

    private fun recoveryBlobInfo(handle: ByteArray): ByteArray =
        frame("yank-sync/1/recovery-blob".toByteArray(Charsets.US_ASCII), handle)

    /**
     * The mac with which the account's data key vouches for its recovery data, so the server cannot swap in a
     * seal key of its own. It is made again under the new data key at every rotation.
     */
    fun recoveryMac(dataKey: ByteArray, accountId: ByteArray, handle: ByteArray, authorityPublicKey: ByteArray, sealPublicKey: ByteArray): ByteArray =
        hmacSha256(
            dataKey,
            frame("yank-sync/1/recovery-mac".toByteArray(Charsets.US_ASCII), accountId, handle, authorityPublicKey, sealPublicKey),
        )

    /**
     * The key chain sealed to a recovery seal public key: the public key of a fresh sender pair, then an HPKE
     * authenticated seal. Any device can make one, because only the public key is needed; only the person's
     * recovery key opens it.
     */
    fun sealRecoveryBlob(
        chain: ByteArray,
        handle: ByteArray,
        sealPublicKey: ByteArray,
        senderPrivateKey: ByteArray = x25519GeneratePrivateKey(),
    ): ByteArray {
        if (!isKeyChainSize(chain.size)) throw SyncCryptoException("Invalid key chain length")
        val info = recoveryBlobInfo(handle)
        return concat(
            x25519PublicFromPrivate(senderPrivateKey),
            hpkeAuthSeal(
                plaintext = chain,
                recipientPublicKey = sealPublicKey,
                senderPrivateKey = senderPrivateKey,
                info = info,
                aad = info,
            ),
        )
    }

    fun openRecoveryBlob(blob: ByteArray, keys: RecoveryKeys): ByteArray {
        if (blob.size < KEY_LENGTH + KEY_LENGTH + SEED_LENGTH + GCM_TAG_LENGTH) throw SyncCryptoException("Invalid recovery blob length")
        val info = recoveryBlobInfo(keys.handle)
        val chain = hpkeAuthOpen(
            sealed = blob.copyOfRange(KEY_LENGTH, blob.size),
            recipientPrivateKey = keys.sealPrivateKey,
            senderPublicKey = blob.copyOfRange(0, KEY_LENGTH),
            info = info,
            aad = info,
        )
        if (!isKeyChainSize(chain.size)) throw SyncCryptoException("Invalid key chain length")
        return chain
    }

    /** Names a device in the server's device list, so its entry in the encrypted device list can be matched to it. */
    fun deviceRef(deviceId: ByteArray): ByteArray =
        sha256(frame("yank-sync/1/device-ref".toByteArray(Charsets.US_ASCII), deviceId))

    /** The device's wrap key pair, derived from a secret that the device keeps in its protected storage. */
    fun deviceWrapKeys(secret: ByteArray): DeviceWrapKeys {
        if (secret.size != SEED_LENGTH) throw SyncCryptoException("Invalid wrap secret length")
        val prk = hkdfExtract("yank-sync/1/device-wrap".toByteArray(Charsets.US_ASCII), secret)
        val privateKey = hkdfExpand(prk, frame("yank-sync/1/device-wrap-key".toByteArray(Charsets.US_ASCII)), KEY_LENGTH)
        return DeviceWrapKeys(privateKey, x25519PublicFromPrivate(privateKey))
    }

    /** The mac with which an approving device vouches for another device's wrap key. The server never holds the data key. */
    fun deviceMac(
        dataKey: ByteArray,
        accountId: ByteArray,
        thumbprint: ByteArray,
        wrapKey: ByteArray,
        name: String,
        kind: String,
    ): ByteArray = hmacSha256(
        dataKey,
        frame(
            "yank-sync/1/device-mac".toByteArray(Charsets.US_ASCII),
            accountId,
            thumbprint,
            wrapKey,
            name.toByteArray(Charsets.UTF_8),
            kind.toByteArray(Charsets.UTF_8),
        ),
    )

    private fun keyWrapInfo(accountId: ByteArray, epoch: Int, recipient: ByteArray, sender: ByteArray): ByteArray = frame(
        "yank-sync/1/key-wrap".toByteArray(Charsets.US_ASCII),
        accountId,
        u32be(epoch),
        recipient,
        sender,
    )

    /** The whole key chain of [epoch], sealed to one device by the device that rotated the key. */
    fun sealKeyWrap(chain: ByteArray, epoch: Int, accountId: ByteArray, recipient: ByteArray, sender: DeviceWrapKeys): ByteArray {
        if (epoch < 1 || !isKeyChainSize(chain.size) || chain.size != SEED_LENGTH * keysInChain(epoch)) {
            throw SyncCryptoException("Invalid key chain length")
        }
        val info = keyWrapInfo(accountId, epoch, recipient, sender.publicKey)
        return hpkeAuthSeal(
            plaintext = frame(u32be(epoch), chain),
            recipientPublicKey = recipient,
            senderPrivateKey = sender.privateKey,
            info = info,
            aad = info,
        )
    }

    /** Opens a wrap and returns the whole chain it carries; the caller checks how that chain relates to the one it holds. */
    fun openKeyWrap(wrapped: ByteArray, epoch: Int, accountId: ByteArray, recipient: DeviceWrapKeys, sender: ByteArray): ByteArray {
        val info = keyWrapInfo(accountId, epoch, recipient.publicKey, sender)
        val plain = hpkeAuthOpen(
            sealed = wrapped,
            recipientPrivateKey = recipient.privateKey,
            senderPublicKey = sender,
            info = info,
            aad = info,
        )
        val fields = readFrame(plain, 2)
        val chain = fields[1]
        if (epoch < 1 || fields[0].size != EPOCH_LENGTH || readU32be(fields[0], 0) != epoch ||
            !isKeyChainSize(chain.size) || chain.size != SEED_LENGTH * keysInChain(epoch)
        ) {
            throw SyncCryptoException("Invalid key wrap")
        }
        return chain
    }

    fun createPairingOffer(
        serverAddress: String,
        nowSeconds: Long,
        pairing2: Boolean,
        senderPrivateKey: ByteArray = x25519GeneratePrivateKey(),
        random: ByteArray = randomBytes(ID_LENGTH),
    ): PairingOffer {
        val hybridBit = if (SyncPostQuantum.mlkemWorks) SyncPostQuantum.HYBRID_CAPABILITY.toInt() else 0
        val pairing2Bit = if (pairing2) PAIRING_V2_CAPABILITY.toInt() else 0
        val capability = (hybridBit or pairing2Bit).toByte()
        val senderPublicKey = x25519PublicFromPrivate(senderPrivateKey)
        val commitment = pairingCommitment(senderPublicKey, random, capability)
        val code = encodePairingCode(commitment, capability)
        val keys = derivePairingKeys(commitment)
        return PairingOffer(
            senderPrivateKey = senderPrivateKey,
            senderPublicKey = senderPublicKey,
            random = random,
            commitment = commitment,
            pairingCode = code,
            pairingKeys = keys,
            serverAddress = serverAddress,
            expiresAt = nowSeconds + PAIRING_WINDOW_SECONDS,
            capability = capability,
        )
    }

    /**
     * The offer of an existing device that scanned the code a new device shows. The code commits to the
     * new device's key, so this device's key pair and random bytes are fresh and not part of the code.
     */
    fun createScannedOffer(
        code: String,
        serverAddress: String,
        nowSeconds: Long,
        senderPrivateKey: ByteArray = x25519GeneratePrivateKey(),
        random: ByteArray = randomBytes(ID_LENGTH),
    ): PairingOffer {
        val (commitment, capability) = decodePairingCode(code)
        if (!isScannedCode(capability)) throw SyncCryptoException("Invalid pairing capability")
        return PairingOffer(
            senderPrivateKey = senderPrivateKey,
            senderPublicKey = x25519PublicFromPrivate(senderPrivateKey),
            random = random,
            commitment = commitment,
            pairingCode = encodePairingCode(commitment, capability),
            pairingKeys = derivePairingKeys(commitment),
            serverAddress = serverAddress,
            expiresAt = nowSeconds + PAIRING_WINDOW_SECONDS,
            capability = capability,
        )
    }

    fun createPairingRequest(
        code: String,
        serverAddress: String,
        nowSeconds: Long,
        recipientPrivateKey: ByteArray = x25519GeneratePrivateKey(),
        nonce: ByteArray = randomBytes(GCM_NONCE_LENGTH),
    ): PairingRequestState = startPairingRequest(code, serverAddress, nowSeconds, recipientPrivateKey, pairing2 = false) {
            keys, recipientPublicKey, mlkemPublicKey ->
        val message = sealPairingRequest(recipientPublicKey, mlkemPublicKey, keys, serverAddress, nonce)
        message to encodeConfirmation(keys.pairingId, serverAddress, recipientPublicKey, mlkemPublicKey)
    }

    /** The hello of pairing 2: the guest's keys, the thumbprint of its DPoP key, its platform, its name and its wrap key. */
    fun createPairingHello(
        code: String,
        serverAddress: String,
        nowSeconds: Long,
        thumbprint: ByteArray,
        platform: String,
        name: String,
        wrapKey: ByteArray,
        recipientPrivateKey: ByteArray = x25519GeneratePrivateKey(),
        nonce: ByteArray = randomBytes(GCM_NONCE_LENGTH),
    ): PairingRequestState = startPairingRequest(code, serverAddress, nowSeconds, recipientPrivateKey, pairing2 = true) {
            keys, recipientPublicKey, mlkemPublicKey ->
        val plaintext = frame(
            recipientPublicKey,
            mlkemPublicKey,
            thumbprint,
            platform.toByteArray(Charsets.UTF_8),
            name.toByteArray(Charsets.UTF_8),
            wrapKey,
        )
        val aad = frame(
            "yank-sync/1/pairing-hello".toByteArray(Charsets.US_ASCII),
            keys.pairingId,
            serverAddress.toByteArray(Charsets.US_ASCII),
        )
        concat(byteArrayOf(PROTOCOL_VERSION), nonce, aesGcmSeal(keys.requestKey, nonce, plaintext, aad)) to ""
    }

    /** [seal] returns the message to post and the typed confirmation, which is empty in pairing 2. */
    private fun startPairingRequest(
        code: String,
        serverAddress: String,
        nowSeconds: Long,
        recipientPrivateKey: ByteArray,
        pairing2: Boolean,
        seal: (PairingKeys, ByteArray, ByteArray) -> Pair<ByteArray, String>,
    ): PairingRequestState {
        val (commitment, capability) = decodePairingCode(code)
        if (isPairing2(capability) != pairing2 || isScannedCode(capability)) {
            throw SyncCryptoException("Invalid pairing capability")
        }
        val keys = derivePairingKeys(commitment)
        val recipientPublicKey = x25519PublicFromPrivate(recipientPrivateKey)
        val mlkemSeed = if (isHybrid(capability) && SyncPostQuantum.mlkemWorks) {
            SyncPostQuantum.generateMlkemSeed()
        } else {
            ByteArray(0)
        }
        val mlkemPublicKey = if (mlkemSeed.isEmpty()) ByteArray(0) else SyncPostQuantum.mlkemPublicKey(mlkemSeed)
        val (message, confirmation) = seal(keys, recipientPublicKey, mlkemPublicKey)
        return PairingRequestState(
            pairingId = keys.pairingId,
            pairingIdHex = hexEncode(keys.pairingId),
            message = message,
            requestHash = sha256(message),
            confirmation = confirmation,
            confirmationSpaced = confirmation.replace('-', ' '),
            expiresAt = nowSeconds + PAIRING_WINDOW_SECONDS,
            serverAddress = serverAddress,
            recipientPrivateKey = recipientPrivateKey,
            recipientPublicKey = recipientPublicKey,
            commitment = commitment,
            requestKey = keys.requestKey,
            responseKey = keys.responseKey,
            capability = capability,
            mlkemSeed = mlkemSeed,
            mlkemPublicKey = mlkemPublicKey,
        )
    }

    /** Opens a hello posted to this offer's code. Anything else in the mailbox throws. */
    fun openPairingHello(offer: PairingOffer, message: ByteArray): PairingHello {
        val aad = frame(
            "yank-sync/1/pairing-hello".toByteArray(Charsets.US_ASCII),
            offer.pairingKeys.pairingId,
            offer.serverAddress.toByteArray(Charsets.US_ASCII),
        )
        val scanned = isScannedCode(offer.capability)
        val fields = readFrame(
            openPairingEnvelope(message, offer.pairingKeys.requestKey, aad),
            if (scanned) PAIRING_SCANNED_HELLO_FIELDS else PAIRING_HELLO_FIELDS,
        )
        val publicKey = fields[0]
        if (scanned &&
            (fields[6].size != ID_LENGTH ||
                !MessageDigest.isEqual(pairingCommitment(publicKey, fields[6], offer.capability), offer.commitment))
        ) {
            throw SyncCryptoException("Invalid pairing hello")
        }
        val mlkemPublicKey = fields[1]
        val thumbprint = fields[2]
        val mlkemAllowed = mlkemPublicKey.size == SyncPostQuantum.MLKEM_PUBLIC_SIZE &&
            isHybrid(offer.capability) &&
            SyncPostQuantum.mlkemWorks
        if (publicKey.size != KEY_LENGTH || thumbprint.size != HASH_LENGTH || fields[5].size != KEY_LENGTH ||
            (mlkemPublicKey.isNotEmpty() && !mlkemAllowed) ||
            fields[3].size !in 1..PAIRING_PLATFORM_MAX_BYTES ||
            fields[4].size !in 1..DEVICE_LABEL_MAX_BYTES ||
            hasControlByte(fields[4])
        ) {
            throw SyncCryptoException("Invalid pairing hello")
        }
        return PairingHello(
            message = message,
            requestHash = sha256(message),
            publicKey = publicKey,
            mlkemPublicKey = mlkemPublicKey,
            thumbprint = thumbprint,
            wrapKey = fields[5],
            name = decodeUtf8(fields[4]),
            platform = decodeUtf8(fields[3]),
        )
    }

    /** The host's answer to the hello the person picked, and the digits it shows beside it. */
    fun createPairingAck(
        offer: PairingOffer,
        hello: PairingHello,
        nonce: ByteArray = randomBytes(GCM_NONCE_LENGTH),
    ): PairingAck {
        val secret = x25519SharedSecret(offer.senderPrivateKey, hello.publicKey)
        val transcript = pairingTranscript(
            pairingId = offer.pairingKeys.pairingId,
            serverAddress = offer.serverAddress,
            hostPublicKey = offer.senderPublicKey,
            guestPublicKey = hello.publicKey,
            mlkemPublicKey = hello.mlkemPublicKey,
            requestHash = hello.requestHash,
            capability = offer.capability,
        )
        val proof = pairingProof(secret, transcript)
        val aad = frame(
            "yank-sync/1/pairing-ack".toByteArray(Charsets.US_ASCII),
            offer.pairingKeys.pairingId,
            offer.serverAddress.toByteArray(Charsets.US_ASCII),
            hello.requestHash,
        )
        val sealed = aesGcmSeal(offer.pairingKeys.ackKey, nonce, frame(offer.senderPublicKey, offer.random, proof.mac), aad)
        return PairingAck(message = concat(byteArrayOf(PROTOCOL_VERSION), nonce, sealed), digits = proof.digits)
    }

    /**
     * The digits for the guest once the mailbox holds the host's answer to its hello, or null while no
     * answer is there. An answer from a key that the code does not name, or with a wrong proof, throws.
     */
    fun openPairingAck(request: PairingRequestState, responses: List<ByteArray>): String? {
        val aad = frame(
            "yank-sync/1/pairing-ack".toByteArray(Charsets.US_ASCII),
            request.pairingId,
            request.serverAddress.toByteArray(Charsets.US_ASCII),
            request.requestHash,
        )
        val ackKey = derivePairingKeys(request.commitment).ackKey
        for (message in responses) {
            val payload = try {
                openPairingEnvelope(message, ackKey, aad)
            } catch (notAnAck: SyncCryptoException) {
                continue
            }
            val fields = unframe(payload, intArrayOf(KEY_LENGTH, ID_LENGTH, HASH_LENGTH))
            if (!MessageDigest.isEqual(pairingCommitment(fields[0], fields[1], request.capability), request.commitment)) {
                throw SyncCryptoException("Sender key does not match pairing code")
            }
            val transcript = pairingTranscript(
                pairingId = request.pairingId,
                serverAddress = request.serverAddress,
                hostPublicKey = fields[0],
                guestPublicKey = request.recipientPublicKey,
                mlkemPublicKey = request.mlkemPublicKey,
                requestHash = request.requestHash,
                capability = request.capability,
            )
            val proof = pairingProof(x25519SharedSecret(request.recipientPrivateKey, fields[0]), transcript)
            if (!MessageDigest.isEqual(proof.mac, fields[2])) {
                throw SyncCryptoException("The other device did not prove it holds the code")
            }
            return proof.digits
        }
        return null
    }

    private class PairingProof(val mac: ByteArray, val digits: String)

    private fun pairingTranscript(
        pairingId: ByteArray,
        serverAddress: String,
        hostPublicKey: ByteArray,
        guestPublicKey: ByteArray,
        mlkemPublicKey: ByteArray,
        requestHash: ByteArray,
        capability: Byte,
    ): ByteArray = frame(
        "yank-sync/1/pairing-transcript".toByteArray(Charsets.US_ASCII),
        pairingId,
        serverAddress.toByteArray(Charsets.US_ASCII),
        hostPublicKey,
        guestPublicKey,
        mlkemPublicKey,
        requestHash,
        byteArrayOf(capability),
    )

    private fun pairingProof(secret: ByteArray, transcript: ByteArray): PairingProof {
        val prk = hkdfExtract("yank-sync/1/pairing-ack".toByteArray(Charsets.US_ASCII), secret)
        val macKey = hkdfExpand(prk, frame("yank-sync/1/pairing-ack-key".toByteArray(Charsets.US_ASCII), transcript), KEY_LENGTH)
        val mac = hkdfExtract(macKey, frame("yank-sync/1/pairing-ack-mac".toByteArray(Charsets.US_ASCII), transcript))
        val checkBytes = hkdfExpand(
            prk,
            frame("yank-sync/1/pairing-check-digits".toByteArray(Charsets.US_ASCII), transcript),
            PAIRING_CHECK_BYTES,
        )
        val number = (readU32be(checkBytes, 0).toLong() and UINT32_MASK) % PAIRING_CHECK_MODULUS
        return PairingProof(mac, number.toString().padStart(PAIRING_CHECK_DIGITS, '0'))
    }

    /** Splits `count` length-prefixed fields of any size and refuses anything left over. */
    private fun readFrame(bytes: ByteArray, count: Int): List<ByteArray> {
        var offset = 0
        val fields = ArrayList<ByteArray>(count)
        repeat(count) {
            if (offset + 4 > bytes.size) throw SyncCryptoException("Truncated framed length")
            val length = readU32be(bytes, offset)
            offset += 4
            if (length < 0 || offset + length > bytes.size) throw SyncCryptoException("Truncated framed field")
            fields.add(bytes.copyOfRange(offset, offset + length))
            offset += length
        }
        if (offset != bytes.size) throw SyncCryptoException("Trailing bytes in framed payload")
        return fields
    }

    /** True when UTF-8 text holds a control character: a byte below 0x20 or 0x7f, which no multi-byte character uses. */
    private fun hasControlByte(bytes: ByteArray): Boolean =
        bytes.any { byte ->
            val value = byte.toInt() and BYTE_MASK
            value < CONTROL_LIMIT || value == DELETE_BYTE
        }

    private fun decodeUtf8(bytes: ByteArray): String = try {
        Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(bytes))
            .toString()
    } catch (error: CharacterCodingException) {
        throw SyncCryptoException("Invalid text in pairing message", error)
    }

    fun openPairingRequest(offer: PairingOffer, requestBytes: ByteArray): OpenedPairingRequest {
        if (requestBytes.isEmpty() || requestBytes[0] != PROTOCOL_VERSION) {
            throw SyncCryptoException("Invalid pairing request")
        }
        val (recipientPublicKey, mlkemPublicKey) = when (requestBytes.size) {
            CLASSICAL_REQUEST_SIZE -> {
                val publicKey = openPairingEnvelope(requestBytes, offer.pairingKeys.requestKey, frame(
                    "yank-sync/1/pairing-request".toByteArray(Charsets.US_ASCII),
                    offer.pairingKeys.pairingId,
                    offer.serverAddress.toByteArray(Charsets.US_ASCII),
                ))
                if (publicKey.size != KEY_LENGTH) throw SyncCryptoException("Invalid recipient public key")
                publicKey to ByteArray(0)
            }
            HYBRID_REQUEST_SIZE -> {
                if (!isHybrid(offer.capability) || !SyncPostQuantum.mlkemWorks) {
                    throw SyncCryptoException("Invalid pairing request")
                }
                val plaintext = openPairingEnvelope(requestBytes, offer.pairingKeys.requestKey, frame(
                    "yank-sync/1/pairing-request-pq".toByteArray(Charsets.US_ASCII),
                    offer.pairingKeys.pairingId,
                    offer.serverAddress.toByteArray(Charsets.US_ASCII),
                ))
                val fields = unframe(plaintext, intArrayOf(KEY_LENGTH, SyncPostQuantum.MLKEM_PUBLIC_SIZE))
                fields[0] to fields[1]
            }
            else -> throw SyncCryptoException("Invalid pairing request length")
        }
        val confirmation = encodeConfirmation(
            offer.pairingKeys.pairingId,
            offer.serverAddress,
            recipientPublicKey,
            mlkemPublicKey,
        )
        return OpenedPairingRequest(recipientPublicKey, mlkemPublicKey, confirmation)
    }

    fun createPairingResponse(
        offer: PairingOffer,
        seed: ByteArray,
        recipientPublicKey: ByteArray,
        mlkemPublicKey: ByteArray,
        requestHash: ByteArray,
        nonce: ByteArray = randomBytes(GCM_NONCE_LENGTH),
        ephemeralPrivateKey: ByteArray = x25519GeneratePrivateKey(),
    ): ByteArray {
        if (!isKeyChainSize(seed.size)) throw SyncCryptoException("Invalid key chain length")
        val sealed = if (mlkemPublicKey.isEmpty()) {
            val info = frame(
                "yank-sync/1/pairing-seed".toByteArray(Charsets.US_ASCII),
                offer.pairingKeys.pairingId,
                offer.serverAddress.toByteArray(Charsets.US_ASCII),
                recipientPublicKey,
                offer.senderPublicKey,
                requestHash,
            )
            hpkeAuthSeal(
                plaintext = frame(seed, u64be(offer.expiresAt)),
                recipientPublicKey = recipientPublicKey,
                senderPrivateKey = offer.senderPrivateKey,
                info = info,
                aad = ByteArray(0),
                ephemeralPrivateKey = ephemeralPrivateKey,
            )
        } else {
            sealHybridPairing(offer, seed, recipientPublicKey, mlkemPublicKey, requestHash, ephemeralPrivateKey)
        }
        val responsePlaintext = frame(offer.senderPublicKey, offer.random, sealed)
        val aad = frame(
            "yank-sync/1/pairing-response".toByteArray(Charsets.US_ASCII),
            offer.pairingKeys.pairingId,
            offer.serverAddress.toByteArray(Charsets.US_ASCII),
            recipientPublicKey,
            requestHash,
        )
        val ct = aesGcmSeal(offer.pairingKeys.responseKey, nonce, responsePlaintext, aad)
        return concat(byteArrayOf(PROTOCOL_VERSION), nonce, ct)
    }

    fun openPairingResponse(
        responseBytes: ByteArray,
        request: PairingRequestState,
        nowSeconds: Long,
    ): ByteArray {
        if (nowSeconds >= request.expiresAt) throw SyncCryptoException("Pairing expired")
        if (responseBytes.size < 1 + GCM_NONCE_LENGTH + GCM_TAG_LENGTH || responseBytes[0] != PROTOCOL_VERSION) {
            throw SyncCryptoException("Invalid pairing response")
        }
        val nonce = responseBytes.copyOfRange(1, 1 + GCM_NONCE_LENGTH)
        val ct = responseBytes.copyOfRange(1 + GCM_NONCE_LENGTH, responseBytes.size)
        val aad = frame(
            "yank-sync/1/pairing-response".toByteArray(Charsets.US_ASCII),
            request.pairingId,
            request.serverAddress.toByteArray(Charsets.US_ASCII),
            request.recipientPublicKey,
            request.requestHash,
        )
        val payload = aesGcmOpen(request.responseKey, nonce, ct, aad)
        return if (request.mlkemPublicKey.isEmpty()) {
            openClassicalPairingSeed(payload, request, nowSeconds)
        } else {
            openHybridPairingSeed(payload, request, nowSeconds)
        }
    }

    private fun sealPairingRequest(
        recipientPublicKey: ByteArray,
        mlkemPublicKey: ByteArray,
        keys: PairingKeys,
        serverAddress: String,
        nonce: ByteArray,
    ): ByteArray {
        val server = serverAddress.toByteArray(Charsets.US_ASCII)
        val (plaintext, label) = if (mlkemPublicKey.isEmpty()) {
            recipientPublicKey to "yank-sync/1/pairing-request"
        } else {
            frame(recipientPublicKey, mlkemPublicKey) to "yank-sync/1/pairing-request-pq"
        }
        val aad = frame(label.toByteArray(Charsets.US_ASCII), keys.pairingId, server)
        val ct = aesGcmSeal(keys.requestKey, nonce, plaintext, aad)
        return concat(byteArrayOf(PROTOCOL_VERSION), nonce, ct)
    }

    private fun openPairingEnvelope(message: ByteArray, key: ByteArray, aad: ByteArray): ByteArray {
        if (message.size < 1 + GCM_NONCE_LENGTH + GCM_TAG_LENGTH || message[0] != PROTOCOL_VERSION) {
            throw SyncCryptoException("Invalid pairing request")
        }
        val nonce = message.copyOfRange(1, 1 + GCM_NONCE_LENGTH)
        val ct = message.copyOfRange(1 + GCM_NONCE_LENGTH, message.size)
        return aesGcmOpen(key, nonce, ct, aad)
    }

    private fun sealHybridPairing(
        offer: PairingOffer,
        seed: ByteArray,
        recipientPublicKey: ByteArray,
        mlkemPublicKey: ByteArray,
        requestHash: ByteArray,
        ephemeralPrivateKey: ByteArray,
    ): ByteArray {
        if (!isHybrid(offer.capability) ||
            !SyncPostQuantum.mlkemWorks ||
            mlkemPublicKey.size != SyncPostQuantum.MLKEM_PUBLIC_SIZE
        ) {
            throw SyncCryptoException("ML-KEM is unavailable")
        }
        val info = frame(
            "yank-sync/1/pairing-pq".toByteArray(Charsets.US_ASCII),
            offer.pairingKeys.pairingId,
            offer.serverAddress.toByteArray(Charsets.US_ASCII),
            recipientPublicKey,
            offer.senderPublicKey,
            mlkemPublicKey,
            requestHash,
        )
        val (enc, exporter) = hpkeAuthenticatedExport(
            recipientPublicKey = recipientPublicKey,
            senderPrivateKey = offer.senderPrivateKey,
            info = info,
            ephemeralPrivateKey = ephemeralPrivateKey,
        )
        var mlkemShared: ByteArray? = null
        try {
            val encapsulated = SyncPostQuantum.mlkemEncapsulate(mlkemPublicKey)
            val shared = encapsulated.first
            mlkemShared = shared
            val mlkemCiphertext = encapsulated.second
            val aad = hybridAad(
                pairingId = offer.pairingKeys.pairingId,
                serverAddress = offer.serverAddress,
                recipientPublicKey = recipientPublicKey,
                senderPublicKey = offer.senderPublicKey,
                mlkemPublicKey = mlkemPublicKey,
                mlkemCiphertext = mlkemCiphertext,
                enc = enc,
                requestHash = requestHash,
                capability = offer.capability,
            )
            val (key, nonce) = hybridSeedMaterial(exporter, shared)
            try {
                val seedPlain = frame(seed, u64be(offer.expiresAt))
                try {
                    return concat(enc, mlkemCiphertext, aesGcmSeal(key, nonce, seedPlain, aad))
                } finally {
                    seedPlain.fill(0)
                }
            } finally {
                key.fill(0)
                nonce.fill(0)
            }
        } finally {
            exporter.fill(0)
            mlkemShared?.fill(0)
        }
    }

    private fun openClassicalPairingSeed(
        payload: ByteArray,
        request: PairingRequestState,
        nowSeconds: Long,
    ): ByteArray {
        val fields = readFrame(payload, 3)
        if (fields[0].size != KEY_LENGTH || fields[1].size != ID_LENGTH ||
            !isKeyChainSize(fields[2].size - CLASSICAL_SEALED_OVERHEAD)
        ) {
            throw SyncCryptoException("Invalid pairing response")
        }
        val senderPublicKey = fields[0]
        val computedCommitment = pairingCommitment(senderPublicKey, fields[1], request.capability)
        if (!MessageDigest.isEqual(computedCommitment, request.commitment)) {
            throw SyncCryptoException("Sender key does not match pairing code")
        }
        val info = frame(
            "yank-sync/1/pairing-seed".toByteArray(Charsets.US_ASCII),
            request.pairingId,
            request.serverAddress.toByteArray(Charsets.US_ASCII),
            request.recipientPublicKey,
            senderPublicKey,
            request.requestHash,
        )
        val plaintext = try {
            hpkeAuthOpen(
                sealed = fields[2],
                recipientPrivateKey = request.recipientPrivateKey,
                senderPublicKey = senderPublicKey,
                info = info,
            )
        } catch (error: SyncCryptoException) {
            throw SyncCryptoException("Sender key does not match pairing code", error)
        }
        return seedFromPlaintext(plaintext, nowSeconds)
    }

    private fun openHybridPairingSeed(
        payload: ByteArray,
        request: PairingRequestState,
        nowSeconds: Long,
    ): ByteArray {
        val fields = try {
            readFrame(payload, 3)
        } catch (error: SyncCryptoException) {
            throw SyncCryptoException("Sender key does not match pairing code", error)
        }
        if (fields[0].size != KEY_LENGTH || fields[1].size != ID_LENGTH ||
            fields[2].size < KEY_LENGTH + SyncPostQuantum.MLKEM_CIPHERTEXT_SIZE
        ) {
            throw SyncCryptoException("Sender key does not match pairing code")
        }
        val senderPublicKey = fields[0]
        val computedCommitment = pairingCommitment(senderPublicKey, fields[1], request.capability)
        if (!MessageDigest.isEqual(computedCommitment, request.commitment)) {
            throw SyncCryptoException("Sender key does not match pairing code")
        }
        val sealed = fields[2]
        val enc = sealed.copyOfRange(0, KEY_LENGTH)
        val mlkemCiphertext = sealed.copyOfRange(KEY_LENGTH, KEY_LENGTH + SyncPostQuantum.MLKEM_CIPHERTEXT_SIZE)
        val seedCiphertext = sealed.copyOfRange(KEY_LENGTH + SyncPostQuantum.MLKEM_CIPHERTEXT_SIZE, sealed.size)
        if (mlkemCiphertext.size != SyncPostQuantum.MLKEM_CIPHERTEXT_SIZE ||
            !isKeyChainSize(seedCiphertext.size - HYBRID_SEED_OVERHEAD)
        ) {
            throw SyncCryptoException("Sender key does not match pairing code")
        }
        val info = frame(
            "yank-sync/1/pairing-pq".toByteArray(Charsets.US_ASCII),
            request.pairingId,
            request.serverAddress.toByteArray(Charsets.US_ASCII),
            request.recipientPublicKey,
            senderPublicKey,
            request.mlkemPublicKey,
            request.requestHash,
        )
        val plaintext = try {
            var exporter: ByteArray? = null
            var mlkemShared: ByteArray? = null
            try {
                val exported = hpkeAuthenticatedExporter(
                    recipientPrivateKey = request.recipientPrivateKey,
                    senderPublicKey = senderPublicKey,
                    encapsulated = enc,
                    info = info,
                )
                exporter = exported
                val shared = SyncPostQuantum.mlkemDecapsulate(request.mlkemSeed, mlkemCiphertext)
                mlkemShared = shared
                val aad = hybridAad(
                    pairingId = request.pairingId,
                    serverAddress = request.serverAddress,
                    recipientPublicKey = request.recipientPublicKey,
                    senderPublicKey = senderPublicKey,
                    mlkemPublicKey = request.mlkemPublicKey,
                    mlkemCiphertext = mlkemCiphertext,
                    enc = enc,
                    requestHash = request.requestHash,
                    capability = request.capability,
                )
                val (key, nonce) = hybridSeedMaterial(exported, shared)
                try {
                    aesGcmOpen(key, nonce, seedCiphertext, aad)
                } finally {
                    key.fill(0)
                    nonce.fill(0)
                }
            } finally {
                exporter?.fill(0)
                mlkemShared?.fill(0)
            }
        } catch (error: SyncCryptoException) {
            throw SyncCryptoException("Sender key does not match pairing code", error)
        }
        try {
            return seedFromPlaintext(plaintext, nowSeconds)
        } finally {
            plaintext.fill(0)
        }
    }

    private fun hpkeAuthenticatedExport(
        recipientPublicKey: ByteArray,
        senderPrivateKey: ByteArray,
        info: ByteArray,
        ephemeralPrivateKey: ByteArray,
    ): Pair<ByteArray, ByteArray> {
        val senderPublicKey = x25519PublicFromPrivate(senderPrivateKey)
        val enc = x25519PublicFromPrivate(ephemeralPrivateKey)
        var dhE: ByteArray? = null
        var dhS: ByteArray? = null
        var dh: ByteArray? = null
        var sharedSecret: ByteArray? = null
        var schedule: HpkeSchedule? = null
        try {
            dhE = x25519SharedSecret(ephemeralPrivateKey, recipientPublicKey)
            dhS = x25519SharedSecret(senderPrivateKey, recipientPublicKey)
            dh = concat(dhE, dhS)
            val kemContext = concat(enc, recipientPublicKey, senderPublicKey)
            sharedSecret = hpkeKemExtractAndExpand(dh, kemContext)
            schedule = hpkeKeySchedule(HPKE_MODE_AUTH, sharedSecret, info)
            return enc to hpkeExport(schedule.exporterSecret, PAIRING_EXPORTER_CONTEXT.toByteArray(Charsets.US_ASCII))
        } finally {
            dhE?.fill(0)
            dhS?.fill(0)
            dh?.fill(0)
            sharedSecret?.fill(0)
            schedule?.key?.fill(0)
            schedule?.baseNonce?.fill(0)
            schedule?.exporterSecret?.fill(0)
        }
    }

    private fun hpkeAuthenticatedExporter(
        recipientPrivateKey: ByteArray,
        senderPublicKey: ByteArray,
        encapsulated: ByteArray,
        info: ByteArray,
    ): ByteArray {
        if (encapsulated.size != KEY_LENGTH) throw SyncCryptoException("Invalid HPKE payload length")
        val recipientPublicKey = x25519PublicFromPrivate(recipientPrivateKey)
        var dhE: ByteArray? = null
        var dhS: ByteArray? = null
        var dh: ByteArray? = null
        var sharedSecret: ByteArray? = null
        var schedule: HpkeSchedule? = null
        try {
            dhE = x25519SharedSecret(recipientPrivateKey, encapsulated)
            dhS = x25519SharedSecret(recipientPrivateKey, senderPublicKey)
            dh = concat(dhE, dhS)
            val kemContext = concat(encapsulated, recipientPublicKey, senderPublicKey)
            sharedSecret = hpkeKemExtractAndExpand(dh, kemContext)
            schedule = hpkeKeySchedule(HPKE_MODE_AUTH, sharedSecret, info)
            return hpkeExport(schedule.exporterSecret, PAIRING_EXPORTER_CONTEXT.toByteArray(Charsets.US_ASCII))
        } finally {
            dhE?.fill(0)
            dhS?.fill(0)
            dh?.fill(0)
            sharedSecret?.fill(0)
            schedule?.key?.fill(0)
            schedule?.baseNonce?.fill(0)
            schedule?.exporterSecret?.fill(0)
        }
    }

    private fun hybridAad(
        pairingId: ByteArray,
        serverAddress: String,
        recipientPublicKey: ByteArray,
        senderPublicKey: ByteArray,
        mlkemPublicKey: ByteArray,
        mlkemCiphertext: ByteArray,
        enc: ByteArray,
        requestHash: ByteArray,
        capability: Byte,
    ): ByteArray {
        return frame(
            "yank-sync/1/pairing-hybrid-aad".toByteArray(Charsets.US_ASCII),
            pairingId,
            serverAddress.toByteArray(Charsets.US_ASCII),
            recipientPublicKey,
            senderPublicKey,
            mlkemPublicKey,
            mlkemCiphertext,
            enc,
            requestHash,
            byteArrayOf(capability),
        )
    }

    private fun hybridSeedMaterial(exporter: ByteArray, mlkemShared: ByteArray): Pair<ByteArray, ByteArray> {
        val ikm = concat(exporter, mlkemShared)
        var prk: ByteArray? = null
        try {
            prk = hkdfExtract("yank-sync/1/pairing-hybrid".toByteArray(Charsets.US_ASCII), ikm)
            val okm = hkdfExpand(
                prk,
                frame("yank-sync/1/pairing-seed-key".toByteArray(Charsets.US_ASCII)),
                KEY_LENGTH + GCM_NONCE_LENGTH,
            )
            try {
                return okm.copyOfRange(0, KEY_LENGTH) to okm.copyOfRange(KEY_LENGTH, KEY_LENGTH + GCM_NONCE_LENGTH)
            } finally {
                okm.fill(0)
            }
        } finally {
            prk?.fill(0)
            ikm.fill(0)
        }
    }

    private fun seedFromPlaintext(plaintext: ByteArray, nowSeconds: Long): ByteArray {
        val seedAndExpiry = readFrame(plaintext, 2)
        if (!isKeyChainSize(seedAndExpiry[0].size) || seedAndExpiry[1].size != Long.SIZE_BYTES) {
            throw SyncCryptoException("Invalid pairing response")
        }
        val offerExpiry = readU64be(seedAndExpiry[1], 0)
        if (nowSeconds >= offerExpiry) throw SyncCryptoException("Pairing offer expired")
        return seedAndExpiry[0]
    }

    fun paddedLength(jsonLen: Int): Int {
        val n = 4 + jsonLen
        val step = if (n <= PADDING_LINEAR_MAX) {
            PADDING_STEP
        } else {
            val highestBit = 31 - Integer.numberOfLeadingZeros(n)
            1 shl (highestBit - 3)
        }
        return ((n + step - 1) / step) * step
    }

    fun padJson(jsonBytes: ByteArray): ByteArray {
        val target = paddedLength(jsonBytes.size)
        val out = ByteArray(target)
        val prefix = u32be(jsonBytes.size)
        System.arraycopy(prefix, 0, out, 0, 4)
        System.arraycopy(jsonBytes, 0, out, 4, jsonBytes.size)
        return out
    }

    fun unpadJson(padded: ByteArray): ByteArray {
        if (padded.size < 4) throw SyncCryptoException("Invalid record padding")
        val len = readU32be(padded, 0)
        if (len < 0 || len > padded.size - 4 || paddedLength(len) != padded.size) {
            throw SyncCryptoException("Invalid record padding length")
        }
        for (i in (4 + len) until padded.size) {
            if (padded[i] != 0.toByte()) throw SyncCryptoException("Non-zero record padding byte")
        }
        return padded.copyOfRange(4, 4 + len)
    }

    fun sealRecord(
        jsonBytes: ByteArray,
        accountId: ByteArray,
        dataKey: ByteArray,
        collection: String,
        recordId: ByteArray,
        writeSalt: ByteArray = randomBytes(KEY_LENGTH),
    ): SealedRecord {
        val info = frame(
            "yank-sync/1/record".toByteArray(Charsets.US_ASCII),
            collection.toByteArray(Charsets.US_ASCII),
            recordId,
        )
        val okm = hkdfDerive(dataKey, writeSalt, info, RECORD_OKM_LENGTH)
        val key = okm.copyOfRange(0, KEY_LENGTH)
        val nonce = okm.copyOfRange(KEY_LENGTH, RECORD_OKM_LENGTH)
        val aad = frame(
            "yank-sync/1/record-aad".toByteArray(Charsets.US_ASCII),
            u64be(PROTOCOL_VERSION.toLong()),
            accountId,
            collection.toByteArray(Charsets.US_ASCII),
            recordId,
            writeSalt,
        )
        val padded = padJson(jsonBytes)
        val sealed = aesGcmSeal(key, nonce, padded, aad)
        return SealedRecord(
            writeSalt = writeSalt.copyOf(),
            ciphertext = concat(byteArrayOf(PROTOCOL_VERSION), sealed),
        )
    }

    fun openRecord(
        writeSalt: ByteArray,
        ciphertext: ByteArray,
        accountId: ByteArray,
        dataKey: ByteArray,
        collection: String,
        recordId: ByteArray,
    ): ByteArray {
        if (ciphertext.size < 1 + GCM_TAG_LENGTH || ciphertext[0] != PROTOCOL_VERSION) {
            throw SyncCryptoException("Invalid record version or length")
        }
        val info = frame(
            "yank-sync/1/record".toByteArray(Charsets.US_ASCII),
            collection.toByteArray(Charsets.US_ASCII),
            recordId,
        )
        val okm = hkdfDerive(dataKey, writeSalt, info, RECORD_OKM_LENGTH)
        val key = okm.copyOfRange(0, KEY_LENGTH)
        val nonce = okm.copyOfRange(KEY_LENGTH, RECORD_OKM_LENGTH)
        val aad = frame(
            "yank-sync/1/record-aad".toByteArray(Charsets.US_ASCII),
            u64be(PROTOCOL_VERSION.toLong()),
            accountId,
            collection.toByteArray(Charsets.US_ASCII),
            recordId,
            writeSalt,
        )
        val padded = aesGcmOpen(key, nonce, ciphertext.copyOfRange(1, ciphertext.size), aad)
        return unpadJson(padded)
    }

    /** Opens a record with the newest data key that fits, so records written before a key change still open. */
    fun openRecordForAccount(
        writeSalt: ByteArray,
        ciphertext: ByteArray,
        keys: AccountKeys,
        collection: String,
        recordId: ByteArray,
    ): ByteArray {
        var failure: SyncCryptoException? = null
        for (dataKey in keys.dataKeys) {
            try {
                return openRecord(writeSalt, ciphertext, keys.accountId, dataKey, collection, recordId)
            } catch (error: SyncCryptoException) {
                failure = failure ?: error
            }
        }
        throw failure ?: SyncCryptoException("No data key opens this record")
    }

    fun fileChunkCount(length: Long): Int {
        if (length < 0L) throw SyncCryptoException("Invalid file length")
        val count = if (length == 0L) 1L else ((length - 1L) / FILE_CHUNK_SIZE) + 1L
        if (count > Int.MAX_VALUE) throw SyncCryptoException("File chunk count overflow")
        return count.toInt()
    }

    fun sealedFileSize(plainLength: Long): Long {
        if (plainLength < 0L) throw SyncCryptoException("Invalid file length")
        val chunks = fileChunkCount(plainLength).toLong()
        val tags = chunks * GCM_TAG_LENGTH
        val total = 1L + plainLength + tags
        if (total < 1L || total < plainLength) throw SyncCryptoException("Sealed file size overflow")
        return total
    }

    fun fileChunkNonce(index: Int, isFinal: Boolean): ByteArray {
        val nonce = ByteArray(GCM_NONCE_LENGTH)
        val indexBytes = u64be(index.toLong())
        System.arraycopy(indexBytes, 0, nonce, 3, 8)
        if (isFinal) nonce[GCM_NONCE_LENGTH - 1] = 1
        return nonce
    }

    fun sha256File(file: File): Pair<ByteArray, Long> {
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(STREAM_BUFFER_SIZE)
        var total = 0L
        FileInputStream(file).use { input ->
            while (true) {
                val read = input.read(buffer)
                if (read <= 0) break
                digest.update(buffer, 0, read)
                total += read
            }
        }
        return digest.digest() to total
    }

    fun sealFileStreaming(
        plainFile: File,
        sealedOutFile: File,
        fileId: ByteArray = randomBytes(ID_LENGTH),
        fileKey: ByteArray = randomBytes(KEY_LENGTH),
    ): FileDescriptor {
        if (fileId.size != ID_LENGTH || fileKey.size != KEY_LENGTH) {
            throw SyncCryptoException("Invalid file ID or key length")
        }
        val length = plainFile.length()
        val chunks = fileChunkCount(length)
        val aad = frame("yank-sync/1/file-chunk".toByteArray(Charsets.US_ASCII), fileId)
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(FILE_CHUNK_SIZE)
        var totalRead = 0L

        try {
            FileInputStream(plainFile).use { input ->
                FileOutputStream(sealedOutFile).use { output ->
                    output.write(PROTOCOL_VERSION.toInt())
                    if (length == 0L) {
                        val sealed = aesGcmSeal(fileKey, fileChunkNonce(0, true), ByteArray(0), aad)
                        output.write(sealed)
                    } else {
                        for (i in 0 until chunks) {
                            val expectedLen = minOf(FILE_CHUNK_SIZE.toLong(), length - totalRead).toInt()
                            readExact(input, buffer, expectedLen)
                            val slice = if (expectedLen == buffer.size) buffer else buffer.copyOfRange(0, expectedLen)
                            digest.update(slice, 0, expectedLen)
                            val sealed = aesGcmSeal(fileKey, fileChunkNonce(i, i == chunks - 1), slice, aad)
                            output.write(sealed)
                            totalRead += expectedLen
                        }
                        if (input.read() != -1) {
                            throw SyncCryptoException("Source file grew during sealing")
                        }
                    }
                    output.fd.sync()
                }
            }
        } catch (error: Exception) {
            sealedOutFile.delete()
            if (error is SyncCryptoException) throw error
            throw SyncCryptoException("Failed sealing file: ${error.message}", error)
        }

        return FileDescriptor(
            id = base64UrlEncode(fileId),
            key = base64UrlEncode(fileKey),
            length = totalRead,
            chunks = chunks,
            sha256 = base64UrlEncode(digest.digest()),
        )
    }

    fun openFileStreaming(
        sealedFile: File,
        plainOutFile: File,
        descriptor: FileDescriptor,
        maxPlainBytes: Long,
    ) {
        if (descriptor.length < 0L || descriptor.length > maxPlainBytes) {
            throw SyncCryptoException("File exceeds maximum allowed size")
        }
        val expectedChunks = fileChunkCount(descriptor.length)
        if (descriptor.chunks != expectedChunks) {
            throw SyncCryptoException("Invalid file chunk count")
        }
        val fileId = base64UrlDecode(descriptor.id)
        val fileKey = base64UrlDecode(descriptor.key)
        val expectedHash = base64UrlDecode(descriptor.sha256)
        if (fileId.size != ID_LENGTH || fileKey.size != KEY_LENGTH || expectedHash.size != HASH_LENGTH) {
            throw SyncCryptoException("Invalid file descriptor")
        }
        val expectedSealedSize = sealedFileSize(descriptor.length)
        if (sealedFile.length() != expectedSealedSize) {
            throw SyncCryptoException("Encrypted file length mismatch")
        }

        val aad = frame("yank-sync/1/file-chunk".toByteArray(Charsets.US_ASCII), fileId)
        val digest = MessageDigest.getInstance("SHA-256")
        val cipherBuffer = ByteArray(FILE_CHUNK_SIZE + GCM_TAG_LENGTH)
        var written = 0L

        try {
            FileInputStream(sealedFile).use { input ->
                val version = input.read()
                if (version != PROTOCOL_VERSION.toInt()) {
                    throw SyncCryptoException("Invalid file version")
                }
                FileOutputStream(plainOutFile).use { output ->
                    for (i in 0 until descriptor.chunks) {
                        val plainLen = minOf(FILE_CHUNK_SIZE.toLong(), descriptor.length - written).toInt()
                        val cipherLen = plainLen + GCM_TAG_LENGTH
                        readExact(input, cipherBuffer, cipherLen)
                        val chunkCipher = if (cipherLen == cipherBuffer.size) {
                            cipherBuffer
                        } else {
                            cipherBuffer.copyOfRange(0, cipherLen)
                        }
                        val chunkPlain = aesGcmOpen(
                            fileKey,
                            fileChunkNonce(i, i == descriptor.chunks - 1),
                            chunkCipher,
                            aad,
                        )
                        if (chunkPlain.size != plainLen) {
                            throw SyncCryptoException("Unexpected decrypted chunk size")
                        }
                        if (plainLen > 0) {
                            digest.update(chunkPlain, 0, plainLen)
                            output.write(chunkPlain, 0, plainLen)
                            written += plainLen
                        }
                    }
                    if (input.read() != -1 || written != descriptor.length) {
                        throw SyncCryptoException("File length mismatch")
                    }
                    val actualHash = digest.digest()
                    if (!MessageDigest.isEqual(actualHash, expectedHash)) {
                        throw SyncCryptoException("File hash mismatch")
                    }
                    output.fd.sync()
                }
            }
        } catch (error: Exception) {
            plainOutFile.delete()
            if (error is SyncCryptoException) throw error
            throw SyncCryptoException("Failed opening file: ${error.message}", error)
        }
    }

    fun inboxAttachmentId(itemId: ByteArray, index: Int): ByteArray {
        if (itemId.size != ID_LENGTH || index < 0) {
            throw SyncCryptoException("Invalid inbox attachment ID inputs")
        }
        val input = frame(
            "yank-sync/1/inbox-attachment".toByteArray(Charsets.US_ASCII),
            itemId,
            u64be(index.toLong()),
        )
        return sha256(input).copyOfRange(0, ID_LENGTH)
    }

    fun inboxKeyRecord(keys: AccountKeys): ByteArray {
        if (keys.inboxPublicKey.size != KEY_LENGTH || keys.xwingSeed.size != SyncPostQuantum.XWING_SEED_SIZE) {
            throw SyncCryptoException("Invalid inbox key material")
        }
        val body = ByteArrayOutputStream(1 + KEY_LENGTH + 2 + SyncPostQuantum.XWING_PUBLIC_SIZE + 2)
        body.write(PROTOCOL_VERSION.toInt() and 0xff)
        body.write(keys.inboxPublicKey)
        if (SyncPostQuantum.xwingWorks) {
            val xwing = SyncPostQuantum.xwingPublicKey(keys.xwingSeed)
            body.write(u16be(xwing.size))
            body.write(xwing)
        } else {
            body.write(u16be(0))
        }
        body.write(u16be(0))
        return body.toByteArray()
    }

    fun parseInboxKeyRecord(record: ByteArray): InboxKeyRecord {
        val header = 1 + KEY_LENGTH + 2
        if (record.size < header + 2 || record[0] != PROTOCOL_VERSION) {
            throw SyncCryptoException("Invalid inbox key record")
        }
        val x25519 = record.copyOfRange(1, 1 + KEY_LENGTH)
        val length = readU16be(record, 1 + KEY_LENGTH)
        if (length != 0 && length != SyncPostQuantum.XWING_PUBLIC_SIZE) {
            throw SyncCryptoException("Invalid inbox key record")
        }
        val keyEnd = header + length
        if (record.size < keyEnd + 2) throw SyncCryptoException("Invalid inbox key record")
        val xwing = record.copyOfRange(header, keyEnd)
        if (length != 0 && !SyncPostQuantum.xwingPublicKeyParses(xwing)) {
            throw SyncCryptoException("Invalid inbox key record")
        }
        val extensions = readU16be(record, keyEnd)
        if (extensions != 0 || record.size != keyEnd + 2) {
            throw SyncCryptoException("Invalid inbox key record")
        }
        return InboxKeyRecord(x25519, xwing)
    }

    fun openInboxItem(
        enc: ByteArray,
        ciphertext: ByteArray,
        inboxPrivateKey: ByteArray,
        xwingSeed: ByteArray,
        accountId: ByteArray,
        itemId: ByteArray,
    ): ByteArray {
        if (accountId.size != ID_LENGTH || itemId.size != ID_LENGTH) {
            throw SyncCryptoException("Invalid inbox item identity")
        }
        val padded = when (enc.size) {
            KEY_LENGTH -> {
                val info = frame("yank-sync/1/inbox".toByteArray(Charsets.US_ASCII), accountId, itemId)
                hpkeBaseOpen(enc, ciphertext, inboxPrivateKey, info)
            }
            SyncPostQuantum.XWING_ENCAPSULATED_SIZE -> {
                val info = frame("yank-sync/1/inbox-pq".toByteArray(Charsets.US_ASCII), accountId, itemId)
                SyncPostQuantum.openXWing(xwingSeed, info, enc, ciphertext)
            }
            else -> throw SyncCryptoException("Invalid inbox encapsulation length")
        }
        return unpadJson(padded)
    }

    fun sealShare(
        jsonBytes: ByteArray,
        shareId: ByteArray = randomBytes(ID_LENGTH),
        key: ByteArray = randomBytes(KEY_LENGTH),
    ): SealedShare {
        val zeroSalt = ByteArray(KEY_LENGTH)
        val info = frame("yank-sync/1/share".toByteArray(Charsets.US_ASCII), shareId)
        val okm = hkdfDerive(key, zeroSalt, info, RECORD_OKM_LENGTH)
        val encKey = okm.copyOfRange(0, KEY_LENGTH)
        val nonce = okm.copyOfRange(KEY_LENGTH, RECORD_OKM_LENGTH)
        val aad = frame(
            "yank-sync/1/share-aad".toByteArray(Charsets.US_ASCII),
            u64be(PROTOCOL_VERSION.toLong()),
            shareId,
        )
        val padded = padJson(jsonBytes)
        val sealed = aesGcmSeal(encKey, nonce, padded, aad)
        return SealedShare(
            id = shareId.copyOf(),
            idHex = hexEncode(shareId),
            key = key.copyOf(),
            keyFragment = base64UrlEncode(key),
            ciphertext = concat(byteArrayOf(PROTOCOL_VERSION), sealed),
        )
    }

    private fun readExact(input: InputStream, buffer: ByteArray, length: Int) {
        var offset = 0
        while (offset < length) {
            val read = input.read(buffer, offset, length - offset)
            if (read <= 0) throw SyncCryptoException("Truncated encrypted file")
            offset += read
        }
    }

    private const val STREAM_BUFFER_SIZE: Int = 32 * 1024

    private fun isAllZero(bytes: ByteArray): Boolean {
        var acc = 0
        for (b in bytes) acc = acc or (b.toInt() and 0xff)
        return acc == 0
    }
}
