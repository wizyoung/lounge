package com.lounge.remote.net

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.util.Base64
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PublicKey
import java.security.SecureRandom
import java.security.spec.MGF1ParameterSpec
import java.security.spec.X509EncodedKeySpec
import java.util.concurrent.atomic.AtomicInteger
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.OAEPParameterSpec
import javax.crypto.spec.PSource
import javax.crypto.spec.SecretKeySpec
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

sealed class VaultSaveResult {
  data object Saved : VaultSaveResult()
  data class Failed(val reason: String) : VaultSaveResult()
}

enum class SavedPasswordState {
  NONE,
  AVAILABLE,
  INVALIDATED,
  TEMPORARILY_UNAVAILABLE,
}

/**
 * Pure JVM hybrid envelope codec:
 * - Ephemeral 256-bit AES-GCM DEK encrypts the password with `AAD = scopedKey` so ciphertexts
 *   cannot be swapped across Mac profiles or usernames.
 * - RSA-2048-OAEP (SHA-256 + MGF1-SHA1 for universal AndroidKeyStore compatibility) wraps the 32-byte DEK.
 *   Because wrapping uses the Keystore public key, `save()` works without a redundant prompt while
 *   unwrapping via the Keystore private key enforces user authentication on every read.
 */
object HybridVaultCodec {
  const val FORMAT_VERSION: Byte = 2
  const val RSA_OAEP_TRANSFORMATION = "RSA/ECB/OAEPWithSHA-256AndMGF1Padding"
  private const val AES_GCM_TRANSFORMATION = "AES/GCM/NoPadding"
  private const val DEK_BYTES = 32
  private const val IV_BYTES = 12
  private const val GCM_TAG_BITS = 128

  private val secureRandom = SecureRandom()

  fun oaepSpec(): OAEPParameterSpec = OAEPParameterSpec(
    "SHA-256",
    "MGF1",
    MGF1ParameterSpec.SHA1,
    PSource.PSpecified.DEFAULT,
  )

  fun seal(publicKey: PublicKey, scopedKey: String, password: String): ByteArray {
    val dek = ByteArray(DEK_BYTES)
    val iv = ByteArray(IV_BYTES)
    val plainBytes = password.toByteArray(Charsets.UTF_8)
    try {
      secureRandom.nextBytes(dek)
      secureRandom.nextBytes(iv)

      val aes = Cipher.getInstance(AES_GCM_TRANSFORMATION)
      aes.init(Cipher.ENCRYPT_MODE, SecretKeySpec(dek, "AES"), GCMParameterSpec(GCM_TAG_BITS, iv))
      aes.updateAAD(scopedKey.toByteArray(Charsets.UTF_8))
      val cipherText = aes.doFinal(plainBytes)

      val rsa = Cipher.getInstance(RSA_OAEP_TRANSFORMATION)
      rsa.init(Cipher.ENCRYPT_MODE, publicKey, oaepSpec())
      val wrappedDek = rsa.doFinal(dek)
      require(wrappedDek.size in 1..65535) { "Unexpected wrapped DEK length: ${wrappedDek.size}" }

      // Format: [version:1B][wrappedDekLen:2B BE][wrappedDek][ivLen:1B][iv][aesGcmCiphertext]
      val out = ByteArray(1 + 2 + wrappedDek.size + 1 + iv.size + cipherText.size)
      var pos = 0
      out[pos++] = FORMAT_VERSION
      out[pos++] = ((wrappedDek.size ushr 8) and 0xFF).toByte()
      out[pos++] = (wrappedDek.size and 0xFF).toByte()
      System.arraycopy(wrappedDek, 0, out, pos, wrappedDek.size)
      pos += wrappedDek.size
      out[pos++] = iv.size.toByte()
      System.arraycopy(iv, 0, out, pos, iv.size)
      pos += iv.size
      System.arraycopy(cipherText, 0, out, pos, cipherText.size)
      return out
    } finally {
      dek.fill(0)
      plainBytes.fill(0)
    }
  }

  data class ParsedEnvelope(
    val wrappedDek: ByteArray,
    val iv: ByteArray,
    val cipherText: ByteArray,
  )

  fun parse(packed: ByteArray): ParsedEnvelope? {
    if (packed.size < 1 + 2 + 1 + 12 + 17) return null
    if (packed[0] != FORMAT_VERSION) return null
    val wrappedLen = ((packed[1].toInt() and 0xFF) shl 8) or (packed[2].toInt() and 0xFF)
    if (wrappedLen <= 0 || 3 + wrappedLen + 1 > packed.size) return null
    val wrappedDek = packed.copyOfRange(3, 3 + wrappedLen)
    val ivLenOffset = 3 + wrappedLen
    val ivLen = packed[ivLenOffset].toInt() and 0xFF
    val ivStart = ivLenOffset + 1
    if (ivLen < 12 || ivLen > 16 || ivStart + ivLen + 16 >= packed.size) return null
    val iv = packed.copyOfRange(ivStart, ivStart + ivLen)
    val cipherText = packed.copyOfRange(ivStart + ivLen, packed.size)
    return ParsedEnvelope(wrappedDek = wrappedDek, iv = iv, cipherText = cipherText)
  }

  fun openWithUnwrapCipher(
    rsaDecryptCipher: Cipher,
    envelope: ParsedEnvelope,
    scopedKey: String,
  ): String {
    var dek: ByteArray? = null
    var plainBytes: ByteArray? = null
    return try {
      dek = rsaDecryptCipher.doFinal(envelope.wrappedDek)
      if (dek.size != DEK_BYTES) {
        throw MacUnlockException.CryptoFailed("凭据密钥长度异常")
      }
      val aes = Cipher.getInstance(AES_GCM_TRANSFORMATION)
      aes.init(Cipher.DECRYPT_MODE, SecretKeySpec(dek, "AES"), GCMParameterSpec(GCM_TAG_BITS, envelope.iv))
      aes.updateAAD(scopedKey.toByteArray(Charsets.UTF_8))
      plainBytes = aes.doFinal(envelope.cipherText)
      String(plainBytes, Charsets.UTF_8)
    } finally {
      dek?.fill(0)
      plainBytes?.fill(0)
    }
  }
}

/**
 * Android Keystore credential vault for remote Mac unlock passwords.
 * - Uses an authentication-required RSA-2048 Keystore keypair (`setUserAuthenticationRequired(true)`)
 *   to wrap per-entry ephemeral AES-256-GCM DEKs bound with `AAD = scopedKey`.
 * - On Android 11+ (API 30+), decryption is per-use authenticated via `BiometricPrompt.CryptoObject`
 *   (`AUTH_BIOMETRIC_STRONG | AUTH_DEVICE_CREDENTIAL`, timeout = 0).
 * - On Android 9–10 (API 28–29), decryption uses `BiometricPrompt` + automatic fallback to
 *   `KeyguardManager.createConfirmDeviceCredentialIntent` if a Class 2 biometric didn't unlock the
 *   Keystore 15s authentication window.
 * - Fail-closed: if the phone has no lock screen / strong biometric enrolled, refuses both saving
 *   and decrypting saved passwords.
 * - All save/delete mutations are serialized under [vaultLock] with synchronous `.commit()` and
 *   in-lock target-validity rechecks so stale async saves can never resurrect deleted credentials.
 */
class UnlockCredentialStore(
  context: Context,
) {
  private val appContext = context.applicationContext
  private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
  private val vaultLock = Any()
  private val legacyConfirmSeq = AtomicInteger(0)
  private var globalVaultEpoch: Long = 0L
  private val deletedProfileEpochs = HashMap<String, Long>()
  private val deletedKeyEpochs = HashMap<String, Long>()

  fun scopedKey(profileId: String?, account: String): String {
    val cleanUser = account.trim()
    val cleanProfile = profileId?.trim().orEmpty()
    if (cleanUser.isEmpty()) return ""
    return if (cleanProfile.isEmpty()) cleanUser else "$cleanProfile::$cleanUser"
  }

  private fun currentEntryEpochLocked(profileId: String?, account: String): Long {
    val key = scopedKey(profileId, account)
    val cleanProfile = profileId?.trim().orEmpty()
    return globalVaultEpoch +
      (if (cleanProfile.isNotEmpty()) deletedProfileEpochs[cleanProfile] ?: 0L else 0L) +
      (if (key.isNotEmpty()) deletedKeyEpochs[key] ?: 0L else 0L)
  }

  /**
   * Captures a monotonic mutation epoch for `(profileId, account)` before an async unlock begins.
   * Any subsequent manual delete, profile delete, or vault reset increments this epoch under [vaultLock],
   * preventing an in-flight async save from ever resurrecting a deleted credential.
   */
  fun snapshotEntryEpoch(profileId: String?, account: String): Long =
    synchronized(vaultLock) { currentEntryEpochLocked(profileId, account) }

  /** True only when the phone has a strong biometric or device lock screen (PIN/pattern/password) enrolled. */
  fun isDeviceAuthAvailable(): Boolean {
    return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
      val mgr = BiometricManager.from(appContext)
      mgr.canAuthenticate(API30_AUTHENTICATORS) == BiometricManager.BIOMETRIC_SUCCESS
    } else {
      val km = appContext.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
      km?.isDeviceSecure == true
    }
  }

  /**
   * Checks Keystore `KeyInfo` to determine whether the vault private key is actually inside
   * Trusted Execution Environment (TEE) or StrongBox secure hardware.
   */
  fun isKeyHardwareBacked(): Boolean {
    return try {
      synchronized(vaultLock) {
        val entry = getExistingKeyPairLocked() ?: return false
        val factory = KeyFactory.getInstance(entry.privateKey.algorithm, ANDROID_KEYSTORE)
        val info = factory.getKeySpec(entry.privateKey, KeyInfo::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
          info.securityLevel == KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT ||
            info.securityLevel == KeyProperties.SECURITY_LEVEL_STRONGBOX
        } else {
          @Suppress("DEPRECATION")
          info.isInsideSecureHardware
        }
      }
    } catch (_: Exception) {
      false
    }
  }

  /**
   * Safely inspects whether a valid saved password exists for `(profileId, account)`.
   * Never throws on Keystore errors; distinguishes permanent invalidation (resets stale entries)
   * from transient Keystore unavailability (preserves entries).
   */
  fun inspectSavedPassword(profileId: String?, account: String): SavedPasswordState {
    val key = scopedKey(profileId, account)
    if (key.isEmpty()) return SavedPasswordState.NONE
    return synchronized(vaultLock) {
      val raw = prefs.getString(key, null) ?: return@synchronized SavedPasswordState.NONE
      val decoded = runCatching { Base64.decode(raw, Base64.NO_WRAP) }.getOrNull()
        ?: return@synchronized SavedPasswordState.NONE
      if (HybridVaultCodec.parse(decoded) == null) {
        return@synchronized SavedPasswordState.NONE
      }
      try {
        if (getExistingKeyPairLocked() != null) {
          SavedPasswordState.AVAILABLE
        } else {
          SavedPasswordState.NONE
        }
      } catch (_: KeyPermanentlyInvalidatedException) {
        resetInvalidatedVaultLocked()
        SavedPasswordState.INVALIDATED
      } catch (_: Exception) {
        // UnrecoverableKeyException / ProviderException / KeyStoreException can come from transient
        // Keystore2 service glitches; preserve stored ciphertexts and never wipe the vault unless
        // permanent invalidation is explicitly confirmed.
        SavedPasswordState.TEMPORARILY_UNAVAILABLE
      }
    }
  }

  fun hasSavedPassword(profileId: String?, account: String): Boolean =
    inspectSavedPassword(profileId, account) == SavedPasswordState.AVAILABLE

  /**
   * Encrypts and stores `(profileId, account) -> password` atomically under [vaultLock].
   * [isStillValid] is verified INSIDE [vaultLock] immediately before committing so an async save
   * racing with profile edit/deletion can NEVER re-insert stale credentials.
   */
  fun saveGuarded(
    profileId: String?,
    account: String,
    password: String,
    expectedEntryEpoch: Long? = null,
    isStillValid: () -> Boolean = { true },
  ): VaultSaveResult {
    val key = scopedKey(profileId, account)
    if (key.isEmpty()) {
      return VaultSaveResult.Failed("用户名不能为空")
    }
    try {
      ArdCrypto.validateCredentials(account.trim(), password)
    } catch (e: MacUnlockException) {
      return VaultSaveResult.Failed(e.message ?: "凭据格式无效")
    }
    if (!isDeviceAuthAvailable()) {
      return VaultSaveResult.Failed("请先在手机系统设置中开启锁屏密码或生物识别，才能加密保存 Mac 密码")
    }
    return try {
      synchronized(vaultLock) {
        if (!isStillValid()) {
          return VaultSaveResult.Failed("目标设备或配置已变更，已取消保存密码")
        }
        if (expectedEntryEpoch != null && currentEntryEpochLocked(profileId, account) != expectedEntryEpoch) {
          return VaultSaveResult.Failed("该账号凭据已被清除，已取消保存密码")
        }
        cleanupLegacyKeyLocked()
        val entry = getOrCreateKeyPairLocked()
        val rsaPubKey = KeyFactory.getInstance("RSA")
          .generatePublic(X509EncodedKeySpec(entry.certificate.publicKey.encoded))
        val packed = HybridVaultCodec.seal(rsaPubKey, key, password)
        val encoded = Base64.encodeToString(packed, Base64.NO_WRAP)
        if (!isStillValid()) {
          return VaultSaveResult.Failed("目标设备或配置已变更，已取消保存密码")
        }
        if (expectedEntryEpoch != null && currentEntryEpochLocked(profileId, account) != expectedEntryEpoch) {
          return VaultSaveResult.Failed("该账号凭据已被清除，已取消保存密码")
        }
        if (prefs.edit().putString(key, encoded).commit()) {
          VaultSaveResult.Saved
        } else {
          VaultSaveResult.Failed("写入本地安全库失败")
        }
      }
    } catch (_: KeyPermanentlyInvalidatedException) {
      synchronized(vaultLock) { resetInvalidatedVaultLocked() }
      VaultSaveResult.Failed("系统安全密钥已因生物识别变更而重置，请重试保存")
    } catch (e: Exception) {
      VaultSaveResult.Failed("安全库暂时不可用：${e.localizedMessage ?: "未知错误"}")
    }
  }

  fun delete(profileId: String?, account: String): Boolean {
    val key = scopedKey(profileId, account)
    if (key.isEmpty()) return true
    return synchronized(vaultLock) {
      deletedKeyEpochs[key] = (deletedKeyEpochs[key] ?: 0L) + 1L
      prefs.edit().remove(key).commit()
    }
  }

  /**
   * Synchronously deletes all saved credentials belonging to [profileId] under [vaultLock].
   * Returns `true` only when no credentials existed or the deletion durably committed to disk.
   */
  fun deleteForProfile(profileId: String): Boolean {
    val clean = profileId.trim()
    if (clean.isEmpty()) return true
    val prefix = "$clean::"
    return synchronized(vaultLock) {
      deletedProfileEpochs[clean] = (deletedProfileEpochs[clean] ?: 0L) + 1L
      val editor = prefs.edit()
      var changed = false
      for (k in prefs.all.keys) {
        if (k.startsWith(prefix)) {
          editor.remove(k)
          changed = true
        }
      }
      if (!changed) true else editor.commit()
    }
  }

  /**
   * Authenticates the user via system BiometricPrompt (CryptoObject on API 30+,
   * BiometricPrompt + Keyguard confirm-credential fallback on API 28–29) and decrypts the saved Mac password.
   * Refuses to decrypt if the device has no lock screen / strong biometric enrolled.
   */
  suspend fun loadWithBiometrics(
    activity: FragmentActivity,
    profileId: String?,
    account: String,
    deviceDisplayName: String,
  ): String {
    val key = scopedKey(profileId, account)
    if (key.isEmpty()) {
      throw MacUnlockException.Cancelled()
    }
    if (!isDeviceAuthAvailable()) {
      throw MacUnlockException.BiometricFailed("手机未开启锁屏密码或生物识别，已拒绝读取已保存密码")
    }

    val envelope = withContext(Dispatchers.IO) {
      val encoded = synchronized(vaultLock) { prefs.getString(key, null) }
        ?: throw MacUnlockException.CryptoFailed("未找到已保存的密码，请重新手动输入")
      val packed = runCatching { Base64.decode(encoded, Base64.NO_WRAP) }.getOrNull()
        ?: throw MacUnlockException.CryptoFailed("本地已保存的密码格式已过期，请重新输入并保存")
      HybridVaultCodec.parse(packed)
        ?: throw MacUnlockException.CryptoFailed("本地已保存的密码已升级为认证绑定格式，请重新输入并保存")
    }

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
      val decryptCipher = withContext(Dispatchers.IO) {
        initDecryptCipherOrReset()
      }
      val authedCipher = withContext(Dispatchers.Main.immediate) {
        authenticateApi30CryptoOnMain(activity, deviceDisplayName, decryptCipher)
      }
      return withContext(Dispatchers.IO) {
        try {
          HybridVaultCodec.openWithUnwrapCipher(authedCipher, envelope, key)
        } catch (_: UserNotAuthenticatedException) {
          throw MacUnlockException.BiometricFailed("身份验证已过期，请重新验证")
        } catch (_: Exception) {
          throw MacUnlockException.CryptoFailed("本地已保存的密码无法解密，请重新输入并保存")
        }
      }
    } else {
      // API 28-29: BiometricPrompt first; if a Class 2 biometric didn't unlock the Keystore 15s window,
      // transparently fall back to KeyguardManager.createConfirmDeviceCredentialIntent and retry once.
      withContext(Dispatchers.Main.immediate) {
        authenticateLegacyOnMain(activity, deviceDisplayName)
      }
      return try {
        decryptLegacyOnce(envelope, key)
      } catch (_: UserNotAuthenticatedException) {
        withContext(Dispatchers.Main.immediate) {
          confirmDeviceCredentialLegacyOnMain(activity, deviceDisplayName)
        }
        try {
          decryptLegacyOnce(envelope, key)
        } catch (_: UserNotAuthenticatedException) {
          throw MacUnlockException.BiometricFailed("系统锁屏凭据认证未解锁安全库，请手动输入密码")
        }
      }
    }
  }

  private suspend fun decryptLegacyOnce(
    envelope: HybridVaultCodec.ParsedEnvelope,
    scopedKey: String,
  ): String = withContext(Dispatchers.IO) {
    try {
      val cipher = initDecryptCipherOrReset()
      HybridVaultCodec.openWithUnwrapCipher(cipher, envelope, scopedKey)
    } catch (e: UserNotAuthenticatedException) {
      throw e
    } catch (e: MacUnlockException) {
      throw e
    } catch (_: Exception) {
      throw MacUnlockException.CryptoFailed("本地已保存的密码无法解密，请重新输入并保存")
    }
  }

  private fun initDecryptCipherOrReset(): Cipher {
    return try {
      synchronized(vaultLock) {
        val entry = getExistingKeyPairLocked()
          ?: throw MacUnlockException.CryptoFailed("本地安全密钥已失效，请重新输入并保存密码")
        Cipher.getInstance(HybridVaultCodec.RSA_OAEP_TRANSFORMATION).apply {
          init(Cipher.DECRYPT_MODE, entry.privateKey, HybridVaultCodec.oaepSpec())
        }
      }
    } catch (e: UserNotAuthenticatedException) {
      throw e
    } catch (e: MacUnlockException) {
      throw e
    } catch (_: KeyPermanentlyInvalidatedException) {
      synchronized(vaultLock) { resetInvalidatedVaultLocked() }
      throw MacUnlockException.CryptoFailed("检测到手机生物识别变更，已重置本地加密密码，请重新输入并保存")
    } catch (e: Exception) {
      // Do not wipe stored credentials on transient Keystore service errors (e.g. UnrecoverableKeyException)
      throw MacUnlockException.CryptoFailed("安全库暂时不可用，请稍后重试或手动输入密码（${e.localizedMessage ?: "Keystore 错误"}）")
    }
  }

  private suspend fun authenticateApi30CryptoOnMain(
    activity: FragmentActivity,
    deviceDisplayName: String,
    cipher: Cipher,
  ): Cipher = suspendCancellableCoroutine { cont ->
    if (activity.isFinishing || activity.isDestroyed || activity.supportFragmentManager.isStateSaved) {
      cont.resumeWithException(MacUnlockException.Cancelled())
      return@suspendCancellableCoroutine
    }
    val executor = ContextCompat.getMainExecutor(activity)
    val prompt = BiometricPrompt(
      activity,
      executor,
      object : BiometricPrompt.AuthenticationCallback() {
        override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
          if (!cont.isActive) return
          val authed = result.cryptoObject?.cipher
          if (authed != null) {
            cont.resume(authed)
          } else {
            cont.resumeWithException(MacUnlockException.BiometricFailed("系统未返回认证绑定密钥句柄"))
          }
        }

        override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
          if (!cont.isActive) return
          if (errorCode == BiometricPrompt.ERROR_USER_CANCELED ||
            errorCode == BiometricPrompt.ERROR_NEGATIVE_BUTTON ||
            errorCode == BiometricPrompt.ERROR_CANCELED
          ) {
            cont.resumeWithException(MacUnlockException.Cancelled())
          } else {
            cont.resumeWithException(MacUnlockException.BiometricFailed(errString.toString()))
          }
        }
      },
    )

    val info = BiometricPrompt.PromptInfo.Builder()
      .setTitle("解锁 $deviceDisplayName")
      .setSubtitle("验证指纹或锁屏密码以读取已加密保存的 Mac 密码")
      .setAllowedAuthenticators(API30_AUTHENTICATORS)
      .build()

    cont.invokeOnCancellation {
      executor.execute { runCatching { prompt.cancelAuthentication() } }
    }
    try {
      prompt.authenticate(info, BiometricPrompt.CryptoObject(cipher))
    } catch (e: Exception) {
      if (cont.isActive) {
        cont.resumeWithException(MacUnlockException.BiometricFailed("无法拉起系统身份验证：${e.localizedMessage ?: "未知错误"}"))
      }
    }
  }

  @Suppress("DEPRECATION")
  private suspend fun authenticateLegacyOnMain(
    activity: FragmentActivity,
    deviceDisplayName: String,
  ) = suspendCancellableCoroutine { cont ->
    if (activity.isFinishing || activity.isDestroyed || activity.supportFragmentManager.isStateSaved) {
      cont.resumeWithException(MacUnlockException.Cancelled())
      return@suspendCancellableCoroutine
    }
    val executor = ContextCompat.getMainExecutor(activity)
    val prompt = BiometricPrompt(
      activity,
      executor,
      object : BiometricPrompt.AuthenticationCallback() {
        override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
          if (cont.isActive) cont.resume(Unit)
        }

        override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
          if (!cont.isActive) return
          if (errorCode == BiometricPrompt.ERROR_USER_CANCELED ||
            errorCode == BiometricPrompt.ERROR_NEGATIVE_BUTTON ||
            errorCode == BiometricPrompt.ERROR_CANCELED
          ) {
            cont.resumeWithException(MacUnlockException.Cancelled())
          } else {
            cont.resumeWithException(MacUnlockException.BiometricFailed(errString.toString()))
          }
        }
      },
    )

    val info = BiometricPrompt.PromptInfo.Builder()
      .setTitle("解锁 $deviceDisplayName")
      .setSubtitle("验证身份以读取已加密保存的 Mac 密码")
      .setDeviceCredentialAllowed(true)
      .build()

    cont.invokeOnCancellation {
      executor.execute { runCatching { prompt.cancelAuthentication() } }
    }
    try {
      prompt.authenticate(info)
    } catch (e: Exception) {
      if (cont.isActive) {
        cont.resumeWithException(MacUnlockException.BiometricFailed("无法拉起系统身份验证：${e.localizedMessage ?: "未知错误"}"))
      }
    }
  }

  @Suppress("DEPRECATION")
  private suspend fun confirmDeviceCredentialLegacyOnMain(
    activity: FragmentActivity,
    deviceDisplayName: String,
  ) = suspendCancellableCoroutine { cont ->
    if (activity.isFinishing || activity.isDestroyed) {
      cont.resumeWithException(MacUnlockException.Cancelled())
      return@suspendCancellableCoroutine
    }
    val km = appContext.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
    val intent = km?.createConfirmDeviceCredentialIntent(
      "验证手机锁屏密码",
      "确认身份以解锁「$deviceDisplayName」安全库密钥",
    )
    if (intent == null) {
      cont.resumeWithException(MacUnlockException.BiometricFailed("系统不支持拉起锁屏凭据确认，请手动输入密码"))
      return@suspendCancellableCoroutine
    }

    val executor = ContextCompat.getMainExecutor(activity)
    val regKey = "lounge_confirm_cred_${legacyConfirmSeq.incrementAndGet()}"
    var launcher: ActivityResultLauncher<android.content.Intent>? = null
    launcher = activity.activityResultRegistry.register(
      regKey,
      ActivityResultContracts.StartActivityForResult(),
    ) { res ->
      runCatching { launcher?.unregister() }
      if (!cont.isActive) return@register
      if (res.resultCode == Activity.RESULT_OK) {
        cont.resume(Unit)
      } else {
        cont.resumeWithException(MacUnlockException.Cancelled())
      }
    }
    cont.invokeOnCancellation {
      executor.execute { runCatching { launcher.unregister() } }
    }
    try {
      launcher.launch(intent)
    } catch (e: Exception) {
      runCatching { launcher.unregister() }
      if (cont.isActive) {
        cont.resumeWithException(MacUnlockException.BiometricFailed("无法拉起系统锁屏验证：${e.localizedMessage ?: "未知错误"}"))
      }
    }
  }

  private fun resetInvalidatedVaultLocked() {
    globalVaultEpoch += 1L
    runCatching {
      val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
      if (ks.containsAlias(KEY_ALIAS)) ks.deleteEntry(KEY_ALIAS)
    }
    prefs.edit().clear().commit()
  }

  private fun cleanupLegacyKeyLocked() {
    runCatching {
      val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
      if (ks.containsAlias(LEGACY_KEY_ALIAS)) {
        ks.deleteEntry(LEGACY_KEY_ALIAS)
      }
    }
  }

  private fun getExistingKeyPairLocked(): KeyStore.PrivateKeyEntry? {
    val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
    return ks.getEntry(KEY_ALIAS, null) as? KeyStore.PrivateKeyEntry
  }

  @Suppress("DEPRECATION")
  private fun getOrCreateKeyPairLocked(): KeyStore.PrivateKeyEntry {
    getExistingKeyPairLocked()?.let { return it }
    val kpg = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_RSA, ANDROID_KEYSTORE)
    val builder = KeyGenParameterSpec.Builder(
      KEY_ALIAS,
      KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
    )
      .setKeySize(2048)
      .setDigests(KeyProperties.DIGEST_SHA256, KeyProperties.DIGEST_SHA1)
      .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_RSA_OAEP)
      .setUserAuthenticationRequired(true)

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
      builder.setUserAuthenticationParameters(
        0,
        KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL,
      )
    } else {
      builder.setUserAuthenticationValidityDurationSeconds(15)
    }

    kpg.initialize(builder.build())
    kpg.generateKeyPair()
    return getExistingKeyPairLocked()
      ?: throw IllegalStateException("AndroidKeyStore keypair unavailable after generation")
  }

  companion object {
    const val PREFS_NAME = "lounge_unlock_vault"
    private const val ANDROID_KEYSTORE = "AndroidKeyStore"
    private const val LEGACY_KEY_ALIAS = "lounge_mac_unlock_aes_v1"
    private const val KEY_ALIAS = "lounge_mac_unlock_rsa_v2"
    private const val API30_AUTHENTICATORS =
      BiometricManager.Authenticators.BIOMETRIC_STRONG or BiometricManager.Authenticators.DEVICE_CREDENTIAL
  }
}
