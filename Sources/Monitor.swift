import CoreGraphics
import CryptoKit
import Foundation
import IOKit
import IOKit.pwr_mgt
import OSLog

private let switchLog = Logger(subsystem: "local.odyssey.G80HSDualMode", category: "DisplaySwitch")

// Apple Silicon IOKit SPI, exported by IOKit but absent from its public headers.
@_silgen_name("IOAVServiceCreateWithService")
private func createAVService(_ allocator: CFAllocator?, _ entry: io_service_t) -> Unmanaged<CFTypeRef>?

@_silgen_name("IOAVServiceCopyEDID")
private func copyEDID(_ service: CFTypeRef, _ edid: inout Unmanaged<CFData>?) -> IOReturn

@_silgen_name("IOAVServiceWriteI2C")
private func sendI2C(_ service: CFTypeRef, _ chip: UInt32, _ address: UInt32,
                     _ bytes: UnsafeRawPointer, _ count: UInt32) -> IOReturn

@_silgen_name("IOAVServiceReadI2C")
private func readI2C(_ service: CFTypeRef, _ chip: UInt32, _ address: UInt32,
                     _ bytes: UnsafeMutableRawPointer, _ count: UInt32) -> IOReturn

struct ProbeError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

struct DisplayReconnectPending: LocalizedError {
    let target: DualMode
    let serial: UInt32
    let previousSignal: TimingReport?

    var errorDescription: String? {
        "The \(target.title) switch was sent. The G80HS may still be reconnecting."
    }
}

private func property(_ entry: io_registry_entry_t, _ name: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, name as CFString, nil, 0)?.takeRetainedValue()
}

private func forEachService(_ className: String, _ visit: (io_service_t) -> Void) throws {
    var iterator: io_iterator_t = 0
    let status = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator)
    guard status == kIOReturnSuccess else {
        throw ProbeError("IOKit enumeration failed for \(className) (\(hexStatus(status))).")
    }
    defer { IOObjectRelease(iterator) }
    while case let entry = IOIteratorNext(iterator), entry != 0 {
        visit(entry)
        IOObjectRelease(entry)
    }
}

private func hexStatus(_ value: IOReturn) -> String {
    String(format: "0x%08X", UInt32(bitPattern: value))
}

struct MonitorSelection {
    let serials: [UInt32]

    func canSelect(_ serial: UInt32) -> Bool {
        (serial != 0 || serials.count == 1) && serials.filter { $0 == serial }.count == 1
    }

    func selectedSerial(preferred: UInt32?) -> UInt32? {
        if let preferred { return canSelect(preferred) ? preferred : nil }
        return serials.count == 1 ? serials.first : nil
    }
}

struct Monitor {
    let service: CFTypeRef
    let edid: [UInt8]

    var vendor: UInt32 { UInt32(edid[8]) << 8 | UInt32(edid[9]) }
    var product: UInt32 { UInt32(edid[11]) << 8 | UInt32(edid[10]) }
    var serial: UInt32 {
        UInt32(edid[12]) | UInt32(edid[13]) << 8 | UInt32(edid[14]) << 16 | UInt32(edid[15]) << 24
    }

    var mode: DualMode? {
        if product == DualMode.native.productID { return .native }
        return mode(for: DDC(service: service).dualModeSelector())
    }

    func mode(for selector: UInt8?) -> DualMode? {
        if product == DualMode.compact.productID && selector == DualMode.compact.rawValue { return .compact }
        return DualMode(product: product)
    }

    var displayID: CGDirectDisplayID? {
        findDisplayID(vendor: vendor, product: product, serial: serial)
    }

    var name: String? {
        for offset in stride(from: 54, through: 108, by: 18) {
            if edid[offset..<(offset + 5)].elementsEqual([0, 0, 0, 0xFC, 0]) {
                let bytes = edid[(offset + 5)..<(offset + 18)].prefix { $0 != 0x0A && $0 != 0 }
                return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    static func connected() throws -> [Monitor] {
        var matches: [Monitor] = []
        var externalCount = 0
        var usableEDIDCount = 0
        try forEachService("DCPAVServiceProxy") { entry in
            guard property(entry, "Location") as? String == "External" else { return }
            externalCount += 1
            guard let service = createAVService(nil, entry)?.takeRetainedValue() else { return }
            var rawEDID: Unmanaged<CFData>?
            let status = copyEDID(service, &rawEDID)
            guard let data = rawEDID?.takeRetainedValue(), status == kIOReturnSuccess else { return }
            let bytes = Array(data as Data)
            guard bytes.count >= 128,
                  bytes.prefix(8).elementsEqual([0, 255, 255, 255, 255, 255, 255, 0]),
                  bytes.prefix(128).reduce(UInt8(0), &+) == 0 else { return }
            usableEDIDCount += 1
            let monitor = Monitor(service: service, edid: bytes)
            if monitor.vendor == 0x4C2D && (DualMode(product: monitor.product) != nil ||
                monitor.name == "Odyssey G80HS") {
                matches.append(monitor)
            }
        }
        if !matches.isEmpty { return matches }
        if externalCount > 0 && usableEDIDCount == 0 {
            throw ProbeError("Could not read the display’s EDID. Wake the G80HS and try again from the Mac’s desktop session.")
        }
        throw ProbeError("No Samsung Odyssey G80HS with an accessible Apple Silicon display service was found.")
    }

    static func find(serial: UInt32? = nil) throws -> Monitor {
        let monitors = try connected()
        let selection = MonitorSelection(serials: monitors.map(\.serial))
        if let selected = selection.selectedSerial(preferred: serial),
           let monitor = monitors.first(where: { $0.serial == selected }) { return monitor }
        if let serial {
            if selection.serials.contains(serial) {
                throw ProbeError("The target G80HS needs a unique serial number when several G80HS displays are connected.")
            }
            throw ProbeError("The selected G80HS is unavailable.")
        }
        throw ProbeError("Multiple G80HS displays found. Choose a monitor before switching.")
    }

    func displayInformation() throws -> [String: Any] {
        var details: [String: Any] = [
            "name": name ?? "Odyssey G80HS",
            "vendor": String(format: "0x%04X", vendor),
            "product": String(format: "0x%04X", product),
            "edidBytes": edid.count,
            "edidSHA256": SHA256.hash(data: edid).map { String(format: "%02x", $0) }.joined(),
        ]

        try forEachService("IOMobileFramebufferShim") { entry in
            guard let attrs = property(entry, "DisplayAttributes") as? [String: Any],
                  let identity = attrs["ProductAttributes"] as? [String: Any],
                  (identity["LegacyManufacturerID"] as? NSNumber)?.uint32Value == vendor,
                  (identity["ProductID"] as? NSNumber)?.uint32Value == product,
                  (identity["SerialNumber"] as? NSNumber)?.uint32Value == serial else { return }
            details["advertisedMaximumHz"] = attrs["MaximumRefreshRate"] as? NSNumber
        }

        if let id = displayID, let mode = CGDisplayCopyDisplayMode(id) {
            details["macOSMode"] = ["renderWidth": mode.pixelWidth, "renderHeight": mode.pixelHeight,
                                    "logicalWidth": mode.width, "logicalHeight": mode.height,
                                    "reportedHz": mode.refreshRate]
        }
        return details
    }
}

private func findDisplayID(vendor: UInt32, product: UInt32, serial: UInt32) -> CGDirectDisplayID? {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
    // Two G80HS units can expose different product IDs while in different layouts.
    let matches = ids.prefix(Int(count)).filter {
        guard CGDisplayVendorNumber($0) == vendor, CGDisplaySerialNumber($0) == serial else { return false }
        let model = CGDisplayModelNumber($0)
        return model == product || DualMode(product: model) != nil
    }
    guard matches.count == 1, let id = matches.first, CGDisplayModelNumber(id) == product else { return nil }
    return id
}

enum DualMode: UInt8, CaseIterable, Sendable {
    case native = 0
    case fullscreen = 1
    case compact = 2

    init?(product: UInt32) {
        // EDID identifies the timing profile. The DDC selector distinguishes the 3K layouts.
        switch product {
        case 0x7C5C: self = .native
        case 0x7C5A: self = .fullscreen
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .native: "6k"
        case .fullscreen: "3k"
        case .compact: "3k-24"
        }
    }

    var title: String {
        switch self {
        case .native: "6K"
        case .fullscreen: "3K"
        case .compact: "3K (24.5″)"
        }
    }

    var productID: UInt32 {
        switch self {
        case .native: 0x7C5C
        case .fullscreen, .compact: 0x7C5A
        }
    }

    var defaultRefreshRate: Int { self == .native ? 120 : 330 }

    var refreshRateChoices: [Int] {
        switch self {
        case .native: [60, 120, 165]
        case .fullscreen, .compact: [60, 120, 240, 330]
        }
    }

    func refreshRateChoices(available: [Double]) -> [Int] {
        refreshRateChoices.filter { rate in available.contains { abs($0 - Double(rate)) < 0.5 } }
    }
}

struct DDC {
    let service: CFTypeRef
    private let chip: UInt32 = 0x37
    private let address: UInt32 = 0x51

    private func send(_ payload: [UInt8]) throws {
        var request = [0x80 | UInt8(payload.count)] + payload
        request.append(request.reduce(0x6E ^ UInt8(address), ^))
        let sent = request.withUnsafeBytes { buffer in
            sendI2C(service, chip, address, buffer.baseAddress!, UInt32(buffer.count))
        }
        guard sent == kIOReturnSuccess else { throw ProbeError("request \(hexStatus(sent))") }
    }

    private func query(_ payload: [UInt8], replyBytes: Int, timingReply: Bool = false) throws -> [UInt8] {
        try send(payload)
        usleep(60_000)
        var reply = [UInt8](repeating: 0, count: replyBytes)
        let received = reply.withUnsafeMutableBytes { buffer in
            readI2C(service, chip, address, buffer.baseAddress!, UInt32(buffer.count))
        }
        guard received == kIOReturnSuccess else { throw ProbeError("reply \(hexStatus(received))") }
        let length = Int(reply[1] & 0x7F) + 3
        // The older VESA timing message uses a literal length byte of 0x06.
        let validLengthByte = timingReply ? reply[1] == 0x06 : reply[1] & 0x80 != 0
        guard reply[0] == 0x6E, validLengthByte, length <= reply.count,
              reply.prefix(length).reduce(0x50, ^) == 0 else {
            throw ProbeError("invalid reply \(reply.map { String(format: "%02X", $0) }.joined(separator: " "))")
        }
        return Array(reply[2..<(length - 1)])
    }

    func timingReport() throws -> TimingReport {
        defer { usleep(60_000) }
        let reply = try query([0x07], replyBytes: 12, timingReply: true)
        guard reply.count == 6, reply[0] == 0x4E else {
            throw ProbeError("unexpected DDC/CI timing reply")
        }
        return TimingReport(status: reply[1],
                            horizontalHz: (Int(reply[2]) << 8 | Int(reply[3])) * 10,
                            verticalHz: Double(Int(reply[4]) << 8 | Int(reply[5])) / 100)
    }

    func setDualMode(_ mode: DualMode) throws {
        // DisplayToolkit encodes Dual Mode as 0x02 followed by the mode number.
        try send([0x03, 0xF0, 0x02, mode.rawValue])
    }

    func dualModeSelector() -> UInt8? {
        Self.decodeDualModeSelector(feature(0xF0)["current"] as? Int)
    }

    static func decodeDualModeSelector(_ status: Int?) -> UInt8? {
        status.map { UInt8(($0 >> 2) & 3) }
    }

    func feature(_ code: UInt8) -> [String: Any] {
        var lastError = ""
        for _ in 0..<3 {
            defer { usleep(60_000) }
            do {
                let reply = try query([0x01, code], replyBytes: 12)
                guard reply.count == 8, reply[0] == 0x02, reply[2] == code else {
                    throw ProbeError(reply.isEmpty ? "monitor busy" : "unexpected VCP reply")
                }
                if reply[1] == 1 { return ["status": "unsupported"] }
                guard reply[1] == 0 else { throw ProbeError("monitor result \(reply[1])") }
                return ["status": "ok", "type": Int(reply[3]),
                        "maximum": Int(reply[4]) << 8 | Int(reply[5]),
                        "current": Int(reply[6]) << 8 | Int(reply[7])]
            } catch {
                lastError = error.localizedDescription
            }
        }
        return ["status": "error", "detail": lastError]
    }

    func capabilities() throws -> String {
        var bytes: [UInt8] = []
        while bytes.count < 2048 {
            let high = UInt8(bytes.count >> 8)
            let low = UInt8(bytes.count & 0xFF)
            let reply = try query([0xF3, high, low], replyBytes: 38)
            guard reply.starts(with: [0xE3, high, low]) else {
                throw ProbeError("unexpected capabilities reply at offset \(bytes.count)")
            }
            let fragment = reply.dropFirst(3)
            bytes.append(contentsOf: fragment.prefix { $0 != 0 })
            if fragment.isEmpty || fragment.contains(0) {
                return String(decoding: bytes, as: UTF8.self)
            }
            usleep(60_000)
        }
        throw ProbeError("capabilities exceeded 2048 bytes")
    }
}

struct TimingReport: Sendable {
    let status: UInt8
    let horizontalHz: Int
    let verticalHz: Double

    var hasSync: Bool { status & 0xC0 == 0 && horizontalHz > 0 && verticalHz > 0 }

    func confirms(refreshRate: Double) -> Bool {
        hasSync && (refreshRate == 0 || abs(verticalHz - refreshRate) < 1)
    }

    func matchesSignal(_ other: TimingReport) -> Bool {
        abs(horizontalHz - other.horizontalHz) <= 10 && abs(verticalHz - other.verticalHz) < 0.1
    }
}

func withMonitorAccess<T>(_ operation: () throws -> T) throws -> T {
    let path = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("g80hs-dual-mode.lock")
    let file = open(path.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard file >= 0 else { throw ProbeError("Could not open the display operation lock.") }
    defer { close(file) }
    guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
        throw ProbeError("Another G80HS operation is in progress.")
    }
    return try operation()
}

private func applyTiming(_ mode: CGDisplayMode, to displayID: CGDirectDisplayID) throws {
    var configuration: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else {
        throw ProbeError("macOS could not start a display configuration.")
    }
    guard CGConfigureDisplayWithDisplayMode(configuration, displayID, mode, nil) == .success else {
        CGCancelDisplayConfiguration(configuration)
        throw ProbeError("macOS refused the requested refresh rate.")
    }
    guard CGCompleteDisplayConfiguration(configuration, .forSession) == .success else {
        throw ProbeError("macOS could not apply the requested refresh rate.")
    }
}

extension CGDisplayMode {
    var displayResolution: DisplayResolution {
        DisplayResolution(width: width, height: height, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    fileprivate var displaySettings: DisplaySettings {
        DisplaySettings(resolution: displayResolution, refreshRate: refreshRate)
    }
}

func availableDisplayModes(on displayID: CGDirectDisplayID) -> [CGDisplayMode] {
    let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
    return CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] ?? []
}

private func modeAtRefreshRate(_ rate: Double, like current: CGDisplayMode,
                               on displayID: CGDirectDisplayID) -> CGDisplayMode? {
    availableDisplayModes(on: displayID).first {
        $0.displaySettings.matches(rate: rate, resolution: current.displayResolution)
    }
}

func switchMode(_ target: DualMode, monitor: Monitor, refreshRate: Int) throws -> (Monitor, warning: String?) {
    guard target.refreshRateChoices.contains(refreshRate) else {
        throw ProbeError("\(refreshRate) Hz is outside the \(target.label.uppercased()) refresh-rate choices.")
    }
    var assertion: IOPMAssertionID = 0
    let assertionResult = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     "Odyssey G80HS Dual Mode switch" as CFString, &assertion)
    defer { if assertionResult == kIOReturnSuccess { IOPMAssertionRelease(assertion) } }

    let preferences = ResolutionPreferences()
    let switched = try switchProfile(target, monitor: monitor, preferences: preferences)
    let resolution = preferences.resolution(for: target, serial: monitor.serial)
    let result = try applyPreferredSettings(refreshRate, resolution: resolution, to: switched, target: target)
    if let id = result.0.displayID, let applied = CGDisplayCopyDisplayMode(id) {
        preferences.recordApplied(applied.displayResolution, for: target, serial: monitor.serial)
    }
    return result
}

private func applyPreferredSettings(_ rate: Int, resolution: DisplayResolution?, to monitor: Monitor,
                                    target: DualMode) throws -> (Monitor, warning: String?) {
    guard let id = monitor.displayID, let working = CGDisplayCopyDisplayMode(id) else {
        throw ProbeError("macOS lost the active display timing before applying the saved settings.")
    }
    let requestedRate = Double(rate)
    let workingSettings = working.displaySettings
    if workingSettings.matches(rate: requestedRate, resolution: resolution ?? workingSettings.resolution) {
        return (monitor, nil)
    }

    let available = availableDisplayModes(on: id)
    let selected = DisplaySettings.preferred(resolution: resolution, rate: requestedRate,
                                             working: workingSettings, available: available.map(\.displaySettings))
    var warnings: [String] = []
    if let resolution, selected.resolution != resolution {
        warnings.append("macOS lists no mode at the saved \(resolution.title) resolution.")
    }
    if abs(selected.refreshRate - requestedRate) >= 0.5 {
        warnings.append("macOS lists no \(rate) Hz mode at this resolution and scaling.")
    }
    let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
    guard !workingSettings.matches(rate: selected.refreshRate, resolution: selected.resolution),
          let desired = available.first(where: { $0.displaySettings == selected }) else {
        return (monitor, warning)
    }

    // A verified working timing gives us a recovery point if the preferred rate loses sync.
    let ddc = DDC(service: monitor.service)
    guard let signal = try? ddc.timingReport(), signal.confirms(refreshRate: working.refreshRate),
          ddc.dualModeSelector() == target.rawValue else {
        return (monitor, "Couldn’t verify the current input signal before applying the saved settings.")
    }

    do {
        try applyTiming(desired, to: id)
        Thread.sleep(forTimeInterval: 6)
        if let synced = waitForSignal(serial: monitor.serial, target: target, timeout: 35,
                                      requestedRate: selected.refreshRate, resolution: selected.resolution) {
            return (synced, warning)
        }
    } catch {
        switchLog.notice("Could not apply the saved display settings: \(error.localizedDescription, privacy: .public)")
    }

    guard let restoredID = waitFor(timeout: 15, find: {
        findDisplayID(vendor: monitor.vendor, product: monitor.product, serial: monitor.serial)
    }) else {
        throw ProbeError("The G80HS disconnected while applying the saved settings.")
    }
    try applyTiming(working, to: restoredID)
    Thread.sleep(forTimeInterval: 10)
    guard let restored = waitForSignal(serial: monitor.serial, target: target, timeout: 35,
                                       requestedRate: working.refreshRate, resolution: working.displayResolution) else {
        throw ProbeError("The G80HS lost sync and did not regain sync at the previous settings.")
    }
    return (restored, "Couldn’t verify the saved settings. Restored the working resolution and refresh rate.")
}

private func switchProfile(_ target: DualMode, monitor: Monitor, preferences: ResolutionPreferences) throws -> Monitor {
    let originalDDC = DDC(service: monitor.service)
    let selector = monitor.product == DualMode.native.productID ? nil : originalDDC.dualModeSelector()
    guard let previous = monitor.mode(for: selector) else {
        throw ProbeError("The G80HS is advertising an unrecognized EDID product ID.")
    }
    if previous == .native || selector == previous.rawValue,
       let id = monitor.displayID, CGDisplayIsActive(id) != 0, let current = CGDisplayCopyDisplayMode(id) {
        preferences.remember(current.displayResolution, for: previous, serial: monitor.serial)
    }
    let originalSignal = try? originalDDC.timingReport()
    if previous == target && (target == .native || selector == target.rawValue) {
        guard let signal = originalSignal, let id = monitor.displayID,
              let mode = CGDisplayCopyDisplayMode(id) else { return monitor }
        if signal.confirms(refreshRate: mode.refreshRate),
           (selector ?? originalDDC.dualModeSelector()) == target.rawValue { return monitor }
        return try confirmInput(serial: monitor.serial, target: target, previous: nil)
    }
    var connection = monitor
    var savedTiming: CGDisplayMode?
    do {
        if target == .native {
            guard let id = monitor.displayID, let current = CGDisplayCopyDisplayMode(id) else {
                throw ProbeError("Open the Mac’s desktop session to prepare the display for 6K.")
            }
            // A fixed 60 or 120 Hz 3K signal can return to 6K. Prepare a 120 Hz timing from higher rates or VRR.
            if current.refreshRate == 0 || current.refreshRate > 120.5 {
                guard let compatible = modeAtRefreshRate(120, like: current, on: id) else {
                    throw ProbeError("macOS does not offer 120 Hz at the current 3K resolution.")
                }
                try applyTiming(compatible, to: id)
                savedTiming = current
                Thread.sleep(forTimeInterval: 5)
                connection = try waitForMonitor(serial: monitor.serial, timeout: 8) {
                    guard let id = $0.displayID, let mode = CGDisplayCopyDisplayMode(id) else { return false }
                    return $0.product == DualMode.native.productID || abs(mode.refreshRate - 120) < 0.5
                }
            }
        }

        if target == .native && connection.product == target.productID {
            if let originalSignal {
                return try confirmInput(serial: connection.serial, target: target, previous: originalSignal)
            }
            return connection
        }
        let ddc = DDC(service: connection.service)
        guard let support = ddc.feature(0xFC)["current"] as? Int, support & 2 != 0,
              ddc.feature(0xF0)["status"] as? String == "ok" else {
            throw ProbeError("The G80HS did not respond to the Dual Mode queries.")
        }
        let signalBeforeCommand = (try? ddc.timingReport()) ?? originalSignal
        try ddc.setDualMode(target)
        switchLog.notice("Sent DDC/CI request for \(target.label, privacy: .public)")
        // Both 3K layouts can use the same scan timing. Verify the layout by its DDC selector.
        let oldTiming = previous.productID == target.productID ? nil : signalBeforeCommand
        // The docked display has reconnected after more than 75 seconds in testing.
        guard waitFor(timeout: 120, find: {
            findDisplayID(vendor: monitor.vendor, product: target.productID, serial: monitor.serial)
        }) != nil else {
            switchLog.notice("macOS is still waiting to enumerate \(target.label, privacy: .public)")
            throw DisplayReconnectPending(target: target, serial: monitor.serial, previousSignal: oldTiming)
        }
        if signalBeforeCommand != nil || previous == .compact || target == .compact {
            return try confirmInput(serial: monitor.serial, target: target, previous: oldTiming)
        }
        return try waitForMonitor(serial: monitor.serial, timeout: 5) {
            $0.mode == target && $0.displayID != nil
        }
    } catch {
        // A command already sent can still take effect. Leave its input timing alone while it reconnects.
        if !(error is DisplayReconnectPending), let savedTiming, let current = try? Monitor.find(serial: monitor.serial),
           current.mode == previous, let id = current.displayID {
            do { try applyTiming(savedTiming, to: id) }
            catch let rollbackError {
                throw ProbeError("\(error.localizedDescription) Could not restore the previous refresh rate. \(rollbackError.localizedDescription)")
            }
        }
        throw error
    }
}

func waitForLateReconnect(_ pending: DisplayReconnectPending) throws -> Monitor {
    guard let monitor = waitForSignal(serial: pending.serial, target: pending.target, timeout: 30,
                                      excluding: pending.previousSignal) else { throw pending }
    return monitor
}

private func confirmInput(serial: UInt32, target: DualMode, previous: TimingReport?) throws -> Monitor {
    // WindowServer can enumerate the EDID before the sink locks to the new input.
    Thread.sleep(forTimeInterval: 2)
    if let synced = waitForSignal(serial: serial, target: target, timeout: 5, excluding: previous) {
        return synced
    }

    guard let id = findDisplayID(vendor: 0x4C2D, product: target.productID, serial: serial),
          let preferred = CGDisplayCopyDisplayMode(id),
          let recovery = [60.0, 120.0].lazy.filter({ abs($0 - preferred.refreshRate) >= 1 }).compactMap({
              modeAtRefreshRate($0, like: preferred, on: id)
          }).first else {
        throw ProbeError("macOS sees the new profile, but the G80HS did not confirm input timing and no alternate refresh rate was available.")
    }

    switchLog.notice("No matching input timing for \(target.label, privacy: .public). Retrying at \(recovery.refreshRate, privacy: .public) Hz")
    try applyTiming(recovery, to: id)
    // Leave the sink alone while it locks to a new stream. DDC can echo stale replies during the reset.
    Thread.sleep(forTimeInterval: 10)
    guard let recovered = waitForSignal(serial: serial, target: target, timeout: 35,
                                        requestedRate: recovery.refreshRate),
          let recoveredID = recovered.displayID else {
        if let currentID = findDisplayID(vendor: 0x4C2D, product: target.productID, serial: serial) {
            try applyTiming(preferred, to: currentID)
        }
        throw ProbeError("The G80HS did not confirm a signal at the alternate refresh rate.")
    }

    do {
        try applyTiming(preferred, to: recoveredID)
        Thread.sleep(forTimeInterval: 6)
        if let synced = waitForSignal(serial: serial, target: target, timeout: 15,
                                      requestedRate: preferred.refreshRate, excluding: previous) { return synced }
    } catch {
        switchLog.notice("Could not reapply the original refresh rate: \(error.localizedDescription, privacy: .public)")
    }
    guard let currentID = findDisplayID(vendor: 0x4C2D, product: target.productID, serial: serial) else {
        throw ProbeError("The G80HS disconnected while restoring the original refresh rate.")
    }
    try applyTiming(recovery, to: currentID)
    Thread.sleep(forTimeInterval: 10)
    guard let synced = waitForSignal(serial: serial, target: target, timeout: 35,
                                     requestedRate: recovery.refreshRate) else {
        throw ProbeError("The G80HS disconnected while restoring the working refresh rate.")
    }
    return synced
}

private func waitForSignal(serial: UInt32, target: DualMode, timeout: TimeInterval,
                           requestedRate: Double? = nil, resolution: DisplayResolution? = nil,
                           excluding previous: TimingReport? = nil) -> Monitor? {
    try? waitForMonitor(serial: serial, timeout: timeout) { monitor in
        guard monitor.product == target.productID, let id = monitor.displayID, CGDisplayIsActive(id) != 0,
              let mode = CGDisplayCopyDisplayMode(id),
              requestedRate.map({ abs($0 - mode.refreshRate) < 0.5 }) ?? true,
              resolution.map({ $0 == mode.displayResolution }) ?? true else { return false }
        let ddc = DDC(service: monitor.service)
        guard let report = try? ddc.timingReport() else { return false }
        guard report.confirms(refreshRate: mode.refreshRate),
              previous.map({ !report.matchesSignal($0) }) ?? true else { return false }
        guard ddc.dualModeSelector() == target.rawValue else { return false }
        switchLog.notice("The monitor reported \(report.verticalHz, privacy: .public) Hz input for \(target.label, privacy: .public)")
        return true
    }
}

private func waitForMonitor(serial: UInt32, timeout: TimeInterval,
                            matching predicate: (Monitor) -> Bool) throws -> Monitor {
    guard let monitor = waitFor(timeout: timeout, find: { () -> Monitor? in
        guard let monitor = try? Monitor.find(serial: serial), predicate(monitor) else { return nil }
        return monitor
    }) else { throw ProbeError("The G80HS did not reconnect with the expected display timing.") }
    return monitor
}

func waitFor<T>(timeout: TimeInterval, find: () -> T?) -> T? {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while true {
        if let result = find() { return result }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return nil }
        Thread.sleep(forTimeInterval: min(1, remaining))
    }
}
