package com.lounge.remote

import android.graphics.Color
import android.os.Bundle
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.fragment.app.FragmentActivity
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import com.lounge.remote.ui.AppViewModel
import com.lounge.remote.ui.RemoteScreen
import com.lounge.remote.ui.ScreenShareScreen
import com.lounge.remote.ui.theme.LoungeTheme

class MainActivity : FragmentActivity() {
  private val viewModel: AppViewModel by viewModels()

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    enableEdgeToEdge(
      statusBarStyle = SystemBarStyle.dark(Color.TRANSPARENT),
      navigationBarStyle = SystemBarStyle.dark(Color.TRANSPARENT),
    )

    setContent {
      LoungeTheme {
        var inScreenShare by rememberSaveable { mutableStateOf(false) }
        var handoffAudio by rememberSaveable { mutableStateOf(false) }

        if (inScreenShare) {
          ScreenShareScreen(
            viewModel = viewModel,
            initialAudioEnabled = handoffAudio,
            onExit = {
              handoffAudio = false
              inScreenShare = false
            },
          )
        } else {
          RemoteScreen(
            viewModel = viewModel,
            onOpenScreenShare = { audio ->
              handoffAudio = audio
              inScreenShare = true
            },
          )
        }
      }
    }
  }

  override fun onResume() {
    super.onResume()
    viewModel.remote.onAppForeground()
    viewModel.screenStream.onForeground()
  }

  override fun onStop() {
    super.onStop()
    viewModel.remote.onAppBackground()
    viewModel.screenStream.onBackground()
  }
}
