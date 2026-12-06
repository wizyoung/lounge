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
            case "bilibili":
                bilibiliMark
            case "youtube":
                youtubeMark
            case "tencent":
                tencentMark
            case "iqiyi":
                iqiyiMark
            case "douyin":
                douyinMark
            case "7movies":
                sevenMoviesMark
            case "ddys":
                ddysMark
            case "twitch":
                twitchMark
            case "cctv":
                cctvMark
            case "netflix":
                netflixMark
            case "disney":
                disneyMark
            case "youku":
                youkuMark
            case "mango":
                mangoMark
            case "douyu":
                douyuMark
            case "huya":
                huyaMark
            case "movie":
                genericIconTile(systemName: "play.tv.fill")
            case "live":
                genericIconTile(systemName: "dot.radiowaves.left.and.right")
            default:
                monogramTile
            }
        }
    }

    // MARK: - Brand Vector Marks

    private var bilibiliMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#2d1421"), Color(hex: "#1a0c14")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0
                let pink = Color(hex: "#fb7299")

                var ant = Path()
                ant.move(to: CGPoint(x: 15 * s, y: 10.5 * s))
                ant.addLine(to: CGPoint(x: 20.5 * s, y: 16 * s))
                ant.move(to: CGPoint(x: 33 * s, y: 10.5 * s))
                ant.addLine(to: CGPoint(x: 27.5 * s, y: 16 * s))
                ctx.stroke(ant, with: .color(pink), style: StrokeStyle(lineWidth: 3.3 * s, lineCap: .round))

                let bodyRect = CGRect(x: 7 * s, y: 16 * s, width: 34 * s, height: 22.5 * s)
                let bodyPath = Path(roundedRect: bodyRect, cornerRadius: 7.0 * s)
                ctx.stroke(bodyPath, with: .color(pink), style: StrokeStyle(lineWidth: 3.3 * s))

                var eyes = Path()
                eyes.move(to: CGPoint(x: 16.5 * s, y: 24.5 * s))
                eyes.addLine(to: CGPoint(x: 16.5 * s, y: 29 * s))
                eyes.move(to: CGPoint(x: 31.5 * s, y: 24.5 * s))
                eyes.addLine(to: CGPoint(x: 31.5 * s, y: 29 * s))
                ctx.stroke(eyes, with: .color(.white), style: StrokeStyle(lineWidth: 3.3 * s, lineCap: .round))
            }
        }
    }

    private var youtubeMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#ff2d49"), Color(hex: "#d91632")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0
                var tri = Path()
                tri.move(to: CGPoint(x: 19 * s, y: 15.5 * s))
                tri.addLine(to: CGPoint(x: 34 * s, y: 24 * s))
                tri.addLine(to: CGPoint(x: 19 * s, y: 32.5 * s))
                tri.closeSubpath()
                ctx.fill(tri, with: .color(.white))
            }
        }
    }

    private var tencentMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#10273b"), Color(hex: "#091826")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0

                var outer = Path()
                outer.move(to: CGPoint(x: 12 * s, y: 10.5 * s))
                outer.addLine(to: CGPoint(x: 38.5 * s, y: 24 * s))
                outer.addLine(to: CGPoint(x: 12 * s, y: 37.5 * s))
                outer.closeSubpath()
                ctx.fill(outer, with: .color(Color(hex: "#19c2f0")))
                ctx.stroke(outer, with: .color(Color(hex: "#19c2f0")), style: StrokeStyle(lineWidth: 4.0 * s, lineJoin: .round))

                var mid = Path()
                mid.move(to: CGPoint(x: 14.5 * s, y: 14.5 * s))
                mid.addLine(to: CGPoint(x: 34 * s, y: 24 * s))
                mid.addLine(to: CGPoint(x: 14.5 * s, y: 33.5 * s))
                mid.closeSubpath()
                ctx.fill(mid, with: .color(Color(hex: "#ffbe3b")))

                var inner = Path()
                inner.move(to: CGPoint(x: 16.5 * s, y: 19 * s))
                inner.addLine(to: CGPoint(x: 27.5 * s, y: 24 * s))
                inner.addLine(to: CGPoint(x: 16.5 * s, y: 29.2 * s))
                inner.closeSubpath()
                ctx.fill(inner, with: .color(Color(hex: "#67e856")))
            }
        }
    }

    private var iqiyiMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#19e577"), Color(hex: "#0bb558")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Text(size >= 26 ? "iQIYI" : "iQ")
                .font(.system(size: size >= 26 ? size * 0.29 : size * 0.44, weight: .black, design: .rounded))
                .tracking(-0.4)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.22), radius: 1, y: 1)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
    }

    private var douyinMark: some View {
        ZStack {
            Color(hex: "#12131a")
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0
                func notePath(dx: CGFloat, dy: CGFloat) -> Path {
                    var p = Path()
                    // Stem + top wave
                    p.move(to: CGPoint(x: (27.5 + dx) * s, y: (12 + dy) * s))
                    p.addLine(to: CGPoint(x: (27.5 + dx) * s, y: (28.5 + dy) * s))
                    p.addCurve(
                        to: CGPoint(x: (16.5 + dx) * s, y: (28.5 + dy) * s),
                        control1: CGPoint(x: (27.5 + dx) * s, y: (35.5 + dy) * s),
                        control2: CGPoint(x: (16.5 + dx) * s, y: (35.5 + dy) * s)
                    )
                    p.addCurve(
                        to: CGPoint(x: (22.5 + dx) * s, y: (22.5 + dy) * s),
                        control1: CGPoint(x: (16.5 + dx) * s, y: (23.8 + dy) * s),
                        control2: CGPoint(x: (19.5 + dx) * s, y: (22.5 + dy) * s)
                    )
                    var hook = Path()
                    hook.move(to: CGPoint(x: (27.5 + dx) * s, y: (12.5 + dy) * s))
                    hook.addCurve(
                        to: CGPoint(x: (34.5 + dx) * s, y: (18.5 + dy) * s),
                        control1: CGPoint(x: (28.3 + dx) * s, y: (16.2 + dy) * s),
                        control2: CGPoint(x: (31.0 + dx) * s, y: (18.2 + dy) * s)
                    )
                    p.addPath(hook)
                    return p
                }
                let style = StrokeStyle(lineWidth: 4.3 * s, lineCap: .round, lineJoin: .round)
                ctx.stroke(notePath(dx: -1.3, dy: -1.1), with: .color(Color(hex: "#25f4ee")), style: style)
                ctx.stroke(notePath(dx: 1.3, dy: 1.1), with: .color(Color(hex: "#fe2c55")), style: style)
                ctx.stroke(notePath(dx: 0, dy: 0), with: .color(.white), style: style)
            }
        }
    }

    private var sevenMoviesMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#c084fc"), Color(hex: "#7c3aed")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0
                var seven = Path()
                seven.move(to: CGPoint(x: 13.5 * s, y: 14 * s))
                seven.addLine(to: CGPoint(x: 33 * s, y: 14 * s))
                seven.addLine(to: CGPoint(x: 21.5 * s, y: 34.5 * s))
                ctx.stroke(seven, with: .color(.white), style: StrokeStyle(lineWidth: 5.0 * s, lineCap: .round, lineJoin: .round))

                let dot = Path(ellipseIn: CGRect(x: 29.5 * s, y: 28.5 * s, width: 7.2 * s, height: 7.2 * s))
                ctx.fill(dot, with: .color(Color(hex: "#fde047")))
            }
        }
    }

    private var ddysMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#fbbf24"), Color(hex: "#d97706")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Text("DD")
                .font(.system(size: size * 0.44, weight: .black, design: .rounded))
                .tracking(-0.8)
                .foregroundStyle(Color(hex: "#14110b"))
        }
    }

    private var twitchMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#9b55ff"), Color(hex: "#772ce8")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0
                var bubble = Path()
                bubble.move(to: CGPoint(x: 13 * s, y: 11 * s))
                bubble.addLine(to: CGPoint(x: 37 * s, y: 11 * s))
                bubble.addLine(to: CGPoint(x: 37 * s, y: 26 * s))
                bubble.addLine(to: CGPoint(x: 30.5 * s, y: 32.5 * s))
                bubble.addLine(to: CGPoint(x: 23.5 * s, y: 32.5 * s))
                bubble.addLine(to: CGPoint(x: 18 * s, y: 37.5 * s))
                bubble.addLine(to: CGPoint(x: 18 * s, y: 32.5 * s))
                bubble.addLine(to: CGPoint(x: 13 * s, y: 32.5 * s))
                bubble.closeSubpath()
                ctx.fill(bubble, with: .color(.white))

                let purple = Color(hex: "#772ce8")
                ctx.fill(Path(roundedRect: CGRect(x: 20.5 * s, y: 16.5 * s, width: 3.4 * s, height: 9.2 * s), cornerRadius: 1 * s), with: .color(purple))
                ctx.fill(Path(roundedRect: CGRect(x: 28.5 * s, y: 16.5 * s, width: 3.4 * s, height: 9.2 * s), cornerRadius: 1 * s), with: .color(purple))
            }
        }
    }

    private var cctvMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#ef4444"), Color(hex: "#b91c1c")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Text(size >= 24 ? "CCTV" : "TV")
                .font(.system(size: size >= 24 ? size * 0.27 : size * 0.42, weight: .black))
                .italic()
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    private var netflixMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#19191f"), Color(hex: "#0d0d11")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Text("N")
                .font(.system(size: size * 0.64, weight: .black))
                .foregroundStyle(Color(hex: "#e50914"))
                .shadow(color: Color(hex: "#e50914").opacity(0.4), radius: 3)
        }
    }

    private var disneyMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#1e3a8a"), Color(hex: "#0284c7")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0
                var arc = Path()
                arc.move(to: CGPoint(x: 9 * s, y: 19 * s))
                arc.addQuadCurve(to: CGPoint(x: 38 * s, y: 16 * s), control: CGPoint(x: 23 * s, y: 5 * s))
                ctx.stroke(arc, with: .color(Color(hex: "#bae6fd")), style: StrokeStyle(lineWidth: 2.6 * s, lineCap: .round))
            }
            Text("D+")
                .font(.system(size: size * 0.44, weight: .bold, design: .serif))
                .italic()
                .foregroundStyle(.white)
                .offset(y: size * 0.08)
        }
    }

    private var youkuMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#111b33"), Color(hex: "#0a1021")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0
                var top = Path()
                top.move(to: CGPoint(x: 14 * s, y: 13.5 * s))
                top.addLine(to: CGPoint(x: 35 * s, y: 24 * s))
                ctx.stroke(top, with: .color(Color(hex: "#38bdf8")), style: StrokeStyle(lineWidth: 8.2 * s, lineCap: .round))

                var bot = Path()
                bot.move(to: CGPoint(x: 14 * s, y: 34.5 * s))
                bot.addLine(to: CGPoint(x: 35 * s, y: 24 * s))
                ctx.stroke(bot, with: .color(Color(hex: "#ff3b6b")), style: StrokeStyle(lineWidth: 8.2 * s, lineCap: .round))

                ctx.fill(Path(ellipseIn: CGRect(x: 9.8 * s, y: 19.8 * s, width: 8.4 * s, height: 8.4 * s)), with: .color(Color(hex: "#22d3ee")))
            }
        }
    }

    private var mangoMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#2a160c"), Color(hex: "#190d07")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0
                let body = Path(ellipseIn: CGRect(x: 10.5 * s, y: 12 * s, width: 27 * s, height: 27 * s))
                ctx.fill(body, with: .linearGradient(
                    Gradient(colors: [Color(hex: "#ffb703"), Color(hex: "#ff5500")]),
                    startPoint: CGPoint(x: 12 * s, y: 12 * s),
                    endPoint: CGPoint(x: 36 * s, y: 38 * s)
                ))
                let leaf = Path(ellipseIn: CGRect(x: 24 * s, y: 6.5 * s, width: 11 * s, height: 5.5 * s))
                ctx.fill(leaf, with: .color(Color(hex: "#4ade80")))

                var tri = Path()
                tri.move(to: CGPoint(x: 20.5 * s, y: 19.5 * s))
                tri.addLine(to: CGPoint(x: 31 * s, y: 25.5 * s))
                tri.addLine(to: CGPoint(x: 20.5 * s, y: 31.5 * s))
                tri.closeSubpath()
                ctx.fill(tri, with: .color(.white))
            }
        }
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

    private var huyaMark: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#ffc300"), Color(hex: "#ff7b00")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height) / 48.0
                var face = Path()
                face.move(to: CGPoint(x: 12 * s, y: 14 * s))
                face.addLine(to: CGPoint(x: 19 * s, y: 18 * s))
                face.addLine(to: CGPoint(x: 29 * s, y: 18 * s))
                face.addLine(to: CGPoint(x: 36 * s, y: 14 * s))
                face.addLine(to: CGPoint(x: 35 * s, y: 26 * s))
                face.addQuadCurve(to: CGPoint(x: 24 * s, y: 37 * s), control: CGPoint(x: 34 * s, y: 36 * s))
                face.addQuadCurve(to: CGPoint(x: 13 * s, y: 26 * s), control: CGPoint(x: 14 * s, y: 36 * s))
                face.closeSubpath()
                ctx.fill(face, with: .color(.white))

                let ink = Color(hex: "#1e1b24")
                ctx.fill(Path(ellipseIn: CGRect(x: 17 * s, y: 23 * s, width: 4.5 * s, height: 4.5 * s)), with: .color(ink))
                ctx.fill(Path(ellipseIn: CGRect(x: 26.5 * s, y: 23 * s, width: 4.5 * s, height: 4.5 * s)), with: .color(ink))

                var mouth = Path()
                mouth.move(to: CGPoint(x: 21 * s, y: 30.5 * s))
                mouth.addLine(to: CGPoint(x: 24 * s, y: 32.8 * s))
                mouth.addLine(to: CGPoint(x: 27 * s, y: 30.5 * s))
                ctx.stroke(mouth, with: .color(Color(hex: "#ff7b00")), style: StrokeStyle(lineWidth: 2.3 * s, lineCap: .round, lineJoin: .round))
            }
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
