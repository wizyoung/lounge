import SwiftUI
import UIKit

/// Curated vibrant theme palette matching the Mac TV home screen cards.
enum SiteThemePalette {
    static let swatches: [(hex: String, name: String)] = [
        ("#fb7299", "樱花粉"),
        ("#ff3352", "珊瑚红"),
        ("#fe2c55", "抖音红"),
        ("#f59e0b", "琥珀金"),
        ("#ff6d1f", "活力橙"),
        ("#16e073", "翡翠绿"),
        ("#19c2f0", "晴空蓝"),
        ("#1d4ed8", "宝石蓝"),
        ("#9146ff", "电光紫"),
        ("#a855f7", "星云紫"),
    ]
}

/// Crisp native SwiftUI vector brand badge mirroring `src/shared/icons.tsx` 1:1.
/// Supports all 15 built-in/preset streaming brands, base64/HTTP favicons, and stylish monograms.
struct SiteLogoBadge: View {
    let icon: String
    let sourceId: String
    let name: String
    let url: String
    let colorHex: String
    var size: CGFloat = 36

    init(icon: String, sourceId: String, name: String, url: String, colorHex: String, size: CGFloat = 36) {
        self.icon = icon
        self.sourceId = sourceId
        self.name = name
        self.url = url
        self.colorHex = colorHex
        self.size = size
    }

    init(source: Source, size: CGFloat = 36) {
        self.init(
            icon: source.icon,
            sourceId: source.id,
            name: source.name,
            url: source.url,
            colorHex: source.color,
            size: size
        )
    }

    init(tab: TabInfo, size: CGFloat = 36) {
        self.init(
            icon: tab.icon,
            sourceId: tab.sourceId,
            name: tab.name,
            url: tab.url,
            colorHex: tab.color,
            size: size
        )
    }

    private var cornerRadius: CGFloat {
        size * 0.27
    }

    private var brandKey: String {
        Self.resolveBrandKey(icon: icon, sourceId: sourceId, url: url)
    }

    static func resolveBrandKey(icon: String, sourceId: String, url: String) -> String {
        let trimmedIcon = icon.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedIcon.hasPrefix("data:image/") || trimmedIcon.hasPrefix("http://") || trimmedIcon.hasPrefix("https://") {
            return trimmedIcon
        }
        let known: Set<String> = [
            "bilibili", "youtube", "tencent", "iqiyi", "douyin",
            "netflix", "disney", "youku", "mango", "douyu",
            "huya", "twitch", "cctv", "7movies", "ddys",
        ]
        if known.contains(trimmedIcon.lowercased()) { return trimmedIcon.lowercased() }
        if known.contains(sourceId.lowercased()) { return sourceId.lowercased() }

        let u = url.lowercased()
        if u.contains("bilibili.com") { return "bilibili" }
        if u.contains("youtube.com") || u.contains("youtu.be") { return "youtube" }
        if u.contains("v.qq.com") { return "tencent" }
        if u.contains("iqiyi.com") { return "iqiyi" }
        if u.contains("douyin.com") { return "douyin" }
        if u.contains("netflix.com") { return "netflix" }
        if u.contains("disneyplus.com") { return "disney" }
        if u.contains("youku.com") { return "youku" }
        if u.contains("mgtv.com") { return "mango" }
        if u.contains("douyu.com") { return "douyu" }
        if u.contains("huya.com") { return "huya" }
        if u.contains("twitch.tv") { return "twitch" }
        if u.contains("cctv.com") { return "cctv" }
        if u.contains("7movies.") { return "7movies" }
        if u.contains("ddys.") { return "ddys" }
        return trimmedIcon.lowercased()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        brandContent
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.22), .white.opacity(0.06)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: size >= 28 ? 0.8 : 0.6
                )
            )
    }

    @ViewBuilder
    private var brandContent: some View {
        if brandKey.hasPrefix("data:image/"), let img = Self.decodeDataURI(brandKey) {
            ZStack {
                Color(hex: "#161822")
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.14)
            }
        } else if brandKey.hasPrefix("http://") || brandKey.hasPrefix("https://"), let imgURL = URL(string: brandKey) {
            ZStack {
                Color(hex: "#161822")
                AsyncImage(url: imgURL) { phase in
                    if case .success(let image) = phase {
                        image
                            .resizable()
                            .scaledToFit()
                            .padding(size * 0.14)
                    } else {
                        monogramTile
                    }
                }
            }
        } else {
            switch brandKey {
            case "douyu":
                douyuMark
            case "bilibili", "youtube", "tencent", "iqiyi", "douyin",
                 "7movies", "ddys", "twitch", "cctv", "netflix",
                 "disney", "youku", "mango", "huya":
                officialBrandImage(assetName: "Logo_\(brandKey)")
            case "movie":
                genericIconTile(systemName: "play.tv.fill")
            case "live":
                genericIconTile(systemName: "dot.radiowaves.left.and.right")
            default:
                monogramTile
            }
        }
    }

    // MARK: - Official Brand Marks (100% Authentic Assets)

    private func officialBrandImage(assetName: String) -> some View {
        Image(assetName)
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .frame(width: size, height: size)
            .clipped()
    }

    private var douyuMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#ff9b1f"), Color(hex: "#ff4e00")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image("DouyuLogo")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .padding(size * 0.11)
        }
    }

    private func genericIconTile(systemName: String) -> some View {
        let base = Color(hex: colorHex)
        return ZStack {
            LinearGradient(
                colors: [base, base.opacity(0.72)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: systemName)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(.white)
        }
    }

    private var monogramTile: some View {
        let base = Color(hex: colorHex)
        let firstChar = name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "W"
        return ZStack {
            LinearGradient(
                colors: [base, base.opacity(0.68)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Text(firstChar)
                .font(.system(size: size * 0.48, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
    }

    private static func decodeDataURI(_ uri: String) -> UIImage? {
        guard let comma = uri.firstIndex(of: ",") else { return nil }
        let b64 = String(uri[uri.index(after: comma)...])
        guard let data = Data(base64Encoded: b64) else { return nil }
        return UIImage(data: data)
    }
}
