package com.lounge.remote.ui

import android.os.SystemClock
import android.view.HapticFeedbackConstants
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.changedToUp
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.min
import kotlin.math.pow

/**
 * iOS-parity compact one-hand floating Mouse Dock (`[ ⋮⋮ | 左键 | ≡ | 右键 ]`):
 * - Grip: drag anywhere on stage
 * - Left: tap = left click; hold 240ms OR press-and-slide = Mac drag ("拖动中") with TrackpadPhysics acceleration
 * - Center: tap = middle click; slide = 1:1 scroll; hold-biased >= 9dp = smooth 60fps auto-scroll
 * - Right: tap = right click; press-and-slide = live cursor aiming ("松手右点") -> right-click on lift
 * - Guaranteed `try/finally` cleanup on cancellation or disposal.
 */
@Composable
fun MouseDockOverlay(
  modifier: Modifier = Modifier,
  gestureSessionKey: Any = Unit,
  sensitivity: Float,
  supportsMiddleClick: Boolean,
  onLeftClick: () -> Unit,
  onLeftDragStart: () -> Unit,
  onCursorMove: (Double, Double) -> Unit,
  onLeftDragEnd: () -> Unit,
  onMiddleClick: () -> Unit,
  onScrollBegan: () -> Unit,
  onScroll: (Double, Double) -> Unit,
  onScrollEnd: () -> Unit,
  onRightClick: () -> Unit,
  onRightAimStart: () -> Unit = {},
  onRightAimEnd: (Boolean) -> Unit = { shouldClick -> if (shouldClick) onRightClick() },
  onDockDragDelta: (Float, Float) -> Unit,
) {
  val view = LocalView.current
  val scope = rememberCoroutineScope()
  val density = LocalDensity.current.density.toDouble().coerceAtLeast(1.0)
  val latestSens by rememberUpdatedState(sensitivity.toDouble())
  val latestSupportsMid by rememberUpdatedState(supportsMiddleClick)

  val latestLeftClick by rememberUpdatedState(onLeftClick)
  val latestLeftDragStart by rememberUpdatedState(onLeftDragStart)
  val latestCursorMove by rememberUpdatedState(onCursorMove)
  val latestLeftDragEnd by rememberUpdatedState(onLeftDragEnd)
  val latestMiddleClick by rememberUpdatedState(onMiddleClick)
  val latestScrollBegan by rememberUpdatedState(onScrollBegan)
  val latestScroll by rememberUpdatedState(onScroll)
  val latestScrollEnd by rememberUpdatedState(onScrollEnd)
  val latestRightClick by rememberUpdatedState(onRightClick)
  val latestRightAimStart by rememberUpdatedState(onRightAimStart)
  val latestRightAimEnd by rememberUpdatedState(onRightAimEnd)
  val latestDockDrag by rememberUpdatedState(onDockDragDelta)

  var activeZone by remember { mutableIntStateOf(0) } // 0=none, 1=grip, 2=left, 3=scroll, 4=right
  var leftDraggingUi by remember { mutableStateOf(false) }
  var scrollActiveUi by remember { mutableStateOf(false) }
  var rightAimingUi by remember { mutableStateOf(false) }

  val pillShape = RoundedCornerShape(22.dp)
  val borderColor = when {
    leftDraggingUi -> Color(0xC733D64A)
    rightAimingUi -> Color(0xC7FF9E0A)
    scrollActiveUi -> Color(0xBF64D2FF)
    else -> Color.White.copy(alpha = 0.20f)
  }

  Row(
    modifier = modifier
      .width(214.dp)
      .height(44.dp)
      .clip(pillShape)
      .background(Color(0xE0141724))
      .border(0.9.dp, borderColor, pillShape),
    verticalAlignment = Alignment.CenterVertically,
  ) {
    // 1. Grip handle (2x3 dots)
    Box(
      modifier = Modifier
        .width(24.dp)
        .fillMaxHeight()
        .pointerInput(gestureSessionKey) {
          awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            activeZone = 1
            var last = down.position
            try {
              while (true) {
                val ev = awaitPointerEvent()
                if (ev.changes.any { it.isConsumed }) break
                val cur = ev.changes.firstOrNull { it.pressed } ?: break
                val dx = cur.position.x - last.x
                val dy = cur.position.y - last.y
                last = cur.position
                if (dx != 0f || dy != 0f) {
                  latestDockDrag(dx, dy)
                }
                cur.consume()
              }
            } finally {
              if (activeZone == 1) activeZone = 0
            }
          }
        },
      contentAlignment = Alignment.Center,
    ) {
      Canvas(modifier = Modifier.fillMaxSize()) {
        val dotColor = if (activeZone == 1) Color.White else Color.White.copy(alpha = 0.45f)
        val r = 1.3.dp.toPx()
        for (col in 0..1) {
          for (row in 0..2) {
            val cx = 9.dp.toPx() + col * 5.5.dp.toPx()
            val cy = size.height * 0.5f - 6.dp.toPx() + row * 6.dp.toPx()
            drawCircle(dotColor, radius = r, center = Offset(cx, cy))
          }
        }
      }
    }

    DockDivider()

    // 2. Left button (tap = left click; hold 240ms OR slide >= 5.5dp = drag + move)
    Box(
      modifier = Modifier
        .width(66.dp)
        .fillMaxHeight()
        .background(
          when {
            leftDraggingUi -> Color(0x5733D64A)
            activeZone == 2 -> Color.White.copy(alpha = 0.16f)
            else -> Color.Transparent
          },
        )
        .pointerInput(gestureSessionKey) {
          awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            activeZone = 2
            val startMs = SystemClock.uptimeMillis()
            var lastMs = startMs
            val origin = down.position
            var last = down.position
            var smoothSpeed = 0.0
            var dragging = false
            var holdJob: Job? = scope.launch {
              delay(240L)
              if (!dragging) {
                dragging = true
                leftDraggingUi = true
                view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                latestLeftDragStart()
              }
            }
            try {
              while (true) {
                val ev = awaitPointerEvent()
                val cur = ev.changes.firstOrNull { it.pressed }
                val wasCancelled = ev.changes.any { it.isConsumed } ||
                  (cur == null && ev.changes.none { it.changedToUp() })
                if (cur == null || wasCancelled) {
                  holdJob?.cancel()
                  holdJob = null
                  val elapsed = SystemClock.uptimeMillis() - startMs
                  if (dragging) {
                    dragging = false
                    leftDraggingUi = false
                    latestLeftDragEnd()
                  } else if (!wasCancelled && elapsed < 300L) {
                    view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                    latestLeftClick()
                  }
                  break
                }
                val distDp = hypot((cur.position.x - origin.x).toDouble(), (cur.position.y - origin.y).toDouble()) / density
                val nowMs = SystemClock.uptimeMillis()
                if (!dragging && distDp >= 5.5) {
                  holdJob?.cancel()
                  holdJob = null
                  dragging = true
                  leftDraggingUi = true
                  last = cur.position
                  lastMs = nowMs
                  smoothSpeed = 0.0
                  view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                  latestLeftDragStart()
                  cur.consume()
                  continue
                }
                if (dragging) {
                  val dxDp = (cur.position.x - last.x).toDouble() / density
                  val dyDp = (cur.position.y - last.y).toDouble() / density
                  val dtMs = (nowMs - lastMs).coerceIn(6L, 40L).toDouble()
                  val (mx, my, nextSpd) = TrackpadPhysics.applyAcceleration(
                    dxDp = dxDp,
                    dyDp = dyDp,
                    dtMs = dtMs,
                    sensitivity = latestSens,
                    prevSmoothSpeed = smoothSpeed,
                  )
                  smoothSpeed = nextSpd
                  if (abs(mx) > 0.01 || abs(my) > 0.01) {
                    latestCursorMove(mx, my)
                  }
                }
                last = cur.position
                lastMs = nowMs
                cur.consume()
              }
            } finally {
              holdJob?.cancel()
              if (activeZone == 2) activeZone = 0
              leftDraggingUi = false
              if (dragging) {
                dragging = false
                latestLeftDragEnd()
              }
            }
          }
        },
      contentAlignment = Alignment.Center,
    ) {
      Text(
        text = if (leftDraggingUi) "拖动中" else "左键",
        color = if (leftDraggingUi) Color(0xFF4CEB6B) else Color.White.copy(alpha = 0.92f),
        fontSize = 12.sp,
        fontWeight = FontWeight.SemiBold,
        maxLines = 1,
      )
    }

    DockDivider()

    // 3. Center scroll wheel strip (tap = middle click; swipe = 1:1 scroll; hold-biased >= 9dp = 60fps auto-scroll)
    Box(
      modifier = Modifier
        .width(56.dp)
        .fillMaxHeight()
        .background(
          when {
            scrollActiveUi -> Color(0x4764D2FF)
            activeZone == 3 -> Color.White.copy(alpha = 0.14f)
            else -> Color.Transparent
          },
        )
        .pointerInput(gestureSessionKey) {
          awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            activeZone = 3
            val startMs = SystemClock.uptimeMillis()
            val origin = down.position
            var last = down.position
            var scrolling = false
            var lastDirectScrollMs = startMs
            var currentBiasDp = 0.0

            val autoScrollJob = scope.launch {
              var lastTickMs = SystemClock.uptimeMillis()
              while (isActive) {
                delay(16L)
                val now = SystemClock.uptimeMillis()
                val dtSec = ((now - lastTickMs).coerceIn(4L, 50L)) / 1000.0
                lastTickMs = now
                if (!scrolling) continue
                if (now - lastDirectScrollMs < 45L) continue
                val absBias = abs(currentBiasDp)
                if (absBias < 9.0) continue
                val norm = min(1.8, (absBias - 9.0) / 26.0)
                val speedPtsPerSec = 95.0 + 460.0 * norm.pow(1.35)
                val sign = if (currentBiasDp > 0) 1.0 else -1.0
                latestScroll(0.0, sign * speedPtsPerSec * dtSec)
              }
            }

            try {
              while (true) {
                val ev = awaitPointerEvent()
                val cur = ev.changes.firstOrNull { it.pressed }
                val wasCancelled = ev.changes.any { it.isConsumed } ||
                  (cur == null && ev.changes.none { it.changedToUp() })
                if (cur == null || wasCancelled) {
                  autoScrollJob.cancel()
                  val elapsed = SystemClock.uptimeMillis() - startMs
                  if (scrolling) {
                    scrolling = false
                    scrollActiveUi = false
                    latestScrollEnd()
                  } else if (!wasCancelled && elapsed < 250L && latestSupportsMid) {
                    view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                    latestMiddleClick()
                  }
                  break
                }
                val vertDp = abs((cur.position.y - origin.y).toDouble()) / density
                currentBiasDp = (cur.position.y - origin.y).toDouble() / density
                if (!scrolling && vertDp >= 4.5) {
                  scrolling = true
                  scrollActiveUi = true
                  latestScrollBegan()
                }
                if (scrolling) {
                  val dyDp = (cur.position.y - last.y).toDouble() / density
                  if (abs(dyDp) >= 0.4) {
                    lastDirectScrollMs = SystemClock.uptimeMillis()
                    latestScroll(0.0, dyDp * 1.45)
                  }
                }
                last = cur.position
                cur.consume()
              }
            } finally {
              autoScrollJob.cancel()
              if (activeZone == 3) activeZone = 0
              scrollActiveUi = false
              if (scrolling) {
                scrolling = false
                latestScrollEnd()
              }
            }
          }
        },
      contentAlignment = Alignment.Center,
    ) {
      Canvas(modifier = Modifier.fillMaxSize()) {
        val ridgeColor = if (scrollActiveUi) Color(0xF26BD9FF) else Color.White.copy(alpha = 0.58f)
        val ridgeW = 18.dp.toPx()
        val ridgeH = 1.6.dp.toPx()
        val midX = size.width * 0.5f
        val midY = size.height * 0.5f
        for (i in -2..2) {
          val y = midY + i * 4.5.dp.toPx() - ridgeH * 0.5f
          drawRoundRect(
            color = ridgeColor,
            topLeft = Offset(midX - ridgeW * 0.5f, y),
            size = Size(ridgeW, ridgeH),
            cornerRadius = CornerRadius(ridgeH * 0.5f, ridgeH * 0.5f),
          )
        }
      }
    }

    DockDivider()

    // 4. Right button (tap = right click; press-and-slide >= 6dp = live aim -> right-click on release)
    Box(
      modifier = Modifier
        .weight(1f)
        .fillMaxHeight()
        .background(
          when {
            rightAimingUi -> Color(0x52FF9E0A)
            activeZone == 4 -> Color.White.copy(alpha = 0.16f)
            else -> Color.Transparent
          },
        )
        .pointerInput(gestureSessionKey) {
          awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            activeZone = 4
            val startMs = SystemClock.uptimeMillis()
            var lastMs = startMs
            val origin = down.position
            var last = down.position
            var smoothSpeed = 0.0
            var aiming = false
            try {
              while (true) {
                val ev = awaitPointerEvent()
                val cur = ev.changes.firstOrNull { it.pressed }
                val wasCancelled = ev.changes.any { it.isConsumed } ||
                  (cur == null && ev.changes.none { it.changedToUp() })
                if (cur == null || wasCancelled) {
                  val elapsed = SystemClock.uptimeMillis() - startMs
                  if (aiming) {
                    aiming = false
                    rightAimingUi = false
                    if (!wasCancelled) {
                      view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                    }
                    latestRightAimEnd(!wasCancelled)
                  } else if (!wasCancelled && elapsed < 350L) {
                    view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                    latestRightClick()
                  }
                  break
                }
                val distDp = hypot((cur.position.x - origin.x).toDouble(), (cur.position.y - origin.y).toDouble()) / density
                val nowMs = SystemClock.uptimeMillis()
                if (!aiming && distDp >= 6.0) {
                  aiming = true
                  rightAimingUi = true
                  last = cur.position
                  lastMs = nowMs
                  smoothSpeed = 0.0
                  view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                  latestRightAimStart()
                  cur.consume()
                  continue
                }
                if (aiming) {
                  val dxDp = (cur.position.x - last.x).toDouble() / density
                  val dyDp = (cur.position.y - last.y).toDouble() / density
                  val dtMs = (nowMs - lastMs).coerceIn(6L, 40L).toDouble()
                  val (mx, my, nextSpd) = TrackpadPhysics.applyAcceleration(
                    dxDp = dxDp,
                    dyDp = dyDp,
                    dtMs = dtMs,
                    sensitivity = latestSens,
                    prevSmoothSpeed = smoothSpeed,
                  )
                  smoothSpeed = nextSpd
                  if (abs(mx) > 0.01 || abs(my) > 0.01) {
                    latestCursorMove(mx, my)
                  }
                }
                last = cur.position
                lastMs = nowMs
                cur.consume()
              }
            } finally {
              if (activeZone == 4) activeZone = 0
              rightAimingUi = false
              if (aiming) {
                aiming = false
                latestRightAimEnd(false)
              }
            }
          }
        },
      contentAlignment = Alignment.Center,
    ) {
      Text(
        text = if (rightAimingUi) "松手右点" else "右键",
        color = if (rightAimingUi) Color(0xFFFFB833) else Color.White.copy(alpha = 0.92f),
        fontSize = 12.sp,
        fontWeight = FontWeight.SemiBold,
        maxLines = 1,
      )
    }
  }
}

@Composable
private fun DockDivider() {
  Box(
    modifier = Modifier
      .width(0.7.dp)
      .height(28.dp)
      .background(Color.White.copy(alpha = 0.14f)),
  )
}
