package com.lounge.remote.stream

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

data class VideoCodecConfig(
  val mimeType: String,
  val width: Int,
  val height: Int,
  val csd0: ByteArray,
  val csd1: ByteArray?,
  val combinedAnnexB: ByteArray,
) {
  override fun equals(other: Any?): Boolean {
    if (this === other) return true
    if (other !is VideoCodecConfig) return false
    return mimeType == other.mimeType &&
      width == other.width &&
      height == other.height &&
      csd0.contentEquals(other.csd0) &&
      ((csd1 == null && other.csd1 == null) || (csd1 != null && other.csd1 != null && csd1.contentEquals(other.csd1)))
  }

  override fun hashCode(): Int {
    var result = mimeType.hashCode()
    result = 31 * result + width
    result = 31 * result + height
    result = 31 * result + csd0.contentHashCode()
    result = 31 * result + (csd1?.contentHashCode() ?: 0)
    return result
  }
}

data class VideoFrameHeader(
  val isKeyframe: Boolean,
  val ptsUs: Long,
  val payloadOffset: Int,
)

/**
 * Pure binary parser & AVCC/HVCC -> Annex-B converter for Lounge's `/ws/screen` wire protocol:
 * - `0x02`: H.264 config `[1B 0x02][2B w][2B h][2B spsLen][sps][2B ppsLen][pps]`
 * - `0x04`: HEVC config  `[1B 0x04][2B w][2B h][1B count]([2B len][ps])...`
 * - `0x03`: Video frame  `[1B 0x03][1B flags][8B ptsUs BE][4B naluLen BE + nalu]...`
 */
object AnnexBConverter {
  val START_CODE = byteArrayOf(0x00, 0x00, 0x00, 0x01)

  fun readUInt16BE(data: ByteArray, offset: Int): Int =
    ((data[offset].toInt() and 0xFF) shl 8) or (data[offset + 1].toInt() and 0xFF)

  fun readInt32BE(data: ByteArray, offset: Int): Int =
    ((data[offset].toInt() and 0xFF) shl 24) or
      ((data[offset + 1].toInt() and 0xFF) shl 16) or
      ((data[offset + 2].toInt() and 0xFF) shl 8) or
      (data[offset + 3].toInt() and 0xFF)

  fun readInt64BE(data: ByteArray, offset: Int): Long {
    var v = 0L
    for (i in 0 until 8) {
      v = (v shl 8) or (data[offset + i].toLong() and 0xFFL)
    }
    return v
  }

  fun parseH264Config(data: ByteArray): VideoCodecConfig? {
    if (data.size < 9 || data[0] != 0x02.toByte()) return null
    val w = readUInt16BE(data, 1)
    val h = readUInt16BE(data, 3)
    val spsLen = readUInt16BE(data, 5)
    val spsStart = 7
    val ppsLenOff = spsStart + spsLen
    if (spsLen <= 0 || ppsLenOff + 2 > data.size) return null
    val ppsLen = readUInt16BE(data, ppsLenOff)
    val ppsStart = ppsLenOff + 2
    if (ppsLen <= 0 || ppsStart + ppsLen > data.size) return null

    val csd0 = ByteArray(4 + spsLen)
    START_CODE.copyInto(csd0, 0)
    data.copyInto(csd0, 4, spsStart, spsStart + spsLen)

    val csd1 = ByteArray(4 + ppsLen)
    START_CODE.copyInto(csd1, 0)
    data.copyInto(csd1, 4, ppsStart, ppsStart + ppsLen)

    val combined = ByteArray(csd0.size + csd1.size)
    csd0.copyInto(combined, 0)
    csd1.copyInto(combined, csd0.size)

    return VideoCodecConfig(
      mimeType = "video/avc",
      width = w,
      height = h,
      csd0 = csd0,
      csd1 = csd1,
      combinedAnnexB = combined,
    )
  }

  fun parseHevcConfig(data: ByteArray): VideoCodecConfig? {
    if (data.size < 8 || data[0] != 0x04.toByte()) return null
    val w = readUInt16BE(data, 1)
    val h = readUInt16BE(data, 3)
    val count = data[5].toInt() and 0xFF
    if (count !in 3..16) return null

    val out = ByteArrayOutputStream(128)
    var cursor = 6
    for (i in 0 until count) {
      if (cursor + 2 > data.size) return null
      val len = readUInt16BE(data, cursor)
      cursor += 2
      if (len <= 0 || cursor + len > data.size) return null
      out.write(START_CODE)
      out.write(data, cursor, len)
      cursor += len
    }
    val combined = out.toByteArray()
    if (combined.isEmpty()) return null
    return VideoCodecConfig(
      mimeType = "video/hevc",
      width = w,
      height = h,
      csd0 = combined,
      csd1 = null,
      combinedAnnexB = combined,
    )
  }

  fun parseVideoFrameHeader(data: ByteArray): VideoFrameHeader? {
    if (data.size <= 14 || data[0] != 0x03.toByte()) return null
    val flags = data[1].toInt() and 0xFF
    val isKeyframe = (flags and 0x01) != 0
    val ptsUs = readInt64BE(data, 2)
    return VideoFrameHeader(isKeyframe = isKeyframe, ptsUs = ptsUs, payloadOffset = 10)
  }

  /**
   * Converts 4-byte length-prefixed AVCC/HVCC NAL units into Annex-B (`00 00 00 01`) byte stream
   * suitable for Android `MediaCodec`. Returns null if input is malformed or empty.
   */
  fun avccToAnnexB(
    data: ByteArray,
    offset: Int,
    length: Int,
    prependCsd: ByteArray? = null,
  ): ByteArray? {
    if (offset < 0 || length <= 4 || offset + length > data.size) return null
    val end = offset + length
    val extra = prependCsd?.size ?: 0
    // Same exact length for 4-byte length header -> 4-byte Annex-B start code!
    val out = ByteArray(extra + length)
    var dst = 0
    if (prependCsd != null && prependCsd.isNotEmpty()) {
      prependCsd.copyInto(out, 0)
      dst = prependCsd.size
    }

    var cursor = offset
    var naluCount = 0
    while (cursor + 4 <= end) {
      val naluLen = readInt32BE(data, cursor)
      cursor += 4
      if (naluLen <= 0 || cursor + naluLen > end) return null
      START_CODE.copyInto(out, dst)
      dst += 4
      data.copyInto(out, dst, cursor, cursor + naluLen)
      dst += naluLen
      cursor += naluLen
      naluCount += 1
    }
    if (naluCount == 0 || cursor != end) return null
    return if (dst == out.size) out else out.copyOf(dst)
  }

  /**
   * Zero-allocation AVCC/HVCC -> Annex-B direct writer into a `MediaCodec` input `ByteBuffer`.
   * Returns:
   * - `> 0`: exact bytes written
   * - `-1`: destination capacity too small (caller should grow `KEY_MAX_INPUT_SIZE`)
   * - `-2`: malformed AVCC/HVCC payload
   */
  fun writeAvccAsAnnexB(
    data: ByteArray,
    offset: Int,
    length: Int,
    prependCsd: ByteArray?,
    dst: ByteBuffer,
  ): Int {
    if (offset < 0 || length <= 4 || offset + length > data.size) return -2
    val extra = prependCsd?.size ?: 0
    val required = extra + length
    if (dst.capacity() < required) return -1

    dst.clear()
    if (prependCsd != null && extra > 0) {
      dst.put(prependCsd)
    }

    val end = offset + length
    var cursor = offset
    var naluCount = 0
    while (cursor + 4 <= end) {
      val naluLen = readInt32BE(data, cursor)
      cursor += 4
      if (naluLen <= 0 || cursor + naluLen > end) {
        dst.clear()
        return -2
      }
      dst.put(START_CODE)
      dst.put(data, cursor, naluLen)
      cursor += naluLen
      naluCount += 1
    }
    if (naluCount == 0 || cursor != end) {
      dst.clear()
      return -2
    }
    return dst.position()
  }
}
