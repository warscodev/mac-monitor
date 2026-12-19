import AppKit
import CoreGraphics
import ImageIO

/// 메뉴의 배치도와 메뉴바 아이콘에 그릴 디스플레이 하나
struct DisplayTile {
    /// 켜져 있으면 화면에 보이는 디스플레이(가상 HiDPI 포함), 꺼져 있으면 실제 모니터
    let id: CGDirectDisplayID
    /// 실제 모니터. 가상 HiDPI 디스플레이면 그 미러로 쓰는 모니터 (끄기·⌃⌥⌘M 대상 지정에 씀)
    let physical: CGDirectDisplayID?
    let name: String
    /// 화면 좌표 (주 디스플레이 왼쪽 위가 (0,0), 아래쪽이 +y)
    let frame: CGRect
    let isMain: Bool
    let isOn: Bool
    let refresh: Int

    /// 배치도·메뉴에 쓰는 역할 이름
    var role: String { !isOn ? "꺼짐" : isMain ? "주 디스플레이" : "보조 디스플레이" }

    /// 메뉴 항목 설명 줄. 예: "주 디스플레이, 60Hz"
    var summary: String { isOn && refresh > 0 ? "\(role), \(refresh)Hz" : role }
}

enum DisplayTiles {
    /// 지금 화면 구성. 꺼 둔 디스플레이는 다시 켜지면 놓일 자리에 넣음
    static func current() -> [DisplayTile] {
        let dm = DisplayManager.shared
        let sub = SubMonitor.shared
        let hidpi = VirtualHiDPI.shared
        let main = CGMainDisplayID()

        var tiles: [DisplayTile] = dm.arrangedDisplayIDs().map { id in
            DisplayTile(
                id: id,
                physical: VirtualHiDPI.isVirtual(id) ? hidpi.physicalID : id,
                name: DisplayManager.name(for: id),
                frame: CGDisplayBounds(id),
                isMain: id == main,
                isOn: true,
                refresh: Int((CGDisplayCopyDisplayMode(id)?.refreshRate ?? 0).rounded())
            )
        }

        if !sub.isActive, let id = sub.resolveID(), !tiles.contains(where: { $0.physical == id }) {
            let saved = dm.restoredFrame(for: id)
            // 저장된 자리가 없으면 맨 오른쪽에 둠
            let union = tiles.map(\.frame).reduce(CGRect.null) { $0.union($1) }
            let fallbackSize = tiles.first?.frame.size ?? CGSize(width: 1920, height: 1080)
            let frame = saved?.frame ?? CGRect(origin: CGPoint(x: union.isNull ? 0 : union.maxX, y: union.isNull ? 0 : union.minY),
                                               size: fallbackSize)
            tiles.append(DisplayTile(id: id, physical: id, name: sub.name, frame: frame,
                                     isMain: false, isOn: false, refresh: Int((saved?.refresh ?? 0).rounded())))
        }
        return tiles
    }
}

enum DisplayMapGeometry {
    /// 화면 좌표의 사각형들을 비율을 지켜 area 안에 줄여 넣음 (가로는 가운데, 세로는 아래에 붙임. y는 아래쪽이 +)
    static func fit(_ frames: [CGRect], in area: CGRect, bottomAligned: Bool = false) -> [CGRect] {
        let union = frames.reduce(CGRect.null) { $0.union($1) }
        guard !union.isNull, union.width > 0, union.height > 0 else { return frames.map { _ in .zero } }
        let s = min(area.width / union.width, area.height / union.height)
        let ox = area.minX + (area.width - union.width * s) / 2
        let oy = bottomAligned ? area.maxY - union.height * s : area.minY + (area.height - union.height * s) / 2
        return frames.map {
            CGRect(x: ox + ($0.minX - union.minX) * s, y: oy + ($0.minY - union.minY) * s,
                   width: $0.width * s, height: $0.height * s)
        }
    }
}

// MARK: - 배경화면 미리보기

/// 디스플레이별 배경화면 축소본. 원본(수 MB짜리 HEIC 등)을 메뉴 열 때마다 읽지 않도록 한 번만 줄여 둠
final class WallpaperCache {
    static let shared = WallpaperCache()
    private var images: [URL: CGImage] = [:]
    private var loading: Set<URL> = []

    private func url(for id: CGDirectDisplayID) -> URL? {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
        return screen.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }
    }

    /// 준비된 축소본. 아직 없으면 nil을 주고 백그라운드에서 만들기 시작함
    func image(for id: CGDirectDisplayID) -> CGImage? {
        guard let url = url(for: id) else { return nil }
        if let img = images[url] { return img }
        load(url)
        return nil
    }

    /// 지금 연결된 화면들의 배경화면을 미리 줄여 둠 (앱 시작·화면 구성 변경 시)
    func preload() {
        for screen in NSScreen.screens {
            if let url = NSWorkspace.shared.desktopImageURL(for: screen), images[url] == nil { load(url) }
        }
    }

    /// CLI 미리보기용: 바로 만들어 둠
    func preloadNow() {
        for screen in NSScreen.screens {
            if let url = NSWorkspace.shared.desktopImageURL(for: screen), images[url] == nil {
                images[url] = Self.thumbnail(url)
            }
        }
    }

    private func load(_ url: URL) {
        guard !loading.contains(url) else { return }
        loading.insert(url)
        DispatchQueue.global(qos: .utility).async {
            let img = Self.thumbnail(url)
            DispatchQueue.main.async {
                self.loading.remove(url)
                if let img { self.images[url] = img }
            }
        }
    }

    private static func thumbnail(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 480] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts)
    }
}

// MARK: - 메뉴 맨 위 배치도

/// 디스플레이를 실제 배치·비율대로, 각자의 배경화면을 넣은 작은 화면으로 보여줌.
/// 주 디스플레이에만 메뉴 막대가 있음. 클릭하면 주 디스플레이로 바꾸거나 꺼진 디스플레이를 켬
final class DisplayMapView: NSView {
    private let tiles: [DisplayTile]
    private let onSelect: (DisplayTile) -> Void
    /// 마우스가 올라가 있는 디스플레이 (미리보기 이미지를 만들 때도 씀)
    var hovered: Int? {
        didSet { if hovered != oldValue { needsDisplay = true } }
    }

    private let side: CGFloat = 18
    private let top: CGFloat = 14
    private let screensHeight: CGFloat = 80
    private let labelGap: CGFloat = 7
    private let labelHeight: CGFloat = 34
    private let hintHeight: CGFloat = 14
    private let bottom: CGFloat = 10

    private let nameFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private let roleFont = NSFont.systemFont(ofSize: 10)

    init(tiles: [DisplayTile], onSelect: @escaping (DisplayTile) -> Void) {
        self.tiles = tiles
        self.onSelect = onSelect
        let height = top + screensHeight + labelGap + labelHeight + hintHeight + bottom
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: height))
        autoresizingMask = [.width]
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("디스플레이 배치: " + tiles.map { "\($0.name) \($0.role)" }.joined(separator: ", "))
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    private var screensArea: CGRect {
        CGRect(x: side, y: top, width: bounds.width - side * 2, height: screensHeight)
    }

    /// 화면 사이에 틈을 둔 각 디스플레이의 자리
    private var tileRects: [CGRect] {
        DisplayMapGeometry.fit(tiles.map(\.frame), in: screensArea, bottomAligned: true).map { $0.insetBy(dx: 3, dy: 3) }
    }

    private func isSelectable(_ t: DisplayTile) -> Bool { !t.isOn || !t.isMain }

    private func index(at point: CGPoint) -> Int? {
        tileRects.firstIndex { $0.insetBy(dx: -3, dy: -3).contains(point) }
    }

    // MARK: 마우스

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        hovered = index(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) { hovered = nil }

    override func mouseUp(with event: NSEvent) {
        guard let i = index(at: convert(event.locationInWindow, from: nil)), isSelectable(tiles[i]) else { return }
        let tile = tiles[i]
        // 메뉴를 먼저 닫고, 화면 구성 변경은 메뉴 추적이 끝난 뒤에 함
        enclosingMenuItem?.menu?.cancelTracking()
        DispatchQueue.main.async { [onSelect] in onSelect(tile) }
    }

    // MARK: 그리기

    private var hint: String {
        if let i = hovered {
            let t = tiles[i]
            if !t.isOn { return "클릭하면 다시 켜집니다" }
            return t.isMain ? "지금 주 디스플레이입니다" : "클릭하면 주 디스플레이로 바뀝니다"
        }
        return tiles.count < 2 ? "" : "화면을 클릭해서 주 디스플레이를 바꿀 수 있습니다"
    }

    override func draw(_ dirtyRect: NSRect) {
        let rects = tileRects
        for (i, (tile, r)) in zip(tiles, rects).enumerated() {
            drawScreen(tile, in: r, hover: hovered == i && isSelectable(tile))
        }
        drawLabels(rects)
        let hintRect = CGRect(x: side, y: top + screensHeight + labelGap + labelHeight,
                              width: bounds.width - side * 2, height: hintHeight)
        draw(hint, in: hintRect, font: .systemFont(ofSize: 10), color: .tertiaryLabelColor, alignment: .center)
    }

    private func drawScreen(_ tile: DisplayTile, in r: CGRect, hover: Bool) {
        guard r.width > 6, r.height > 6 else { return }
        let radius = min(6, r.height * 0.12)
        let shape = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)

        if hover {
            let ring = NSBezierPath(roundedRect: r.insetBy(dx: -3, dy: -3), xRadius: radius + 3, yRadius: radius + 3)
            ring.lineWidth = 2
            NSColor.controlAccentColor.setStroke()
            ring.stroke()
        }

        guard tile.isOn else {
            NSColor.labelColor.withAlphaComponent(hover ? 0.08 : 0.04).setFill()
            shape.fill()
            let dashed = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            dashed.setLineDash([3, 3], count: 2, phase: 0)
            dashed.lineWidth = 1
            NSColor.tertiaryLabelColor.setStroke()
            dashed.stroke()
            let config = NSImage.SymbolConfiguration(pointSize: min(15, r.height * 0.32), weight: .medium)
            if let power = NSImage(systemSymbolName: "power", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                let tinted = tint(power, with: hover ? .controlAccentColor : .tertiaryLabelColor)
                let s = tinted.size
                tinted.draw(in: CGRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
            }
            return
        }

        // 화면: 그림자 → 배경화면 → 테두리
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1.5)
        shadow.set()
        NSColor.black.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        if let wallpaper = WallpaperCache.shared.image(for: tile.id) {
            // 화면을 꽉 채우도록 (넘치는 부분은 잘림)
            let w = CGFloat(wallpaper.width), h = CGFloat(wallpaper.height)
            let s = max(r.width / w, r.height / h)
            let drawRect = CGRect(x: r.midX - w * s / 2, y: r.midY - h * s / 2, width: w * s, height: h * s)
            NSImage(cgImage: wallpaper, size: NSSize(width: w, height: h))
                .draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else {
            NSGradient(starting: NSColor.controlAccentColor.blended(withFraction: 0.25, of: .white) ?? .controlAccentColor,
                       ending: NSColor.controlAccentColor.blended(withFraction: 0.45, of: .black) ?? .controlAccentColor)?
                .draw(in: r, angle: 90)
        }
        if tile.isMain {
            // 메뉴 막대
            let barH = max(3, min(6, r.height * 0.075))
            NSColor.white.withAlphaComponent(0.88).setFill()
            CGRect(x: r.minX, y: r.minY, width: r.width, height: barH).fill()
            // 밝은 배경화면에서도 막대가 구분되도록 아래에 옅은 선
            NSColor.black.withAlphaComponent(0.18).setFill()
            CGRect(x: r.minX, y: r.minY + barH, width: r.width, height: 0.5).fill()
            // 메뉴 막대 안의 작은 메뉴 표시 (왼쪽 메뉴들, 오른쪽 상태 아이콘들)
            if barH >= 4 {
                let h = barH * 0.36, y = r.minY + (barH - h) / 2
                NSColor.black.withAlphaComponent(0.38).setFill()
                var x = r.minX + radius + 2
                for w in [3.0, 7.0, 6.0, 8.0] {
                    NSBezierPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), xRadius: h / 2, yRadius: h / 2).fill()
                    x += w + 3
                }
                x = r.maxX - radius - 2
                for w in [8.0, 3.0, 3.0] {
                    x -= w
                    NSBezierPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), xRadius: h / 2, yRadius: h / 2).fill()
                    x -= 3
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        // 유리 테두리: 안쪽은 밝게, 바깥은 어둡게 해서 어느 배경에서도 화면 모양이 보이게
        let inner = NSBezierPath(roundedRect: r.insetBy(dx: 0.75, dy: 0.75), xRadius: radius - 0.5, yRadius: radius - 0.5)
        inner.lineWidth = 0.75
        NSColor.white.withAlphaComponent(0.22).setStroke()
        inner.stroke()
        shape.lineWidth = 0.75
        NSColor.black.withAlphaComponent(0.35).setStroke()
        shape.stroke()
    }

    /// 화면 아래에 이름·역할. 위아래로 쌓인 배치라 아래 공간이 겹치면 화면 안에 작은 이름표로 표시
    private func drawLabels(_ rects: [CGRect]) {
        let baseY = top + screensHeight + labelGap
        var used: [ClosedRange<CGFloat>] = []
        let order = rects.indices.sorted { rects[$0].maxY > rects[$1].maxY }
        for i in order {
            let r = rects[i], tile = tiles[i]
            // 가로로 겹치는 화면이 이미 이름을 차지했으면 (위아래로 쌓인 배치) 화면 안에 표시
            let span = r.minX...r.maxX
            if used.contains(where: { $0.lowerBound < span.upperBound && span.lowerBound < $0.upperBound }) {
                drawBadge(tile.name, in: r)
                continue
            }
            used.append(span)
            let width = max(r.width + 16, 90)
            let x = r.midX - width / 2
            draw(tile.name, in: CGRect(x: x, y: baseY, width: width, height: 15),
                 font: nameFont, color: tile.isOn ? .labelColor : .secondaryLabelColor, alignment: .center)
            draw(tile.role, in: CGRect(x: x, y: baseY + 15, width: width, height: 14),
                 font: roleFont, color: .secondaryLabelColor, alignment: .center)
        }
    }

    private func drawBadge(_ text: String, in r: CGRect) {
        let attrs: [NSAttributedString.Key: Any] = [.font: roleFont, .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attrs)
        let w = min(size.width + 10, r.width - 6), h = size.height + 3
        let pill = CGRect(x: r.midX - w / 2, y: r.maxY - h - 4, width: w, height: h)
        NSColor.black.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: pill, xRadius: h / 2, yRadius: h / 2).fill()
        draw(text, in: pill.insetBy(dx: 5, dy: 1.5), font: roleFont, color: .white, alignment: .center)
    }

    private func tint(_ image: NSImage, with color: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { r in
            image.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
    }

    private func draw(_ text: String, in rect: CGRect, font: NSFont, color: NSColor, alignment: NSTextAlignment) {
        guard !text.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }
}

// MARK: - 메뉴바 아이콘

enum StatusIcon {
    /// 켜진 디스플레이를 실제 배치대로 그린 아이콘. 주 디스플레이는 채우고 나머지는 테두리만
    static func image(for tiles: [DisplayTile]) -> NSImage? {
        let on = tiles.filter(\.isOn)
        guard !on.isEmpty else { return NSImage(systemSymbolName: "display", accessibilityDescription: nil) }
        let union = on.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        // 높이 11pt 기준으로 맞추되 너무 넓으면 30pt로 제한
        let maxH: CGFloat = 11, maxW: CGFloat = 30
        let aspect = union.width / max(union.height, 1)
        let drawW = min(maxH * aspect, maxW)
        let drawH = drawW / aspect
        let size = NSSize(width: ceil(drawW) + 2, height: 16)

        let image = NSImage(size: size, flipped: true) { bounds in
            let area = CGRect(x: (bounds.width - drawW) / 2, y: (bounds.height - drawH) / 2, width: drawW, height: drawH)
            for (tile, full) in zip(on, DisplayMapGeometry.fit(on.map(\.frame), in: area)) {
                let r = full.insetBy(dx: 1, dy: 1)
                guard r.width > 1, r.height > 1 else { continue }
                NSColor.black.set()
                if tile.isMain {
                    NSBezierPath(roundedRect: r, xRadius: 1.75, yRadius: 1.75).fill()
                } else {
                    let stroke = NSBezierPath(roundedRect: r.insetBy(dx: 0.6, dy: 0.6), xRadius: 1.25, yRadius: 1.25)
                    stroke.lineWidth = 1.2
                    stroke.stroke()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - 미리보기 이미지 (개발용: MonitorSwitch render-preview <폴더>)

enum MenuPreview {
    /// 배치도와 메뉴바 아이콘을 밝은/어두운 화면용 PNG로 저장. 화면 기록 권한 없이 모양을 확인하는 용도
    static func render(to dir: String) -> [String] {
        WallpaperCache.shared.preloadNow()
        let now = DisplayTiles.current()
        var variants: [(String, [DisplayTile], Int?)] = [("map-now", now, nil)]
        if let i = now.firstIndex(where: { $0.isOn && !$0.isMain }) { variants.append(("map-hover", now, i)) }
        if now.count > 1, let i = now.lastIndex(where: { $0.isOn && !$0.isMain }) {
            var off = now
            let t = off[i]
            off[i] = DisplayTile(id: t.id, physical: t.physical, name: t.name, frame: t.frame,
                                 isMain: false, isOn: false, refresh: t.refresh)
            variants.append(("map-off", off, i))
        }

        var written: [String] = []
        for (look, name) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            guard let appearance = NSAppearance(named: name) else { continue }
            for (label, tiles, hover) in variants {
                let map = DisplayMapView(tiles: tiles) { _ in }
                map.frame.size.width = 320 // 실제 메뉴 너비와 비슷하게
                map.hovered = hover
                let path = "\(dir)/\(label)-\(look).png"
                if save(map, appearance: appearance, background: .windowBackgroundColor, to: path) { written.append(path) }
            }
            let iconView = IconPreviewView(image: StatusIcon.image(for: now))
            let path = "\(dir)/icon-\(look).png"
            if save(iconView, appearance: appearance, background: .windowBackgroundColor, to: path) { written.append(path) }
        }
        return written
    }

    private static func save(_ view: NSView, appearance: NSAppearance, background: NSColor, to path: String) -> Bool {
        let scale: CGFloat = 2
        let container = BackgroundView(frame: view.bounds, color: background)
        container.addSubview(view)
        container.appearance = appearance
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(view.bounds.width * scale), pixelsHigh: Int(view.bounds.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
        rep.size = view.bounds.size
        appearance.performAsCurrentDrawingAppearance { container.cacheDisplay(in: container.bounds, to: rep) }
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return FileManager.default.createFile(atPath: path, contents: data)
    }

    private final class BackgroundView: NSView {
        let color: NSColor
        init(frame: NSRect, color: NSColor) { self.color = color; super.init(frame: frame) }
        required init?(coder: NSCoder) { nil }
        override func draw(_ dirtyRect: NSRect) { color.setFill(); bounds.fill() }
    }

    /// 메뉴바 아이콘을 메뉴 막대 높이(24pt)에 4배로 키워 그림
    private final class IconPreviewView: NSView {
        let image: NSImage?
        init(image: NSImage?) {
            self.image = image
            super.init(frame: NSRect(x: 0, y: 0, width: ((image?.size.width ?? 16) + 8) * 4, height: 24 * 4))
        }
        required init?(coder: NSCoder) { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let image else { return }
            // 템플릿 이미지는 메뉴 막대에서 글자색으로 칠해지므로 미리보기에서도 글자색으로 칠함
            let tinted = NSImage(size: image.size, flipped: false) { r in
                image.draw(in: r)
                NSColor.labelColor.set()
                r.fill(using: .sourceAtop)
                return true
            }
            let w = image.size.width * 4, h = image.size.height * 4
            tinted.draw(in: NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h))
        }
    }
}
