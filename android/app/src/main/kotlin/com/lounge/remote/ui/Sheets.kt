package com.lounge.remote.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.Apps
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.LaptopMac
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.QrCodeScanner
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.Wifi
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Slider
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import kotlinx.coroutines.delay
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.lounge.remote.data.PairingParser
import com.lounge.remote.data.RemoteCommand
import com.lounge.remote.data.SavedMacProfile
import com.lounge.remote.data.StreamQuality
import com.lounge.remote.ui.theme.LoungeColors
import com.lounge.remote.ui.theme.parseHexColor

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConnectionSheet(
  viewModel: AppViewModel,
  onDismiss: () -> Unit,
) {
  val remote = viewModel.remote
  val profiles by remote.profiles.collectAsState()
  val activeId by remote.activeProfileId.collectAsState()
  val discovered by remote.discovery.discovered.collectAsState()
  val scanning by remote.discovery.scanning.collectAsState()

  val active = remote.activeProfile
  var editingId by remember { mutableStateOf(active?.id) }
  var name by remember { mutableStateOf(active?.name.orEmpty()) }
  var host by remember { mutableStateOf(active?.host.orEmpty()) }
  var extraHostsText by remember { mutableStateOf(active?.extraHosts?.joinToString("\n").orEmpty()) }
  var tcpPort by remember { mutableStateOf((active?.tcpPort ?: 47831).toString()) }
  var udpPort by remember { mutableStateOf((active?.udpPort ?: 47832).toString()) }
  var token by remember { mutableStateOf(active?.token.orEmpty()) }
  var preferUdp by remember { mutableStateOf(active?.preferUDP ?: true) }
  var pairingUrl by remember { mutableStateOf("") }
  var showQrScanner by remember { mutableStateOf(false) }

  val context = LocalContext.current

  DisposableEffect(Unit) {
    remote.discovery.startDiscovery()
    onDispose {
      remote.discovery.stopDiscovery()
    }
  }

  fun applyRawPairing(raw: String) {
    val parsed = PairingParser.parse(raw)
    if (parsed == null) {
      remote.showToast("无法识别配对链接，请确认包含 #token")
      return
    }
    val saved = remote.applyPairing(parsed) ?: return
    editingId = saved.id
    name = saved.name
    host = saved.host
    extraHostsText = saved.extraHosts.joinToString("\n")
    tcpPort = saved.tcpPort.toString()
    udpPort = saved.udpPort.toString()
    token = saved.token
    remote.showToast("配对成功，正在连接 ${parsed.host}")
    onDismiss()
  }

  ModalBottomSheet(
    onDismissRequest = onDismiss,
    sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    containerColor = LoungeColors.CardSurface,
  ) {
    Column(
      modifier = Modifier
        .fillMaxWidth()
        .verticalScroll(rememberScrollState())
        .padding(horizontal = 18.dp, vertical = 8.dp),
      verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
      Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
      ) {
        Text("连接与多台 Mac 管理", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)
        Button(
          onClick = { showQrScanner = true },
          colors = ButtonDefaults.buttonColors(containerColor = LoungeColors.LiveGreen, contentColor = Color.Black),
        ) {
          Icon(Icons.Rounded.QrCodeScanner, contentDescription = null, modifier = Modifier.size(18.dp))
          Spacer(Modifier.size(6.dp))
          Text("扫码配对", fontWeight = FontWeight.Bold)
        }
      }

      // Quick paste pairing URL
      Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
      ) {
        OutlinedTextField(
          value = pairingUrl,
          onValueChange = { pairingUrl = it },
          label = { Text("粘贴配对链接 http://IP:47831/remote#token") },
          singleLine = true,
          modifier = Modifier.weight(1f),
        )
        OutlinedButton(
          onClick = {
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            val clipText = cm?.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(context)?.toString().orEmpty()
            val raw = pairingUrl.ifBlank { clipText }
            applyRawPairing(raw)
          },
        ) {
          Text(if (pairingUrl.isBlank()) "粘贴" else "导入")
        }
      }

      // mDNS LAN Discovery
      Column(
        modifier = Modifier
          .fillMaxWidth()
          .clip(RoundedCornerShape(14.dp))
          .background(Color.White.copy(alpha = 0.05f))
          .padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
      ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
          Icon(Icons.Rounded.Wifi, contentDescription = null, tint = LoungeColors.LiveGreen, modifier = Modifier.size(16.dp))
          Text(
            text = if (scanning) "局域网自动发现（mDNS 扫描中…）" else "局域网设备",
            color = Color.White,
            fontSize = 13.sp,
            fontWeight = FontWeight.SemiBold,
          )
        }
        if (discovered.isEmpty()) {
          Text("未发现同局域网 Lounge 服务（请确认 Mac 端正在运行）", color = LoungeColors.TextSecondary, fontSize = 12.sp)
        } else {
          discovered.forEach { mac ->
            Row(
              modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(10.dp))
                .background(Color.White.copy(alpha = 0.06f))
                .clickable {
                  host = mac.host
                  tcpPort = mac.port.toString()
                  if (name.isBlank()) name = mac.serviceName.removePrefix("Living Room (").removeSuffix(")")
                  remote.showToast("已填入 ${mac.host}:${mac.port}")
                }
                .padding(horizontal = 12.dp, vertical = 9.dp),
              horizontalArrangement = Arrangement.SpaceBetween,
              verticalAlignment = Alignment.CenterVertically,
            ) {
              Column {
                Text(mac.serviceName, color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                Text("${mac.host}:${mac.port}", color = LoungeColors.TextSecondary, fontSize = 11.sp)
              }
              Text("选用", color = LoungeColors.LiveGreen, fontSize = 12.sp, fontWeight = FontWeight.Bold)
            }
          }
        }
      }

      // Saved Mac Profiles
      if (profiles.isNotEmpty()) {
        Row(
          modifier = Modifier.fillMaxWidth(),
          horizontalArrangement = Arrangement.SpaceBetween,
          verticalAlignment = Alignment.CenterVertically,
        ) {
          Text("已保存设备（${profiles.size}）", color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
          OutlinedButton(
            onClick = {
              editingId = null
              name = ""
              host = ""
              extraHostsText = ""
              tcpPort = "47831"
              udpPort = "47832"
              token = ""
              preferUdp = true
            },
          ) {
            Icon(Icons.Rounded.Add, contentDescription = null, modifier = Modifier.size(16.dp))
            Spacer(Modifier.size(4.dp))
            Text("新增 Mac")
          }
        }

        profiles.forEach { prof ->
          val isCurrent = prof.id == activeId
          Row(
            modifier = Modifier
              .fillMaxWidth()
              .clip(RoundedCornerShape(12.dp))
              .background(if (isCurrent) LoungeColors.LiveGreen.copy(alpha = 0.14f) else Color.White.copy(alpha = 0.06f))
              .border(
                1.dp,
                if (isCurrent) LoungeColors.LiveGreen.copy(alpha = 0.5f) else Color.White.copy(alpha = 0.08f),
                RoundedCornerShape(12.dp),
              )
              .clickable {
                editingId = prof.id
                name = prof.name
                host = prof.host
                extraHostsText = prof.extraHosts.joinToString("\n")
                tcpPort = prof.tcpPort.toString()
                udpPort = prof.udpPort.toString()
                token = prof.token
                preferUdp = prof.preferUDP
                remote.switchProfile(prof)
              }
              .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
          ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
              Icon(Icons.Rounded.LaptopMac, contentDescription = null, tint = if (isCurrent) LoungeColors.LiveGreen else Color.White)
              Column {
                Text(prof.displayName, color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
                Text(prof.subtitle, color = LoungeColors.TextSecondary, fontSize = 11.sp)
              }
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
              if (isCurrent) {
                Icon(Icons.Rounded.Check, contentDescription = "当前", tint = LoungeColors.LiveGreen, modifier = Modifier.size(18.dp))
              }
              IconButton(onClick = { remote.deleteProfile(prof.id) }) {
                Icon(Icons.Rounded.Delete, contentDescription = "删除", tint = Color.White.copy(alpha = 0.5f), modifier = Modifier.size(18.dp))
              }
            }
          }
        }
      }

      HorizontalDivider(color = Color.White.copy(alpha = 0.1f))
      Text("手动配置 / 备用地址（支持局域网 + Tailscale 自动切换）", color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)

      OutlinedTextField(
        value = name,
        onValueChange = { name = it },
        label = { Text("设备名称（如 Mac mini / MacBook）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
      )
      OutlinedTextField(
        value = host,
        onValueChange = { host = it },
        label = { Text("主地址（如 192.168.1.50 或 Tailscale IP）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
      )
      OutlinedTextField(
        value = extraHostsText,
        onValueChange = { extraHostsText = it },
        label = { Text("备用地址（每行一个，如 Tailscale IP / 域名，可选）") },
        minLines = 2,
        maxLines = 4,
        modifier = Modifier.fillMaxWidth(),
      )
      Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
        OutlinedTextField(
          value = tcpPort,
          onValueChange = { tcpPort = it.filter(Char::isDigit) },
          label = { Text("TCP 端口") },
          singleLine = true,
          modifier = Modifier.weight(1f),
        )
        OutlinedTextField(
          value = udpPort,
          onValueChange = { udpPort = it.filter(Char::isDigit) },
          label = { Text("UDP 端口") },
          singleLine = true,
          modifier = Modifier.weight(1f),
        )
      }
      OutlinedTextField(
        value = token,
        onValueChange = { token = it },
        label = { Text("配对 Token") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
      )
      Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
      ) {
        Column {
          Text("启用 120Hz UDP 指针快车道", color = Color.White, fontSize = 14.sp)
          Text("UDP 不通时自动回落 WebSocket", color = LoungeColors.TextSecondary, fontSize = 11.sp)
        }
        Switch(checked = preferUdp, onCheckedChange = { preferUdp = it })
      }

      Button(
        onClick = {
          if (host.isBlank() || token.isBlank()) {
            remote.showToast("请填写主地址和配对 Token")
            return@Button
          }
          val extras = extraHostsText.lines().map { it.trim() }.filter { it.isNotEmpty() }
          val saved = remote.upsertProfile(
            id = editingId,
            name = name,
            host = host,
            extraHosts = extras,
            tcpPort = tcpPort.toIntOrNull() ?: 47831,
            udpPort = udpPort.toIntOrNull() ?: 47832,
            token = token,
            preferUDP = preferUdp,
            activate = true,
          )
          if (saved != null) {
            onDismiss()
          }
        },
        modifier = Modifier
          .fillMaxWidth()
          .height(48.dp),
        colors = ButtonDefaults.buttonColors(containerColor = LoungeColors.LiveGreen, contentColor = Color.Black),
      ) {
        Text("保存并连接", fontSize = 15.sp, fontWeight = FontWeight.Bold)
      }

      Spacer(Modifier.height(20.dp))
    }
  }

  if (showQrScanner) {
    QrScannerDialog(
      onScanned = { raw ->
        showQrScanner = false
        applyRawPairing(raw)
      },
      onDismiss = { showQrScanner = false },
    )
  }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChannelsSheet(
  viewModel: AppViewModel,
  onDismiss: () -> Unit,
) {
  val remote = viewModel.remote
  val tvState by remote.state.collectAsState()
  var searchQuery by remember { mutableStateOf("") }

  ModalBottomSheet(
    onDismissRequest = onDismiss,
    sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    containerColor = LoungeColors.CardSurface,
  ) {
    Column(
      modifier = Modifier
        .fillMaxWidth()
        .verticalScroll(rememberScrollState())
        .padding(horizontal = 18.dp, vertical = 8.dp),
      verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
      Text("频道与快捷搜索", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)

      Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
      ) {
        OutlinedTextField(
          value = searchQuery,
          onValueChange = { searchQuery = it },
          label = { Text("在当前平台搜索影片/内容…") },
          singleLine = true,
          modifier = Modifier.weight(1f),
        )
        Button(
          onClick = {
            if (searchQuery.isNotBlank()) {
              remote.sendCommand(RemoteCommand(kind = "search", value = searchQuery.trim()))
              onDismiss()
            }
          },
        ) {
          Icon(Icons.Rounded.Search, contentDescription = "搜索")
        }
      }

      if (tvState.openTabs.isNotEmpty()) {
        Text("正在运行 / 后台标签", color = LoungeColors.TextSecondary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        tvState.openTabs.forEach { tab ->
          val isCurrentTab = tvState.activeSourceId == tab.sourceId &&
            (tvState.screen == "site" || tvState.screen == "external")
          val tabColor = parseHexColor(tab.color)
          Row(
            modifier = Modifier
              .fillMaxWidth()
              .clip(RoundedCornerShape(14.dp))
              .background(if (isCurrentTab) tabColor.copy(alpha = 0.18f) else Color.White.copy(alpha = 0.06f))
              .border(1.dp, if (isCurrentTab) tabColor.copy(alpha = 0.55f) else Color.White.copy(alpha = 0.10f), RoundedCornerShape(14.dp))
              .clickable {
                remote.sendCommand(RemoteCommand(kind = "open", value = tab.sourceId))
                onDismiss()
              }
              .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
          ) {
            SiteLogoBadge(
              icon = tab.icon,
              sourceId = tab.sourceId,
              name = tab.name,
              colorHex = tab.color,
              size = 36.dp,
            )
            Column(modifier = Modifier.weight(1f)) {
              Text(tab.name, color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
              Text(
                text = tab.title.ifBlank { tab.url },
                color = LoungeColors.TextSecondary,
                fontSize = 11.sp,
                maxLines = 1,
              )
            }
            Text(
              text = "关闭",
              color = Color(0xFFFF8C9B),
              fontSize = 12.sp,
              fontWeight = FontWeight.SemiBold,
              modifier = Modifier
                .clip(RoundedCornerShape(10.dp))
                .background(Color(0x2EFF3B5C))
                .border(1.dp, Color(0x59FF3B5C), RoundedCornerShape(10.dp))
                .clickable { remote.sendCommand(RemoteCommand(kind = "close-tab", value = tab.sourceId)) }
                .padding(horizontal = 12.dp, vertical = 6.dp),
            )
          }
        }
        HorizontalDivider(color = Color.White.copy(alpha = 0.08f))
      }

      Text("全部视频入口", color = LoungeColors.TextSecondary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
      tvState.sources.forEach { src ->
        val active = src.id == tvState.activeSourceId && !tvState.hidden
        val color = parseHexColor(src.color)
        Row(
          modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .background(if (active) color.copy(alpha = 0.22f) else Color.White.copy(alpha = 0.06f))
            .border(1.dp, if (active) color.copy(alpha = 0.6f) else Color.White.copy(alpha = 0.08f), RoundedCornerShape(14.dp))
            .clickable {
              remote.sendCommand(RemoteCommand(kind = "open", value = src.id))
              onDismiss()
            }
            .padding(horizontal = 12.dp, vertical = 10.dp),
          verticalAlignment = Alignment.CenterVertically,
          horizontalArrangement = Arrangement.SpaceBetween,
        ) {
          Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            modifier = Modifier.weight(1f),
          ) {
            SiteLogoBadge(source = src, size = 36.dp)
            Column(modifier = Modifier.weight(1f)) {
              Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(src.name, color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
                if (src.openInChrome == true) {
                  Text(
                    text = "Chrome",
                    color = Color.White.copy(alpha = 0.78f),
                    fontSize = 10.sp,
                    modifier = Modifier
                      .clip(CircleShape)
                      .background(Color.White.copy(alpha = 0.12f))
                      .padding(horizontal = 6.dp, vertical = 1.dp),
                  )
                }
              }
              if (src.description.isNotBlank()) {
                Text(src.description, color = LoungeColors.TextSecondary, fontSize = 11.sp, maxLines = 1)
              }
            }
          }
          if (active) {
            Text("当前", color = LoungeColors.LiveGreen, fontSize = 12.sp, fontWeight = FontWeight.Bold)
          }
        }
      }
      Spacer(Modifier.height(20.dp))
    }
  }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun KeyboardSheet(
  viewModel: AppViewModel,
  inputGate: (() -> Boolean)? = null,
  onDismiss: () -> Unit,
) {
  val remote = viewModel.remote
  var text by remember { mutableStateOf("") }
  val focusRequester = remember { FocusRequester() }
  val keyboardController = LocalSoftwareKeyboardController.current

  LaunchedEffect(Unit) {
    delay(60)
    runCatching { focusRequester.requestFocus() }
    keyboardController?.show()
  }

  ModalBottomSheet(
    onDismissRequest = onDismiss,
    sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    containerColor = LoungeColors.CardSurface,
  ) {
    Column(
      modifier = Modifier
        .fillMaxWidth()
        .padding(horizontal = 18.dp, vertical = 8.dp),
      verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
      Text("Mac 远程键盘输入", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)

      OutlinedTextField(
        value = text,
        onValueChange = { text = it },
        label = { Text("输入中英文 / 链接后发送到 Mac 当前光标位置") },
        minLines = 2,
        maxLines = 4,
        modifier = Modifier
          .fillMaxWidth()
          .focusRequester(focusRequester),
      )

      Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
        Button(
          onClick = {
            if (inputGate != null && !inputGate()) {
              onDismiss()
              return@Button
            }
            if (text.isNotEmpty()) {
              remote.sendTypeText(text, submit = false, shouldSend = inputGate)
              text = ""
            }
          },
          modifier = Modifier.weight(1f),
        ) {
          Text("发送文字")
        }
        Button(
          onClick = {
            if (inputGate != null && !inputGate()) {
              onDismiss()
              return@Button
            }
            if (text.isNotEmpty()) {
              remote.sendTypeText(text, submit = true, shouldSend = inputGate)
              text = ""
            } else {
              remote.sendKey("return", shouldSend = inputGate)
            }
          },
          colors = ButtonDefaults.buttonColors(containerColor = LoungeColors.LiveGreen, contentColor = Color.Black),
          modifier = Modifier.weight(1f),
        ) {
          Text("发送并回车", fontWeight = FontWeight.Bold)
        }
      }

      Row(
        modifier = Modifier
          .fillMaxWidth()
          .horizontalScroll(rememberScrollState()),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
      ) {
        listOf(
          "退格" to "backspace",
          "回车" to "return",
          "Esc" to "escape",
          "Tab" to "tab",
          "聚焦 ⌘Space" to "cmd+space",
          "复制 ⌘C" to "cmd+c",
          "粘贴 ⌘V" to "cmd+v",
          "全选 ⌘A" to "cmd+a",
          "撤回 ⌘Z" to "cmd+z",
          "关标签 ⌘W" to "cmd+w",
        ).forEach { (label, combo) ->
          OutlinedButton(
            onClick = {
              if (inputGate != null && !inputGate()) {
                onDismiss()
                return@OutlinedButton
              }
              remote.sendKey(combo, shouldSend = inputGate)
            },
          ) {
            Text(label, fontSize = 12.sp)
          }
        }
      }
      Spacer(Modifier.height(20.dp))
    }
  }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MoreSettingsSheet(
  viewModel: AppViewModel,
  onOpenConnection: () -> Unit,
  onDismiss: () -> Unit,
) {
  val remote = viewModel.remote
  val tvState by remote.state.collectAsState()
  val sensitivity by remote.trackpadSensitivity.collectAsState()
  val localCursor by viewModel.localCursorEnabled.collectAsState()
  val mouseDockMode by viewModel.mouseDockMode.collectAsState()
  val virtualDefault by viewModel.virtualDisplayDefault.collectAsState()
  val preferredQuality by viewModel.preferredQuality.collectAsState()
  val runningApps by remote.runningApps.collectAsState()
  val pointerSmooth = tvState.pointerSmooth ?: "auto"

  DisposableEffect(Unit) {
    remote.fetchRunningApps()
    onDispose { }
  }

  ModalBottomSheet(
    onDismissRequest = onDismiss,
    sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    containerColor = LoungeColors.CardSurface,
  ) {
    Column(
      modifier = Modifier
        .fillMaxWidth()
        .verticalScroll(rememberScrollState())
        .padding(horizontal = 18.dp, vertical = 8.dp),
      verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
      Text("更多控制与设置", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)

      // Clipboard sync row
      Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
        OutlinedButton(onClick = { remote.pullMacClipboardToPhone() }, modifier = Modifier.weight(1f)) {
          Icon(Icons.Rounded.ContentCopy, contentDescription = null, modifier = Modifier.size(15.dp))
          Spacer(Modifier.size(4.dp))
          Text("拉取剪贴板", fontSize = 11.sp)
        }
        OutlinedButton(onClick = { remote.pushPhoneClipboardToMac(andPaste = false) }, modifier = Modifier.weight(1f)) {
          Text("发到 Mac", fontSize = 11.sp)
        }
        OutlinedButton(onClick = { remote.pushPhoneClipboardToMac(andPaste = true) }, modifier = Modifier.weight(1f)) {
          Text("发送并⌘V", fontSize = 11.sp)
        }
      }

      // Running Mac Apps quick strip (with real Mac app icons!)
      if (runningApps.isNotEmpty()) {
        Text("正在运行的 Mac 应用", color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
        Row(
          modifier = Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState()),
          horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
          runningApps.take(12).forEach { app ->
            Row(
              modifier = Modifier
                .clip(CircleShape)
                .background(if (app.active) LoungeColors.LiveGreen.copy(alpha = 0.22f) else Color.White.copy(alpha = 0.08f))
                .clickable { remote.activateRunningApp(app) }
                .padding(horizontal = 10.dp, vertical = 6.dp),
              verticalAlignment = Alignment.CenterVertically,
              horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
              MacAppIconView(app = app, size = 18.dp)
              Text(app.name, color = Color.White, fontSize = 12.sp)
            }
          }
        }
      }

      HorizontalDivider(color = Color.White.copy(alpha = 0.1f))

      // Trackpad Sensitivity
      Column {
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
          Text("触控板灵敏度", color = Color.White, fontSize = 14.sp)
          Text(String.format("%.2f×", sensitivity), color = LoungeColors.LiveGreen, fontSize = 13.sp, fontWeight = FontWeight.Bold)
        }
        Slider(
          value = sensitivity,
          onValueChange = { remote.setTrackpadSensitivity(it) },
          valueRange = 0.6f..3.0f,
        )
      }

      // Local cursor toggle
      Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
        Column(modifier = Modifier.weight(1f)) {
          Text("零延迟本地光标", color = Color.White, fontSize = 14.sp)
          Text("隐藏视频流光标，本地实时绘制跟随并同步形状", color = LoungeColors.TextSecondary, fontSize = 11.sp)
        }
        Switch(checked = localCursor, onCheckedChange = { viewModel.setLocalCursorEnabled(it) })
      }

      // Virtual display default toggle
      Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
        Column(modifier = Modifier.weight(1f)) {
          Text("默认开启 Mac 虚拟自适应屏", color = Color.White, fontSize = 14.sp)
          Text("折叠屏展开/合上自动匹配最佳 HiDPI 分辨率", color = LoungeColors.TextSecondary, fontSize = 11.sp)
        }
        Switch(checked = virtualDefault, onCheckedChange = { viewModel.setVirtualDisplayDefault(it) })
      }

      // Mouse Dock mode
      Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text("单手悬浮鼠键条", color = Color.White, fontSize = 14.sp)
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
          listOf("trackpad" to "仅触控板", "always" to "始终显示", "off" to "关闭").forEach { (key, label) ->
            val sel = mouseDockMode == key
            Box(
              modifier = Modifier
                .weight(1f)
                .clip(RoundedCornerShape(10.dp))
                .background(if (sel) LoungeColors.LiveGreen else Color.White.copy(alpha = 0.08f))
                .clickable { viewModel.setMouseDockMode(key) }
                .padding(vertical = 8.dp),
              contentAlignment = Alignment.Center,
            ) {
              Text(label, color = if (sel) Color.Black else Color.White, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
            }
          }
        }
      }

      // Pointer smooth mode (auto / off / on)
      Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text("指针平滑算法", color = Color.White, fontSize = 14.sp)
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
          listOf("auto" to "自动", "off" to "直通 1:1", "on" to "平滑抗抖").forEach { (key, label) ->
            val sel = pointerSmooth == key
            Box(
              modifier = Modifier
                .weight(1f)
                .clip(RoundedCornerShape(10.dp))
                .background(if (sel) LoungeColors.LiveGreen else Color.White.copy(alpha = 0.08f))
                .clickable { remote.setPointerSmoothMode(key) }
                .padding(vertical = 8.dp),
              contentAlignment = Alignment.Center,
            ) {
              Text(label, color = if (sel) Color.Black else Color.White, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
            }
          }
        }
      }

      // Default Stream Quality
      Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text("默认串流画质", color = Color.White, fontSize = 14.sp)
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
          StreamQuality.entries.forEach { q ->
            val sel = preferredQuality == q
            Box(
              modifier = Modifier
                .weight(1f)
                .clip(RoundedCornerShape(10.dp))
                .background(if (sel) LoungeColors.AccentRose else Color.White.copy(alpha = 0.08f))
                .clickable { viewModel.setPreferredQuality(q) }
                .padding(vertical = 8.dp),
              contentAlignment = Alignment.Center,
            ) {
              Text(q.title, color = Color.White, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
            }
          }
        }
      }

      HorizontalDivider(color = Color.White.copy(alpha = 0.1f))

      Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
        OutlinedButton(
          onClick = {
            onDismiss()
            onOpenConnection()
          },
          modifier = Modifier.weight(1f),
        ) {
          Text("设备与配对管理")
        }
        OutlinedButton(
          onClick = {
            remote.sendCommand(RemoteCommand(kind = "lock-screen"))
            onDismiss()
          },
          modifier = Modifier.weight(1f),
        ) {
          Icon(Icons.Rounded.Lock, contentDescription = null, modifier = Modifier.size(16.dp))
          Spacer(Modifier.size(4.dp))
          Text("锁定 Mac")
        }
      }

      Spacer(Modifier.height(22.dp))
    }
  }
}
