package com.lounge.remote

import com.lounge.remote.data.EndpointUrlBuilder
import com.lounge.remote.data.LoungeJson
import com.lounge.remote.data.PairingParser
import com.lounge.remote.data.RemoteCommand
import com.lounge.remote.data.SavedMacProfile
import com.lounge.remote.data.WsCommandPayload
import com.lounge.remote.net.ArdCrypto
import com.lounge.remote.net.DebugWakeHttpClient
import com.lounge.remote.net.DebugWakeParser
import com.lounge.remote.net.HybridVaultCodec
import com.lounge.remote.net.MacUnlockException
import com.lounge.remote.net.MacUnlockOutcome
import com.lounge.remote.net.MacUnlocker
import com.lounge.remote.net.MacWakeStatus
import com.lounge.remote.net.UdpPointerProtocol
import com.lounge.remote.stream.AnnexBConverter
import com.lounge.remote.stream.DisplayFrameRect
import com.lounge.remote.ui.ScreenGeometry
import com.lounge.remote.ui.TrackpadPhysics
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.DataInputStream
import java.io.EOFException
import java.math.BigInteger
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.util.Random
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread

class LoungeProtocolTest {

  @Test
  fun wsCommandPayloadAlwaysEncodesTypeField() {
    val json = LoungeJson.encodeToString(
      WsCommandPayload(command = RemoteCommand(kind = "home")),
    )
    assertTrue("Expected type=\"command\" in $json", json.contains("\"type\":\"command\""))
    assertTrue("Expected kind=\"home\" in $json", json.contains("\"kind\":\"home\""))
  }

  @Test
  fun pairingParserAndEndpointUrlBuilderSupportIPv4IPv6AndHostnames() {
    val p1 = PairingParser.parse("http://192.168.1.50:47831/remote#abc123token")
    assertNotNull(p1)
    assertEquals("192.168.1.50", p1!!.host)
    assertEquals(47831, p1.tcpPort)
    assertEquals("abc123token", p1.token)

    val p2 = PairingParser.parse("http://my-mac.local:47831/remote?token=xyz999")
    assertNotNull(p2)
    assertEquals("my-mac.local", p2!!.host)
    assertEquals("xyz999", p2.token)

    // IPv6 bracketed literal must parse cleanly and produce valid OkHttp HTTP/WS URLs
    val p6 = PairingParser.parse("http://[fd7a:115c:a1e0::1]:47831/remote#ipv6tok")
    assertNotNull(p6)
    assertEquals("[fd7a:115c:a1e0::1]", p6!!.host)
    val ws6 = EndpointUrlBuilder.buildWsUrl(p6.host, p6.tcpPort, listOf("ws"), listOf("token" to p6.token))
    assertNotNull(ws6)
    assertTrue(ws6!!.startsWith("ws://[fd7a:115c:a1e0::1]:47831/ws?token=ipv6tok"))

    val http6 = EndpointUrlBuilder.buildHttpUrl("fd7a:115c:a1e0::1", 47831, listOf("api", "command"))
    assertNotNull(http6)
    assertEquals("http://[fd7a:115c:a1e0::1]:47831/api/command", http6.toString())

    assertNull(PairingParser.parse("http://192.168.1.50:47831/remote"))
    assertNull(PairingParser.parse("http://192.168.1.50:47831/remote#中文token"))
    assertFalse(EndpointUrlBuilder.isValidToken("中文token"))
    assertFalse(EndpointUrlBuilder.isValidToken("bad token"))
    assertTrue(EndpointUrlBuilder.isValidToken("0123456789abcdef0123456789abcdef0123456789abcdef"))
    assertNull(PairingParser.parse(""))
  }

  @Test
  fun profileHostNormalizationAndTagging() {
    val hosts = SavedMacProfile.normalizeHostList(
      listOf("http://192.168.1.50/remote#abc", "192.168.1.50", "100.88.1.2:47831", "my-mac.ts.net", "fd7a:115c:a1e0::2"),
    )
    assertEquals(
      listOf("192.168.1.50", "100.88.1.2:47831", "my-mac.ts.net", "[fd7a:115c:a1e0::2]"),
      hosts,
    )
    assertEquals("局域网", SavedMacProfile.addressKindTag("192.168.1.50"))
    assertEquals("Tailscale", SavedMacProfile.addressKindTag("100.88.1.2:47831"))
    assertEquals("Tailscale", SavedMacProfile.addressKindTag("mac.ts.net"))
    assertEquals("Tailscale", SavedMacProfile.addressKindTag("[fd7a:115c:a1e0::2]"))
    assertEquals("Surge Ponte", SavedMacProfile.addressKindTag("home.sgponte"))
  }

  @Test
  fun udpPointerProtocolEncodes17BAnd21BWithUnsignedSeq() {
    val tag = UdpPointerProtocol.tokenDigest8("secret-token")
    assertEquals(8, tag.size)

    val movePkt = UdpPointerProtocol.encodeDatagram(tag, UdpPointerProtocol.OP_MOVE, 12.5f, -4.25f)
    assertEquals(17, movePkt.size)
    assertArrayEquals(tag, movePkt.copyOfRange(0, 8))
    assertEquals(UdpPointerProtocol.OP_MOVE, movePkt[8])
    val bb17 = ByteBuffer.wrap(movePkt, 9, 8).order(ByteOrder.BIG_ENDIAN)
    assertEquals(12.5f, bb17.float, 0.0001f)
    assertEquals(-4.25f, bb17.float, 0.0001f)

    val bigSeq = 0x8000_002Au
    val absPkt = UdpPointerProtocol.encodeDatagram(tag, UdpPointerProtocol.OP_POINTER_ABS, 640f, 360f, seq = bigSeq)
    assertEquals(21, absPkt.size)
    val seqRead = ByteBuffer.wrap(absPkt, 17, 4).order(ByteOrder.BIG_ENDIAN).int.toUInt()
    assertEquals(bigSeq, seqRead)
  }

  @Test
  fun annexBConverterParsesH264HevcAndFrames() {
    val h264Cfg = byteArrayOf(
      0x02, 0x07, 0x80.toByte(), 0x04, 0x38,
      0x00, 0x02, 0x67, 0x42,
      0x00, 0x02, 0x68, 0xCE.toByte(),
    )
    val parsedAvc = AnnexBConverter.parseH264Config(h264Cfg)
    assertNotNull(parsedAvc)
    assertEquals("video/avc", parsedAvc!!.mimeType)
    assertEquals(1920, parsedAvc.width)
    assertEquals(1080, parsedAvc.height)
    assertArrayEquals(byteArrayOf(0, 0, 0, 1, 0x67, 0x42), parsedAvc.csd0)
    assertArrayEquals(byteArrayOf(0, 0, 0, 1, 0x68, 0xCE.toByte()), parsedAvc.csd1)

    val hevcCfg = byteArrayOf(
      0x04, 0x0A, 0x00, 0x05, 0xA0.toByte(), 0x03,
      0x00, 0x02, 0x40, 0x01,
      0x00, 0x02, 0x42, 0x01,
      0x00, 0x02, 0x44, 0x01,
    )
    val parsedHevc = AnnexBConverter.parseHevcConfig(hevcCfg)
    assertNotNull(parsedHevc)
    assertEquals("video/hevc", parsedHevc!!.mimeType)
    assertEquals(2560, parsedHevc.width)
    assertEquals(1440, parsedHevc.height)
    assertEquals(18, parsedHevc.csd0.size)

    val frame = ByteArray(10 + 4 + 3 + 4 + 2)
    frame[0] = 0x03
    frame[1] = 0x01
    ByteBuffer.wrap(frame, 2, 8).order(ByteOrder.BIG_ENDIAN).putLong(123_456L)
    ByteBuffer.wrap(frame, 10, 4).order(ByteOrder.BIG_ENDIAN).putInt(3)
    frame[14] = 0x26; frame[15] = 0x01; frame[16] = 0xAA.toByte()
    ByteBuffer.wrap(frame, 17, 4).order(ByteOrder.BIG_ENDIAN).putInt(2)
    frame[21] = 0x02; frame[22] = 0xBB.toByte()

    val header = AnnexBConverter.parseVideoFrameHeader(frame)
    assertNotNull(header)
    assertTrue(header!!.isKeyframe)
    assertEquals(123_456L, header.ptsUs)

    val annexB = AnnexBConverter.avccToAnnexB(frame, header.payloadOffset, frame.size - header.payloadOffset)
    assertNotNull(annexB)
    assertArrayEquals(
      byteArrayOf(0, 0, 0, 1, 0x26, 0x01, 0xAA.toByte(), 0, 0, 0, 1, 0x02, 0xBB.toByte()),
      annexB,
    )

    val bad = byteArrayOf(0x00, 0x00, 0x09, 0x00, 0x11, 0x22)
    assertNull(AnnexBConverter.avccToAnnexB(bad, 0, bad.size))

    // Zero-copy direct ByteBuffer Annex-B path (including CSD prepend, capacity check, malformed rejection)
    val csd = byteArrayOf(0, 0, 0, 1, 0x67, 0x42)
    val smallBuf = ByteBuffer.allocate(8)
    assertEquals(-1, AnnexBConverter.writeAvccAsAnnexB(frame, header.payloadOffset, frame.size - header.payloadOffset, csd, smallBuf))

    val directBuf = ByteBuffer.allocateDirect(64)
    val written = AnnexBConverter.writeAvccAsAnnexB(frame, header.payloadOffset, frame.size - header.payloadOffset, csd, directBuf)
    assertEquals(csd.size + annexB!!.size, written)
    val extracted = ByteArray(written)
    directBuf.flip()
    directBuf.get(extracted)
    assertArrayEquals(csd + annexB, extracted)
    assertEquals(-2, AnnexBConverter.writeAvccAsAnnexB(bad, 0, bad.size, null, directBuf))
  }

  @Test
  fun trackpadPhysicsAppleCurveAndSmartSeekCurve() {
    val (slowX, slowY, slowSpd) = TrackpadPhysics.applyAcceleration(1.0, 0.0, dtMs = 16.0, sensitivity = 1.45, prevSmoothSpeed = 0.0)
    assertTrue(slowX > 0.8 && slowX < 2.0)
    assertEquals(0.0, slowY, 0.001)
    assertTrue(slowSpd > 0.0)

    val (fastX, _, _) = TrackpadPhysics.applyAcceleration(30.0, 0.0, dtMs = 8.0, sensitivity = 1.45, prevSmoothSpeed = 2.0)
    assertTrue(fastX > 100.0)

    // Smart seek curve: tiny jitter returns 0, full sweep hits +-180s
    assertEquals(0.0, TrackpadPhysics.smartSeekSeconds(2.0, 360.0), 0.01)
    assertEquals(180.0, TrackpadPhysics.smartSeekSeconds(400.0, 360.0), 0.5)
    assertEquals(-180.0, TrackpadPhysics.smartSeekSeconds(-400.0, 360.0), 0.5)
  }

  @Test
  fun screenGeometryBoundsLetterboxRejectionAndUnicodeGraphemeDiff() {
    val fit = ScreenGeometry.computeVideoFitRect(1000f, 1000f, 16f / 9f)
    assertEquals(1000f, fit.width, 0.5f)
    assertEquals(562.5f, fit.height, 0.5f)

    // Touch in top black letterbox bar must be rejected when allowOutside = false
    assertNull(
      ScreenGeometry.screenPointToNormalized(500f, 10f, 1000f, 1000f, fit, 1f, 0f, 0f, allowOutside = false),
    )
    // Touch inside video area succeeds
    assertNotNull(
      ScreenGeometry.screenPointToNormalized(500f, 500f, 1000f, 1000f, fit, 1f, 0f, 0f, allowOutside = false),
    )

    // Zoomed 2.5x + panned round-trip accuracy
    val clamped = ScreenGeometry.clampPan(180f, -90f, 1000f, 1000f, fit, 2.5f)
    val screenPt = ScreenGeometry.normalizedToScreenPoint(0.75f, 0.25f, 1000f, 1000f, fit, 2.5f, clamped.x, clamped.y)
    val normBack = ScreenGeometry.screenPointToNormalized(screenPt.x, screenPt.y, 1000f, 1000f, fit, 2.5f, clamped.x, clamped.y)
    assertNotNull(normBack)
    assertEquals(0.75f, normBack!!.x, 0.002f)
    assertEquals(0.25f, normBack.y, 0.002f)

    // u=1.0, v=1.0 MUST clamp strictly inside [origin, origin + size - 1] to avoid adjacent display bleed
    val (maxMacX, maxMacY) = ScreenGeometry.normalizedToMacQuartz(1f, 1f, DisplayFrameRect(0.0, 0.0, 1920.0, 1080.0))
    assertEquals(1919.0, maxMacX, 0.01)
    assertEquals(1079.0, maxMacY, 0.01)

    // Unfolded vivo X Fold5 inner screen (~780x860dp) produces spacious even desktop dims
    val (foldW, foldH) = ScreenGeometry.computeVirtualLogicalSize(780f, 860f)
    assertTrue(foldW % 2 == 0 && foldH % 2 == 0)
    assertTrue(foldW >= 1000 && foldH >= 1100)

    // Grapheme-cluster diffing handles emoji surrogate pairs cleanly without splitting!
    val emojiDel = ScreenGeometry.computeLiveDiff("A😀", "A")
    assertEquals(1, emojiDel.deleteCount)
    assertEquals("", emojiDel.insert)

    val emojiSwap = ScreenGeometry.computeLiveDiff("😀", "😁")
    assertEquals(1, emojiSwap.deleteCount)
    assertEquals("😁", emojiSwap.insert)

    // Long replacement (>120) preserves exact count (chunked on wire by RemoteClient)
    val longDiff = ScreenGeometry.computeLiveDiff("a".repeat(150), "b")
    assertEquals(150, longDiff.deleteCount)
    assertEquals("b", longDiff.insert)

    val zhDiff = ScreenGeometry.computeLiveDiff("你好世界", "你好安卓")
    assertEquals(2, zhDiff.deleteCount)
    assertEquals("安卓", zhDiff.insert)
    assertFalse(ScreenGeometry.computeLiveDiff("abc", "abc").insert.isNotEmpty())
  }

  @Test
  fun ardCryptoUnsignedPaddingValidationAndRfbFraming() {
    // High bit set (0x80..) causes BigInteger.toByteArray() to prepend a 0x00 sign byte; must strip cleanly.
    val highBitVal = BigInteger(1, byteArrayOf(0xFF.toByte(), 0x01, 0x02, 0x03))
    assertArrayEquals(
      byteArrayOf(0xFF.toByte(), 0x01, 0x02, 0x03),
      ArdCrypto.toUnsignedFixedBytes(highBitVal, 4),
    )
    assertArrayEquals(
      byteArrayOf(0x00, 0x00, 0xFF.toByte(), 0x01, 0x02, 0x03),
      ArdCrypto.toUnsignedFixedBytes(highBitVal, 6),
    )
    assertArrayEquals(byteArrayOf(0, 0, 0, 0), ArdCrypto.toUnsignedFixedBytes(BigInteger.ZERO, 4))

    try {
      ArdCrypto.toUnsignedFixedBytes(BigInteger.valueOf(-1), 4)
      fail("Expected CryptoFailed for negative BigInteger")
    } catch (_: MacUnlockException.CryptoFailed) {
      // expected
    }
    try {
      ArdCrypto.toUnsignedFixedBytes(highBitVal, 3)
      fail("Expected CryptoFailed when value exceeds fixed length")
    } catch (_: MacUnlockException.CryptoFailed) {
      // expected
    }

    // Credential validation: accept exact 63 UTF-8 bytes; reject empty, NUL, or >63 bytes (no silent truncation!)
    ArdCrypto.validateCredentials("alice", "a".repeat(63))
    ArdCrypto.validateCredentials("alice", "密".repeat(21)) // 21 * 3 = 63 UTF-8 bytes
    listOf(
      "" to "pass",
      "alice" to "",
      "al\u0000ice" to "pass",
      "alice" to "pa\u0000ss",
      "a".repeat(64) to "pass",
      "alice" to "a".repeat(64),
      "alice" to "密".repeat(22), // 66 UTF-8 bytes
    ).forEach { (u, p) ->
      try {
        ArdCrypto.validateCredentials(u, p)
        fail("Expected InvalidCredentials for userLen=${u.length} passLen=${p.length}")
      } catch (_: MacUnlockException.InvalidCredentials) {
        // expected
      }
    }

    // RFB pointer & key events + X11 keysym mapping
    val ptr = ArdCrypto.rfbPointerEvent(960, 540)
    assertArrayEquals(byteArrayOf(5, 0, 0x03, 0xC0.toByte(), 0x02, 0x1C), ptr)
    val keyDown = ArdCrypto.rfbKeyEvent(0xFFE1, down = true)
    assertArrayEquals(byteArrayOf(4, 1, 0, 0, 0, 0, 0xFF.toByte(), 0xE1.toByte()), keyDown)
    assertEquals('A'.code, ArdCrypto.x11Keysym('A'.code))
    assertEquals(0x0100_4E2D, ArdCrypto.x11Keysym('中'.code))
  }

  @Test
  fun hybridVaultCodecRoundTripEnforcesAadBindingAndDetectsTampering() {
    val kpg = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }
    val kp = kpg.generateKeyPair()
    val scopedA = "profile-a::alice"
    val scopedB = "profile-b::alice"
    val secret = "S3cr3t!#Pass99"

    val packed = HybridVaultCodec.seal(kp.public, scopedA, secret)
    val env = HybridVaultCodec.parse(packed)
    assertNotNull(env)

    fun newDecryptCipher(): Cipher = Cipher.getInstance(HybridVaultCodec.RSA_OAEP_TRANSFORMATION).apply {
      init(Cipher.DECRYPT_MODE, kp.private, HybridVaultCodec.oaepSpec())
    }

    assertEquals(secret, HybridVaultCodec.openWithUnwrapCipher(newDecryptCipher(), env!!, scopedA))

    // Swapping ciphertext across Mac profiles MUST fail GCM AAD authentication
    try {
      HybridVaultCodec.openWithUnwrapCipher(newDecryptCipher(), env, scopedB)
      fail("Expected AEADBadTagException on AAD mismatch")
    } catch (_: AEADBadTagException) {
      // expected
    }

    // Flipping 1 bit in AES-GCM ciphertext MUST fail authentication
    val tampered = packed.copyOf()
    tampered[tampered.lastIndex] = (tampered[tampered.lastIndex].toInt() xor 0x01).toByte()
    val tamperedEnv = HybridVaultCodec.parse(tampered)!!
    try {
      HybridVaultCodec.openWithUnwrapCipher(newDecryptCipher(), tamperedEnv, scopedA)
      fail("Expected AEADBadTagException on tampered ciphertext")
    } catch (_: AEADBadTagException) {
      // expected
    }
  }

  @Test
  fun ardCryptoDhHandshakeRoundTripMatchesServerDecryption() {
    val keyLen = 128
    val rng = Random(20260401L)
    val p = BigInteger.probablePrime(keyLen * 8, rng)
    val g = BigInteger.valueOf(2)
    val serverPriv = BigInteger(256, rng).setBit(255)
    val serverPub = g.modPow(serverPriv, p)
    val clientPrivBytes = ByteArray(32).also { rng.nextBytes(it); it[0] = (it[0].toInt() or 0x40).toByte() }

    val primeBytes = ArdCrypto.toUnsignedFixedBytes(p, keyLen)
    val serverPubBytes = ArdCrypto.toUnsignedFixedBytes(serverPub, keyLen)

    val response = ArdCrypto.computeArdHandshake(
      generator = 2,
      keyLen = keyLen,
      primeBytes = primeBytes,
      serverPubBytes = serverPubBytes,
      username = "alice",
      password = "S3cr3t!#99",
      privateKeyBytes = clientPrivBytes,
    )
    assertEquals(128 + keyLen, response.size)

    val encrypted = response.copyOfRange(0, 128)
    val clientPubBytes = response.copyOfRange(128, 128 + keyLen)
    val clientPub = BigInteger(1, clientPubBytes)
    val serverShared = ArdCrypto.toUnsignedFixedBytes(clientPub.modPow(serverPriv, p), keyLen)
    val aesKey = MessageDigest.getInstance("MD5").digest(serverShared)
    val cipher = Cipher.getInstance("AES/ECB/NoPadding")
    cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(aesKey, "AES"))
    val decrypted = cipher.doFinal(encrypted)

    assertEquals("alice", readCString(decrypted, 0, 64))
    assertEquals("S3cr3t!#99", readCString(decrypted, 64, 64))
  }

  @Test
  fun debugWakeHttpClientRejectsEmptyJsonRedirectsAndAuthErrorsAndPinsPeerAddress(): Unit = runBlocking {
    // Pure parser checks
    assertFalse(DebugWakeParser.parseVerified("{}").verified)
    assertFalse(DebugWakeParser.parseVerified("""{"screenLocked":true}""").verified)
    assertFalse(DebugWakeParser.parseVerified("not-json").verified)
    val parsedOk = DebugWakeParser.parseVerified(
      """{"pointerReady":true,"screenLocked":true,"clamshellClosed":false,"screen":"home"}""",
      verifiedAddress = InetAddress.getByName("127.0.0.1"),
    )
    assertTrue(parsedOk.verified)
    assertEquals(true, parsedOk.screenLocked)
    assertEquals(false, parsedOk.clamshellClosed)
    assertEquals(InetAddress.getByName("127.0.0.1"), parsedOk.verifiedAddress)

    // Real OkHttp client checks against local loopback HTTP server
    val responses = ArrayDeque(
      listOf(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
        "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/evil\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        """{"pointerReady":true,"screenLocked":true,"clamshellClosed":true,"screen":"home"}""".let { body ->
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body"
        },
      ),
    )
    val server = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
    val serverErr = AtomicReference<Throwable?>(null)
    val mismatchedRequestBytes = AtomicReference<Int?>(null)
    val worker = thread(isDaemon = true) {
      try {
        while (true) {
          val reply = synchronized(responses) {
            if (responses.isEmpty()) null else responses.removeFirst()
          }
          if (reply == null) {
            // 5th connection: mismatched expectedAddress — OkHttp MUST abort before chain.proceed(),
            // so server must observe literally 0 HTTP request bytes (Bearer token never transmitted!).
            server.accept().use { sock ->
              sock.soTimeout = 3000
              val firstByte = sock.getInputStream().read()
              mismatchedRequestBytes.set(if (firstByte == -1) 0 else 1)
            }
            return@thread
          }
          server.accept().use { sock ->
            sock.soTimeout = 3000
            val reader = sock.getInputStream().bufferedReader(Charsets.US_ASCII)
            while (true) {
              val line = reader.readLine() ?: break
              if (line.isEmpty()) break
            }
            sock.getOutputStream().write(reply.toByteArray(Charsets.US_ASCII))
            sock.getOutputStream().flush()
          }
        }
      } catch (t: Throwable) {
        if (!server.isClosed) serverErr.compareAndSet(null, t)
      }
    }

    val client = DebugWakeHttpClient.newClient()
    try {
      // 1. Empty JSON {} must NOT verify
      val rEmpty = DebugWakeHttpClient.query(client, "127.0.0.1", server.localPort, "test-token")
      assertFalse(rEmpty.verified)

      // 2. 302 redirect must NOT follow and must NOT verify
      val rRedir = DebugWakeHttpClient.query(client, "127.0.0.1", server.localPort, "test-token")
      assertFalse(rRedir.verified)

      // 3. 401 Unauthorized must throw PairingInvalid
      try {
        DebugWakeHttpClient.query(client, "127.0.0.1", server.localPort, "test-token")
        fail("Expected PairingInvalid on HTTP 401")
      } catch (_: MacUnlockException.PairingInvalid) {
        // expected
      }

      // 4. Valid Lounge /api/debug response verifies and pins real peer InetAddress
      val rValid = DebugWakeHttpClient.query(client, "127.0.0.1", server.localPort, "test-token")
      assertTrue(rValid.verified)
      assertEquals(true, rValid.screenLocked)
      assertEquals(true, rValid.clamshellClosed)
      assertEquals(InetAddress.getByName("127.0.0.1"), rValid.verifiedAddress)

      // 5. Expected peer IP mismatch must abort BEFORE chain.proceed() so Bearer token is NEVER sent!
      try {
        DebugWakeHttpClient.query(
          client,
          "127.0.0.1",
          server.localPort,
          "test-token",
          expectedAddress = InetAddress.getByName("127.0.0.2"),
        )
        fail("Expected TargetChanged when peer IP mismatches pinned expectedAddress")
      } catch (_: MacUnlockException.TargetChanged) {
        // expected
      }
      worker.join(1000)
      assertEquals("Bearer token / HTTP request must NOT be sent to mismatched peer IP", 0, mismatchedRequestBytes.get())

      serverErr.get()?.let { throw AssertionError("HTTP test server error", it) }
    } finally {
      runCatching { server.close() }
      worker.join(1000)
      client.dispatcher.executorService.shutdown()
      client.connectionPool.evictAll()
    }
  }

  @Test
  fun macUnlockerPrecheckUnlockedNeverConnectsTo5900() = runBlocking {
    val accepted = AtomicBoolean(false)
    val server = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))
    val acceptThread = thread(isDaemon = true) {
      runCatching {
        server.accept().use { accepted.set(true) }
      }
    }
    try {
      val statuses = mutableListOf<String>()
      val res = MacUnlocker.unlock(
        host = "127.0.0.1",
        port = server.localPort,
        username = "alice",
        password = "unused-password",
        statusDispatcher = Dispatchers.Unconfined,
        checkMacStatus = { _ -> MacWakeStatus(screenLocked = false, clamshellClosed = false, verified = true) },
        onStatus = { statuses += it },
      )
      assertEquals(MacUnlockOutcome.ALREADY_UNLOCKED, res.outcome)
      assertFalse(res.authenticated)
      assertNull(res.keepalive)
      assertFalse("Must never connect to RFB 5900 when already unlocked", accepted.get())
      assertTrue(statuses.any { it.contains("已是解锁状态") })
    } finally {
      runCatching { server.close() }
      acceptThread.join(500)
    }
  }

  @Test
  fun macUnlockerArdUnlockSucceedsWithoutPlaintextKeystrokesAndHandsOffClamshellKeepalive() = runBlocking {
    val mock = startMockArdServer(expectedUser = "alice", expectedPass = "pass-auto-1")
    try {
      var pollCount = 0
      val loopback = InetAddress.getByName("127.0.0.1")
      val res = MacUnlocker.unlock(
        host = "localhost",
        port = mock.port,
        username = "alice",
        password = "pass-auto-1",
        keepAliveIfClamshell = true,
        requirePinnedAddress = true,
        statusDispatcher = Dispatchers.Unconfined,
        pollAttempts = 6,
        pollIntervalMs = 20L,
        checkMacStatus = { expected ->
          pollCount += 1
          if (pollCount > 1) assertEquals(loopback, expected)
          if (pollCount <= 2) {
            MacWakeStatus(screenLocked = true, clamshellClosed = true, verified = true, verifiedAddress = loopback)
          } else {
            MacWakeStatus(screenLocked = false, clamshellClosed = true, verified = true, verifiedAddress = loopback)
          }
        },
        onStatus = { },
      )
      assertEquals(MacUnlockOutcome.UNLOCKED, res.outcome)
      assertTrue(res.authenticated)
      assertEquals(loopback, res.verifiedAddress)
      assertNotNull("Clamshell unlock must return zero-bandwidth keepalive session", res.keepalive)
      assertEquals("alice", mock.receivedUser.get())
      assertEquals("pass-auto-1", mock.receivedPass.get())

      // Must send pointer nudges + Shift_L wake tap, NEVER Escape (0xFF1B), and NEVER password keystrokes!
      assertTrue(mock.pointerEvents.size >= 2)
      assertEquals(listOf(0xFFE1), mock.keyDownSyms.toList())
      assertFalse("Must never send Escape on lock screen", mock.keyDownSyms.contains(0xFF1B))
      assertFalse("Must never send plaintext password over unencrypted RFB", mock.keyDownSyms.contains('p'.code))

      val endedLatch = CountDownLatch(1)
      val keepalive = res.keepalive!!
      keepalive.start { endedLatch.countDown() }
      keepalive.stop()
      assertTrue("Keepalive onEnded callback should fire on stop()", endedLatch.await(2, TimeUnit.SECONDS))
      mock.awaitClientClosed()
    } finally {
      mock.close()
    }
  }

  @Test
  fun macUnlockerConfirmedLockTypesPasswordAndHandsOffClamshellKeepalive() = runBlocking {
    val mock = startMockArdServer(expectedUser = "alice", expectedPass = "pw9")
    try {
      val res = MacUnlocker.unlock(
        host = "127.0.0.1",
        port = mock.port,
        username = "alice",
        password = "pw9",
        keepAliveIfClamshell = true,
        statusDispatcher = Dispatchers.Unconfined,
        pollAttempts = 4,
        pollIntervalMs = 15L,
        postTypePollAttempts = 6,
        postTypePollIntervalMs = 20L,
        checkMacStatus = { _ ->
          // Stay locked until client submits Return (0xFF0D) into loginwindow
          val unlocked = mock.keyDownSyms.contains(0xFF0D)
          MacWakeStatus(screenLocked = !unlocked, clamshellClosed = true, verified = true)
        },
        onStatus = { },
      )
      assertEquals(MacUnlockOutcome.UNLOCKED, res.outcome)
      assertTrue(res.authenticated)
      assertNotNull("Clamshell unlock must hand off zero-bandwidth keepalive", res.keepalive)

      // Exact keystroke sequence: Shift_L wake, BackSpace, 'p', 'w', '9', Return (NEVER Escape!)
      assertEquals(
        listOf(0xFFE1, 0xFF08, 'p'.code, 'w'.code, '9'.code, 0xFF0D),
        mock.keyDownSyms.toList(),
      )
      assertFalse(mock.keyDownSyms.contains(0xFF1B))

      val endedLatch = CountDownLatch(1)
      val keepalive = res.keepalive!!
      keepalive.start { endedLatch.countDown() }
      keepalive.stop()
      assertTrue("Keepalive onEnded callback should fire on stop()", endedLatch.await(2, TimeUnit.SECONDS))
      mock.awaitClientClosed()
    } finally {
      mock.close()
    }
  }

  @Test
  fun macUnlockerFinalPreTypeRecheckUnlockedSkipsTypingPassword() = runBlocking {
    val mock = startMockArdServer(expectedUser = "alice", expectedPass = "pw9")
    try {
      var polls = 0
      val res = MacUnlocker.unlock(
        host = "127.0.0.1",
        port = mock.port,
        username = "alice",
        password = "pw9",
        keepAliveIfClamshell = false,
        statusDispatcher = Dispatchers.Unconfined,
        pollAttempts = 3,
        pollIntervalMs = 15L,
        checkMacStatus = { _ ->
          polls += 1
          // Polls 1 (pre-check) + 2..4 (post-ARD) are locked; poll 5 (final pre-type recheck!) is UNLOCKED!
          MacWakeStatus(screenLocked = polls < 5, clamshellClosed = false, verified = true)
        },
        onStatus = { },
      )
      mock.awaitClientClosed()
      assertEquals(MacUnlockOutcome.UNLOCKED, res.outcome)
      assertTrue(res.authenticated)
      assertNull(res.keepalive)
      // Must have sent Shift_L + BackSpace only, NEVER password chars or Return!
      assertEquals(listOf(0xFFE1, 0xFF08), mock.keyDownSyms.toList())
      assertFalse(mock.keyDownSyms.contains('p'.code))
      assertFalse(mock.keyDownSyms.contains(0xFF0D))
    } finally {
      mock.close()
    }
  }

  @Test
  fun macUnlockerStillLockedAfterTypingReturnsStillLockedWithoutKeepalive() = runBlocking {
    val mock = startMockArdServer(expectedUser = "alice", expectedPass = "pw9")
    try {
      val res = MacUnlocker.unlock(
        host = "127.0.0.1",
        port = mock.port,
        username = "alice",
        password = "pw9",
        keepAliveIfClamshell = true,
        statusDispatcher = Dispatchers.Unconfined,
        pollAttempts = 3,
        pollIntervalMs = 15L,
        postTypePollAttempts = 3,
        postTypePollIntervalMs = 15L,
        checkMacStatus = { _ -> MacWakeStatus(screenLocked = true, clamshellClosed = true, verified = true) },
        onStatus = { },
      )
      mock.awaitClientClosed()
      assertEquals(MacUnlockOutcome.STILL_LOCKED, res.outcome)
      assertTrue(res.authenticated)
      assertNull("Do not hold keepalive when Mac remains locked", res.keepalive)
      assertFalse(mock.keyDownSyms.contains(0xFF1B))
    } finally {
      mock.close()
    }
  }

  @Test
  fun macUnlockerWrongPasswordThrowsAuthenticationFailed() = runBlocking {
    val mock = startMockArdServer(expectedUser = "alice", expectedPass = "correct-pass")
    try {
      try {
        MacUnlocker.unlock(
          host = "127.0.0.1",
          port = mock.port,
          username = "alice",
          password = "wrong-password",
          statusDispatcher = Dispatchers.Unconfined,
          checkMacStatus = { _ -> MacWakeStatus(screenLocked = true, clamshellClosed = false, verified = true) },
          onStatus = { },
        )
        fail("Expected AuthenticationFailed")
      } catch (_: MacUnlockException.AuthenticationFailed) {
        // expected
      }
      mock.awaitClientClosed()
      assertEquals("alice", mock.receivedUser.get())
      assertEquals("wrong-password", mock.receivedPass.get())
    } finally {
      mock.close()
    }
  }

  @Test
  fun macUnlockerCancellationImmediatelyClosesBlockedSocket() = runBlocking {
    val server = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))
    val connectedLatch = CountDownLatch(1)
    val eofLatch = CountDownLatch(1)
    val serverThread = thread(isDaemon = true) {
      runCatching {
        server.accept().use { sock ->
          connectedLatch.countDown()
          // Stall intentionally without sending RFB version header; wait for client to close on cancel
          sock.soTimeout = 3000
          runCatching {
            while (sock.getInputStream().read() >= 0) {
              // drain
            }
          }
          eofLatch.countDown()
        }
      }
    }
    try {
      val startedAt = System.nanoTime()
      val job = async(Dispatchers.Default) {
        MacUnlocker.unlock(
          host = "127.0.0.1",
          port = server.localPort,
          username = "alice",
          password = "test-pass",
          statusDispatcher = Dispatchers.Unconfined,
          checkMacStatus = { _ -> MacWakeStatus(screenLocked = true, clamshellClosed = false, verified = true) },
          onStatus = { },
        )
      }
      assertTrue("Client should connect to stalled server", connectedLatch.await(2, TimeUnit.SECONDS))
      delay(60L)
      job.cancel()
      try {
        job.await()
        fail("Expected CancellationException")
      } catch (_: CancellationException) {
        // expected
      }
      val elapsedMs = (System.nanoTime() - startedAt) / 1_000_000L
      assertTrue("Expected immediate cancel (< 1500ms), took ${elapsedMs}ms", elapsedMs < 1500L)
      assertTrue("Stalled server should observe closed socket immediately", eofLatch.await(2, TimeUnit.SECONDS))
    } finally {
      runCatching { server.close() }
      serverThread.join(1000)
    }
  }

  @Test
  fun macUnlockerUnverifiedPrecheckNeverConnectsTo5900() = runBlocking {
    val accepted = AtomicBoolean(false)
    val server = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))
    val acceptThread = thread(isDaemon = true) {
      runCatching {
        server.accept().use { accepted.set(true) }
      }
    }
    try {
      try {
        MacUnlocker.unlock(
          host = "127.0.0.1",
          port = server.localPort,
          username = "alice",
          password = "secret-password",
          statusDispatcher = Dispatchers.Unconfined,
          checkMacStatus = { _ -> MacWakeStatus(screenLocked = null, clamshellClosed = null, verified = false) },
          onStatus = { },
        )
        fail("Expected PairingUnverified when /api/debug precheck fails")
      } catch (_: MacUnlockException.PairingUnverified) {
        // expected
      }
      assertFalse("Must never connect to 5900 when paired Mac cannot be verified", accepted.get())
    } finally {
      runCatching { server.close() }
      acceptThread.join(500)
    }
  }

  @Test
  fun macUnlockerTargetChangedBeforeCredentialsAbortsWithZeroCredentialBytes() = runBlocking {
    // Verify BOTH pre-compute guard (invocation #1) AND post-compute pre-write guard (invocation #2)
    // send literally ZERO credential bytes before EOF!
    for (failOnCheck in listOf(1, 2)) {
      val mock = startMockArdServer(
        expectedUser = "alice",
        expectedPass = "secret-password",
        expectAbortedBeforeCredentials = true,
      )
      try {
        var checkCount = 0
        try {
          MacUnlocker.unlock(
            host = "127.0.0.1",
            port = mock.port,
            username = "alice",
            password = "secret-password",
            statusDispatcher = Dispatchers.Unconfined,
            verifyTargetBeforeCredentials = {
              checkCount += 1
              if (checkCount == failOnCheck) throw MacUnlockException.TargetChanged()
            },
            checkMacStatus = { _ -> MacWakeStatus(screenLocked = true, clamshellClosed = false, verified = true) },
            onStatus = { },
          )
          fail("Expected TargetChanged on check #$failOnCheck")
        } catch (_: MacUnlockException.TargetChanged) {
          // expected
        }
        mock.awaitClientClosed()
        assertEquals(failOnCheck, checkCount)
        assertNull("Must never transmit username if target changed before ARD write", mock.receivedUser.get())
        assertNull("Must never transmit password if target changed before ARD write", mock.receivedPass.get())
      } finally {
        mock.close()
      }
    }
  }

  @Test
  fun macUnlockerPollRespectsDeepSleepClockAndReturnsUnknownWhenSubsequentPollsTimeout() = runBlocking {
    // 1. Poll #1 returns STILL_LOCKED, poll #2 hangs past unified deadline -> must return STATUS_UNKNOWN (not stale STILL_LOCKED!)
    val mock1 = startMockArdServer(expectedUser = "alice", expectedPass = "pass-slow")
    try {
      var callNum = 0
      val startedAt = System.nanoTime()
      val res = MacUnlocker.unlock(
        host = "127.0.0.1",
        port = mock1.port,
        username = "alice",
        password = "pass-slow",
        statusDispatcher = Dispatchers.Unconfined,
        pollAttempts = 16,
        pollIntervalMs = 20L,
        pollTimeoutMs = 250L,
        checkMacStatus = { _ ->
          callNum += 1
          when (callNum) {
            1, 2 -> MacWakeStatus(screenLocked = true, clamshellClosed = false, verified = true)
            else -> {
              delay(5_000L)
              MacWakeStatus(screenLocked = true, clamshellClosed = false, verified = true)
            }
          }
        },
        onStatus = { },
      )
      val elapsedMs = (System.nanoTime() - startedAt) / 1_000_000L
      mock1.awaitClientClosed()
      assertEquals(MacUnlockOutcome.STATUS_UNKNOWN, res.outcome)
      assertTrue(res.authenticated)
      assertTrue("Post-ARD poll should finish near unified 250ms deadline, took ${elapsedMs}ms", elapsedMs < 1500L)
    } finally {
      mock1.close()
    }

    // 2. Deep-sleep clock jump (+10s) past deadline during locked poll -> returns STATUS_UNKNOWN immediately
    val mock2 = startMockArdServer(expectedUser = "alice", expectedPass = "pass-sleep")
    try {
      var fakeNow = 1000L
      var polls = 0
      val res = MacUnlocker.unlock(
        host = "127.0.0.1",
        port = mock2.port,
        username = "alice",
        password = "pass-sleep",
        statusDispatcher = Dispatchers.Unconfined,
        pollAttempts = 16,
        pollIntervalMs = 20L,
        pollTimeoutMs = 5_000L,
        clockMs = { fakeNow },
        checkMacStatus = { _ ->
          polls += 1
          if (polls == 2) fakeNow += 10_000L // simulate 10s device deep sleep during first post-ARD poll
          MacWakeStatus(screenLocked = true, clamshellClosed = false, verified = true)
        },
        onStatus = { },
      )
      mock2.awaitClientClosed()
      assertEquals("Should abort immediately after elapsed-clock jumps past deadline", 2, polls)
      assertEquals(MacUnlockOutcome.STATUS_UNKNOWN, res.outcome)
      assertNull(res.keepalive)
    } finally {
      mock2.close()
    }

    // 3. Late unlocked clamshell response arriving AFTER elapsed-clock jumps past deadline must NEVER establish keepalive!
    val mock3 = startMockArdServer(expectedUser = "alice", expectedPass = "pass-late")
    try {
      var fakeNow = 5000L
      var polls = 0
      val res = MacUnlocker.unlock(
        host = "127.0.0.1",
        port = mock3.port,
        username = "alice",
        password = "pass-late",
        keepAliveIfClamshell = true,
        statusDispatcher = Dispatchers.Unconfined,
        pollAttempts = 16,
        pollIntervalMs = 20L,
        pollTimeoutMs = 5_000L,
        clockMs = { fakeNow },
        checkMacStatus = { _ ->
          polls += 1
          if (polls == 1) {
            MacWakeStatus(screenLocked = true, clamshellClosed = true, verified = true)
          } else {
            fakeNow += 10_000L // expired past deadline before result returned!
            MacWakeStatus(screenLocked = false, clamshellClosed = true, verified = true)
          }
        },
        onStatus = { },
      )
      mock3.awaitClientClosed()
      assertEquals(2, polls)
      assertEquals(MacUnlockOutcome.STATUS_UNKNOWN, res.outcome)
      assertNull("Expired late unlock response must never establish a keepalive session", res.keepalive)
    } finally {
      mock3.close()
    }
  }

  private fun readCString(buf: ByteArray, offset: Int, maxLen: Int): String {
    var end = offset
    val limit = offset + maxLen
    while (end < limit && buf[end] != 0.toByte()) {
      end += 1
    }
    return String(buf, offset, end - offset, Charsets.UTF_8)
  }

  private class MockArdServer(
    val server: ServerSocket,
    val receivedUser: AtomicReference<String?>,
    val receivedPass: AtomicReference<String?>,
    val keyDownSyms: CopyOnWriteArrayList<Int>,
    val pointerEvents: CopyOnWriteArrayList<Pair<Int, Int>>,
    private val serverError: AtomicReference<Throwable?>,
    private val closedLatch: CountDownLatch,
    private val worker: Thread,
  ) {
    val port: Int get() = server.localPort
    fun assertNoServerErrors() {
      serverError.get()?.let { throw AssertionError("MockArdServer failed: ${it.message}", it) }
    }
    fun awaitClientClosed() {
      assertTrue("Mock ARD server expected client socket to close", closedLatch.await(3, TimeUnit.SECONDS))
      assertNoServerErrors()
    }
    fun close() {
      runCatching { server.close() }
      worker.join(1000)
      assertNoServerErrors()
    }
  }

  private fun startMockArdServer(
    expectedUser: String,
    expectedPass: String,
    expectAbortedBeforeCredentials: Boolean = false,
  ): MockArdServer {
    val keyLen = 64
    val rng = Random(991177L)
    val p = BigInteger.probablePrime(keyLen * 8, rng)
    val g = BigInteger.valueOf(2)
    val serverPriv = BigInteger(128, rng).setBit(127)
    val serverPub = g.modPow(serverPriv, p)
    val primeBytes = ArdCrypto.toUnsignedFixedBytes(p, keyLen)
    val serverPubBytes = ArdCrypto.toUnsignedFixedBytes(serverPub, keyLen)

    val server = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))
    val receivedUser = AtomicReference<String?>(null)
    val receivedPass = AtomicReference<String?>(null)
    val keyDownSyms = CopyOnWriteArrayList<Int>()
    val pointerEvents = CopyOnWriteArrayList<Pair<Int, Int>>()
    val serverError = AtomicReference<Throwable?>(null)
    val closedLatch = CountDownLatch(1)

    val worker = thread(isDaemon = true) {
      try {
        server.accept().use { sock ->
          sock.soTimeout = 5000
          val input = DataInputStream(sock.getInputStream())
          val output = sock.getOutputStream()

          // 1. Version
          output.write("RFB 003.889\n".toByteArray(Charsets.US_ASCII))
          output.flush()
          val clientVer = ByteArray(12)
          input.readFully(clientVer)
          assertEquals("RFB 003.008\n", String(clientVer, Charsets.US_ASCII))

          // 2. Security types (offer 30 = Apple ARD)
          output.write(byteArrayOf(1, 30))
          output.flush()
          assertEquals(30, input.readUnsignedByte())

          // 3. Send DH challenge
          output.write(byteArrayOf(0, 2, 0, keyLen.toByte()))
          output.write(primeBytes)
          output.write(serverPubBytes)
          output.flush()

          // Read 128B encrypted credentials + keyLen clientPub
          if (expectAbortedBeforeCredentials) {
            val b = input.read()
            assertEquals("Expected literally 0 credential bytes before EOF", -1, b)
            return@use
          }
          val enc = ByteArray(128)
          val clientPubBytes = ByteArray(keyLen)
          input.readFully(enc)
          input.readFully(clientPubBytes)

          val shared = ArdCrypto.toUnsignedFixedBytes(BigInteger(1, clientPubBytes).modPow(serverPriv, p), keyLen)
          val aesKey = MessageDigest.getInstance("MD5").digest(shared)
          val cipher = Cipher.getInstance("AES/ECB/NoPadding")
          cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(aesKey, "AES"))
          val dec = cipher.doFinal(enc)
          val user = readCString(dec, 0, 64)
          val pass = readCString(dec, 64, 64)
          receivedUser.set(user)
          receivedPass.set(pass)

          val ok = (user == expectedUser && pass == expectedPass)
          output.write(byteArrayOf(0, 0, 0, if (ok) 0 else 1))
          output.flush()
          if (!ok) return@use

          // 5. ClientInit + ServerInit
          assertEquals(1, input.readUnsignedByte())
          val name = "TestMac".toByteArray(Charsets.US_ASCII)
          val srvInit = ByteBuffer.allocate(24 + name.size).order(ByteOrder.BIG_ENDIAN)
          srvInit.putShort(1920)
          srvInit.putShort(1080)
          srvInit.put(ByteArray(16)) // pixel format
          srvInit.putInt(name.size)
          srvInit.put(name)
          output.write(srvInit.array())
          output.flush()

          // Read RFB client-to-server events until client closes socket
          while (true) {
            val msgType = try {
              input.readUnsignedByte()
            } catch (_: EOFException) {
              break
            }
            when (msgType) {
              5 -> { // PointerEvent (5 more bytes)
                input.readUnsignedByte() // buttonMask
                val x = input.readUnsignedShort()
                val y = input.readUnsignedShort()
                pointerEvents += (x to y)
              }
              4 -> { // KeyEvent (7 more bytes)
                val down = input.readUnsignedByte() != 0
                input.readUnsignedShort() // padding
                val sym = input.readInt()
                if (down) keyDownSyms += sym
              }
              2 -> { // SetEncodings
                input.readUnsignedByte()
                val count = input.readUnsignedShort()
                repeat(count) { input.readInt() }
              }
              else -> fail("Unexpected RFB client message type: $msgType")
            }
          }
        }
      } catch (t: Throwable) {
        if (!server.isClosed) {
          serverError.compareAndSet(null, t)
        }
      } finally {
        closedLatch.countDown()
      }
    }

    return MockArdServer(server, receivedUser, receivedPass, keyDownSyms, pointerEvents, serverError, closedLatch, worker)
  }
}
