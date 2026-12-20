package com.lounge.remote.stream

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.min

/**
 * Low-latency 48kHz Stereo AAC-LC -> MediaCodec -> AudioTrack playback engine.
 * Tracks session generations so unexpected worker exits always reset state cleanly and notify
 * the caller to recover or unmute Mac rather than staying permanently silent.
 */
class AacAudioPlayer(
  private val onPlaybackFailed: (String) -> Unit = {},
) {
  private val running = AtomicBoolean(false)
  private val sessionGen = AtomicLong(0)
  private val queue = ArrayBlockingQueue<ByteArray>(28)
  @Volatile private var workerThread: Thread? = null

  fun start() {
    if (!running.compareAndSet(false, true)) return
    val myGen = sessionGen.incrementAndGet()
    queue.clear()
    val t = Thread({ runLoop(myGen) }, "lounge-audio-dec").apply {
      priority = Thread.MAX_PRIORITY
      isDaemon = true
    }
    workerThread = t
    t.start()
  }

  fun enqueueAac(aacPacket: ByteArray) {
    if (!running.get() || aacPacket.isEmpty()) return
    if (!queue.offer(aacPacket)) {
      queue.poll()
      queue.offer(aacPacket)
    }
  }

  fun enterSilence() = Unit

  fun stop() {
    sessionGen.incrementAndGet()
    running.set(false)
    queue.clear()
    val old = workerThread
    workerThread = null
    old?.interrupt()
  }

  private fun runLoop(myGen: Long) {
    var codec: MediaCodec? = null
    var track: AudioTrack? = null
    var failureMsg: String? = null
    try {
      codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
      val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, CHANNELS)
      format.setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
      format.setInteger(MediaFormat.KEY_IS_ADTS, 0)
      format.setByteBuffer("csd-0", ByteBuffer.wrap(byteArrayOf(0x11, 0x90.toByte())))
      codec.configure(format, null, null, 0)
      codec.start()

      val minBuf = AudioTrack.getMinBufferSize(
        SAMPLE_RATE,
        AudioFormat.CHANNEL_OUT_STEREO,
        AudioFormat.ENCODING_PCM_16BIT,
      ).coerceAtLeast(4096)
      val bufferBytes = maxOf(minBuf * 2, SAMPLE_RATE * 4 * 100 / 1000)

      track = AudioTrack.Builder()
        .setAudioAttributes(
          AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
            .build(),
        )
        .setAudioFormat(
          AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(SAMPLE_RATE)
            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
            .build(),
        )
        .setBufferSizeInBytes(bufferBytes)
        .setTransferMode(AudioTrack.MODE_STREAM)
        .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
        .build()
      track.play()

      val info = MediaCodec.BufferInfo()
      var ptsUs = 0L
      var fadeSamplesRemaining = FADE_IN_FRAMES
      var pcmScratch = ByteArray(8192)

      while (running.get() && sessionGen.get() == myGen) {
        val packet = try {
          queue.take()
        } catch (_: InterruptedException) {
          break
        }
        if (!running.get() || sessionGen.get() != myGen) break

        val inIdx = codec.dequeueInputBuffer(15_000L)
        if (inIdx >= 0) {
          val inBuf = codec.getInputBuffer(inIdx)
          if (inBuf != null && inBuf.capacity() >= packet.size) {
            inBuf.clear()
            inBuf.put(packet)
            codec.queueInputBuffer(inIdx, 0, packet.size, ptsUs, 0)
            ptsUs += FRAME_DURATION_US
          } else {
            codec.queueInputBuffer(inIdx, 0, 0, ptsUs, 0)
          }
        }

        while (running.get() && sessionGen.get() == myGen) {
          val outIdx = codec.dequeueOutputBuffer(info, 0L)
          if (outIdx >= 0) {
            val outBuf = codec.getOutputBuffer(outIdx)
            if (outBuf != null && info.size > 0) {
              if (pcmScratch.size < info.size) {
                pcmScratch = ByteArray(info.size)
              }
              outBuf.position(info.offset)
              outBuf.limit(info.offset + info.size)
              outBuf.get(pcmScratch, 0, info.size)

              if (fadeSamplesRemaining > 0) {
                fadeSamplesRemaining = applyFadeInPcm16(pcmScratch, info.size, fadeSamplesRemaining)
              }
              val written = track.write(pcmScratch, 0, info.size, AudioTrack.WRITE_BLOCKING)
              if (written < 0) {
                throw IllegalStateException("AudioTrack write failed ($written)")
              }
            }
            codec.releaseOutputBuffer(outIdx, false)
          } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
            continue
          } else {
            break
          }
        }
      }
    } catch (e: Exception) {
      if (running.get() && sessionGen.get() == myGen) {
        failureMsg = e.localizedMessage ?: "音频解码异常"
      }
    } finally {
      runCatching { track?.pause() }
      runCatching { track?.flush() }
      runCatching { track?.release() }
      runCatching { codec?.stop() }
      runCatching { codec?.release() }
      if (sessionGen.get() == myGen) {
        running.set(false)
        workerThread = null
        if (failureMsg != null) {
          onPlaybackFailed(failureMsg)
        }
      }
    }
  }

  private fun applyFadeInPcm16(pcm: ByteArray, sizeBytes: Int, remainingFramesStart: Int): Int {
    val totalFrames = sizeBytes / 4
    val bb = ByteBuffer.wrap(pcm, 0, sizeBytes).order(ByteOrder.LITTLE_ENDIAN)
    var remaining = remainingFramesStart
    val count = min(totalFrames, remaining)
    for (i in 0 until count) {
      val progress = (FADE_IN_FRAMES - remaining + 1).toFloat() / FADE_IN_FRAMES.toFloat()
      val gain = progress.coerceIn(0f, 1f)
      val off = i * 4
      val left = (bb.getShort(off) * gain).toInt().toShort()
      val right = (bb.getShort(off + 2) * gain).toInt().toShort()
      bb.putShort(off, left)
      bb.putShort(off + 2, right)
      remaining -= 1
    }
    return remaining
  }

  companion object {
    private const val SAMPLE_RATE = 48_000
    private const val CHANNELS = 2
    private const val FRAME_DURATION_US = 21_333L
    private const val FADE_IN_FRAMES = 240
  }
}
