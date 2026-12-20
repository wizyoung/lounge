package com.lounge.remote.net

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.SystemClock
import com.lounge.remote.data.ActiveTransport
import com.lounge.remote.data.EndpointUrlBuilder
import com.lounge.remote.data.InteractionInfo
import com.lounge.remote.data.LoungeJson
import com.lounge.remote.data.MacRunningApp
import com.lounge.remote.data.ParsedPairing
import com.lounge.remote.data.ProfileStore
import com.lounge.remote.data.RemoteCommand
import com.lounge.remote.data.SavedMacProfile
import com.lounge.remote.data.TVState
import com.lounge.remote.data.WsCommandPayload
import com.lounge.remote.data.WsEnvelope
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.net.InetAddress
import java.net.Socket
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import javax.net.SocketFactory
import kotlin.math.roundToInt

/**
 * Configures TCP_NODELAY and generous receive buffers on every WebSocket/HTTP socket so 60fps H.265
 * frames and end-to-end ACKs never stall behind Nagle batching.
 */
private class LowLatencySocketFactory : SocketFactory() {
  private val delegate = getDefault()

  private fun tune(socket: Socket): Socket = socket.apply {
    runCatching { tcpNoDelay = true }
    runCatching { receiveBufferSize = 512 * 1024 }
    runCatching { sendBufferSize = 128 * 1024 }
  }

  override fun createSocket(): Socket = tune(delegate.createSocket())
  override fun createSocket(host: String?, port: Int): Socket = tune(delegate.createSocket(host, port))
  override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket =
    tune(delegate.createSocket(host, port, localHost, localPort))
  override fun createSocket(host: InetAddress?, port: Int): Socket = tune(delegate.createSocket(host, port))
  override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket =
    tune(delegate.createSocket(address, port, localAddress, localPort))
}

data class UnlockTargetSnapshot(
  val sessionGen: Long,
  val targetVersion: Long,
  val profileId: String,
  val deviceDisplayName: String,
  val host: String,
  val httpPort: Int,
  val token: String,
)

/**
 * Central state & transport hub for Lounge Mac control:
 * - Multi-Mac saved profiles with primary + backup host failover (LAN / Tailscale / IPv6-safe)
 * - Persistent WebSocket `/ws` + serialized session-scoped HTTP `/api/` fallback
 * - 120Hz binary UDP fast-lane (`UdpPointerClient`) with continuous PING/PONG liveness & monotonic `seq`
 * - Bidirectional clipboard sync & running Mac apps switcher
 */
class RemoteClient(
  private val appContext: Context,
  val store: ProfileStore,
) {
  private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

  val okHttp: OkHttpClient = OkHttpClient.Builder()
    .socketFactory(LowLatencySocketFactory())
    .connectTimeout(6, TimeUnit.SECONDS)
    .readTimeout(0, TimeUnit.MILLISECONDS)
    .writeTimeout(8, TimeUnit.SECONDS)
    .retryOnConnectionFailure(true)
    .build()

  private val httpClient: OkHttpClient = okHttp.newBuilder()
    .readTimeout(6, TimeUnit.SECONDS)
    .build()

  private val quickHttpClient: OkHttpClient = DebugWakeHttpClient.newClient(httpClient)

  val discovery = LanDiscoveryManager(appContext)
  val unlockCredentials = UnlockCredentialStore(appContext)

  private val _clamshellKeepaliveActive = MutableStateFlow(false)
  val clamshellKeepaliveActive: StateFlow<Boolean> = _clamshellKeepaliveActive.asStateFlow()

  private var clamshellKeepalive: RfbKeepaliveSession? = null
  private var clamshellKeepaliveAttachedMs: Long = 0L
  private var clamshellBackgroundReleaseJob: Job? = null
  private var clamshellPostGraceCheckJob: Job? = null
  private var clamshellBackgroundDeadlineMs: Long = 0L
  private var hasPostGraceWsStateSinceKeepalive: Boolean = false
  private var appInBackground: Boolean = false
  private var appBackgroundSinceMs: Long = 0L

  private val _profiles = MutableStateFlow(store.loadProfiles())
  val profiles: StateFlow<List<SavedMacProfile>> = _profiles.asStateFlow()

  private val _activeProfileId = MutableStateFlow(store.activeProfileId)
  val activeProfileId: StateFlow<String> = _activeProfileId.asStateFlow()

  private val _state = MutableStateFlow(TVState())
  val state: StateFlow<TVState> = _state.asStateFlow()

  private val _interaction = MutableStateFlow(InteractionInfo())
  val interaction: StateFlow<InteractionInfo> = _interaction.asStateFlow()

  private val _connected = MutableStateFlow(false)
  val connected: StateFlow<Boolean> = _connected.asStateFlow()

  private val _udpActive = MutableStateFlow(false)
  val udpActive: StateFlow<Boolean> = _udpActive.asStateFlow()

  private val _activeTransport = MutableStateFlow(ActiveTransport.OFFLINE)
  val activeTransport: StateFlow<ActiveTransport> = _activeTransport.asStateFlow()

  private val _activeHost = MutableStateFlow("")
  val activeHost: StateFlow<String> = _activeHost.asStateFlow()

  private val _activePort = MutableStateFlow(47831)
  val activePort: StateFlow<Int> = _activePort.asStateFlow()

  private val _lastError = MutableStateFlow<String?>(null)
  val lastError: StateFlow<String?> = _lastError.asStateFlow()

  private val _toast = MutableStateFlow<String?>(null)
  val toast: StateFlow<String?> = _toast.asStateFlow()

  private val _runningApps = MutableStateFlow<List<MacRunningApp>>(emptyList())
  val runningApps: StateFlow<List<MacRunningApp>> = _runningApps.asStateFlow()

  private val _manuallyDisconnected = MutableStateFlow(false)
  val manuallyDisconnected: StateFlow<Boolean> = _manuallyDisconnected.asStateFlow()

  private val _trackpadSensitivity = MutableStateFlow(store.trackpadSensitivity)
  val trackpadSensitivity: StateFlow<Float> = _trackpadSensitivity.asStateFlow()

  /** Invoked before switching/deleting profile or manual disconnect so auxiliary streams stop cleanly. */
  var onBeforeDeviceSessionReset: (() -> Unit)? = null

  val activeProfile: SavedMacProfile?
    get() = _profiles.value.firstOrNull { it.id == _activeProfileId.value }
      ?: _profiles.value.firstOrNull()

  val activeDeviceDisplayName: String
    get() = activeProfile?.displayName
      ?: _state.value.hostName?.takeIf { it.isNotBlank() }
      ?: _activeHost.value.ifBlank { "Lounge" }

  val isConfigured: Boolean
    get() {
      val p = activeProfile ?: return false
      return p.token.isNotBlank() && p.allHosts.isNotEmpty()
    }

  val supportsExtendedMouseButtons: Boolean
    get() = _state.value.extendedMouseButtons == true

  /** Best host to reach Apple Screen Sharing (port 5900) for unlocking Mac lock screen. */
  val unlockTargetHost: String
    get() {
      val profile = activeProfile
      val defaultPort = profile?.tcpPort ?: 47831
      val cur = _activeHost.value.trim()
      if (cur.isNotEmpty()) {
        val curHost = SavedMacProfile.splitHostPort(cur, defaultPort).first
        if (!isLoopbackHost(curHost)) return curHost
      }
      val nonLoopback = profile?.allHosts?.firstOrNull { !isLoopbackHost(SavedMacProfile.splitHostPort(it, defaultPort).first) }
      if (nonLoopback != null) {
        return SavedMacProfile.splitHostPort(nonLoopback, defaultPort).first
      }
      if (cur.isNotEmpty()) {
        return SavedMacProfile.splitHostPort(cur, defaultPort).first
      }
      return profile?.allHosts?.firstOrNull()?.let { SavedMacProfile.splitHostPort(it, defaultPort).first }.orEmpty()
    }

  private fun isLoopbackHost(raw: String): Boolean {
    val clean = raw.trim().removePrefix("[").removeSuffix("]").lowercase()
    return clean == "127.0.0.1" || clean == "localhost" || clean == "::1"
  }

  fun currentSessionGen(): Long = sessionGen.get()

  fun captureUnlockTargetSnapshot(): UnlockTargetSnapshot? {
    if (_manuallyDisconnected.value) return null
    val profile = activeProfile ?: return null
    val defaultPort = profile.tcpPort
    val curRaw = _activeHost.value.trim()
    val curHost = if (curRaw.isNotEmpty()) SavedMacProfile.splitHostPort(curRaw, defaultPort).first else ""
    val curPort = _activePort.value.takeIf { it in 1..65535 } ?: defaultPort

    // Always pin a SINGLE host used identically for BOTH paired HTTP `/api/debug` verification
    // and Apple Screen Sharing (TCP 5900) so HTTP & RFB can never diverge to different hosts.
    val (pinnedHost, pinnedHttpPort) = if (curHost.isNotEmpty() && !isLoopbackHost(curHost)) {
      curHost to curPort
    } else {
      val nonLoopback = profile.allHosts
        .map { SavedMacProfile.splitHostPort(it, defaultPort) }
        .firstOrNull { (h, _) -> h.isNotEmpty() && !isLoopbackHost(h) }
      when {
        nonLoopback != null -> nonLoopback
        curHost.isNotEmpty() -> curHost to curPort
        else -> profile.allHosts.firstOrNull()?.let { SavedMacProfile.splitHostPort(it, defaultPort) } ?: ("" to defaultPort)
      }
    }

    if (pinnedHost.isBlank() || pinnedHttpPort !in 1..65535 || profile.token.isBlank() || !EndpointUrlBuilder.isValidToken(profile.token)) {
      return null
    }
    return UnlockTargetSnapshot(
      sessionGen = sessionGen.get(),
      targetVersion = unlockTargetVersion.get(),
      profileId = profile.id,
      deviceDisplayName = activeDeviceDisplayName,
      host = pinnedHost,
      httpPort = pinnedHttpPort,
      token = profile.token,
    )
  }

  fun isUnlockTargetValid(target: UnlockTargetSnapshot): Boolean {
    if (_manuallyDisconnected.value) return false
    if (sessionGen.get() != target.sessionGen) return false
    if (unlockTargetVersion.get() != target.targetVersion) return false
    val cur = activeProfile ?: return false
    return cur.id == target.profileId && cur.token == target.token
  }

  /**
   * Atomically saves verified Mac unlock credentials under [UnlockCredentialStore]'s lock only if
   * [target] is still the active unmodified device snapshot at commit time.
   */
  suspend fun saveUnlockCredentialIfValid(
    target: UnlockTargetSnapshot,
    username: String,
    password: String,
    expectedEntryEpoch: Long? = null,
  ): VaultSaveResult = withContext(Dispatchers.IO) {
    unlockCredentials.saveGuarded(
      profileId = target.profileId,
      account = username,
      password = password,
      expectedEntryEpoch = expectedEntryEpoch,
      isStillValid = { isUnlockTargetValid(target) },
    )
  }

  private data class TargetSnapshot(
    val sessionGen: Long,
    val profileId: String,
    val host: String,
    val port: Int,
    val token: String,
  )

  private data class QueuedHttpCommand(
    val snapshot: TargetSnapshot,
    val command: RemoteCommand,
    val shouldSend: (() -> Boolean)? = null,
  )

  private val sessionGen = AtomicLong(1L)
  private val unlockTargetVersion = AtomicLong(1L)
  private val focusMutationVersion = AtomicLong(0L)
  private val pendingHttpCount = AtomicInteger(0)
  private val httpCommandQueue = Channel<QueuedHttpCommand>(capacity = Channel.UNLIMITED)

  private val udpClient = UdpPointerClient { active ->
    scope.launch {
      _udpActive.value = active
      refreshTransportBadge()
    }
  }

  private val pointerAbsSeq = AtomicInteger(0)
  private var ws: WebSocket? = null
  private var wsGen: Long = 0
  private var hasReceivedStateOnSocket = false
  private var currentHostIndex = 0
  private var reconnectJob: Job? = null
  private var pingJob: Job? = null
  private var toastJob: Job? = null
  private var lastWsVolumeSendMs: Long = 0L
  private var pendingWsVolume: Int? = null
  private var volumeFlushJob: Job? = null

  init {
    startSerializedHttpWorker()
    if (_activeProfileId.value.isBlank() && _profiles.value.isNotEmpty()) {
      val firstId = _profiles.value.first().id
      _activeProfileId.value = firstId
      store.activeProfileId = firstId
    }
    if (isConfigured) {
      connect()
    }
  }

  private fun startSerializedHttpWorker() {
    scope.launch(Dispatchers.IO) {
      for (item in httpCommandQueue) {
        try {
          if (item.snapshot.sessionGen != sessionGen.get() || _manuallyDisconnected.value) {
            continue
          }
          if (item.shouldSend != null && !item.shouldSend.invoke()) {
            continue
          }
          executeHttpCommand(item.snapshot, item.command)
        } finally {
          pendingHttpCount.decrementAndGet()
        }
      }
    }
  }

  private fun captureTargetSnapshot(): TargetSnapshot? {
    if (_manuallyDisconnected.value) return null
    val profile = activeProfile ?: return null
    val host = _activeHost.value.ifBlank {
      val raw = profile.allHosts.firstOrNull().orEmpty()
      SavedMacProfile.splitHostPort(raw, profile.tcpPort).first
    }
    val port = _activePort.value.takeIf { it in 1..65535 } ?: profile.tcpPort
    if (host.isBlank() || profile.token.isBlank()) return null
    return TargetSnapshot(
      sessionGen = sessionGen.get(),
      profileId = profile.id,
      host = host,
      port = port,
      token = profile.token,
    )
  }

  private fun nextPointerAbsSeq(): UInt {
    while (true) {
      val cur = pointerAbsSeq.get()
      val next = if (cur == -1) 1 else cur + 1
      if (pointerAbsSeq.compareAndSet(cur, next)) {
        return next.toUInt()
      }
    }
  }

  fun setTrackpadSensitivity(value: Float) {
    val clamped = value.coerceIn(0.6f, 3.0f)
    store.trackpadSensitivity = clamped
    _trackpadSensitivity.value = clamped
  }

  fun showToast(message: String) {
    _toast.value = message
    toastJob?.cancel()
    toastJob = scope.launch {
      delay(2600)
      _toast.value = null
    }
  }

  // MARK: - Profile CRUD

  fun upsertProfile(
    id: String? = null,
    name: String,
    host: String,
    extraHosts: List<String> = emptyList(),
    tcpPort: Int = 47831,
    udpPort: Int = 47832,
    token: String,
    preferUDP: Boolean = true,
    mergeHostIntoExisting: Boolean = false,
    activate: Boolean = true,
  ): SavedMacProfile? {
    val safeTcp = if (tcpPort in 1..65535) tcpPort else 47831
    val safeUdp = if (udpPort in 1..65535) udpPort else 47832
    val all = SavedMacProfile.normalizeHostList(listOf(host) + extraHosts)
      .filter { EndpointUrlBuilder.isValidHost(it, safeTcp) }
    val cleanHost = all.firstOrNull().orEmpty()
    if (cleanHost.isEmpty()) {
      showToast("主机地址格式无效，请检查 IP 或域名")
      return null
    }
    val cleanExtra = all.drop(1)
    val cleanToken = token.trim()
    if (!EndpointUrlBuilder.isValidToken(cleanToken)) {
      showToast("配对 Token 格式无效（仅支持 ASCII 字符）")
      return null
    }
    val cleanName = name.trim().ifEmpty {
      cleanHost.removeSuffix(".sgponte").ifEmpty { "我的 Mac" }
    }

    val currentList = _profiles.value.toMutableList()
    val existingIdx = when {
      id != null -> currentList.indexOfFirst { it.id == id }
      cleanToken.isNotEmpty() -> currentList.indexOfFirst { it.token == cleanToken }
      else -> -1
    }

    var rotatedActiveIdTo: String? = null
    val saved = if (existingIdx >= 0) {
      val old = currentList[existingIdx]
      val mergedHosts = if (mergeHostIntoExisting) {
        SavedMacProfile.normalizeHostList(listOf(cleanHost) + cleanExtra + old.allHosts)
      } else {
        SavedMacProfile.normalizeHostList(listOf(cleanHost) + cleanExtra)
      }.filter { EndpointUrlBuilder.isValidHost(it, safeTcp) }
      val tokenChanged = old.token != cleanToken
      val oldHostSet = old.allHosts.toSet()
      val addedOrReplacedHost = mergedHosts.any { it !in oldHostSet }
      val allHostsReplaced = old.allHosts.none { it in mergedHosts }
      val affectsActive = old.id == _activeProfileId.value
      // Only invalidate the active unlock target snapshot when the ACTIVE profile is modified;
      // editing another saved Mac must not disrupt the current Mac's unlock/keepalive!
      if (affectsActive) {
        unlockTargetVersion.incrementAndGet()
      }
      val mustRotateProfileId = tokenChanged || addedOrReplacedHost
      if (mustRotateProfileId) {
        // Best-effort purge of old vault entries AND unconditional credential-scope ID rotation:
        // even if a previous SharedPreferences commit failed on disk while clearing in-memory state,
        // rotating `profile.id` makes it cryptographically impossible (via GCM AAD) for old credentials
        // to ever re-associate with the edited device after a restart.
        unlockCredentials.deleteForProfile(old.id)
      }
      val newProfileId = if (mustRotateProfileId) UUID.randomUUID().toString() else old.id
      if (!activate && affectsActive) {
        if (mustRotateProfileId) {
          rotatedActiveIdTo = newProfileId
        }
        if (tokenChanged || addedOrReplacedHost || old.allHosts != mergedHosts) {
          releaseClamshellKeepalive()
        }
      }
      old.copy(
        id = newProfileId,
        name = cleanName,
        host = mergedHosts.firstOrNull() ?: cleanHost,
        extraHosts = mergedHosts.drop(1),
        tcpPort = safeTcp,
        udpPort = safeUdp,
        token = cleanToken,
        username = if (tokenChanged || allHostsReplaced) "" else old.username,
        preferUDP = preferUDP,
      ).also { currentList[existingIdx] = it }
    } else {
      SavedMacProfile(
        name = cleanName,
        host = cleanHost,
        extraHosts = cleanExtra,
        tcpPort = safeTcp,
        udpPort = safeUdp,
        token = cleanToken,
        preferUDP = preferUDP,
      ).also { currentList.add(it) }
    }

    _profiles.value = currentList
    store.saveProfiles(currentList)
    if (rotatedActiveIdTo != null) {
      _activeProfileId.value = rotatedActiveIdTo
      store.activeProfileId = rotatedActiveIdTo
    }
    if (activate) {
      switchProfile(saved)
    }
    return saved
  }

  fun applyPairing(parsed: ParsedPairing, nameHint: String = ""): SavedMacProfile? {
    return upsertProfile(
      name = nameHint.ifBlank { parsed.host },
      host = parsed.host,
      tcpPort = parsed.tcpPort,
      udpPort = 47832,
      token = parsed.token,
      preferUDP = true,
      mergeHostIntoExisting = true,
      activate = true,
    )
  }

  fun switchProfile(profile: SavedMacProfile) {
    sessionGen.incrementAndGet()
    unlockTargetVersion.incrementAndGet()
    releaseClamshellKeepalive()
    onBeforeDeviceSessionReset?.invoke()
    _manuallyDisconnected.value = false
    disconnectInternal(clearReconnect = true)
    _state.value = TVState()
    _interaction.value = InteractionInfo()
    _runningApps.value = emptyList()
    _lastError.value = null
    currentHostIndex = 0
    _activeProfileId.value = profile.id
    store.activeProfileId = profile.id
    connect()
    showToast("已切换到「${profile.displayName}」")
  }

  fun deleteProfile(id: String) {
    val wasActive = _activeProfileId.value == id
    // Only invalidate the active unlock target snapshot if the DELETED profile is the active one;
    // deleting a different saved Mac must never disrupt the current Mac's unlock or clamshell keepalive.
    if (wasActive) {
      unlockTargetVersion.incrementAndGet()
    }
    unlockCredentials.deleteForProfile(id)
    val updated = _profiles.value.filterNot { it.id == id }
    _profiles.value = updated
    store.saveProfiles(updated)
    if (wasActive) {
      sessionGen.incrementAndGet()
      releaseClamshellKeepalive()
      onBeforeDeviceSessionReset?.invoke()
      val next = updated.firstOrNull()
      if (next != null) {
        switchProfile(next)
      } else {
        disconnectInternal(clearReconnect = true)
        _activeProfileId.value = ""
        store.activeProfileId = ""
        _state.value = TVState()
        _runningApps.value = emptyList()
        _activeHost.value = ""
      }
    }
  }

  fun pauseConnection() {
    sessionGen.incrementAndGet()
    unlockTargetVersion.incrementAndGet()
    releaseClamshellKeepalive()
    onBeforeDeviceSessionReset?.invoke()
    _manuallyDisconnected.value = true
    disconnectInternal(clearReconnect = true)
    _lastError.value = null
    showToast("已暂时断开「$activeDeviceDisplayName」")
  }

  fun resumeConnection() {
    sessionGen.incrementAndGet()
    unlockTargetVersion.incrementAndGet()
    _manuallyDisconnected.value = false
    currentHostIndex = 0
    connect()
    showToast("正在重新连接「$activeDeviceDisplayName」")
  }

  // MARK: - WebSocket + UDP Connection Lifecycle

  fun connect() {
    if (_manuallyDisconnected.value) return
    val profile = activeProfile ?: return
    val hosts = profile.allHosts
    if (hosts.isEmpty() || profile.token.isBlank()) return

    disconnectInternal(clearReconnect = true)

    val rawTarget = hosts[currentHostIndex % hosts.size]
    val (targetHost, targetPort) = SavedMacProfile.splitHostPort(rawTarget, profile.tcpPort)
    val wsUrl = EndpointUrlBuilder.buildWsUrl(
      host = targetHost,
      port = targetPort,
      pathSegments = listOf("ws"),
      queryParams = listOf("token" to profile.token),
    )
    if (wsUrl == null) {
      _lastError.value = "无效地址：$rawTarget"
      if (hosts.size > 1) {
        currentHostIndex += 1
        scheduleReconnect(fast = true)
      }
      return
    }

    if (_activeHost.value != targetHost || _activePort.value != targetPort) {
      unlockTargetVersion.incrementAndGet()
    }
    _activeHost.value = targetHost
    _activePort.value = targetPort
    _lastError.value = null

    val gen = ++wsGen
    hasReceivedStateOnSocket = false

    val request = Request.Builder().url(wsUrl).build()
    val socket = okHttp.newWebSocket(
      request,
      object : WebSocketListener() {
        override fun onOpen(webSocket: WebSocket, response: Response) {
          scope.launch {
            if (gen != wsGen) return@launch
            _connected.value = true
            _lastError.value = null
            if (profile.preferUDP) {
              udpClient.connect(targetHost, profile.udpPort, profile.token)
            } else {
              udpClient.disconnect()
            }
            refreshTransportBadge()
            startPingLoop(webSocket, gen)
          }
        }

        override fun onMessage(webSocket: WebSocket, text: String) {
          scope.launch {
            if (gen != wsGen) return@launch
            handleIncomingJson(text)
          }
        }

        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
          scope.launch {
            if (gen != wsGen) return@launch
            val msg = when (response?.code) {
              401, 403 -> "配对码已失效，请重新扫码配对"
              else -> t.localizedMessage ?: "连接失败"
            }
            handleSocketClosed(msg, rotateHost = hosts.size > 1)
          }
        }

        override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
          scope.launch {
            if (gen != wsGen) return@launch
            handleSocketClosed(reason.ifBlank { null }, rotateHost = false)
          }
        }
      },
    )
    ws = socket
  }

  private fun startPingLoop(socket: WebSocket, gen: Long) {
    pingJob?.cancel()
    pingJob = scope.launch {
      while (isActive && gen == wsGen && _connected.value) {
        delay(15_000)
        if (gen == wsGen && _connected.value) {
          socket.send("""{"type":"ping"}""")
        }
      }
    }
  }

  private fun handleSocketClosed(errorMessage: String?, rotateHost: Boolean) {
    _connected.value = false
    udpClient.disconnect()
    _udpActive.value = false
    _activeTransport.value = ActiveTransport.OFFLINE
    pingJob?.cancel()
    pingJob = null
    ws = null
    if (!errorMessage.isNullOrBlank()) {
      _lastError.value = errorMessage
    }
    if (_manuallyDisconnected.value) return
    if (rotateHost) {
      currentHostIndex += 1
    }
    scheduleReconnect(fast = rotateHost)
  }

  private fun scheduleReconnect(fast: Boolean) {
    reconnectJob?.cancel()
    reconnectJob = scope.launch {
      delay(if (fast) 650 else 2200)
      if (!_manuallyDisconnected.value && isConfigured) {
        connect()
      }
    }
  }

  private fun disconnectInternal(clearReconnect: Boolean) {
    wsGen += 1
    if (clearReconnect) {
      reconnectJob?.cancel()
      reconnectJob = null
    }
    pingJob?.cancel()
    pingJob = null
    volumeFlushJob?.cancel()
    volumeFlushJob = null
    pendingWsVolume = null
    val oldWs = ws
    ws = null
    runCatching { oldWs?.close(1000, "client disconnect") }
    udpClient.disconnect()
    _connected.value = false
    _udpActive.value = false
    _activeTransport.value = ActiveTransport.OFFLINE
  }

  fun onAppForeground() {
    val now = SystemClock.elapsedRealtime()
    if (clamshellKeepalive != null && clamshellBackgroundDeadlineMs > 0L && now >= clamshellBackgroundDeadlineMs) {
      releaseClamshellKeepalive()
    }
    appInBackground = false
    appBackgroundSinceMs = 0L
    clamshellBackgroundDeadlineMs = 0L
    clamshellBackgroundReleaseJob?.cancel()
    clamshellBackgroundReleaseJob = null
    if (_manuallyDisconnected.value || !isConfigured) return
    if (!_connected.value) {
      connect()
    } else {
      val profile = activeProfile
      if (profile != null && profile.preferUDP && !_udpActive.value && _activeHost.value.isNotBlank()) {
        udpClient.connect(_activeHost.value, profile.udpPort, profile.token)
      }
    }
  }

  fun onAppBackground() {
    val now = SystemClock.elapsedRealtime()
    appInBackground = true
    appBackgroundSinceMs = now
    if (clamshellKeepalive != null) {
      val deadline = now + CLAMSHELL_BACKGROUND_GRACE_MS
      clamshellBackgroundDeadlineMs = deadline
      scheduleClamshellBackgroundRelease(CLAMSHELL_BACKGROUND_GRACE_MS, deadline)
    }
  }

  private fun scheduleClamshellBackgroundRelease(delayMs: Long, deadlineMs: Long) {
    clamshellBackgroundReleaseJob?.cancel()
    val gen = sessionGen.get()
    val safeDelay = delayMs.coerceAtLeast(0L)
    clamshellBackgroundReleaseJob = scope.launch {
      if (safeDelay > 0L) delay(safeDelay)
      if ((appInBackground || SystemClock.elapsedRealtime() >= deadlineMs) && sessionGen.get() == gen) {
        releaseClamshellKeepalive()
      }
    }
  }

  fun attachClamshellKeepalive(
    session: RfbKeepaliveSession,
    target: UnlockTargetSnapshot,
    verifiedAddress: InetAddress? = null,
  ): Boolean {
    if (!isUnlockTargetValid(target)) {
      session.stop()
      return false
    }
    val now = SystemClock.elapsedRealtime()
    val remainingBgMs = if (appInBackground) {
      CLAMSHELL_BACKGROUND_GRACE_MS - (now - appBackgroundSinceMs)
    } else {
      null
    }
    if (remainingBgMs != null && remainingBgMs <= 0L) {
      session.stop()
      return false
    }

    clamshellBackgroundReleaseJob?.cancel()
    clamshellBackgroundReleaseJob = null
    clamshellPostGraceCheckJob?.cancel()
    clamshellPostGraceCheckJob = null
    clamshellBackgroundDeadlineMs = 0L

    val old = clamshellKeepalive
    if (old != null && old !== session) {
      clamshellKeepalive = null
      old.stop()
    }
    clamshellKeepalive = session
    clamshellKeepaliveAttachedMs = now
    hasPostGraceWsStateSinceKeepalive = false
    _clamshellKeepaliveActive.value = true
    session.start {
      scope.launch {
        if (clamshellKeepalive === session) {
          releaseClamshellKeepalive()
        }
      }
    }
    if (remainingBgMs != null) {
      val deadline = appBackgroundSinceMs + CLAMSHELL_BACKGROUND_GRACE_MS
      clamshellBackgroundDeadlineMs = deadline
      scheduleClamshellBackgroundRelease(remainingBgMs, deadline)
    }
    // Actively re-check Mac wake status right after the 3.5s grace window via live HTTP `/api/debug`
    // FIRST (ignoring stale pre-grace WS snapshots), with bounded retries + post-grace WS fallback.
    clamshellPostGraceCheckJob = scope.launch {
      delay(3_600L)
      repeat(3) { attempt ->
        if (clamshellKeepalive !== session) return@launch
        if (!isUnlockTargetValid(target)) {
          releaseClamshellKeepalive()
          return@launch
        }
        val live = try {
          queryMacWakeStatusRaw(target, expectedAddress = verifiedAddress)
        } catch (_: MacUnlockException.PairingInvalid) {
          releaseClamshellKeepalive()
          return@launch
        } catch (_: MacUnlockException.TargetChanged) {
          releaseClamshellKeepalive()
          return@launch
        }
        if (clamshellKeepalive !== session) return@launch
        if (live.verified) {
          if (live.clamshellClosed == false || live.screenLocked == true) {
            releaseClamshellKeepalive()
          }
          return@launch
        }
        val wsSnap = _state.value
        if (hasPostGraceWsStateSinceKeepalive && (wsSnap.clamshellClosed == false || wsSnap.screenLocked == true)) {
          releaseClamshellKeepalive()
          return@launch
        }
        if (attempt < 2) delay(2_000L)
      }
    }
    return true
  }

  fun releaseClamshellKeepalive() {
    clamshellBackgroundReleaseJob?.cancel()
    clamshellBackgroundReleaseJob = null
    clamshellPostGraceCheckJob?.cancel()
    clamshellPostGraceCheckJob = null
    clamshellBackgroundDeadlineMs = 0L
    hasPostGraceWsStateSinceKeepalive = false
    val cur = clamshellKeepalive
    clamshellKeepalive = null
    _clamshellKeepaliveActive.value = false
    cur?.stop()
  }

  fun updateActiveProfileUsername(username: String, expectedProfileId: String? = null) {
    val clean = username.trim()
    if (clean.isEmpty()) return
    val current = activeProfile ?: return
    if (expectedProfileId != null && current.id != expectedProfileId) return
    if (current.username == clean) return
    val list = _profiles.value.map {
      if (it.id == current.id) it.copy(username = clean) else it
    }
    _profiles.value = list
    store.saveProfiles(list)
  }

  private suspend fun queryMacWakeStatusRaw(
    target: UnlockTargetSnapshot,
    expectedAddress: InetAddress? = null,
  ): MacWakeStatus = DebugWakeHttpClient.query(
    client = quickHttpClient,
    host = target.host,
    port = target.httpPort,
    token = target.token,
    expectedAddress = expectedAddress,
  )

  /**
   * Queries pinned target Mac's real-time lock screen & clamshell state via `/api/debug`.
   * Throws [MacUnlockException.TargetChanged] immediately if the user switched profile,
   * edited the device, disconnected, rotated hosts, or DNS rebound to a different IP,
   * and [MacUnlockException.PairingInvalid] on HTTP 401/403.
   */
  suspend fun fetchMacWakeStatus(
    target: UnlockTargetSnapshot,
    expectedAddress: InetAddress? = null,
  ): MacWakeStatus {
    if (!isUnlockTargetValid(target)) {
      throw MacUnlockException.TargetChanged()
    }
    val status = queryMacWakeStatusRaw(target, expectedAddress = expectedAddress)
    if (!isUnlockTargetValid(target)) {
      throw MacUnlockException.TargetChanged()
    }
    return status
  }

  suspend fun fetchScreenLocked(
    target: UnlockTargetSnapshot,
    expectedAddress: InetAddress? = null,
  ): Boolean? {
    val st = fetchMacWakeStatus(target, expectedAddress = expectedAddress)
    return if (st.verified) st.screenLocked else null
  }

  private fun handleIncomingJson(text: String) {
    val env = runCatching { LoungeJson.decodeFromString<WsEnvelope>(text) }.getOrNull() ?: return
    when (env.type) {
      "state" -> {
        val next = env.state ?: return
        val cur = _state.value
        if (!hasReceivedStateOnSocket || next.revision >= cur.revision || next.revision <= 2 || cur.sources.isEmpty()) {
          hasReceivedStateOnSocket = true
          _state.value = next
          enrichActiveProfileFromState(next)
          if (clamshellKeepalive != null &&
            (SystemClock.elapsedRealtime() - clamshellKeepaliveAttachedMs) > 3_500L
          ) {
            hasPostGraceWsStateSinceKeepalive = true
            // Auto-release 5900 clamshell keepalive as soon as lid opens, external display attaches, or Mac locks
            // (skip stale pre-unlock WS snapshots during the first 3.5s after attaching).
            if (next.clamshellClosed == false || next.screenLocked == true) {
              releaseClamshellKeepalive()
            }
          }
        }
      }

      "interaction" -> {
        env.interaction?.let { _interaction.value = it }
      }

      "error" -> {
        env.error?.takeIf { it.isNotBlank() }?.let { showToast(it) }
      }
    }
  }

  private fun enrichActiveProfileFromState(state: TVState) {
    val current = activeProfile ?: return
    var nextName = current.name
    var nextUser = current.username
    val cleanHostName = state.hostName?.trim().orEmpty()
    if (cleanHostName.isNotEmpty()) {
      val defaultName = current.host.removeSuffix(".sgponte")
      if (current.name.isBlank() || current.name == "我的 Mac" || current.name == current.host || current.name == defaultName) {
        nextName = cleanHostName
      }
    }
    val cleanUser = state.macUsername?.trim().orEmpty()
    if (cleanUser.isNotEmpty() && current.username.isBlank()) {
      nextUser = cleanUser
    }
    if (nextName != current.name || nextUser != current.username) {
      val list = _profiles.value.map {
        if (it.id == current.id) it.copy(name = nextName, username = nextUser) else it
      }
      _profiles.value = list
      store.saveProfiles(list)
    }
  }

  private fun refreshTransportBadge() {
    if (!_connected.value) {
      _activeTransport.value = ActiveTransport.OFFLINE
      return
    }
    val host = _activeHost.value.lowercase()
    _activeTransport.value = when {
      host.endsWith(".sgponte") -> ActiveTransport.PONTE
      SavedMacProfile.addressKindTag(host) == "Tailscale" -> ActiveTransport.TAILSCALE
      _udpActive.value -> ActiveTransport.LAN_UDP
      else -> ActiveTransport.LAN_WS
    }
  }

  // MARK: - Pointer & Control Commands

  fun sendPointerMove(dx: Double, dy: Double) {
    if (_manuallyDisconnected.value) return
    if (udpClient.send(UdpPointerProtocol.OP_MOVE, dx.toFloat(), dy.toFloat())) return
    val rx = (dx * 10.0).roundToInt() / 10.0
    val ry = (dy * 10.0).roundToInt() / 10.0
    ws?.send("""{"m":[$rx,$ry]}""")
  }

  fun sendPointerScroll(dx: Double, dy: Double) {
    if (_manuallyDisconnected.value) return
    if (udpClient.send(UdpPointerProtocol.OP_SCROLL, dx.toFloat(), dy.toFloat())) return
    val rx = (dx * 10.0).roundToInt() / 10.0
    val ry = (dy * 10.0).roundToInt() / 10.0
    ws?.send("""{"s":[$rx,$ry]}""")
  }

  fun sendPointerScrollEnd() {
    if (_manuallyDisconnected.value) return
    udpClient.send(UdpPointerProtocol.OP_SCROLL_END, 0f, 0f)
  }

  fun sendPointerDragStart() {
    if (_manuallyDisconnected.value) return
    // Keep drag-start and drag-end strictly on the same reliable ordered channel (WS/HTTP)
    // so a delayed WS drag-end from drag #1 can NEVER race ahead/behind UDP drag-start #2!
    sendCommand(RemoteCommand(kind = "pointer-drag-start"))
  }

  fun sendPointerDragEnd() {
    if (_manuallyDisconnected.value) return
    sendCommand(RemoteCommand(kind = "pointer-drag-end"))
  }

  private fun isExtendedMouseButton(action: String): Boolean =
    action == "middle" || action == "back" || action == "forward"

  fun sendPointerClick(button: String) {
    if (_manuallyDisconnected.value) return
    if (isExtendedMouseButton(button) && !supportsExtendedMouseButtons) return
    focusMutationVersion.incrementAndGet()
    val code = when (button) {
      "right" -> 1f
      "double" -> 2f
      "middle" -> 3f
      "back" -> 4f
      "forward" -> 5f
      else -> 0f
    }
    if (udpClient.send(UdpPointerProtocol.OP_CLICK, code, 0f)) return
    sendCommand(RemoteCommand(kind = "pointer-click", value = button))
  }

  fun sendPointerAbs(x: Double, y: Double, action: String) {
    if (_manuallyDisconnected.value) return
    if (isExtendedMouseButton(action) && !supportsExtendedMouseButtons) return
    val seq = if (supportsExtendedMouseButtons) nextPointerAbsSeq().toLong() else null
    sendCommand(RemoteCommand(kind = "pointer-abs", value = action, dx = x, dy = y, seq = seq))
  }

  fun sendPointerAbsHover(x: Double, y: Double) {
    if (_manuallyDisconnected.value) return
    val seqUInt = if (supportsExtendedMouseButtons) nextPointerAbsSeq() else null
    if (udpClient.send(UdpPointerProtocol.OP_POINTER_ABS, x.toFloat(), y.toFloat(), seq = seqUInt)) return
    sendCommand(RemoteCommand(kind = "pointer-abs", value = "move", dx = x, dy = y, seq = seqUInt?.toLong()))
  }

  fun sendPointerCenter() {
    if (_manuallyDisconnected.value) return
    if (udpClient.send(UdpPointerProtocol.OP_CENTER, 0f, 0f)) return
    sendCommand(RemoteCommand(kind = "pointer-start"))
  }

  fun sendPointerWarpDisplay() {
    if (_manuallyDisconnected.value) return
    sendCommand(RemoteCommand(kind = "pointer-warp-display"))
  }

  fun setPointerSmoothMode(mode: String) {
    if (_manuallyDisconnected.value) return
    sendCommand(RemoteCommand(kind = "pointer-smooth", value = mode))
  }

  fun sendDockSwipeAction(dir: String, displayMidX: Double = 0.0, displayMidY: Double = 0.0, hasFrame: Boolean = false) {
    if (_manuallyDisconnected.value) return
    focusMutationVersion.incrementAndGet()
    if (hasFrame) {
      sendPointerAbsHover(displayMidX, displayMidY)
      val snapGen = sessionGen.get()
      scope.launch {
        delay(40)
        if (snapGen == sessionGen.get() && !_manuallyDisconnected.value) {
          sendCommand(RemoteCommand(kind = "dock-swipe", value = dir))
        }
      }
    } else {
      sendCommand(RemoteCommand(kind = "dock-swipe", value = dir))
    }
  }

  fun sendVolumeScrub(volume: Int) {
    if (_manuallyDisconnected.value) return
    val clamped = volume.coerceIn(0, 100)
    if (udpClient.send(UdpPointerProtocol.OP_VOLUME_SCRUB, clamped.toFloat(), 0f)) return
    val now = SystemClock.uptimeMillis()
    if (now - lastWsVolumeSendMs >= 45L) {
      lastWsVolumeSendMs = now
      pendingWsVolume = null
      volumeFlushJob?.cancel()
      volumeFlushJob = null
      sendCommand(RemoteCommand(kind = "volume-scrub", dx = clamped.toDouble()))
    } else {
      pendingWsVolume = clamped
      if (volumeFlushJob == null) {
        val snapGen = sessionGen.get()
        volumeFlushJob = scope.launch {
          delay(45)
          volumeFlushJob = null
          if (snapGen != sessionGen.get() || _manuallyDisconnected.value) return@launch
          val target = pendingWsVolume ?: return@launch
          pendingWsVolume = null
          lastWsVolumeSendMs = SystemClock.uptimeMillis()
          sendCommand(RemoteCommand(kind = "volume-scrub", dx = target.toDouble()))
        }
      }
    }
  }

  fun sendSeekScrub(delta: Double, mode: Int) {
    if (_manuallyDisconnected.value) return
    if (udpClient.send(UdpPointerProtocol.OP_SEEK_SCRUB, delta.toFloat(), mode.toFloat())) return
    sendCommand(RemoteCommand(kind = "seek-scrub", dx = delta, dy = mode.toDouble()))
  }

  fun sendDockSwipe(offset: Double, axis: Int, phase: Int) {
    if (_manuallyDisconnected.value) return
    if (phase == 4) focusMutationVersion.incrementAndGet()
    val packed = (axis * 10 + phase).toFloat()
    if (udpClient.send(UdpPointerProtocol.OP_DOCK_SWIPE, offset.toFloat(), packed)) return
    sendCommand(RemoteCommand(kind = "dock-swipe", dx = offset, dy = packed.toDouble()))
  }

  fun sendPinchZoom(delta: Double, phase: Int) {
    if (_manuallyDisconnected.value) return
    if (udpClient.send(UdpPointerProtocol.OP_PINCH_ZOOM, delta.toFloat(), phase.toFloat())) return
    sendCommand(RemoteCommand(kind = "pinch-zoom", dx = delta, dy = phase.toDouble()))
  }

  fun setLockedPointerDisplay(displayId: Int) {
    if (_manuallyDisconnected.value) return
    sendCommand(RemoteCommand(kind = "pointer-lock-display", value = displayId.coerceAtLeast(0).toString()))
  }

  fun summonMacDock(displayId: Int) {
    if (_manuallyDisconnected.value) return
    sendCommand(RemoteCommand(kind = "pointer-summon-dock", value = displayId.coerceAtLeast(0).toString()))
  }

  fun sendWindowLayout(preset: String, displayId: Int) {
    if (_manuallyDisconnected.value) return
    sendCommand(RemoteCommand(kind = "window-layout", value = preset, dx = displayId.coerceAtLeast(0).toDouble()))
  }

  fun sendTypeText(
    text: String,
    submit: Boolean = false,
    directKeys: Boolean = false,
    deleteBack: Int = 0,
    shouldSend: (() -> Boolean)? = null,
  ) {
    if (_manuallyDisconnected.value) return
    if (shouldSend != null && !shouldSend()) return
    // Server caps deleteBack per request at 120; chunk large replacements cleanly!
    var remainingDeletes = deleteBack.coerceAtLeast(0)
    while (remainingDeletes > 120) {
      sendCommand(
        RemoteCommand(
          kind = if (directKeys) "type-keys" else "type-text",
          value = "",
          dx = 120.0,
        ),
        shouldSend = shouldSend,
      )
      remainingDeletes -= 120
    }
    sendCommand(
      RemoteCommand(
        kind = if (directKeys) "type-keys" else "type-text",
        value = text,
        dx = if (remainingDeletes > 0) remainingDeletes.toDouble() else null,
        submit = if (submit) true else null,
      ),
      shouldSend = shouldSend,
    )
  }

  fun sendKey(combo: String, shouldSend: (() -> Boolean)? = null) {
    if (_manuallyDisconnected.value) return
    sendCommand(RemoteCommand(kind = "key", value = combo), shouldSend = shouldSend)
  }

  private fun isPassiveCommand(command: RemoteCommand): Boolean = when (command.kind) {
    "pointer-abs" -> command.value == "move"
    "volume-scrub", "seek-scrub", "pinch-zoom", "pointer-lock-display", "pointer-smooth", "pointer-start" -> true
    "dock-swipe" -> command.value.isEmpty() && ((command.dy?.toInt() ?: -1) % 10) != 4
    else -> false
  }

  fun sendCommand(
    command: RemoteCommand,
    shouldSend: (() -> Boolean)? = null,
    isInternalPaste: Boolean = false,
  ) {
    if (_manuallyDisconnected.value) return
    if (shouldSend != null && !shouldSend()) return
    if (command.kind == "quit" || command.kind == "sleep" || command.kind == "lock" ||
      command.kind == "lock-screen" || command.kind == "display-sleep" ||
      (command.kind == "keep-awake" && command.value == "false")
    ) {
      releaseClamshellKeepalive()
    }
    if ((command.kind == "pointer-click" || command.kind == "pointer-abs") &&
      isExtendedMouseButton(command.value) && !supportsExtendedMouseButtons
    ) {
      return
    }
    if (!isInternalPaste && !isPassiveCommand(command)) {
      focusMutationVersion.incrementAndGet()
    }
    val wireCommand = if (!supportsExtendedMouseButtons && command.seq != null) {
      command.copy(seq = null)
    } else {
      command
    }
    val socket = ws
    // Preserve strict FIFO ordering: only use WS directly when no earlier HTTP fallback commands are still draining!
    if (socket != null && _connected.value && pendingHttpCount.get() == 0) {
      val payload = LoungeJson.encodeToString(WsCommandPayload(type = "command", command = wireCommand))
      if (socket.send(payload)) return
    }
    val snap = captureTargetSnapshot() ?: return
    // Cap backlog ONLY for continuous mid-gesture high-rate updates; NEVER drop start/end/click/key/drag-end!
    val isDisposableHighRate = when (wireCommand.kind) {
      "pointer-abs" -> wireCommand.value == "move"
      "volume-scrub" -> true
      "seek-scrub" -> (wireCommand.dy?.toInt() ?: -1) == 0 // preview only (keep commit=1 & cancel=2)
      "dock-swipe" -> ((wireCommand.dy?.toInt() ?: -1) % 10) == 2 // changed only (keep began=1, ended=4, cancelled=8)
      "pinch-zoom" -> (wireCommand.dy?.toInt() ?: -1) == 2 // changed only (keep began=1, ended=4, cancelled=8)
      else -> false
    }
    if (isDisposableHighRate && pendingHttpCount.get() >= 16) return
    pendingHttpCount.incrementAndGet()
    if (!httpCommandQueue.trySend(QueuedHttpCommand(snapshot = snap, command = wireCommand, shouldSend = shouldSend)).isSuccess) {
      pendingHttpCount.decrementAndGet()
    }
  }

  private suspend fun executeHttpCommand(snap: TargetSnapshot, command: RemoteCommand) {
    if (!EndpointUrlBuilder.isValidToken(snap.token)) return
    val url = EndpointUrlBuilder.buildHttpUrl(snap.host, snap.port, listOf("api", "command")) ?: return
    val body = LoungeJson.encodeToString(command).toRequestBody(JSON_MEDIA)
    runCatching {
      val req = Request.Builder()
        .url(url)
        .header("Authorization", "Bearer ${snap.token}")
        .post(body)
        .build()
      httpClient.newCall(req).execute().use { resp ->
        if (snap.sessionGen != sessionGen.get() || _manuallyDisconnected.value) return@use
        val raw = resp.body?.string().orEmpty()
        if (!resp.isSuccessful) {
          withContext(Dispatchers.Main.immediate) {
            if (snap.sessionGen == sessionGen.get()) {
              showToast(raw.trim().ifEmpty { "操作失败 (${resp.code})" })
            }
          }
          return@use
        }
        val updated = runCatching { LoungeJson.decodeFromString<TVState>(raw) }.getOrNull()
        if (updated != null && updated.sources.isNotEmpty()) {
          withContext(Dispatchers.Main.immediate) {
            if (snap.sessionGen == sessionGen.get() && !_manuallyDisconnected.value) {
              _state.value = updated
            }
          }
        }
      }
    }
  }

  // MARK: - Running Mac Apps & Clipboard Sync

  @Serializable
  private data class AppsResponse(val apps: List<MacRunningApp> = emptyList())

  @Serializable
  private data class ActivateAppRequest(val pid: Int, val bundleId: String, val displayId: Int? = null)

  @Serializable
  private data class ClipboardPayload(val text: String = "")

  fun fetchRunningApps() {
    val snap = captureTargetSnapshot() ?: return
    scope.launch {
      val apps = withContext(Dispatchers.IO) {
        if (!EndpointUrlBuilder.isValidToken(snap.token)) return@withContext null
        val url = EndpointUrlBuilder.buildHttpUrl(snap.host, snap.port, listOf("api", "apps")) ?: return@withContext null
        runCatching {
          val req = Request.Builder()
            .url(url)
            .header("Authorization", "Bearer ${snap.token}")
            .get()
            .build()
          httpClient.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return@use null
            LoungeJson.decodeFromString<AppsResponse>(resp.body?.string().orEmpty()).apps
          }
        }.getOrNull()
      }
      if (snap.sessionGen == sessionGen.get() && !_manuallyDisconnected.value && apps != null && apps != _runningApps.value) {
        _runningApps.value = apps
      }
    }
  }

  fun activateRunningApp(app: MacRunningApp, moveToDisplayId: Int? = null) {
    val snap = captureTargetSnapshot() ?: return
    focusMutationVersion.incrementAndGet()
    scope.launch {
      val ok = withContext(Dispatchers.IO) {
        if (!EndpointUrlBuilder.isValidToken(snap.token)) return@withContext false
        val url = EndpointUrlBuilder.buildHttpUrl(snap.host, snap.port, listOf("api", "apps", "activate"))
          ?: return@withContext false
        val body = LoungeJson.encodeToString(
          ActivateAppRequest(pid = app.pid, bundleId = app.bundleId, displayId = moveToDisplayId),
        ).toRequestBody(JSON_MEDIA)
        runCatching {
          val req = Request.Builder()
            .url(url)
            .header("Authorization", "Bearer ${snap.token}")
            .post(body)
            .build()
          httpClient.newCall(req).execute().use { it.isSuccessful }
        }.getOrDefault(false)
      }
      if (snap.sessionGen != sessionGen.get() || _manuallyDisconnected.value) return@launch
      if (ok) {
        if (moveToDisplayId != null) showToast("已将「${app.name}」移至当前屏")
        fetchRunningApps()
      } else {
        showToast("切换应用失败")
      }
    }
  }

  fun pullMacClipboardToPhone() {
    val snap = captureTargetSnapshot() ?: run {
      if (_manuallyDisconnected.value) showToast("当前已断开连接")
      return
    }
    scope.launch {
      val text = withContext(Dispatchers.IO) {
        if (!EndpointUrlBuilder.isValidToken(snap.token)) return@withContext null
        val url = EndpointUrlBuilder.buildHttpUrl(snap.host, snap.port, listOf("api", "clipboard")) ?: return@withContext null
        runCatching {
          val req = Request.Builder()
            .url(url)
            .header("Authorization", "Bearer ${snap.token}")
            .get()
            .build()
          httpClient.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return@use null
            LoungeJson.decodeFromString<ClipboardPayload>(resp.body?.string().orEmpty()).text
          }
        }.getOrNull()
      }
      if (snap.sessionGen != sessionGen.get() || _manuallyDisconnected.value) return@launch
      if (text == null) {
        showToast("读取 Mac 剪贴板失败")
        return@launch
      }
      if (text.isEmpty()) {
        showToast("Mac 剪贴板为空")
        return@launch
      }
      val cm = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
      cm?.setPrimaryClip(ClipData.newPlainText("Mac Clipboard", text))
      showToast("已复制到本机剪贴板")
    }
  }

  fun pushPhoneClipboardToMac(
    andPaste: Boolean = false,
    shouldPaste: () -> Boolean = { true },
    onDidPaste: () -> Unit = {},
  ) {
    val snap = captureTargetSnapshot() ?: run {
      if (_manuallyDisconnected.value) showToast("当前已断开连接")
      return
    }
    val cm = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
    val clipText = cm?.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(appContext)?.toString().orEmpty()
    if (clipText.isEmpty()) {
      showToast("本机剪贴板为空")
      return
    }
    val pasteStartFocusVer = focusMutationVersion.get()
    scope.launch {
      val ok = withContext(Dispatchers.IO) {
        if (!EndpointUrlBuilder.isValidToken(snap.token)) return@withContext false
        val url = EndpointUrlBuilder.buildHttpUrl(snap.host, snap.port, listOf("api", "clipboard"))
          ?: return@withContext false
        val body = LoungeJson.encodeToString(ClipboardPayload(clipText)).toRequestBody(JSON_MEDIA)
        runCatching {
          val req = Request.Builder()
            .url(url)
            .header("Authorization", "Bearer ${snap.token}")
            .post(body)
            .build()
          httpClient.newCall(req).execute().use { it.isSuccessful }
        }.getOrDefault(false)
      }
      if (snap.sessionGen != sessionGen.get() || _manuallyDisconnected.value) return@launch
      if (ok && andPaste) {
        delay(80)
        val effectivePasteGate = {
          snap.sessionGen == sessionGen.get() &&
            !_manuallyDisconnected.value &&
            focusMutationVersion.get() == pasteStartFocusVer &&
            shouldPaste()
        }
        if (effectivePasteGate()) {
          onDidPaste()
          sendCommand(
            RemoteCommand(kind = "key", value = "cmd+v"),
            shouldSend = effectivePasteGate,
            isInternalPaste = true,
          )
          showToast("已发送并粘贴到 Mac (⌘V)")
        } else if (snap.sessionGen == sessionGen.get() && !_manuallyDisconnected.value) {
          showToast("已发送到 Mac 剪贴板（焦点已变化，未自动粘贴）")
        }
      } else {
        showToast(if (ok) "已发送到 Mac 剪贴板" else "发送剪贴板失败")
      }
    }
  }

  fun shutdown() {
    sessionGen.incrementAndGet()
    unlockTargetVersion.incrementAndGet()
    releaseClamshellKeepalive()
    disconnectInternal(clearReconnect = true)
    httpCommandQueue.close()
    udpClient.shutdown()
    discovery.shutdown()
    scope.cancel()
  }

  companion object {
    private val JSON_MEDIA = "application/json; charset=utf-8".toMediaType()
    private const val CLAMSHELL_BACKGROUND_GRACE_MS = 30_000L
  }
}
