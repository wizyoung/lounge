package com.lounge.remote.stream

import android.os.SystemClock
import android.view.Surface
import com.lounge.remote.data.EndpointUrlBuilder
import com.lounge.remote.data.LoungeJson
import com.lounge.remote.data.StreamDisplayInfo
import com.lounge.remote.data.StreamQuality
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlin.math.roundToInt

sealed class ScreenStreamStatus {
  data object Idle : ScreenStreamStatus()
  data object Connecting : ScreenStreamStatus()
  data object Streaming : ScreenStreamStatus()
  data object Reconnecting : ScreenStreamStatus()
  data class PermissionDenied(val message: String) : ScreenStreamStatus()
  data class ScreenLocked(val message: String) : ScreenStreamStatus()
  data class Error(val message: String) : ScreenStreamStatus()
}

data class StreamLiveStats(
  val fps: Int = 0,
  val renderedFps: Int = 0,
  val mbps: Double = 0.0,
  val decodeMs: Double = 0.0,
  val jitterMs: Double = 0.0,
  val cushionMs: Double = 16.0,
  val droppedFrames: Long = 0L,
)

data class StreamCursorState(
  val shape: String = "default",
  val serverCursorHidden: Boolean = false,
)

data class DisplayFrameRect(
  val x: Double = 0.0,
  val y: Double = 0.0,
  val width: Double = 1920.0,
  val height: Double = 1080.0,
)

data class VideoDimensions(
  val width: Int = 1920,
  val height: Int = 1080,
) {
  val aspectRatio: Float
    get() = if (width > 10 && height > 10) width.toFloat() / height.toFloat() else 16f / 9f
}

/**
 * Full-featured Lounge `/ws/screen` + dedicated `/ws/audio` client backed by
 * asynchronous hardware `MediaCodec` video decoding and low-latency `AudioTrack` AAC-LC playback.
 */
class ScreenStreamClient(
  private val okHttp: OkHttpClient,
) {
  private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

  private val _status = MutableStateFlow<ScreenStreamStatus>(ScreenStreamStatus.Idle)
  val status: StateFlow<ScreenStreamStatus> = _status.asStateFlow()

  /** True strictly after `ready` AND the first hardware frame for the current display epoch has rendered. */
  private val _inputReady = MutableStateFlow(false)
  val inputReady: StateFlow<Boolean> = _inputReady.asStateFlow()

  private val _visualEpoch = MutableStateFlow(0L)
  val visualEpoch: StateFlow<Long> = _visualEpoch.asStateFlow()

  private val _stats = MutableStateFlow(StreamLiveStats())
  val stats: StateFlow<StreamLiveStats> = _stats.asStateFlow()

  private val _cursorState = MutableStateFlow(StreamCursorState())
  val cursorState: StateFlow<StreamCursorState> = _cursorState.asStateFlow()

  private val _quality = MutableStateFlow(StreamQuality.HD)
  val quality: StateFlow<StreamQuality> = _quality.asStateFlow()

  private val _videoSize = MutableStateFlow(VideoDimensions())
  val videoSize: StateFlow<VideoDimensions> = _videoSize.asStateFlow()

  private val _displayFrame = MutableStateFlow(DisplayFrameRect())
  val displayFrame: StateFlow<DisplayFrameRect> = _displayFrame.asStateFlow()

  private val _activeDisplayId = MutableStateFlow(0)
  val activeDisplayId: StateFlow<Int> = _activeDisplayId.asStateFlow()

  private val _displays = MutableStateFlow<List<StreamDisplayInfo>>(emptyList())
  val displays: StateFlow<List<StreamDisplayInfo>> = _displays.asStateFlow()

  private val _codecLabel = MutableStateFlow("H.265")
  val codecLabel: StateFlow<String> = _codecLabel.asStateFlow()

  private val _audioEnabled = MutableStateFlow(false)
  val audioEnabled: StateFlow<Boolean> = _audioEnabled.asStateFlow()

  private val _privacyEnabled = MutableStateFlow(false)
  val privacyEnabled: StateFlow<Boolean> = _privacyEnabled.asStateFlow()

  private val _virtualDisplayActive = MutableStateFlow(false)
  val virtualDisplayActive: StateFlow<Boolean> = _virtualDisplayActive.asStateFlow()

  private val _virtualDisplayId = MutableStateFlow(0)
  val virtualDisplayId: StateFlow<Int> = _virtualDisplayId.asStateFlow()

  private val _virtualDisplayRequested = MutableStateFlow(false)
  val virtualDisplayRequested: StateFlow<Boolean> = _virtualDisplayRequested.asStateFlow()

  private val _virtualDisplayNotice = MutableStateFlow<String?>(null)
  val virtualDisplayNotice: StateFlow<String?> = _virtualDisplayNotice.asStateFlow()

  private val framesInWindow = AtomicInteger(0)
  private val bytesInWindow = AtomicLong(0)
  private val ackFramesSinceSend = AtomicInteger(0)
  private val lastAckUptimeMs = AtomicLong(0)
  private val lastWatchdogKickMs = AtomicLong(0)
  private val readyGateLock = Any()
  private var lastRenderedEpoch: Long = -1L
  private var expectedConfigSeq: Long = 0L
  private var isAppBackgrounded: Boolean = false

  @Volatile private var activeWs: WebSocket? = null
  @Volatile private var activeAudioWs: WebSocket? = null
  @Volatile private var isRunning = false
  @Volatile private var serverReadyForEpoch = false
  private var lastReadySignature = ""
  private var awaitingConfigForEpoch = false
  private var expectedCodecMime = "video/hevc"
  private var expectedVideoWidth = 0
  private var expectedVideoHeight = 0
  private var minClockOffsetUs = Long.MAX_VALUE
  private var clockOffsetSamples = 0
  private var transitionSentUptimeUs = 0L
  private var minRequiredPtsUs = 0L
  private var minPtsEnforceUntilUptimeMs = 0L

  val isActiveSession: Boolean
    get() = isRunning

  private var audioRetryCount = 0
  private var hasAutoDowngradedQuality = false

  private val audioPlayer = AacAudioPlayer(
    onPlaybackFailed = { reason ->
      scope.launch {
        if (!isRunning || !_audioEnabled.value) return@launch
        if (audioRetryCount < 1) {
          audioRetryCount += 1
          delay(250)
          if (isRunning && _audioEnabled.value) {
            restartAudioPlayer()
          }
        } else {
          // Permanently failed: disable phone audio & unmute Mac so Mac is never stuck muted!
          _audioEnabled.value = false
          disconnectAudioLane()
          if (audioOnlyMode) {
            _status.value = ScreenStreamStatus.Error("手机音频播放失败：$reason")
            disconnectSockets()
          } else {
            _virtualDisplayNotice.value = "手机音频异常，已自动切回 Mac 扬声器"
            sendConfig()
          }
        }
      }
    },
  )

  private val videoDecoder: HardwareVideoDecoder = HardwareVideoDecoder(
    onRequestKeyframe = { scope.launch { requestKeyframe() } },
    onFrameRendered = { renderedEpoch ->
      val readyNow = synchronized(readyGateLock) {
        if (renderedEpoch != videoDecoder.activeEpoch) return@synchronized false
        lastRenderedEpoch = renderedEpoch
        isRunning && !isAppBackgrounded && !audioOnlyMode && serverReadyForEpoch
      }
      if (readyNow && (!_inputReady.value || _status.value != ScreenStreamStatus.Streaming)) {
        scope.launch {
          synchronized(readyGateLock) {
            if (isRunning && !isAppBackgrounded && !audioOnlyMode && serverReadyForEpoch && lastRenderedEpoch == videoDecoder.activeEpoch) {
              _status.value = ScreenStreamStatus.Streaming
              _inputReady.value = true
            }
          }
        }
      }
    },
    onRenderInvalidated = {
      synchronized(readyGateLock) {
        lastRenderedEpoch = -1L
        _inputReady.value = false
      }
    },
    onFatalError = { errMsg ->
      scope.launch {
        if (!isRunning || audioOnlyMode) return@launch
        if (!hasAutoDowngradedQuality && _quality.value != StreamQuality.HD && _quality.value != StreamQuality.SMOOTH) {
          hasAutoDowngradedQuality = true
          _virtualDisplayNotice.value = "当前分辨率硬解受限，已自动切换至 1080p 高清"
          switchQuality(StreamQuality.HD)
        } else {
          synchronized(readyGateLock) {
            serverReadyForEpoch = false
            lastRenderedEpoch = -1L
            _inputReady.value = false
          }
          _status.value = ScreenStreamStatus.Error(errMsg)
          disconnectSockets()
        }
      }
    },
  )

  private var host = ""
  private var port = 47831
  private var token = ""
  private var audioOnlyMode = false
  private var hideCursorRequested = false
  private var virtualWidth = 900
  private var virtualHeight = 1080
  private var pendingVirtualSizeReconcile = false
  private var streamSessionId = ""
  private var reconnectAttempt = 0
  private var reconnectJob: Job? = null
  private var audioReconnectJob: Job? = null
  private var pingJob: Job? = null
  private var statsJob: Job? = null

  private fun restartAudioPlayer() {
    audioPlayer.stop()
    audioPlayer.start()
  }

  fun attachSurface(surface: Surface) {
    videoDecoder.attachSurface(surface)
  }

  fun detachSurfaceSynchronously(surface: Surface) {
    synchronized(readyGateLock) {
      lastRenderedEpoch = -1L
      _inputReady.value = false
      _visualEpoch.value = videoDecoder.advanceEpoch(requestFreshKeyframe = false)
    }
    videoDecoder.detachSurfaceSynchronously(surface)
  }

  fun start(
    host: String,
    port: Int,
    token: String,
    displayId: Int = 0,
    quality: StreamQuality = StreamQuality.HD,
    audio: Boolean = false,
    audioOnly: Boolean = false,
    hideCursor: Boolean = false,
    virtualDisplay: Boolean = false,
    virtualLogicalWidth: Int = 960,
    virtualLogicalHeight: Int = 1080,
  ) {
    stop()
    this.host = host.trim()
    this.port = if (port in 1..65535) port else 47831
    this.token = token.trim()
    this.audioOnlyMode = audioOnly
    this.hideCursorRequested = !audioOnly && hideCursor
    this.virtualWidth = virtualLogicalWidth.coerceIn(320, 2560)
    this.virtualHeight = virtualLogicalHeight.coerceIn(320, 2560)
    this.pendingVirtualSizeReconcile = false
    this.reconnectAttempt = 0
    this.audioRetryCount = 0
    this.hasAutoDowngradedQuality = false
    synchronized(readyGateLock) {
      isAppBackgrounded = false
      serverReadyForEpoch = false
      lastReadySignature = ""
      lastRenderedEpoch = -1L
      expectedConfigSeq = 0L
      _inputReady.value = false
    }
    videoDecoder.setBackgrounded(false)

    _activeDisplayId.value = displayId
    _quality.value = quality
    _audioEnabled.value = audioOnly || audio
    _virtualDisplayRequested.value = !audioOnly && virtualDisplay
    _virtualDisplayActive.value = false
    _virtualDisplayId.value = 0
    _virtualDisplayNotice.value = null
    videoDecoder.setTargetFps(quality.fps)
    if (!audioOnly && virtualDisplay) {
      _videoSize.value = VideoDimensions(this.virtualWidth * 2, this.virtualHeight * 2)
    }

    isRunning = true
    if (_audioEnabled.value) {
      audioPlayer.start()
    }
    startStatsLoop()
    connect()
  }

  fun stop() {
    isRunning = false
    synchronized(readyGateLock) {
      isAppBackgrounded = false
      serverReadyForEpoch = false
      lastReadySignature = ""
      lastRenderedEpoch = -1L
      expectedConfigSeq = 0L
      _inputReady.value = false
    }
    reconnectJob?.cancel()
    reconnectJob = null
    audioReconnectJob?.cancel()
    audioReconnectJob = null
    pingJob?.cancel()
    pingJob = null
    statsJob?.cancel()
    statsJob = null

    disconnectSockets()
    audioPlayer.stop()
    videoDecoder.clearConfig()
    videoDecoder.setBackgrounded(false)

    _audioEnabled.value = false
    audioOnlyMode = false
    _privacyEnabled.value = false
    hideCursorRequested = false
    _virtualDisplayActive.value = false
    _virtualDisplayId.value = 0
    _virtualDisplayRequested.value = false
    _virtualDisplayNotice.value = null
    pendingVirtualSizeReconcile = false
    _cursorState.value = StreamCursorState()
    _status.value = ScreenStreamStatus.Idle
    _stats.value = StreamLiveStats()
  }

  fun onBackground() {
    if (!isRunning) return
    synchronized(readyGateLock) {
      isAppBackgrounded = true
      lastRenderedEpoch = -1L
      _inputReady.value = false
      _visualEpoch.value = videoDecoder.advanceEpoch(requestFreshKeyframe = false)
    }
    videoDecoder.setBackgrounded(true)
  }

  fun onForeground() {
    val shouldRequestKeyframe = synchronized(readyGateLock) {
      isAppBackgrounded = false
      isRunning && serverReadyForEpoch && !audioOnlyMode
    }
    videoDecoder.setBackgrounded(false)
    if (!isRunning) return
    when (_status.value) {
      is ScreenStreamStatus.Streaming -> requestKeyframe()
      is ScreenStreamStatus.Reconnecting, is ScreenStreamStatus.Error -> reconnectNow()
      else -> if (shouldRequestKeyframe) requestKeyframe()
    }
  }

  fun switchQuality(next: StreamQuality) {
    if (next == _quality.value) return
    _quality.value = next
    if (isRunning && activeWs != null && (_status.value == ScreenStreamStatus.Streaming || serverReadyForEpoch)) {
      sendConfig(transitionVisual = true)
    } else if (isRunning) {
      reconnectNow()
    }
  }

  fun switchDisplay(displayId: Int) {
    if (displayId == _activeDisplayId.value && !_virtualDisplayRequested.value && !_virtualDisplayActive.value) return
    _activeDisplayId.value = displayId
    _virtualDisplayRequested.value = false
    _virtualDisplayActive.value = false
    _virtualDisplayId.value = 0
    pendingVirtualSizeReconcile = false
    if (isRunning) {
      // Rebuild screen WS on display switch so server allocates a fresh empty videoCh —
      // eliminating any chance of a same-resolution stale IDR from the previous display unlocking input!
      reconnectNow()
    }
  }

  fun setVirtualDisplay(enabled: Boolean, logicalWidth: Int, logicalHeight: Int) {
    if (audioOnlyMode) return
    if (logicalWidth >= 200 && logicalHeight >= 200) {
      virtualWidth = logicalWidth.coerceIn(320, 2560)
      virtualHeight = logicalHeight.coerceIn(320, 2560)
    }
    _virtualDisplayRequested.value = enabled
    _virtualDisplayNotice.value = null
    if (isRunning) {
      reconnectNow()
    }
  }

  fun updateVirtualDisplaySize(logicalWidth: Int, logicalHeight: Int) {
    if (!_virtualDisplayRequested.value || audioOnlyMode) return
    val newW = logicalWidth.coerceIn(320, 2560)
    val newH = logicalHeight.coerceIn(320, 2560)
    if (abs(newW - virtualWidth) < 16 && abs(newH - virtualHeight) < 16) return
    virtualWidth = newW
    virtualHeight = newH
    if (isRunning && activeWs != null && _status.value == ScreenStreamStatus.Streaming) {
      pendingVirtualSizeReconcile = false
      sendConfig(transitionVisual = true)
    } else if (isRunning) {
      pendingVirtualSizeReconcile = true
    }
  }

  private fun resetGateForNewConnection() {
    synchronized(readyGateLock) {
      serverReadyForEpoch = false
      awaitingConfigForEpoch = true
      expectedVideoWidth = 0
      expectedVideoHeight = 0
      minClockOffsetUs = Long.MAX_VALUE
      clockOffsetSamples = 0
      transitionSentUptimeUs = 0L
      minRequiredPtsUs = 0L
      minPtsEnforceUntilUptimeMs = 0L
      lastReadySignature = ""
      lastRenderedEpoch = -1L
      expectedConfigSeq = 0L
      _inputReady.value = false
      videoDecoder.clearConfig()
      _visualEpoch.value = videoDecoder.advanceEpoch(requestFreshKeyframe = false, clearConfig = true)
    }
  }

  fun setAudioEnabled(enabled: Boolean) {
    if (enabled == _audioEnabled.value) return
    _audioEnabled.value = enabled
    audioRetryCount = 0
    if (enabled) {
      audioPlayer.start()
      if (!audioOnlyMode && _status.value == ScreenStreamStatus.Streaming) {
        connectAudioLane()
      }
    } else {
      disconnectAudioLane()
      audioPlayer.stop()
    }
    if (_status.value == ScreenStreamStatus.Streaming) {
      // Lightweight audio-only command matches iOS (never resets video encoder or flashes black!)
      sendControl(
        buildJsonObject {
          put("cmd", "audio")
          put("enabled", enabled)
          put("muteMac", enabled)
        },
      )
    } else if (isRunning) {
      reconnectNow()
    }
  }

  fun setPrivacyEnabled(enabled: Boolean) {
    if (audioOnlyMode || enabled == _privacyEnabled.value) return
    _privacyEnabled.value = enabled
    if (_status.value == ScreenStreamStatus.Streaming) {
      sendControl(
        buildJsonObject {
          put("cmd", "privacy")
          put("enabled", enabled)
        },
      )
    }
  }

  fun setHideCursorEnabled(enabled: Boolean) {
    if (audioOnlyMode || enabled == hideCursorRequested) return
    hideCursorRequested = enabled
    if (_status.value == ScreenStreamStatus.Streaming) {
      sendControl(
        buildJsonObject {
          put("cmd", "cursor")
          put("hide", enabled)
        },
      )
    }
  }

  fun requestKeyframe() {
    sendControl(buildJsonObject { put("cmd", "keyframe") })
  }

  fun reconnectNow() {
    if (!isRunning) return
    reconnectJob?.cancel()
    reconnectJob = null
    reconnectAttempt = 0
    hasAutoDowngradedQuality = false
    disconnectSockets()
    connect()
  }

  fun clearVirtualNotice() {
    _virtualDisplayNotice.value = null
  }

  // MARK: - Internal WebSocket Management

  private fun sendConfig(transitionVisual: Boolean = false) {
    val ws = activeWs ?: return
    pendingVirtualSizeReconcile = false
    synchronized(readyGateLock) {
      expectedConfigSeq += 1L
      if (transitionVisual) {
        serverReadyForEpoch = false
        awaitingConfigForEpoch = true
        lastReadySignature = ""
        lastRenderedEpoch = -1L
        transitionSentUptimeUs = SystemClock.uptimeMillis() * 1000L
        _inputReady.value = false
        _visualEpoch.value = videoDecoder.advanceEpoch(requestFreshKeyframe = false, clearConfig = true)
      }
    }
    val q = _quality.value
    val payload = buildJsonObject {
      put("cmd", "config")
      put("displayId", _activeDisplayId.value)
      put("maxWidth", q.maxWidth)
      put("fps", q.fps)
      put("bitrate", q.bitrate)
      put("audio", _audioEnabled.value)
      put("muteMac", _audioEnabled.value)
      put("privacy", _privacyEnabled.value)
      put("hideCursor", hideCursorRequested && !audioOnlyMode)
      put("virtual", _virtualDisplayRequested.value)
      if (_virtualDisplayRequested.value) {
        put("virtualWidth", virtualWidth)
        put("virtualHeight", virtualHeight)
        put("virtualScale", 2)
      }
    }
    ws.send(payload.toString())
  }

  private fun sendControl(obj: JsonObject) {
    activeWs?.send(obj.toString())
  }

  private fun disconnectAudioLane() {
    audioReconnectJob?.cancel()
    audioReconnectJob = null
    val old = activeAudioWs
    activeAudioWs = null
    runCatching { old?.close(1000, "audio stop") }
  }

  private fun disconnectSockets() {
    pingJob?.cancel()
    pingJob = null
    disconnectAudioLane()
    _cursorState.value = StreamCursorState()
    val old = synchronized(readyGateLock) {
      val prev = activeWs
      activeWs = null
      serverReadyForEpoch = false
      awaitingConfigForEpoch = true
      lastRenderedEpoch = -1L
      _inputReady.value = false
      prev
    }
    if (old != null) {
      runCatching { old.send("""{"cmd":"stop"}""") }
      runCatching { old.close(1000, "stream stop") }
    }
  }

  private fun connect() {
    if (!isRunning || host.isBlank() || token.isBlank()) {
      _status.value = ScreenStreamStatus.Error("请先连接 Mac 端")
      return
    }
    _status.value = if (reconnectAttempt == 0) ScreenStreamStatus.Connecting else ScreenStreamStatus.Reconnecting
    pendingVirtualSizeReconcile = false
    resetGateForNewConnection()

    val sid = UUID.randomUUID().toString()
    streamSessionId = sid
    val q = _quality.value

    val params = mutableListOf(
      "token" to token,
      "sid" to sid,
      "display" to _activeDisplayId.value.toString(),
      "maxWidth" to q.maxWidth.toString(),
      "fps" to q.fps.toString(),
      "bitrate" to q.bitrate.toString(),
    )
    if (_audioEnabled.value) {
      params.add("audio" to "1")
      params.add("muteMac" to "1")
    }
    if (audioOnlyMode) {
      params.add("audioOnly" to "1")
    } else {
      if (_privacyEnabled.value) params.add("privacy" to "1")
      if (hideCursorRequested) params.add("hideCursor" to "1")
      if (_virtualDisplayRequested.value) {
        params.add("virtual" to "1")
        params.add("vw" to virtualWidth.toString())
        params.add("vh" to virtualHeight.toString())
        params.add("vs" to "2")
      }
    }

    val url = EndpointUrlBuilder.buildWsUrl(
      host = host,
      port = port,
      pathSegments = listOf("ws", "screen"),
      queryParams = params,
    )
    if (url == null) {
      _status.value = ScreenStreamStatus.Error("无效串流主机地址：$host")
      return
    }

    val req = Request.Builder().url(url).build()
    lateinit var createdWs: WebSocket
    createdWs = okHttp.newWebSocket(
      req,
      object : WebSocketListener() {
        override fun onOpen(webSocket: WebSocket, response: Response) {
          if (webSocket !== activeWs || !isRunning) return
          scope.launch {
            if (webSocket !== activeWs || !isRunning) return@launch
            if (_audioEnabled.value && !audioOnlyMode) {
              connectAudioLane()
            }
            startPingLoop(webSocket)
          }
        }

        override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
          if (webSocket !== activeWs || !isRunning) return
          handleBinaryPacket(bytes.toByteArray(), webSocket)
        }

        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
          scope.launch {
            if (webSocket !== activeWs || !isRunning) return@launch
            handleDisconnect(t.localizedMessage ?: "连接断开")
          }
        }

        override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
          scope.launch {
            if (webSocket !== activeWs || !isRunning) return@launch
            handleDisconnect(reason.ifBlank { "流已关闭" })
          }
        }
      },
    )
    synchronized(readyGateLock) {
      activeWs = createdWs
    }
  }

  private fun connectAudioLane() {
    disconnectAudioLane()
    if (!isRunning || !_audioEnabled.value || audioOnlyMode || streamSessionId.isBlank()) return
    val url = EndpointUrlBuilder.buildWsUrl(
      host = host,
      port = port,
      pathSegments = listOf("ws", "audio"),
      queryParams = listOf("token" to token, "sid" to streamSessionId),
    ) ?: return
    val req = Request.Builder().url(url).build()
    lateinit var createdAudioWs: WebSocket
    createdAudioWs = okHttp.newWebSocket(
      req,
      object : WebSocketListener() {
        override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
          if (webSocket !== activeAudioWs || !isRunning) return
          val arr = bytes.toByteArray()
          if (arr.isNotEmpty() && arr[0] == 0x05.toByte()) {
            if (arr.size > 9) {
              bytesInWindow.addAndGet(arr.size.toLong())
              audioPlayer.enqueueAac(arr.copyOfRange(9, arr.size))
            } else if (arr.size == 9) {
              audioPlayer.enterSilence()
            }
          }
        }

        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
          scope.launch {
            if (webSocket !== activeAudioWs || !isRunning || !_audioEnabled.value || audioOnlyMode) return@launch
            disconnectAudioLane()
            audioReconnectJob = scope.launch {
              delay(1500)
              if (isRunning && _audioEnabled.value && !audioOnlyMode && _status.value == ScreenStreamStatus.Streaming) {
                connectAudioLane()
              }
            }
          }
        }
      },
    )
    activeAudioWs = createdAudioWs
  }

  private fun startPingLoop(ws: WebSocket) {
    pingJob?.cancel()
    pingJob = scope.launch {
      while (isActive && isRunning && ws === activeWs) {
        delay(15_000)
        if (isRunning && ws === activeWs) {
          ws.send("""{"cmd":"ping"}""")
        }
      }
    }
  }

  private fun startStatsLoop() {
    statsJob?.cancel()
    statsJob = scope.launch {
      while (isActive && isRunning) {
        delay(1_000)
        val rxFps = framesInWindow.getAndSet(0)
        val bytes = bytesInWindow.getAndSet(0)
        val mbps = ((bytes * 8.0) / 1_000_000.0 * 20.0).roundToInt() / 20.0
        val dec = videoDecoder.consumeTelemetryWindow()
        _stats.value = StreamLiveStats(
          fps = if (dec.renderedFps > 0) dec.renderedFps else rxFps,
          renderedFps = dec.renderedFps,
          mbps = mbps,
          decodeMs = dec.decodeMs,
          jitterMs = dec.jitterMs,
          cushionMs = dec.cushionMs,
          droppedFrames = dec.droppedFrames,
        )
        // Keyframe watchdog (matches iOS): if stuck waiting > 2s while foreground & streaming, kick keyframe!
        val shouldKick = synchronized(readyGateLock) {
          isRunning && !isAppBackgrounded && !audioOnlyMode && serverReadyForEpoch
        }
        if (shouldKick && dec.waitingForKeyframeMs >= 2_000L) {
          val nowMs = SystemClock.uptimeMillis()
          if (nowMs - lastWatchdogKickMs.get() >= 3_000L) {
            lastWatchdogKickMs.set(nowMs)
            requestKeyframe()
          }
        }
      }
    }
  }

  private fun handleDisconnect(detail: String) {
    when (_status.value) {
      is ScreenStreamStatus.PermissionDenied, is ScreenStreamStatus.ScreenLocked -> return
      else -> Unit
    }
    synchronized(readyGateLock) {
      serverReadyForEpoch = false
      lastReadySignature = ""
      lastRenderedEpoch = -1L
      _inputReady.value = false
    }
    disconnectSockets()
    reconnectAttempt += 1
    _status.value = ScreenStreamStatus.Reconnecting
    val delayMs = (900L + (reconnectAttempt - 1) * 800L).coerceAtMost(4000L)
    reconnectJob?.cancel()
    reconnectJob = scope.launch {
      delay(delayMs)
      if (isRunning) connect()
    }
  }

  // MARK: - Binary Packet Handling (runs on OkHttp WebSocket reader thread!)

  private fun handleBinaryPacket(data: ByteArray, ws: WebSocket) {
    if (data.isEmpty()) return
    val pktType = data[0].toInt() and 0xFF
    if (pktType == 0x01) {
      val jsonStr = String(data, 1, data.size - 1, Charsets.UTF_8)
      handleControlJson(jsonStr, ws)
      return
    }
    if (pktType == 0x05) {
      if (data.size > 9) {
        bytesInWindow.addAndGet(data.size.toLong())
        audioPlayer.enqueueAac(data.copyOfRange(9, data.size))
      } else if (data.size == 9) {
        audioPlayer.enterSilence()
      }
      return
    }
    // Drop stale pre-transition video/config packets atomically under readyGateLock (also verifies ws === activeWs!)
    val epoch = synchronized(readyGateLock) {
      if (ws !== activeWs || !isRunning || !serverReadyForEpoch) return
      videoDecoder.activeEpoch
    }
    when (pktType) {
      0x02 -> {
        val cfg = AnnexBConverter.parseH264Config(data) ?: return
        val acceptedCfg = synchronized(readyGateLock) {
          if (ws !== activeWs || !isRunning || !serverReadyForEpoch || videoDecoder.activeEpoch != epoch) return@synchronized false
          if (expectedVideoWidth > 10 && expectedVideoHeight > 10) {
            val matches = cfg.mimeType == expectedCodecMime &&
              kotlin.math.abs(cfg.width - expectedVideoWidth) <= 32 &&
              kotlin.math.abs(cfg.height - expectedVideoHeight) <= 32
            if (!matches) return@synchronized false
          }
          awaitingConfigForEpoch = false
          true
        }
        if (!acceptedCfg) return
        videoDecoder.updateConfig(cfg, epoch)
        if (cfg.width > 10 && cfg.height > 10) {
          scope.launch {
            if (ws === activeWs) _videoSize.value = VideoDimensions(cfg.width, cfg.height)
          }
        }
      }

      0x04 -> {
        val cfg = AnnexBConverter.parseHevcConfig(data) ?: return
        val acceptedCfg = synchronized(readyGateLock) {
          if (ws !== activeWs || !isRunning || !serverReadyForEpoch || videoDecoder.activeEpoch != epoch) return@synchronized false
          if (expectedVideoWidth > 10 && expectedVideoHeight > 10) {
            val matches = cfg.mimeType == expectedCodecMime &&
              kotlin.math.abs(cfg.width - expectedVideoWidth) <= 32 &&
              kotlin.math.abs(cfg.height - expectedVideoHeight) <= 32
            if (!matches) return@synchronized false
          }
          awaitingConfigForEpoch = false
          true
        }
        if (!acceptedCfg) return
        videoDecoder.updateConfig(cfg, epoch)
        if (cfg.width > 10 && cfg.height > 10) {
          scope.launch {
            if (ws === activeWs) _videoSize.value = VideoDimensions(cfg.width, cfg.height)
          }
        }
      }

      0x03 -> {
        val hdr = AnnexBConverter.parseVideoFrameHeader(data)
        val nowMs = SystemClock.uptimeMillis()
        val acceptFrame = synchronized(readyGateLock) {
          if (ws !== activeWs || !isRunning || !serverReadyForEpoch || awaitingConfigForEpoch || videoDecoder.activeEpoch != epoch) {
            return@synchronized false
          }
          if (hdr != null && hdr.ptsUs > 0L) {
            if (minRequiredPtsUs > 0L) {
              if (nowMs < minPtsEnforceUntilUptimeMs && hdr.ptsUs < minRequiredPtsUs) {
                return@synchronized false
              }
              if (hdr.isKeyframe && (hdr.ptsUs >= minRequiredPtsUs || nowMs >= minPtsEnforceUntilUptimeMs)) {
                minRequiredPtsUs = 0L
              }
            }
            val offsetUs = nowMs * 1000L - hdr.ptsUs
            if (offsetUs < minClockOffsetUs) {
              minClockOffsetUs = offsetUs
            }
            if (clockOffsetSamples < 1000) clockOffsetSamples += 1
          }
          true
        }
        if (!acceptFrame) return
        framesInWindow.incrementAndGet()
        bytesInWindow.addAndGet(data.size.toLong())
        // End-to-end arrival ACK BEFORE hardware decode (matches iOS ScreenStreamClient.swift)
        // so Mac's AIMD controller measures true network queueing delay, never MediaCodec decode jitter!
        if (hdr != null) {
          val count = ackFramesSinceSend.incrementAndGet()
          if (hdr.isKeyframe || count >= 4 || (nowMs - lastAckUptimeMs.get()) >= 65L) {
            ackFramesSinceSend.set(0)
            lastAckUptimeMs.set(nowMs)
            ws.send("""{"cmd":"ack","pts":${hdr.ptsUs},"at":$nowMs}""")
          }
        }
        videoDecoder.enqueueVideoPacket(data, epoch)
      }
    }
  }

  private fun handleControlJson(raw: String, ws: WebSocket) {
    val obj = runCatching { LoungeJson.parseToJsonElement(raw).jsonObject }.getOrNull() ?: return
    val msgType = (obj["type"] as? JsonPrimitive)?.content ?: return

    when (msgType) {
      "ready" -> {
        val readyConfigSeq = (obj["configSeq"] as? JsonPrimitive)?.longOrNull
        val w = (obj["width"] as? JsonPrimitive)?.intOrNull ?: 1920
        val h = (obj["height"] as? JsonPrimitive)?.intOrNull ?: 1080
        val dx = (obj["displayX"] as? JsonPrimitive)?.doubleOrNull ?: 0.0
        val dy = (obj["displayY"] as? JsonPrimitive)?.doubleOrNull ?: 0.0
        val dw = (obj["displayW"] as? JsonPrimitive)?.doubleOrNull ?: w.toDouble()
        val dh = (obj["displayH"] as? JsonPrimitive)?.doubleOrNull ?: h.toDouble()
        val dId = (obj["displayId"] as? JsonPrimitive)?.intOrNull ?: 0
        val fpsVal = (obj["fps"] as? JsonPrimitive)?.intOrNull ?: _quality.value.fps
        val codecRaw = (obj["codec"] as? JsonPrimitive)?.content?.lowercase() ?: "hevc"
        val privacy = (obj["privacy"] as? JsonPrimitive)?.booleanOrNull
        val serverHideCursor = (obj["hideCursor"] as? JsonPrimitive)?.booleanOrNull ?: false
        val vActive = (obj["virtualDisplayActive"] as? JsonPrimitive)?.booleanOrNull ?: false
        val vId = (obj["virtualDisplayId"] as? JsonPrimitive)?.intOrNull ?: 0
        videoDecoder.setTargetFps(fpsVal)
        val readySig = "$dId:$w:$h:$dx:$dy:$dw:$dh:$codecRaw:$vActive"

        // Atomically verify configSeq, advance visual epoch if changed, reset failure budget, and open video gate
        val accepted: Boolean = synchronized(readyGateLock) {
          if (ws !== activeWs || !isRunning) return@synchronized false
          if (readyConfigSeq != null && readyConfigSeq < expectedConfigSeq) return@synchronized false
          val visualChanged = !serverReadyForEpoch || readySig != lastReadySignature
          lastReadySignature = readySig
          if (visualChanged && !audioOnlyMode) {
            _inputReady.value = false
            videoDecoder.resetFailureBudget()
            lastRenderedEpoch = -1L
            expectedCodecMime = if (codecRaw == "hevc") "video/hevc" else "video/avc"
            expectedVideoWidth = w
            expectedVideoHeight = h
            awaitingConfigForEpoch = true
            if (transitionSentUptimeUs > 0L && clockOffsetSamples >= 5 && minClockOffsetUs != Long.MAX_VALUE) {
              minRequiredPtsUs = (transitionSentUptimeUs - minClockOffsetUs).coerceAtLeast(0L)
              minPtsEnforceUntilUptimeMs = SystemClock.uptimeMillis() + 1_500L
            } else {
              minRequiredPtsUs = 0L
            }
            transitionSentUptimeUs = 0L
            _visualEpoch.value = videoDecoder.advanceEpoch(requestFreshKeyframe = true, clearConfig = true)
          }
          serverReadyForEpoch = true
          true
        }
        if (!accepted) return

        val parsedDisplays = (obj["displays"] as? JsonArray)?.let { arr ->
          runCatching { LoungeJson.decodeFromJsonElement<List<StreamDisplayInfo>>(arr) }.getOrDefault(emptyList())
        }.orEmpty()

        scope.launch {
          val stillValid = synchronized(readyGateLock) {
            isRunning && ws === activeWs && (readyConfigSeq == null || readyConfigSeq >= expectedConfigSeq)
          }
          if (!stillValid) return@launch
          reconnectAttempt = 0
          _codecLabel.value = if (codecRaw == "hevc") "H.265" else "H.264"
          if (privacy != null) _privacyEnabled.value = privacy
          _cursorState.value = StreamCursorState(
            shape = if (serverHideCursor) _cursorState.value.shape else "default",
            serverCursorHidden = serverHideCursor,
          )
          val desiredHide = hideCursorRequested && !audioOnlyMode
          if (serverHideCursor != desiredHide) {
            sendControl(
              buildJsonObject {
                put("cmd", "cursor")
                put("hide", desiredHide)
              },
            )
          }
          _virtualDisplayActive.value = vActive
          _virtualDisplayId.value = vId
          if (w > 10 && h > 10) _videoSize.value = VideoDimensions(w, h)
          if (dw > 10 && dh > 10) _displayFrame.value = DisplayFrameRect(dx, dy, dw, dh)
          if (dId != 0) _activeDisplayId.value = dId
          if (parsedDisplays.isNotEmpty()) _displays.value = parsedDisplays

          synchronized(readyGateLock) {
            if (!isRunning || ws !== activeWs || (readyConfigSeq != null && readyConfigSeq < expectedConfigSeq)) {
              return@synchronized
            }
            if (audioOnlyMode) {
              _status.value = ScreenStreamStatus.Streaming
              _inputReady.value = false
            } else if (!isAppBackgrounded && serverReadyForEpoch && lastRenderedEpoch == videoDecoder.activeEpoch) {
              _status.value = ScreenStreamStatus.Streaming
              _inputReady.value = true
            }
          }

          if (pendingVirtualSizeReconcile && _virtualDisplayRequested.value && vActive && !audioOnlyMode) {
            pendingVirtualSizeReconcile = false
            sendConfig(transitionVisual = true)
          }
        }
      }

      "virtual_notice" -> {
        val msg = (obj["message"] as? JsonPrimitive)?.content.orEmpty()
        scope.launch {
          if (!isRunning || ws !== activeWs) return@launch
          _virtualDisplayActive.value = false
          _virtualDisplayRequested.value = false
          if (msg.isNotBlank()) _virtualDisplayNotice.value = msg
        }
      }

      "cursor" -> {
        val shape = (obj["shape"] as? JsonPrimitive)?.content ?: "default"
        scope.launch {
          if (!isRunning || ws !== activeWs) return@launch
          val cur = _cursorState.value
          if (cur.shape != shape) {
            _cursorState.value = cur.copy(shape = shape)
          }
        }
      }

      "cursor_mode" -> {
        val hidden = (obj["hidden"] as? JsonPrimitive)?.booleanOrNull ?: return
        scope.launch {
          if (!isRunning || ws !== activeWs) return@launch
          val cur = _cursorState.value
          _cursorState.value = cur.copy(
            shape = if (hidden) cur.shape else "default",
            serverCursorHidden = hidden,
          )
        }
      }

      "privacy" -> {
        val enabled = (obj["enabled"] as? JsonPrimitive)?.booleanOrNull ?: return
        scope.launch {
          if (!isRunning || ws !== activeWs) return@launch
          _privacyEnabled.value = enabled
        }
      }

      "error" -> {
        val code = (obj["code"] as? JsonPrimitive)?.content ?: "error"
        val message = (obj["message"] as? JsonPrimitive)?.content ?: "屏幕共享连接失败"
        scope.launch {
          if (!isRunning || ws !== activeWs) return@launch
          synchronized(readyGateLock) {
            serverReadyForEpoch = false
            lastRenderedEpoch = -1L
            _inputReady.value = false
          }
          when (code) {
            "permission_denied" -> {
              _status.value = ScreenStreamStatus.PermissionDenied(message)
              disconnectSockets()
            }

            "screen_locked" -> {
              _status.value = ScreenStreamStatus.ScreenLocked(message)
              disconnectSockets()
            }

            else -> {
              _status.value = ScreenStreamStatus.Error(message)
            }
          }
        }
      }
    }
  }

  fun shutdown() {
    stop()
    videoDecoder.shutdown()
    scope.cancel()
  }
}
