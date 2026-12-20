package com.lounge.remote.ui

import android.view.HapticFeedbackConstants
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.VolumeOff
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.FastForward
import androidx.compose.material.icons.rounded.FastRewind
import androidx.compose.material.icons.rounded.Fullscreen
import androidx.compose.material.icons.rounded.Headphones
import androidx.compose.material.icons.rounded.Home
import androidx.compose.material.icons.rounded.Keyboard
import androidx.compose.material.icons.rounded.KeyboardArrowDown
import androidx.compose.material.icons.rounded.MoreHoriz
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.QrCodeScanner
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Tv
import androidx.compose.material.icons.rounded.UnfoldLess
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.lounge.remote.data.ActiveTransport
import com.lounge.remote.data.RemoteCommand
import com.lounge.remote.ui.theme.LoungeColors
import com.lounge.remote.ui.theme.parseHexColor

private enum class RemoteSheet {
  CONNECTION,
  CHANNELS,
  KEYBOARD,
  MORE,
  UNLOCK_MAC,
}

/**
 * Foldable-adaptive Lounge Remote main cockpit:
 * - Narrow outer cover screen / standard phone: sleek vertical 1-hand layout.
 * - Unfolded vivo X Fold5 inner screen / landscape tablet (>= 600dp wide): spacious 2-pane cockpit
 *   with large 120Hz Trackpad on the left and dedicated Screen Share + Media + Nav deck on the right!
 */
@Composable
fun RemoteScreen(
  viewModel: AppViewModel,
  onOpenScreenShare: (handoffAudio: Boolean) -> Unit,
) {
  val remote = viewModel.remote
  val tvState by remote.state.collectAsState()
  val connected by remote.connected.collectAsState()
  val transport by remote.activeTransport.collectAsState()
  val profiles by remote.profiles.collectAsState()
  val activeProfileId by remote.activeProfileId.collectAsState()
  val manuallyDisconnected by remote.manuallyDisconnected.collectAsState()
  val toast by remote.toast.collectAsState()
  val sensitivity by remote.trackpadSensitivity.collectAsState()
  val clamshellKeepaliveActive by remote.clamshellKeepaliveActive.collectAsState()
  val audioOnlyActive by viewModel.audioOnlyStream.audioEnabled.collectAsState()

  val view = LocalView.current
  val accentColor = remember(tvState.activeSource?.color) {
    parseHexColor(tvState.activeSource?.color)
  }

  var activeSheet by remember { mutableStateOf<RemoteSheet?>(null) }
  var dragLocked by remember { mutableStateOf(false) }
  var mediaGestureMode by remember { mutableStateOf(false) }
  var showDeviceMenu by remember { mutableStateOf(false) }

  LaunchedEffect(tvState.inVideoFullscreen) {
    mediaGestureMode = tvState.inVideoFullscreen
  }

  fun launchScreenShare() {
    if (manuallyDisconnected) {
      remote.showToast("当前已手动断开连接，请先重连")
      return
    }
    val handoff = audioOnlyActive
    if (handoff) {
      viewModel.audioOnlyStream.stop()
    }
    onOpenScreenShare(handoff)
  }

  val statusDotColor = when {
    manuallyDisconnected -> Color.Gray
    connected && transport == ActiveTransport.LAN_UDP -> LoungeColors.LiveGreen
    connected -> Color(0xFF0A84FF)
    else -> LoungeColors.WarningAmber
  }

  Box(
    modifier = Modifier
      .fillMaxSize()
      .background(LoungeColors.Obsidian)
      .background(
        Brush.radialGradient(
          colors = listOf(accentColor.copy(alpha = 0.20f), Color.Transparent),
          radius = 950f,
        ),
      )
      .statusBarsPadding()
      .navigationBarsPadding(),
  ) {
    Column(
      modifier = Modifier
        .fillMaxSize()
        .padding(horizontal = 14.dp, vertical = 10.dp),
      verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
      // Top Bar
      Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
      ) {
          // Channels switcher pill (shows real site brand logo when playing!)
        Row(
          modifier = Modifier
            .clip(CircleShape)
            .background(Color.White.copy(alpha = 0.08f))
            .border(1.dp, Color.White.copy(alpha = 0.12f), CircleShape)
            .clickable { activeSheet = RemoteSheet.CHANNELS }
            .padding(horizontal = 11.dp, vertical = 8.dp),
          verticalAlignment = Alignment.CenterVertically,
          horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
          val playingSource = if ((tvState.screen == "site" || tvState.screen == "external") && !tvState.hidden) {
            tvState.activeSource
          } else {
            null
          }
          if (playingSource != null) {
            SiteLogoBadge(source = playingSource, size = 20.dp)
          } else {
            Icon(
              imageVector = if (tvState.hidden) Icons.Rounded.DesktopWindows else Icons.Rounded.Tv,
              contentDescription = "切换频道",
              tint = accentColor,
              modifier = Modifier.size(18.dp),
            )
          }
          Icon(
            imageVector = Icons.Rounded.KeyboardArrowDown,
            contentDescription = null,
            tint = LoungeColors.TextSecondary,
            modifier = Modifier.size(14.dp),
          )
        }

        Spacer(modifier = Modifier.weight(1f))

        // Device & Transport status switcher
        Box {
          Row(
            modifier = Modifier
              .height(40.dp)
              .widthIn(min = 108.dp, max = 220.dp)
              .clip(RoundedCornerShape(20.dp))
              .background(Color.White.copy(alpha = 0.08f))
              .border(1.dp, Color.White.copy(alpha = 0.12f), RoundedCornerShape(20.dp))
              .clickable {
                if (profiles.isEmpty()) {
                  activeSheet = RemoteSheet.CONNECTION
                } else {
                  showDeviceMenu = true
                }
              }
              .padding(horizontal = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
          ) {
            Box(
              modifier = Modifier
                .size(7.dp)
                .clip(CircleShape)
                .background(statusDotColor),
            )
            Column(verticalArrangement = Arrangement.Center) {
              Text(
                text = remote.activeDeviceDisplayName,
                color = Color.White,
                fontSize = 12.sp,
                lineHeight = 14.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
              )
              Text(
                text = if (manuallyDisconnected) "已断开" else transport.badgeText,
                color = if (connected) LoungeColors.LiveGreen else LoungeColors.WarningAmber,
                fontSize = 10.sp,
                lineHeight = 12.sp,
                fontWeight = FontWeight.Medium,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
              )
            }
          }

          DropdownMenu(expanded = showDeviceMenu, onDismissRequest = { showDeviceMenu = false }) {
            profiles.forEach { p ->
              DropdownMenuItem(
                text = { Text("${if (p.id == activeProfileId) "✓ " else ""}${p.displayName} (${p.subtitle})") },
                onClick = {
                  showDeviceMenu = false
                  if (p.id != activeProfileId) {
                    remote.switchProfile(p)
                  } else if (manuallyDisconnected) {
                    remote.resumeConnection()
                  }
                },
              )
            }
            HorizontalDivider()
            if (manuallyDisconnected) {
              DropdownMenuItem(
                text = { Text("重新连接") },
                onClick = { showDeviceMenu = false; remote.resumeConnection() },
              )
            } else {
              DropdownMenuItem(
                text = { Text("暂时断开连接") },
                onClick = { showDeviceMenu = false; remote.pauseConnection() },
              )
            }
            DropdownMenuItem(
              text = { Text("管理设备 / 扫码配对") },
              onClick = { showDeviceMenu = false; activeSheet = RemoteSheet.CONNECTION },
            )
          }
        }

        Spacer(modifier = Modifier.weight(1f))

        if (remote.isConfigured) {
          CircleActionButton(
            icon = Icons.Rounded.Headphones,
            contentDescription = "手机发声",
            active = audioOnlyActive,
            activeBg = LoungeColors.LiveGreen,
            onClick = { viewModel.toggleStandalonePhoneAudio() },
          )

          CircleActionButton(
            icon = Icons.Rounded.DesktopWindows,
            contentDescription = "全屏控制 Mac 桌面",
            active = false,
            activeBg = accentColor,
            onClick = { launchScreenShare() },
          )
        }

        CircleActionButton(
          icon = Icons.Rounded.MoreHoriz,
          contentDescription = "更多与设置",
          active = false,
          activeBg = Color.White,
          onClick = { activeSheet = RemoteSheet.MORE },
        )
      }

      if (!remote.isConfigured) {
        // Clean first-run pairing hero card
        Box(
          modifier = Modifier
            .fillMaxWidth()
            .weight(1f),
          contentAlignment = Alignment.Center,
        ) {
          Column(
            modifier = Modifier
              .fillMaxWidth()
              .clip(RoundedCornerShape(24.dp))
              .background(Color.White.copy(alpha = 0.06f))
              .border(1.dp, Color.White.copy(alpha = 0.12f), RoundedCornerShape(24.dp))
              .padding(24.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(14.dp),
          ) {
            Icon(
              imageVector = Icons.Rounded.DesktopWindows,
              contentDescription = null,
              tint = LoungeColors.LiveGreen,
              modifier = Modifier.size(44.dp),
            )
            Text("欢迎使用 Lounge 安卓版", color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold)
            Text(
              text = "打开 Mac 端 Lounge 顶部「连接与配对」二维码，扫码或局域网自动发现即可 60fps 控屏 + 120Hz 触控板。",
              color = LoungeColors.TextSecondary,
              fontSize = 13.sp,
            )
            Button(
              onClick = { activeSheet = RemoteSheet.CONNECTION },
              colors = ButtonDefaults.buttonColors(containerColor = LoungeColors.LiveGreen, contentColor = Color.Black),
              modifier = Modifier
                .fillMaxWidth()
                .height(48.dp),
            ) {
              Icon(Icons.Rounded.QrCodeScanner, contentDescription = null)
              Spacer(Modifier.width(8.dp))
              Text("扫码或发现 Mac", fontSize = 15.sp, fontWeight = FontWeight.Bold)
            }
          }
        }
      } else {
        // Optional status banner (Lock screen / Clamshell keepalive / Audio-only / Accessibility)
        if (tvState.screenLocked == true) {
          StatusBanner(
            text = "Mac 当前处于锁屏状态，解锁后可恢复桌面控制",
            color = LoungeColors.WarningAmber,
            actionLabel = "解锁 Mac",
            onAction = { activeSheet = RemoteSheet.UNLOCK_MAC },
          )
        } else if (clamshellKeepaliveActive) {
          StatusBanner(
            text = "合盖零流量防重锁保活中（5900 仅心跳无视频）",
            color = LoungeColors.LiveGreen,
            actionLabel = "停止保活",
            onAction = { remote.releaseClamshellKeepalive() },
          )
        } else if (audioOnlyActive) {
          StatusBanner(
            text = "手机发声中 · Mac 已静音（点顶部耳机切回电脑）",
            color = LoungeColors.LiveGreen,
          )
        } else if (!tvState.pointerReady) {
          StatusBanner(
            text = "请在 Mac 授予辅助功能权限以启用指针控制",
            color = LoungeColors.WarningAmber,
            actionLabel = "打开设置",
            onAction = { remote.sendCommand(RemoteCommand(kind = "pointer-settings")) },
          )
        }

        // Foldable-adaptive workspace: 2-pane cockpit when unfolded (>= 600dp), 1-column when folded
        BoxWithConstraints(
          modifier = Modifier
            .fillMaxWidth()
            .weight(1f),
        ) {
          val isWideCockpit = maxWidth >= 600.dp

          val hasMultiDisplays = tvState.displays.size > 1
          val trackpadBlock: @Composable (Modifier) -> Unit = { mod ->
            TrackpadSurface(
              modifier = mod,
              accentColor = accentColor,
              sensitivity = sensitivity,
              currentVolume = tvState.volume,
              mediaGestureMode = mediaGestureMode,
              dragLocked = dragLocked,
              currentTitle = tvState.currentTitle,
              hasMultipleDisplays = hasMultiDisplays,
              onToggleMediaMode = { mediaGestureMode = !mediaGestureMode },
              onCenterCursor = {
                view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                if (hasMultiDisplays) remote.sendPointerWarpDisplay() else remote.sendPointerCenter()
              },
              onMove = { dx, dy -> remote.sendPointerMove(dx, dy) },
              onClick = { btn ->
                if (dragLocked) {
                  dragLocked = false
                  remote.sendPointerDragEnd()
                } else {
                  remote.sendPointerClick(btn)
                }
              },
              onDragChanged = { active ->
                dragLocked = active
                if (active) remote.sendPointerDragStart() else remote.sendPointerDragEnd()
              },
              onScroll = { dx, dy -> remote.sendPointerScroll(dx, dy) },
              onScrollEnd = { remote.sendPointerScrollEnd() },
              onPinchZoom = { delta, phase -> remote.sendPinchZoom(delta, phase) },
              onDockSwipe = { off, axis, phase -> remote.sendDockSwipe(off, axis, phase) },
              onVolumeScrub = { vol -> remote.sendVolumeScrub(vol) },
              onSeekScrub = { delta, mode -> remote.sendSeekScrub(delta, mode) },
            )
          }

          val controlDeck: @Composable (Modifier) -> Unit = { mod ->
            Column(
              modifier = mod,
              verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
              // Prominent 1-tap Screen Share card on unfolded foldable cockpit
              if (isWideCockpit) {
                Row(
                  modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(16.dp))
                    .background(LoungeColors.LiveGreen.copy(alpha = 0.16f))
                    .border(1.dp, LoungeColors.LiveGreen.copy(alpha = 0.45f), RoundedCornerShape(16.dp))
                    .clickable { launchScreenShare() }
                    .padding(horizontal = 16.dp, vertical = 14.dp),
                  verticalAlignment = Alignment.CenterVertically,
                  horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                  Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Icon(Icons.Rounded.DesktopWindows, contentDescription = null, tint = LoungeColors.LiveGreen)
                    Column {
                      Text("进入 Mac 屏幕控制", color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.Bold)
                      Text("60fps H.265 硬解 · 适配展开大屏", color = LoungeColors.TextSecondary, fontSize = 11.sp)
                    }
                  }
                  Text("开启 →", color = LoungeColors.LiveGreen, fontSize = 13.sp, fontWeight = FontWeight.Bold)
                }
              }

              // Row 1: Media Playback
              Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                DeckButton(
                  icon = Icons.Rounded.FastRewind,
                  label = "-10s",
                  modifier = Modifier.weight(0.9f),
                  compactVertical = true,
                ) { remote.sendCommand(RemoteCommand(kind = "seek", value = "-10")) }

                DeckButton(
                  icon = Icons.Rounded.PlayArrow,
                  label = "播放 / 暂停",
                  accent = accentColor,
                  modifier = Modifier.weight(2.0f),
                  heightDp = 52,
                ) { remote.sendCommand(RemoteCommand(kind = "play")) }

                DeckButton(
                  icon = Icons.Rounded.FastForward,
                  label = "+10s",
                  modifier = Modifier.weight(0.9f),
                  compactVertical = true,
                ) { remote.sendCommand(RemoteCommand(kind = "seek", value = "10")) }

                DeckButton(
                  icon = Icons.Rounded.Fullscreen,
                  label = "全屏",
                  modifier = Modifier.weight(0.9f),
                  compactVertical = true,
                ) {
                  if (tvState.screen == "external") mediaGestureMode = !mediaGestureMode
                  remote.sendCommand(RemoteCommand(kind = "video-fullscreen"))
                }
              }

              // Row 2: Nav
              Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                DeckButton(Icons.AutoMirrored.Rounded.ArrowBack, "返回", modifier = Modifier.weight(1f)) {
                  remote.sendCommand(RemoteCommand(kind = "back"))
                }
                DeckButton(Icons.Rounded.Refresh, "刷新", modifier = Modifier.weight(1f)) {
                  remote.sendCommand(RemoteCommand(kind = "reload"))
                }
                DeckButton(Icons.Rounded.UnfoldLess, "Esc", modifier = Modifier.weight(1f)) {
                  if (tvState.screen == "site" && tvState.inVideoFullscreen) {
                    remote.sendCommand(RemoteCommand(kind = "exit-fullscreen"))
                  } else {
                    remote.sendKey("escape")
                  }
                }
                if (tvState.isHeadlessMode) {
                  DeckButton(Icons.Rounded.DesktopWindows, "聚焦", modifier = Modifier.weight(1f)) {
                    remote.sendKey("cmd+space")
                  }
                } else {
                  DeckButton(Icons.Rounded.Home, "主页", modifier = Modifier.weight(1f)) {
                    remote.sendCommand(RemoteCommand(kind = "home"))
                  }
                }
              }

              // Row 3: Keyboard / Volume / Close-Tab (if open) / Hide-Wake
              val isPlaying = tvState.screen == "site" || tvState.screen == "external"
              val closableTabId = if (isPlaying) {
                tvState.activeSourceId.ifBlank { tvState.openTabs.firstOrNull()?.sourceId }
              } else {
                tvState.openTabs.firstOrNull()?.sourceId
              }
              Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                DeckButton(Icons.Rounded.Keyboard, "键盘", modifier = Modifier.weight(1f)) {
                  activeSheet = RemoteSheet.KEYBOARD
                }
                DeckButton(
                  icon = if (tvState.muted) Icons.AutoMirrored.Rounded.VolumeOff else Icons.AutoMirrored.Rounded.VolumeUp,
                  label = if (tvState.muted) "已静音" else "音量 ${tvState.volume}%",
                  modifier = Modifier.weight(1.25f),
                ) {
                  remote.sendCommand(RemoteCommand(kind = "volume-mute"))
                }
                if (!closableTabId.isNullOrBlank()) {
                  DeckButton(
                    icon = Icons.Rounded.Close,
                    label = if (isPlaying) "关页" else "关后台",
                    accent = LoungeColors.ErrorRed,
                    modifier = Modifier.weight(0.95f),
                  ) {
                    remote.sendCommand(RemoteCommand(kind = "close-tab", value = closableTabId))
                    remote.showToast(if (isPlaying) "已关闭当前页面" else "已关闭后台播放页面")
                  }
                }
                DeckButton(
                  icon = Icons.Rounded.DesktopWindows,
                  label = if (tvState.isHeadlessMode) "控屏" else if (tvState.hidden) "唤起" else "后台",
                  modifier = Modifier.weight(0.95f),
                ) {
                  if (tvState.isHeadlessMode) {
                    launchScreenShare()
                  } else {
                    remote.sendCommand(RemoteCommand(kind = if (tvState.hidden) "wake" else "hide"))
                  }
                }
              }
            }
          }

          if (isWideCockpit) {
            Row(
              modifier = Modifier.fillMaxSize(),
              horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
              trackpadBlock(Modifier.weight(1.25f).fillMaxHeight())
              controlDeck(Modifier.weight(1f).align(Alignment.CenterVertically))
            }
          } else {
            Column(
              modifier = Modifier.fillMaxSize(),
              verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
              trackpadBlock(Modifier.fillMaxWidth().weight(1f))
              controlDeck(Modifier.fillMaxWidth())
            }
          }
        }
      }
    }

    // Floating Toast
    if (!toast.isNullOrBlank()) {
      Text(
        text = toast.orEmpty(),
        color = Color.White,
        fontSize = 12.sp,
        fontWeight = FontWeight.Medium,
        modifier = Modifier
          .align(Alignment.BottomCenter)
          .padding(bottom = 84.dp)
          .clip(CircleShape)
          .background(Color(0xE0000000))
          .border(1.dp, Color.White.copy(alpha = 0.16f), CircleShape)
          .padding(horizontal = 16.dp, vertical = 9.dp),
      )
    }
  }

  when (activeSheet) {
    RemoteSheet.CONNECTION -> ConnectionSheet(viewModel = viewModel, onDismiss = { activeSheet = null })
    RemoteSheet.CHANNELS -> ChannelsSheet(viewModel = viewModel, onDismiss = { activeSheet = null })
    RemoteSheet.KEYBOARD -> KeyboardSheet(viewModel = viewModel, onDismiss = { activeSheet = null })
    RemoteSheet.MORE -> MoreSettingsSheet(
      viewModel = viewModel,
      onOpenConnection = { activeSheet = RemoteSheet.CONNECTION },
      onOpenUnlockMac = { activeSheet = RemoteSheet.UNLOCK_MAC },
      onDismiss = { activeSheet = null },
    )
    RemoteSheet.UNLOCK_MAC -> UnlockMacSheet(
      viewModel = viewModel,
      onDismiss = { activeSheet = null },
    )

    null -> Unit
  }
}

@Composable
private fun CircleActionButton(
  icon: ImageVector,
  contentDescription: String,
  active: Boolean,
  activeBg: Color,
  onClick: () -> Unit,
) {
  Box(
    modifier = Modifier
      .size(36.dp)
      .clip(CircleShape)
      .background(if (active) activeBg else Color.White.copy(alpha = 0.08f))
      .border(1.dp, Color.White.copy(alpha = 0.12f), CircleShape)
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
private fun StatusBanner(
  text: String,
  color: Color,
  actionLabel: String? = null,
  onAction: (() -> Unit)? = null,
) {
  Row(
    modifier = Modifier
      .fillMaxWidth()
      .clip(RoundedCornerShape(12.dp))
      .background(color.copy(alpha = 0.15f))
      .border(1.dp, color.copy(alpha = 0.35f), RoundedCornerShape(12.dp))
      .padding(horizontal = 12.dp, vertical = 8.dp),
    verticalAlignment = Alignment.CenterVertically,
    horizontalArrangement = Arrangement.SpaceBetween,
  ) {
    Text(text = text, color = color, fontSize = 12.sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f))
    if (!actionLabel.isNullOrBlank() && onAction != null) {
      Spacer(Modifier.width(8.dp))
      Text(
        text = actionLabel,
        color = Color.Black,
        fontSize = 11.sp,
        fontWeight = FontWeight.Bold,
        modifier = Modifier
          .clip(CircleShape)
          .background(color)
          .clickable { onAction() }
          .padding(horizontal = 10.dp, vertical = 4.dp),
      )
    }
  }
}

@Composable
private fun DeckButton(
  icon: ImageVector,
  label: String,
  modifier: Modifier = Modifier,
  accent: Color? = null,
  compactVertical: Boolean = false,
  heightDp: Int = if (compactVertical) 52 else 48,
  onClick: () -> Unit,
) {
  val view = LocalView.current
  val bg = accent?.copy(alpha = 0.36f) ?: Color.White.copy(alpha = 0.08f)
  val borderColor = accent?.copy(alpha = 0.6f) ?: Color.White.copy(alpha = 0.10f)
  val shape = RoundedCornerShape(15.dp)

  val baseModifier = modifier
    .height(heightDp.dp)
    .clip(shape)
    .background(bg)
    .border(1.dp, borderColor, shape)
    .clickable {
      view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
      onClick()
    }
    .padding(horizontal = if (compactVertical) 4.dp else 8.dp)

  if (compactVertical) {
    Column(
      modifier = baseModifier,
      horizontalAlignment = Alignment.CenterHorizontally,
      verticalArrangement = Arrangement.Center,
    ) {
      Icon(icon, contentDescription = label, tint = Color.White, modifier = Modifier.size(16.dp))
      Spacer(Modifier.height(2.dp))
      Text(
        text = label,
        color = Color.White,
        fontSize = 11.sp,
        lineHeight = 13.sp,
        fontWeight = FontWeight.SemiBold,
        maxLines = 1,
        softWrap = false,
      )
    }
  } else {
    Row(
      modifier = baseModifier,
      verticalAlignment = Alignment.CenterVertically,
      horizontalArrangement = Arrangement.Center,
    ) {
      Icon(icon, contentDescription = label, tint = Color.White, modifier = Modifier.size(17.dp))
      Spacer(Modifier.width(5.dp))
      Text(
        text = label,
        color = Color.White,
        fontSize = 12.sp,
        fontWeight = FontWeight.SemiBold,
        maxLines = 1,
        softWrap = false,
      )
    }
  }
}
