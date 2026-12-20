package com.lounge.remote.ui

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.lounge.remote.data.ProfileStore
import com.lounge.remote.data.SavedMacProfile
import com.lounge.remote.data.ScreenControlMode
import com.lounge.remote.data.StreamQuality
import com.lounge.remote.net.MacUnlockException
import com.lounge.remote.net.MacUnlockOutcome
import com.lounge.remote.net.MacUnlockResult
import com.lounge.remote.net.RemoteClient
import com.lounge.remote.net.UnlockTargetSnapshot
import com.lounge.remote.net.VaultSaveResult
import com.lounge.remote.stream.ScreenStreamClient
import com.lounge.remote.stream.ScreenStreamStatus
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

data class MacUnlockFinalizationState(
  val inProgress: Boolean = false,
  val statusText: String = "",
  val errorText: String? = null,
  val vaultRefreshSeq: Long = 0L,
)

/**
 * Activity-scoped ViewModel surviving fold/unfold and rotation smoothly while owning
 * `RemoteClient`, `ScreenStreamClient` (for full Screen Share), standalone `audioOnlyStream`,
 * and sheet-dismiss-proof post-unlock finalization.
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

  private val _unlockFinalization = MutableStateFlow(MacUnlockFinalizationState())
  val unlockFinalization: StateFlow<MacUnlockFinalizationState> = _unlockFinalization.asStateFlow()

  private val _unlockSuccessSeq = MutableStateFlow(0L)
  val unlockSuccessSeq: StateFlow<Long> = _unlockSuccessSeq.asStateFlow()

  private var unlockFinalizeJob: Job? = null

  init {
    // Stop auxiliary audio-only and screen streams immediately before device switch, delete, or manual disconnect
    remote.onBeforeDeviceSessionReset = {
      unlockFinalizeJob?.cancel()
      unlockFinalizeJob = null
      _unlockFinalization.value = MacUnlockFinalizationState(
        vaultRefreshSeq = _unlockFinalization.value.vaultRefreshSeq + 1L,
      )
      if (audioOnlyStream.audioEnabled.value) {
        audioOnlyStream.stop()
      }
      if (screenStream.isActiveSession) {
        screenStream.stop()
      }
    }
  }

  fun clearUnlockFinalizationFeedback() {
    val cur = _unlockFinalization.value
    if (!cur.inProgress) {
      _unlockFinalization.value = cur.copy(statusText = "", errorText = null)
    }
  }

  private fun notifyUnlockConfirmed() {
    _unlockSuccessSeq.value += 1L
    if (screenStream.status.value is ScreenStreamStatus.ScreenLocked) {
      screenStream.reconnectNow()
    }
  }

  /**
   * Completes post-ARD unlock steps inside `viewModelScope` so dismissing `UnlockMacSheet`
   * can NEVER drop an attached clamshell keepalive, cancel credential persistence, or leave
   * `ScreenShareScreen` stuck on the locked overlay.
   */
  fun finalizeMacUnlock(
    target: UnlockTargetSnapshot,
    username: String,
    password: String,
    shouldSaveAfter: Boolean,
    expectedEntryEpoch: Long? = null,
    result: MacUnlockResult,
  ) {
    val keepalive = result.keepalive
    if (!remote.isUnlockTargetValid(target)) {
      keepalive?.stop()
      _unlockFinalization.value = _unlockFinalization.value.copy(
        inProgress = false,
        statusText = "",
        errorText = MacUnlockException.TargetChanged().message,
      )
      return
    }

    if (result.outcome == MacUnlockOutcome.ALREADY_UNLOCKED) {
      keepalive?.stop()
      _unlockFinalization.value = _unlockFinalization.value.copy(
        inProgress = false,
        statusText = "",
        errorText = null,
      )
      remote.showToast("Mac 当前已是解锁状态")
      notifyUnlockConfirmed()
      return
    }

    if (result.authenticated) {
      remote.updateActiveProfileUsername(username, expectedProfileId = target.profileId)
    }

    if (result.outcome == MacUnlockOutcome.UNLOCKED && keepalive != null) {
      // Attach keepalive SYNCHRONOUSLY before any coroutine suspension so it can never be orphaned.
      val attached = remote.attachClamshellKeepalive(
        session = keepalive,
        target = target,
        verifiedAddress = result.verifiedAddress,
      )
      if (!attached) {
        _unlockFinalization.value = _unlockFinalization.value.copy(
          inProgress = false,
          statusText = "",
          errorText = "目标设备或连接状态已变化，已停止保活连接",
        )
        return
      }
      _unlockFinalization.value = _unlockFinalization.value.copy(
        inProgress = false,
        statusText = "",
        errorText = null,
      )
      notifyUnlockConfirmed()
      if (shouldSaveAfter && result.authenticated) {
        unlockFinalizeJob?.cancel()
        unlockFinalizeJob = viewModelScope.launch {
          when (val saveRes = remote.saveUnlockCredentialIfValid(target, username, password, expectedEntryEpoch)) {
            VaultSaveResult.Saved -> {
              _unlockFinalization.value = _unlockFinalization.value.copy(
                vaultRefreshSeq = _unlockFinalization.value.vaultRefreshSeq + 1L,
              )
              remote.showToast("已解锁 Mac（合盖零流量防重锁保活已开启）")
            }
            is VaultSaveResult.Failed -> {
              remote.showToast("已解锁 Mac（合盖保活已开启），但保存密码失败：${saveRes.reason}")
            }
          }
        }
      } else {
        remote.showToast("已解锁 Mac（合盖零流量防重锁保活已开启）")
      }
      return
    }

    // Any remaining outcome should not retain a keepalive socket.
    keepalive?.stop()

    unlockFinalizeJob?.cancel()
    _unlockFinalization.value = _unlockFinalization.value.copy(
      inProgress = true,
      statusText = if (result.outcome == MacUnlockOutcome.UNLOCKED) "已解锁，正在复核桌面状态…" else "正在完成收尾…",
      errorText = null,
    )
    unlockFinalizeJob = viewModelScope.launch {
      try {
        val saveError = if (shouldSaveAfter && result.authenticated) {
          when (val saveRes = remote.saveUnlockCredentialIfValid(target, username, password, expectedEntryEpoch)) {
            VaultSaveResult.Saved -> {
              _unlockFinalization.value = _unlockFinalization.value.copy(
                vaultRefreshSeq = _unlockFinalization.value.vaultRefreshSeq + 1L,
              )
              null
            }
            is VaultSaveResult.Failed -> saveRes.reason
          }
        } else {
          null
        }

        when (result.outcome) {
          MacUnlockOutcome.UNLOCKED -> {
            // Verify macOS ScreensharingAgent didn't re-lock on disconnect (RestoreMachineState default = YES)
            delay(650L)
            if (!remote.isUnlockTargetValid(target)) {
              throw MacUnlockException.TargetChanged()
            }
            when (remote.fetchScreenLocked(target, expectedAddress = result.verifiedAddress)) {
              true -> {
                val msg = buildString {
                  append("Mac 解锁成功后被系统「屏幕共享断开自动回锁」重新锁上了。请点击下方「复制 Mac 防自动回锁终端命令」并在 Mac 终端执行一次即可永久解决。")
                  if (saveError != null) append("\n另：密码保存失败（$saveError）。")
                }
                _unlockFinalization.value = _unlockFinalization.value.copy(
                  inProgress = false,
                  statusText = "",
                  errorText = msg,
                )
                remote.showToast("解锁后被 Mac 屏幕共享自动回锁，请查看防回锁命令")
              }
              false -> {
                _unlockFinalization.value = _unlockFinalization.value.copy(
                  inProgress = false,
                  statusText = "",
                  errorText = null,
                )
                remote.showToast(
                  if (saveError != null) {
                    "已解锁 Mac，但保存密码失败：$saveError"
                  } else {
                    "已解锁 Mac 屏幕"
                  },
                )
                notifyUnlockConfirmed()
              }
              null -> {
                val msg = buildString {
                  append("ARD 认证与解锁已完成，但断开后未能复核 Mac 锁屏状态，请返回查看桌面。")
                  if (saveError != null) append("（保存密码失败：$saveError）")
                }
                _unlockFinalization.value = _unlockFinalization.value.copy(
                  inProgress = false,
                  statusText = msg,
                  errorText = null,
                )
                if (saveError != null) {
                  remote.showToast("保存密码失败：$saveError")
                }
              }
            }
          }

          MacUnlockOutcome.STILL_LOCKED -> {
            val msg = buildString {
              append("苹果 ARD 认证已通过并尝试解锁，但目标 Mac 仍处于锁屏状态。请确认锁屏密码输入法是否为英文或稍后重试。")
              if (saveError != null) append("\n另：密码保存失败（$saveError）。")
            }
            _unlockFinalization.value = _unlockFinalization.value.copy(
              inProgress = false,
              statusText = "",
              errorText = msg,
            )
          }

          MacUnlockOutcome.STATUS_UNKNOWN -> {
            val msg = buildString {
              append("已完成苹果 ARD 认证与屏幕唤醒，但未能读取 Mac 锁屏状态（未确认是否已解锁），请返回确认桌面画面。")
              if (saveError != null) append("（保存密码失败：$saveError）")
            }
            _unlockFinalization.value = _unlockFinalization.value.copy(
              inProgress = false,
              statusText = msg,
              errorText = null,
            )
            if (saveError != null) {
              remote.showToast("保存密码失败：$saveError")
            }
          }

          MacUnlockOutcome.ALREADY_UNLOCKED -> Unit
        }
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        _unlockFinalization.value = _unlockFinalization.value.copy(
          inProgress = false,
          statusText = "",
          errorText = e.message ?: "解锁收尾失败",
        )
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
    unlockFinalizeJob?.cancel()
    screenStream.shutdown()
    audioOnlyStream.shutdown()
    remote.shutdown()
  }
}
