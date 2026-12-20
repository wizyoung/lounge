package com.lounge.remote.net

import android.os.SystemClock
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.SocketException
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Pure binary encoder for Lounge's 17B/21B UDP pointer fast-lane protocol (port 47832).
 */
object UdpPointerProtocol {
  const val OP_PING: Byte = 0
  const val OP_MOVE: Byte = 1
  const val OP_SCROLL: Byte = 2
  const val OP_CLICK: Byte = 3
  const val OP_CENTER: Byte = 4
  const val OP_SCROLL_END: Byte = 5
  const val OP_DRAG_START: Byte = 6
  const val OP_DRAG_END: Byte = 7
  const val OP_VOLUME_SCRUB: Byte = 8
  const val OP_SEEK_SCRUB: Byte = 9
  const val OP_DOCK_SWIPE: Byte = 10
  const val OP_PINCH_ZOOM: Byte = 11
  const val OP_POINTER_ABS: Byte = 12

  fun tokenDigest8(token: String): ByteArray {
    val digest = MessageDigest.getInstance("SHA-256").digest(token.toByteArray(Charsets.UTF_8))
    return digest.copyOfRange(0, 8)
  }

  fun encodePing(tokenDigest8: ByteArray, nonce: Long): ByteArray {
    require(tokenDigest8.size == 8) { "tokenDigest8 must be 8 bytes" }
    val buf = ByteBuffer.allocate(17).order(ByteOrder.BIG_ENDIAN)
    buf.put(tokenDigest8)
    buf.put(OP_PING)
    buf.putLong(nonce)
    return buf.array()
  }

  fun encodeDatagram(
    tokenDigest8: ByteArray,
    opcode: Byte,
    v1: Float,
    v2: Float,
    seq: UInt? = null,
  ): ByteArray {
    require(tokenDigest8.size == 8) { "tokenDigest8 must be 8 bytes" }
    val size = if (seq == null) 17 else 21
    val buf = ByteBuffer.allocate(size).order(ByteOrder.BIG_ENDIAN)
    buf.put(tokenDigest8)
    buf.put(opcode)
    buf.putFloat(v1)
    buf.putFloat(v2)
    if (seq != null) {
      buf.putInt(seq.toInt())
    }
    return buf.array()
  }
}

/**
 * Dedicated background-thread 120Hz raw UDP pointer channel with continuous authenticated PING/PONG
 * liveness verification so silent UDP blackholes / Wi-Fi roaming automatically degrade to WebSocket.
 */
class UdpPointerClient(
  private val onActiveChanged: (Boolean) -> Unit,
) {
  private val sendExecutor = Executors.newSingleThreadScheduledExecutor { r ->
    Thread(r, "lounge-udp-tx").apply { isDaemon = true }
  }
  private val recvExecutor = Executors.newSingleThreadExecutor { r ->
    Thread(r, "lounge-udp-rx").apply { isDaemon = true }
  }
  private val random = SecureRandom()
  private val generation = AtomicLong(0)
  private val activeFlag = AtomicBoolean(false)
  private val lastPongUptimeMs = AtomicLong(0)

  @Volatile private var socket: DatagramSocket? = null
  @Volatile private var targetAddr: InetAddress? = null
  @Volatile private var targetPort: Int = 47832
  @Volatile private var tokenDigest: ByteArray = ByteArray(8)
  @Volatile private var expectedPingPacket: ByteArray = ByteArray(0)
  @Volatile private var keepaliveFuture: ScheduledFuture<*>? = null

  val isActive: Boolean
    get() = activeFlag.get()

  fun connect(host: String, port: Int, token: String) {
    val gen = generation.incrementAndGet()
    closeCurrentSocket(notifyIfChanged = true)
    val cleanHost = host.trim().removePrefix("[").removeSuffix("]")
    if (cleanHost.isBlank() || token.isBlank() || port !in 1..65535) return

    val digest = UdpPointerProtocol.tokenDigest8(token)
    tokenDigest = digest
    targetPort = port

    val initialPing = newPingPacket(digest)
    expectedPingPacket = initialPing
    lastPongUptimeMs.set(0L)

    sendExecutor.execute {
      if (generation.get() != gen) return@execute
      try {
        val addr = InetAddress.getByName(cleanHost)
        if (generation.get() != gen) return@execute
        val sock = DatagramSocket()
        sock.soTimeout = 1500
        sock.trafficClass = 0xB8 // DSCP EF (AC_VO lowest Wi-Fi latency)
        socket = sock
        targetAddr = addr

        startReceiveLoop(sock, gen)
        sock.send(DatagramPacket(initialPing, initialPing.size, addr, port))

        // Periodic liveness PING every 4s (with quick 450ms initial retry) to detect silent UDP drops
        keepaliveFuture = sendExecutor.scheduleWithFixedDelay(
          {
            if (generation.get() != gen || sock.isClosed) return@scheduleWithFixedDelay
            val now = SystemClock.uptimeMillis()
            val lastPong = lastPongUptimeMs.get()
            if (activeFlag.get() && lastPong > 0L && (now - lastPong) > PONG_TIMEOUT_MS) {
              if (activeFlag.compareAndSet(true, false)) {
                onActiveChanged(false)
              }
            }
            val nextPing = newPingPacket(digest)
            expectedPingPacket = nextPing
            runCatching {
              sock.send(DatagramPacket(nextPing, nextPing.size, addr, port))
            }.onFailure {
              if (generation.get() == gen && activeFlag.compareAndSet(true, false)) {
                onActiveChanged(false)
              }
            }
          },
          450L,
          PING_INTERVAL_MS,
          TimeUnit.MILLISECONDS,
        )
      } catch (_: Exception) {
        if (generation.get() == gen) {
          closeCurrentSocket(notifyIfChanged = true)
        }
      }
    }
  }

  private fun newPingPacket(digest: ByteArray): ByteArray {
    val nonce = random.nextLong().let { if (it == 0L) 1L else it }
    return UdpPointerProtocol.encodePing(digest, nonce)
  }

  private fun startReceiveLoop(sock: DatagramSocket, gen: Long) {
    recvExecutor.execute {
      val buf = ByteArray(64)
      val dp = DatagramPacket(buf, buf.size)
      while (generation.get() == gen && !sock.isClosed) {
        try {
          sock.receive(dp)
          val exp = expectedPingPacket
          if (dp.length == 17 && exp.size == 17 && dp.data.copyOfRange(0, 17).contentEquals(exp)) {
            lastPongUptimeMs.set(SystemClock.uptimeMillis())
            if (generation.get() == gen && activeFlag.compareAndSet(false, true)) {
              onActiveChanged(true)
            }
          }
        } catch (_: SocketTimeoutException) {
          val now = SystemClock.uptimeMillis()
          val lastPong = lastPongUptimeMs.get()
          if (generation.get() == gen && activeFlag.get() && lastPong > 0L && (now - lastPong) > PONG_TIMEOUT_MS) {
            if (activeFlag.compareAndSet(true, false)) {
              onActiveChanged(false)
            }
          }
        } catch (_: SocketException) {
          return@execute
        } catch (_: Exception) {
          return@execute
        }
      }
    }
  }

  fun send(opcode: Byte, v1: Float, v2: Float, seq: UInt? = null): Boolean {
    if (!activeFlag.get()) return false
    val sock = socket ?: return false
    val addr = targetAddr ?: return false
    val port = targetPort
    val gen = generation.get()
    val payload = UdpPointerProtocol.encodeDatagram(tokenDigest, opcode, v1, v2, seq)
    sendExecutor.execute {
      if (generation.get() != gen || !activeFlag.get() || sock.isClosed) return@execute
      try {
        sock.send(DatagramPacket(payload, payload.size, addr, port))
      } catch (_: Exception) {
        if (generation.get() == gen && activeFlag.compareAndSet(true, false)) {
          onActiveChanged(false)
        }
      }
    }
    return true
  }

  fun disconnect() {
    generation.incrementAndGet()
    closeCurrentSocket(notifyIfChanged = true)
  }

  fun shutdown() {
    disconnect()
    sendExecutor.shutdownNow()
    recvExecutor.shutdownNow()
  }

  private fun closeCurrentSocket(notifyIfChanged: Boolean) {
    keepaliveFuture?.cancel(false)
    keepaliveFuture = null
    val wasActive = activeFlag.getAndSet(false)
    lastPongUptimeMs.set(0L)
    expectedPingPacket = ByteArray(0)
    val old = socket
    socket = null
    targetAddr = null
    runCatching { old?.close() }
    if (notifyIfChanged && wasActive) {
      onActiveChanged(false)
    }
  }

  companion object {
    private const val PING_INTERVAL_MS = 4_000L
    private const val PONG_TIMEOUT_MS = 10_000L
  }
}
