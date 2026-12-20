package com.lounge.remote.ui

import android.os.SystemClock
import android.view.HapticFeedbackConstants
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeOff
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.CenterFocusWeak
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.FastForward
import androidx.compose.material.icons.rounded.FastRewind
import androidx.compose.material.icons.rounded.Movie
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.ViewCarousel
import androidx.compose.material.icons.rounded.ZoomIn
import androidx.compose.material.icons.rounded.ZoomOut
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.changedToUp
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.lounge.remote.ui.theme.LoungeColors
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt

sealed class TrackpadScrubState {
  data object None : TrackpadScrubState()
  data class Volume(val pct: Int) : TrackpadScrubState()
  data class Seek(val deltaSec: Double) : TrackpadScrubState()
  data class Pinch(val scale: Double) : TrackpadScrubState()
  data class Space(val offset: Double) : TrackpadScrubState()
  data class Mission(val offset: Double) : TrackpadScrubState()
}

/**
 * Exact Apple Magic Trackpad velocity curve matching iOS `TrackpadView.swift` & `ScreenShareView.swift`:
 * ultra-precise ~0.72x at micro-crawl, smooth effortless flick across 4K/5K desktops.
 */
object TrackpadPhysics {
  fun applyAcceleration(
    dxDp: Double,
    dyDp: Double,
    dtMs: Double,
    sensitivity: Double,
    prevSmoothSpeed: Double,
  ): Triple<Double, Double, Double> {
    val dist = hypot(dxDp, dyDp)
    if (dist <= 0.001 || dist >= 120.0) {
      return Triple(0.0, 0.0, prevSmoothSpeed)
    }
    val safeDtMs = dtMs.coerceIn(6.0, 40.0)
    val instSpeed = min(4.2, dist / safeDtMs)
    val smoothSpeed = prevSmoothSpeed * 0.80 + instSpeed * 0.20
    val curve = 0.72 + 1.55 * smoothSpeed.pow(1.25) + 0.65 * smoothSpeed
    val gain = min(7.2, curve * sensitivity)
    return Triple(dxDp * gain, dyDp * gain, smoothSpeed)
  }

  /** Smart non-linear seek curve matching iOS `smartSeekSeconds` (±5.6s fine, ±54s half, ±180s full). */
  fun smartSeekSeconds(dxDp: Double, trackpadWidthDp: Double): Double {
    val span = max(240.0, trackpadWidthDp * 0.86)
    val u = (dxDp / span).coerceIn(-1.0, 1.0)
    val mag = abs(u)
    val raw = 45.0 * mag + 135.0 * mag.pow(2.1)
    if (raw < 1.5) return 0.0
    return (if (u >= 0) 1.0 else -1.0) * raw
  }
}

/**
 * 120Hz zero-deadzone multi-touch Trackpad surface matching iOS `TrackpadUIView`:
 * - Single finger: 2.2dp anchor (zero lift jitter), Apple acceleration curve, tap click,
 *   double-tap-and-hold drag (`<260ms`), AND real 0.38s hold-to-drag (select text / move windows)!
 * - Two fingers: natural scroll / pinch-to-zoom OR fullscreen Media Gesture (vertical volume / horizontal smart seek)
 * - Three fingers: real-time macOS Spaces & Mission Control DockSwipe
 * - Touch-following radial accent glow + live centered Scrub Preview HUD + guaranteed `try/finally` cleanup.
 */
@Composable
fun TrackpadSurface(
  modifier: Modifier = Modifier,
  accentColor: Color,
  sensitivity: Float,
  currentVolume: Int,
  mediaGestureMode: Boolean,
  dragLocked: Boolean,
  currentTitle: String,
  hasMultipleDisplays: Boolean = false,
  onToggleMediaMode: () -> Unit,
  onCenterCursor: () -> Unit,
  onMove: (Double, Double) -> Unit,
  onClick: (String) -> Unit,
  onDragChanged: (Boolean) -> Unit,
  onScroll: (Double, Double) -> Unit,
  onScrollEnd: () -> Unit,
  onPinchZoom: (Double, Int) -> Unit,
  onDockSwipe: (Double, Int, Int) -> Unit,
  onVolumeScrub: (Int) -> Unit,
  onSeekScrub: (Double, Int) -> Unit,
) {
  val view = LocalView.current
  val scope = rememberCoroutineScope()
  val density = LocalDensity.current.density.toDouble().coerceAtLeast(1.0)

  val latestSensitivity by rememberUpdatedState(sensitivity.toDouble())
  val latestVolume by rememberUpdatedState(currentVolume)
  val latestMediaMode by rememberUpdatedState(mediaGestureMode)
  val latestOnMove by rememberUpdatedState(onMove)
  val latestOnClick by rememberUpdatedState(onClick)
  val latestOnDragChanged by rememberUpdatedState(onDragChanged)
  val latestOnScroll by rememberUpdatedState(onScroll)
  val latestOnScrollEnd by rememberUpdatedState(onScrollEnd)
  val latestOnPinchZoom by rememberUpdatedState(onPinchZoom)
  val latestOnDockSwipe by rememberUpdatedState(onDockSwipe)
  val latestOnVolumeScrub by rememberUpdatedState(onVolumeScrub)
  val latestOnSeekScrub by rememberUpdatedState(onSeekScrub)

  val glowPosState = remember { mutableStateOf<Offset?>(null) }
  var activeScrub by remember { mutableStateOf<TrackpadScrubState>(TrackpadScrubState.None) }

  val effectiveAccent = if (dragLocked) LoungeColors.WarningAmber else accentColor
  val shape = RoundedCornerShape(26.dp)

  Box(
    modifier = modifier
      .clip(shape)
      .background(
        Brush.linearGradient(
          listOf(Color.White.copy(alpha = 0.08f), Color.White.copy(alpha = 0.03f)),
        ),
      )
      .border(1.dp, Color.White.copy(alpha = 0.14f), shape)
      .pointerInput(Unit) {
        var lastTapUpTimeMs = 0L

        awaitEachGesture {
          // Require unconsumed down so internal child buttons NEVER fire remote left-clicks
          val first = awaitFirstDown(requireUnconsumed = true)
          val startTimeMs = SystemClock.uptimeMillis()
          var lastTimeMs = startTimeMs
          val origin = first.position
          var lastPos = first.position
          var maxPointers = 1
          var movedEnough = false
          var smoothSpeed = 0.0
          var gestureEnded = false

          val dragArmed = (startTimeMs - lastTapUpTimeMs) in 1L..260L
          var dragging = false
          glowPosState.value = origin

          var twoOriginMid = Offset.Zero
          var twoLastMid = Offset.Zero
          var twoOriginDist = 0f
          var twoLastDist = 0f
          var twoMode = 0 // 0=undecided, 1=scroll, 2=pinch, 3=mediaVol, 4=mediaSeek
          var twoStartVol = latestVolume
          var twoLastSentVol = -1
          var twoSeekDelta = 0.0
          var twoLastSentSeek = Int.MIN_VALUE
          var pinchScale = 1.0

          var threeOrigin = Offset.Zero
          var threeAxis = 0
          var threeOffset = 0.0
          var threeStartMs = 0L

          // True 0.38s hold-to-drag timer (fires even when finger stays 100% motionless!)
          var longPressJob: Job? = scope.launch {
            delay(380L)
            if (!gestureEnded && maxPointers == 1 && !movedEnough && !dragging) {
              dragging = true
              movedEnough = true
              smoothSpeed = 0.0
              view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
              latestOnDragChanged(true)
            }
          }

          fun cancelLongPress() {
            longPressJob?.cancel()
            longPressJob = null
          }

          fun finishTwoFingerMode(cancelled: Boolean) {
            when (twoMode) {
              1 -> latestOnScrollEnd()
              2 -> latestOnPinchZoom(0.0, if (cancelled) 8 else 4)
              4 -> latestOnSeekScrub(twoSeekDelta, if (cancelled) 2 else 1)
            }
            twoMode = 0
            activeScrub = TrackpadScrubState.None
          }

          fun finishThreeFingerMode(cancelled: Boolean) {
            if (threeAxis == 0) return
            val axis = threeAxis
            val offset = threeOffset
            val elapsed = SystemClock.uptimeMillis() - threeStartMs
            threeAxis = 0
            threeOffset = 0.0
            activeScrub = TrackpadScrubState.None
            val quick = !cancelled && elapsed < 300L && abs(offset) >= 0.09
            val commit = !cancelled && (abs(offset) >= 0.16 || quick)
            if (commit) {
              val boosted = (if (offset >= 0) 1.0 else -1.0) * max(abs(offset), 0.48)
              view.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
              latestOnDockSwipe(boosted, axis, 4)
            } else {
              latestOnDockSwipe(offset, axis, 8)
            }
          }

          try {
            while (true) {
              val event = awaitPointerEvent()
              val active = event.changes.filter { it.pressed }
              val count = active.size
              if (event.changes.any { it.isConsumed } || (count == 0 && event.changes.none { it.changedToUp() })) {
                break
              }
              if (count > maxPointers) {
                maxPointers = count
                cancelLongPress()
              }

              if (count == 0) {
                gestureEnded = true
                cancelLongPress()
                glowPosState.value = null
                val elapsedMs = SystemClock.uptimeMillis() - startTimeMs
                when {
                  dragging -> {
                    dragging = false
                    latestOnDragChanged(false)
                  }

                  threeAxis != 0 -> finishThreeFingerMode(cancelled = false)
                  twoMode != 0 -> finishTwoFingerMode(cancelled = false)
                  !movedEnough && elapsedMs <= 280L -> {
                    if (maxPointers == 1) {
                      view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                      latestOnClick("left")
                      lastTapUpTimeMs = SystemClock.uptimeMillis()
                    } else if (maxPointers == 2) {
                      view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                      latestOnClick("right")
                    }
                  }
                }
                break
              }

              if (count >= 2) {
                cancelLongPress()
                if (dragging) {
                  dragging = false
                  latestOnDragChanged(false)
                }
              }

              if (count >= 3 && twoMode != 0) {
                finishTwoFingerMode(cancelled = true)
              }

              if (count == 1 && maxPointers == 1) {
                val cur = active[0].position
                glowPosState.value = cur
                val totalDp = hypot((cur.x - origin.x).toDouble(), (cur.y - origin.y).toDouble()) / density
                if (!movedEnough && totalDp >= 2.2) {
                  cancelLongPress()
                  movedEnough = true
                  lastPos = cur
                  lastTimeMs = SystemClock.uptimeMillis()
                  smoothSpeed = 0.0
                  if (dragArmed && !dragging) {
                    dragging = true
                    view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                    latestOnDragChanged(true)
                  }
                  active[0].consume()
                  continue
                }
                if (movedEnough) {
                  val nowMs = SystemClock.uptimeMillis()
                  val dtMs = (nowMs - lastTimeMs).coerceIn(6L, 40L).toDouble()
                  lastTimeMs = nowMs
                  val dxDp = (cur.x - lastPos.x).toDouble() / density
                  val dyDp = (cur.y - lastPos.y).toDouble() / density
                  val (mx, my, nextSpeed) = TrackpadPhysics.applyAcceleration(
                    dxDp = dxDp,
                    dyDp = dyDp,
                    dtMs = dtMs,
                    sensitivity = latestSensitivity,
                    prevSmoothSpeed = smoothSpeed,
                  )
                  smoothSpeed = nextSpeed
                  if (abs(mx) > 0.01 || abs(my) > 0.01) {
                    latestOnMove(mx, my)
                  }
                }
                lastPos = cur
                active[0].consume()
              } else if (count == 2 && maxPointers <= 2) {
                val p0 = active[0].position
                val p1 = active[1].position
                val mid = Offset((p0.x + p1.x) * 0.5f, (p0.y + p1.y) * 0.5f)
                glowPosState.value = mid
                val dist = hypot((p1.x - p0.x).toDouble(), (p1.y - p0.y).toDouble()).toFloat().coerceAtLeast(1f)
                if (twoOriginDist == 0f) {
                  twoOriginMid = mid
                  twoLastMid = mid
                  twoOriginDist = dist
                  twoLastDist = dist
                  twoStartVol = latestVolume
                  twoLastSentVol = -1
                  twoLastSentSeek = Int.MIN_VALUE
                  pinchScale = 1.0
                } else {
                  val panDp = hypot((mid.x - twoOriginMid.x).toDouble(), (mid.y - twoOriginMid.y).toDouble()) / density
                  val distDeltaDp = abs(dist - twoOriginDist).toDouble() / density
                  if (twoMode == 0) {
                    if (!latestMediaMode && distDeltaDp >= 14.0 && distDeltaDp > panDp * 1.15) {
                      twoMode = 2
                      movedEnough = true
                      pinchScale = 1.0
                      view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                      latestOnPinchZoom(0.0, 1)
                    } else if (panDp >= 8.0) {
                      movedEnough = true
                      if (latestMediaMode) {
                        val adx = abs(mid.x - twoOriginMid.x)
                        val ady = abs(mid.y - twoOriginMid.y)
                        twoMode = if (ady >= adx * 1.15f) 3 else 4
                      } else {
                        twoMode = 1
                      }
                    }
                  }
                  when (twoMode) {
                    1 -> {
                      val dx = (mid.x - twoLastMid.x).toDouble() / density
                      val dy = (mid.y - twoLastMid.y).toDouble() / density
                      if (hypot(dx, dy) > 0.2) {
                        latestOnScroll(dx * 2.4, dy * 2.4)
                      }
                    }

                    2 -> {
                      val deltaScale = (((dist - twoLastDist).toDouble() / max(105.0, twoLastDist.toDouble())) * 1.25)
                        .coerceIn(-0.28, 0.28)
                      if (abs(deltaScale) > 0.001) {
                        pinchScale = (pinchScale * (1.0 + deltaScale)).coerceIn(0.2, 5.0)
                        activeScrub = TrackpadScrubState.Pinch(pinchScale)
                        latestOnPinchZoom(deltaScale, 2)
                      }
                    }

                    3 -> {
                      val heightDp = size.height.toDouble() / density
                      val span = (heightDp * 0.72).coerceIn(180.0, 280.0)
                      val dyDp = (twoOriginMid.y - mid.y).toDouble() / density
                      val nextVol = (twoStartVol + (dyDp / span) * 100.0).roundToInt().coerceIn(0, 100)
                      if (nextVol != twoLastSentVol) {
                        twoLastSentVol = nextVol
                        activeScrub = TrackpadScrubState.Volume(nextVol)
                        latestOnVolumeScrub(nextVol)
                      }
                    }

                    4 -> {
                      val widthDp = size.width.toDouble() / density
                      val dxDp = (mid.x - twoOriginMid.x).toDouble() / density
                      val rounded = TrackpadPhysics.smartSeekSeconds(dxDp, widthDp).roundToInt()
                      twoSeekDelta = rounded.toDouble()
                      if (rounded != twoLastSentSeek) {
                        twoLastSentSeek = rounded
                        activeScrub = TrackpadScrubState.Seek(twoSeekDelta)
                        latestOnSeekScrub(twoSeekDelta, 0)
                      }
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
                glowPosState.value = mid
                if (threeStartMs == 0L) {
                  threeOrigin = mid
                  threeStartMs = SystemClock.uptimeMillis()
                  movedEnough = true
                } else {
                  val dxDp = (mid.x - threeOrigin.x).toDouble() / density
                  val dyDp = (mid.y - threeOrigin.y).toDouble() / density
                  if (threeAxis == 0 && hypot(dxDp, dyDp) >= 10.0) {
                    threeAxis = if (abs(dxDp) >= abs(dyDp)) 1 else 2
                    view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                    latestOnDockSwipe(0.0, threeAxis, 1)
                  }
                  if (threeAxis != 0) {
                    val widthDp = size.width.toDouble() / density
                    val heightDp = size.height.toDouble() / density
                    val span = if (threeAxis == 1) max(150.0, widthDp * 0.52) else max(130.0, heightDp * 0.44)
                    val raw = if (threeAxis == 1) -dxDp / span else -dyDp / span
                    threeOffset = raw.coerceIn(-1.25, 1.25)
                    activeScrub = if (threeAxis == 1) TrackpadScrubState.Space(threeOffset) else TrackpadScrubState.Mission(threeOffset)
                    latestOnDockSwipe(threeOffset, threeAxis, 2)
                  }
                }
                active.forEach { it.consume() }
              }
            }
          } finally {
            gestureEnded = true
            cancelLongPress()
            glowPosState.value = null
            activeScrub = TrackpadScrubState.None
            if (dragging) {
              dragging = false
              latestOnDragChanged(false)
            }
            if (twoMode != 0) {
              finishTwoFingerMode(cancelled = true)
            }
            if (threeAxis != 0) {
              finishThreeFingerMode(cancelled = true)
            }
          }
        }
      },
  ) {
    // Dot grid + 120Hz touch-following radial glow (draw-phase only -> zero parent recomposition!)
    Canvas(modifier = Modifier.fillMaxSize()) {
      val spacing = 22.dp.toPx()
      val r = 1.dp.toPx()
      val dotColor = Color.White.copy(alpha = 0.065f)
      var y = spacing
      while (y < size.height) {
        var x = spacing
        while (x < size.width) {
          drawCircle(color = dotColor, radius = r, center = Offset(x, y))
          x += spacing
        }
        y += spacing
      }
      val glow = glowPosState.value
      if (glow != null) {
        val glowR = 76.dp.toPx()
        drawCircle(
          brush = Brush.radialGradient(
            colors = listOf(effectiveAccent.copy(alpha = 0.36f), Color.Transparent),
            center = glow,
            radius = glowR,
          ),
          radius = glowR,
          center = glow,
        )
      }
    }

    // Top corner pills
    Row(
      modifier = Modifier
        .fillMaxWidth()
        .align(Alignment.TopCenter)
        .padding(10.dp),
      horizontalArrangement = Arrangement.SpaceBetween,
      verticalAlignment = Alignment.CenterVertically,
    ) {
      Row(
        modifier = Modifier
          .clip(CircleShape)
          .background(Color.White.copy(alpha = 0.08f))
          .border(1.dp, Color.White.copy(alpha = 0.14f), CircleShape)
          .clickable {
            view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
            onCenterCursor()
          }
          .padding(horizontal = 10.dp, vertical = 5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
      ) {
        Icon(
          imageVector = if (hasMultipleDisplays) Icons.Rounded.DesktopWindows else Icons.Rounded.CenterFocusWeak,
          contentDescription = null,
          tint = Color.White.copy(alpha = 0.8f),
          modifier = Modifier.size(14.dp),
        )
        Text(
          text = if (hasMultipleDisplays) "切屏找鼠标" else "鼠标居中",
          color = Color.White.copy(alpha = 0.8f),
          fontSize = 11.sp,
          fontWeight = FontWeight.SemiBold,
        )
      }

      Row(
        modifier = Modifier
          .clip(CircleShape)
          .background(if (mediaGestureMode) accentColor.copy(alpha = 0.36f) else Color.White.copy(alpha = 0.08f))
          .border(
            1.dp,
            if (mediaGestureMode) accentColor.copy(alpha = 0.75f) else Color.White.copy(alpha = 0.12f),
            CircleShape,
          )
          .clickable {
            view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
            onToggleMediaMode()
          }
          .padding(horizontal = 10.dp, vertical = 5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
      ) {
        Icon(
          imageVector = if (mediaGestureMode) Icons.Rounded.Movie else Icons.Rounded.TouchApp,
          contentDescription = null,
          tint = if (mediaGestureMode) Color.White else Color.White.copy(alpha = 0.7f),
          modifier = Modifier.size(14.dp),
        )
        Text(
          text = if (mediaGestureMode) "观影手势" else "滚屏模式",
          color = if (mediaGestureMode) Color.White else Color.White.copy(alpha = 0.7f),
          fontSize = 11.sp,
          fontWeight = FontWeight.SemiBold,
        )
      }
    }

    if (currentTitle.isNotBlank()) {
      Text(
        text = currentTitle,
        color = Color.White.copy(alpha = 0.45f),
        fontSize = 11.sp,
        maxLines = 1,
        modifier = Modifier
          .align(Alignment.TopCenter)
          .padding(top = 46.dp, start = 16.dp, end = 16.dp),
      )
    }

    // Centered live 2-finger / 3-finger Scrub HUD overlay (matches iOS trackpadScrubOverlay)
    if (activeScrub != TrackpadScrubState.None) {
      TrackpadScrubHud(
        scrub = activeScrub,
        accentColor = accentColor,
        modifier = Modifier.align(Alignment.Center),
      )
    }

    // Bottom hint bar
    Text(
      text = when {
        dragLocked -> "拖拽中（拖动选中文字/移动窗口，松手放下）"
        mediaGestureMode -> "双指上下调音量 · 双指左右调进度 (±3分)"
        else -> "单指移动/长按拖拽 · 双指滚屏/缩放/右键 · 三指切桌面"
      },
      color = when {
        dragLocked -> LoungeColors.WarningAmber
        mediaGestureMode -> accentColor.copy(alpha = 0.9f)
        else -> Color.White.copy(alpha = 0.34f)
      },
      fontSize = 11.sp,
      fontWeight = FontWeight.Medium,
      modifier = Modifier
        .align(Alignment.BottomCenter)
        .padding(bottom = 12.dp, start = 14.dp, end = 14.dp),
    )
  }
}

@Composable
private fun TrackpadScrubHud(
  scrub: TrackpadScrubState,
  accentColor: Color,
  modifier: Modifier = Modifier,
) {
  val cardShape = RoundedCornerShape(20.dp)
  val bgColor = Color(0xE6141824)
  val borderColor = Color.White.copy(alpha = 0.18f)

  when (scrub) {
    is TrackpadScrubState.Volume -> {
      Row(
        modifier = modifier
          .clip(CircleShape)
          .background(bgColor)
          .border(1.dp, borderColor, CircleShape)
          .padding(horizontal = 18.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
      ) {
        Icon(
          imageVector = if (scrub.pct == 0) Icons.AutoMirrored.Rounded.VolumeOff else Icons.AutoMirrored.Rounded.VolumeUp,
          contentDescription = null,
          tint = Color.White,
          modifier = Modifier.size(18.dp),
        )
        Box(
          modifier = Modifier
            .width(120.dp)
            .height(5.dp)
            .clip(CircleShape)
            .background(Color.White.copy(alpha = 0.18f)),
        ) {
          Box(
            modifier = Modifier
              .fillMaxWidth((scrub.pct / 100f).coerceIn(0.03f, 1f))
              .height(5.dp)
              .clip(CircleShape)
              .background(Brush.horizontalGradient(listOf(accentColor, Color(0xFF818CF8)))),
          )
        }
        Text("${scrub.pct}%", color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.Bold)
      }
    }

    is TrackpadScrubState.Seek -> {
      val rounded = scrub.deltaSec.roundToInt()
      val label = formatSeekDelta(rounded)
      Column(
        modifier = modifier
          .width(236.dp)
          .clip(cardShape)
          .background(bgColor)
          .border(1.dp, borderColor, cardShape)
          .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
      ) {
        Row(
          modifier = Modifier.fillMaxWidth(),
          verticalAlignment = Alignment.CenterVertically,
          horizontalArrangement = Arrangement.SpaceBetween,
        ) {
          Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Icon(
              imageVector = if (rounded >= 0) Icons.Rounded.FastForward else Icons.Rounded.FastRewind,
              contentDescription = null,
              tint = if (rounded == 0) Color.White.copy(alpha = 0.55f) else if (rounded > 0) accentColor else Color(0xFF60A5FA),
              modifier = Modifier.size(18.dp),
            )
            Text(label, color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.Bold)
          }
          Text(
            text = if (rounded == 0) "松手取消" else "松手跳转",
            color = Color.White.copy(alpha = 0.65f),
            fontSize = 11.sp,
          )
        }
        Box(
          modifier = Modifier
            .fillMaxWidth()
            .height(5.dp)
            .clip(CircleShape)
            .background(Color.White.copy(alpha = 0.16f)),
        ) {
          val frac = (scrub.deltaSec / 180.0).toFloat().coerceIn(-1f, 1f)
          val startFrac = if (frac >= 0f) 0.5f else 0.5f + frac * 0.5f
          val widthFrac = (abs(frac) * 0.5f).coerceAtLeast(0.02f)
          Row(modifier = Modifier.fillMaxSize()) {
            if (startFrac > 0f) Spacer(Modifier.weight(startFrac))
            Box(
              modifier = Modifier
                .weight(widthFrac)
                .height(5.dp)
                .clip(CircleShape)
                .background(if (rounded < 0) Color(0xFF60A5FA) else accentColor),
            )
            val tail = (1f - startFrac - widthFrac).coerceAtLeast(0f)
            if (tail > 0f) Spacer(Modifier.weight(tail))
          }
        }
      }
    }

    is TrackpadScrubState.Pinch -> {
      val pct = (scrub.scale * 100.0).roundToInt()
      val zoomIn = scrub.scale >= 1.0
      Row(
        modifier = modifier
          .clip(CircleShape)
          .background(bgColor)
          .border(1.dp, borderColor, CircleShape)
          .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
      ) {
        Icon(
          imageVector = if (zoomIn) Icons.Rounded.ZoomIn else Icons.Rounded.ZoomOut,
          contentDescription = null,
          tint = accentColor,
          modifier = Modifier.size(18.dp),
        )
        Text(
          text = if (zoomIn) "放大 $pct%" else "缩小 $pct%",
          color = Color.White,
          fontSize = 13.sp,
          fontWeight = FontWeight.Bold,
        )
      }
    }

    is TrackpadScrubState.Space -> {
      val toRight = scrub.offset >= 0
      Row(
        modifier = modifier
          .clip(CircleShape)
          .background(bgColor)
          .border(1.dp, borderColor, CircleShape)
          .padding(horizontal = 16.dp, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
      ) {
        Icon(Icons.Rounded.ViewCarousel, contentDescription = null, tint = accentColor, modifier = Modifier.size(18.dp))
        Text(
          text = if (abs(scrub.offset) < 0.14) "三指切换桌面" else if (toRight) "切换到右侧桌面" else "切换到左侧桌面",
          color = Color.White,
          fontSize = 13.sp,
          fontWeight = FontWeight.Bold,
        )
      }
    }

    is TrackpadScrubState.Mission -> {
      Row(
        modifier = modifier
          .clip(CircleShape)
          .background(bgColor)
          .border(1.dp, borderColor, CircleShape)
          .padding(horizontal = 16.dp, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
      ) {
        Icon(Icons.Rounded.ViewCarousel, contentDescription = null, tint = accentColor, modifier = Modifier.size(18.dp))
        Text(
          text = if (scrub.offset >= 0) "调度中心（所有桌面）" else "应用窗口概览",
          color = Color.White,
          fontSize = 13.sp,
          fontWeight = FontWeight.Bold,
        )
      }
    }

    TrackpadScrubState.None -> Unit
  }
}

private fun formatSeekDelta(rounded: Int): String {
  if (rounded == 0) return "0s"
  val sign = if (rounded > 0) "+" else "-"
  val a = abs(rounded)
  return if (a < 60) "$sign${a}s" else String.format("%s%d:%02d", sign, a / 60, a % 60)
}
