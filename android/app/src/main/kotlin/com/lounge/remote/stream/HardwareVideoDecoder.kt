package com.lounge.remote.stream

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.os.SystemClock
import android.view.Surface
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

data class DecoderTelemetrySnapshot(
  val renderedFps: Int = 0,
  val decodeMs: Double = 0.0,
  val jitterMs: Double = 0.0,
  val cushionMs: Double = 16.0,
  val droppedFrames: Long = 0L,
  val waitingForKeyframeMs: Long = 0L,
)

/**
 * High-performance asynchronous hardware `MediaCodec` H.265 / H.264 decoder tuned for 60fps desktop streaming:
 * - Runs on a dedicated `THREAD_PRIORITY_URGENT_DISPLAY` `HandlerThread` (zero UI-thread jitter).
 * - Zero-copy AVCC/HVCC -> Annex-B direct write into native `MediaCodec` input `ByteBuffer` (eliminates per-frame GC pauses).
 * - Generous bounded ingress queue (`24` frames) with smart IDR-skip instead of aggressive 6-frame drops,
 *   eliminating Wi-Fi A-MPDU burst freezes and spurious keyframe storms.
 * - RFC 3550 arrival jitter estimator + smooth `releaseOutputBuffer(index, renderTimestampNs)` VSync pacing PLL
 *   so clumped TCP/Wi-Fi frames render on crisp, evenly-spaced 16.67ms VSync intervals.
 * - Locks LTPO displays (like vivo X Fold5 120Hz) to a seamless 60fps/120fps cadence via `Surface.setFrameRate`.
 * - Synchronous `detachSurfaceSynchronously()` fence and full codec recreation on epoch changes (never async `flush()`).
 */
class HardwareVideoDecoder(
  private val onRequestKeyframe: () -> Unit,
  private val onFrameRendered: (epoch: Long) -> Unit = {},
  private val onRenderInvalidated: () -> Unit = {},
  private val onFatalError: (String) -> Unit,
) {
  private data class IngressPacket(
    val rawPacket: ByteArray,
    val epoch: Long,
    val arrivalNs: Long,
    val isKeyframe: Boolean,
    val ptsUs: Long,
    val payloadOffset: Int,
  )

  private data class PendingFrame(
    val rawPacket: ByteArray,
    val payloadOffset: Int,
    val payloadLen: Int,
    val ptsUs: Long,
    val isKeyframe: Boolean,
    val epoch: Long,
    val arrivalNs: Long,
    val prependCsd: ByteArray?,
  )

  private data class InFlightMeta(
    val epoch: Long,
    val isKeyframe: Boolean,
    val enqueueNs: Long,
    val arrivalNs: Long,
  )

  private data class RenderedPendingMeta(
    val epoch: Long,
    val scheduledReleaseUptimeMs: Long,
  )

  private val thread = HandlerThread("lounge-video-dec", Process.THREAD_PRIORITY_URGENT_DISPLAY).apply { start() }
  private val handler = Handler(thread.looper)
  private val released = AtomicBoolean(false)
  private val surfaceGen = AtomicLong(0)
  private val currentEpoch = AtomicLong(0)
  private val activeSurfaceRef = AtomicReference<Surface?>(null)
  private val lastKeyframeReqMs = AtomicLong(0)

  val activeEpoch: Long
    get() = currentEpoch.get()

  // Telemetry counters
  private val renderedFramesInWindow = AtomicInteger(0)
  private val droppedFramesTotal = AtomicLong(0)
  @Volatile private var latestDecodeMs: Double = 0.0
  @Volatile private var latestJitterMs: Double = 0.0
  @Volatile private var latestCushionMs: Double = BASE_CUSHION_MS
  @Volatile private var waitingKeyframeSinceUptimeMs: Long = 0L
  @Volatile private var ingressWaitingSinceUptimeMs: Long = 0L
  @Volatile private var awaitingFirstRenderSinceUptimeMs: Long = 0L
  @Volatile private var backgroundedFlag: Boolean = false

  // Strictly bounded ingress queue guarded by ingressLock BEFORE touching Handler
  private val ingressLock = Any()
  private val ingressQueue = ArrayDeque<IngressPacket>(MAX_INGRESS_FRAMES + 2)
  private val ingressDrainScheduled = AtomicBoolean(false)
  private var ingressDropUntilKeyframe = false

  // Handler-thread-only decoder state
  private var surface: Surface? = null
  private var currentConfig: VideoCodecConfig? = null
  private var configuredConfig: VideoCodecConfig? = null
  private var codec: MediaCodec? = null
  private var codecGen: Long = 0
  private var waitingForKeyframe: Boolean = true
  private var isBackgrounded: Boolean = false
  private var consecutiveFailures: Int = 0
  private var targetFps: Int = 60
  private val pendingFrames = ArrayDeque<PendingFrame>(MAX_PENDING_FRAMES + 2)
  private val availableInputIndices = ArrayDeque<Int>(16)
  private val inFlightByPts = LinkedHashMap<Long, InFlightMeta>(24)
  private val renderedPendingByPts = LinkedHashMap<Long, RenderedPendingMeta>(32)
  private var confirmedRenderForCurrentCodec: Boolean = false
  private var hasSeenFrameRenderedCallback: Boolean = false
  private var releasedCountForCurrentEpoch: Int = 0
  private var idrSubmitCheckScheduled: Boolean = false
  private var outputRenderConfirmScheduled: Boolean = false
  private var lastOutputFormatMatches: Boolean = true

  // Handler-thread-only RFC 3550 adaptive VSync pacing state
  private var pacingAnchored: Boolean = false
  private var anchorPtsUs: Long = 0L
  private var anchorRenderNs: Long = 0L
  private var lastArrivalNs: Long = 0L
  private var lastPtsUs: Long = 0L
  private var videoJitterMs: Double = 0.0
  private var targetCushionMs: Double = BASE_CUSHION_MS
  private var lastJitterSpikeNs: Long = 0L
  private var smoothDecodeMs: Double = 0.0

  private val drainIngressRunnable = Runnable {
    ingressDrainScheduled.set(false)
    drainIngressLocked()
  }

  fun setTargetFps(fps: Int) {
    val clamped = fps.coerceIn(15, 60)
    if (released.get()) return
    handler.post {
      targetFps = clamped
      surface?.let { applySurfaceFrameRate(it, clamped.toFloat()) }
    }
  }

  fun consumeTelemetryWindow(): DecoderTelemetrySnapshot {
    val rendered = renderedFramesInWindow.getAndSet(0)
    val nowMs = SystemClock.uptimeMillis()
    val waitMs = if (backgroundedFlag) {
      0L
    } else {
      val handlerWait = waitingKeyframeSinceUptimeMs.let { if (it > 0L) (nowMs - it).coerceAtLeast(0L) else 0L }
      val ingressWait = ingressWaitingSinceUptimeMs.let { if (it > 0L) (nowMs - it).coerceAtLeast(0L) else 0L }
      val firstRenderWait = awaitingFirstRenderSinceUptimeMs.let { if (it > 0L) (nowMs - it).coerceAtLeast(0L) else 0L }
      max(handlerWait, max(ingressWait, firstRenderWait))
    }
    return DecoderTelemetrySnapshot(
      renderedFps = rendered,
      decodeMs = latestDecodeMs,
      jitterMs = latestJitterMs,
      cushionMs = latestCushionMs,
      droppedFrames = droppedFramesTotal.get(),
      waitingForKeyframeMs = waitMs,
    )
  }

  private fun requestKeyframeThrottled(force: Boolean = false) {
    val now = SystemClock.uptimeMillis()
    val prev = lastKeyframeReqMs.get()
    if (force || (now - prev) >= 850L) {
      lastKeyframeReqMs.set(now)
      onRequestKeyframe()
    }
  }

  private fun resetPacingLocked() {
    pacingAnchored = false
    anchorPtsUs = 0L
    anchorRenderNs = 0L
    lastArrivalNs = 0L
    lastPtsUs = 0L
    videoJitterMs = 0.0
    targetCushionMs = BASE_CUSHION_MS
    lastJitterSpikeNs = 0L
    latestJitterMs = 0.0
    latestCushionMs = BASE_CUSHION_MS
  }

  private fun markWaitingForKeyframeLocked(waiting: Boolean) {
    waitingForKeyframe = waiting
    waitingKeyframeSinceUptimeMs = if (waiting) SystemClock.uptimeMillis() else 0L
  }

  fun resetFailureBudget() {
    if (released.get()) return
    handler.post {
      consecutiveFailures = 0
    }
  }

  fun advanceEpoch(requestFreshKeyframe: Boolean = false, clearConfig: Boolean = false): Long {
    val next = currentEpoch.incrementAndGet()
    synchronized(ingressLock) {
      ingressQueue.clear()
      ingressDropUntilKeyframe = false
      ingressWaitingSinceUptimeMs = 0L
    }
    if (!released.get()) {
      handler.post {
        pendingFrames.clear()
        inFlightByPts.clear()
        renderedPendingByPts.clear()
        confirmedRenderForCurrentCodec = false
        releasedCountForCurrentEpoch = 0
        idrSubmitCheckScheduled = false
        outputRenderConfirmScheduled = false
        lastOutputFormatMatches = true
        awaitingFirstRenderSinceUptimeMs = SystemClock.uptimeMillis()
        resetPacingLocked()
        markWaitingForKeyframeLocked(true)
        if (clearConfig) {
          currentConfig = null
          releaseCodecLocked()
          if (requestFreshKeyframe) {
            requestKeyframeThrottled(force = true)
          }
        } else if (codec != null) {
          // Recreate codec instance (incrementing codecGen) instead of async flush() so pre-flush
          // callbacks queued on Handler can NEVER operate on invalidated buffer indices!
          reconfigureLocked()
        } else if (requestFreshKeyframe) {
          requestKeyframeThrottled(force = true)
        }
      }
    }
    return next
  }

  fun attachSurface(newSurface: Surface) {
    if (released.get()) return
    val gen = surfaceGen.incrementAndGet()
    activeSurfaceRef.set(newSurface)
    handler.post {
      if (released.get() || surfaceGen.get() != gen) return@post
      if (surface === newSurface && codec != null) {
        applySurfaceFrameRate(newSurface, targetFps.toFloat())
        return@post
      }
      surface = newSurface
      applySurfaceFrameRate(newSurface, targetFps.toFloat())
      consecutiveFailures = 0
      val existingCodec = codec
      val cfg = currentConfig
      if (existingCodec != null && cfg != null && cfg == configuredConfig && newSurface.isValid) {
        val swapped = runCatching {
          existingCodec.setOutputSurface(newSurface)
          true
        }.getOrDefault(false)
        if (swapped) {
          onRenderInvalidated()
          renderedPendingByPts.clear()
          confirmedRenderForCurrentCodec = false
          releasedCountForCurrentEpoch = 0
          idrSubmitCheckScheduled = false
          outputRenderConfirmScheduled = false
          awaitingFirstRenderSinceUptimeMs = SystemClock.uptimeMillis()
          resetPacingLocked()
          markWaitingForKeyframeLocked(true)
          requestKeyframeThrottled(force = true)
          return@post
        }
      }
      reconfigureLocked()
    }
  }

  private fun applySurfaceFrameRate(surf: Surface, fps: Float) {
    if (!surf.isValid) return
    runCatching {
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        surf.setFrameRate(
          fps,
          Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE,
          Surface.CHANGE_FRAME_RATE_ONLY_IF_SEAMLESS,
        )
      } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        surf.setFrameRate(fps, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
      }
    }
  }

  /**
   * Synchronously blocks rendering onto `oldSurface` immediately via `activeSurfaceRef` and waits
   * for `MediaCodec` release on the decoder thread before `surfaceDestroyed()` returns.
   */
  fun detachSurfaceSynchronously(oldSurface: Surface) {
    if (released.get()) return
    activeSurfaceRef.compareAndSet(oldSurface, null)
    surfaceGen.incrementAndGet()
    synchronized(ingressLock) {
      ingressQueue.clear()
    }
    val latch = CountDownLatch(1)
    val posted = handler.postAtFrontOfQueue {
      try {
        if (surface === oldSurface) {
          surface = null
          pendingFrames.clear()
          availableInputIndices.clear()
          inFlightByPts.clear()
          renderedPendingByPts.clear()
          confirmedRenderForCurrentCodec = false
          releasedCountForCurrentEpoch = 0
          idrSubmitCheckScheduled = false
          outputRenderConfirmScheduled = false
          awaitingFirstRenderSinceUptimeMs = 0L
          resetPacingLocked()
          releaseCodecLocked()
        }
      } finally {
        latch.countDown()
      }
    }
    if (posted && Thread.currentThread() !== thread) {
      var interrupted = false
      while (true) {
        try {
          latch.await()
          break
        } catch (_: InterruptedException) {
          interrupted = true
        }
      }
      if (interrupted) {
        Thread.currentThread().interrupt()
      }
    }
  }

  fun setBackgrounded(bg: Boolean) {
    if (released.get()) return
    backgroundedFlag = bg
    if (bg) {
      synchronized(ingressLock) {
        ingressQueue.clear()
        ingressDropUntilKeyframe = true
        ingressWaitingSinceUptimeMs = 0L
      }
    } else {
      synchronized(ingressLock) {
        ingressDropUntilKeyframe = false
        ingressWaitingSinceUptimeMs = 0L
      }
    }
    handler.post {
      val wasBackgrounded = isBackgrounded
      isBackgrounded = bg
      if (bg) {
        pendingFrames.clear()
        inFlightByPts.clear()
        renderedPendingByPts.clear()
        confirmedRenderForCurrentCodec = false
        idrSubmitCheckScheduled = false
        outputRenderConfirmScheduled = false
        awaitingFirstRenderSinceUptimeMs = 0L
        resetPacingLocked()
        markWaitingForKeyframeLocked(true)
      } else if (wasBackgrounded) {
        awaitingFirstRenderSinceUptimeMs = SystemClock.uptimeMillis()
        resetPacingLocked()
        markWaitingForKeyframeLocked(true)
        consecutiveFailures = 0
        if (surface?.isValid == true && currentConfig != null) {
          reconfigureLocked()
        } else if (currentConfig != null) {
          requestKeyframeThrottled(force = true)
        }
      }
    }
  }

  fun updateConfig(config: VideoCodecConfig, epoch: Long) {
    if (released.get()) return
    handler.post {
      if (released.get() || epoch < currentEpoch.get()) return@post
      val changed = (currentConfig != config)
      val profileChanged = currentConfig?.mimeType != config.mimeType ||
        currentConfig?.width != config.width ||
        currentConfig?.height != config.height
      currentConfig = config
      if (profileChanged) {
        consecutiveFailures = 0
      }
      if (changed || codec == null) {
        reconfigureLocked()
      }
    }
  }

  /**
   * Bounded pre-Handler admission with smart IDR-skip so normal Wi-Fi A-MPDU bursts NEVER
   * trigger disruptive keyframe storms or 300ms freezes.
   */
  fun enqueueVideoPacket(packet: ByteArray, epoch: Long) {
    if (released.get() || epoch < currentEpoch.get()) return
    val header = AnnexBConverter.parseVideoFrameHeader(packet) ?: return
    val arrivalNs = System.nanoTime()
    var needKeyframeRequest = false
    synchronized(ingressLock) {
      if (ingressDropUntilKeyframe) {
        if (!header.isKeyframe) {
          droppedFramesTotal.incrementAndGet()
          return
        }
        ingressDropUntilKeyframe = false
        ingressWaitingSinceUptimeMs = 0L
      }
      if (ingressQueue.size >= MAX_INGRESS_FRAMES) {
        if (header.isKeyframe) {
          droppedFramesTotal.addAndGet(ingressQueue.size.toLong())
          ingressQueue.clear()
        } else {
          // Prefer trimming frames before a newer IDR already in the queue instead of requesting a new IDR!
          val newestKeyIdx = ingressQueue.indexOfLast { it.isKeyframe }
          if (newestKeyIdx > 0) {
            repeat(newestKeyIdx) { ingressQueue.removeFirst() }
            droppedFramesTotal.addAndGet(newestKeyIdx.toLong())
          } else {
            droppedFramesTotal.addAndGet(ingressQueue.size.toLong() + 1L)
            ingressQueue.clear()
            ingressDropUntilKeyframe = true
            ingressWaitingSinceUptimeMs = SystemClock.uptimeMillis()
            needKeyframeRequest = true
            return@synchronized
          }
        }
      }
      ingressQueue.addLast(
        IngressPacket(
          rawPacket = packet,
          epoch = epoch,
          arrivalNs = arrivalNs,
          isKeyframe = header.isKeyframe,
          ptsUs = header.ptsUs.coerceAtLeast(0L),
          payloadOffset = header.payloadOffset,
        ),
      )
    }
    if (needKeyframeRequest) {
      requestKeyframeThrottled(force = false)
      return
    }
    if (ingressDrainScheduled.compareAndSet(false, true)) {
      handler.post(drainIngressRunnable)
    }
  }

  private fun drainIngressLocked() {
    while (!released.get()) {
      val item = synchronized(ingressLock) {
        if (ingressQueue.isEmpty()) null else ingressQueue.removeFirst()
      } ?: break
      processPacketLocked(item)
    }
  }

  private fun processPacketLocked(item: IngressPacket) {
    if (released.get() || isBackgrounded || item.epoch < currentEpoch.get()) return
    val cfg = currentConfig
    if (cfg == null) {
      if (item.isKeyframe) requestKeyframeThrottled(force = false)
      return
    }
    val surf = surface
    if (surf == null || activeSurfaceRef.get() !== surf || !surf.isValid) return

    if (codec == null || configuredConfig != cfg) {
      if (consecutiveFailures >= MAX_CONSECUTIVE_FAILURES) return
      reconfigureLocked()
    }
    if (codec == null) return

    if (waitingForKeyframe) {
      if (!item.isKeyframe) return
      markWaitingForKeyframeLocked(false)
    }

    val payloadLen = item.rawPacket.size - item.payloadOffset
    if (payloadLen <= 4) return

    if (pendingFrames.size >= MAX_PENDING_FRAMES) {
      if (item.isKeyframe) {
        droppedFramesTotal.addAndGet(pendingFrames.size.toLong())
        pendingFrames.clear()
      } else {
        val newestKeyIdx = pendingFrames.indexOfLast { it.isKeyframe }
        if (newestKeyIdx > 0) {
          repeat(newestKeyIdx) { pendingFrames.removeFirst() }
          droppedFramesTotal.addAndGet(newestKeyIdx.toLong())
        } else {
          droppedFramesTotal.addAndGet(pendingFrames.size.toLong() + 1L)
          pendingFrames.clear()
          markWaitingForKeyframeLocked(true)
          requestKeyframeThrottled(force = false)
          return
        }
      }
    }

    pendingFrames.addLast(
      PendingFrame(
        rawPacket = item.rawPacket,
        payloadOffset = item.payloadOffset,
        payloadLen = payloadLen,
        ptsUs = item.ptsUs,
        isKeyframe = item.isKeyframe,
        epoch = item.epoch,
        arrivalNs = item.arrivalNs,
        prependCsd = if (item.isKeyframe) cfg.combinedAnnexB else null,
      ),
    )
    feedQueuedFramesLocked()
  }

  private fun feedQueuedFramesLocked() {
    val activeCodec = codec ?: return
    while (pendingFrames.isNotEmpty() && availableInputIndices.isNotEmpty()) {
      val frame = pendingFrames.removeFirst()
      val inIdx = availableInputIndices.removeFirst()
      try {
        val inputBuf = activeCodec.getInputBuffer(inIdx) ?: continue
        val written = AnnexBConverter.writeAvccAsAnnexB(
          data = frame.rawPacket,
          offset = frame.payloadOffset,
          length = frame.payloadLen,
          prependCsd = frame.prependCsd,
          dst = inputBuf,
        )
        if (written == -1) {
          val required = (frame.prependCsd?.size ?: 0) + frame.payloadLen
          activeCodec.queueInputBuffer(inIdx, 0, 0, frame.ptsUs, 0)
          reconfigureLocked(minInputSize = required + 65_536)
          return
        }
        if (written <= 0) {
          activeCodec.queueInputBuffer(inIdx, 0, 0, frame.ptsUs, 0)
          continue
        }
        val flags = if (frame.isKeyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
        if (inFlightByPts.size >= 40) {
          val oldestKey = inFlightByPts.keys.firstOrNull()
          if (oldestKey != null) inFlightByPts.remove(oldestKey)
        }
        val nowNs = System.nanoTime()
        inFlightByPts[frame.ptsUs] = InFlightMeta(
          epoch = frame.epoch,
          isKeyframe = frame.isKeyframe,
          enqueueNs = nowNs,
          arrivalNs = frame.arrivalNs,
        )
        activeCodec.queueInputBuffer(inIdx, 0, written, frame.ptsUs, flags)
        if (frame.isKeyframe && !confirmedRenderForCurrentCodec && !idrSubmitCheckScheduled) {
          idrSubmitCheckScheduled = true
          val submitGen = codecGen
          val submitEpoch = frame.epoch
          handler.postDelayed(
            {
              if (released.get() || codecGen != submitGen || currentEpoch.get() != submitEpoch || confirmedRenderForCurrentCodec) {
                return@postDelayed
              }
              val surfLive = surface != null && activeSurfaceRef.get() === surface && surface?.isValid == true
              if (surfLive && !isBackgrounded && releasedCountForCurrentEpoch == 0) {
                requestKeyframeThrottled(force = true)
              }
            },
            650L,
          )
        }
      } catch (_: Exception) {
        handleCodecFailureLocked("视频帧提交失败")
        return
      }
    }
  }

  private fun computePacedRenderTimestampNsLocked(ptsUs: Long, arrivalNs: Long, nowNs: Long): Long {
    // 1. Measure real inter-arrival jitter vs Mac hardware VSync PTS delta (RFC 3550 EWMA)
    if (lastArrivalNs > 0L) {
      val dtArriveMs = (arrivalNs - lastArrivalNs) / 1_000_000.0
      val dtPtsMs = (ptsUs - lastPtsUs) / 1_000.0
      if (dtPtsMs > 2.0 && dtPtsMs < 500.0 && dtArriveMs >= 0.0 && dtArriveMs < 500.0) {
        val transitDiffMs = abs(dtArriveMs - dtPtsMs)
        videoJitterMs += (transitDiffMs - videoJitterMs) / 16.0
        latestJitterMs = videoJitterMs
        val burstClump = dtArriveMs < 4.0 && dtPtsMs > 12.0
        if (videoJitterMs > 10.0 || burstClump) {
          val desired = min(MAX_CUSHION_MS, max(28.0, 18.0 + videoJitterMs * 1.3))
          if (desired > targetCushionMs) {
            targetCushionMs = desired
          }
          lastJitterSpikeNs = nowNs
        } else if (targetCushionMs > BASE_CUSHION_MS &&
          videoJitterMs < 5.5 &&
          (nowNs - lastJitterSpikeNs) >= 12_000_000_000L
        ) {
          targetCushionMs = max(BASE_CUSHION_MS, targetCushionMs - 0.35)
        }
        latestCushionMs = targetCushionMs
      }
    }
    lastArrivalNs = arrivalNs
    lastPtsUs = ptsUs

    // 2. Smooth VSync render clock PLL (spreads clumped Wi-Fi packets evenly across 16.67ms VSyncs)
    val cushionNs = (targetCushionMs * 1_000_000.0).toLong()
    if (!pacingAnchored) {
      anchorPtsUs = ptsUs
      anchorRenderNs = nowNs + cushionNs
      pacingAnchored = true
      return anchorRenderNs
    }

    val ptsDeltaNs = (ptsUs - anchorPtsUs) * 1_000L
    val scheduledNs = anchorRenderNs + ptsDeltaNs
    val leadMs = (scheduledNs - nowNs) / 1_000_000.0
    if (leadMs < -45.0 || leadMs > 220.0) {
      // Re-anchor cleanly after static desktop idle gap, pause, or display switch
      anchorPtsUs = ptsUs
      anchorRenderNs = nowNs + cushionNs
      return anchorRenderNs
    }

    val errMs = leadMs - targetCushionMs
    if (abs(errMs) >= 2.0) {
      val nudgeNs = ((-errMs * 0.045).coerceIn(-1.2, 1.2) * 1_000_000.0).toLong()
      anchorRenderNs += nudgeNs
    }
    return (anchorRenderNs + ptsDeltaNs).coerceIn(nowNs, nowNs + 120_000_000L)
  }

  private fun handleCodecFailureLocked(reason: String) {
    releaseCodecLocked()
    resetPacingLocked()
    awaitingFirstRenderSinceUptimeMs = SystemClock.uptimeMillis()
    markWaitingForKeyframeLocked(true)
    consecutiveFailures += 1
    if (consecutiveFailures >= MAX_CONSECUTIVE_FAILURES) {
      onFatalError(reason)
    } else {
      requestKeyframeThrottled(force = true)
    }
  }

  private fun reconfigureLocked(minInputSize: Int = 0) {
    releaseCodecLocked()
    val surf = surface ?: return
    if (activeSurfaceRef.get() !== surf || !surf.isValid) return
    val cfg = currentConfig ?: return
    if (cfg.width < 16 || cfg.height < 16) return
    if (consecutiveFailures >= MAX_CONSECUTIVE_FAILURES) return

    val myGen = ++codecGen
    val created = tryConfigureAsyncCodec(cfg, surf, myGen, lowLatency = true, minInputSize = minInputSize)
      ?: tryConfigureAsyncCodec(cfg, surf, myGen, lowLatency = false, minInputSize = minInputSize)

    if (created == null) {
      consecutiveFailures += 1
      if (consecutiveFailures >= MAX_CONSECUTIVE_FAILURES) {
        onFatalError("硬件解码器初始化失败（${cfg.mimeType} ${cfg.width}×${cfg.height}）")
      } else {
        val retryEpoch = currentEpoch.get()
        val retrySurfGen = surfaceGen.get()
        handler.postDelayed(
          {
            if (!released.get() && codec == null &&
              currentEpoch.get() == retryEpoch &&
              surfaceGen.get() == retrySurfGen &&
              consecutiveFailures < MAX_CONSECUTIVE_FAILURES
            ) {
              reconfigureLocked(minInputSize = minInputSize)
            }
          },
          250L,
        )
      }
      return
    }

    codec = created
    configuredConfig = cfg
    resetPacingLocked()
    markWaitingForKeyframeLocked(true)
    pendingFrames.clear()
    availableInputIndices.clear()
    inFlightByPts.clear()
    renderedPendingByPts.clear()
    confirmedRenderForCurrentCodec = false
    releasedCountForCurrentEpoch = 0
    idrSubmitCheckScheduled = false
    outputRenderConfirmScheduled = false
    lastOutputFormatMatches = true
    awaitingFirstRenderSinceUptimeMs = SystemClock.uptimeMillis()
    requestKeyframeThrottled(force = true)
  }

  private fun tryConfigureAsyncCodec(
    cfg: VideoCodecConfig,
    surf: Surface,
    myGen: Long,
    lowLatency: Boolean,
    minInputSize: Int,
  ): MediaCodec? {
    var mc: MediaCodec? = null
    return try {
      mc = MediaCodec.createDecoderByType(cfg.mimeType)
      val fmt = MediaFormat.createVideoFormat(cfg.mimeType, cfg.width, cfg.height)
      fmt.setByteBuffer("csd-0", java.nio.ByteBuffer.wrap(cfg.csd0))
      if (cfg.csd1 != null) {
        fmt.setByteBuffer("csd-1", java.nio.ByteBuffer.wrap(cfg.csd1))
      }
      val maxIn = maxOf(1024 * 1024, cfg.width * cfg.height, minInputSize)
      fmt.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxIn)
      if (lowLatency) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
          fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }
        fmt.setInteger(MediaFormat.KEY_PRIORITY, 0)
        fmt.setInteger(MediaFormat.KEY_OPERATING_RATE, 120)
        // Qualcomm Snapdragon hardware low-latency decode hint (only on Qualcomm SoCs so other SoCs keep KEY_LOW_LATENCY)
        val isQualcomm = Build.HARDWARE.contains("qcom", ignoreCase = true) ||
          (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && Build.SOC_MANUFACTURER.contains("Qualcomm", ignoreCase = true))
        if (isQualcomm) {
          fmt.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
        }
      }

      mc.setCallback(
        object : MediaCodec.Callback() {
          override fun onInputBufferAvailable(codecRef: MediaCodec, index: Int) {
            if (released.get() || codecGen != myGen || codecRef !== codec) return
            availableInputIndices.addLast(index)
            feedQueuedFramesLocked()
          }

          override fun onOutputBufferAvailable(codecRef: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            if (released.get() || codecGen != myGen || codecRef !== codec) return
            val ptsUs = info.presentationTimeUs
            val meta = inFlightByPts.remove(ptsUs)
            val surfLive = surface != null && activeSurfaceRef.get() === surface && surface?.isValid == true
            val shouldRender = info.size > 0 && surfLive && !isBackgrounded
            val nowNs = System.nanoTime()

            if (meta != null && info.size > 0) {
              val decMs = ((nowNs - meta.enqueueNs) / 1_000_000.0).coerceIn(0.0, 200.0)
              smoothDecodeMs = if (smoothDecodeMs == 0.0) decMs else (smoothDecodeMs * 0.85 + decMs * 0.15)
              latestDecodeMs = smoothDecodeMs
            }

            var scheduledRenderTsNs = nowNs
            val releasedOk = runCatching {
              if (shouldRender) {
                val arrivalNs = meta?.arrivalNs ?: nowNs
                scheduledRenderTsNs = computePacedRenderTimestampNsLocked(ptsUs, arrivalNs, nowNs)
                codecRef.releaseOutputBuffer(index, scheduledRenderTsNs)
              } else {
                codecRef.releaseOutputBuffer(index, false)
              }
              true
            }.getOrDefault(false)

            if (releasedOk && info.size > 0) {
              consecutiveFailures = 0
              if (shouldRender && meta != null && meta.epoch == currentEpoch.get()) {
                val ep = meta.epoch
                if (renderedPendingByPts.size >= 32) {
                  val oldestPts = renderedPendingByPts.keys.firstOrNull()
                  if (oldestPts != null) renderedPendingByPts.remove(oldestPts)
                }
                renderedPendingByPts[ptsUs] = RenderedPendingMeta(ep, SystemClock.uptimeMillis())
                releasedCountForCurrentEpoch += 1
                if (!hasSeenFrameRenderedCallback && releasedCountForCurrentEpoch > 3) {
                  renderedFramesInWindow.incrementAndGet()
                }
                if (!confirmedRenderForCurrentCodec && !outputRenderConfirmScheduled) {
                  outputRenderConfirmScheduled = true
                  val leadMs = ((scheduledRenderTsNs - nowNs) / 1_000_000L).coerceIn(0L, 150L)
                  scheduleOutputRenderConfirmationCheckLocked(myGen = myGen, epoch = ep, delayMs = leadMs + 300L, attempt = 1)
                }
              }
            }
          }

          override fun onError(codecRef: MediaCodec, e: MediaCodec.CodecException) {
            if (released.get() || codecGen != myGen || codecRef !== codec) return
            handleCodecFailureLocked("视频解码器错误：${e.diagnosticInfo}")
          }

          override fun onOutputFormatChanged(codecRef: MediaCodec, format: MediaFormat) {
            if (released.get() || codecGen != myGen || codecRef !== codec) return
            val cfgNow = configuredConfig ?: return
            val outW = runCatching {
              if (format.containsKey("crop-right") && format.containsKey("crop-left")) {
                format.getInteger("crop-right") - format.getInteger("crop-left") + 1
              } else if (format.containsKey(MediaFormat.KEY_WIDTH)) {
                format.getInteger(MediaFormat.KEY_WIDTH)
              } else {
                cfgNow.width
              }
            }.getOrDefault(cfgNow.width)
            val outH = runCatching {
              if (format.containsKey("crop-bottom") && format.containsKey("crop-top")) {
                format.getInteger("crop-bottom") - format.getInteger("crop-top") + 1
              } else if (format.containsKey(MediaFormat.KEY_HEIGHT)) {
                format.getInteger(MediaFormat.KEY_HEIGHT)
              } else {
                cfgNow.height
              }
            }.getOrDefault(cfgNow.height)
            lastOutputFormatMatches = abs(outW - cfgNow.width) <= 32 && abs(outH - cfgNow.height) <= 32
          }
        },
        handler,
      )

      mc.setOnFrameRenderedListener(
        { codecRef, presentationTimeUs, _ ->
          if (released.get() || codecGen != myGen || codecRef !== codec) return@setOnFrameRenderedListener
          hasSeenFrameRenderedCallback = true
          val pending = renderedPendingByPts.remove(presentationTimeUs)
          if (pending != null) {
            val iter = renderedPendingByPts.entries.iterator()
            while (iter.hasNext()) {
              if (iter.next().value.scheduledReleaseUptimeMs < pending.scheduledReleaseUptimeMs) {
                iter.remove()
              }
            }
          }
          val surfLive = surface != null && activeSurfaceRef.get() === surface && surface?.isValid == true
          if (!surfLive || isBackgrounded) return@setOnFrameRenderedListener
          renderedFramesInWindow.incrementAndGet()
          if (pending != null && pending.epoch == currentEpoch.get() && lastOutputFormatMatches) {
            confirmedRenderForCurrentCodec = true
            awaitingFirstRenderSinceUptimeMs = 0L
            onFrameRendered(pending.epoch)
          }
        },
        handler,
      )

      mc.configure(fmt, surf, null, 0)
      mc.start()
      mc
    } catch (_: Exception) {
      runCatching { mc?.release() }
      null
    }
  }

  private fun scheduleOutputRenderConfirmationCheckLocked(myGen: Long, epoch: Long, delayMs: Long, attempt: Int) {
    handler.postDelayed(
      {
        if (released.get() || codecGen != myGen || currentEpoch.get() != epoch || confirmedRenderForCurrentCodec) {
          return@postDelayed
        }
        val surfLive = surface != null && activeSurfaceRef.get() === surface && surface?.isValid == true
        if (!surfLive || isBackgrounded) return@postDelayed
        if (attempt == 1) {
          // Single bounded post-output retry for SurfaceFlinger drops or missing listener callbacks
          requestKeyframeThrottled(force = true)
          scheduleOutputRenderConfirmationCheckLocked(myGen = myGen, epoch = epoch, delayMs = 450L, attempt = 2)
        } else if (!hasSeenFrameRenderedCallback && releasedCountForCurrentEpoch >= 1 && lastOutputFormatMatches) {
          // Graceful fallback for non-CTS vendor codecs that never emit OnFrameRenderedListener for this codecGen
          confirmedRenderForCurrentCodec = true
          awaitingFirstRenderSinceUptimeMs = 0L
          onFrameRendered(epoch)
        } else {
          // Final keyframe kick for this bounded check; prolonged stalls are handled by the 2s watchdog.
          requestKeyframeThrottled(force = true)
        }
      },
      delayMs,
    )
  }

  private fun releaseCodecLocked() {
    codecGen += 1
    pendingFrames.clear()
    availableInputIndices.clear()
    inFlightByPts.clear()
    renderedPendingByPts.clear()
    confirmedRenderForCurrentCodec = false
    hasSeenFrameRenderedCallback = false
    releasedCountForCurrentEpoch = 0
    idrSubmitCheckScheduled = false
    outputRenderConfirmScheduled = false
    lastOutputFormatMatches = true
    val old = codec
    codec = null
    configuredConfig = null
    if (old != null) {
      onRenderInvalidated()
      runCatching { old.stop() }
      runCatching { old.release() }
    }
  }

  fun clearConfig() {
    if (released.get()) return
    currentEpoch.incrementAndGet()
    synchronized(ingressLock) {
      ingressQueue.clear()
      ingressDropUntilKeyframe = false
    }
    handler.post {
      currentConfig = null
      resetPacingLocked()
      markWaitingForKeyframeLocked(true)
      consecutiveFailures = 0
      releaseCodecLocked()
    }
  }

  fun shutdown() {
    if (!released.compareAndSet(false, true)) return
    activeSurfaceRef.set(null)
    surfaceGen.incrementAndGet()
    synchronized(ingressLock) {
      ingressQueue.clear()
    }
    val latch = CountDownLatch(1)
    handler.postAtFrontOfQueue {
      try {
        surface = null
        currentConfig = null
        releaseCodecLocked()
      } finally {
        latch.countDown()
      }
    }
    runCatching { latch.await(1_500L, TimeUnit.MILLISECONDS) }
    thread.quitSafely()
  }

  companion object {
    private const val MAX_INGRESS_FRAMES = 24
    private const val MAX_PENDING_FRAMES = 20
    private const val MAX_CONSECUTIVE_FAILURES = 3
    private const val BASE_CUSHION_MS = 16.0
    private const val MAX_CUSHION_MS = 58.0
  }
}
