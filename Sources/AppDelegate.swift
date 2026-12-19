import AppKit
import Carbon
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let sub = SubMonitor.shared
    private let dm = DisplayManager.shared
    private let hidpi = VirtualHiDPI.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        sub.autoChooseIfNeeded()
        Resolution.shared.adoptCurrentIfNone()
        knownActive = Set(dm.activeDisplayIDs())
        markSystemChange() // 로그인 직후엔 macOS가 아직 해상도를 정리 중일 수 있음

        HotKeys.shared.register(keyCode: kVK_ANSI_M) { [weak self] in self?.toggleMode() }
        HotKeys.shared.register(keyCode: kVK_ANSI_P) { [weak self] in self?.makeCursorDisplayMain() }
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
        WallpaperCache.shared.preload() // 메뉴 배치도에 쓸 배경화면 축소본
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
            let wantedOff = sub.wantsMainOnly
            sub.wantsMainOnly = sub.isActive == false
            showAlert(wantedOff ? "디스플레이를 끄지 못했습니다" : "디스플레이를 켜지 못했습니다", "\(error)")
        }
        updateIcon()
    }

    /// 커서가 있는 모니터를 주 디스플레이로 (이미 주 디스플레이면 다음 모니터로)
    private func makeCursorDisplayMain() {
        guard let target = dm.displayToMakeMain() else { NSSound.beep(); return }
        setMain(target)
    }

    private func setMain(_ id: CGDirectDisplayID) {
        markSystemChange()
        do { try dm.setMain(id) } catch { showAlert("주 디스플레이를 바꾸지 못했습니다", "\(error)") }
        updateIcon()
    }

    /// 메뉴의 "끄기": 그 모니터를 ⌃⌥⌘M으로 끄고 켤 모니터로 삼고 끔 (한 번에 한 대만 꺼 둘 수 있음)
    private func turnOff(_ id: CGDirectDisplayID) {
        guard let d = dm.onlineDisplays().first(where: { $0.id == id }) else { return }
        markSystemChange()
        do { try sub.switchTo(d) } catch { showAlert("디스플레이를 끄지 못했습니다", "\(error)"); updateIcon(); return }
        sub.wantsMainOnly = true
        applyWantedMode()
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
        if !errors.isEmpty { showAlert("일부 디스플레이를 다시 켜지 못했습니다", errors.joined(separator: "\n")) }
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
        WallpaperCache.shared.preload()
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
        HiDPI 설정 파일을 설치하면 2048×1152 HiDPI처럼 선명한 해상도를 쓸 수 있습니다. \
        설치하려면 관리자 암호가 필요하며, 설치가 끝나면 이 디스플레이를 잠깐 껐다 켭니다.
        """
        alert.addButton(withTitle: "설치")
        alert.addButton(withTitle: "나중에")
        alert.addButton(withTitle: "다시 묻지 않음")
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
                self.showAlert("HiDPI 설정 파일을 설치하지 못했습니다", "\(error)")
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
                self.showAlert("케이블을 다시 연결해 주세요",
                               "HiDPI 설정 파일은 설치했습니다. 켜진 디스플레이가 이것 하나뿐이라 자동으로 다시 연결할 수 없습니다. 케이블을 뺐다 꽂으면 적용됩니다.")
                return
            }
            // 다시 붙은 직후엔 모드 목록이 덜 채워졌을 수 있어 잠시 기다림
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.installingHiDPI = false
                self.markSystemChange()
                guard HiDPIOverride.hasUsableHiDPI(id), let mode = HiDPIOverride.defaultHiDPIMode(for: id) else {
                    self.showAlert("HiDPI 해상도가 생기지 않았습니다",
                                   "설정 파일을 넣고 다시 연결했지만 HiDPI 해상도가 보이지 않습니다. 메뉴에서 \"HiDPI 가상 디스플레이\"를 켜면 미러링 방식으로 HiDPI를 쓸 수 있습니다.")
                    return
                }
                if !Resolution.shared.choose(ResolutionOption(mode: mode), on: id) {
                    self.showAlert("HiDPI 해상도를 적용하지 못했습니다", ResolutionOption(mode: mode).title)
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
        let tiles = DisplayTiles.current()
        let image = StatusIcon.image(for: tiles)
        var parts: [String] = []
        if let main = tiles.first(where: { $0.isOn && $0.isMain }) { parts.append("주 디스플레이: \(main.name)") }
        if let off = tiles.first(where: { !$0.isOn }) { parts.append("\(off.name) 꺼짐") }
        let status = parts.joined(separator: " · ")
        image?.accessibilityDescription = "MonitorSwitch, " + status
        statusItem.button?.image = image
        statusItem.button?.toolTip = "MonitorSwitch\n" + status
    }

    private func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    /// macOS 14.4부터 메뉴 항목 아래에 작은 설명 줄을 붙일 수 있음. 그 전에는 툴팁으로
    private func setSubtitle(_ item: NSMenuItem, _ text: String) {
        if #available(macOS 14.4, *) { item.subtitle = text } else { item.toolTip = text }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let tiles = DisplayTiles.current()
        let onCount = tiles.filter(\.isOn).count
        let subOn = sub.isActive

        // 1. 배치도: 보고 바로 클릭해서 주 디스플레이를 바꿈
        let mapItem = NSMenuItem()
        mapItem.view = DisplayMapView(tiles: tiles) { [weak self] tile in self?.selectTile(tile) }
        menu.addItem(mapItem)
        menu.addItem(.separator())

        // 2. 자주 쓰는 동작 (단축키와 같음)
        let swap = item("주 디스플레이 바꾸기", #selector(menuCursorMain), key: "p")
        setSubtitle(swap, "커서가 있는 화면으로 바꿉니다")
        swap.image = symbol("rectangle.2.swap")
        if onCount < 2 { swap.action = nil }
        menu.addItem(swap)

        let toggle = item(subOn ? "\(sub.name) 끄기" : "\(sub.name) 켜기", #selector(menuToggle), key: "m")
        if subOn && onCount < 2 { toggle.action = nil } // 켜진 디스플레이가 하나뿐이면 끌 수 없음
        toggle.image = symbol("power")
        menu.addItem(toggle)

        let sleep = item("디스플레이 잠자기", #selector(menuSleep), key: "l")
        setSubtitle(sleep, "마우스나 키보드를 쓰면 다시 켜집니다")
        sleep.image = symbol("moon")
        menu.addItem(sleep)

        // 3. 디스플레이별 설정
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "디스플레이"))
        for tile in tiles { menu.addItem(displayItem(tile, canTurnOff: onCount > 1)) }

        // 4. 알림이 필요한 것 (있을 때만)
        var warnings: [NSMenuItem] = []
        if !dm.isAvailable {
            let warn = NSMenuItem(title: "디스플레이를 끄고 켤 수 없음", action: nil, keyEquivalent: "")
            setSubtitle(warn, "macOS 업데이트로 내부 기능이 바뀌었을 수 있습니다")
            warn.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "경고")
            warnings.append(warn)
        }
        for id in HiDPIOverride.displaysNeedingHiDPI() {
            let name = DisplayManager.name(for: id)
            let installed = HiDPIOverride.isInstalled(for: id)
            let mi = item(installed ? "HiDPI 적용하기" : "HiDPI 설정 설치…", #selector(menuInstallHiDPI(_:)))
            setSubtitle(mi, installed ? "\(name) · 다시 연결해서 적용합니다" : "\(name)에 선명한 HiDPI 해상도가 없습니다")
            mi.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "경고")
            mi.representedObject = NSNumber(value: id)
            warnings.append(mi)
        }
        if !warnings.isEmpty {
            menu.addItem(.separator())
            warnings.forEach(menu.addItem)
        }

        // 5. 앱 설정
        menu.addItem(.separator())
        let hidpiItem = item("HiDPI 가상 디스플레이", #selector(menuHiDPI))
        hidpiItem.state = hidpi.isEnabled ? .on : .off
        setSubtitle(hidpiItem, "\(sub.name)에 미러링 방식으로 적용")
        hidpiItem.toolTip = "해상도 2배 가상 디스플레이를 만들고 그 화면을 미러링합니다. HiDPI 설정 파일이 안 먹히는 모니터용이며, 앱을 종료하면 원래대로 돌아갑니다."
        menu.addItem(hidpiItem)

        let login = item("로그인 시 열기", #selector(menuLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        let restore = item("모든 디스플레이 다시 켜기", #selector(menuRestore), key: "r")
        setSubtitle(restore, "화면이 돌아오지 않을 때 기본 상태로 되돌립니다")
        restore.image = symbol("arrow.counterclockwise")
        menu.addItem(restore)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "MonitorSwitch 종료", action: #selector(menuQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    /// 디스플레이 하나의 항목과 하위 메뉴 (주 디스플레이로 설정 / 끄기 / 해상도 / ⌃⌥⌘M 대상)
    private func displayItem(_ tile: DisplayTile, canTurnOff: Bool) -> NSMenuItem {
        let entry = NSMenuItem(title: tile.name, action: nil, keyEquivalent: "")
        entry.image = symbol(tile.isOn ? "display" : "power")
        setSubtitle(entry, tile.summary)
        let sm = NSMenu()

        guard tile.isOn else {
            sm.addItem(item("켜기", #selector(menuToggle)))
            entry.submenu = sm
            return entry
        }
        let ref = DisplayRef(shown: tile.id, physical: tile.physical)

        let mainItem = NSMenuItem(title: "주 디스플레이로 설정", action: tile.isMain ? nil : #selector(menuSetMain(_:)), keyEquivalent: "")
        mainItem.target = self
        mainItem.representedObject = ref
        mainItem.state = tile.isMain ? .on : .off
        mainItem.image = symbol("menubar.rectangle")
        sm.addItem(mainItem)

        let offItem = NSMenuItem(title: "끄기", action: canTurnOff && tile.physical != nil ? #selector(menuTurnOff(_:)) : nil, keyEquivalent: "")
        offItem.target = self
        offItem.representedObject = ref
        offItem.image = symbol("power")
        sm.addItem(offItem)

        sm.addItem(.separator())
        sm.addItem(.sectionHeader(title: "해상도"))
        for opt in Resolution.shared.options(for: tile.id) {
            let mi = NSMenuItem(title: opt.title, action: #selector(menuResolution(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = ResolutionChoice(id: tile.id, option: opt)
            mi.state = Resolution.shared.isCurrent(opt, on: tile.id) ? .on : .off
            sm.addItem(mi)
        }

        sm.addItem(.separator())
        let pickItem = NSMenuItem(title: "⌃⌥⌘M으로 끄고 켜기", action: tile.physical == nil ? nil : #selector(menuChoose(_:)), keyEquivalent: "")
        pickItem.target = self
        pickItem.representedObject = ref
        pickItem.state = tile.physical != nil && tile.physical == sub.resolveID() ? .on : .off
        setSubtitle(pickItem, "단축키로 끄고 켤 디스플레이로 지정")
        pickItem.image = symbol("keyboard")
        sm.addItem(pickItem)

        entry.submenu = sm
        return entry
    }

    /// 배치도에서 클릭: 꺼진 디스플레이는 켜고, 켜진 디스플레이는 주 디스플레이로
    private func selectTile(_ tile: DisplayTile) {
        if !tile.isOn {
            if !sub.isActive { toggleMode() }
        } else if !tile.isMain {
            setMain(tile.id)
        }
    }

    /// 메뉴 항목이 가리키는 디스플레이. 가상 HiDPI 디스플레이는 그 미러로 쓰는 실제 모니터를 대신함
    private final class DisplayRef: NSObject {
        let shown: CGDirectDisplayID   // 화면에 보이는 디스플레이 (주 디스플레이·해상도 대상)
        let physical: CGDirectDisplayID? // 실제 모니터 (끄기·⌃⌥⌘M 대상 지정)
        init(shown: CGDirectDisplayID, physical: CGDirectDisplayID?) { self.shown = shown; self.physical = physical }
    }

    private func item(_ title: String, _ action: Selector, key: String? = nil) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key ?? "")
        mi.target = self
        if key != nil { mi.keyEquivalentModifierMask = [.control, .option, .command] }
        return mi
    }

    @objc private func menuToggle() { toggleMode() }
    @objc private func menuCursorMain() { makeCursorDisplayMain() }

    @objc private func menuSetMain(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? DisplayRef else { return }
        setMain(ref.shown)
    }

    @objc private func menuTurnOff(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? DisplayRef, let physical = ref.physical else { return }
        turnOff(physical)
    }

    @objc private func menuSleep() { sleepDisplays() }
    @objc private func menuRestore() { emergencyRestore() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    @objc private func menuResolution(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? ResolutionChoice else { return }
        if !Resolution.shared.choose(choice.option, on: choice.id) {
            showAlert("해상도를 바꾸지 못했습니다", choice.option.title)
        }
    }

    @objc private func menuChoose(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? DisplayRef, let physical = ref.physical,
              let d = dm.onlineDisplays().first(where: { $0.id == physical }) else { return }
        markSystemChange() // 이전 대상이 다시 켜지면서 생기는 해상도 변화는 선호값으로 삼지 않음
        do { try sub.switchTo(d) } catch { showAlert("⌃⌥⌘M 대상을 바꾸지 못했습니다", "\(error)") }
        scheduleEnsureHiDPI(after: 0) // 이전 대상에 붙어 있던 가상 디스플레이를 새 대상으로 옮김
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
            showAlert("로그인 시 열기를 설정하지 못했습니다", error.localizedDescription)
        }
    }

    private func showAlert(_ title: String, _ detail: String = "") {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }
}
