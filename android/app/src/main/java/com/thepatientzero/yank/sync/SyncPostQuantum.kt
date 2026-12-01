// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import org.bouncycastle.crypto.AsymmetricCipherKeyPair
import org.bouncycastle.crypto.hpke.HPKE
import org.bouncycastle.crypto.kems.MLKEMExtractor
import org.bouncycastle.crypto.kems.MLKEMGenerator
import org.bouncycastle.crypto.params.MLKEMParameters
import org.bouncycastle.crypto.params.MLKEMPrivateKeyParameters
import org.bouncycastle.crypto.params.MLKEMPublicKeyParameters
import org.bouncycastle.pqc.crypto.xwing.XWingPrivateKeyParameters
import org.bouncycastle.pqc.crypto.xwing.XWingPublicKeyParameters
import java.security.MessageDigest
import java.security.SecureRandom

object SyncPostQuantum {
    const val MLKEM_PUBLIC_SIZE: Int = 1184
    const val MLKEM_CIPHERTEXT_SIZE: Int = 1088
    const val MLKEM_SEED_SIZE: Int = 64
    const val MLKEM_SHARED_SIZE: Int = 32
    const val XWING_PUBLIC_SIZE: Int = 1216
    const val XWING_ENCAPSULATED_SIZE: Int = 1120
    const val XWING_SEED_SIZE: Int = 32
    const val HYBRID_CAPABILITY: Byte = 1
    const val KEM_X_WING: Int = 0x647a

    val mlkemWorks: Boolean by lazy { probeMlkem() }
    val xwingWorks: Boolean by lazy { probeXwing() }

    private val secureRandom = SecureRandom()
    private val probeInfo = "yank-sync/1/probe".toByteArray(Charsets.US_ASCII)
    private val probeMessage = "probe".toByteArray(Charsets.US_ASCII)

    fun generateMlkemSeed(): ByteArray {
        if (!mlkemWorks) throw SyncCryptoException("ML-KEM is unavailable")
        return randomBytes(MLKEM_SEED_SIZE)
    }

    fun mlkemPublicKey(seed: ByteArray): ByteArray {
        if (seed.size != MLKEM_SEED_SIZE) throw SyncCryptoException("Invalid ML-KEM seed length")
        if (!mlkemWorks) throw SyncCryptoException("ML-KEM is unavailable")
        return try {
            val publicKey = mlkemPrivateKey(seed).publicKey
            if (publicKey.size != MLKEM_PUBLIC_SIZE) throw SyncCryptoException("Invalid ML-KEM public key length")
            publicKey
        } catch (error: SyncCryptoException) {
            throw error
        } catch (error: Exception) {
            throw SyncCryptoException("ML-KEM public key derivation failed", error)
        }
    }

    fun mlkemEncapsulate(publicKey: ByteArray): Pair<ByteArray, ByteArray> {
        if (publicKey.size != MLKEM_PUBLIC_SIZE) throw SyncCryptoException("Invalid ML-KEM public key length")
        if (!mlkemWorks) throw SyncCryptoException("ML-KEM is unavailable")
        return try {
            val encapsulated = MLKEMGenerator(secureRandom).generateEncapsulated(mlkemPublicKeyParameters(publicKey))
            val shared = encapsulated.secret
            val ciphertext = encapsulated.encapsulation
            if (shared.size != MLKEM_SHARED_SIZE || ciphertext.size != MLKEM_CIPHERTEXT_SIZE) {
                throw SyncCryptoException("Invalid ML-KEM encapsulation length")
            }
            shared to ciphertext
        } catch (error: SyncCryptoException) {
            throw error
        } catch (error: Exception) {
            throw SyncCryptoException("ML-KEM encapsulation failed", error)
        }
    }

    fun mlkemDecapsulate(seed: ByteArray, ciphertext: ByteArray): ByteArray {
        if (seed.size != MLKEM_SEED_SIZE || ciphertext.size != MLKEM_CIPHERTEXT_SIZE) {
            throw SyncCryptoException("Invalid ML-KEM decapsulation input")
        }
        if (!mlkemWorks) throw SyncCryptoException("ML-KEM is unavailable")
        return try {
            val shared = MLKEMExtractor(mlkemPrivateKey(seed)).extractSecret(ciphertext)
            if (shared.size != MLKEM_SHARED_SIZE) throw SyncCryptoException("Invalid ML-KEM shared secret length")
            shared
        } catch (error: SyncCryptoException) {
            throw error
        } catch (error: Exception) {
            throw SyncCryptoException("ML-KEM decapsulation failed", error)
        }
    }

    fun xwingPublicKey(seed: ByteArray): ByteArray {
        if (seed.size != XWING_SEED_SIZE) throw SyncCryptoException("Invalid X-Wing seed length")
        if (!xwingWorks) throw SyncCryptoException("X-Wing is unavailable")
        return try {
            val encoded = XWingPrivateKeyParameters(seed).publicKeyParameters.encoded
            if (encoded.size != XWING_PUBLIC_SIZE) throw SyncCryptoException("Invalid X-Wing public key length")
            encoded
        } catch (error: SyncCryptoException) {
            throw error
        } catch (error: Exception) {
            throw SyncCryptoException("X-Wing public key derivation failed", error)
        }
    }

    fun xwingPublicKeyParses(bytes: ByteArray): Boolean {
        if (bytes.size != XWING_PUBLIC_SIZE || !xwingWorks) return false
        return try {
            XWingPublicKeyParameters(bytes).encoded.size == XWING_PUBLIC_SIZE
        } catch (_: Exception) {
            false
        }
    }

    fun openXWing(
        seed: ByteArray,
        info: ByteArray,
        encapsulated: ByteArray,
        ciphertext: ByteArray,
    ): ByteArray {
        if (seed.size != XWING_SEED_SIZE ||
            encapsulated.size != XWING_ENCAPSULATED_SIZE ||
            ciphertext.isEmpty()
        ) {
            throw SyncCryptoException("Invalid X-Wing inbox payload")
        }
        if (!xwingWorks) throw InboxNeedsAnotherDeviceException()
        return try {
            val privateKey = XWingPrivateKeyParameters(seed)
            val pair = AsymmetricCipherKeyPair(privateKey.publicKeyParameters, privateKey)
            xwingHpke().open(encapsulated, pair, info, ByteArray(0), ciphertext, null, null, null)
        } catch (error: Exception) {
            throw SyncCryptoException("X-Wing inbox open failed", error)
        }
    }

    private fun probeMlkem(): Boolean {
        return try {
            if ((HPKE.kem_X_WING.toInt() and 0xffff) != KEM_X_WING) return false
            if (HPKE.kem_X_WING != HPKE.kem_MLKEM768_X25519) return false
            val seed = randomBytes(MLKEM_SEED_SIZE)
            val privateKey = mlkemPrivateKey(seed)
            val publicKey = privateKey.publicKey
            if (publicKey.size != MLKEM_PUBLIC_SIZE) return false
            val encapsulated = MLKEMGenerator(secureRandom).generateEncapsulated(mlkemPublicKeyParameters(publicKey))
            val shared = encapsulated.secret
            val ciphertext = encapsulated.encapsulation
            if (shared.size != MLKEM_SHARED_SIZE || ciphertext.size != MLKEM_CIPHERTEXT_SIZE) return false
            val opened = MLKEMExtractor(privateKey).extractSecret(ciphertext)
            MessageDigest.isEqual(shared, opened)
        } catch (_: Exception) {
            false
        } catch (_: LinkageError) {
            false
        }
    }

    private fun probeXwing(): Boolean {
        return try {
            if ((HPKE.kem_X_WING.toInt() and 0xffff) != KEM_X_WING) return false
            val seed = randomBytes(XWING_SEED_SIZE)
            val privateKey = XWingPrivateKeyParameters(seed)
            val publicKey = privateKey.publicKeyParameters
            if (publicKey.encoded.size != XWING_PUBLIC_SIZE) return false
            val pair = AsymmetricCipherKeyPair(publicKey, privateKey)
            val hpke = xwingHpke()
            val sealed = hpke.seal(publicKey, probeInfo, ByteArray(0), probeMessage, null, null, null)
            if (sealed.size != 2 || sealed[1].size != XWING_ENCAPSULATED_SIZE) return false
            val opened = hpke.open(sealed[1], pair, probeInfo, ByteArray(0), sealed[0], null, null, null)
            MessageDigest.isEqual(opened, probeMessage)
        } catch (_: Exception) {
            false
        } catch (_: LinkageError) {
            false
        }
    }

    private fun mlkemPrivateKey(seed: ByteArray): MLKEMPrivateKeyParameters {
        return MLKEMPrivateKeyParameters(MLKEMParameters.ml_kem_768, seed)
    }

    private fun mlkemPublicKeyParameters(encoded: ByteArray): MLKEMPublicKeyParameters {
        return MLKEMPublicKeyParameters(MLKEMParameters.ml_kem_768, encoded)
    }

    private fun xwingHpke(): HPKE {
        return HPKE(HPKE.mode_base, HPKE.kem_X_WING, HPKE.kdf_HKDF_SHA256, HPKE.aead_AES_GCM256)
    }

    private fun randomBytes(length: Int): ByteArray {
        val bytes = ByteArray(length)
        secureRandom.nextBytes(bytes)
        return bytes
    }
}
