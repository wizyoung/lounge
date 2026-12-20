package com.lounge.remote.data

import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import okhttp3.HttpUrl
import java.net.URI
import java.util.UUID

val LoungeJson = Json {
  ignoreUnknownKeys = true
  encodeDefaults = false
  explicitNulls = false
  isLenient = true
}

@Serializable
data class Source(
  val id: String = "",
  val name: String = "",
  val url: String = "",
  val search: String = "",
  val color: String = "#fb7299",
  val description: String = "",
  val icon: String = "",
  val builtin: Boolean? = null,
  val openInChrome: Boolean? = null,
)

@Serializable
data class TabInfo(
  val sourceId: String = "",
  val name: String = "",
  val title: String = "",
  val url: String = "",
  val color: String = "#fb7299",
  val icon: String = "",
  val canGoBack: Boolean = false,
  val audible: Boolean = false,
  val loading: Boolean = false,
)

@Serializable
data class DisplayInfo(
  val id: Long = 0,
  val label: String = "",
  val primary: Boolean = false,
  @SerialName("internal") val internalDisplay: Boolean = false,
  val width: Int = 1920,
  val height: Int = 1080,
)

@Serializable
data class TVState(
  val sources: List<Source> = emptyList(),
  val presets: List<Source> = emptyList(),
  val selected: Int = 0,
  val screen: String = "home",
  val activeSourceId: String = "",
  val openTabs: List<TabInfo> = emptyList(),
  val currentTitle: String = "",
  val currentUrl: String = "",
  val canGoBack: Boolean = false,
  val inVideoFullscreen: Boolean = false,
  val videoCurrentTime: Double? = null,
  val videoDuration: Double? = null,
  val hidden: Boolean = false,
  val headlessMode: Boolean? = null,
  val hideDockIcon: Boolean? = null,
  val screenLocked: Boolean? = null,
  val clamshellClosed: Boolean? = null,
  val fullScreen: Boolean = true,
  val volume: Int = 50,
  val muted: Boolean = false,
  val displays: List<DisplayInfo> = emptyList(),
  val displayId: Long = 0,
  val pointerSmooth: String? = null,
  val keepAwake: Boolean = true,
  val remoteClients: Int = 0,
  val pointerReady: Boolean = true,
  val extendedMouseButtons: Boolean? = null,
  val screenRecordingReady: Boolean? = null,
  val screenSharingReady: Boolean? = null,
  val hostName: String? = null,
  val macUsername: String? = null,
  val revision: Int = 0,
) {
  val isHeadlessMode: Boolean get() = headlessMode == true
  val isHideDockIcon: Boolean get() = hideDockIcon == true

  val activeSource: Source?
    get() =
      sources.firstOrNull { it.id == activeSourceId }
        ?: sources.getOrNull(selected)
        ?: sources.firstOrNull()
}

@Serializable
data class TextTarget(
  val id: String = "",
  val label: String = "",
  val value: String = "",
  val password: Boolean = false,
  val multiline: Boolean = false,
)

@Serializable
data class InteractionInfo(
  val input: TextTarget? = null,
  val pointerReady: Boolean = true,
)

@Serializable
data class MacRunningApp(
  val pid: Int = 0,
  val bundleId: String = "",
  val name: String = "",
  val active: Boolean = false,
  val icon: String? = null,
) {
  val stableKey: String get() = "$pid:$bundleId"
}

@Serializable
data class RemoteCommand(
  val kind: String,
  val value: String = "",
  val dx: Double? = null,
  val dy: Double? = null,
  val seq: Long? = null,
  val target: String? = null,
  val submit: Boolean? = null,
  val source: Source? = null,
  val order: List<String>? = null,
)

@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class WsCommandPayload(
  @EncodeDefault(EncodeDefault.Mode.ALWAYS)
  val type: String = "command",
  val command: RemoteCommand,
)

@Serializable
data class WsEnvelope(
  val type: String = "",
  val state: TVState? = null,
  val interaction: InteractionInfo? = null,
  val error: String? = null,
)

/**
 * Safe URL builder handling IPv4, hostnames, and IPv6 literals without OkHttp IllegalArgumentException crashes.
 */
object EndpointUrlBuilder {
  fun buildHttpUrl(
    host: String,
    port: Int,
    pathSegments: List<String>,
    queryParams: List<Pair<String, String>> = emptyList(),
    secure: Boolean = false,
  ): HttpUrl? {
    val cleanHost = host.trim().removePrefix("[").removeSuffix("]")
    if (cleanHost.isEmpty() || port !in 1..65535) return null
    return runCatching {
      val builder = HttpUrl.Builder()
        .scheme(if (secure) "https" else "http")
        .host(cleanHost)
        .port(port)
      for (seg in pathSegments) {
        if (seg.isNotEmpty()) builder.addPathSegment(seg)
      }
      for ((k, v) in queryParams) {
        builder.addQueryParameter(k, v)
      }
      builder.build()
    }.getOrNull()
  }

  fun buildWsUrl(
    host: String,
    port: Int,
    pathSegments: List<String>,
    queryParams: List<Pair<String, String>> = emptyList(),
    secure: Boolean = false,
  ): String? {
    val http = buildHttpUrl(host, port, pathSegments, queryParams, secure) ?: return null
    val str = http.toString()
    return when {
      str.startsWith("https://") -> "wss://" + str.removePrefix("https://")
      str.startsWith("http://") -> "ws://" + str.removePrefix("http://")
      else -> str
    }
  }

  fun isValidHost(rawHost: String, defaultPort: Int = 47831): Boolean {
    val (h, p) = SavedMacProfile.splitHostPort(rawHost, defaultPort)
    return buildHttpUrl(h, p, emptyList()) != null
  }

  /** OkHttp Authorization header strictly permits printable ASCII (0x21..0x7E). */
  fun isValidToken(rawToken: String): Boolean {
    val t = rawToken.trim()
    if (t.isEmpty()) return false
    return t.all { ch -> ch.code in 0x21..0x7E }
  }
}

@Serializable
data class SavedMacProfile(
  val id: String = UUID.randomUUID().toString(),
  val name: String = "",
  val host: String = "",
  val extraHosts: List<String> = emptyList(),
  val tcpPort: Int = 47831,
  val udpPort: Int = 47832,
  val token: String = "",
  val username: String = "",
  val preferUDP: Boolean = true,
) {
  val allHosts: List<String>
    get() = normalizeHostList(listOf(host) + extraHosts)

  val displayName: String
    get() = name.trim().ifEmpty { allHosts.firstOrNull().orEmpty().ifEmpty { "未命名 Mac" } }

  val subtitle: String
    get() {
      val list = allHosts
      val first = list.firstOrNull() ?: return "未配置主机"
      val base = if (tcpPort == 47831 || first.contains(':')) first else "$first:$tcpPort"
      return if (list.size > 1) "$base · +${list.size - 1} 备用" else base
    }

  companion object {
    fun normalizeHostList(rawHosts: List<String>): List<String> {
      val result = mutableListOf<String>()
      val seen = mutableSetOf<String>()
      for (raw in rawHosts) {
        var cleaned = raw.trim()
        for (prefix in listOf("http://", "https://", "ws://", "wss://")) {
          if (cleaned.startsWith(prefix, ignoreCase = true)) {
            cleaned = cleaned.substring(prefix.length)
            break
          }
        }
        val slashIdx = cleaned.indexOf('/')
        if (slashIdx >= 0) cleaned = cleaned.substring(0, slashIdx)
        val hashIdx = cleaned.indexOf('#')
        if (hashIdx >= 0) cleaned = cleaned.substring(0, hashIdx)
        cleaned = cleaned.trim()
        if (cleaned.isEmpty()) continue
        // Preserve bracketed IPv6 when needed so splitHostPort & UI stay unambiguous
        val (h, p) = splitHostPort(cleaned, -1)
        val canonical = when {
          h.isEmpty() -> continue
          h.contains(':') && p > 0 -> "[$h]:$p"
          h.contains(':') -> "[$h]"
          p > 0 -> "$h:$p"
          else -> h
        }
        if (seen.add(canonical.lowercase())) {
          result.add(canonical)
        }
      }
      return result
    }

    fun splitHostPort(raw: String, defaultPort: Int): Pair<String, Int> {
      val trimmed = raw.trim()
      if (trimmed.isEmpty()) return "" to defaultPort
      if (trimmed.startsWith("[")) {
        val closeIdx = trimmed.indexOf(']')
        if (closeIdx > 1) {
          val h = trimmed.substring(1, closeIdx)
          val rest = trimmed.substring(closeIdx + 1)
          if (rest.startsWith(":")) {
            val p = rest.substring(1).toIntOrNull()
            if (p != null && p in 1..65535) return h to p
          }
          return h to defaultPort
        }
      }
      val firstColon = trimmed.indexOf(':')
      val lastColon = trimmed.lastIndexOf(':')
      if (firstColon > 0 && firstColon == lastColon) {
        val p = trimmed.substring(firstColon + 1).toIntOrNull()
        if (p != null && p in 1..65535) {
          return trimmed.substring(0, firstColon) to p
        }
      }
      // Bare IPv6 (multiple colons, no brackets) -> whole string is host, use defaultPort
      return trimmed to defaultPort
    }

    fun addressKindTag(rawHost: String): String {
      val h = splitHostPort(rawHost, 47831).first.lowercase()
      if (h.endsWith(".sgponte")) return "Surge Ponte"
      if (h.endsWith(".ts.net") || h.startsWith("fd7a:115c:a1e0:")) return "Tailscale"
      val parts = h.split('.')
      if (parts.size == 4) {
        val o1 = parts[0].toIntOrNull()
        val o2 = parts[1].toIntOrNull()
        val o3 = parts[2].toIntOrNull()
        val o4 = parts[3].toIntOrNull()
        if (o1 != null && o2 != null && o3 != null && o4 != null &&
          o1 in 0..255 && o2 in 0..255 && o3 in 0..255 && o4 in 0..255
        ) {
          if (o1 == 100 && (o2 and 0xC0) == 64) return "Tailscale"
          if (o1 == 10 || (o1 == 172 && o2 in 16..31) || (o1 == 192 && o2 == 168)) {
            return "局域网"
          }
        }
      }
      return "直连"
    }
  }
}

data class ParsedPairing(
  val host: String,
  val tcpPort: Int,
  val token: String,
)

object PairingParser {
  fun parse(rawInput: String): ParsedPairing? {
    val trimmed = rawInput.trim()
    if (trimmed.isEmpty()) return null

    val normalized = if (trimmed.contains("://")) trimmed else "http://$trimmed"
    val uri = runCatching { URI(normalized) }.getOrNull() ?: return null
    val rawHost = uri.host?.trim()?.removePrefix("[")?.removeSuffix("]").orEmpty()
    if (rawHost.isEmpty()) return null

    val port = if (uri.port in 1..65535) uri.port else 47831
    if (EndpointUrlBuilder.buildHttpUrl(rawHost, port, emptyList()) == null) return null

    var token = uri.fragment?.trim().orEmpty()
    if (token.startsWith("token=", ignoreCase = true)) {
      token = token.substring("token=".length).trim()
    }
    if (token.isEmpty()) {
      val query = uri.rawQuery.orEmpty()
      for (part in query.split('&')) {
        val eq = part.indexOf('=')
        if (eq > 0 && part.substring(0, eq).equals("token", ignoreCase = true)) {
          token = java.net.URLDecoder.decode(part.substring(eq + 1), "UTF-8").trim()
          break
        }
      }
    }
    if (!EndpointUrlBuilder.isValidToken(token)) return null
    val formattedHost = if (rawHost.contains(':')) "[$rawHost]" else rawHost
    return ParsedPairing(host = formattedHost, tcpPort = port, token = token)
  }
}

enum class ActiveTransport(val badgeText: String, val detailText: String) {
  LAN_UDP("局域网", "局域网直连（UDP 120Hz）"),
  LAN_WS("局域网 WS", "局域网直连（WebSocket）"),
  TAILSCALE("Tailscale", "Tailscale / 远程隧道直连"),
  PONTE("Ponte", "远程网格通道"),
  OFFLINE("未连接", "等待连接"),
}

enum class StreamQuality(
  val key: String,
  val title: String,
  val detail: String,
  val maxWidth: Int,
  val fps: Int,
  val bitrate: Int,
) {
  SMOOTH("smooth", "流畅", "720p · 30fps（省流 / 远程）", 1280, 30, 1_800_000),
  HD("hd", "高清", "1080p · 60fps（局域网推荐）", 1920, 60, 4_500_000),
  ULTRA("ultra", "超清", "2K · 60fps（文字锐利）", 2560, 60, 8_500_000),
  UHD_4K("uhd4k", "4K", "4K 原画 · 60fps", 3840, 60, 18_000_000);

  companion object {
    fun fromKey(raw: String?): StreamQuality =
      entries.firstOrNull { it.key == raw } ?: HD
  }
}

@Serializable
data class StreamDisplayInfo(
  val id: Int = 0,
  val label: String = "",
  val width: Int = 1920,
  val height: Int = 1080,
  val x: Double = 0.0,
  val y: Double = 0.0,
  val isMain: Boolean = false,
  val isBuiltIn: Boolean = false,
  val isVirtual: Boolean? = null,
)

enum class ScreenControlMode(val title: String) {
  DIRECT_TOUCH("直接触控"),
  TRACKPAD("触控板"),
}

data class DiscoveredMac(
  val serviceName: String,
  val host: String,
  val port: Int,
) {
  val id: String get() = "$serviceName@$host:$port"
}
