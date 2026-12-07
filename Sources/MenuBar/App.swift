import AppKit
import CoreGraphics
import ServiceManagement

private struct DisplayStatus: Sendable {
    let mode: DualMode
    let serial: UInt32
    let refreshRate: Double
    let resolution: DisplayResolution
    let availableRates: [Int]

    init(monitor: Monitor) throws {
        guard let mode = monitor.mode, let id = monitor.displayID,
              let displayMode = CGDisplayCopyDisplayMode(id) else {
            throw ProbeError("The G80HS is waiting for a display signal.")
        }
        self.mode = mode
        serial = monitor.serial
        refreshRate = displayMode.refreshRate
        let scale = displayMode.displayResolution
        resolution = scale
        let rates = availableDisplayModes(on: id)
            .filter { $0.displayResolution == scale && $0.isUsableForDesktopGUI() }
            .map(\.refreshRate)
        availableRates = mode.refreshRateChoices(available: rates + [displayMode.refreshRate])
    }

    var title: String {
        let rate = refreshRate > 0 ? "at \(Int(refreshRate.rounded())) Hz" : "· Variable refresh"
        return "\(mode.title) \(rate) · Looks like \(resolution.title)"
    }
}

private struct RefreshRateChoice {
    let mode: DualMode
    let rate: Int
}

private struct MonitorChoice: Equatable, Sendable {
    let serial: UInt32
    let title: String
    let selectable: Bool
}

private struct DisplayDiscovery: Sendable {
    let choices: [MonitorChoice]
    let selected: Result<DisplayStatus, Error>?

    init(preferred: UInt32?) throws {
        let monitors = try Monitor.connected()
        let selection = MonitorSelection(serials: monitors.map(\.serial))
        let locations = monitors.map { monitor in
            (monitor: monitor, displayID: monitor.displayID)
        }.sorted {
            let left = $0.displayID.map(CGDisplayBounds)?.origin
            let right = $1.displayID.map(CGDisplayBounds)?.origin
            let leftX = left?.x ?? .infinity, rightX = right?.x ?? .infinity
            let leftY = left?.y ?? .infinity, rightY = right?.y ?? .infinity
            if leftX != rightX { return leftX < rightX }
            if leftY != rightY { return leftY < rightY }
            return $0.monitor.serial < $1.monitor.serial
        }
        choices = locations.enumerated().map { index, location in
            let serial = location.monitor.serial
            let main = location.displayID == CGMainDisplayID() ? " · Main" : ""
            return MonitorChoice(serial: serial, title: "G80HS \(index + 1)\(main) · \(serial)",
                                 selectable: selection.canSelect(serial))
        }
        selected = selection.selectedSerial(preferred: preferred).flatMap { serial in
            monitors.first { $0.serial == serial }.map { monitor in Result { try DisplayStatus(monitor: monitor) } }
        }
    }
}

@MainActor
private final class MenuBarController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let status = NSMenuItem(title: "Checking Odyssey G80HS…", action: nil, keyEquivalent: "")
    private let loginService = SMAppService.mainApp
    private lazy var modeItems: [(mode: DualMode, item: NSMenuItem)] = DualMode.allCases.map { mode in
        let entry = command("", #selector(switchDisplayMode(_:)))
        entry.representedObject = mode
        return (mode, entry)
    }
    private lazy var refreshRates = makeRefreshRateMenu()
    private lazy var monitorPicker: NSMenuItem = {
        let entry = NSMenuItem(title: "Monitor", action: nil, keyEquivalent: "")
        entry.submenu = NSMenu()
        entry.submenu?.autoenablesItems = false
        return entry
    }()
    private lazy var launchAtLogin = command("Launch at Login", #selector(toggleLaunchAtLogin))
    private lazy var loginItemsSettings = command("Open Login Items Settings…", #selector(openLoginItemsSettings))
    private lazy var quit = command("Quit Odyssey Dual Mode", #selector(quitApp), key: "q")
    private var busy = false
    private var currentDisplay: DisplayStatus?
    private var connectedDisplays: [MonitorChoice] = []
    private var preferredSerial: UInt32? {
        UserDefaults.standard.object(forKey: "SelectedMonitorSerial") as? UInt32
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.title = "G80HS"
        item.button?.toolTip = "Odyssey G80HS Dual Mode"
        menu.autoenablesItems = false
        menu.delegate = self
        let preferences = [refreshRates, .separator(), launchAtLogin, loginItemsSettings, quit]
        for entry in [status, monitorPicker, .separator()] + modeItems.map(\.item) + preferences {
            menu.addItem(entry)
        }
        updateLoginItems()
        updateModeItems()
        item.menu = menu
        refresh()
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateLoginItems()
        refresh()
    }

    private func command(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.target = self
        return entry
    }

    private func updateLoginItems() {
        let status = loginService.status
        let needsApproval = status == .requiresApproval
        launchAtLogin.title = needsApproval ? "Launch at Login (Approval Needed)" : "Launch at Login"
        launchAtLogin.state = needsApproval ? .mixed : (status == .enabled ? .on : .off)
        loginItemsSettings.isHidden = !needsApproval
    }

    @objc private func toggleLaunchAtLogin() {
        let status = loginService.status
        let shouldDisable = status == .enabled || status == .requiresApproval
        defer { updateLoginItems() }

        do {
            if shouldDisable {
                try loginService.unregister()
            } else {
                try loginService.register()
            }
        } catch {
            // macOS may report denied consent even though registration now awaits approval.
            if !shouldDisable && loginService.status == .requiresApproval { return }
            let alert = NSAlert()
            alert.messageText = "Couldn’t update Launch at Login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    private func preferenceKey(_ mode: DualMode, serial: UInt32) -> String { "RefreshRate-\(serial)-\(mode.label)" }

    private func availableRatesKey(_ mode: DualMode, serial: UInt32) -> String {
        "AvailableRates-\(serial)-\(mode.label)"
    }

    private func availableRates(for mode: DualMode) -> [Int] {
        guard let display = currentDisplay else { return [mode.defaultRefreshRate] }
        if display.mode == mode { return display.availableRates }
        let cached = UserDefaults.standard.array(forKey: availableRatesKey(mode, serial: display.serial)) as? [Int]
        return cached ?? [mode.defaultRefreshRate]
    }

    private func preferredRate(for mode: DualMode) -> Int {
        let defaults = UserDefaults.standard
        let monitorRate = currentDisplay.map { defaults.integer(forKey: preferenceKey(mode, serial: $0.serial)) } ?? 0
        let stored = monitorRate == 0 ? defaults.integer(forKey: "RefreshRate-\(mode.label)") : monitorRate
        let available = availableRates(for: mode)
        if available.contains(stored) { return stored }
        if available.contains(mode.defaultRefreshRate) { return mode.defaultRefreshRate }
        return available.last ?? mode.defaultRefreshRate
    }

    private func makeRefreshRateMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Refresh Rates", action: nil, keyEquivalent: "")
        item.submenu = NSMenu()
        for mode in DualMode.allCases {
            let profile = NSMenuItem(title: mode.title, action: nil, keyEquivalent: "")
            profile.representedObject = mode
            profile.submenu = NSMenu()
            item.submenu?.addItem(profile)
        }
        return item
    }

    @objc private func setPreferredRate(_ sender: NSMenuItem) {
        guard let display = currentDisplay, let choice = sender.representedObject as? RefreshRateChoice,
              availableRates(for: choice.mode).contains(choice.rate) else { return }
        UserDefaults.standard.set(choice.rate, forKey: preferenceKey(choice.mode, serial: display.serial))
        updateModeItems()
    }

    private func updateModeItems() {
        updateMonitorPicker()
        refreshRates.isEnabled = !busy && currentDisplay != nil
        for (mode, entry) in modeItems {
            let rate = preferredRate(for: mode)
            entry.title = "Switch to \(mode.title) at \(rate) Hz"
            entry.state = currentDisplay?.mode == mode ? .on : .off
            entry.isEnabled = !busy && currentDisplay.map {
                $0.mode != mode || abs($0.refreshRate - Double(rate)) >= 0.5
            } == true
        }
        for profile in refreshRates.submenu?.items ?? [] {
            guard let mode = profile.representedObject as? DualMode, let choices = profile.submenu else { continue }
            let rates = availableRates(for: mode)
            let shownRates = choices.items.compactMap { ($0.representedObject as? RefreshRateChoice)?.rate }
            if shownRates != rates {
                choices.removeAllItems()
                for rate in rates {
                    let option = command("\(rate) Hz", #selector(setPreferredRate(_:)))
                    option.representedObject = RefreshRateChoice(mode: mode, rate: rate)
                    choices.addItem(option)
                }
            }
            profile.isEnabled = !rates.isEmpty
            let preferred = preferredRate(for: mode)
            for option in choices.items {
                guard let choice = option.representedObject as? RefreshRateChoice else { continue }
                option.state = choice.rate == preferred ? .on : .off
            }
        }
    }

    private func updateMonitorPicker() {
        let needsSelection = preferredSerial != nil && currentDisplay == nil
        monitorPicker.isHidden = connectedDisplays.count < 2 && !(needsSelection && !connectedDisplays.isEmpty)
        monitorPicker.isEnabled = !busy
        guard let submenu = monitorPicker.submenu else { return }
        if submenu.items.compactMap({ $0.representedObject as? MonitorChoice }) != connectedDisplays {
            submenu.removeAllItems()
            for choice in connectedDisplays {
                let title = choice.selectable ? choice.title : "\(choice.title) · Serial unavailable or shared"
                let entry = command(title, #selector(selectMonitor(_:)))
                entry.representedObject = choice
                submenu.addItem(entry)
            }
        }
        let selected = currentDisplay?.serial ?? preferredSerial
        for (entry, choice) in zip(submenu.items, connectedDisplays) {
            entry.state = choice.selectable && choice.serial == selected ? .on : .off
            entry.isEnabled = !busy && choice.selectable
        }
    }

    @objc private func selectMonitor(_ sender: NSMenuItem) {
        guard !busy, let choice = sender.representedObject as? MonitorChoice,
              choice.selectable, connectedDisplays.contains(choice) else { return }
        UserDefaults.standard.set(choice.serial, forKey: "SelectedMonitorSerial")
        currentDisplay = nil
        status.title = "Checking selected G80HS…"
        refresh()
    }

    private func refresh() {
        guard !busy else { return }
        busy = true
        updateModeItems()
        let preferred = preferredSerial
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try withMonitorAccess { try DisplayDiscovery(preferred: preferred) } }
            DispatchQueue.main.async { [weak self] in self?.finishDiscovery(result) }
        }
    }

    private func finishDiscovery(_ result: Result<DisplayDiscovery, Error>) {
        switch result {
        case .success(let discovery):
            connectedDisplays = discovery.choices
            if let selected = discovery.selected {
                finish(selected.map { ($0, nil) }, showError: false)
            } else {
                let message = discovery.choices.contains(where: \.selectable)
                    ? (preferredSerial == nil ? "Choose a G80HS to switch" : "Selected G80HS unavailable")
                    : "Connect one G80HS to continue"
                finish(.failure(ProbeError(message)), showError: false)
                status.title = message
            }
        case .failure(let error):
            connectedDisplays = []
            finish(.failure(error), showError: false)
        }
    }

    @objc private func switchDisplayMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? DualMode else { return }
        readOrSwitch(mode)
    }
    @objc private func quitApp() { NSApp.terminate(nil) }

    private func readOrSwitch(_ target: DualMode) {
        guard !busy, let serial = currentDisplay?.serial else { return }
        busy = true
        let rate = preferredRate(for: target)
        status.title = "Switching to \(target.title) at \(rate) Hz…"
        quit.isEnabled = false
        updateModeItems()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result<(DisplayStatus, String?), Error> {
                try withMonitorAccess {
                    let (monitor, warning) = try switchMode(target, monitor: Monitor.find(serial: serial), refreshRate: rate)
                    return (try DisplayStatus(monitor: monitor), warning)
                }
            }
            DispatchQueue.main.async { [weak self] in self?.finish(result, showError: true) }
        }
    }

    private func finish(_ result: Result<(DisplayStatus, String?), Error>, showError: Bool) {
        busy = false
        quit.isEnabled = true
        switch result {
        case .success(let (display, warning)):
            currentDisplay = display
            UserDefaults.standard.set(display.availableRates,
                                      forKey: availableRatesKey(display.mode, serial: display.serial))
            item.button?.title = display.mode == .compact ? "3K 24.5″" : display.mode.title
            status.title = display.title
            status.toolTip = warning
            updateModeItems()
            if let warning {
                let alert = NSAlert()
                alert.messageText = "Using \(display.title)"
                alert.informativeText = warning
                alert.runModal()
            }
        case .failure(let pending as DisplayReconnectPending):
            currentDisplay = nil
            item.button?.title = "G80HS"
            status.title = "Waiting for \(pending.target.title) to reconnect…"
            status.toolTip = pending.localizedDescription
            if showError { followReconnect(pending) }
            updateModeItems()
        case .failure(let error):
            currentDisplay = nil
            item.button?.title = "G80HS"
            status.title = "Display status unavailable"
            status.toolTip = error.localizedDescription
            updateModeItems()
            if showError {
                let alert = NSAlert()
                alert.messageText = "Couldn’t verify the Dual Mode switch"
                alert.informativeText = error.localizedDescription
                alert.runModal()
                refresh()
            }
        }
    }

    private func followReconnect(_ pending: DisplayReconnectPending) {
        busy = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result<(DisplayStatus, String?), Error> {
                try withMonitorAccess { (try DisplayStatus(monitor: waitForLateReconnect(pending)), nil) }
            }
            DispatchQueue.main.async { [weak self] in self?.finish(result, showError: false) }
        }
    }
}

@main
@MainActor
private enum Application {
    static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--status"]) {
            do {
                print(try withMonitorAccess { try DisplayStatus(monitor: Monitor.find()).title })
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }

        let application = NSApplication.shared
        let controller = MenuBarController()
        application.delegate = controller
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(controller) { application.run() }
    }
}
