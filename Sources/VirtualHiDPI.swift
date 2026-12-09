import CoreGraphics
import Foundation

/// 서브모니터용 HiDPI: 해상도 2배짜리 가상 디스플레이를 만들고 실제 모니터를 그 미러로 둔다.
/// macOS가 실제 모니터에 HiDPI 모드를 주지 않아도 2048×1152 HiDPI 같은 모드를 쓸 수 있다 (BetterDisplay 방식).
///
/// - 가상 디스플레이는 이 프로세스가 살아 있는 동안만 존재한다. 앱이 죽으면 macOS가 지우고
///   실제 모니터는 원래 해상도로 돌아오므로 화면이 사라진 채 남지 않는다.
/// - 미러링 중인 실제 모니터는 활성 목록(CGGetActiveDisplayList)에서 빠지고 가상 디스플레이가 대신 들어간다.
/// - CLI 프로세스에서는 쓰지 않는다 (CLI가 끝나면 바로 사라지므로).
final class VirtualHiDPI {
    static let shared = VirtualHiDPI()

    /// 이 앱이 만든 가상 디스플레이 표시용 vendor ID ('MS')
    static let vendorID: UInt32 = 0x4D53

    private let defaults = UserDefaults.standard
    private let dm = DisplayManager.shared
    private var display: CGVirtualDisplay?
    private(set) var physicalID: CGDirectDisplayID?
    /// attach가 준비를 기다리는 중이면 그 세대 번호 (detach하면 올려서 기다리던 작업을 무효화)
    private var generation = 0

    /// 사용자 설정. 기본값은 끔: 미러링은 스크롤·창 이동이 약간 버벅이므로,
    /// HiDPI 설정 파일(HiDPIOverride)로 HiDPI를 못 얻는 모니터에만 켜서 씀
    var isEnabled: Bool {
        get { defaults.object(forKey: "hidpi.enabled") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "hidpi.enabled") }
    }

    var virtualID: CGDirectDisplayID? { display?.displayID }
    var isAttached: Bool { display != nil }

    static func isVirtual(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == vendorID
    }

    /// physical이 지금 이 앱의 가상 디스플레이를 미러링하고 있는지
    func isMirroring(_ physical: CGDirectDisplayID) -> Bool {
        guard let vid = virtualID else { return false }
        return CGDisplayMirrorsDisplay(physical) == vid
    }

    // MARK: - 붙이기 / 떼기

    /// physical을 가상 HiDPI 디스플레이의 미러로 만듦. 이미 그렇게 돼 있으면 아무것도 안 함.
    /// 가상 디스플레이가 준비되는 데 1~3초 걸리므로 실제 미러링은 비동기로 이뤄짐.
    func attach(to physical: CGDirectDisplayID) {
        if display != nil, physicalID == physical {
            if !isMirroring(physical) { configureWhenReady(generation) }
            return
        }
        detach()
        guard dm.isActive(physical), let native = Self.nativeMode(of: physical) else { return }

        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.setDispatchQueue(DispatchQueue.main)
        descriptor.name = "\(DisplayManager.name(for: physical)) HiDPI"
        descriptor.maxPixelsWide = UInt32(native.width * 2)
        descriptor.maxPixelsHigh = UInt32(native.height * 2)
        descriptor.sizeInMillimeters = CGDisplayScreenSize(physical)
        descriptor.vendorID = Self.vendorID
        descriptor.productID = CGDisplayModelNumber(physical)
        descriptor.serialNum = CGDisplaySerialNumber(physical)
        descriptor.terminationHandler = { [weak self] _, terminated in
            // WindowServer 재시작 등으로 시스템이 가상 디스플레이를 없앤 경우
            guard let self, self.display === terminated else { return }
            NSLog("MonitorSwitch: 가상 디스플레이가 시스템에 의해 종료됨")
            self.display = nil
            self.physicalID = nil
            self.generation += 1
        }
        guard let created = CGVirtualDisplay(descriptor: descriptor) else {
            NSLog("MonitorSwitch: 가상 디스플레이 생성 실패")
            return
        }

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        // 포인트 크기로 넘기면 각각 2배 픽셀의 HiDPI 모드가 생김 (최대 픽셀 = 실제 해상도 × 2 이내)
        settings.modes = Self.pointSizes(for: native).map {
            CGVirtualDisplayMode(width: UInt32($0.width), height: UInt32($0.height), refreshRate: native.refreshRate)
        }
        guard created.apply(settings) else {
            NSLog("MonitorSwitch: 가상 디스플레이 설정 실패")
            return
        }

        display = created
        physicalID = physical
        generation += 1
        defaultMode = Self.defaultLayout(for: native)
        configureWhenReady(generation)
    }

    /// 미러링을 풀고 가상 디스플레이를 없앰. 실제 모니터는 가상 디스플레이가 있던 자리로 돌아감
    func detach() {
        generation += 1
        guard let vd = display else { return }
        let vid = vd.displayID
        if let physical = physicalID, CGDisplayIsOnline(physical) != 0 {
            let origin = CGDisplayBounds(vid).origin
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success {
                CGConfigureDisplayMirrorOfDisplay(config, physical, kCGNullDirectDisplay)
                CGConfigureDisplayOrigin(config, physical, Int32(origin.x), Int32(origin.y))
                CGCompleteDisplayConfiguration(config, .forSession)
            }
        }
        display = nil // 해제되면 시스템이 가상 디스플레이를 지움
        physicalID = nil
    }

    /// 화면 구성이 바뀐 뒤 상태를 맞춤.
    /// - 실제 모니터가 사라졌으면 가상 디스플레이도 없앰 (아무도 보여주지 않는 화면이 남지 않게)
    /// - wanted인데 안 붙어 있거나 미러가 풀렸으면 다시 붙임
    func ensure(physical: CGDirectDisplayID?, wanted: Bool) {
        if let attached = physicalID {
            let gone = CGDisplayIsOnline(attached) == 0 || (!dm.isActive(attached) && !isMirroring(attached))
            if gone || !wanted || attached != physical {
                detach()
            } else if !isMirroring(attached), !waiting {
                configureWhenReady(generation)
            }
        }
        if wanted, !isAttached, let physical, dm.isActive(physical) {
            attach(to: physical)
        }
    }

    // MARK: - 내부

    private var waiting = false
    /// 가상 디스플레이를 처음 만들 때 쓸 해상도 (선호값이 없을 때)
    private var defaultMode: SavedLayout?

    /// 가상 디스플레이가 시스템에 등록될 때까지(최대 10초) 기다렸다가 미러·위치·해상도를 한 번에 설정
    private func configureWhenReady(_ gen: Int, attempt: Int = 0) {
        guard gen == generation, let vid = virtualID, let physical = physicalID else { waiting = false; return }
        let ready = CGDisplayVendorNumber(vid) == Self.vendorID && CGDisplayCopyDisplayMode(vid) != nil
        guard ready else {
            if attempt >= 40 {
                NSLog("MonitorSwitch: 가상 디스플레이가 준비되지 않아 포기함")
                waiting = false
                detach()
                return
            }
            waiting = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.configureWhenReady(gen, attempt: attempt + 1)
            }
            return
        }
        waiting = false

        if let def = defaultMode { Resolution.shared.setPreferredIfNone(def, for: vid) }
        let target = Resolution.shared.preferred(for: vid).flatMap { pref in
            Self.allModes(of: vid).first(where: pref.matches)
        }
        // 실제 모니터가 미러 중이 아니면 그 자리를, 이미 미러였다면(재설정) 가상 디스플레이 자리를 유지
        let origin = isMirroring(physical) ? CGDisplayBounds(vid).origin : CGDisplayBounds(physical).origin

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        if let target { CGConfigureDisplayWithDisplayMode(config, vid, target, nil) }
        CGConfigureDisplayMirrorOfDisplay(config, physical, vid)
        CGConfigureDisplayOrigin(config, vid, Int32(origin.x), Int32(origin.y))
        let err = CGCompleteDisplayConfiguration(config, .forSession)
        if err != .success {
            NSLog("MonitorSwitch: 가상 디스플레이 미러 설정 실패 (CGError \(err.rawValue))")
            detach()
        }
    }

    /// 실제 모니터의 네이티브 모드: 1x 모드 중 가장 크고, 그중 주사율이 가장 높은 것
    private static func nativeMode(of id: CGDirectDisplayID) -> CGDisplayMode? {
        allModes(of: id)
            .filter { $0.isUsableForDesktopGUI() && $0.pixelWidth == $0.width }
            .max { ($0.width * $0.height, $0.refreshRate) < ($1.width * $1.height, $1.refreshRate) }
    }

    static func allModes(of id: CGDirectDisplayID) -> [CGDisplayMode] {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
    }

    /// HiDPI로 제공할 포인트 크기들. 2560×1440 모니터면 2560·2304·2048·1920·1600
    private static let scales: [Double] = [1.0, 0.9, 0.8, 0.75, 0.625]

    private static func pointSizes(for native: CGDisplayMode) -> [(width: Int, height: Int)] {
        var seen = Set<Int>()
        return scales.compactMap { s in
            let w = Int((Double(native.width) * s / 2).rounded()) * 2
            let h = Int((Double(native.height) * s / 2).rounded()) * 2
            return seen.insert(w).inserted ? (w, h) : nil
        }
    }

    /// 기본 해상도: 네이티브의 0.8배 HiDPI (2560×1440 모니터면 2048×1152 HiDPI)
    private static func defaultLayout(for native: CGDisplayMode) -> SavedLayout {
        let p = pointSizes(for: native).first { $0.width == Int((Double(native.width) * 0.8 / 2).rounded()) * 2 }
            ?? (native.width, native.height)
        return SavedLayout(width: p.width, height: p.height,
                           pixelWidth: p.width * 2, pixelHeight: p.height * 2,
                           refresh: native.refreshRate, originX: 0, originY: 0)
    }
}
