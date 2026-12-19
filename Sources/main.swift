import AppKit

// 인자가 있으면 CLI 모드 (테스트·비상 복구용), 없으면 메뉴바 앱
//   MonitorSwitch list | modes | off | on | enable-all | test | set-main [id] | render-preview [폴더] | hidpi-plist [id] | install-hidpi [id]
let args = Array(CommandLine.arguments.dropFirst())

func runCLI(_ args: [String]) -> Int32 {
    let dm = DisplayManager.shared
    let sub = SubMonitor.shared
    sub.autoChooseIfNeeded()

    func printState() {
        for d in dm.onlineDisplays() {
            let mode = CGDisplayCopyDisplayMode(d.id)
            let m = mode.map { "\($0.width)x\($0.height) (\($0.pixelWidth)x\($0.pixelHeight)) @\(Int($0.refreshRate))Hz" } ?? "-"
            let b = CGDisplayBounds(d.id)
            print("  id=\(d.id) \(d.name) main=\(d.isMain) active=\(d.isActive) \(m) origin=(\(Int(b.origin.x)),\(Int(b.origin.y)))")
        }
        print("  끌모니터=\(sub.name) id=\(sub.resolveID().map(String.init) ?? "-") active=\(sub.isActive) 저장된꺼짐=\(dm.disabledIDs)")
    }

    do {
        switch args[0] {
        case "list":
            print("API 사용 가능: \(dm.isAvailable)")
            printState()
        case "modes":
            for d in dm.onlineDisplays() where d.isActive {
                print("\(d.name):")
                for o in Resolution.shared.options(for: d.id) {
                    print("  \(Resolution.shared.isCurrent(o, on: d.id) ? "●" : " ") \(o.title)")
                }
            }
        case "off":
            try sub.turnOff(); printState()
        case "on":
            try sub.turnOn()
            RunLoop.main.run(until: Date().addingTimeInterval(4)) // 해상도 복원 재시도 대기
            printState()
        case "enable-all":
            let errs = dm.enableAll()
            RunLoop.main.run(until: Date().addingTimeInterval(4))
            errs.forEach { print("오류: \($0)") }
            printState()
        case "set-main":
            // id를 주 디스플레이로. id가 없으면 ⌃⌥⌘P와 같음 (커서 있는 모니터, 이미 주면 다음 모니터)
            guard let id = args.count > 1 ? CGDirectDisplayID(args[1]) : dm.displayToMakeMain() else {
                print("바꿀 모니터가 없음"); return 1
            }
            print("주 디스플레이 → \(DisplayManager.name(for: id)) (id=\(id))")
            try dm.setMain(id)
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            printState()
        case "render-preview":
            // 개발용: 메뉴 배치도·메뉴바 아이콘을 PNG로 저장 (기본: 현재 폴더)
            MenuPreview.render(to: args.count > 1 ? args[1] : ".").forEach { print($0) }
        case "hidpi-plist":
            // 설치하지 않고 만들어질 오버라이드 파일 내용만 출력 (기본: 서브모니터)
            let id = args.count > 1 ? CGDirectDisplayID(args[1])! : sub.resolveID()!
            print("# " + HiDPIOverride.path(for: id))
            print(String(data: HiDPIOverride.plistData(for: id) ?? Data(), encoding: .utf8) ?? "")
        case "install-hidpi":
            // 오버라이드 설치(관리자 암호 창) → 다시 연결 → 기본 HiDPI 적용 (기본: 서브모니터)
            let id = args.count > 1 ? CGDirectDisplayID(args[1])! : sub.resolveID()!
            func waitUntil(_ timeout: TimeInterval, _ done: () -> Bool) {
                let end = Date().addingTimeInterval(timeout)
                while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            }
            print("대상: \(DisplayManager.name(for: id)) → \(HiDPIOverride.path(for: id))")
            print("HiDPI 있음: \(HiDPIOverride.hasUsableHiDPI(id)), 파일 있음: \(HiDPIOverride.isInstalled(for: id))")
            var result: Result<Void, HiDPIOverride.InstallError>?
            HiDPIOverride.install(for: id, displayName: DisplayManager.name(for: id)) { result = $0 }
            waitUntil(300) { result != nil }
            if case let .failure(e) = result { print("오류: \(e)"); return 1 }
            print("설치됨. 다시 연결 중…")
            var ok: Bool?
            dm.reconnect(id) { ok = $0 }
            waitUntil(15) { ok != nil }
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            guard ok == true else { print("다시 연결 실패: 케이블을 뺐다 꽂아 주세요"); return 1 }
            if let m = HiDPIOverride.defaultHiDPIMode(for: id) {
                print("적용: \(ResolutionOption(mode: m).title) → \(Resolution.shared.choose(ResolutionOption(mode: m), on: id))")
            } else {
                print("HiDPI 모드가 생기지 않음")
            }
            printState()
        case "test":
            // 서브를 끄고 5초 뒤 다시 켜서 해상도/위치가 그대로인지 확인
            print("[before]"); printState()
            try sub.turnOff()
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            print("[off]"); printState()
            RunLoop.main.run(until: Date().addingTimeInterval(4))
            try sub.turnOn()
            RunLoop.main.run(until: Date().addingTimeInterval(4))
            print("[on]"); printState()
        default:
            print("사용법: MonitorSwitch [list|modes|off|on|enable-all|test|set-main [id]|render-preview [폴더]|hidpi-plist [id]|install-hidpi [id]]")
            return 2
        }
    } catch {
        print("오류: \(error)")
        return 1
    }
    return 0
}

if !args.isEmpty && !args[0].hasPrefix("-psn") {
    _ = NSApplication.shared // NSScreen 이름 조회용
    exit(runCLI(args))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
