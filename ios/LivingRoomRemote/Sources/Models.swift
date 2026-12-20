import Foundation
import SwiftUI

struct Source: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var url: String
    var search: String
    var color: String
    var description: String
    var icon: String
    var builtin: Bool?
    var openInChrome: Bool?
}

struct TabInfo: Codable, Identifiable, Equatable {
    var sourceId: String
    var name: String
    var title: String
    var url: String
    var color: String
    var icon: String
    var canGoBack: Bool
    var audible: Bool
    var loading: Bool

    var id: String { sourceId + ":" + name }
}

struct DisplayInfo: Codable, Identifiable, Equatable {
    var id: Int64
    var label: String
    var primary: Bool
    var internalDisplay: Bool
    var width: Int
    var height: Int

    enum CodingKeys: String, CodingKey {
        case id, label, primary, width, height
        case internalDisplay = "internal"
    }
}

struct WallpaperItem: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var subtitle: String
    var url: String
    var builtin: Bool?
}

struct TVState: Codable, Equatable {
    var sources: [Source] = []
    var presets: [Source] = []
    var selected: Int = 0
    var screen: String = "home"
    var activeSourceId: String = ""
    var openTabs: [TabInfo] = []
    var currentTitle: String = ""
    var currentUrl: String = ""
    var canGoBack: Bool = false
    var inVideoFullscreen: Bool = false
    var videoCurrentTime: Double? = nil
    var videoDuration: Double? = nil
    var hidden: Bool = false
    var headlessMode: Bool? = nil
    var hideDockIcon: Bool? = nil
    var screenLocked: Bool? = nil
    var clamshellClosed: Bool? = nil
    var fullScreen: Bool = true
    var volume: Int = 50
    var muted: Bool = false
    var displays: [DisplayInfo] = []
    var displayId: Int64 = 0
    var pointerSmooth: String? = nil
    var keepAwake: Bool = true
    var wallpaperId: String? = nil
    var wallpaperDim: Int? = nil
    var wallpapers: [WallpaperItem]? = nil
    var remoteClients: Int = 0
    var pointerReady: Bool = true
    var extendedMouseButtons: Bool? = nil
    var screenRecordingReady: Bool? = nil
    var screenSharingReady: Bool? = nil
    var hostName: String? = nil
    var macUsername: String? = nil
    var revision: Int = 0

    var isHeadlessMode: Bool { headlessMode == true }
    var isHideDockIcon: Bool { hideDockIcon == true }

    var activeSource: Source? {
        sources.first(where: { $0.id == activeSourceId })
            ?? (selected >= 0 && selected < sources.count ? sources[selected] : sources.first)
    }
}

struct SavedMacProfile: Identifiable, Codable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var host: String
    var extraHosts: [String]? = nil
    var tcpPort: Int = 47831
    var udpPort: Int = 47832
    var token: String
    var username: String = ""
    var preferUDP: Bool = true
    var autoDirectTransport: Bool = true

    /// Cleans URL prefixes/paths and deduplicates a list of hostnames/IPs preserving user order.
    static func normalizeHostList(_ rawHosts: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in rawHosts {
            var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.hasPrefix("http://") {
                cleaned = String(cleaned.dropFirst("http://".count))
            } else if cleaned.hasPrefix("https://") {
                cleaned = String(cleaned.dropFirst("https://".count))
            } else if cleaned.hasPrefix("ws://") {
                cleaned = String(cleaned.dropFirst("ws://".count))
            } else if cleaned.hasPrefix("wss://") {
                cleaned = String(cleaned.dropFirst("wss://".count))
            }
            if let slash = cleaned.firstIndex(of: "/") {
                cleaned = String(cleaned[..<slash])
            }
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let key = cleaned.lowercased()
            if seen.insert(key).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    var allHosts: [String] {
        Self.normalizeHostList([host] + (extraHosts ?? []))
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let cleanHost = allHosts.first ?? ""
        if !cleanHost.isEmpty { return cleanHost }
        return "未命名 Mac"
    }

    var subtitle: String {
        let list = allHosts
        guard let first = list.first else {
            return autoDirectTransport ? "仅隔空直连 / USB" : "未配置主机"
        }
        let base = tcpPort == 47831 ? first : "\(first):\(tcpPort)"
        if list.count > 1 {
            return "\(base) · +\(list.count - 1) 备用"
        }
        return base
    }
}

struct TextTarget: Codable, Equatable, Identifiable {
    var id: String
    var label: String
    var value: String
    var password: Bool
    var multiline: Bool
}

struct InteractionInfo: Codable, Equatable {
    var input: TextTarget?
    var pointerReady: Bool = true
}

struct SiteMeta: Codable {
    var name: String
    var url: String
    var color: String
    var description: String
    var icon: String
}

struct MacRunningApp: Codable, Identifiable, Equatable {
    var pid: Int32
    var bundleId: String
    var name: String
    var active: Bool
    var icon: String?

    var id: String { "\(pid):\(bundleId)" }
}

struct RemoteCommand: Encodable {
    var kind: String
    var value: String = ""
    var dx: Double? = nil
    var dy: Double? = nil
    var seq: UInt32? = nil
    var target: String? = nil
    var submit: Bool? = nil
    var source: Source? = nil
    var order: [String]? = nil
}

struct WSEnvelope: Decodable {
    var type: String
    var state: TVState?
    var interaction: InteractionInfo?
    var error: String?
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 0.98; g = 0.45; b = 0.60
        }
        self.init(red: r, green: g, blue: b)
    }
}
