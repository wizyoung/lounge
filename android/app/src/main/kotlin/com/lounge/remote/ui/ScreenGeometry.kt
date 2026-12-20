package com.lounge.remote.ui

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import com.lounge.remote.stream.DisplayFrameRect
import java.text.BreakIterator
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Pure, unit-tested geometry & Unicode grapheme IME diff utilities for Lounge Screen Share.
 */
object ScreenGeometry {
  fun computeVideoFitRect(stageWidth: Float, stageHeight: Float, videoAspect: Float): Rect {
    if (stageWidth <= 1f || stageHeight <= 1f) return Rect.Zero
    val safeAspect = videoAspect.coerceIn(0.25f, 4.0f)
    val stageAspect = stageWidth / stageHeight
    val fitW: Float
    val fitH: Float
    if (safeAspect > stageAspect) {
      fitW = stageWidth
      fitH = stageWidth / safeAspect
    } else {
      fitH = stageHeight
      fitW = stageHeight * safeAspect
    }
    val left = (stageWidth - fitW) * 0.5f
    val top = (stageHeight - fitH) * 0.5f
    return Rect(left, top, left + fitW, top + fitH)
  }

  fun clampPan(
    panX: Float,
    panY: Float,
    stageWidth: Float,
    stageHeight: Float,
    fitRect: Rect,
    zoomScale: Float,
  ): Offset {
    if (zoomScale <= 1.005f) return Offset.Zero
    val scaledW = fitRect.width * zoomScale
    val scaledH = fitRect.height * zoomScale
    val maxPanX = max(0f, (scaledW - stageWidth) * 0.5f)
    val maxPanY = max(0f, (scaledH - stageHeight) * 0.5f)
    return Offset(
      x = panX.coerceIn(-maxPanX, maxPanX),
      y = panY.coerceIn(-maxPanY, maxPanY),
    )
  }

  /**
   * Converts a touch point in stage pixels into normalized `(u, v) ∈ [0, 1] × [0, 1]` on the Mac video.
   * When `allowOutside == false`, returns `null` if the touch falls on black letterbox bars outside `fitRect`.
   */
  fun screenPointToNormalized(
    touchX: Float,
    touchY: Float,
    stageWidth: Float,
    stageHeight: Float,
    fitRect: Rect,
    zoomScale: Float,
    panX: Float,
    panY: Float,
    allowOutside: Boolean = true,
  ): Offset? {
    if (fitRect.width <= 1f || fitRect.height <= 1f || zoomScale <= 0.1f) return null
    val cx = stageWidth * 0.5f
    val cy = stageHeight * 0.5f
    val unzoomedX = (touchX - panX - cx) / zoomScale + cx
    val unzoomedY = (touchY - panY - cy) / zoomScale + cy
    if (!allowOutside) {
      if (unzoomedX < fitRect.left || unzoomedX > fitRect.right ||
        unzoomedY < fitRect.top || unzoomedY > fitRect.bottom
      ) {
        return null
      }
    }
    val u = ((unzoomedX - fitRect.left) / fitRect.width).coerceIn(0f, 1f)
    val v = ((unzoomedY - fitRect.top) / fitRect.height).coerceIn(0f, 1f)
    return Offset(u, v)
  }

  fun normalizedToScreenPoint(
    u: Float,
    v: Float,
    stageWidth: Float,
    stageHeight: Float,
    fitRect: Rect,
    zoomScale: Float,
    panX: Float,
    panY: Float,
  ): Offset {
    val cx = stageWidth * 0.5f
    val cy = stageHeight * 0.5f
    val fitX = fitRect.left + u.coerceIn(0f, 1f) * fitRect.width
    val fitY = fitRect.top + v.coerceIn(0f, 1f) * fitRect.height
    return Offset(
      x = cx + (fitX - cx) * zoomScale + panX,
      y = cy + (fitY - cy) * zoomScale + panY,
    )
  }

  /**
   * Maps normalized `(u, v)` into strict Mac display Quartz pixel bounds `[origin, origin + size - 1]`
   * so `u = 1.0` or `v = 1.0` never spills onto an adjacent display!
   */
  fun normalizedToMacQuartz(u: Float, v: Float, frame: DisplayFrameRect): Pair<Double, Double> {
    val maxX = frame.x + max(0.0, frame.width - 1.0)
    val maxY = frame.y + max(0.0, frame.height - 1.0)
    val mx = (frame.x + u.coerceIn(0f, 1f).toDouble() * max(0.0, frame.width - 1.0)).coerceIn(frame.x, maxX)
    val my = (frame.y + v.coerceIn(0f, 1f).toDouble() * max(0.0, frame.height - 1.0)).coerceIn(frame.y, maxY)
    return mx to my
  }

  fun computeVirtualLogicalSize(stageWidthDp: Float, stageHeightDp: Float): Pair<Int, Int> {
    val w = max(240f, stageWidthDp)
    val h = max(240f, stageHeightDp)
    val aspect = (w / h).coerceIn(0.42f, 2.4f)

    val minSide = min(w, h)
    val rawW: Float
    val rawH: Float
    when {
      minSide >= 540f -> {
        val targetLong = 1280f
        if (aspect >= 1f) {
          rawW = targetLong
          rawH = targetLong / aspect
        } else {
          rawH = targetLong
          rawW = targetLong * aspect
        }
      }

      aspect >= 1.15f -> {
        rawW = 1200f
        rawH = rawW / aspect
      }

      else -> {
        rawW = 560f
        rawH = rawW / aspect
      }
    }

    val evenW = ((rawW.coerceIn(480f, 1600f) / 2f).roundToInt() * 2)
    val evenH = ((rawH.coerceIn(480f, 1600f) / 2f).roundToInt() * 2)
    return evenW to evenH
  }

  fun computeCursorScale(renderedVideoHeightDp: Float, macLogicalHeight: Double): Float {
    val safeMacH = macLogicalHeight.coerceAtLeast(480.0).toFloat()
    return ((renderedVideoHeightDp / safeMacH) * 1.25f).coerceIn(0.45f, 0.88f)
  }

  data class TextDiff(val deleteCount: Int, val insert: String)

  private fun graphemeClusters(text: String): List<String> {
    if (text.isEmpty()) return emptyList()
    val iter = BreakIterator.getCharacterInstance()
    iter.setText(text)
    val clusters = ArrayList<String>(text.length)
    var start = iter.first()
    var end = iter.next()
    while (end != BreakIterator.DONE) {
      clusters.add(text.substring(start, end))
      start = end
      end = iter.next()
    }
    return clusters
  }

  /**
   * Computes Unicode grapheme-cluster diff so emoji surrogate pairs & combining sequences
   * are never split in half and delete counts match macOS Backspace keystrokes 1:1.
   */
  fun computeLiveDiff(oldText: String, newText: String): TextDiff {
    val oldClusters = graphemeClusters(oldText)
    val newClusters = graphemeClusters(newText)
    val minLen = min(oldClusters.size, newClusters.size)
    var prefix = 0
    while (prefix < minLen && oldClusters[prefix] == newClusters[prefix]) {
      prefix += 1
    }
    val deleteCount = (oldClusters.size - prefix).coerceAtLeast(0)
    val insert = if (prefix < newClusters.size) {
      buildString {
        for (i in prefix until newClusters.size) append(newClusters[i])
      }
    } else {
      ""
    }
    return TextDiff(deleteCount = deleteCount, insert = insert)
  }
}
