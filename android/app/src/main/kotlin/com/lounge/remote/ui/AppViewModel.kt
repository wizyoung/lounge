package com.lounge.remote.ui

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import com.lounge.remote.data.ProfileStore
import com.lounge.remote.data.SavedMacProfile
import com.lounge.remote.data.ScreenControlMode
import com.lounge.remote.data.StreamQuality
import com.lounge.remote.net.RemoteClient
import com.lounge.remote.stream.ScreenStreamClient
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Activity-scoped ViewModel surviving fold/unfold and rotation smoothly while owning
 * `RemoteClient`, `ScreenStreamClient` (for full Screen Share), and standalone `audioOnlyStream`.
 */
class AppViewModel(application: Application) : AndroidViewModel(application) {
  val store = ProfileStore(application)
  val remote = RemoteClient(application, store)
  val screenStream = ScreenStreamClient(remote.okHttp)
  val audioOnlyStream = ScreenStreamClient(remote.okHttp)

  private val _localCursorEnabled = MutableStateFlow(store.localCursorEnabled)
  val localCursorEnabled: StateFlow<Boolean> = _localCursorEnabled.asStateFlow()

  private val _mouseDockMode = MutableStateFlow(store.mouseDockMode)
  val mouseDockMode: StateFlow<String> = _mouseDockMode.asStateFlow()

  private val _virtualDisplayDefault = MutableStateFlow(store.virtualDisplayDefault)
  val virtualDisplayDefault: StateFlow<Boolean> = _virtualDisplayDefault.asStateFlow()

  private val _preferredQuality = MutableStateFlow(store.preferredQuality)
  val preferredQuality: StateFlow<StreamQuality> = _preferredQuality.asStateFlow()

  private val _controlMode = MutableStateFlow(store.defaultControlMode)
  val controlMode: StateFlow<ScreenControlMode> = _controlMode.asStateFlow()

  init {
    // Stop auxiliary audio-only and screen streams immediately before device switch, delete, or manual disconnect
    remote.onBeforeDeviceSessionReset = {
      if (audioOnlyStream.audioEnabled.value) {
        audioOnlyStream.stop()
      }
      if (screenStream.isActiveSession) {
        screenStream.stop()
      }
    }
  }

  fun setLocalCursorEnabled(enabled: Boolean) {
    store.localCursorEnabled = enabled
    _localCursorEnabled.value = enabled
  }

  fun setMouseDockMode(mode: String) {
    store.mouseDockMode = mode
    _mouseDockMode.value = mode
  }

  fun setVirtualDisplayDefault(enabled: Boolean) {
    store.virtualDisplayDefault = enabled
    _virtualDisplayDefault.value = enabled
  }

  fun setPreferredQuality(quality: StreamQuality) {
    store.preferredQuality = quality
    _preferredQuality.value = quality
  }

  fun setControlMode(mode: ScreenControlMode) {
    store.defaultControlMode = mode
    _controlMode.value = mode
  }

  fun toggleStandalonePhoneAudio() {
    if (audioOnlyStream.audioEnabled.value) {
      audioOnlyStream.stop()
      remote.showToast("已恢复电脑扬声器发声")
      return
    }
    if (remote.manuallyDisconnected.value) {
      remote.showToast("当前已手动断开连接，请先重连")
      return
    }
    val profile = remote.activeProfile ?: return
    val fallbackHost = profile.allHosts.firstOrNull().orEmpty()
    val (fallbackHostClean, fallbackPort) = SavedMacProfile.splitHostPort(fallbackHost, profile.tcpPort)
    val host = remote.activeHost.value.ifBlank { fallbackHostClean }
    val port = remote.activePort.value.takeIf { it in 1..65535 } ?: fallbackPort
    if (host.isBlank() || profile.token.isBlank()) {
      remote.showToast("请先连接 Mac")
      return
    }
    audioOnlyStream.start(
      host = host,
      port = port,
      token = profile.token,
      displayId = remote.state.value.displayId.toInt(),
      audio = true,
      audioOnly = true,
    )
    remote.showToast("电脑声音已投到手机（电脑静音）")
  }

  override fun onCleared() {
    super.onCleared()
    screenStream.shutdown()
    audioOnlyStream.shutdown()
    remote.shutdown()
  }
}
