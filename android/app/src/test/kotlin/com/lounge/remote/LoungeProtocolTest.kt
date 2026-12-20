package com.lounge.remote

import com.lounge.remote.data.EndpointUrlBuilder
import com.lounge.remote.data.LoungeJson
import com.lounge.remote.data.PairingParser
import com.lounge.remote.data.RemoteCommand
import com.lounge.remote.data.SavedMacProfile
import com.lounge.remote.data.WsCommandPayload
import com.lounge.remote.net.UdpPointerProtocol
import com.lounge.remote.stream.AnnexBConverter
import com.lounge.remote.stream.DisplayFrameRect
import com.lounge.remote.ui.ScreenGeometry
import com.lounge.remote.ui.TrackpadPhysics
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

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
}
