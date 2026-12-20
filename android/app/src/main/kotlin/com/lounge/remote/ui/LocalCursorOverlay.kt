package com.lounge.remote.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.unit.dp
import com.lounge.remote.stream.StreamCursorState
import kotlinx.coroutines.flow.StateFlow

data class TouchRippleEvent(
  val id: Long,
  val screenPosPx: Offset,
  val color: Color,
)

/**
 * Isolated zero-recomposition 120Hz vector macOS cursor overlay.
 * Reads `cursorStateFlow` internally and defers position/scale reads into the `Canvas` DrawScope
 * so 120Hz finger tracking and 30Hz cursor shape changes trigger ZERO recompositions of `ScreenShareScreen`!
 */
@Composable
fun LocalCursorOverlay(
  inputReady: Boolean,
  cursorStateFlow: StateFlow<StreamCursorState>,
  alphaTargetProvider: () -> Float,
  screenPosProvider: () -> Offset,
  cursorScaleProvider: () -> Float,
  modifier: Modifier = Modifier,
) {
  val cursorState by cursorStateFlow.collectAsState()
  if (!inputReady || !cursorState.serverCursorHidden) return

  val targetAlpha = alphaTargetProvider().coerceIn(0f, 1f)
  val animatedAlpha by animateFloatAsState(
    targetValue = targetAlpha,
    animationSpec = tween(durationMillis = if (targetAlpha > 0.5f) 40 else 230),
    label = "cursorAlpha",
  )
  if (animatedAlpha <= 0.01f) return

  val shape = cursorState.shape
  Canvas(modifier = modifier.fillMaxSize()) {
    val pos = screenPosProvider()
    val s = cursorScaleProvider().coerceIn(0.45f, 0.90f) * density
    withTransform({
      translate(left = pos.x, top = pos.y)
      scale(scaleX = s, scaleY = s, pivot = Offset.Zero)
    }) {
      when (shape) {
        "text", "ibeam" -> drawIBeamCursor(animatedAlpha)
        "pointer" -> drawPointerHandCursor(animatedAlpha)
        "grab" -> drawGrabHandCursor(closed = false, alpha = animatedAlpha)
        "grabbing" -> drawGrabHandCursor(closed = true, alpha = animatedAlpha)
        "ew-resize", "resize_ew" -> drawResizeCursor(horizontal = true, alpha = animatedAlpha)
        "ns-resize", "resize_ns" -> drawResizeCursor(horizontal = false, alpha = animatedAlpha)
        "crosshair" -> drawCrosshairCursor(animatedAlpha)
        "not-allowed" -> drawNotAllowedCursor(animatedAlpha)
        else -> drawArrowCursor(animatedAlpha)
      }
    }
  }
}

/**
 * Crisp visual tap / long-press ripple ring matching iOS `showTouchRipple`.
 */
@Composable
fun TouchRippleOverlay(
  ripple: TouchRippleEvent?,
  modifier: Modifier = Modifier,
) {
  if (ripple == null) return
  val progress = remember(ripple.id) { Animatable(0f) }
  LaunchedEffect(ripple.id) {
    progress.snapTo(0f)
    progress.animateTo(1f, animationSpec = tween(durationMillis = 280))
  }
  val p = progress.value
  if (p >= 0.99f) return

  Canvas(modifier = modifier.fillMaxSize()) {
    val baseRadius = 18.dp.toPx()
    val r = baseRadius * (0.45f + p * 1.0f)
    val a = (1f - p).coerceIn(0f, 1f)
    drawCircle(
      color = ripple.color.copy(alpha = 0.22f * a),
      radius = r,
      center = ripple.screenPosPx,
    )
    drawCircle(
      color = ripple.color.copy(alpha = 0.92f * a),
      radius = r,
      center = ripple.screenPosPx,
      style = Stroke(width = 2.dp.toPx()),
    )
  }
}

private fun DrawScope.drawArrowCursor(alpha: Float) {
  val path = Path().apply {
    moveTo(0f, 0f)
    lineTo(0f, 18.5f)
    lineTo(4.6f, 14.1f)
    lineTo(7.6f, 20.8f)
    lineTo(10.4f, 19.5f)
    lineTo(7.3f, 12.9f)
    lineTo(13.2f, 12.9f)
    close()
  }
  drawPath(
    path = path,
    color = Color.White.copy(alpha = alpha),
    style = Stroke(width = 2.6f, join = StrokeJoin.Round, cap = StrokeCap.Round),
  )
  drawPath(path = path, color = Color.Black.copy(alpha = alpha))
}

private fun DrawScope.drawIBeamCursor(alpha: Float) {
  val white = Color.White.copy(alpha = alpha)
  val black = Color.Black.copy(alpha = alpha)
  drawLine(white, Offset(0f, -9.5f), Offset(0f, 9.5f), strokeWidth = 3.4f, cap = StrokeCap.Round)
  drawLine(white, Offset(-4f, -9.5f), Offset(4f, -9.5f), strokeWidth = 3.0f, cap = StrokeCap.Round)
  drawLine(white, Offset(-4f, 9.5f), Offset(4f, 9.5f), strokeWidth = 3.0f, cap = StrokeCap.Round)
  drawLine(black, Offset(0f, -9.5f), Offset(0f, 9.5f), strokeWidth = 1.5f, cap = StrokeCap.Round)
  drawLine(black, Offset(-3.8f, -9.5f), Offset(3.8f, -9.5f), strokeWidth = 1.5f, cap = StrokeCap.Round)
  drawLine(black, Offset(-3.8f, 9.5f), Offset(3.8f, 9.5f), strokeWidth = 1.5f, cap = StrokeCap.Round)
}

private fun DrawScope.drawPointerHandCursor(alpha: Float) {
  val path = Path().apply {
    moveTo(0f, 0f)
    lineTo(0f, 10.5f)
    lineTo(-3.4f, 8.0f)
    lineTo(-4.8f, 10.5f)
    lineTo(0.2f, 18.2f)
    lineTo(9.5f, 18.2f)
    lineTo(10.8f, 10.2f)
    lineTo(8.0f, 7.6f)
    lineTo(3.0f, 7.0f)
    lineTo(3.0f, 0f)
    close()
  }
  drawPath(path = path, color = Color.White.copy(alpha = alpha))
  drawPath(
    path = path,
    color = Color.Black.copy(alpha = alpha),
    style = Stroke(width = 1.5f, join = StrokeJoin.Round, cap = StrokeCap.Round),
  )
}

private fun DrawScope.drawGrabHandCursor(closed: Boolean, alpha: Float) {
  val w = if (closed) 13f else 16f
  val h = if (closed) 11.5f else 15.5f
  val left = -w * 0.5f
  val top = -h * 0.5f
  val r = if (closed) 5.5f else 6.5f
  drawRoundRect(
    color = Color.White.copy(alpha = alpha),
    topLeft = Offset(left, top),
    size = Size(w, h),
    cornerRadius = CornerRadius(r, r),
  )
  drawRoundRect(
    color = Color.Black.copy(alpha = alpha),
    topLeft = Offset(left, top),
    size = Size(w, h),
    cornerRadius = CornerRadius(r, r),
    style = Stroke(width = 1.6f),
  )
  if (!closed) {
    val black = Color.Black.copy(alpha = alpha)
    for (fx in listOf(-4f, 0f, 4f)) {
      drawLine(black, Offset(fx, top + 0.5f), Offset(fx, top + 6.5f), strokeWidth = 1.2f)
    }
  }
}

private fun DrawScope.drawCrosshairCursor(alpha: Float) {
  val white = Color.White.copy(alpha = alpha)
  val black = Color.Black.copy(alpha = alpha)
  drawLine(white, Offset(-10f, 0f), Offset(10f, 0f), strokeWidth = 3.4f, cap = StrokeCap.Round)
  drawLine(white, Offset(0f, -10f), Offset(0f, 10f), strokeWidth = 3.4f, cap = StrokeCap.Round)
  drawLine(black, Offset(-9.5f, 0f), Offset(9.5f, 0f), strokeWidth = 1.4f, cap = StrokeCap.Round)
  drawLine(black, Offset(0f, -9.5f), Offset(0f, 9.5f), strokeWidth = 1.4f, cap = StrokeCap.Round)
}

private fun DrawScope.drawResizeCursor(horizontal: Boolean, alpha: Float) {
  val white = Color.White.copy(alpha = alpha)
  val black = Color.Black.copy(alpha = alpha)
  val p = Path().apply {
    if (horizontal) {
      moveTo(-11.5f, 0f); lineTo(-5.5f, -5f); lineTo(-5.5f, -2f)
      lineTo(5.5f, -2f); lineTo(5.5f, -5f); lineTo(11.5f, 0f)
      lineTo(5.5f, 5f); lineTo(5.5f, 2f); lineTo(-5.5f, 2f)
      lineTo(-5.5f, 5f); close()
    } else {
      moveTo(0f, -11.5f); lineTo(5f, -5.5f); lineTo(2f, -5.5f)
      lineTo(2f, 5.5f); lineTo(5f, 5.5f); lineTo(0f, 11.5f)
      lineTo(-5f, 5.5f); lineTo(-2f, 5.5f); lineTo(-2f, -5.5f)
      lineTo(-5f, -5.5f); close()
    }
  }
  drawPath(p, color = white, style = Stroke(width = 2.4f, join = StrokeJoin.Round))
  drawPath(p, color = black)
}

private fun DrawScope.drawNotAllowedCursor(alpha: Float) {
  val white = Color.White.copy(alpha = alpha)
  val red = Color(0xFFFF453A).copy(alpha = alpha)
  drawCircle(white, radius = 8.5f, center = Offset.Zero, style = Stroke(width = 3.8f))
  drawCircle(red, radius = 8.5f, center = Offset.Zero, style = Stroke(width = 2.2f))
  drawLine(white, Offset(-5.5f, -5.5f), Offset(5.5f, 5.5f), strokeWidth = 3.4f, cap = StrokeCap.Round)
  drawLine(red, Offset(-5.5f, -5.5f), Offset(5.5f, 5.5f), strokeWidth = 2.0f, cap = StrokeCap.Round)
}
