import CoreGraphics
import Foundation

/// ⌃⌥⌘M으로 끄고 켤 모니터("끌 모니터")와 현재 모드(모두 켬/그 모니터 끔)를 기억한다.
/// 주 디스플레이도 지정할 수 있음: 끄면 macOS가 남은 모니터를 주 디스플레이로 삼고, 다시 켜면 주 디스플레이로 되돌림
final class SubMonitor {
    static let shared = SubMonitor()

    private let defaults = UserDefaults.standard
    private let dm = DisplayManager.shared

    private(set) var identity: DisplayIdentity? {
        get { defaults.data(forKey: "sub.identity").flatMap { try? JSONDecoder().decode(DisplayIdentity.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "sub.identity") }
    }
    private(set) var lastID: CGDirectDisplayID? {
        get { (defaults.object(forKey: "sub.lastID") as? NSNumber)?.uint32Value }
        set { defaults.set(newValue.map { NSNumber(value: $0) }, forKey: "sub.lastID") }
    }
    private(set) var name: String {
        get { defaults.string(forKey: "sub.name") ?? "보조 모니터" }
        set { defaults.set(newValue, forKey: "sub.name") }
    }

    /// 사용자가 마지막으로 고른 모드. true = 메인만
    var wantsMainOnly: Bool {
        get { defaults.bool(forKey: "mode.mainOnly") }
        set { defaults.set(newValue, forKey: "mode.mainOnly") }
    }

    private func choose(_ display: DisplayInfo) {
        identity = display.identity
        lastID = display.id
        name = display.name
    }

    /// 사용자가 다른 모니터를 서브로 지정. 이전 서브가 꺼져 있으면 먼저 다시 켜고 듀얼 모드로 둠
    /// (그냥 바꾸면 이전 서브는 꺼진 채 남고, 잠자기에서 깰 때 새 서브가 갑자기 꺼짐)
    func switchTo(_ display: DisplayInfo) throws {
        // ID는 다른 모니터가 물려받을 수 있으므로 식별자까지 같아야 이미 지정된 것으로 봄
        guard display.id != resolveID() || display.identity != identity else { return }
        let errors = dm.enableAll()
        guard errors.isEmpty else { throw DisplayError.restoreFailed(errors.joined(separator: "\n")) }
        wantsMainOnly = false
        choose(display)
    }

    /// 처음 실행 시: 메인이 아닌 모니터를 자동 지정 (이름에 C27이 있으면 우선)
    func autoChooseIfNeeded() {
        guard identity == nil else { return }
        let candidates = dm.onlineDisplays().filter { !$0.isMain && $0.isActive && !VirtualHiDPI.isVirtual($0.id) }
        if let pick = candidates.first(where: { $0.name.contains("C27") }) ?? candidates.first {
            choose(pick)
        }
    }

    /// 현재 서브모니터의 디스플레이 ID (꺼져 있어도 찾아냄)
    func resolveID() -> CGDirectDisplayID? {
        if let identity, let d = dm.onlineDisplays().first(where: { $0.identity == identity }) {
            if lastID != d.id { lastID = d.id }
            if d.isActive, d.name != name, !d.name.hasPrefix("디스플레이 ") { name = d.name }
            return d.id
        }
        return lastID
    }

    /// 화면을 보여주고 있는지. 가상 HiDPI 디스플레이의 미러로 쓰는 중이면 활성 목록엔 없지만 켜진 것으로 봄
    var isActive: Bool {
        guard let id = resolveID() else { return false }
        if dm.isActive(id) { return true }
        let master = CGDisplayMirrorsDisplay(id)
        return master != kCGNullDirectDisplay && master != UInt32.max // 시스템이 모르는 ID면 0xFFFFFFFF가 나옴
    }

    func turnOff() throws {
        guard let id = resolveID() else { return }
        VirtualHiDPI.shared.detach() // 미러 상태에선 끌 수 없으니 먼저 실제 모니터로 되돌림
        try dm.disable(id)
    }

    func turnOn() throws {
        guard let id = resolveID() else { return }
        try dm.enable(id)
    }
}
