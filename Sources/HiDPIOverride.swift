import CoreGraphics
import Foundation

/// macOS가 HiDPI 모드를 주지 않는 모니터에 "디스플레이 오버라이드" 파일을 만들어 넣는다.
/// /Library/Displays/Contents/Resources/Overrides/DisplayVendorID-<vendor>/DisplayProductID-<product>
/// 에 HiDPI 해상도 목록(scale-resolutions)을 넣으면, 모니터를 다시 연결할 때 macOS가 그 모드들을 직접 제공한다.
/// 미러링 없이 HiDPI를 쓰는 방법이라 가상 디스플레이보다 부드럽다 (BetterDisplay의 native HiDPI와 같은 원리).
enum HiDPIOverride {
    static let overridesDir = "/Library/Displays/Contents/Resources/Overrides"

    /// 모니터는 입력 포트(HDMI/DP)마다 제품 ID가 다를 수 있어서, 파일은 vendor/product ID별로 따로 둠
    static func path(for id: CGDirectDisplayID) -> String {
        String(format: "%@/DisplayVendorID-%x/DisplayProductID-%x",
               overridesDir, CGDisplayVendorNumber(id), CGDisplayModelNumber(id))
    }

    static func isInstalled(for id: CGDirectDisplayID) -> Bool {
        FileManager.default.fileExists(atPath: path(for: id))
    }

    /// 네이티브 모드: 1x 모드 중 가장 큰 것
    static func nativeMode(of id: CGDirectDisplayID) -> CGDisplayMode? {
        VirtualHiDPI.allModes(of: id)
            .filter { $0.isUsableForDesktopGUI() && $0.pixelWidth == $0.width }
            .max { ($0.width * $0.height, $0.refreshRate) < ($1.width * $1.height, $1.refreshRate) }
    }

    /// 쓸 만한 HiDPI 모드가 있는지: 네이티브 절반보다 큰 HiDPI가 하나라도 있으면 됨.
    /// (HiDPI가 없는 모니터도 macOS가 1280×720 같은 "절반" HiDPI는 줌. 4K 모니터는 2560·3008 등도 줌)
    static func hasUsableHiDPI(_ id: CGDirectDisplayID) -> Bool {
        guard let native = nativeMode(of: id) else { return true }
        return VirtualHiDPI.allModes(of: id).contains {
            $0.isUsableForDesktopGUI() && $0.pixelWidth > $0.width && $0.width * 2 > native.width
        }
    }

    /// 화면 공유 때 macOS가 만드는 가상 디스플레이의 vendor ID ('aapl'). 실제 Apple 모니터는 0x610이라 겹치지 않음
    private static let appleVirtualVendor: UInt32 = 0x6161_706C

    /// 이 앱이 HiDPI를 챙겨줄 대상: 활성 상태의 실제 모니터 중 쓸 만한 HiDPI가 없는 것
    static func displaysNeedingHiDPI() -> [CGDirectDisplayID] {
        DisplayManager.shared.activeDisplayIDs().filter {
            !VirtualHiDPI.isVirtual($0) && CGDisplayVendorNumber($0) != appleVirtualVendor
                && CGDisplayIsBuiltin($0) == 0 && !hasUsableHiDPI($0)
        }
    }

    /// 오버라이드를 넣은 뒤 고를 기본 모드: 네이티브 0.8배에 가장 가까운 HiDPI (2560×1440 모니터면 2048×1152), 주사율 최대
    static func defaultHiDPIMode(for id: CGDirectDisplayID) -> CGDisplayMode? {
        guard let native = nativeMode(of: id) else { return nil }
        let target = Double(native.width) * 0.8
        return VirtualHiDPI.allModes(of: id)
            .filter { $0.isUsableForDesktopGUI() && $0.pixelWidth > $0.width && $0.width * 2 > native.width }
            .min { a, b in
                let da = abs(Double(a.width) - target), db = abs(Double(b.width) - target)
                return da != db ? da < db : a.refreshRate > b.refreshRate
            }
    }

    // MARK: - 파일 만들기

    /// HiDPI로 제공할 포인트 폭 비율 (네이티브 대비). 2560 모니터면 2560·2304·2176·2048·1920·1792·1760·1600·1440·1280
    private static let ratios: [Double] = [1.0, 0.9, 0.85, 0.8, 0.75, 0.7, 0.6875, 0.625, 0.5625, 0.5]

    /// 오버라이드 plist 내용. 기존에 동작하던 파일(BetterDisplay 계열 형식)과 같은 세 가지 항목 형식을 씀
    static func plistData(for id: CGDirectDisplayID) -> Data? {
        guard let native = nativeMode(of: id) else { return nil }
        var entries: [Data] = []
        var seen = Set<Int>()
        let sizes: [(Int, Int)] = ratios.compactMap { r in
            let w = Int((Double(native.width) * r / 8).rounded()) * 8
            let h = Int((Double(w) * Double(native.height) / Double(native.width) / 2).rounded()) * 2
            return seen.insert(w).inserted ? (w * 2, h * 2) : nil // 픽셀 크기 = 포인트 × 2
        }
        func entry(_ w: Int, _ h: Int, _ tail: [UInt32]) -> Data {
            var d = Data()
            for v in [UInt32(w), UInt32(h)] + tail { withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) } }
            return d
        }
        for (w, h) in sizes { var d = entry(w, h, []); d.append(0); entries.append(d) }
        for (w, h) in sizes { entries.append(entry(w, h, [0x0000_0001, 0x0020_0000])) }
        for (w, h) in sizes { entries.append(entry(w, h, [0x0000_0009, 0x00A0_0000])) }

        let plist: [String: Any] = [
            "DisplayVendorID": Int(CGDisplayVendorNumber(id)),
            "DisplayProductID": Int(CGDisplayModelNumber(id)),
            "scale-resolutions": entries,
        ]
        return try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    // MARK: - 설치

    enum InstallError: Error, CustomStringConvertible {
        case noNativeMode, writeFailed(String), cancelled, failed(String)
        var description: String {
            switch self {
            case .noNativeMode: return "디스플레이 해상도 정보를 읽지 못했습니다."
            case let .writeFailed(m): return "임시 파일을 저장하지 못했습니다. \(m)"
            case .cancelled: return "취소했습니다."
            case let .failed(m): return "설치하지 못했습니다. \(m)"
            }
        }
    }

    /// 관리자 권한으로 파일을 설치. macOS의 암호 창이 뜨고, 암호는 사용자가 그 창에 직접 입력함.
    /// 오래 걸릴 수 있으므로(암호 입력 대기) 백그라운드에서 실행하고 completion은 메인 스레드에서 부름
    static func install(for id: CGDirectDisplayID, displayName: String,
                        completion: @escaping (Result<Void, InstallError>) -> Void) {
        guard let data = plistData(for: id) else { completion(.failure(.noNativeMode)); return }
        let dest = path(for: id)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("MonitorSwitch-\(URL(fileURLWithPath: dest).lastPathComponent).plist")
        do { try data.write(to: tmp) } catch { completion(.failure(.writeFailed("\(error)"))); return }

        func q(_ s: String) -> String { // AppleScript 문자열 리터럴로
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let dir = (dest as NSString).deletingLastPathComponent
        let script = """
        do shell script "/bin/mkdir -p " & quoted form of \(q(dir)) & " && /bin/cp " & quoted form of \(q(tmp.path)) & \
        " " & quoted form of \(q(dest)) & " && /bin/chmod 644 " & quoted form of \(q(dest)) \
        with prompt \(q("MonitorSwitch가 \(displayName)의 HiDPI 설정 파일을 설치하려고 합니다.")) with administrator privileges
        """

        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            let err = Pipe()
            p.standardError = err
            var result: Result<Void, InstallError>
            do {
                try p.run()
                p.waitUntilExit()
                let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                if p.terminationStatus == 0 {
                    result = .success(())
                } else if msg.contains("-128") {
                    result = .failure(.cancelled) // 사용자가 암호 창에서 취소
                } else {
                    result = .failure(.failed(msg.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            } catch {
                result = .failure(.failed("\(error)"))
            }
            try? FileManager.default.removeItem(at: tmp)
            DispatchQueue.main.async { completion(result) }
        }
    }
}
