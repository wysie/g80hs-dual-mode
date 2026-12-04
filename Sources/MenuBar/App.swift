import AppKit
import CoreGraphics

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

@MainActor
private final class MenuBarController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let status = NSMenuItem(title: "Checking Odyssey G80HS…", action: nil, keyEquivalent: "")
    private lazy var modeItems: [(mode: DualMode, item: NSMenuItem)] = DualMode.allCases.map { mode in
        let entry = command("", #selector(switchDisplayMode(_:)))
        entry.representedObject = mode
        return (mode, entry)
    }
    private lazy var refreshRates = makeRefreshRateMenu()
    private lazy var quit = command("Quit Odyssey Dual Mode", #selector(quitApp), key: "q")
    private var busy = false
    private var currentDisplay: DisplayStatus?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.title = "G80HS"
        item.button?.toolTip = "Odyssey G80HS Dual Mode"
        menu.autoenablesItems = false
        menu.delegate = self
        for entry in [status, .separator()] + modeItems.map(\.item) + [refreshRates, .separator(), quit] {
            menu.addItem(entry)
        }
        updateModeItems()
        item.menu = menu
        refresh()
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    private func command(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.target = self
        return entry
    }

    private func preferenceKey(_ mode: DualMode) -> String { "RefreshRate-\(mode.label)" }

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
        let stored = UserDefaults.standard.integer(forKey: preferenceKey(mode))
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
        guard let choice = sender.representedObject as? RefreshRateChoice,
              availableRates(for: choice.mode).contains(choice.rate) else { return }
        UserDefaults.standard.set(choice.rate, forKey: preferenceKey(choice.mode))
        updateModeItems()
    }

    private func updateModeItems() {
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

    private func refresh() {
        guard !busy else { return }
        readOrSwitch(nil)
    }

    @objc private func switchDisplayMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? DualMode else { return }
        readOrSwitch(mode)
    }
    @objc private func quitApp() { NSApp.terminate(nil) }

    private func readOrSwitch(_ target: DualMode?) {
        guard !busy else { return }
        busy = true
        for (_, entry) in modeItems { entry.isEnabled = false }
        let selection = target.map { ($0, preferredRate(for: $0)) }
        if let (target, rate) = selection {
            status.title = "Switching to \(target.title) at \(rate) Hz…"
            quit.isEnabled = false
            refreshRates.isEnabled = false
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result<(DisplayStatus, String?), Error> {
                if let (target, rate) = selection {
                    return try withMonitorAccess {
                        let (monitor, warning) = try switchMode(target, monitor: Monitor.find(), refreshRate: rate)
                        return (try DisplayStatus(monitor: monitor), warning)
                    }
                }
                return try withMonitorAccess { (try DisplayStatus(monitor: Monitor.find()), nil) }
            }
            DispatchQueue.main.async { [weak self] in self?.finish(result, showError: target != nil) }
        }
    }

    private func finish(_ result: Result<(DisplayStatus, String?), Error>, showError: Bool) {
        busy = false
        quit.isEnabled = true
        refreshRates.isEnabled = true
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
        refreshRates.isEnabled = false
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
