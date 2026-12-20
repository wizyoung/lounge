package com.lounge.remote.ui

import android.app.Activity
import android.content.pm.ActivityInfo
import android.os.SystemClock
import android.view.HapticFeedbackConstants
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.WindowManager
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.rounded.OpenInNew
import androidx.compose.material.icons.automirrored.rounded.ViewQuilt
import androidx.compose.material.icons.rounded.AdsClick
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.CloseFullscreen
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.Headphones
import androidx.compose.material.icons.rounded.Keyboard
import androidx.compose.material.icons.rounded.KeyboardArrowDown
import androidx.compose.material.icons.rounded.KeyboardArrowUp
import androidx.compose.material.icons.rounded.KeyboardCommandKey
import androidx.compose.material.icons.rounded.KeyboardHide
import androidx.compose.material.icons.rounded.LockOpen
import androidx.compose.material.icons.rounded.MoreHoriz
import androidx.compose.material.icons.rounded.Mouse
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material.icons.rounded.ViewCarousel
import androidx.compose.material.icons.rounded.VisibilityOff
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.changedToUp
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.lounge.remote.data.MacRunningApp
import com.lounge.remote.data.RemoteCommand
import com.lounge.remote.data.SavedMacProfile
import com.lounge.remote.data.ScreenControlMode
import com.lounge.remote.data.StreamDisplayInfo
import com.lounge.remote.data.StreamQuality
import com.lounge.remote.stream.DisplayFrameRect
import com.lounge.remote.stream.ScreenStreamStatus
import com.lounge.remote.stream.StreamLiveStats
import com.lounge.remote.stream.VideoDimensions
import com.lounge.remote.ui.theme.LoungeColors
import com.lounge.remote.ui.theme.parseHexColor
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Fullscreen iOS-parity Mac Screen Share experience tuned for foldable & standard Android devices:
 * - Isolated 1Hz telemetry & 120Hz cursor draw-phase reads (ZERO parent recomposition during video streaming!)
 * - Full-window orientation detection BEFORE `imePadding()` + single-slot `BasicTextField` (IME NEVER flashes/dismisses!)
 * - Smart keyboard viewport auto-framing & auto-restore around cursor position
 * - Full iOS gesture parity: 0.38s smart long-press (slide = drag/select text even while zoomed, lift = right-click),
 *   1x exact-touchdown direct drag, Trackpad double-tap-drag + long-press-drag, edge auto-pan, touch ripples,
 *   2-finger smart scroll/pinch, 3-finger DockSwipe
 * - Floating Running Apps popover with real Mac app icons, full 11-preset Window Layout menu, and complete More controls.
 */
@Composable
fun ScreenShareScreen(
  viewModel: AppViewModel,
  initialAudioEnabled: Boolean,
  onExit: () -> Unit,
) {
  val remote = viewModel.remote
  val stream = viewModel.screenStream

  val status by stream.status.collectAsState()
  val inputReady by stream.inputReady.collectAsState()
  val visualEpoch by stream.visualEpoch.collectAsState()
  val videoSize by stream.videoSize.collectAsState()
  val displayFrame by stream.displayFrame.collectAsState()
  val activeDisplayId by stream.activeDisplayId.collectAsState()
  val displays by stream.displays.collectAsState()
  val codecLabel by stream.codecLabel.collectAsState()
  val quality by stream.quality.collectAsState()
  val audioEnabled by stream.audioEnabled.collectAsState()
  val privacyEnabled by stream.privacyEnabled.collectAsState()
  val virtualActive by stream.virtualDisplayActive.collectAsState()
  val virtualDisplayId by stream.virtualDisplayId.collectAsState()
  val virtualRequested by stream.virtualDisplayRequested.collectAsState()
  val virtualNotice by stream.virtualDisplayNotice.collectAsState()

  val tvState by remote.state.collectAsState()
  val runningApps by remote.runningApps.collectAsState()
  val toast by remote.toast.collectAsState()
  val sensitivity by remote.trackpadSensitivity.collectAsState()
  val activeTransport by remote.activeTransport.collectAsState()
  val activeHost by remote.activeHost.collectAsState()
  val localCursorEnabled by viewModel.localCursorEnabled.collectAsState()
  val mouseDockMode by viewModel.mouseDockMode.collectAsState()
  val virtualDefault by viewModel.virtualDisplayDefault.collectAsState()
  val preferredQuality by viewModel.preferredQuality.collectAsState()
  val controlMode by viewModel.controlMode.collectAsState()

  val accentColor = remember(tvState.activeSource?.color) { parseHexColor(tvState.activeSource?.color) }
  val view = LocalView.current
  val density = LocalDensity.current
  val scope = rememberCoroutineScope()

  var hudVisible by remember { mutableStateOf(true) }
  var showStatsCard by remember { mutableStateOf(false) }
  var showRunningAppsTray by remember { mutableStateOf(false) }
  var showBatchKeyboardSheet by remember { mutableStateOf(false) }
  var showUnlockSheet by remember { mutableStateOf(false) }
  var batchSheetEpoch by remember { mutableLongStateOf(-1L) }
  var inlineKeyboardActive by remember { mutableStateOf(false) }
  var keyboardResetNonce by remember { mutableLongStateOf(0L) }
  // Monotonic focus/window interaction version (thread-safe AtomicLong for IO queue worker checks)
  val focusVersion = remember { AtomicLong(0L) }

  var zoomScale by remember { mutableFloatStateOf(1f) }
  var panX by remember { mutableFloatStateOf(0f) }
  var panY by remember { mutableFloatStateOf(0f) }

  // Isolated state for 120Hz cursor tracking (read ONLY in LocalCursorOverlay's draw phase & gesture lambdas!)
  val cursorNormState = remember { mutableStateOf(Offset(0.5f, 0.5f)) }
  var externalPointerActive by remember { mutableStateOf(false) }
  var directCursorAlpha by remember { mutableFloatStateOf(0f) }
  var cursorFadeJob by remember { mutableStateOf<Job?>(null) }
  var rippleSeq by remember { mutableLongStateOf(0L) }
  var activeRipple by remember { mutableStateOf<TouchRippleEvent?>(null) }

  // Pre-keyboard zoom/pan snapshot for smart viewport auto-framing & auto-restore
  var savedPreKbZoom by remember { mutableStateOf<Float?>(null) }
  var savedPreKbPan by remember { mutableStateOf<Offset?>(null) }
  var kbFramedApplied by remember { mutableStateOf(false) }

  // Edge auto-pan state when dragging/moving near edge while zoomed (non-Snapshot holder avoids composition invalidation)
  var edgePanActive by remember { mutableStateOf(false) }
  val edgePanMetrics = remember {
    object {
      var stageW = 1f
      var stageH = 1f
      var fitRect = Rect.Zero
    }
  }

  var dockOffsetX by remember { mutableFloatStateOf(0f) }
  var dockOffsetY by remember { mutableFloatStateOf(0f) }
  var stageWidthDp by remember { mutableFloatStateOf(0f) }
  var stageHeightDp by remember { mutableFloatStateOf(0f) }
  var hasStartedStream by remember { mutableStateOf(false) }

  var stickyCtrl by remember { mutableStateOf(false) }
  var stickyOpt by remember { mutableStateOf(false) }
  var stickyShift by remember { mutableStateOf(false) }
  var stickyCmd by remember { mutableStateOf(false) }

  fun clearStickyModifiers() {
    stickyCtrl = false
    stickyOpt = false
    stickyShift = false
    stickyCmd = false
  }

  fun bumpKeyboardSyncReset() {
    focusVersion.incrementAndGet()
    if (inlineKeyboardActive) {
      keyboardResetNonce += 1L
    }
  }

  fun sendKeyWithSticky(keyName: String) {
    if (!inputReady) return
    val sendEpoch = stream.visualEpoch.value
    val gate = { stream.inputReady.value && stream.visualEpoch.value == sendEpoch }
    val mods = buildList {
      if (stickyCtrl) add("ctrl")
      if (stickyOpt) add("opt")
      if (stickyShift) add("shift")
      if (stickyCmd) add("cmd")
    }
    if (mods.isEmpty()) {
      remote.sendKey(keyName, shouldSend = gate)
    } else {
      remote.sendKey((mods + keyName).joinToString("+"), shouldSend = gate)
      clearStickyModifiers()
    }
  }

  fun emitTouchRipple(screenPosPx: Offset, color: Color) {
    rippleSeq += 1L
    activeRipple = TouchRippleEvent(id = rippleSeq, screenPosPx = screenPosPx, color = color)
  }

  val isStreaming = status is ScreenStreamStatus.Streaming
  val isMouseDockVisible = !inlineKeyboardActive && inputReady && when (mouseDockMode) {
    "always" -> true
    "off" -> false
    else -> controlMode == ScreenControlMode.TRACKPAD
  }
  val shouldPersistCursor = controlMode == ScreenControlMode.TRACKPAD || isMouseDockVisible || externalPointerActive

  fun pulseDirectCursor(holdOpen: Boolean) {
    if (shouldPersistCursor) {
      cursorFadeJob?.cancel()
      directCursorAlpha = 1f
      return
    }
    cursorFadeJob?.cancel()
    if (inlineKeyboardActive && !holdOpen) {
      directCursorAlpha = 0f
      return
    }
    directCursorAlpha = 1f
    if (!holdOpen) {
      cursorFadeJob = scope.launch {
        delay(1350)
        if (!shouldPersistCursor) {
          directCursorAlpha = 0f
        }
      }
    }
  }

  LaunchedEffect(shouldPersistCursor, inlineKeyboardActive) {
    cursorFadeJob?.cancel()
    directCursorAlpha = if (shouldPersistCursor) 1f else 0f
  }

  // Smooth 60fps zoomed-edge auto-pan while dragging / moving cursor near viewport edges (matches iOS CADisplayLink).
  // Strictly gated in Trackpad mode on `isServerCursorHiddenNow()` so relative-move mode (local cursor OFF)
  // NEVER warps Mac's cursor to a stale `cursorNormState` coordinate!
  LaunchedEffect(edgePanActive, zoomScale > 1.03f, controlMode) {
    if (!edgePanActive || zoomScale <= 1.03f) return@LaunchedEffect
    var lastAbsSendMs = 0L
    while (isActive && edgePanActive && zoomScale > 1.03f) {
      delay(16L)
      if (!inputReady) continue
      if (controlMode == ScreenControlMode.TRACKPAD && !stream.cursorState.value.serverCursorHidden) continue
      val w = edgePanMetrics.stageW
      val h = edgePanMetrics.stageH
      val fit = edgePanMetrics.fitRect
      if (w <= 80f || h <= 80f) continue
      val norm = cursorNormState.value
      val curScreen = ScreenGeometry.normalizedToScreenPoint(norm.x, norm.y, w, h, fit, zoomScale, panX, panY)
      val margin = min(with(density) { 40.dp.toPx() }, min(w, h) * 0.14f)
      val maxStep = with(density) { 340.dp.toPx() } * 0.016f
      var dxPan = 0f
      var dyPan = 0f
      if (curScreen.x < margin) {
        val t = ((margin - curScreen.x) / margin).coerceIn(0f, 1f)
        dxPan = (0.22f + 0.78f * t * t) * maxStep
      } else if (curScreen.x > w - margin) {
        val t = ((curScreen.x - (w - margin)) / margin).coerceIn(0f, 1f)
        dxPan = -(0.22f + 0.78f * t * t) * maxStep
      }
      if (curScreen.y < margin) {
        val t = ((margin - curScreen.y) / margin).coerceIn(0f, 1f)
        dyPan = (0.22f + 0.78f * t * t) * maxStep
      } else if (curScreen.y > h - margin) {
        val t = ((curScreen.y - (h - margin)) / margin).coerceIn(0f, 1f)
        dyPan = -(0.22f + 0.78f * t * t) * maxStep
      }
      if (dxPan == 0f && dyPan == 0f) continue
      val nextPan = ScreenGeometry.clampPan(panX + dxPan, panY + dyPan, w, h, fit, zoomScale)
      val appliedX = nextPan.x - panX
      val appliedY = nextPan.y - panY
      if (abs(appliedX) < 0.1f && abs(appliedY) < 0.1f) continue
      panX = nextPan.x
      panY = nextPan.y
      val scaledW = fit.width * zoomScale
      val scaledH = fit.height * zoomScale
      val nextNorm = Offset(
        x = (norm.x - appliedX / scaledW.coerceAtLeast(1f)).coerceIn(0f, 1f),
        y = (norm.y - appliedY / scaledH.coerceAtLeast(1f)).coerceIn(0f, 1f),
      )
      if (nextNorm != norm) {
        cursorNormState.value = nextNorm
        val nowMs = SystemClock.uptimeMillis()
        if (nowMs - lastAbsSendMs >= 8L && inputReady) {
          lastAbsSendMs = nowMs
          val (mx, my) = ScreenGeometry.normalizedToMacQuartz(nextNorm.x, nextNorm.y, displayFrame)
          remote.sendPointerAbsHover(mx, my)
        }
      }
    }
  }

  // Keep screen awake & hide status/nav bars cleanly; restore orientation & bars on exit
  DisposableEffect(Unit) {
    val activity = view.context as? Activity
    val window = activity?.window
    window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    val insetsController = window?.let { WindowCompat.getInsetsController(it, view) }
    insetsController?.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
    insetsController?.hide(WindowInsetsCompat.Type.systemBars())

    onDispose {
      cursorFadeJob?.cancel()
      window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
      insetsController?.show(WindowInsetsCompat.Type.systemBars())
      activity?.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
      remote.setLockedPointerDisplay(0)
      stream.stop()
    }
  }

  BackHandler {
    when {
      showUnlockSheet -> showUnlockSheet = false
      inlineKeyboardActive -> {
        clearStickyModifiers()
        inlineKeyboardActive = false
      }
      showRunningAppsTray -> showRunningAppsTray = false
      else -> onExit()
    }
  }

  // Start stream once initial stage dimensions settle
  LaunchedEffect(stageWidthDp > 100f && stageHeightDp > 100f) {
    if (hasStartedStream || stageWidthDp <= 100f || stageHeightDp <= 100f) return@LaunchedEffect
    hasStartedStream = true
    val profile = remote.activeProfile ?: return@LaunchedEffect
    val fallbackRaw = profile.allHosts.firstOrNull().orEmpty()
    val (fallbackHost, fallbackPort) = SavedMacProfile.splitHostPort(fallbackRaw, profile.tcpPort)
    val host = remote.activeHost.value.ifBlank { fallbackHost }
    val port = remote.activePort.value.takeIf { it in 1..65535 } ?: fallbackPort
    val (vw, vh) = ScreenGeometry.computeVirtualLogicalSize(stageWidthDp, stageHeightDp)
    val initialDisplayId = tvState.displays.firstOrNull { it.internalDisplay }?.id?.toInt()
      ?: tvState.displayId.toInt()
    stream.start(
      host = host,
      port = port,
      token = profile.token,
      displayId = initialDisplayId,
      quality = preferredQuality,
      audio = initialAudioEnabled,
      audioOnly = false,
      hideCursor = localCursorEnabled,
      virtualDisplay = virtualDefault,
      virtualLogicalWidth = vw,
      virtualLogicalHeight = vh,
    )
    remote.fetchRunningApps()
  }

  // Dynamically resize Mac Virtual Display on fold/unfold or rotation (debounced 380ms, ignored during IME)
  LaunchedEffect(stageWidthDp.roundToInt(), stageHeightDp.roundToInt(), virtualRequested, inlineKeyboardActive) {
    if (!hasStartedStream || !virtualRequested || inlineKeyboardActive) return@LaunchedEffect
    if (stageWidthDp < 150f || stageHeightDp < 150f) return@LaunchedEffect
    delay(380)
    val (vw, vh) = ScreenGeometry.computeVirtualLogicalSize(stageWidthDp, stageHeightDp)
    stream.updateVirtualDisplaySize(vw, vh)
  }

  LaunchedEffect(activeDisplayId, displayFrame, inputReady) {
    if (inputReady && activeDisplayId > 0) {
      remote.setLockedPointerDisplay(activeDisplayId)
    }
  }

  LaunchedEffect(inputReady, visualEpoch, activeDisplayId) {
    focusVersion.incrementAndGet()
    if (showBatchKeyboardSheet && (!inputReady || visualEpoch != batchSheetEpoch)) {
      showBatchKeyboardSheet = false
    }
    if (inlineKeyboardActive) {
      keyboardResetNonce += 1L
    }
  }

  LaunchedEffect(localCursorEnabled) {
    stream.setHideCursorEnabled(localCursorEnabled)
  }

  LaunchedEffect(virtualNotice) {
    val msg = virtualNotice
    if (!msg.isNullOrBlank()) {
      remote.showToast(msg)
      stream.clearVirtualNotice()
    }
  }

  LaunchedEffect(isStreaming) {
    while (isStreaming) {
      remote.fetchRunningApps()
      delay(4_000)
    }
  }

  fun isServerCursorHiddenNow(): Boolean = stream.cursorState.value.serverCursorHidden

  fun applyRelativeCursorDelta(dxPts: Double, dyPts: Double) {
    if (!inputReady) return
    val frame = displayFrame
    val fw = frame.width.coerceAtLeast(320.0)
    val fh = frame.height.coerceAtLeast(240.0)
    if (isServerCursorHiddenNow()) {
      val cur = cursorNormState.value
      val nextU = (cur.x + (dxPts / fw).toFloat()).coerceIn(0f, 1f)
      val nextV = (cur.y + (dyPts / fh).toFloat()).coerceIn(0f, 1f)
      cursorNormState.value = Offset(nextU, nextV)
      val (mx, my) = ScreenGeometry.normalizedToMacQuartz(nextU, nextV, frame)
      remote.sendPointerAbsHover(mx, my)
    } else {
      remote.sendPointerMove(dxPts, dyPts)
    }
  }

  fun sendCurrentClick(button: String) {
    if (!inputReady) return
    bumpKeyboardSyncReset()
    if (isServerCursorHiddenNow()) {
      val cur = cursorNormState.value
      val (mx, my) = ScreenGeometry.normalizedToMacQuartz(cur.x, cur.y, displayFrame)
      remote.sendPointerAbs(mx, my, button)
    } else {
      remote.sendPointerClick(button)
    }
  }

  fun sendCurrentDragStart() {
    if (!inputReady) return
    bumpKeyboardSyncReset()
    if (isServerCursorHiddenNow()) {
      val cur = cursorNormState.value
      val (mx, my) = ScreenGeometry.normalizedToMacQuartz(cur.x, cur.y, displayFrame)
      remote.sendPointerAbs(mx, my, "drag-start")
    } else {
      remote.sendPointerDragStart()
    }
  }

  fun sendCurrentDragEnd() {
    bumpKeyboardSyncReset()
    if (isServerCursorHiddenNow()) {
      val cur = cursorNormState.value
      val (mx, my) = ScreenGeometry.normalizedToMacQuartz(cur.x, cur.y, displayFrame)
      remote.sendPointerAbs(mx, my, "drag-end")
    } else {
      remote.sendPointerDragEnd()
    }
  }

  fun openInlineKeyboard() {
    if (!inputReady) return
    showStatsCard = false
    showRunningAppsTray = false
    if (!inlineKeyboardActive) {
      savedPreKbZoom = zoomScale
      savedPreKbPan = Offset(panX, panY)
      kbFramedApplied = false
      inlineKeyboardActive = true
    }
  }

  fun closeInlineKeyboard() {
    clearStickyModifiers()
    inlineKeyboardActive = false
    val preZoom = savedPreKbZoom
    val prePan = savedPreKbPan
    savedPreKbZoom = null
    savedPreKbPan = null
    kbFramedApplied = false
    if (preZoom != null) {
      zoomScale = preZoom
      panX = prePan?.x ?: 0f
      panY = prePan?.y ?: 0f
    }
  }

  fun toggleOrientation() {
    val activity = view.context as? Activity ?: return
    val currentlyLand = view.getWidth() > view.getHeight()
    activity.requestedOrientation = if (currentlyLand) {
      ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
    } else {
      ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
    }
  }

  val activeRunningApp = remember(runningApps) {
    runningApps.firstOrNull { it.active } ?: runningApps.firstOrNull()
  }

  // CRITICAL: Measure FULL window aspect ratio BEFORE `.imePadding()` so opening the keyboard
  // NEVER flips `isLandscapeRails` (which previously disposed & recreated BasicTextField and instantly collapsed the IME!).
  BoxWithConstraints(
    modifier = Modifier
      .fillMaxSize()
      .background(LoungeColors.StageBlack),
  ) {
    val isLandscapeRails = maxWidth > maxHeight * 1.18f

    Box(
      modifier = Modifier
        .fillMaxSize()
        .imePadding(),
    ) {
      val topBarPad = if (!isLandscapeRails && hudVisible) 48.dp else 0.dp
      val bottomBarPad = when {
        inlineKeyboardActive -> if (isLandscapeRails) 46.dp else 88.dp
        !isLandscapeRails && hudVisible -> 52.dp
        else -> 0.dp
      }
      val sideRailPad = if (isLandscapeRails && hudVisible && !inlineKeyboardActive) 50.dp else 0.dp

      // 1. PERSISTENT VIDEO STAGE (SurfaceView NEVER leaves its composition slot on fold/unfold/rotate/IME!)
      BoxWithConstraints(
        modifier = Modifier
          .fillMaxSize()
          .padding(start = sideRailPad, end = sideRailPad, top = topBarPad, bottom = bottomBarPad),
      ) {
        val stageW = constraints.maxWidth.toFloat().coerceAtLeast(1f)
        val stageH = constraints.maxHeight.toFloat().coerceAtLeast(1f)
        val curStageWDp = maxWidth.value
        val curStageHDp = maxHeight.value
        val imeBottomPx = WindowInsets.ime.getBottom(density)

        val fitRect = ScreenGeometry.computeVideoFitRect(stageW, stageH, videoSize.aspectRatio)
        SideEffect {
          edgePanMetrics.stageW = stageW
          edgePanMetrics.stageH = stageH
          edgePanMetrics.fitRect = fitRect
        }

        LaunchedEffect(curStageWDp, curStageHDp, imeBottomPx, inlineKeyboardActive) {
          if (imeBottomPx == 0 && !inlineKeyboardActive) {
            stageWidthDp = curStageWDp
            stageHeightDp = curStageHDp
          } else if (stageWidthDp <= 10f) {
            stageWidthDp = curStageWDp
            stageHeightDp = curStageHDp
          }
        }

        // Smart Keyboard Viewport Auto-Framing (matches iOS `layoutVideoBaseFrameForKeyboard`):
        // Frames the visible Mac desktop cleanly around `cursorNorm` once the IME shrinks the viewport!
        LaunchedEffect(inlineKeyboardActive, imeBottomPx > 0, stageW.roundToInt(), stageH.roundToInt()) {
          if (inlineKeyboardActive && imeBottomPx > 0 && !kbFramedApplied && stageW > 100f && stageH > 80f) {
            kbFramedApplied = true
            val preScale = savedPreKbZoom ?: 1f
            val widthFillScale = if (fitRect.width > 1f) (stageW / fitRect.width).coerceIn(1f, 2.2f) else 1f
            val targetScale = max(preScale, widthFillScale).coerceAtMost(4.5f)
            val curNorm = cursorNormState.value
            val anchorFracY = when {
              curNorm.y < 0.35f -> 0.35f
              curNorm.y > 0.65f -> 0.62f
              else -> 0.50f
            }
            val scaledW = fitRect.width * targetScale
            val scaledH = fitRect.height * targetScale
            val desiredPanX = (0.5f - curNorm.x) * scaledW
            val desiredPanY = (stageH * (anchorFracY - 0.5f)) + (0.5f - curNorm.y) * scaledH
            val clamped = ScreenGeometry.clampPan(desiredPanX, desiredPanY, stageW, stageH, fitRect, targetScale)
            zoomScale = targetScale
            panX = clamped.x
            panY = clamped.y
          }
        }

        val clampedPan = ScreenGeometry.clampPan(panX, panY, stageW, stageH, fitRect, zoomScale)
        LaunchedEffect(stageW, stageH, fitRect, zoomScale) {
          val settled = ScreenGeometry.clampPan(panX, panY, stageW, stageH, fitRect, zoomScale)
          if (settled.x != panX || settled.y != panY) {
            panX = settled.x
            panY = settled.y
          }
        }

        val latestFitRect by rememberUpdatedState(fitRect)
        val latestStageW by rememberUpdatedState(stageW)
        val latestStageH by rememberUpdatedState(stageH)
        val latestControlMode by rememberUpdatedState(controlMode)
        val latestDisplayFrame by rememberUpdatedState(displayFrame)
        val latestSens by rememberUpdatedState(sensitivity.toDouble())
        val latestInputReady by rememberUpdatedState(inputReady)
        val latestAccent by rememberUpdatedState(accentColor)

        Box(
          modifier = Modifier
            .fillMaxSize()
            .graphicsLayer {
              scaleX = zoomScale
              scaleY = zoomScale
              translationX = clampedPan.x
              translationY = clampedPan.y
            },
          contentAlignment = Alignment.Center,
        ) {
          val fitWidthDp = with(density) { fitRect.width.toDp() }
          val fitHeightDp = with(density) { fitRect.height.toDp() }

          AndroidView(
            factory = { ctx ->
              SurfaceView(ctx).apply {
                holder.addCallback(
                  object : SurfaceHolder.Callback {
                    override fun surfaceCreated(holder: SurfaceHolder) {
                      stream.attachSurface(holder.surface)
                    }

                    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                      stream.attachSurface(holder.surface)
                    }

                    override fun surfaceDestroyed(holder: SurfaceHolder) {
                      stream.detachSurfaceSynchronously(holder.surface)
                    }
                  },
                )
              }
            },
            modifier = Modifier
              .width(fitWidthDp.coerceAtLeast(1.dp))
              .height(fitHeightDp.coerceAtLeast(1.dp)),
          )
        }

        // Full-stage iOS-parity touch & pointer interaction layer
        // Bound to (activeDisplayId, displayFrame, inputReady, controlMode, visualEpoch) so display switches,
        // stream transitions, or mode changes immediately cancel any pending motionless long-press or drag cleanly!
        Box(
          modifier = Modifier
            .fillMaxSize()
            .pointerInput(activeDisplayId, displayFrame, inputReady, controlMode, visualEpoch) {
              val pxPerDp = density.density.toDouble().coerceAtLeast(1.0)
              var lastTrackpadTapUpMs = 0L

              awaitEachGesture {
                val first = awaitFirstDown(requireUnconsumed = false)
                if (!latestInputReady) {
                  first.consume()
                  return@awaitEachGesture
                }

                val isMousePointer = first.type == PointerType.Mouse
                if (isMousePointer) {
                  externalPointerActive = true
                } else if (first.type == PointerType.Touch || first.type == PointerType.Stylus) {
                  if (externalPointerActive) externalPointerActive = false
                }

                val startMs = SystemClock.uptimeMillis()
                var lastMs = startMs
                val origin = first.position
                var lastPos = first.position
                var maxPointers = 1
                var moved = false
                var smoothSpeed = 0.0
                var gestureEnded = false

                var directDragging = false
                var trackpadDragging = false
                val trackpadDragArmed = latestControlMode == ScreenControlMode.TRACKPAD &&
                  (startMs - lastTrackpadTapUpMs) in 1L..280L

                // Smart 0.38s long-press state (works in BOTH Direct Touch [1x & zoomed] AND Trackpad mode!)
                // Hold 380ms -> haptic arm; then slide -> drag/select text; or lift -> right-click!
                var longPressArmed = false
                var longPressStartedDrag = false
                var longPressAnchor = origin
                var longPressOriginNorm: Offset? = null

                var twoOriginMid = Offset.Zero
                var twoLastMid = Offset.Zero
                var twoOriginDist = 0f
                var twoLastDist = 0f
                var twoMode = 0 // 0=undecided, 1=scroll, 2=pinch
                var pinchStartScale = 1f
                var pinchAnchorVideoNorm = Offset(0.5f, 0.5f)

                var threeOrigin = Offset.Zero
                var threeAxis = 0
                var threeOffset = 0.0
                var threeStartMs = 0L

                var longPressJob: Job? = scope.launch {
                  delay(380L)
                  if (gestureEnded || maxPointers != 1 || moved || directDragging || trackpadDragging || !latestInputReady) {
                    return@launch
                  }
                  if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) {
                    val norm = ScreenGeometry.screenPointToNormalized(
                      origin.x, origin.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                      allowOutside = false,
                    ) ?: return@launch
                    longPressArmed = true
                    longPressAnchor = lastPos
                    longPressOriginNorm = norm
                    cursorNormState.value = norm
                    pulseDirectCursor(holdOpen = true)
                    emitTouchRipple(origin, latestAccent)
                    view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                  } else {
                    longPressArmed = true
                    longPressAnchor = lastPos
                    pulseDirectCursor(holdOpen = true)
                    view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                  }
                }

                fun cancelLongPress() {
                  longPressJob?.cancel()
                  longPressJob = null
                }

                fun endTwoFinger(snapZoom: Boolean) {
                  when (twoMode) {
                    1 -> remote.sendPointerScrollEnd()
                    2 -> if (snapZoom && zoomScale < 1.06f) {
                      zoomScale = 1f
                      panX = 0f
                      panY = 0f
                    }
                  }
                  twoMode = 0
                }

                fun endThreeFinger(cancelled: Boolean) {
                  if (threeAxis == 0) return
                  val axis = threeAxis
                  val offset = threeOffset
                  val elapsed = SystemClock.uptimeMillis() - threeStartMs
                  threeAxis = 0
                  threeOffset = 0.0
                  val quick = !cancelled && elapsed < 300L && abs(offset) >= 0.09
                  val commit = !cancelled && (abs(offset) >= 0.16 || quick)
                  if (commit) {
                    bumpKeyboardSyncReset()
                    val boosted = (if (offset >= 0) 1.0 else -1.0) * max(abs(offset), 0.48)
                    view.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
                    remote.sendDockSwipe(boosted, axis, 4)
                  } else {
                    remote.sendDockSwipe(offset, axis, 8)
                  }
                }

                try {
                  while (true) {
                    val event = awaitPointerEvent()
                    val active = event.changes.filter { it.pressed }
                    val count = active.size
                    val eventCancelled = event.changes.any { it.isConsumed } ||
                      (count == 0 && event.changes.none { it.changedToUp() })
                    if (count > maxPointers) {
                      maxPointers = count
                      cancelLongPress()
                    }

                    if (count == 0 || !latestInputReady || eventCancelled) {
                      gestureEnded = true
                      cancelLongPress()
                      edgePanActive = false
                      val cancelled = !latestInputReady || eventCancelled
                      val elapsed = SystemClock.uptimeMillis() - startMs
                      when {
                        longPressStartedDrag -> {
                          longPressStartedDrag = false
                          longPressArmed = false
                          pulseDirectCursor(holdOpen = false)
                          if (cancelled) {
                            remote.sendPointerDragEnd()
                          } else if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) {
                            val norm = ScreenGeometry.screenPointToNormalized(
                              lastPos.x, lastPos.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                              allowOutside = true,
                            )
                            if (norm != null) {
                              cursorNormState.value = norm
                              val (mx, my) = ScreenGeometry.normalizedToMacQuartz(norm.x, norm.y, latestDisplayFrame)
                              remote.sendPointerAbs(mx, my, "drag-end")
                            } else {
                              remote.sendPointerDragEnd()
                            }
                          } else {
                            sendCurrentDragEnd()
                          }
                        }

                        longPressArmed -> {
                          longPressArmed = false
                          pulseDirectCursor(holdOpen = false)
                          if (!cancelled) {
                            // Long-press and lift without sliding -> intuitive right-click (matches iOS!)
                            view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                            if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) {
                              val norm = longPressOriginNorm
                              if (norm != null) {
                                bumpKeyboardSyncReset()
                                cursorNormState.value = norm
                                emitTouchRipple(origin, LoungeColors.WarningAmber)
                                val (mx, my) = ScreenGeometry.normalizedToMacQuartz(norm.x, norm.y, latestDisplayFrame)
                                remote.sendPointerAbs(mx, my, "right")
                              }
                            } else {
                              sendCurrentClick("right")
                            }
                          }
                        }

                        directDragging -> {
                          directDragging = false
                          pulseDirectCursor(holdOpen = false)
                          if (cancelled) {
                            remote.sendPointerDragEnd()
                          } else {
                            val norm = ScreenGeometry.screenPointToNormalized(
                              lastPos.x, lastPos.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                              allowOutside = true,
                            )
                            if (norm != null) {
                              cursorNormState.value = norm
                              val (mx, my) = ScreenGeometry.normalizedToMacQuartz(norm.x, norm.y, latestDisplayFrame)
                              remote.sendPointerAbs(mx, my, "drag-end")
                            } else {
                              remote.sendPointerDragEnd()
                            }
                          }
                        }

                        trackpadDragging -> {
                          trackpadDragging = false
                          if (cancelled) remote.sendPointerDragEnd() else sendCurrentDragEnd()
                        }

                        threeAxis != 0 -> endThreeFinger(cancelled = cancelled)
                        twoMode != 0 -> endTwoFinger(snapZoom = !cancelled)
                        !cancelled && !moved && elapsed <= 320L -> {
                          if (maxPointers == 1) {
                            if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) {
                              val norm = ScreenGeometry.screenPointToNormalized(
                                origin.x, origin.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                                allowOutside = false,
                              )
                              if (norm != null) {
                                bumpKeyboardSyncReset()
                                view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                                cursorNormState.value = norm
                                pulseDirectCursor(holdOpen = false)
                                emitTouchRipple(origin, latestAccent)
                                val (mx, my) = ScreenGeometry.normalizedToMacQuartz(norm.x, norm.y, latestDisplayFrame)
                                remote.sendPointerAbs(mx, my, "left")
                              }
                            } else {
                              view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                              sendCurrentClick("left")
                              lastTrackpadTapUpMs = SystemClock.uptimeMillis()
                            }
                          } else if (maxPointers == 2) {
                            if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) {
                              val norm = ScreenGeometry.screenPointToNormalized(
                                twoOriginMid.x, twoOriginMid.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                                allowOutside = false,
                              )
                              if (norm != null) {
                                bumpKeyboardSyncReset()
                                view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                                cursorNormState.value = norm
                                pulseDirectCursor(holdOpen = false)
                                emitTouchRipple(twoOriginMid, LoungeColors.WarningAmber)
                                val (mx, my) = ScreenGeometry.normalizedToMacQuartz(norm.x, norm.y, latestDisplayFrame)
                                remote.sendPointerAbs(mx, my, "right")
                              }
                            } else {
                              view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                              sendCurrentClick("right")
                            }
                          }
                        }
                      }
                      break
                    }

                    if (count >= 2) {
                      cancelLongPress()
                      edgePanActive = false
                      if (longPressStartedDrag) {
                        longPressStartedDrag = false
                        longPressArmed = false
                        pulseDirectCursor(holdOpen = false)
                        if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) remote.sendPointerDragEnd() else sendCurrentDragEnd()
                      } else if (longPressArmed) {
                        longPressArmed = false
                        pulseDirectCursor(holdOpen = false)
                      }
                      if (directDragging) {
                        directDragging = false
                        pulseDirectCursor(holdOpen = false)
                        remote.sendPointerDragEnd()
                      }
                      if (trackpadDragging) {
                        trackpadDragging = false
                        sendCurrentDragEnd()
                      }
                    }
                    if (count >= 3 && twoMode != 0) {
                      endTwoFinger(snapZoom = false)
                    }

                    if (count == 1 && maxPointers == 1) {
                      val cur = active[0].position
                      val distDp = hypot((cur.x - origin.x).toDouble(), (cur.y - origin.y).toDouble()) / pxPerDp
                      val nowMs = SystemClock.uptimeMillis()

                      // Smart Long-Press -> Drag transition (select text / drag windows at 1x AND zoomed!)
                      if (longPressArmed && !longPressStartedDrag) {
                        val lpDistDp = hypot((cur.x - longPressAnchor.x).toDouble(), (cur.y - longPressAnchor.y).toDouble()) / pxPerDp
                        val threshold = if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) 5.0 else 3.0
                        if (lpDistDp >= threshold) {
                          longPressStartedDrag = true
                          moved = true
                          lastPos = cur
                          lastMs = nowMs
                          smoothSpeed = 0.0
                          edgePanActive = latestControlMode == ScreenControlMode.DIRECT_TOUCH || isServerCursorHiddenNow()
                          if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) {
                            val startNorm = longPressOriginNorm ?: ScreenGeometry.screenPointToNormalized(
                              origin.x, origin.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                              allowOutside = true,
                            )
                            val curNorm = ScreenGeometry.screenPointToNormalized(
                              cur.x, cur.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                              allowOutside = true,
                            )
                            if (startNorm != null) {
                              bumpKeyboardSyncReset()
                              val (smx, smy) = ScreenGeometry.normalizedToMacQuartz(startNorm.x, startNorm.y, latestDisplayFrame)
                              remote.sendPointerAbs(smx, smy, "drag-start")
                            }
                            if (curNorm != null) {
                              cursorNormState.value = curNorm
                              val (cmx, cmy) = ScreenGeometry.normalizedToMacQuartz(curNorm.x, curNorm.y, latestDisplayFrame)
                              remote.sendPointerAbs(cmx, cmy, "move")
                            }
                          } else {
                            sendCurrentDragStart()
                          }
                          active[0].consume()
                          continue
                        }
                        lastPos = cur
                        active[0].consume()
                        continue
                      }

                      if (longPressStartedDrag) {
                        if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) {
                          val norm = ScreenGeometry.screenPointToNormalized(
                            cur.x, cur.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                            allowOutside = true,
                          )
                          if (norm != null) {
                            cursorNormState.value = norm
                            if (nowMs - lastMs >= 8L) {
                              lastMs = nowMs
                              val (mx, my) = ScreenGeometry.normalizedToMacQuartz(norm.x, norm.y, latestDisplayFrame)
                              remote.sendPointerAbs(mx, my, "move")
                            }
                          }
                        } else {
                          val dtMs = (nowMs - lastMs).coerceIn(6L, 40L).toDouble()
                          lastMs = nowMs
                          val dxDp = (cur.x - lastPos.x).toDouble() / pxPerDp
                          val dyDp = (cur.y - lastPos.y).toDouble() / pxPerDp
                          val (mx, my, nextSpd) = TrackpadPhysics.applyAcceleration(dxDp, dyDp, dtMs, latestSens, smoothSpeed)
                          smoothSpeed = nextSpd
                          if (abs(mx) > 0.01 || abs(my) > 0.01) {
                            applyRelativeCursorDelta(mx, my)
                          }
                        }
                        lastPos = cur
                        active[0].consume()
                        continue
                      }

                      // Normal 1-finger motion (before long-press fires)
                      if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) {
                        if (!moved && distDp >= 7.5) {
                          cancelLongPress()
                          moved = true
                          if (zoomScale <= 1.03f) {
                            // 1x immediate direct drag from exact 0dp touchdown `origin`!
                            val norm = ScreenGeometry.screenPointToNormalized(
                              origin.x, origin.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                              allowOutside = false,
                            )
                            if (norm != null) {
                              bumpKeyboardSyncReset()
                              cursorNormState.value = norm
                              pulseDirectCursor(holdOpen = true)
                              directDragging = true
                              lastMs = nowMs
                              view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                              val (mx, my) = ScreenGeometry.normalizedToMacQuartz(norm.x, norm.y, latestDisplayFrame)
                              remote.sendPointerAbs(mx, my, "drag-start")
                            }
                          }
                        }
                        if (moved) {
                          if (directDragging) {
                            val norm = ScreenGeometry.screenPointToNormalized(
                              cur.x, cur.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                              allowOutside = true,
                            )
                            if (norm != null) {
                              cursorNormState.value = norm
                              if (nowMs - lastMs >= 8L) {
                                lastMs = nowMs
                                val (mx, my) = ScreenGeometry.normalizedToMacQuartz(norm.x, norm.y, latestDisplayFrame)
                                remote.sendPointerAbs(mx, my, "move")
                              }
                            }
                          } else if (zoomScale > 1.03f) {
                            val nextPan = ScreenGeometry.clampPan(
                              panX + (cur.x - lastPos.x),
                              panY + (cur.y - lastPos.y),
                              latestStageW,
                              latestStageH,
                              latestFitRect,
                              zoomScale,
                            )
                            panX = nextPan.x
                            panY = nextPan.y
                          }
                        }
                      } else {
                        if (!moved && distDp >= 2.2) {
                          cancelLongPress()
                          moved = true
                          lastPos = cur
                          lastMs = nowMs
                          smoothSpeed = 0.0
                          edgePanActive = isServerCursorHiddenNow()
                          if (trackpadDragArmed && !trackpadDragging) {
                            trackpadDragging = true
                            view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                            sendCurrentDragStart()
                          }
                          active[0].consume()
                          continue
                        }
                        if (moved) {
                          val dtMs = (nowMs - lastMs).coerceIn(6L, 40L).toDouble()
                          lastMs = nowMs
                          val dxDp = (cur.x - lastPos.x).toDouble() / pxPerDp
                          val dyDp = (cur.y - lastPos.y).toDouble() / pxPerDp
                          val (mx, my, nextSpd) = TrackpadPhysics.applyAcceleration(
                            dxDp = dxDp,
                            dyDp = dyDp,
                            dtMs = dtMs,
                            sensitivity = latestSens,
                            prevSmoothSpeed = smoothSpeed,
                          )
                          smoothSpeed = nextSpd
                          if (abs(mx) > 0.01 || abs(my) > 0.01) {
                            applyRelativeCursorDelta(mx, my)
                          }
                        }
                      }
                      lastPos = cur
                      active[0].consume()
                    } else if (count == 2 && maxPointers <= 2) {
                      val p0 = active[0].position
                      val p1 = active[1].position
                      val mid = Offset((p0.x + p1.x) * 0.5f, (p0.y + p1.y) * 0.5f)
                      val dist = hypot((p1.x - p0.x).toDouble(), (p1.y - p0.y).toDouble()).toFloat().coerceAtLeast(1f)
                      if (twoOriginDist == 0f) {
                        twoOriginMid = mid
                        twoLastMid = mid
                        twoOriginDist = dist
                        twoLastDist = dist
                      } else {
                        val panDp = hypot((mid.x - twoOriginMid.x).toDouble(), (mid.y - twoOriginMid.y).toDouble()) / pxPerDp
                        val distDeltaDp = abs(dist - twoOriginDist).toDouble() / pxPerDp
                        if (twoMode == 0) {
                          if (distDeltaDp >= 22.0 && distDeltaDp > panDp * 1.15) {
                            twoMode = 2
                            moved = true
                            pinchStartScale = zoomScale
                            pinchAnchorVideoNorm = ScreenGeometry.screenPointToNormalized(
                              mid.x, mid.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                              allowOutside = true,
                            ) ?: Offset(0.5f, 0.5f)
                            twoOriginDist = dist
                          } else if (panDp >= 5.5) {
                            twoMode = 1
                            moved = true
                            if (latestControlMode == ScreenControlMode.DIRECT_TOUCH) {
                              val norm = ScreenGeometry.screenPointToNormalized(
                                mid.x, mid.y, latestStageW, latestStageH, latestFitRect, zoomScale, panX, panY,
                                allowOutside = false,
                              )
                              if (norm != null) {
                                cursorNormState.value = norm
                                val (mx, my) = ScreenGeometry.normalizedToMacQuartz(norm.x, norm.y, latestDisplayFrame)
                                remote.sendPointerAbsHover(mx, my)
                              }
                            } else if (isServerCursorHiddenNow()) {
                              val curN = cursorNormState.value
                              val (mx, my) = ScreenGeometry.normalizedToMacQuartz(curN.x, curN.y, latestDisplayFrame)
                              remote.sendPointerAbsHover(mx, my)
                            }
                          }
                        }
                        when (twoMode) {
                          1 -> {
                            val dx = (mid.x - twoLastMid.x).toDouble() / pxPerDp
                            val dy = (mid.y - twoLastMid.y).toDouble() / pxPerDp
                            if (hypot(dx, dy) > 0.2) {
                              remote.sendPointerScroll(dx * 2.35, dy * 2.35)
                            }
                          }

                          2 -> {
                            val ratio = (dist / twoOriginDist.coerceAtLeast(1f)).coerceIn(0.25f, 4.5f)
                            val nextScale = (pinchStartScale * ratio).coerceIn(1f, 4.5f)
                            // Keep pinched point anchored under the user's fingers (matches iOS handleTwoFingerPinchChanged!)
                            val scaledW = latestFitRect.width * nextScale
                            val scaledH = latestFitRect.height * nextScale
                            val desiredPanX = (mid.x - latestStageW * 0.5f) - (pinchAnchorVideoNorm.x - 0.5f) * scaledW
                            val desiredPanY = (mid.y - latestStageH * 0.5f) - (pinchAnchorVideoNorm.y - 0.5f) * scaledH
                            val nextPan = ScreenGeometry.clampPan(
                              desiredPanX, desiredPanY, latestStageW, latestStageH, latestFitRect, nextScale,
                            )
                            zoomScale = nextScale
                            panX = nextPan.x
                            panY = nextPan.y
                          }
                        }
                        twoLastMid = mid
                        twoLastDist = dist
                      }
                      active.forEach { it.consume() }
                    } else if (count >= 3) {
                      val midX = active.take(3).map { it.position.x }.average().toFloat()
                      val midY = active.take(3).map { it.position.y }.average().toFloat()
                      val mid = Offset(midX, midY)
                      if (threeStartMs == 0L) {
                        threeOrigin = mid
                        threeStartMs = SystemClock.uptimeMillis()
                        moved = true
                      } else {
                        val dxDp = (mid.x - threeOrigin.x).toDouble() / pxPerDp
                        val dyDp = (mid.y - threeOrigin.y).toDouble() / pxPerDp
                        if (threeAxis == 0 && hypot(dxDp, dyDp) >= 12.0) {
                          threeAxis = if (abs(dxDp) >= abs(dyDp)) 1 else 2
                          view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                          val df = latestDisplayFrame
                          if (df.width > 1 && df.height > 1) {
                            remote.sendPointerAbsHover(df.x + df.width * 0.5, df.y + df.height * 0.5)
                          }
                          remote.sendDockSwipe(0.0, threeAxis, 1)
                        }
                        if (threeAxis != 0) {
                          val span = if (threeAxis == 1) 155.0 else 130.0
                          threeOffset = (if (threeAxis == 1) -dxDp / span else -dyDp / span).coerceIn(-1.25, 1.25)
                          remote.sendDockSwipe(threeOffset, threeAxis, 2)
                        }
                      }
                      active.forEach { it.consume() }
                    }
                  }
                } finally {
                  gestureEnded = true
                  cancelLongPress()
                  edgePanActive = false
                  if (longPressStartedDrag) {
                    longPressStartedDrag = false
                    longPressArmed = false
                    pulseDirectCursor(holdOpen = false)
                    remote.sendPointerDragEnd()
                  }
                  if (directDragging) {
                    directDragging = false
                    pulseDirectCursor(holdOpen = false)
                    remote.sendPointerDragEnd()
                  }
                  if (trackpadDragging) {
                    trackpadDragging = false
                    remote.sendPointerDragEnd()
                  }
                  if (twoMode != 0) {
                    endTwoFinger(snapZoom = false)
                  }
                  if (threeAxis != 0) {
                    endThreeFinger(cancelled = true)
                  }
                }
              }
            },
        )

        // Isolated zero-recomposition 120Hz local cursor overlay
        LocalCursorOverlay(
          inputReady = inputReady,
          cursorStateFlow = stream.cursorState,
          alphaTargetProvider = { if (shouldPersistCursor) 1f else directCursorAlpha },
          screenPosProvider = {
            val norm = cursorNormState.value
            ScreenGeometry.normalizedToScreenPoint(
              u = norm.x,
              v = norm.y,
              stageWidth = stageW,
              stageHeight = stageH,
              fitRect = fitRect,
              zoomScale = zoomScale,
              panX = clampedPan.x,
              panY = clampedPan.y,
            )
          },
          cursorScaleProvider = {
            val renderedH = with(density) { (fitRect.height * zoomScale).toDp().value }
            ScreenGeometry.computeCursorScale(renderedH, displayFrame.height)
          },
        )

        // Visual touch tap / long-press ripple ring
        TouchRippleOverlay(ripple = activeRipple)

        // Blocking status overlay (with "打开 Mac 设置" for permission_denied & "解锁 Mac" for screen_locked!)
        StreamStatusOverlay(
          status = status,
          inputReady = inputReady,
          quality = quality,
          onOpenMacSettings = { remote.sendCommand(RemoteCommand(kind = "screen-settings")) },
          onUnlockMac = { showUnlockSheet = true },
          onReconnect = { stream.reconnectNow() },
          onExit = onExit,
        )

        // Isolated 1Hz Stream Telemetry Inspector Card (reads statsFlow internally!)
        AnimatedVisibility(
          visible = showStatsCard,
          enter = fadeIn(),
          exit = fadeOut(),
          modifier = Modifier
            .align(Alignment.TopStart)
            .padding(12.dp),
        ) {
          StreamInspectorCard(
            statsFlow = stream.stats,
            codecLabel = codecLabel,
            videoSize = videoSize,
            displayFrame = displayFrame,
            quality = quality,
            audioEnabled = audioEnabled,
            virtualActive = virtualActive,
            privacyEnabled = privacyEnabled,
            activeDisplayId = activeDisplayId,
            transportLabel = "${activeTransport.badgeText} ($activeHost)",
            onRequestKeyframe = {
              stream.requestKeyframe()
              remote.showToast("已请求刷新关键帧")
            },
          )
        }

        if (!toast.isNullOrBlank()) {
          Text(
            text = toast.orEmpty(),
            color = Color.White,
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier
              .align(Alignment.TopCenter)
              .padding(top = 12.dp)
              .clip(CircleShape)
              .background(Color(0xE6161A26))
              .border(1.dp, Color.White.copy(alpha = 0.16f), CircleShape)
              .padding(horizontal = 14.dp, vertical = 7.dp),
          )
        }

        if (zoomScale > 1.05f) {
          Row(
            modifier = Modifier
              .align(Alignment.BottomEnd)
              .padding(12.dp)
              .clip(CircleShape)
              .background(Color.White.copy(alpha = 0.94f))
              .clickable {
                view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                zoomScale = 1f
                panX = 0f
                panY = 0f
              }
              .padding(horizontal = 12.dp, vertical = 7.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
          ) {
            Icon(
              imageVector = Icons.Rounded.CloseFullscreen,
              contentDescription = "复位缩放",
              tint = Color.Black,
              modifier = Modifier.size(14.dp),
            )
            Text(
              text = String.format("%.1f× 复位", zoomScale),
              color = Color.Black,
              fontSize = 12.sp,
              fontWeight = FontWeight.Bold,
            )
          }
        }

        // One-hand floating Mouse Dock
        if (isMouseDockVisible) {
          val maxOffX = max(0f, (stageW - with(density) { 216.dp.toPx() }) * 0.5f)
          val maxOffUp = max(0f, stageH - with(density) { 92.dp.toPx() })
          val clampedDockX = dockOffsetX.coerceIn(-maxOffX, maxOffX)
          val clampedDockY = dockOffsetY.coerceIn(-maxOffUp, 0f)
          MouseDockOverlay(
            modifier = Modifier
              .align(Alignment.BottomCenter)
              .padding(bottom = 12.dp)
              .offset { IntOffset(clampedDockX.roundToInt(), clampedDockY.roundToInt()) },
            gestureSessionKey = Triple(activeDisplayId, inputReady, visualEpoch),
            sensitivity = sensitivity,
            supportsMiddleClick = remote.supportsExtendedMouseButtons,
            onLeftClick = { sendCurrentClick("left") },
            onLeftDragStart = {
              edgePanActive = isServerCursorHiddenNow()
              sendCurrentDragStart()
            },
            onCursorMove = { dx, dy -> applyRelativeCursorDelta(dx, dy) },
            onLeftDragEnd = {
              edgePanActive = false
              if (inputReady) sendCurrentDragEnd() else remote.sendPointerDragEnd()
            },
            onMiddleClick = { sendCurrentClick("middle") },
            onScrollBegan = {
              if (isServerCursorHiddenNow()) {
                val curN = cursorNormState.value
                val (mx, my) = ScreenGeometry.normalizedToMacQuartz(curN.x, curN.y, displayFrame)
                remote.sendPointerAbsHover(mx, my)
              }
            },
            onScroll = { dx, dy -> remote.sendPointerScroll(dx, dy) },
            onScrollEnd = { remote.sendPointerScrollEnd() },
            onRightClick = { sendCurrentClick("right") },
            onRightAimStart = { edgePanActive = isServerCursorHiddenNow() },
            onRightAimEnd = { shouldClick ->
              edgePanActive = false
              if (shouldClick && inputReady) sendCurrentClick("right")
            },
            onDockDragDelta = { dx, dy ->
              dockOffsetX = (dockOffsetX + dx).coerceIn(-maxOffX, maxOffX)
              dockOffsetY = (dockOffsetY + dy).coerceIn(-maxOffUp, 0f)
            },
          )
        }

        // Floating Vertical Running Apps Popover with real Mac app icons (matches iOS!)
        if (showRunningAppsTray && !inlineKeyboardActive) {
          RunningAppsPopover(
            runningApps = runningApps,
            accentColor = accentColor,
            virtualDisplayActive = virtualActive,
            virtualDisplayId = virtualDisplayId,
            activeDisplayId = activeDisplayId,
            hasMultipleDisplays = displays.count { it.isVirtual != true } > 1,
            onRefresh = { remote.fetchRunningApps() },
            onActivate = { app, moveToDisplay ->
              showRunningAppsTray = false
              if (inputReady) {
                bumpKeyboardSyncReset()
                remote.activateRunningApp(app, moveToDisplay)
              }
            },
            onDismiss = { showRunningAppsTray = false },
          )
        }

        if (!hudVisible && !inlineKeyboardActive) {
          Row(
            modifier = Modifier
              .align(Alignment.TopEnd)
              .padding(12.dp)
              .clip(CircleShape)
              .background(Color(0xCC141824))
              .border(1.dp, Color.White.copy(alpha = 0.16f), CircleShape)
              .clickable { hudVisible = true }
              .padding(horizontal = 10.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
          ) {
            Box(
              modifier = Modifier
                .size(7.dp)
                .clip(CircleShape)
                .background(if (isStreaming) LoungeColors.LiveGreen else LoungeColors.WarningAmber),
            )
            Icon(
              imageVector = Icons.Rounded.Tune,
              contentDescription = "显示工具栏",
              tint = Color.White,
              modifier = Modifier.size(16.dp),
            )
          }
        }
      }

      // 2. ADAPTIVE BEZEL CONTROLS (Portrait Top/Bottom Bars or Landscape Left/Right Rails)
      val onOpenDisplayVirtual = {
        val (vw, vh) = ScreenGeometry.computeVirtualLogicalSize(stageWidthDp, stageHeightDp)
        stream.setVirtualDisplay(!virtualRequested, vw, vh)
      }
      val onDockDir: (String) -> Unit = { dir ->
        if (inputReady) {
          bumpKeyboardSyncReset()
          val df = displayFrame
          remote.sendDockSwipeAction(dir, df.x + df.width * 0.5, df.y + df.height * 0.5, hasFrame = df.width > 1 && df.height > 1)
        }
      }

      if (!isLandscapeRails && hudVisible) {
        PortraitTopBezelBar(
          modifier = Modifier
            .align(Alignment.TopCenter)
            .fillMaxWidth()
            .height(48.dp),
          status = status,
          statsFlow = stream.stats,
          videoSize = videoSize,
          showStatsCard = showStatsCard,
          accentColor = accentColor,
          controlMode = controlMode,
          audioEnabled = audioEnabled,
          virtualActive = virtualActive,
          virtualRequested = virtualRequested,
          displays = displays,
          activeDisplayId = activeDisplayId,
          quality = quality,
          sensitivity = sensitivity,
          pointerSmoothMode = tvState.pointerSmooth ?: "auto",
          localCursorEnabled = localCursorEnabled,
          mouseDockMode = mouseDockMode,
          privacyEnabled = privacyEnabled,
          isHeadlessMode = tvState.isHeadlessMode,
          onExit = onExit,
          onToggleStats = { showStatsCard = !showStatsCard },
          onToggleControlMode = {
            viewModel.setControlMode(
              if (controlMode == ScreenControlMode.DIRECT_TOUCH) ScreenControlMode.TRACKPAD else ScreenControlMode.DIRECT_TOUCH,
            )
          },
          onToggleAudio = { stream.setAudioEnabled(!audioEnabled) },
          onSelectDisplay = { stream.switchDisplay(it) },
          onToggleVirtualDisplay = onOpenDisplayVirtual,
          onPullClipboard = { remote.pullMacClipboardToPhone() },
          onPushClipboard = { remote.pushPhoneClipboardToMac(andPaste = false) },
          onPushClipboardAndPaste = {
            if (!inputReady) {
              remote.pushPhoneClipboardToMac(andPaste = false)
            } else {
              if (inlineKeyboardActive) keyboardResetNonce += 1L
              val pasteEpoch = stream.visualEpoch.value
              val pasteFocusVer = focusVersion.get()
              remote.pushPhoneClipboardToMac(
                andPaste = true,
                shouldPaste = {
                  stream.inputReady.value &&
                    stream.visualEpoch.value == pasteEpoch &&
                    focusVersion.get() == pasteFocusVer
                },
                onDidPaste = {
                  if (inlineKeyboardActive) keyboardResetNonce += 1L
                },
              )
            }
          },
          onSelectQuality = {
            viewModel.setPreferredQuality(it)
            stream.switchQuality(it)
          },
          onSelectSensitivity = { remote.setTrackpadSensitivity(it) },
          onSelectPointerSmooth = { remote.setPointerSmoothMode(it) },
          onToggleLocalCursor = { viewModel.setLocalCursorEnabled(!localCursorEnabled) },
          onSetMouseDockMode = { viewModel.setMouseDockMode(it) },
          onTogglePrivacy = { stream.setPrivacyEnabled(!privacyEnabled) },
          onSummonDock = {
            if (inputReady) {
              remote.summonMacDock(activeDisplayId)
              remote.showToast("正在将 Dock 栏拉回当前屏…")
            }
          },
          onRestoreLounge = {
            if (inputReady) {
              remote.sendWindowLayout("restore-lounge", activeDisplayId)
              remote.showToast("已恢复电视端 Lounge 主屏")
            }
          },
          onToggleOrientation = { toggleOrientation() },
          onHideHud = {
            showStatsCard = false
            showRunningAppsTray = false
            hudVisible = false
          },
        )
      }

      if (!isLandscapeRails && hudVisible && !inlineKeyboardActive) {
        PortraitBottomBezelBar(
          modifier = Modifier
            .align(Alignment.BottomCenter)
            .fillMaxWidth()
            .height(52.dp),
          activeRunningApp = activeRunningApp,
          showAppsTray = showRunningAppsTray,
          isPortraitDisplay = displayFrame.height > displayFrame.width,
          isHeadlessMode = tvState.isHeadlessMode,
          onToggleAppsTray = {
            remote.fetchRunningApps()
            showRunningAppsTray = !showRunningAppsTray
          },
          onSpotlight = {
            if (inputReady) {
              bumpKeyboardSyncReset()
              remote.sendKey("cmd+space")
            }
          },
          onWindowLayout = { preset ->
            if (inputReady) {
              bumpKeyboardSyncReset()
              remote.sendWindowLayout(preset, activeDisplayId)
            }
          },
          onMissionControl = { onDockDir("up") },
          onSpaceLeft = { onDockDir("left") },
          onSpaceRight = { onDockDir("right") },
          onRightClick = {
            view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            sendCurrentClick("right")
          },
          onOpenKeyboard = { openInlineKeyboard() },
        )
      }

      if (isLandscapeRails && hudVisible && !inlineKeyboardActive) {
        LandscapeLeftRail(
          modifier = Modifier
            .align(Alignment.CenterStart)
            .width(50.dp)
            .fillMaxHeight(),
          status = status,
          statsFlow = stream.stats,
          showStatsCard = showStatsCard,
          controlMode = controlMode,
          activeRunningApp = activeRunningApp,
          showAppsTray = showRunningAppsTray,
          accentColor = accentColor,
          onExit = onExit,
          onToggleStats = { showStatsCard = !showStatsCard },
          onToggleControlMode = {
            viewModel.setControlMode(
              if (controlMode == ScreenControlMode.DIRECT_TOUCH) ScreenControlMode.TRACKPAD else ScreenControlMode.DIRECT_TOUCH,
            )
          },
          onOpenKeyboard = { openInlineKeyboard() },
          onToggleAppsTray = {
            remote.fetchRunningApps()
            showRunningAppsTray = !showRunningAppsTray
          },
        )

        LandscapeRightRail(
          modifier = Modifier
            .align(Alignment.CenterEnd)
            .width(50.dp)
            .fillMaxHeight(),
          audioEnabled = audioEnabled,
          virtualActive = virtualActive,
          virtualRequested = virtualRequested,
          displays = displays,
          activeDisplayId = activeDisplayId,
          quality = quality,
          sensitivity = sensitivity,
          pointerSmoothMode = tvState.pointerSmooth ?: "auto",
          localCursorEnabled = localCursorEnabled,
          mouseDockMode = mouseDockMode,
          privacyEnabled = privacyEnabled,
          isPortraitDisplay = displayFrame.height > displayFrame.width,
          isHeadlessMode = tvState.isHeadlessMode,
          onPullClipboard = { remote.pullMacClipboardToPhone() },
          onPushClipboard = { remote.pushPhoneClipboardToMac(andPaste = false) },
          onPushClipboardAndPaste = {
            if (!inputReady) {
              remote.pushPhoneClipboardToMac(andPaste = false)
            } else {
              if (inlineKeyboardActive) keyboardResetNonce += 1L
              val pasteEpoch = stream.visualEpoch.value
              val pasteFocusVer = focusVersion.get()
              remote.pushPhoneClipboardToMac(
                andPaste = true,
                shouldPaste = {
                  stream.inputReady.value &&
                    stream.visualEpoch.value == pasteEpoch &&
                    focusVersion.get() == pasteFocusVer
                },
                onDidPaste = {
                  if (inlineKeyboardActive) keyboardResetNonce += 1L
                },
              )
            }
          },
          onSelectDisplay = { stream.switchDisplay(it) },
          onToggleVirtualDisplay = onOpenDisplayVirtual,
          onToggleAudio = { stream.setAudioEnabled(!audioEnabled) },
          onSelectQuality = {
            viewModel.setPreferredQuality(it)
            stream.switchQuality(it)
          },
          onSelectSensitivity = { remote.setTrackpadSensitivity(it) },
          onSelectPointerSmooth = { remote.setPointerSmoothMode(it) },
          onToggleLocalCursor = { viewModel.setLocalCursorEnabled(!localCursorEnabled) },
          onSetMouseDockMode = { viewModel.setMouseDockMode(it) },
          onTogglePrivacy = { stream.setPrivacyEnabled(!privacyEnabled) },
          onSummonDock = {
            if (inputReady) {
              remote.summonMacDock(activeDisplayId)
              remote.showToast("正在将 Dock 栏拉回当前屏…")
            }
          },
          onRestoreLounge = {
            if (inputReady) {
              remote.sendWindowLayout("restore-lounge", activeDisplayId)
              remote.showToast("已恢复电视端 Lounge 主屏")
            }
          },
          onToggleOrientation = { toggleOrientation() },
          onHideHud = {
            showStatsCard = false
            showRunningAppsTray = false
            hudVisible = false
          },
          onSpotlight = {
            if (inputReady) {
              bumpKeyboardSyncReset()
              remote.sendKey("cmd+space")
            }
          },
          onWindowLayout = { preset ->
            if (inputReady) {
              bumpKeyboardSyncReset()
              remote.sendWindowLayout(preset, activeDisplayId)
            }
          },
          onMissionControl = { onDockDir("up") },
          onSpaceLeft = { onDockDir("left") },
          onSpaceRight = { onDockDir("right") },
          onRightClick = {
            view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            sendCurrentClick("right")
          },
          onSendEsc = {
            if (inputReady) {
              bumpKeyboardSyncReset()
              remote.sendKey("escape")
            }
          },
        )
      }

      // 3. ROCK-SOLID SINGLE-SLOT INLINE LIVE KEYBOARD DOCK (never disposed/recreated when IME rises!)
      if (inlineKeyboardActive) {
        InlineMacKeyboardDock(
          modifier = Modifier
            .align(Alignment.BottomCenter)
            .fillMaxWidth(),
          compactLandscape = isLandscapeRails,
          inputReady = inputReady,
          resetNonce = keyboardResetNonce,
          stickyCtrl = stickyCtrl,
          stickyOpt = stickyOpt,
          stickyShift = stickyShift,
          stickyCmd = stickyCmd,
          onToggleCtrl = { stickyCtrl = !stickyCtrl },
          onToggleOpt = { stickyOpt = !stickyOpt },
          onToggleShift = { stickyShift = !stickyShift },
          onToggleCmd = { stickyCmd = !stickyCmd },
          onCommitDiff = { deleteBack, text ->
            if (!inputReady) return@InlineMacKeyboardDock true
            val sendEpoch = stream.visualEpoch.value
            val gate = { stream.inputReady.value && stream.visualEpoch.value == sendEpoch }
            val hasMod = stickyCtrl || stickyOpt || stickyShift || stickyCmd
            if (deleteBack == 0 && hasMod && text.length == 1) {
              val keyName = mapSingleCharToMacKey(text[0])
              if (keyName != null) {
                sendKeyWithSticky(keyName)
                return@InlineMacKeyboardDock true
              }
            }
            clearStickyModifiers()
            remote.sendTypeText(text = text, deleteBack = deleteBack, shouldSend = gate)
            false
          },
          onKey = { keyName -> if (inputReady) sendKeyWithSticky(keyName) },
          onShortcut = { combo ->
            if (inputReady) {
              focusVersion.incrementAndGet()
              val sendEpoch = stream.visualEpoch.value
              val gate = { stream.inputReady.value && stream.visualEpoch.value == sendEpoch }
              clearStickyModifiers()
              remote.sendKey(combo, shouldSend = gate)
            }
          },
          onOpenBatchSheet = {
            closeInlineKeyboard()
            if (inputReady) {
              batchSheetEpoch = stream.visualEpoch.value
              showBatchKeyboardSheet = true
            }
          },
          onDismiss = { closeInlineKeyboard() },
        )
      }
    }
  }

  if (showBatchKeyboardSheet) {
    val snapshotEpoch = batchSheetEpoch
    val gate = remember(snapshotEpoch) {
      { stream.inputReady.value && stream.visualEpoch.value == snapshotEpoch }
    }
    KeyboardSheet(
      viewModel = viewModel,
      inputGate = gate,
      onDismiss = { showBatchKeyboardSheet = false },
    )
  }

  if (showUnlockSheet) {
    UnlockMacSheet(
      viewModel = viewModel,
      onDismiss = { showUnlockSheet = false },
    )
  }
}

private fun mapSingleCharToMacKey(ch: Char): String? {
  val lower = ch.lowercaseChar()
  if (lower in 'a'..'z' || lower in '0'..'9') return lower.toString()
  return when (ch) {
    ' ' -> "space"
    '-' -> "minus"
    '=' -> "equal"
    '[' -> "leftbracket"
    ']' -> "rightbracket"
    '\\' -> "backslash"
    ';' -> "semicolon"
    '\'' -> "quote"
    '`' -> "grave"
    ',' -> "comma"
    '.' -> "period"
    '/' -> "slash"
    else -> null
  }
}

private fun statusDotColorFor(status: ScreenStreamStatus): Color = when (status) {
  is ScreenStreamStatus.Streaming -> LoungeColors.LiveGreen
  is ScreenStreamStatus.Connecting, is ScreenStreamStatus.Reconnecting -> Color(0xFFFFD60A)
  is ScreenStreamStatus.PermissionDenied, is ScreenStreamStatus.ScreenLocked -> LoungeColors.WarningAmber
  is ScreenStreamStatus.Error, is ScreenStreamStatus.Idle -> LoungeColors.ErrorRed
}

@Composable
private fun IsolatedLiveStatusPill(
  status: ScreenStreamStatus,
  statsFlow: StateFlow<StreamLiveStats>,
  videoSize: VideoDimensions,
  showStatsCard: Boolean,
  accentColor: Color,
  onClick: () -> Unit,
) {
  val stats by statsFlow.collectAsState()
  val label = when (status) {
    is ScreenStreamStatus.Streaming -> {
      val longEdge = max(videoSize.width, videoSize.height)
      val resTag = when {
        longEdge >= 3200 -> "4K"
        longEdge >= 2200 -> "2K"
        longEdge >= 1600 -> "HD"
        else -> "SD"
      }
      if (stats.fps > 0) "${stats.fps}fps · $resTag" else resTag
    }
    is ScreenStreamStatus.Connecting -> "连接中"
    is ScreenStreamStatus.Reconnecting -> "重连中"
    is ScreenStreamStatus.PermissionDenied -> "需权限"
    is ScreenStreamStatus.ScreenLocked -> "已锁屏"
    is ScreenStreamStatus.Error -> "连接失败"
    is ScreenStreamStatus.Idle -> "准备中"
  }

  Row(
    modifier = Modifier
      .clip(CircleShape)
      .background(Color.White.copy(alpha = if (showStatsCard) 0.18f else 0.09f))
      .border(
        0.8.dp,
        if (showStatsCard) accentColor.copy(alpha = 0.75f) else Color.White.copy(alpha = 0.12f),
        CircleShape,
      )
      .clickable { onClick() }
      .padding(horizontal = 9.dp, vertical = 6.dp),
    verticalAlignment = Alignment.CenterVertically,
    horizontalArrangement = Arrangement.spacedBy(5.dp),
  ) {
    Box(
      modifier = Modifier
        .size(6.5.dp)
        .clip(CircleShape)
        .background(statusDotColorFor(status)),
    )
    Text(
      text = label,
      color = Color.White,
      fontSize = 11.sp,
      fontWeight = FontWeight.SemiBold,
      maxLines = 1,
    )
  }
}

@Composable
private fun IsolatedLandscapeFpsBadge(
  status: ScreenStreamStatus,
  statsFlow: StateFlow<StreamLiveStats>,
  showStatsCard: Boolean,
  onClick: () -> Unit,
) {
  val stats by statsFlow.collectAsState()
  Column(
    modifier = Modifier
      .size(34.dp)
      .clip(RoundedCornerShape(10.dp))
      .background(Color.White.copy(alpha = if (showStatsCard) 0.18f else 0.09f))
      .clickable { onClick() },
    horizontalAlignment = Alignment.CenterHorizontally,
    verticalArrangement = Arrangement.Center,
  ) {
    Box(
      modifier = Modifier
        .size(6.5.dp)
        .clip(CircleShape)
        .background(statusDotColorFor(status)),
    )
    Text(
      text = if (stats.fps > 0) "${stats.fps}" else "--",
      color = Color.White.copy(alpha = 0.85f),
      fontSize = 9.sp,
      lineHeight = 11.sp,
      fontWeight = FontWeight.Bold,
    )
  }
}

@Composable
private fun StreamInspectorCard(
  statsFlow: StateFlow<StreamLiveStats>,
  codecLabel: String,
  videoSize: VideoDimensions,
  displayFrame: DisplayFrameRect,
  quality: StreamQuality,
  audioEnabled: Boolean,
  virtualActive: Boolean,
  privacyEnabled: Boolean,
  activeDisplayId: Int,
  transportLabel: String,
  onRequestKeyframe: () -> Unit,
) {
  val stats by statsFlow.collectAsState()
  val maxMbps = quality.bitrate / 1_000_000.0
  Column(
    modifier = Modifier
      .width(292.dp)
      .clip(RoundedCornerShape(16.dp))
      .background(Color(0xEB101420))
      .border(1.dp, Color.White.copy(alpha = 0.16f), RoundedCornerShape(16.dp))
      .padding(13.dp),
    verticalArrangement = Arrangement.spacedBy(6.dp),
  ) {
    Row(
      modifier = Modifier.fillMaxWidth(),
      verticalAlignment = Alignment.CenterVertically,
      horizontalArrangement = Arrangement.SpaceBetween,
    ) {
      Text("串流实时性能", color = Color.White, fontSize = 12.sp, fontWeight = FontWeight.Bold)
      Text(
        text = "刷新关键帧",
        color = Color.Black,
        fontSize = 10.sp,
        fontWeight = FontWeight.Bold,
        modifier = Modifier
          .clip(CircleShape)
          .background(Color.White)
          .clickable { onRequestKeyframe() }
          .padding(horizontal = 9.dp, vertical = 3.dp),
      )
    }
    HorizontalDivider(color = Color.White.copy(alpha = 0.10f))
    InspectorRow("视频编码", "$codecLabel 硬件加速 (MediaCodec)")
    InspectorRow("实时帧率", "${stats.fps} fps / 目标 ${quality.fps} fps")
    InspectorRow("实时码率", String.format("%.2f Mbps（上限 %.1f Mbps）", stats.mbps, maxMbps))
    InspectorRow(
      "解码/抖动",
      String.format("硬解 %.1fms · 抖动 %.1fms · 缓冲 %.0fms", stats.decodeMs, stats.jitterMs, stats.cushionMs),
    )
    if (stats.droppedFrames > 0) {
      InspectorRow("丢帧统计", "${stats.droppedFrames} 帧")
    }
    InspectorRow("分辨率", "${videoSize.width}×${videoSize.height}（逻辑 ${displayFrame.width.roundToInt()}×${displayFrame.height.roundToInt()}）")
    InspectorRow("音频投屏", if (audioEnabled) "48kHz AAC 手机发声（Mac 已静音）" else "未开启（Mac 扬声器）")
    InspectorRow("连接通道", transportLabel)
    if (virtualActive) {
      InspectorRow("虚拟扩展屏", "已启用（自适应 HiDPI，退出自动还原）")
    } else if (activeDisplayId > 0) {
      InspectorRow("当前屏幕", "物理显示器 #$activeDisplayId")
    }
    if (privacyEnabled) {
      InspectorRow("隐私黑屏", "已开启（Mac 实体屏遮罩中）")
    }
  }
}

@Composable
private fun InspectorRow(label: String, value: String) {
  Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
    Text(label, color = LoungeColors.TextSecondary, fontSize = 10.sp, modifier = Modifier.width(56.dp))
    Text(value, color = Color.White.copy(alpha = 0.92f), fontSize = 10.sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f))
  }
}

@Composable
private fun RunningAppsPopover(
  runningApps: List<MacRunningApp>,
  accentColor: Color,
  virtualDisplayActive: Boolean,
  virtualDisplayId: Int,
  activeDisplayId: Int,
  hasMultipleDisplays: Boolean,
  onRefresh: () -> Unit,
  onActivate: (MacRunningApp, Int?) -> Unit,
  onDismiss: () -> Unit,
) {
  val canPullToPhysical = !virtualDisplayActive && activeDisplayId > 0 && hasMultipleDisplays
  Box(
    modifier = Modifier
      .fillMaxSize()
      .clickable(indication = null, interactionSource = null) { onDismiss() },
    contentAlignment = Alignment.BottomStart,
  ) {
    Column(
      modifier = Modifier
        .padding(start = 10.dp, bottom = 10.dp)
        .width(264.dp)
        .clip(RoundedCornerShape(18.dp))
        .background(Color(0xF510131D))
        .border(1.dp, Color.White.copy(alpha = 0.15f), RoundedCornerShape(18.dp))
        .clickable(indication = null, interactionSource = null) {},
    ) {
      Row(
        modifier = Modifier
          .fillMaxWidth()
          .padding(horizontal = 12.dp, vertical = 9.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
      ) {
        Text("运行中的应用", color = Color.White.copy(alpha = 0.92f), fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        if (runningApps.isNotEmpty()) {
          Text(
            text = "${runningApps.size}",
            color = Color.White.copy(alpha = 0.78f),
            fontSize = 10.sp,
            fontWeight = FontWeight.Bold,
            modifier = Modifier
              .clip(CircleShape)
              .background(Color.White.copy(alpha = 0.10f))
              .padding(horizontal = 6.dp, vertical = 1.dp),
          )
        }
        if (virtualDisplayActive) {
          Text("点击拉入虚拟屏", color = Color(0xFF64D2FF), fontSize = 10.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
        }
        Spacer(Modifier.weight(1f))
        Box(
          modifier = Modifier
            .size(26.dp)
            .clip(CircleShape)
            .background(Color.White.copy(alpha = 0.08f))
            .clickable { onRefresh() },
          contentAlignment = Alignment.Center,
        ) {
          Icon(Icons.Rounded.Refresh, contentDescription = "刷新", tint = Color.White.copy(alpha = 0.8f), modifier = Modifier.size(14.dp))
        }
        Box(
          modifier = Modifier
            .size(26.dp)
            .clip(CircleShape)
            .background(Color.White.copy(alpha = 0.08f))
            .clickable { onDismiss() },
          contentAlignment = Alignment.Center,
        ) {
          Icon(Icons.Rounded.Close, contentDescription = "收起", tint = Color.White.copy(alpha = 0.8f), modifier = Modifier.size(14.dp))
        }
      }

      HorizontalDivider(color = Color.White.copy(alpha = 0.10f))

      if (runningApps.isEmpty()) {
        Row(
          modifier = Modifier
            .fillMaxWidth()
            .padding(14.dp),
          horizontalArrangement = Arrangement.spacedBy(8.dp),
          verticalAlignment = Alignment.CenterVertically,
        ) {
          CircularProgressIndicator(color = Color.White.copy(alpha = 0.75f), strokeWidth = 2.dp, modifier = Modifier.size(16.dp))
          Text("正在读取 Mac 运行中的应用…", color = LoungeColors.TextSecondary, fontSize = 12.sp)
        }
      } else {
        LazyColumn(
          modifier = Modifier
            .fillMaxWidth()
            .heightIn(max = 290.dp)
            .padding(horizontal = 8.dp, vertical = 6.dp),
          verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
          items(runningApps, key = { "${it.pid}-${it.bundleId}" }) { app ->
            Row(
              modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(12.dp))
                .background(if (app.active) accentColor.copy(alpha = 0.22f) else Color.White.copy(alpha = 0.05f))
                .border(
                  0.8.dp,
                  if (app.active) accentColor.copy(alpha = 0.72f) else Color.White.copy(alpha = 0.08f),
                  RoundedCornerShape(12.dp),
                )
                .clickable {
                  val targetVirtual = if (virtualDisplayActive && virtualDisplayId > 0) virtualDisplayId else null
                  onActivate(app, targetVirtual)
                }
                .padding(horizontal = 10.dp, vertical = 7.dp),
              verticalAlignment = Alignment.CenterVertically,
              horizontalArrangement = Arrangement.spacedBy(9.dp),
            ) {
              MacAppIconView(app = app, size = 26.dp)
              Column(modifier = Modifier.weight(1f)) {
                Text(
                  text = app.name,
                  color = Color.White,
                  fontSize = 13.sp,
                  fontWeight = if (app.active) FontWeight.SemiBold else FontWeight.Medium,
                  maxLines = 1,
                  overflow = TextOverflow.Ellipsis,
                )
                if (app.active) {
                  Text("当前前台", color = accentColor, fontSize = 10.sp, fontWeight = FontWeight.Medium)
                }
              }
              if (canPullToPhysical) {
                Box(
                  modifier = Modifier
                    .size(28.dp)
                    .clip(RoundedCornerShape(8.dp))
                    .background(Color.White.copy(alpha = 0.09f))
                    .clickable { onActivate(app, activeDisplayId) },
                  contentAlignment = Alignment.Center,
                ) {
                  Icon(
                    imageVector = Icons.AutoMirrored.Rounded.OpenInNew,
                    contentDescription = "移到当前屏幕",
                    tint = Color.White.copy(alpha = 0.8f),
                    modifier = Modifier.size(14.dp),
                  )
                }
              }
            }
          }
        }
      }
    }
  }
}

@Composable
private fun StreamStatusOverlay(
  status: ScreenStreamStatus,
  inputReady: Boolean,
  quality: StreamQuality,
  onOpenMacSettings: () -> Unit,
  onUnlockMac: () -> Unit,
  onReconnect: () -> Unit,
  onExit: () -> Unit,
) {
  if (status is ScreenStreamStatus.Streaming && inputReady) return
  Box(
    modifier = Modifier
      .fillMaxSize()
      .background(if (status is ScreenStreamStatus.Streaming) Color(0x5505060A) else Color(0xB805060A))
      .pointerInput(Unit) {
        awaitEachGesture {
          awaitFirstDown(requireUnconsumed = false).consume()
        }
      },
    contentAlignment = Alignment.Center,
  ) {
    Column(
      horizontalAlignment = Alignment.CenterHorizontally,
      verticalArrangement = Arrangement.spacedBy(12.dp),
      modifier = Modifier
        .clip(RoundedCornerShape(22.dp))
        .background(Color(0xF0141824))
        .border(1.dp, Color.White.copy(alpha = 0.14f), RoundedCornerShape(22.dp))
        .padding(horizontal = 24.dp, vertical = 20.dp),
    ) {
      when (status) {
        is ScreenStreamStatus.Connecting, is ScreenStreamStatus.Idle -> {
          CircularProgressIndicator(color = LoungeColors.LiveGreen, strokeWidth = 2.5.dp, modifier = Modifier.size(28.dp))
          Text("正在启动 60fps H.265 屏幕串流…", color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
          Text("${quality.title} · ${quality.detail}", color = LoungeColors.TextSecondary, fontSize = 11.sp)
        }

        is ScreenStreamStatus.Streaming -> {
          CircularProgressIndicator(color = LoungeColors.LiveGreen, strokeWidth = 2.5.dp, modifier = Modifier.size(24.dp))
          Text("正在同步新屏幕画面…", color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        }

        is ScreenStreamStatus.Reconnecting -> {
          CircularProgressIndicator(color = LoungeColors.WarningAmber, strokeWidth = 2.5.dp, modifier = Modifier.size(28.dp))
          Text("连接中断，正在自动重连…", color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
        }

        is ScreenStreamStatus.PermissionDenied -> {
          Text("需要 Mac「录屏权限」", color = LoungeColors.WarningAmber, fontSize = 15.sp, fontWeight = FontWeight.Bold)
          Text(status.message, color = LoungeColors.TextSecondary, fontSize = 12.sp)
        }

        is ScreenStreamStatus.ScreenLocked -> {
          Text("Mac 当前已锁屏", color = LoungeColors.LiveGreen, fontSize = 15.sp, fontWeight = FontWeight.Bold)
          Text(status.message, color = LoungeColors.TextSecondary, fontSize = 12.sp)
        }

        is ScreenStreamStatus.Error -> {
          Text("屏幕共享暂时不可用", color = LoungeColors.ErrorRed, fontSize = 15.sp, fontWeight = FontWeight.Bold)
          Text(status.message, color = LoungeColors.TextSecondary, fontSize = 12.sp)
        }
      }

      if (status !is ScreenStreamStatus.Streaming) {
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
          if (status is ScreenStreamStatus.ScreenLocked) {
            Row(
              modifier = Modifier
                .clip(CircleShape)
                .background(LoungeColors.LiveGreen)
                .clickable { onUnlockMac() }
                .padding(horizontal = 14.dp, vertical = 8.dp),
              verticalAlignment = Alignment.CenterVertically,
              horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
              Icon(Icons.Rounded.LockOpen, contentDescription = null, tint = Color.Black, modifier = Modifier.size(15.dp))
              Text("解锁 Mac", color = Color.Black, fontSize = 12.sp, fontWeight = FontWeight.Bold)
            }
          }
          if (status is ScreenStreamStatus.PermissionDenied) {
            Row(
              modifier = Modifier
                .clip(CircleShape)
                .background(LoungeColors.WarningAmber)
                .clickable { onOpenMacSettings() }
                .padding(horizontal = 14.dp, vertical = 8.dp),
              verticalAlignment = Alignment.CenterVertically,
              horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
              Icon(Icons.Rounded.Settings, contentDescription = null, tint = Color.Black, modifier = Modifier.size(15.dp))
              Text("打开 Mac 设置", color = Color.Black, fontSize = 12.sp, fontWeight = FontWeight.Bold)
            }
          }
          if (status !is ScreenStreamStatus.Connecting && status !is ScreenStreamStatus.Idle) {
            Row(
              modifier = Modifier
                .clip(CircleShape)
                .background(if (status is ScreenStreamStatus.ScreenLocked) Color.White.copy(alpha = 0.14f) else LoungeColors.LiveGreen)
                .clickable { onReconnect() }
                .padding(horizontal = 14.dp, vertical = 8.dp),
              verticalAlignment = Alignment.CenterVertically,
              horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
              val tintColor = if (status is ScreenStreamStatus.ScreenLocked) Color.White else Color.Black
              Icon(Icons.Rounded.Refresh, contentDescription = null, tint = tintColor, modifier = Modifier.size(15.dp))
              Text(if (status is ScreenStreamStatus.PermissionDenied) "已勾选，重试" else "立即重连", color = tintColor, fontSize = 12.sp, fontWeight = FontWeight.Bold)
            }
          }
          Row(
            modifier = Modifier
              .clip(CircleShape)
              .background(Color.White.copy(alpha = 0.12f))
              .clickable { onExit() }
              .padding(horizontal = 14.dp, vertical = 8.dp),
          ) {
            Text("返回遥控", color = Color.White, fontSize = 12.sp, fontWeight = FontWeight.Medium)
          }
        }
      }
    }
  }
}

@Composable
private fun BezelIconButton(
  icon: ImageVector,
  contentDescription: String,
  active: Boolean = false,
  activeColor: Color = LoungeColors.LiveGreen,
  circle: Boolean = false,
  onClick: () -> Unit,
) {
  val shape = if (circle) CircleShape else RoundedCornerShape(10.dp)
  Box(
    modifier = Modifier
      .size(34.dp)
      .clip(shape)
      .background(if (active) activeColor else Color.White.copy(alpha = 0.10f))
      .clickable { onClick() },
    contentAlignment = Alignment.Center,
  ) {
    Icon(
      imageVector = icon,
      contentDescription = contentDescription,
      tint = if (active) Color.Black else Color.White,
      modifier = Modifier.size(18.dp),
    )
  }
}

@Composable
private fun WindowLayoutMenuButton(
  isPortraitDisplay: Boolean,
  isHeadlessMode: Boolean,
  onWindowLayout: (String) -> Unit,
) {
  var expanded by remember { mutableStateOf(false) }
  Box {
    BezelIconButton(
      icon = Icons.AutoMirrored.Rounded.ViewQuilt,
      contentDescription = "窗口缩放与分屏",
      onClick = { expanded = true },
    )
    DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
      DropdownMenuItem(text = { Text("缩小成居中浮窗") }, onClick = { expanded = false; onWindowLayout("compact") })
      DropdownMenuItem(text = { Text("缩小一档 (-15%)") }, onClick = { expanded = false; onWindowLayout("shrink") })
      DropdownMenuItem(text = { Text("放大一档 (+15%)") }, onClick = { expanded = false; onWindowLayout("grow") })
      DropdownMenuItem(text = { Text("铺满当前屏") }, onClick = { expanded = false; onWindowLayout("fill") })
      HorizontalDivider()
      if (!isPortraitDisplay) {
        DropdownMenuItem(text = { Text("左半屏") }, onClick = { expanded = false; onWindowLayout("left") })
        DropdownMenuItem(text = { Text("右半屏") }, onClick = { expanded = false; onWindowLayout("right") })
      }
      DropdownMenuItem(text = { Text("上半屏") }, onClick = { expanded = false; onWindowLayout("top") })
      DropdownMenuItem(text = { Text("下半屏") }, onClick = { expanded = false; onWindowLayout("bottom") })
      HorizontalDivider()
      DropdownMenuItem(text = { Text("拉回该应用所有窗口") }, onClick = { expanded = false; onWindowLayout("pull-all") })
      if (!isHeadlessMode) {
        DropdownMenuItem(text = { Text("恢复电视端 Lounge") }, onClick = { expanded = false; onWindowLayout("restore-lounge") })
      }
      DropdownMenuItem(text = { Text("最小化到程序坞 (⌘M)") }, onClick = { expanded = false; onWindowLayout("minimize") })
      DropdownMenuItem(text = { Text("关闭当前窗口 (⌘W)") }, onClick = { expanded = false; onWindowLayout("close") })
    }
  }
}

@Composable
private fun MoreStreamSettingsDropdown(
  expanded: Boolean,
  onDismiss: () -> Unit,
  quality: StreamQuality,
  sensitivity: Float,
  pointerSmoothMode: String,
  localCursorEnabled: Boolean,
  mouseDockMode: String,
  privacyEnabled: Boolean,
  isHeadlessMode: Boolean,
  onSelectQuality: (StreamQuality) -> Unit,
  onSelectSensitivity: (Float) -> Unit,
  onSelectPointerSmooth: (String) -> Unit,
  onToggleLocalCursor: () -> Unit,
  onSetMouseDockMode: (String) -> Unit,
  onTogglePrivacy: () -> Unit,
  onSummonDock: () -> Unit,
  onRestoreLounge: () -> Unit,
  onToggleOrientation: () -> Unit,
  onHideHud: () -> Unit,
) {
  DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
    StreamQuality.entries.forEach { q ->
      DropdownMenuItem(
        text = { Text("${if (q == quality) "✓ " else ""}画质：${q.title} · ${q.detail}") },
        onClick = { onDismiss(); onSelectQuality(q) },
      )
    }
    HorizontalDivider()
    DropdownMenuItem(
      text = { Text("${if (localCursorEnabled) "✓ " else ""}零延迟本地光标") },
      onClick = { onDismiss(); onToggleLocalCursor() },
    )
    DropdownMenuItem(
      text = { Text("${if (mouseDockMode == "trackpad") "✓ " else ""}鼠键浮条：仅触控板") },
      onClick = { onDismiss(); onSetMouseDockMode("trackpad") },
    )
    DropdownMenuItem(
      text = { Text("${if (mouseDockMode == "always") "✓ " else ""}鼠键浮条：始终显示") },
      onClick = { onDismiss(); onSetMouseDockMode("always") },
    )
    DropdownMenuItem(
      text = { Text("${if (mouseDockMode == "off") "✓ " else ""}鼠键浮条：隐藏") },
      onClick = { onDismiss(); onSetMouseDockMode("off") },
    )
    HorizontalDivider()
    listOf(0.8f to "0.8x 精细", 1.1f to "1.1x 标准", 1.45f to "1.45x 推荐", 1.85f to "1.85x 快捷", 2.4f to "2.4x 极速").forEach { (v, label) ->
      DropdownMenuItem(
        text = { Text("${if (abs(sensitivity - v) < 0.08f) "✓ " else ""}触控灵敏度：$label") },
        onClick = { onDismiss(); onSelectSensitivity(v) },
      )
    }
    HorizontalDivider()
    listOf("auto" to "自动", "off" to "直通 1:1", "on" to "平滑抗抖").forEach { (mode, label) ->
      DropdownMenuItem(
        text = { Text("${if (pointerSmoothMode == mode) "✓ " else ""}指针平滑：$label") },
        onClick = { onDismiss(); onSelectPointerSmooth(mode) },
      )
    }
    HorizontalDivider()
    DropdownMenuItem(
      text = { Text("${if (privacyEnabled) "✓ " else ""}Mac 隐私黑屏遮罩") },
      onClick = { onDismiss(); onTogglePrivacy() },
    )
    DropdownMenuItem(text = { Text("拉回 Dock 栏到当前屏") }, onClick = { onDismiss(); onSummonDock() })
    if (!isHeadlessMode) {
      DropdownMenuItem(text = { Text("恢复电视端 Lounge") }, onClick = { onDismiss(); onRestoreLounge() })
    }
    DropdownMenuItem(text = { Text("切换横屏 / 竖屏") }, onClick = { onDismiss(); onToggleOrientation() })
    DropdownMenuItem(text = { Text("隐藏工具栏（沉浸模式）") }, onClick = { onDismiss(); onHideHud() })
  }
}

@Composable
private fun PortraitTopBezelBar(
  modifier: Modifier,
  status: ScreenStreamStatus,
  statsFlow: StateFlow<StreamLiveStats>,
  videoSize: VideoDimensions,
  showStatsCard: Boolean,
  accentColor: Color,
  controlMode: ScreenControlMode,
  audioEnabled: Boolean,
  virtualActive: Boolean,
  virtualRequested: Boolean,
  displays: List<StreamDisplayInfo>,
  activeDisplayId: Int,
  quality: StreamQuality,
  sensitivity: Float,
  pointerSmoothMode: String,
  localCursorEnabled: Boolean,
  mouseDockMode: String,
  privacyEnabled: Boolean,
  isHeadlessMode: Boolean,
  onExit: () -> Unit,
  onToggleStats: () -> Unit,
  onToggleControlMode: () -> Unit,
  onToggleAudio: () -> Unit,
  onSelectDisplay: (Int) -> Unit,
  onToggleVirtualDisplay: () -> Unit,
  onPullClipboard: () -> Unit,
  onPushClipboard: () -> Unit,
  onPushClipboardAndPaste: () -> Unit,
  onSelectQuality: (StreamQuality) -> Unit,
  onSelectSensitivity: (Float) -> Unit,
  onSelectPointerSmooth: (String) -> Unit,
  onToggleLocalCursor: () -> Unit,
  onSetMouseDockMode: (String) -> Unit,
  onTogglePrivacy: () -> Unit,
  onSummonDock: () -> Unit,
  onRestoreLounge: () -> Unit,
  onToggleOrientation: () -> Unit,
  onHideHud: () -> Unit,
) {
  var showDisplayMenu by remember { mutableStateOf(false) }
  var showClipMenu by remember { mutableStateOf(false) }
  var showMoreMenu by remember { mutableStateOf(false) }

  Row(
    modifier = modifier
      .background(LoungeColors.BezelDark)
      .padding(horizontal = 10.dp),
    verticalAlignment = Alignment.CenterVertically,
    horizontalArrangement = Arrangement.spacedBy(6.dp),
  ) {
    BezelIconButton(icon = Icons.Rounded.Close, contentDescription = "退出屏幕控制", circle = true, onClick = onExit)

    IsolatedLiveStatusPill(
      status = status,
      statsFlow = statsFlow,
      videoSize = videoSize,
      showStatsCard = showStatsCard,
      accentColor = accentColor,
      onClick = onToggleStats,
    )

    Spacer(modifier = Modifier.weight(1f))

    // Direct Touch <-> Trackpad quick toggle
    BezelIconButton(
      icon = if (controlMode == ScreenControlMode.TRACKPAD) Icons.Rounded.Mouse else Icons.Rounded.TouchApp,
      contentDescription = controlMode.title,
      active = controlMode == ScreenControlMode.TRACKPAD,
      activeColor = Color.White,
      circle = true,
      onClick = onToggleControlMode,
    )

    // Display switcher
    Box {
      BezelIconButton(
        icon = Icons.Rounded.DesktopWindows,
        contentDescription = "切换屏幕与虚拟屏",
        active = virtualActive || virtualRequested,
        activeColor = Color(0xFF64D2FF),
        circle = true,
        onClick = { showDisplayMenu = true },
      )
      DropdownMenu(expanded = showDisplayMenu, onDismissRequest = { showDisplayMenu = false }) {
        DropdownMenuItem(
          text = { Text(if (virtualRequested) "✓ 手机专属虚拟自适应屏" else "开启手机专属虚拟自适应屏（推荐折叠屏）") },
          onClick = {
            showDisplayMenu = false
            onToggleVirtualDisplay()
          },
        )
        HorizontalDivider()
        displays.filter { it.isVirtual != true }.forEach { disp ->
          val selected = !virtualRequested && disp.id == activeDisplayId
          DropdownMenuItem(
            text = { Text("${if (selected) "✓ " else ""}${if (disp.isBuiltIn) "Mac 内屏" else disp.label} (${disp.width}×${disp.height})") },
            onClick = {
              showDisplayMenu = false
              onSelectDisplay(disp.id)
            },
          )
        }
      }
    }

    // Bidirectional clipboard menu (including Push + Paste ⌘V!)
    Box {
      BezelIconButton(
        icon = Icons.Rounded.ContentCopy,
        contentDescription = "双向剪贴板",
        circle = true,
        onClick = { showClipMenu = true },
      )
      DropdownMenu(expanded = showClipMenu, onDismissRequest = { showClipMenu = false }) {
        DropdownMenuItem(text = { Text("发送手机剪贴板 → Mac") }, onClick = { showClipMenu = false; onPushClipboard() })
        DropdownMenuItem(text = { Text("发送并直接粘贴到 Mac (⌘V)") }, onClick = { showClipMenu = false; onPushClipboardAndPaste() })
        HorizontalDivider()
        DropdownMenuItem(text = { Text("读取 Mac 剪贴板 → 手机") }, onClick = { showClipMenu = false; onPullClipboard() })
      }
    }

    // 1-tap Audio Routing
    BezelIconButton(
      icon = Icons.Rounded.Headphones,
      contentDescription = "声音投到手机",
      active = audioEnabled,
      circle = true,
      onClick = onToggleAudio,
    )

    // More Settings Menu
    Box {
      BezelIconButton(
        icon = Icons.Rounded.MoreHoriz,
        contentDescription = "更多设置",
        circle = true,
        onClick = { showMoreMenu = true },
      )
      MoreStreamSettingsDropdown(
        expanded = showMoreMenu,
        onDismiss = { showMoreMenu = false },
        quality = quality,
        sensitivity = sensitivity,
        pointerSmoothMode = pointerSmoothMode,
        localCursorEnabled = localCursorEnabled,
        mouseDockMode = mouseDockMode,
        privacyEnabled = privacyEnabled,
        isHeadlessMode = isHeadlessMode,
        onSelectQuality = onSelectQuality,
        onSelectSensitivity = onSelectSensitivity,
        onSelectPointerSmooth = onSelectPointerSmooth,
        onToggleLocalCursor = onToggleLocalCursor,
        onSetMouseDockMode = onSetMouseDockMode,
        onTogglePrivacy = onTogglePrivacy,
        onSummonDock = onSummonDock,
        onRestoreLounge = onRestoreLounge,
        onToggleOrientation = onToggleOrientation,
        onHideHud = onHideHud,
      )
    }
  }
}

@Composable
private fun PortraitBottomBezelBar(
  modifier: Modifier,
  activeRunningApp: MacRunningApp?,
  showAppsTray: Boolean,
  isPortraitDisplay: Boolean,
  isHeadlessMode: Boolean,
  onToggleAppsTray: () -> Unit,
  onSpotlight: () -> Unit,
  onWindowLayout: (String) -> Unit,
  onMissionControl: () -> Unit,
  onSpaceLeft: () -> Unit,
  onSpaceRight: () -> Unit,
  onRightClick: () -> Unit,
  onOpenKeyboard: () -> Unit,
) {
  Row(
    modifier = modifier
      .background(LoungeColors.BezelDark)
      .padding(horizontal = 10.dp),
    verticalAlignment = Alignment.CenterVertically,
    horizontalArrangement = Arrangement.spacedBy(5.dp),
  ) {
    // Active Mac App Switcher button showing live app icon!
    Row(
      modifier = Modifier
        .height(36.dp)
        .clip(RoundedCornerShape(10.dp))
        .background(Color.White.copy(alpha = if (showAppsTray) 0.18f else 0.08f))
        .clickable { onToggleAppsTray() }
        .padding(horizontal = 8.dp),
      verticalAlignment = Alignment.CenterVertically,
      horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
      MacAppIconView(app = activeRunningApp, size = 22.dp)
      if (showAppsTray) {
        Icon(Icons.Rounded.KeyboardArrowDown, contentDescription = null, tint = Color.White.copy(alpha = 0.75f), modifier = Modifier.size(14.dp))
      }
    }

    Spacer(modifier = Modifier.weight(1f))

    BezelIconButton(icon = Icons.Rounded.Search, contentDescription = "聚焦搜索", onClick = onSpotlight)
    WindowLayoutMenuButton(isPortraitDisplay = isPortraitDisplay, isHeadlessMode = isHeadlessMode, onWindowLayout = onWindowLayout)
    BezelIconButton(icon = Icons.Rounded.ViewCarousel, contentDescription = "调度中心", onClick = onMissionControl)
    BezelIconButton(icon = Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "左桌面", onClick = onSpaceLeft)
    BezelIconButton(icon = Icons.AutoMirrored.Rounded.ArrowForward, contentDescription = "右桌面", onClick = onSpaceRight)
    BezelIconButton(icon = Icons.Rounded.AdsClick, contentDescription = "发送右键", onClick = onRightClick)
    BezelIconButton(icon = Icons.Rounded.Keyboard, contentDescription = "键盘输入", onClick = onOpenKeyboard)
  }
}

@Composable
private fun LandscapeLeftRail(
  modifier: Modifier,
  status: ScreenStreamStatus,
  statsFlow: StateFlow<StreamLiveStats>,
  showStatsCard: Boolean,
  controlMode: ScreenControlMode,
  activeRunningApp: MacRunningApp?,
  showAppsTray: Boolean,
  accentColor: Color,
  onExit: () -> Unit,
  onToggleStats: () -> Unit,
  onToggleControlMode: () -> Unit,
  onOpenKeyboard: () -> Unit,
  onToggleAppsTray: () -> Unit,
) {
  Column(
    modifier = modifier
      .background(LoungeColors.BezelDark)
      .verticalScroll(rememberScrollState())
      .padding(vertical = 10.dp),
    horizontalAlignment = Alignment.CenterHorizontally,
    verticalArrangement = Arrangement.spacedBy(10.dp),
  ) {
    BezelIconButton(icon = Icons.Rounded.Close, contentDescription = "退出", circle = true, onClick = onExit)
    IsolatedLandscapeFpsBadge(status = status, statsFlow = statsFlow, showStatsCard = showStatsCard, onClick = onToggleStats)
    BezelIconButton(
      icon = if (controlMode == ScreenControlMode.TRACKPAD) Icons.Rounded.Mouse else Icons.Rounded.TouchApp,
      contentDescription = controlMode.title,
      active = controlMode == ScreenControlMode.TRACKPAD,
      activeColor = Color.White,
      onClick = onToggleControlMode,
    )
    BezelIconButton(icon = Icons.Rounded.Keyboard, contentDescription = "键盘", onClick = onOpenKeyboard)

    Spacer(modifier = Modifier.weight(1f, fill = false))

    Box(
      modifier = Modifier
        .size(36.dp)
        .clip(RoundedCornerShape(10.dp))
        .background(Color.White.copy(alpha = if (showAppsTray) 0.22f else 0.09f))
        .border(1.dp, if (showAppsTray) accentColor.copy(alpha = 0.85f) else Color.Transparent, RoundedCornerShape(10.dp))
        .clickable { onToggleAppsTray() },
      contentAlignment = Alignment.Center,
    ) {
      MacAppIconView(app = activeRunningApp, size = 25.dp)
    }
  }
}

@Composable
private fun LandscapeRightRail(
  modifier: Modifier,
  audioEnabled: Boolean,
  virtualActive: Boolean,
  virtualRequested: Boolean,
  displays: List<StreamDisplayInfo>,
  activeDisplayId: Int,
  quality: StreamQuality,
  sensitivity: Float,
  pointerSmoothMode: String,
  localCursorEnabled: Boolean,
  mouseDockMode: String,
  privacyEnabled: Boolean,
  isPortraitDisplay: Boolean,
  isHeadlessMode: Boolean,
  onPullClipboard: () -> Unit,
  onPushClipboard: () -> Unit,
  onPushClipboardAndPaste: () -> Unit,
  onSelectDisplay: (Int) -> Unit,
  onToggleVirtualDisplay: () -> Unit,
  onToggleAudio: () -> Unit,
  onSelectQuality: (StreamQuality) -> Unit,
  onSelectSensitivity: (Float) -> Unit,
  onSelectPointerSmooth: (String) -> Unit,
  onToggleLocalCursor: () -> Unit,
  onSetMouseDockMode: (String) -> Unit,
  onTogglePrivacy: () -> Unit,
  onSummonDock: () -> Unit,
  onRestoreLounge: () -> Unit,
  onToggleOrientation: () -> Unit,
  onHideHud: () -> Unit,
  onSpotlight: () -> Unit,
  onWindowLayout: (String) -> Unit,
  onMissionControl: () -> Unit,
  onSpaceLeft: () -> Unit,
  onSpaceRight: () -> Unit,
  onRightClick: () -> Unit,
  onSendEsc: () -> Unit,
) {
  var showClipMenu by remember { mutableStateOf(false) }
  var showDisplayMenu by remember { mutableStateOf(false) }
  var showMoreMenu by remember { mutableStateOf(false) }
  var showCmdMenu by remember { mutableStateOf(false) }

  Column(
    modifier = modifier
      .background(LoungeColors.BezelDark)
      .verticalScroll(rememberScrollState())
      .padding(vertical = 10.dp),
    horizontalAlignment = Alignment.CenterHorizontally,
    verticalArrangement = Arrangement.spacedBy(10.dp),
  ) {
    Box {
      BezelIconButton(icon = Icons.Rounded.ContentCopy, contentDescription = "剪贴板", circle = true, onClick = { showClipMenu = true })
      DropdownMenu(expanded = showClipMenu, onDismissRequest = { showClipMenu = false }) {
        DropdownMenuItem(text = { Text("发送手机剪贴板 → Mac") }, onClick = { showClipMenu = false; onPushClipboard() })
        DropdownMenuItem(text = { Text("发送并粘贴到 Mac (⌘V)") }, onClick = { showClipMenu = false; onPushClipboardAndPaste() })
        HorizontalDivider()
        DropdownMenuItem(text = { Text("读取 Mac 剪贴板 → 手机") }, onClick = { showClipMenu = false; onPullClipboard() })
      }
    }

    Box {
      BezelIconButton(
        icon = Icons.Rounded.DesktopWindows,
        contentDescription = "屏幕切换",
        active = virtualActive || virtualRequested,
        activeColor = Color(0xFF64D2FF),
        circle = true,
        onClick = { showDisplayMenu = true },
      )
      DropdownMenu(expanded = showDisplayMenu, onDismissRequest = { showDisplayMenu = false }) {
        DropdownMenuItem(
          text = { Text(if (virtualRequested) "✓ 虚拟自适应屏" else "开启虚拟自适应屏") },
          onClick = { showDisplayMenu = false; onToggleVirtualDisplay() },
        )
        HorizontalDivider()
        displays.filter { it.isVirtual != true }.forEach { d ->
          DropdownMenuItem(
            text = { Text("${if (!virtualRequested && d.id == activeDisplayId) "✓ " else ""}${if (d.isBuiltIn) "Mac 内屏" else d.label}") },
            onClick = { showDisplayMenu = false; onSelectDisplay(d.id) },
          )
        }
      }
    }

    BezelIconButton(icon = Icons.Rounded.Headphones, contentDescription = "声音", active = audioEnabled, circle = true, onClick = onToggleAudio)

    Box {
      BezelIconButton(icon = Icons.Rounded.MoreHoriz, contentDescription = "更多", circle = true, onClick = { showMoreMenu = true })
      MoreStreamSettingsDropdown(
        expanded = showMoreMenu,
        onDismiss = { showMoreMenu = false },
        quality = quality,
        sensitivity = sensitivity,
        pointerSmoothMode = pointerSmoothMode,
        localCursorEnabled = localCursorEnabled,
        mouseDockMode = mouseDockMode,
        privacyEnabled = privacyEnabled,
        isHeadlessMode = isHeadlessMode,
        onSelectQuality = onSelectQuality,
        onSelectSensitivity = onSelectSensitivity,
        onSelectPointerSmooth = onSelectPointerSmooth,
        onToggleLocalCursor = onToggleLocalCursor,
        onSetMouseDockMode = onSetMouseDockMode,
        onTogglePrivacy = onTogglePrivacy,
        onSummonDock = onSummonDock,
        onRestoreLounge = onRestoreLounge,
        onToggleOrientation = onToggleOrientation,
        onHideHud = onHideHud,
      )
    }

    Spacer(modifier = Modifier.weight(1f, fill = false))

    BezelIconButton(icon = Icons.Rounded.Search, contentDescription = "聚焦搜索", onClick = onSpotlight)
    WindowLayoutMenuButton(isPortraitDisplay = isPortraitDisplay, isHeadlessMode = isHeadlessMode, onWindowLayout = onWindowLayout)
    BezelIconButton(icon = Icons.Rounded.ViewCarousel, contentDescription = "调度中心", onClick = onMissionControl)

    Box {
      BezelIconButton(icon = Icons.Rounded.KeyboardCommandKey, contentDescription = "快捷指令", onClick = { showCmdMenu = true })
      DropdownMenu(expanded = showCmdMenu, onDismissRequest = { showCmdMenu = false }) {
        DropdownMenuItem(text = { Text("向左切换桌面") }, onClick = { showCmdMenu = false; onSpaceLeft() })
        DropdownMenuItem(text = { Text("向右切换桌面") }, onClick = { showCmdMenu = false; onSpaceRight() })
        HorizontalDivider()
        DropdownMenuItem(text = { Text("拉回 Dock 栏到当前屏") }, onClick = { showCmdMenu = false; onSummonDock() })
        DropdownMenuItem(text = { Text("发送右键点击") }, onClick = { showCmdMenu = false; onRightClick() })
        DropdownMenuItem(text = { Text("发送 Esc") }, onClick = { showCmdMenu = false; onSendEsc() })
        DropdownMenuItem(text = { Text("隐藏工具栏") }, onClick = { showCmdMenu = false; onHideHud() })
      }
    }
  }
}

/**
 * Single-slot rock-solid inline Mac live keyboard dock:
 * - `BasicTextField` stays in ONE fixed composition slot regardless of `compactLandscape`, so IME focus
 *   is NEVER destroyed when the system keyboard rises or layout dimensions shift!
 * - Explicitly requests both FocusRequester, SoftwareKeyboardController, and WindowInsetsControllerCompat.show(ime)
 *   so immersive fullscreen mode on OriginOS / Android 14-17 reliably raises and keeps the keyboard open!
 */
@Composable
private fun InlineMacKeyboardDock(
  modifier: Modifier,
  compactLandscape: Boolean,
  inputReady: Boolean,
  resetNonce: Long,
  stickyCtrl: Boolean,
  stickyOpt: Boolean,
  stickyShift: Boolean,
  stickyCmd: Boolean,
  onToggleCtrl: () -> Unit,
  onToggleOpt: () -> Unit,
  onToggleShift: () -> Unit,
  onToggleCmd: () -> Unit,
  onCommitDiff: (Int, String) -> Boolean,
  onKey: (String) -> Unit,
  onShortcut: (String) -> Unit,
  onOpenBatchSheet: () -> Unit,
  onDismiss: () -> Unit,
) {
  val view = LocalView.current
  val focusRequester = remember { FocusRequester() }
  val keyboardController = LocalSoftwareKeyboardController.current
  val sentinel = "\u200B"
  var tfv by remember { mutableStateOf(TextFieldValue(sentinel, TextRange(1))) }
  var syncedText by remember { mutableStateOf("") }
  val hasSticky = stickyCtrl || stickyOpt || stickyShift || stickyCmd

  fun resetBuffer() {
    syncedText = ""
    tfv = TextFieldValue(sentinel, TextRange(1))
  }

  LaunchedEffect(inputReady, resetNonce) {
    if (!inputReady || resetNonce > 0L) resetBuffer()
  }

  LaunchedEffect(Unit) {
    // Allow first frame of dock layout to attach to window before requesting IME focus (critical on OriginOS!)
    delay(40)
    runCatching { focusRequester.requestFocus() }
    keyboardController?.show()
    val window = (view.context as? Activity)?.window
    if (window != null) {
      WindowCompat.getInsetsController(window, view).show(WindowInsetsCompat.Type.ime())
    }
  }

  fun dispatchResettingKey(key: String) {
    resetBuffer()
    onKey(key)
  }

  fun dispatchResettingShortcut(combo: String) {
    resetBuffer()
    onShortcut(combo)
  }

  val modifierRibbon: @Composable (Modifier) -> Unit = { ribMod ->
    Row(
      modifier = ribMod.horizontalScroll(rememberScrollState()),
      horizontalArrangement = Arrangement.spacedBy(5.dp),
      verticalAlignment = Alignment.CenterVertically,
    ) {
      KeyChip("Esc") { dispatchResettingKey("escape") }
      KeyChip("⇥") { dispatchResettingKey("tab") }
      KeyChip("⌃", active = stickyCtrl) { onToggleCtrl() }
      KeyChip("⌥", active = stickyOpt) { onToggleOpt() }
      KeyChip("⇧", active = stickyShift) { onToggleShift() }
      KeyChip("⌘", active = stickyCmd) { onToggleCmd() }
      KeyIconChip(Icons.AutoMirrored.Rounded.KeyboardArrowLeft) { dispatchResettingKey("left") }
      KeyIconChip(Icons.Rounded.KeyboardArrowUp) { dispatchResettingKey("up") }
      KeyIconChip(Icons.Rounded.KeyboardArrowDown) { dispatchResettingKey("down") }
      KeyIconChip(Icons.AutoMirrored.Rounded.KeyboardArrowRight) { dispatchResettingKey("right") }
      KeyChip("⌘Space") { dispatchResettingShortcut("cmd+space") }
      KeyChip("⌘C") { dispatchResettingShortcut("cmd+c") }
      KeyChip("⌘V") { dispatchResettingShortcut("cmd+v") }
      KeyChip("⌘Z") { dispatchResettingShortcut("cmd+z") }
      KeyChip("⌘A") { dispatchResettingShortcut("cmd+a") }
      KeyChip("⌘Tab") { dispatchResettingShortcut("cmd+tab") }
      KeyChip("⌘W") { dispatchResettingShortcut("cmd+w") }
    }
  }

  Column(
    modifier = modifier
      .background(Color(0xFA0E1018))
      .border(0.6.dp, Color.White.copy(alpha = 0.12f))
      .padding(horizontal = 8.dp, vertical = 6.dp),
    verticalArrangement = Arrangement.spacedBy(5.dp),
  ) {
    // Row 1: ALWAYS holds BasicTextField in the EXACT same composition slot!
    Row(
      modifier = Modifier.fillMaxWidth(),
      verticalAlignment = Alignment.CenterVertically,
      horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
      Box(
        modifier = (if (compactLandscape) Modifier.width(164.dp) else Modifier.weight(1f))
          .height(if (compactLandscape) 32.dp else 36.dp)
          .clip(RoundedCornerShape(10.dp))
          .background(Color.White.copy(alpha = 0.10f))
          .border(
            0.9.dp,
            if (hasSticky) Color(0xCCFFD60A) else LoungeColors.LiveGreen.copy(alpha = 0.48f),
            RoundedCornerShape(10.dp),
          )
          .padding(horizontal = 10.dp),
        contentAlignment = Alignment.CenterStart,
      ) {
        val visibleBuffer = tfv.text.replace(sentinel, "")
        if (visibleBuffer.isEmpty()) {
          Text(
            text = if (hasSticky) "已锁定修饰键，按下字母即触发" else if (compactLandscape) "实时输入 / 语音" else "实时打字 / 拼音 / 语音输入…",
            color = if (hasSticky) Color(0xFFFFD60A) else Color.White.copy(alpha = 0.42f),
            fontSize = 12.sp,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
          )
        }
        BasicTextField(
          value = tfv,
          onValueChange = { next ->
            if (next.text.isEmpty()) {
              onKey("backspace")
              resetBuffer()
              return@BasicTextField
            }
            tfv = next
            if (next.composition == null) {
              val clean = next.text.replace(sentinel, "")
              val diff = ScreenGeometry.computeLiveDiff(syncedText, clean)
              if (diff.deleteCount > 0 || diff.insert.isNotEmpty()) {
                val consumedAsShortcut = onCommitDiff(diff.deleteCount, diff.insert)
                if (consumedAsShortcut) {
                  resetBuffer()
                  return@BasicTextField
                }
              }
              syncedText = clean
              if (clean.length > 180) {
                resetBuffer()
              }
            }
          },
          textStyle = TextStyle(color = LoungeColors.LiveGreen, fontSize = 13.sp, fontWeight = FontWeight.Medium),
          cursorBrush = SolidColor(LoungeColors.LiveGreen),
          singleLine = true,
          keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
          keyboardActions = KeyboardActions(
            onSend = {
              onKey("return")
              resetBuffer()
            },
          ),
          modifier = Modifier
            .fillMaxWidth()
            .focusRequester(focusRequester)
            .onPreviewKeyEvent { ev ->
              if (ev.type == KeyEventType.KeyDown && ev.key == Key.Backspace && tfv.text == sentinel) {
                onKey("backspace")
                true
              } else {
                false
              }
            },
        )
      }

      MiniDockKey("⌫", compact = compactLandscape) {
        dispatchResettingKey("backspace")
      }
      MiniDockKey("⏎", accent = true, compact = compactLandscape) {
        dispatchResettingKey("return")
      }

      if (compactLandscape) {
        modifierRibbon(Modifier.weight(1f))
      } else {
        MiniDockKey("整段", compact = false) {
          keyboardController?.hide()
          onOpenBatchSheet()
        }
      }

      BezelIconButton(
        icon = Icons.Rounded.KeyboardHide,
        contentDescription = "收起键盘",
        onClick = {
          keyboardController?.hide()
          val window = (view.context as? Activity)?.window
          if (window != null) {
            WindowCompat.getInsetsController(window, view).hide(WindowInsetsCompat.Type.ime())
          }
          onDismiss()
        },
      )
    }

    if (!compactLandscape) {
      modifierRibbon(Modifier.fillMaxWidth())
    }
  }
}

@Composable
private fun MiniDockKey(
  label: String,
  accent: Boolean = false,
  compact: Boolean = false,
  onClick: () -> Unit,
) {
  Box(
    modifier = Modifier
      .height(if (compact) 32.dp else 36.dp)
      .clip(RoundedCornerShape(9.dp))
      .background(if (accent) LoungeColors.LiveGreen else Color.White.copy(alpha = 0.12f))
      .clickable { onClick() }
      .padding(horizontal = if (compact) 9.dp else 10.dp),
    contentAlignment = Alignment.Center,
  ) {
    Text(
      text = label,
      color = if (accent) Color.Black else Color.White,
      fontSize = 12.sp,
      fontWeight = FontWeight.SemiBold,
      maxLines = 1,
    )
  }
}

@Composable
private fun KeyChip(label: String, active: Boolean = false, onClick: () -> Unit) {
  Box(
    modifier = Modifier
      .height(30.dp)
      .clip(RoundedCornerShape(8.dp))
      .background(if (active) LoungeColors.LiveGreen else Color.White.copy(alpha = 0.11f))
      .clickable { onClick() }
      .padding(horizontal = 9.dp),
    contentAlignment = Alignment.Center,
  ) {
    Text(
      text = label,
      color = if (active) Color.Black else Color.White,
      fontSize = 11.sp,
      fontWeight = FontWeight.SemiBold,
    )
  }
}

@Composable
private fun KeyIconChip(icon: ImageVector, onClick: () -> Unit) {
  Box(
    modifier = Modifier
      .size(30.dp)
      .clip(RoundedCornerShape(8.dp))
      .background(Color.White.copy(alpha = 0.11f))
      .clickable { onClick() },
    contentAlignment = Alignment.Center,
  ) {
    Icon(icon, contentDescription = null, tint = Color.White, modifier = Modifier.size(16.dp))
  }
}
