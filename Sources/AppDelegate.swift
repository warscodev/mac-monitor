import AppKit
import Carbon
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let sub = SubMonitor.shared
    private let dm = DisplayManager.shared
    private let hidpi = VirtualHiDPI.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        sub.autoChooseIfNeeded()
        Resolution.shared.adoptCurrentIfNone()
        knownActive = Set(dm.activeDisplayIDs())
        markSystemChange() // 로그인 직후엔 macOS가 아직 해상도를 정리 중일 수 있음

        HotKeys.shared.register(keyCode: kVK_ANSI_M) { [weak self] in self?.toggleMode() }
        HotKeys.shared.register(keyCode: kVK_ANSI_L) { [weak self] in self?.sleepDisplays() }
        HotKeys.shared.register(keyCode: kVK_ANSI_R) { [weak self] in self?.emergencyRestore() }

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.screensDidWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(willSleep),
            name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(willSleep),
            name: NSWorkspace.willSleepNotification, object: nil)

        // 지난번에 "메인만" 상태로 끝났다면 그대로 이어감.
        // 로그인 직후엔 서브모니터가 늦게 붙을 수 있어서, 잠시 동안은 나타나는 즉시 다시 끔
        if sub.wantsMainOnly {
            mainOnlyGraceUntil = Date().addingTimeInterval(20)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.reapplyMainOnlyIfNeeded() }
        }
        scheduleEnsureHiDPI(after: 2)
        scheduleHiDPIOffer(after: 4)
        updateIcon()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 앱이 꺼지면 서브모니터가 "사라진" 채로 남지 않도록 복구 (모드 기억은 유지).
        // 해상도·위치 복원은 몇 번 재시도하므로 끝날 때까지 (최대 4초) 종료를 미룸.
        // 가상 HiDPI 디스플레이는 먼저 떼서 실제 모니터가 그 자리로 돌아오게 함
        hidpi.detach()
        guard !dm.disabledIDs.isEmpty else { return .terminateNow }
        dm.enableAll()
        let deadline = Date().addingTimeInterval(4)
        func finishWhenRestored() {
            if dm.pendingRestores == 0 || Date() >= deadline {
                sender.reply(toApplicationShouldTerminate: true)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { finishWhenRestored() }
            }
        }
        finishWhenRestored()
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 위에서 이미 복구했으면 아무것도 하지 않음 (남은 게 있을 때만 안전망)
        dm.enableAll()
    }

    // MARK: - 동작

    private func toggleMode() {
        // 저장된 모드가 아니라 실제 화면 상태를 기준으로 뒤집음
        // (케이블 재연결 등으로 둘이 어긋나 있어도 한 번에 전환되도록)
        sub.wantsMainOnly = sub.isActive
        applyWantedMode()
    }

    private func applyWantedMode() {
        markSystemChange()
        do {
            if sub.wantsMainOnly {
                if sub.isActive { try sub.turnOff() }
            } else {
                if !sub.isActive { try sub.turnOn() }
                scheduleEnsureHiDPI(after: 1)
            }
        } catch {
            sub.wantsMainOnly = sub.isActive == false
            showError("\(error)")
        }
        updateIcon()
    }

    private func sleepDisplays() {
        // 단축키를 뗄 때의 입력으로 바로 깨지 않게 살짝 늦춤
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            p.arguments = ["displaysleepnow"]
            try? p.run()
        }
    }

    private func emergencyRestore() {
        markSystemChange()
        // 비상 복구는 기본 상태로: 가상 HiDPI도 끔 (메뉴에서 다시 켤 수 있음)
        hidpi.isEnabled = false
        hidpi.detach()
        sub.wantsMainOnly = false
        let errors = dm.enableAll()
        if !sub.isActive { try? sub.turnOn() }
        if !errors.isEmpty { showError(errors.joined(separator: "\n")) }
        updateIcon()
    }

    private var knownActive = Set<CGDirectDisplayID>()
    /// 이 시각 전까지는 서브모니터가 나타나면 "메인만" 모드를 다시 적용 (앱 시작·잠자기 직후)
    private var mainOnlyGraceUntil = Date.distantPast
    /// 이 시각 전의 해상도 변화는 macOS가 한 것으로 봄 (모니터 연결·해제, 잠자기 직후).
    /// 그 밖의 변화는 사용자가 시스템 설정 등에서 바꾼 것이므로 선호 해상도로 삼음
    private var systemChangeUntil = Date.distantPast
    private var screensAsleep = false
    private var adoptWork: DispatchWorkItem?

    private func markSystemChange() {
        systemChangeUntil = Date().addingTimeInterval(8)
        adoptWork?.cancel()
    }

    /// 해상도 변화를 2초 뒤 선호값으로 반영. 그 사이 모니터 연결이 바뀌거나 잠들면 반영하지 않음
    /// (macOS가 연결 변화보다 해상도 변경을 먼저 알리는 경우 대비)
    private func scheduleAdoption() {
        adoptWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.screensAsleep, Date() >= self.systemChangeUntil else { return }
            Resolution.shared.adoptCurrent()
        }
        adoptWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private var ensureWork: DispatchWorkItem?

    /// 가상 HiDPI 상태를 맞춤 (붙이기·떼기·미러 복구). 화면 구성이 자주 바뀌므로 마지막 변화 뒤 한 번만,
    /// 해상도·위치 복원이 끝난 뒤에 실행. 잠든 동안엔 하지 않음 (깨어날 때 다시 예약됨)
    private func scheduleEnsureHiDPI(after delay: TimeInterval) {
        ensureWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.screensAsleep else { return }
            if self.dm.pendingRestores > 0 { self.scheduleEnsureHiDPI(after: 0.5); return }
            self.hidpi.ensure(physical: self.sub.resolveID(), wanted: self.hidpi.isEnabled && !self.sub.wantsMainOnly)
            self.updateIcon()
        }
        ensureWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reapplyMainOnlyIfNeeded() {
        guard sub.wantsMainOnly, sub.isActive else { return }
        applyWantedMode()
    }

    @objc private func screensChanged() {
        // 새로 나타난 모니터(케이블 재연결, 전원 켬 등)는 선호 해상도로 맞춤
        let now = Set(dm.activeDisplayIDs())
        if now != knownActive { markSystemChange() }
        if !now.subtracting(knownActive).isEmpty {
            sub.autoChooseIfNeeded() // 첫 실행 때 서브가 늦게 붙은 경우
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Resolution.shared.enforceAll() }
            scheduleHiDPIOffer(after: 4) // 새 모니터(또는 다른 포트로 연결돼 ID가 바뀐 모니터)에 HiDPI가 없으면 설치 제안
            if Date() < mainOnlyGraceUntil {
                // 해상도 맞춤이 먼저 끝나도록 조금 더 기다렸다가 끔
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.reapplyMainOnlyIfNeeded() }
            }
        }
        knownActive = now
        if !screensAsleep && Date() >= systemChangeUntil { scheduleAdoption() }
        if !screensAsleep { scheduleEnsureHiDPI(after: 1.5) }
        updateIcon()
    }

    @objc private func willSleep() {
        screensAsleep = true
        adoptWork?.cancel()
        ensureWork?.cancel()
    }

    @objc private func didWake() {
        screensAsleep = false
        markSystemChange()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Resolution.shared.enforceAll() }
        scheduleEnsureHiDPI(after: 2.5)
        // 잠자기 후 macOS가 서브모니터를 다시 살려놓는 경우 대비 (늦게 살아나도 잡도록 잠시 지켜봄)
        if sub.wantsMainOnly { mainOnlyGraceUntil = Date().addingTimeInterval(10) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.reapplyMainOnlyIfNeeded() }
    }

    // MARK: - HiDPI 설정 파일 (오버라이드)

    private var offerWork: DispatchWorkItem?
    private var offeredThisSession = Set<String>()
    private var installingHiDPI = false

    private static func overrideKey(_ id: CGDirectDisplayID) -> String {
        "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))"
    }

    private var neverOfferHiDPI: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "hidpi.neverOffer") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "hidpi.neverOffer") }
    }

    private func scheduleHiDPIOffer(after delay: TimeInterval) {
        offerWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.offerHiDPIIfNeeded() }
        offerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// HiDPI가 없는 모니터가 보이면 설정 파일 설치를 물어봄 (모니터·포트마다 한 번, 앱 실행마다 다시)
    private func offerHiDPIIfNeeded() {
        guard !installingHiDPI, !screensAsleep else { return }
        let candidates = HiDPIOverride.displaysNeedingHiDPI().filter {
            let k = Self.overrideKey($0)
            return !HiDPIOverride.isInstalled(for: $0) && !offeredThisSession.contains(k) && !neverOfferHiDPI.contains(k)
        }
        guard let id = candidates.first else { return }
        offeredThisSession.insert(Self.overrideKey(id))

        let name = DisplayManager.name(for: id)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "\(name)에 HiDPI 해상도가 없습니다"
        alert.informativeText = """
        이 모니터용 HiDPI 설정 파일을 설치하면 2048×1152 HiDPI처럼 선명한 해상도를 쓸 수 있습니다. \
        설치에는 관리자 암호가 필요하고, 설치 후 모니터를 잠깐 껐다 켭니다.
        """
        alert.addButton(withTitle: "설치")
        alert.addButton(withTitle: "나중에")
        alert.addButton(withTitle: "이 모니터는 묻지 않음")
        switch alert.runModal() {
        case .alertFirstButtonReturn: installHiDPI(for: id)
        case .alertThirdButtonReturn: neverOfferHiDPI.insert(Self.overrideKey(id))
        default: break
        }
    }

    /// 설정 파일 설치 → 모니터 다시 연결 → 기본 HiDPI 해상도 적용
    private func installHiDPI(for id: CGDirectDisplayID) {
        guard !installingHiDPI else { return }
        if HiDPIOverride.isInstalled(for: id) { reconnectAndApplyHiDPI(id); return }
        installingHiDPI = true
        HiDPIOverride.install(for: id, displayName: DisplayManager.name(for: id)) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.reconnectAndApplyHiDPI(id)
            case .failure(.cancelled):
                self.installingHiDPI = false
            case let .failure(error):
                self.installingHiDPI = false
                self.showError("HiDPI 설정 파일 \(error)")
            }
        }
    }

    private func reconnectAndApplyHiDPI(_ id: CGDirectDisplayID) {
        installingHiDPI = true
        markSystemChange()
        dm.reconnect(id) { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.installingHiDPI = false
                self.showError("설정 파일은 설치했습니다. 켜진 화면이 이 모니터뿐이라 자동으로 다시 연결할 수 없으니, 케이블을 뺐다 꽂아 주세요.")
                return
            }
            // 다시 붙은 직후엔 모드 목록이 덜 채워졌을 수 있어 잠시 기다림
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.installingHiDPI = false
                self.markSystemChange()
                guard HiDPIOverride.hasUsableHiDPI(id), let mode = HiDPIOverride.defaultHiDPIMode(for: id) else {
                    self.showError("설정 파일을 넣고 다시 연결했지만 HiDPI 해상도가 생기지 않았습니다. 메뉴의 \"HiDPI 가상 디스플레이\"를 켜면 미러링 방식으로 HiDPI를 쓸 수 있습니다.")
                    return
                }
                if !Resolution.shared.choose(ResolutionOption(mode: mode), on: id) {
                    self.showError("HiDPI 해상도 적용 실패: \(ResolutionOption(mode: mode).title)")
                }
                self.updateIcon()
            }
        }
    }

    @objc private func menuInstallHiDPI(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        installHiDPI(for: num.uint32Value)
    }

    // MARK: - 메뉴

    private func updateIcon() {
        let mainOnly = !sub.isActive
        let symbol = mainOnly ? "display" : "display.2"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: mainOnly ? "메인만" : "듀얼")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.toolTip = mainOnly ? "MonitorSwitch: 메인만" : "MonitorSwitch: 듀얼"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let active = sub.isActive

        let header = NSMenuItem(title: active ? "현재: 듀얼 모니터" : "현재: 메인만 (\(sub.name) 꺼짐)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if !dm.isAvailable {
            let warn = NSMenuItem(title: "⚠︎ 디스플레이 제어 API 없음", action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)
        }
        for id in HiDPIOverride.displaysNeedingHiDPI() {
            let name = DisplayManager.name(for: id)
            let title = HiDPIOverride.isInstalled(for: id)
                ? "⚠︎ HiDPI 적용하려면 다시 연결 – \(name)"
                : "⚠︎ HiDPI 설정 설치… – \(name)"
            let mi = item(title, #selector(menuInstallHiDPI(_:)))
            mi.representedObject = NSNumber(value: id)
            menu.addItem(mi)
        }
        menu.addItem(.separator())

        menu.addItem(item(active ? "메인만 쓰기" : "듀얼로 전환", #selector(menuToggle), key: "m"))
        menu.addItem(item("지금 화면 끄기", #selector(menuSleep), key: "l"))

        menu.addItem(.separator())

        for d in dm.onlineDisplays() where d.isActive {
            let res = NSMenuItem(title: "해상도 – \(d.name)", action: nil, keyEquivalent: "")
            let resMenu = NSMenu()
            for opt in Resolution.shared.options(for: d.id) {
                let mi = NSMenuItem(title: opt.title, action: #selector(menuResolution(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = ResolutionChoice(id: d.id, option: opt)
                mi.state = Resolution.shared.isCurrent(opt, on: d.id) ? .on : .off
                resMenu.addItem(mi)
            }
            res.submenu = resMenu
            menu.addItem(res)
        }

        menu.addItem(.separator())

        let pick = NSMenuItem(title: "서브모니터 지정", action: nil, keyEquivalent: "")
        let pickMenu = NSMenu()
        let currentID = sub.resolveID()
        for d in dm.onlineDisplays() where !VirtualHiDPI.isVirtual(d.id)
            && (d.isActive || CGDisplayMirrorsDisplay(d.id) != kCGNullDirectDisplay) {
            let name = d.isActive ? d.name : sub.name
            let title = name + (d.isMain ? "  (주 디스플레이)" : "")
            // 주 디스플레이는 서브로 쓸 수 없으므로 흐리게 표시만 함
            let mi = NSMenuItem(title: title, action: d.isMain ? nil : #selector(menuChoose(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = NSNumber(value: d.id)
            mi.state = d.id == currentID ? .on : .off
            pickMenu.addItem(mi)
        }
        if !active {
            let mi = NSMenuItem(title: "\(sub.name) (꺼짐)", action: nil, keyEquivalent: "")
            mi.state = .on
            mi.isEnabled = false
            pickMenu.addItem(mi)
        }
        pick.submenu = pickMenu
        menu.addItem(pick)

        let hidpiItem = item("HiDPI 가상 디스플레이 (\(sub.name))", #selector(menuHiDPI))
        hidpiItem.state = hidpi.isEnabled ? .on : .off
        hidpiItem.toolTip = "해상도 2배 가상 디스플레이를 만들고 서브모니터를 그 미러로 씀. 앱을 종료하면 원래 해상도로 돌아감"
        menu.addItem(hidpiItem)

        let login = item("로그인 시 자동 실행", #selector(menuLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(item("모든 디스플레이 다시 켜기", #selector(menuRestore), key: "r"))
        menu.addItem(.separator())
        menu.addItem(item("종료", #selector(menuQuit)))
    }

    private func item(_ title: String, _ action: Selector, key: String? = nil) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key ?? "")
        mi.target = self
        if key != nil { mi.keyEquivalentModifierMask = [.control, .option, .command] }
        return mi
    }

    @objc private func menuToggle() { toggleMode() }
    @objc private func menuSleep() { sleepDisplays() }
    @objc private func menuRestore() { emergencyRestore() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    @objc private func menuResolution(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? ResolutionChoice else { return }
        if !Resolution.shared.choose(choice.option, on: choice.id) {
            showError("해상도 변경 실패: \(choice.option.title)")
        }
    }

    @objc private func menuChoose(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber,
              let d = dm.onlineDisplays().first(where: { $0.id == num.uint32Value }) else { return }
        markSystemChange() // 이전 서브가 다시 켜지면서 생기는 해상도 변화는 선호값으로 삼지 않음
        do { try sub.switchTo(d) } catch { showError("\(error)") }
        scheduleEnsureHiDPI(after: 0) // 이전 서브에 붙어 있던 가상 디스플레이를 새 서브로 옮김
        updateIcon()
    }

    @objc private func menuHiDPI() {
        hidpi.isEnabled.toggle()
        scheduleEnsureHiDPI(after: 0)
    }

    @objc private func menuLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showError("자동 실행 설정 실패: \(error.localizedDescription)")
        }
    }

    private func showError(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "MonitorSwitch"
        alert.informativeText = message
        alert.runModal()
    }
}
