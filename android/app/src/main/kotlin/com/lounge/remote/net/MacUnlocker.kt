package com.lounge.remote.net

import com.lounge.remote.data.LoungeJson
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.Serializable
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import com.lounge.remote.data.EndpointUrlBuilder
import java.io.DataInputStream
import java.io.EOFException
import java.io.IOException
import java.math.BigInteger
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Cipher
import javax.crypto.spec.SecretKeySpec
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

data class MacWakeStatus(
  val screenLocked: Boolean? = null,
  val clamshellClosed: Boolean? = null,
  val verified: Boolean = true,
  val verifiedAddress: InetAddress? = null,
)

@Serializable
data class DebugWakeResponse(
  val pointerReady: Boolean? = null,
  val screenLocked: Boolean? = null,
  val clamshellClosed: Boolean? = null,
  val screen: String? = null,
)

/**
 * Strictly validates `/api/debug` responses from Lounge Mac server.
 * Rejects arbitrary/empty JSON objects (`{}`), missing mandatory fields, or non-JSON payloads.
 */
object DebugWakeParser {
  fun parseVerified(body: String, verifiedAddress: InetAddress? = null): MacWakeStatus {
    val decoded = runCatching { LoungeJson.decodeFromString<DebugWakeResponse>(body) }.getOrNull()
      ?: return MacWakeStatus(verified = false)
    if (decoded.pointerReady == null ||
      decoded.screenLocked == null ||
      decoded.clamshellClosed == null ||
      decoded.screen == null
    ) {
      return MacWakeStatus(verified = false)
    }
    return MacWakeStatus(
      screenLocked = decoded.screenLocked,
      clamshellClosed = decoded.clamshellClosed,
      verified = true,
      verifiedAddress = verifiedAddress,
    )
  }
}

/**
 * Hardened `/api/debug` HTTP verifier shared between [RemoteClient] and JVM unit tests:
 * - Disables all HTTP/HTTPS redirects (`followRedirects(false)`, `followSslRedirects(false)`).
 * - Captures the actual connected peer [InetAddress] via a network interceptor so TCP 5900 ARD
 *   connects to the exact IP that authenticated our Bearer token (zero DNS rebinding).
 * - Rejects HTTP 401/403 with [MacUnlockException.PairingInvalid], rejects 3xx/non-2xx, and
 *   strictly validates required Lounge `/api/debug` fields via [DebugWakeParser].
 */
object DebugWakeHttpClient {
  private class PeerAddressMismatchException : IOException("Resolved peer address changed")

  private class PeerAddressTag(
    val expectedAddress: InetAddress? = null,
  ) {
    @Volatile
    var address: InetAddress? = null

    @Volatile
    var addressMismatched: Boolean = false
  }

  fun newClient(baseClient: OkHttpClient = OkHttpClient()): OkHttpClient =
    baseClient.newBuilder()
      .connectTimeout(2500, TimeUnit.MILLISECONDS)
      .readTimeout(2500, TimeUnit.MILLISECONDS)
      .proxy(Proxy.NO_PROXY)
      .followRedirects(false)
      .followSslRedirects(false)
      .addNetworkInterceptor { chain ->
        val req = chain.request()
        val conn = chain.connection()
        val peerAddr = conn?.socket()?.inetAddress
        val routeProxy = conn?.route()?.proxy
        val tag = req.tag(PeerAddressTag::class.java)
        if (tag != null) {
          if (routeProxy != Proxy.NO_PROXY || peerAddr == null) {
            throw IOException("Direct non-proxied peer address required")
          }
          tag.address = peerAddr
          // Enforce pinned IP BEFORE chain.proceed(req) so Bearer token is NEVER sent to a different peer!
          if (tag.expectedAddress != null && peerAddr != tag.expectedAddress) {
            tag.addressMismatched = true
            throw PeerAddressMismatchException()
          }
        }
        chain.proceed(req)
      }
      .build()

  suspend fun query(
    client: OkHttpClient,
    host: String,
    port: Int,
    token: String,
    expectedAddress: InetAddress? = null,
  ): MacWakeStatus {
    if (!EndpointUrlBuilder.isValidToken(token)) {
      return MacWakeStatus(verified = false)
    }
    val url = EndpointUrlBuilder.buildHttpUrl(host, port, listOf("api", "debug"))
      ?: return MacWakeStatus(verified = false)
    val peerTag = PeerAddressTag(expectedAddress = expectedAddress)
    val req = Request.Builder()
      .url(url)
      .header("Authorization", "Bearer $token")
      .tag(PeerAddressTag::class.java, peerTag)
      .get()
      .build()
    val call = client.newCall(req)
    return suspendCancellableCoroutine { cont ->
      cont.invokeOnCancellation { call.cancel() }
      call.enqueue(
        object : Callback {
          override fun onFailure(call: Call, e: IOException) {
            if (!cont.isActive) return
            if (e is PeerAddressMismatchException || peerTag.addressMismatched) {
              cont.resumeWithException(MacUnlockException.TargetChanged())
            } else {
              cont.resume(MacWakeStatus(verified = false))
            }
          }

          override fun onResponse(call: Call, response: Response) {
            response.use { resp ->
              if (!cont.isActive) return
              if (resp.code == 401 || resp.code == 403) {
                cont.resumeWithException(
                  MacUnlockException.PairingInvalid("目标 Mac 拒绝了配对 Token (HTTP ${resp.code})，已中止解锁"),
                )
                return
              }
              if (!resp.isSuccessful) {
                cont.resume(MacWakeStatus(verified = false))
                return
              }
              val peerAddr = peerTag.address
              if (peerAddr == null) {
                cont.resume(MacWakeStatus(verified = false))
                return
              }
              if (expectedAddress != null && peerAddr != expectedAddress) {
                cont.resumeWithException(MacUnlockException.TargetChanged())
                return
              }
              val bodyStr = runCatching { resp.body?.string().orEmpty() }.getOrNull()
              if (bodyStr == null) {
                cont.resume(MacWakeStatus(verified = false))
                return
              }
              cont.resume(DebugWakeParser.parseVerified(bodyStr, verifiedAddress = peerAddr))
            }
          }
        },
      )
    }
  }
}

enum class MacUnlockOutcome {
  ALREADY_UNLOCKED,
  UNLOCKED,
  STILL_LOCKED,
  STATUS_UNKNOWN,
}

data class MacUnlockResult(
  val outcome: MacUnlockOutcome,
  val keepalive: RfbKeepaliveSession? = null,
  val authenticated: Boolean = false,
  val verifiedAddress: InetAddress? = null,
)

sealed class MacUnlockException(message: String) : Exception(message) {
  class InvalidHost(msg: String = "未配置 Mac 主机地址") : MacUnlockException(msg)
  class InvalidCredentials(detail: String) : MacUnlockException(detail)
  class PairingInvalid(detail: String) : MacUnlockException(detail)
  class PairingUnverified(
    detail: String = "未能验证目标 Mac 的配对服务状态，为防凭据发往错误主机已中止解锁",
  ) : MacUnlockException(detail)
  class ConnectionFailed(detail: String) : MacUnlockException("无法连接 Mac 屏幕共享 (5900)：$detail")
  class UnsupportedProtocol(detail: String) : MacUnlockException("协议不兼容：$detail")
  class AuthenticationFailed : MacUnlockException("Mac 用户名或密码错误")
  class CryptoFailed(detail: String = "加密握手失败") : MacUnlockException(detail)
  class BiometricFailed(detail: String) : MacUnlockException("身份验证失败：$detail")
  class TargetChanged : MacUnlockException("目标设备或连接地址已变更，已中止解锁")
  class Cancelled : MacUnlockException("已取消认证")
}

/**
 * Pure JVM Apple Remote Desktop (ARD Auth Type 30) & RFB 3.8 framing/crypto helpers.
 * Deterministic and directly covered by JVM unit tests.
 */
object ArdCrypto {
  const val MAX_ARD_FIELD_BYTES = 63
  private val secureRandom = SecureRandom()

  /**
   * Apple ARD Auth Type 30 encodes username and password as two fixed 64-byte NUL-terminated UTF-8 fields
   * (max 63 payload bytes + 1 NUL byte each). Rejecting empty, NUL-containing, or >63-byte values ensures
   * what we authenticate and what we store always match byte-for-byte without silent truncation.
   */
  fun validateCredentials(username: String, password: String) {
    if (username.isEmpty() || password.isEmpty()) {
      throw MacUnlockException.InvalidCredentials("Mac 用户名和密码不能为空")
    }
    if (username.indexOf('\u0000') >= 0 || password.indexOf('\u0000') >= 0) {
      throw MacUnlockException.InvalidCredentials("用户名或密码包含非法空字符")
    }
    val userBytes = username.toByteArray(Charsets.UTF_8)
    val passBytes = password.toByteArray(Charsets.UTF_8)
    val userLen = userBytes.size
    val passLen = passBytes.size
    userBytes.fill(0)
    passBytes.fill(0)
    if (userLen > MAX_ARD_FIELD_BYTES) {
      throw MacUnlockException.InvalidCredentials("Mac 用户名超过苹果 ARD 协议 63 字节上限")
    }
    if (passLen > MAX_ARD_FIELD_BYTES) {
      throw MacUnlockException.InvalidCredentials("Mac 密码超过苹果 ARD 协议 63 字节上限")
    }
  }

  fun toUnsignedFixedBytes(value: BigInteger, length: Int): ByteArray {
    if (value.signum() < 0 || length <= 0) {
      throw MacUnlockException.CryptoFailed()
    }
    val raw = value.toByteArray()
    var firstNonZero = 0
    while (firstNonZero < raw.size && raw[firstNonZero] == 0.toByte()) {
      firstNonZero += 1
    }
    val sigLen = raw.size - firstNonZero
    if (sigLen > length) {
      throw MacUnlockException.CryptoFailed()
    }
    val out = ByteArray(length)
    if (sigLen > 0) {
      System.arraycopy(raw, firstNonZero, out, length - sigLen, sigLen)
    }
    return out
  }

  fun computeArdHandshake(
    generator: Int,
    keyLen: Int,
    primeBytes: ByteArray,
    serverPubBytes: ByteArray,
    username: String,
    password: String,
    privateKeyBytes: ByteArray? = null,
  ): ByteArray {
    validateCredentials(username, password)
    if (keyLen !in 64..512 || primeBytes.size != keyLen || serverPubBytes.size != keyLen || generator <= 0) {
      throw MacUnlockException.UnsupportedProtocol("不支持的 DH 参数 (g=$generator, len=$keyLen)")
    }
    val p = BigInteger(1, primeBytes)
    val serverPub = BigInteger(1, serverPubBytes)
    val g = BigInteger.valueOf(generator.toLong())
    if (p <= BigInteger.ONE || serverPub <= BigInteger.ZERO || serverPub >= p) {
      throw MacUnlockException.CryptoFailed()
    }

    val privBytes = if (privateKeyBytes != null) {
      privateKeyBytes.copyOf()
    } else {
      val privLen = minOf(32, keyLen)
      ByteArray(privLen).also { buf ->
        secureRandom.nextBytes(buf)
        buf[0] = (buf[0].toInt() or 0x40).toByte()
        buf[privLen - 1] = (buf[privLen - 1].toInt() or 0x01).toByte()
      }
    }

    var sharedSecret: ByteArray? = null
    var aesKey: ByteArray? = null
    var plain: ByteArray? = null
    return try {
      val a = BigInteger(1, privBytes)
      val clientPub = toUnsignedFixedBytes(g.modPow(a, p), keyLen)
      sharedSecret = toUnsignedFixedBytes(serverPub.modPow(a, p), keyLen)
      aesKey = MessageDigest.getInstance("MD5").digest(sharedSecret)

      // Plaintext = 64B null-terminated username + 64B null-terminated password (128B total)
      plain = ByteArray(128)
      val userBytes = username.toByteArray(Charsets.UTF_8)
      val passBytes = password.toByteArray(Charsets.UTF_8)
      try {
        System.arraycopy(userBytes, 0, plain, 0, userBytes.size)
        System.arraycopy(passBytes, 0, plain, 64, passBytes.size)
      } finally {
        userBytes.fill(0)
        passBytes.fill(0)
      }

      val cipher = Cipher.getInstance("AES/ECB/NoPadding")
      cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(aesKey, "AES"))
      val encrypted = cipher.doFinal(plain)
      if (encrypted.size != 128) throw MacUnlockException.CryptoFailed()

      ByteArray(128 + keyLen).also { response ->
        System.arraycopy(encrypted, 0, response, 0, 128)
        System.arraycopy(clientPub, 0, response, 128, keyLen)
      }
    } catch (e: MacUnlockException) {
      throw e
    } catch (_: Exception) {
      throw MacUnlockException.CryptoFailed()
    } finally {
      privBytes.fill(0)
      sharedSecret?.fill(0)
      aesKey?.fill(0)
      plain?.fill(0)
    }
  }

  fun rfbPointerEvent(x: Int, y: Int): ByteArray {
    val ux = x and 0xFFFF
    val uy = y and 0xFFFF
    return byteArrayOf(
      5,
      0,
      ((ux ushr 8) and 0xFF).toByte(),
      (ux and 0xFF).toByte(),
      ((uy ushr 8) and 0xFF).toByte(),
      (uy and 0xFF).toByte(),
    )
  }

  fun rfbKeyEvent(keysym: Int, down: Boolean): ByteArray = byteArrayOf(
    4,
    if (down) 1 else 0,
    0,
    0,
    ((keysym ushr 24) and 0xFF).toByte(),
    ((keysym ushr 16) and 0xFF).toByte(),
    ((keysym ushr 8) and 0xFF).toByte(),
    (keysym and 0xFF).toByte(),
  )

  fun x11Keysym(codePoint: Int): Int =
    if (codePoint in 0x20..0x7E) codePoint else (0x0100_0000 or codePoint)
}

/**
 * Zero-video-bandwidth Apple Screen Sharing (RFB 3.8, shared=1) keepalive session.
 * Held ONLY while MacBook's lid is physically shut without an external monitor so macOS
 * `screensharingd` (`assertonlidclose`) prevents Clamshell Sleep from turning off the display
 * and re-locking 15 seconds after unlock.
 */
class RfbKeepaliveSession internal constructor(
  private val socket: Socket,
) {
  private val stateLock = Any()
  private var stopped = false
  private var started = false
  private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
  private var onEndedCallback: (() -> Unit)? = null

  fun start(onEnded: () -> Unit) {
    val alreadyStopped = synchronized(stateLock) {
      if (stopped) return@synchronized true
      if (started) return
      started = true
      onEndedCallback = onEnded
      false
    }
    if (alreadyStopped) {
      onEnded()
      return
    }

    runCatching { socket.soTimeout = 0 }

    scope.launch {
      val buf = ByteArray(4096)
      try {
        val input = socket.getInputStream()
        while (isActive && !isStopped()) {
          val n = input.read(buf)
          if (n < 0) break
        }
      } catch (_: IOException) {
        // Socket closed or dropped
      } finally {
        stop()
      }
    }

    scope.launch {
      try {
        val out = socket.getOutputStream()
        while (isActive && !isStopped()) {
          delay(25_000L)
          if (isStopped()) break
          out.write(NOOP_SET_ENCODINGS)
          out.flush()
        }
      } catch (_: IOException) {
        stop()
      }
    }
  }

  private fun isStopped(): Boolean = synchronized(stateLock) { stopped }

  fun stop() {
    val cb = synchronized(stateLock) {
      if (stopped) return
      stopped = true
      val c = onEndedCallback
      onEndedCallback = null
      c
    }
    runCatching { socket.close() }
    scope.cancel()
    cb?.invoke()
  }

  companion object {
    private val NOOP_SET_ENCODINGS = byteArrayOf(0x02, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00)
  }
}

/**
 * Official Apple Screen Sharing (RFB 3.8 + ARD Diffie-Hellman Auth Type 30) client
 * that authenticates directly with macOS `screensharingd` on port 5900 and unlocks the Mac safely.
 *
 * Security design:
 * - Pre-check MUST verify the paired Lounge server (strict `/api/debug` schema, no redirects) and
 *   pin its resolved peer [InetAddress]; TCP 5900 connects directly to that exact IP (zero DNS rebinding).
 * - Re-verifies target snapshot immediately before computing & transmitting ARD credentials.
 * - Credentials are ONLY transmitted inside the DH + MD5 + AES-128-ECB ARD Auth Type 30 handshake.
 * - NEVER sends plaintext password keystrokes via unencrypted RFB `KeyEvent` messages.
 * - Post-ARD polling enforces a unified elapsed-realtime deadline (including deep sleep) and reports
 *   `STILL_LOCKED` ONLY when the final poll verified `screenLocked == true`.
 */
object MacUnlocker {
  private const val CONNECT_TIMEOUT_MS = 6_000
  private const val READ_TIMEOUT_MS = 8_000
  private const val POST_ARD_POLL_ATTEMPTS = 6
  private const val POST_ARD_POLL_INTERVAL_MS = 250L
  private const val POST_ARD_POLL_TIMEOUT_MS = 2_500L
  private const val POST_TYPE_POLL_ATTEMPTS = 10
  private const val POST_TYPE_POLL_INTERVAL_MS = 220L
  private const val POST_TYPE_POLL_TIMEOUT_MS = 3_500L

  private fun defaultElapsedRealtimeMs(): Long = try {
    android.os.SystemClock.elapsedRealtime()
  } catch (_: Throwable) {
    // Pure JVM unit-test fallback where android.jar stubs throw RuntimeException("Stub!")
    System.nanoTime() / 1_000_000L
  }

  suspend fun unlock(
    host: String,
    port: Int = 5900,
    username: String,
    password: String,
    keepAliveIfClamshell: Boolean = true,
    requirePinnedAddress: Boolean = false,
    statusDispatcher: CoroutineDispatcher = Dispatchers.Main.immediate,
    pollAttempts: Int = POST_ARD_POLL_ATTEMPTS,
    pollIntervalMs: Long = POST_ARD_POLL_INTERVAL_MS,
    pollTimeoutMs: Long = POST_ARD_POLL_TIMEOUT_MS,
    postTypePollAttempts: Int = POST_TYPE_POLL_ATTEMPTS,
    postTypePollIntervalMs: Long = POST_TYPE_POLL_INTERVAL_MS,
    postTypePollTimeoutMs: Long = POST_TYPE_POLL_TIMEOUT_MS,
    clockMs: () -> Long = ::defaultElapsedRealtimeMs,
    verifyTargetBeforeCredentials: () -> Unit = {},
    checkMacStatus: suspend (expectedAddress: InetAddress?) -> MacWakeStatus,
    onStatus: suspend (String) -> Unit,
  ): MacUnlockResult {
    val cleanHost = host.trim().removePrefix("[").removeSuffix("]")
    if (cleanHost.isEmpty() || port !in 1..65535) {
      throw MacUnlockException.InvalidHost()
    }
    ArdCrypto.validateCredentials(username, password)

    suspend fun emitStatus(msg: String) {
      withContext(statusDispatcher) {
        onStatus(msg)
      }
    }

    // 0. Pre-check: MUST verify paired Mac server identity and pin its resolved IP before connecting to 5900!
    val preStatus = checkMacStatus(null)
    if (!preStatus.verified || (requirePinnedAddress && preStatus.verifiedAddress == null)) {
      throw MacUnlockException.PairingUnverified()
    }
    val pinnedAddr = preStatus.verifiedAddress
    if (preStatus.screenLocked == false) {
      emitStatus("Mac 当前已是解锁状态 ✅")
      return MacUnlockResult(
        outcome = MacUnlockOutcome.ALREADY_UNLOCKED,
        keepalive = null,
        authenticated = false,
        verifiedAddress = pinnedAddr,
      )
    }

    emitStatus("正在连接 Mac 屏幕共享 ($port)…")

    var pendingKeepalive: RfbKeepaliveSession? = null
    return try {
      withContext(Dispatchers.IO) {
        coroutineScope {
          val socket = Socket()
          val handedOff = AtomicBoolean(false)

          // Unblock blocking socket.connect() / input.readFully() IMMEDIATELY upon coroutine cancellation
          val cancelKiller = launch(Dispatchers.IO, start = CoroutineStart.UNDISPATCHED) {
            try {
              awaitCancellation()
            } finally {
              if (!handedOff.get()) {
                runCatching { socket.close() }
              }
            }
          }

          try {
            try {
              socket.tcpNoDelay = true
              socket.soTimeout = READ_TIMEOUT_MS
              val connectTarget = if (pinnedAddr != null) {
                InetSocketAddress(pinnedAddr, port)
              } else {
                InetSocketAddress(cleanHost, port)
              }
              socket.connect(connectTarget, CONNECT_TIMEOUT_MS)
            } catch (e: CancellationException) {
              throw e
            } catch (e: Exception) {
              coroutineContext.ensureActive()
              throw MacUnlockException.ConnectionFailed(e.localizedMessage ?: "连接超时或被拒绝")
            }

            val input = DataInputStream(socket.getInputStream())
            val output = socket.getOutputStream()

            fun writeAndFlush(bytes: ByteArray) {
              try {
                output.write(bytes)
                output.flush()
              } catch (e: IOException) {
                coroutineContext.ensureActive()
                throw MacUnlockException.ConnectionFailed(e.localizedMessage ?: "发送失败")
              }
            }

            fun readExact(count: Int): ByteArray {
              val buf = ByteArray(count)
              try {
                input.readFully(buf)
              } catch (_: EOFException) {
                coroutineContext.ensureActive()
                throw MacUnlockException.ConnectionFailed("连接被 Mac 关闭")
              } catch (e: IOException) {
                coroutineContext.ensureActive()
                throw MacUnlockException.ConnectionFailed(e.localizedMessage ?: "读取超时")
              }
              return buf
            }

            fun shouldKeepAlive(postStatus: MacWakeStatus): Boolean {
              if (!keepAliveIfClamshell) return false
              return postStatus.clamshellClosed == true ||
                (postStatus.clamshellClosed == null && preStatus.clamshellClosed == true)
            }

            suspend fun sendKey(keysym: Int) {
              writeAndFlush(ArdCrypto.rfbKeyEvent(keysym = keysym, down = true))
              delay(16L)
              writeAndFlush(ArdCrypto.rfbKeyEvent(keysym = keysym, down = false))
            }

            // 1. ProtocolVersion handshake (server sends 12 bytes e.g. "RFB 003.889\n")
            val serverVer = readExact(12)
            val verStr = String(serverVer, Charsets.US_ASCII)
            if (!verStr.startsWith("RFB ")) {
              throw MacUnlockException.UnsupportedProtocol("无效的 RFB 响应头")
            }
            writeAndFlush("RFB 003.008\n".toByteArray(Charsets.US_ASCII))

            // 2. Security types negotiation (require Auth Type 30 = Apple ARD Diffie-Hellman)
            val countByte = readExact(1)[0].toInt() and 0xFF
            if (countByte == 0) {
              throw MacUnlockException.UnsupportedProtocol("Mac 拒绝了连接")
            }
            val types = readExact(countByte)
            if (types.none { (it.toInt() and 0xFF) == 30 }) {
              throw MacUnlockException.UnsupportedProtocol("未检测到苹果 ARD (30) 认证方式")
            }

            emitStatus("正在进行苹果 ARD 加密认证…")
            writeAndFlush(byteArrayOf(30))

            // 3. Apple ARD Diffie-Hellman (Auth Type 30)
            val header = readExact(4)
            val generator = ((header[0].toInt() and 0xFF) shl 8) or (header[1].toInt() and 0xFF)
            val keyLen = ((header[2].toInt() and 0xFF) shl 8) or (header[3].toInt() and 0xFF)
            if (keyLen !in 64..512) {
              throw MacUnlockException.UnsupportedProtocol("不支持的 DH 密钥长度 $keyLen")
            }
            val primeData = readExact(keyLen)
            val serverPubData = readExact(keyLen)

            // Final target-snapshot guards right before computing & transmitting credentials over TCP 5900
            verifyTargetBeforeCredentials()
            val response = ArdCrypto.computeArdHandshake(
              generator = generator,
              keyLen = keyLen,
              primeBytes = primeData,
              serverPubBytes = serverPubData,
              username = username,
              password = password,
            )
            verifyTargetBeforeCredentials()
            writeAndFlush(response)

            // 4. SecurityResult (4B BE uint32: 0 == OK)
            val secRes = readExact(4)
            val secCode = ((secRes[0].toInt() and 0xFF) shl 24) or
              ((secRes[1].toInt() and 0xFF) shl 16) or
              ((secRes[2].toInt() and 0xFF) shl 8) or
              (secRes[3].toInt() and 0xFF)
            if (secCode != 0) {
              throw MacUnlockException.AuthenticationFailed()
            }

            // 5. ClientInit (shared = 1) + read ServerInit (includes framebuffer width & height)
            writeAndFlush(byteArrayOf(1))
            val srvInit = readExact(24)
            val fbW = ((srvInit[0].toInt() and 0xFF) shl 8) or (srvInit[1].toInt() and 0xFF)
            val fbH = ((srvInit[2].toInt() and 0xFF) shl 8) or (srvInit[3].toInt() and 0xFF)
            val nameLen = ((srvInit[20].toInt() and 0xFF) shl 24) or
              ((srvInit[21].toInt() and 0xFF) shl 16) or
              ((srvInit[22].toInt() and 0xFF) shl 8) or
              (srvInit[23].toInt() and 0xFF)
            if (nameLen in 1..65535) {
              readExact(nameLen)
            }

            emitStatus("认证成功，正在唤醒并等待 Mac 解锁…")

            // 6. Wake clamshell/HDMI display cleanly using center pointer nudge + Shift_L.
            // IMPORTANT: NEVER send Escape (0xFF1B) on modern macOS Lock Screen (triggers Display Sleep!).
            val cx = if (fbW >= 200) fbW / 2 else 640
            val cy = if (fbH >= 200) fbH / 2 else 360
            writeAndFlush(ArdCrypto.rfbPointerEvent(cx, cy))
            delay(70L)
            writeAndFlush(ArdCrypto.rfbPointerEvent((cx + 12) and 0xFFFF, (cy + 8) and 0xFFFF))
            sendKey(0xFFE1) // Shift_L wake tap

            suspend fun finishUnlocked(st: MacWakeStatus, labelKeep: String, labelPlain: String): MacUnlockResult {
              val wantKeep = shouldKeepAlive(st)
              // Emit final status BEFORE committing socket handoff so cancellation during emitStatus
              // still closes the socket cleanly in finally!
              emitStatus(if (wantKeep) labelKeep else labelPlain)
              coroutineContext.ensureActive()
              val keep = if (wantKeep) {
                handedOff.set(true)
                RfbKeepaliveSession(socket).also { pendingKeepalive = it }
              } else {
                null
              }
              return MacUnlockResult(
                outcome = MacUnlockOutcome.UNLOCKED,
                keepalive = keep,
                authenticated = true,
                verifiedAddress = pinnedAddr,
              )
            }

            // 7. First poll macOS lock state for ~1.5s under a unified elapsed-realtime deadline.
            // Some macOS configs unlock loginwindow directly via ARD Auth Type 30; if ALREADY unlocked,
            // STOP immediately so we NEVER type password characters into open desktop windows!
            var latestStatus = MacWakeStatus(screenLocked = null, clamshellClosed = preStatus.clamshellClosed, verified = false)
            val safeAttempts = pollAttempts.coerceAtLeast(1)
            val safeInterval = pollIntervalMs.coerceAtLeast(10L)
            val safeTimeoutMs = pollTimeoutMs.coerceAtLeast(50L)
            val deadlineMs = clockMs() + safeTimeoutMs

            for (attempt in 0 until safeAttempts) {
              val remainingBeforeDelay = deadlineMs - clockMs()
              if (remainingBeforeDelay <= 0L) {
                latestStatus = MacWakeStatus(verified = false)
                break
              }
              delay(minOf(safeInterval, remainingBeforeDelay))

              val remainingForPoll = deadlineMs - clockMs()
              if (remainingForPoll <= 0L) {
                latestStatus = MacWakeStatus(verified = false)
                break
              }

              val st = try {
                withTimeout(remainingForPoll) {
                  checkMacStatus(pinnedAddr)
                }
              } catch (_: TimeoutCancellationException) {
                coroutineContext.ensureActive()
                latestStatus = MacWakeStatus(verified = false)
                break
              }
              // Check elapsed-realtime deadline BEFORE acting on `st` so a response returning after
              // deep sleep past the deadline never establishes success or a keepalive session.
              if (clockMs() >= deadlineMs) {
                latestStatus = MacWakeStatus(verified = false)
                break
              }
              latestStatus = st
              if (st.verified && st.screenLocked == false) {
                return@coroutineScope finishUnlocked(
                  st = st,
                  labelKeep = "已解锁并开启合盖零流量保活 ✅",
                  labelPlain = "已通过苹果 ARD 通道安全解锁 ✅",
                )
              }
            }

            // Only type password into loginwindow if macOS explicitly confirmed `screenLocked == true`
            if (!(latestStatus.verified && latestStatus.screenLocked == true)) {
              emitStatus("已完成 ARD 认证与屏幕唤醒（未确认锁屏状态，为安全已跳过输入密码）")
              return@coroutineScope MacUnlockResult(
                outcome = MacUnlockOutcome.STATUS_UNKNOWN,
                keepalive = null,
                authenticated = true,
                verifiedAddress = pinnedAddr,
              )
            }

            emitStatus("检测到锁屏界面，正在自动输入密码…")

            // Gentle BackSpace tap (harmless no-op on empty box; never puts display to sleep).
            sendKey(0xFF08)
            delay(100L)

            // Final pre-typing lock-screen & target re-verification right before sending password keystrokes!
            verifyTargetBeforeCredentials()
            val finalPreTypeStatus = try {
              withTimeout(1_500L) {
                checkMacStatus(pinnedAddr)
              }
            } catch (_: TimeoutCancellationException) {
              coroutineContext.ensureActive()
              MacWakeStatus(verified = false)
            }
            if (finalPreTypeStatus.verified && finalPreTypeStatus.screenLocked == false) {
              return@coroutineScope finishUnlocked(
                st = finalPreTypeStatus,
                labelKeep = "已解锁并开启合盖零流量保活 ✅",
                labelPlain = "已通过苹果 ARD 通道安全解锁 ✅",
              )
            }
            if (!(finalPreTypeStatus.verified && finalPreTypeStatus.screenLocked == true)) {
              emitStatus("已完成 ARD 认证（未能复核锁屏状态，为安全已跳过输入密码）")
              return@coroutineScope MacUnlockResult(
                outcome = MacUnlockOutcome.STATUS_UNKNOWN,
                keepalive = null,
                authenticated = true,
                verifiedAddress = pinnedAddr,
              )
            }

            // 8. Type password Unicode code points ONLY while confirmed on loginwindow
            verifyTargetBeforeCredentials()
            var idx = 0
            while (idx < password.length) {
              val cp = password.codePointAt(idx)
              sendKey(ArdCrypto.x11Keysym(cp))
              delay(28L)
              idx += Character.charCount(cp)
            }
            delay(120L)
            sendKey(0xFF0D) // Return

            // 9. Keep screensharingd active while loginwindow verifies and finishes unlocking desktop
            emitStatus("正在等待桌面解锁…")
            var postTypeStatus = MacWakeStatus(verified = false)
            val safePostAttempts = postTypePollAttempts.coerceAtLeast(1)
            val safePostInterval = postTypePollIntervalMs.coerceAtLeast(10L)
            val safePostTimeout = postTypePollTimeoutMs.coerceAtLeast(50L)
            val postDeadlineMs = clockMs() + safePostTimeout

            for (attempt in 0 until safePostAttempts) {
              val remBeforeDelay = postDeadlineMs - clockMs()
              if (remBeforeDelay <= 0L) {
                postTypeStatus = MacWakeStatus(verified = false)
                break
              }
              delay(minOf(safePostInterval, remBeforeDelay))

              val remForPoll = postDeadlineMs - clockMs()
              if (remForPoll <= 0L) {
                postTypeStatus = MacWakeStatus(verified = false)
                break
              }

              val st = try {
                withTimeout(remForPoll) {
                  checkMacStatus(pinnedAddr)
                }
              } catch (_: TimeoutCancellationException) {
                coroutineContext.ensureActive()
                postTypeStatus = MacWakeStatus(verified = false)
                break
              }
              if (clockMs() >= postDeadlineMs) {
                postTypeStatus = MacWakeStatus(verified = false)
                break
              }
              postTypeStatus = st
              if (st.verified && st.screenLocked == false) {
                return@coroutineScope finishUnlocked(
                  st = st,
                  labelKeep = "已解锁 Mac（合盖零流量保活中）✅",
                  labelPlain = "已解锁 Mac ✅",
                )
              }
            }

            val finalOutcome = if (postTypeStatus.verified && postTypeStatus.screenLocked == true) {
              emitStatus("已发送解锁密码，但目标 Mac 仍处于锁屏状态")
              MacUnlockOutcome.STILL_LOCKED
            } else {
              emitStatus("已完成解锁请求（未能确认最新锁屏状态）")
              MacUnlockOutcome.STATUS_UNKNOWN
            }
            MacUnlockResult(
              outcome = finalOutcome,
              keepalive = null,
              authenticated = true,
              verifiedAddress = pinnedAddr,
            )
          } finally {
            cancelKiller.cancel()
            if (!handedOff.get()) {
              runCatching { socket.close() }
            }
          }
        }
      }
    } catch (t: Throwable) {
      pendingKeepalive?.stop()
      throw t
    }
  }
}
