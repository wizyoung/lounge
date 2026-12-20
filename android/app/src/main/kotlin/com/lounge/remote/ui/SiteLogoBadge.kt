package com.lounge.remote.ui

import android.graphics.BitmapFactory
import android.util.Base64
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Apps
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.lounge.remote.R
import com.lounge.remote.data.MacRunningApp
import com.lounge.remote.data.Source
import com.lounge.remote.ui.theme.parseHexColor

object MacAppIconCache {
  private val cache = LruCache<String, ImageBitmap>(48)

  fun decode(dataUri: String?): ImageBitmap? {
    if (dataUri.isNullOrBlank()) return null
    cache.get(dataUri)?.let { return it }
    val commaIdx = dataUri.indexOf(',')
    val b64 = if (commaIdx >= 0) dataUri.substring(commaIdx + 1) else dataUri
    val bmp = runCatching {
      val bytes = Base64.decode(b64, Base64.DEFAULT)
      BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap()
    }.getOrNull() ?: return null
    cache.put(dataUri, bmp)
    return bmp
  }
}

private fun resolveSiteLogoRes(icon: String, sourceId: String): Int? {
  val key = (icon.ifBlank { sourceId }).lowercase().trim()
  return when (key) {
    "bilibili", "bili" -> R.drawable.logo_bilibili
    "youtube", "yt" -> R.drawable.logo_youtube
    "douyin" -> R.drawable.logo_douyin
    "iqiyi" -> R.drawable.logo_iqiyi
    "tencent", "qq" -> R.drawable.logo_tencent
    "youku" -> R.drawable.logo_youku
    "mango", "mgtv" -> R.drawable.logo_mango
    "cctv" -> R.drawable.logo_cctv
    "netflix" -> R.drawable.logo_netflix
    "disney", "disneyplus" -> R.drawable.logo_disney
    "twitch" -> R.drawable.logo_twitch
    "douyu" -> R.drawable.logo_douyu
    "huya" -> R.drawable.logo_huya
    "7movies" -> R.drawable.logo_7movies
    "ddys" -> R.drawable.logo_ddys
    else -> null
  }
}

@Composable
fun SiteLogoBadge(
  source: Source,
  size: Dp = 36.dp,
  modifier: Modifier = Modifier,
) {
  SiteLogoBadge(
    icon = source.icon,
    sourceId = source.id,
    name = source.name,
    colorHex = source.color,
    size = size,
    modifier = modifier,
  )
}

@Composable
fun SiteLogoBadge(
  icon: String,
  sourceId: String,
  name: String,
  colorHex: String,
  size: Dp = 36.dp,
  modifier: Modifier = Modifier,
) {
  val shape = RoundedCornerShape(size * 0.26f)
  val resId = remember(icon, sourceId) { resolveSiteLogoRes(icon, sourceId) }
  if (resId != null) {
    Image(
      painter = painterResource(id = resId),
      contentDescription = name,
      contentScale = ContentScale.Crop,
      modifier = modifier
        .size(size)
        .clip(shape),
    )
  } else {
    val brand = parseHexColor(colorHex)
    Box(
      modifier = modifier
        .size(size)
        .clip(shape)
        .background(
          Brush.linearGradient(
            listOf(brand.copy(alpha = 0.85f), brand.copy(alpha = 0.45f)),
          ),
        ),
      contentAlignment = Alignment.Center,
    ) {
      Text(
        text = name.trim().take(1).uppercase().ifEmpty { "L" },
        color = Color.White,
        fontSize = (size.value * 0.44f).sp,
        fontWeight = FontWeight.Bold,
      )
    }
  }
}

@Composable
fun MacAppIconView(
  app: MacRunningApp?,
  size: Dp = 24.dp,
  modifier: Modifier = Modifier,
) {
  val bitmap = remember(app?.icon) { MacAppIconCache.decode(app?.icon) }
  val shape = RoundedCornerShape(size * 0.24f)
  if (bitmap != null) {
    Image(
      bitmap = bitmap,
      contentDescription = app?.name ?: "Mac 应用",
      contentScale = ContentScale.Fit,
      modifier = modifier
        .size(size)
        .clip(shape),
    )
  } else {
    Box(
      modifier = modifier.size(size),
      contentAlignment = Alignment.Center,
    ) {
      Icon(
        imageVector = Icons.Rounded.Apps,
        contentDescription = app?.name ?: "Mac 应用",
        tint = Color.White.copy(alpha = 0.88f),
        modifier = Modifier.size(size * 0.78f),
      )
    }
  }
}
