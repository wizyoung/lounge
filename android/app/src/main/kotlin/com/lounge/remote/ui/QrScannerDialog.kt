package com.lounge.remote.ui

import android.Manifest
import android.content.pm.PackageManager
import android.util.Size
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import com.lounge.remote.ui.theme.LoungeColors
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 100% offline CameraX + ZXing QR pairing scanner (zero GMS dependency).
 * Explicitly unbinds Preview & ImageAnalysis and guards late camera-provider callbacks on dispose.
 */
@Composable
fun QrScannerDialog(
  onScanned: (String) -> Unit,
  onDismiss: () -> Unit,
) {
  val context = LocalContext.current
  val lifecycleOwner = LocalLifecycleOwner.current
  var hasPermission by remember {
    mutableStateOf(
      ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED,
    )
  }

  val permissionLauncher = rememberLauncherForActivityResult(
    ActivityResultContracts.RequestPermission(),
  ) { granted ->
    hasPermission = granted
  }

  LaunchedEffect(Unit) {
    if (!hasPermission) {
      permissionLauncher.launch(Manifest.permission.CAMERA)
    }
  }

  val analyzerExecutor = remember { Executors.newSingleThreadExecutor() }
  val delivered = remember { AtomicBoolean(false) }
  val disposed = remember { AtomicBoolean(false) }
  val boundState = remember {
    object {
      var provider: ProcessCameraProvider? = null
      var preview: Preview? = null
      var analysis: ImageAnalysis? = null
    }
  }

  DisposableEffect(Unit) {
    onDispose {
      disposed.set(true)
      runCatching { boundState.analysis?.clearAnalyzer() }
      val p = boundState.provider
      val prev = boundState.preview
      val ana = boundState.analysis
      if (p != null) {
        val toUnbind = listOfNotNull(prev, ana)
        if (toUnbind.isNotEmpty()) {
          runCatching { p.unbind(*toUnbind.toTypedArray()) }
        }
      }
      boundState.provider = null
      boundState.preview = null
      boundState.analysis = null
      analyzerExecutor.shutdownNow()
    }
  }

  Dialog(
    onDismissRequest = onDismiss,
    properties = DialogProperties(usePlatformDefaultWidth = false),
  ) {
    Box(
      modifier = Modifier
        .fillMaxSize()
        .background(Color.Black),
    ) {
      if (hasPermission) {
        AndroidView(
          factory = { ctx ->
            val previewView = PreviewView(ctx).apply {
              scaleType = PreviewView.ScaleType.FILL_CENTER
            }
            val cameraProviderFuture = ProcessCameraProvider.getInstance(ctx)
            cameraProviderFuture.addListener(
              {
                if (disposed.get()) return@addListener
                val provider = runCatching { cameraProviderFuture.get() }.getOrNull() ?: return@addListener
                if (disposed.get()) return@addListener

                val preview = Preview.Builder().build().also {
                  it.surfaceProvider = previewView.surfaceProvider
                }
                val resolutionSelector = ResolutionSelector.Builder()
                  .setResolutionStrategy(
                    ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER),
                  )
                  .build()
                val analysis = ImageAnalysis.Builder()
                  .setResolutionSelector(resolutionSelector)
                  .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                  .build()

                val reader = MultiFormatReader().apply {
                  setHints(mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE)))
                }

                analysis.setAnalyzer(analyzerExecutor) { image ->
                  try {
                    if (disposed.get() || delivered.get()) return@setAnalyzer
                    val decoded = decodeQrFromImage(reader, image)
                    if (!decoded.isNullOrBlank() && !disposed.get() && delivered.compareAndSet(false, true)) {
                      ContextCompat.getMainExecutor(ctx).execute {
                        if (!disposed.get()) {
                          onScanned(decoded)
                        }
                      }
                    }
                  } finally {
                    image.close()
                  }
                }

                boundState.provider = provider
                boundState.preview = preview
                boundState.analysis = analysis

                runCatching {
                  provider.unbindAll()
                  provider.bindToLifecycle(
                    lifecycleOwner,
                    CameraSelector.DEFAULT_BACK_CAMERA,
                    preview,
                    analysis,
                  )
                }
              },
              ContextCompat.getMainExecutor(ctx),
            )
            previewView
          },
          modifier = Modifier.fillMaxSize(),
        )

        Box(
          modifier = Modifier
            .size(240.dp)
            .align(Alignment.Center)
            .border(2.5.dp, LoungeColors.LiveGreen, RoundedCornerShape(24.dp)),
        )

        Text(
          text = "对准 Mac 端 Lounge 顶部「连接与配对」二维码",
          color = Color.White,
          fontSize = 13.sp,
          fontWeight = FontWeight.Medium,
          modifier = Modifier
            .align(Alignment.BottomCenter)
            .padding(bottom = 64.dp)
            .clip(CircleShape)
            .background(Color(0xB8000000))
            .padding(horizontal = 16.dp, vertical = 9.dp),
        )
      } else {
        Column(
          modifier = Modifier
            .align(Alignment.Center)
            .padding(24.dp),
          horizontalAlignment = Alignment.CenterHorizontally,
          verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
          Text("需要相机权限以扫描配对二维码", color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
          Button(onClick = { permissionLauncher.launch(Manifest.permission.CAMERA) }) {
            Text("授予相机权限")
          }
        }
      }

      Row(
        modifier = Modifier
          .fillMaxWidth()
          .padding(top = 48.dp, start = 16.dp, end = 16.dp)
          .align(Alignment.TopCenter),
        horizontalArrangement = Arrangement.End,
      ) {
        Box(
          modifier = Modifier
            .size(40.dp)
            .clip(CircleShape)
            .background(Color(0xAA000000))
            .clickable { onDismiss() },
          contentAlignment = Alignment.Center,
        ) {
          Icon(Icons.Rounded.Close, contentDescription = "关闭扫码", tint = Color.White)
        }
      }
    }
  }
}

private fun decodeQrFromImage(reader: MultiFormatReader, image: ImageProxy): String? {
  val yPlane = image.planes.firstOrNull() ?: return null
  val buffer = yPlane.buffer
  val rowStride = yPlane.rowStride
  val width = image.width
  val height = image.height
  if (width <= 0 || height <= 0) return null

  val bytes = ByteArray(buffer.remaining())
  buffer.get(bytes)

  val packed = if (rowStride == width) {
    bytes
  } else {
    val out = ByteArray(width * height)
    for (row in 0 until height) {
      val srcOff = row * rowStride
      if (srcOff + width <= bytes.size) {
        bytes.copyInto(out, row * width, srcOff, srcOff + width)
      }
    }
    out
  }

  val source = PlanarYUVLuminanceSource(packed, width, height, 0, 0, width, height, false)
  val bitmap = BinaryBitmap(HybridBinarizer(source))
  return runCatching { reader.decodeWithState(bitmap).text }.getOrNull().also { reader.reset() }
}
