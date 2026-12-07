import Foundation

private let modeArguments = DualMode.allCases.map(\.label).joined(separator: "|")
private let usage = "Usage: g80hs-probe [--list | [--monitor SERIAL] [--capabilities | --set {\(modeArguments)} [--refresh-rate Hz]]]"
private let commandLine = Array(CommandLine.arguments.dropFirst())
if commandLine == ["--help"] {
    print(usage)
    exit(0)
}
private let hasMonitor = commandLine.first == "--monitor"
private let serial = hasMonitor ? commandLine.dropFirst().first.flatMap { UInt32($0) } : nil
private let arguments = hasMonitor ? Array(commandLine.dropFirst(2)) : commandLine
private let listMonitors = commandLine == ["--list"]
private let target = arguments.first == "--set"
    ? arguments.dropFirst().first.flatMap { label in DualMode.allCases.first { $0.label == label } }
    : nil
private let selection: (DualMode, Int)? = target.flatMap { target in
    if arguments.count == 2 { return (target, target.defaultRefreshRate) }
    if arguments.count == 4, arguments[2] == "--refresh-rate", let rate = Int(arguments[3]),
       target.refreshRateChoices.contains(rate) { return (target, rate) }
    return nil
}
guard (!hasMonitor || serial != nil),
      listMonitors || arguments.isEmpty || arguments == ["--capabilities"] || selection != nil else {
    FileHandle.standardError.write(Data("\(usage)\n".utf8))
    exit(2)
}

private func runProbe(selection: (DualMode, Int)?, includeCapabilities: Bool) -> Int32 {
    do {
        let output = try withMonitorAccess {
            if listMonitors {
                let monitors = try Monitor.connected()
                let selection = MonitorSelection(serials: monitors.map(\.serial))
                let entries = monitors.map { monitor -> [String: Any] in
                    ["serial": monitor.serial, "selectable": selection.canSelect(monitor.serial)]
                }
                return try JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys])
            }
            var monitor = try Monitor.find(serial: serial)
            var displaySettingsWarning: String?
            if let (target, rate) = selection {
                (monitor, displaySettingsWarning) = try switchMode(target, monitor: monitor, refreshRate: rate)
            }
            let display = try monitor.displayInformation()
            let ddc = DDC(service: monitor.service)
            let features: [(UInt8, String)] = [
                (0x10, "Brightness"), (0x60, "Input source"), (0xAC, "Horizontal frequency"),
                (0xAE, "Vertical frequency"), (0xC9, "Firmware level"), (0xDF, "MCCS version"),
                (0xF0, "Samsung Dual Mode and AI Upscaling status"),
                (0xF2, "Adaptive-Sync candidate"), (0xF3, "Response time candidate"),
                (0xFC, "Samsung feature support flags"),
            ]
            var values: [String: [String: Any]] = [:]
            for (code, label) in features {
                var value = ddc.feature(code)
                value["label"] = label
                values[String(format: "0x%02X", code)] = value
            }
            var capture: [String: Any] = ["capturedAt": ISO8601DateFormatter().string(from: Date()),
                                         "display": display, "vcp": values]
            if let (_, rate) = selection {
                capture["requestedRefreshRate"] = rate
                if let macOSMode = display["macOSMode"] as? [String: Any],
                   let actualRate = macOSMode["reportedHz"] as? Double, abs(actualRate - Double(rate)) >= 0.5 {
                    capture["refreshRateWarning"] = displaySettingsWarning
                }
            }
            capture["displaySettingsWarning"] = displaySettingsWarning
            do {
                let timing = try ddc.timingReport()
                capture["inputTiming"] = ["status": Int(timing.status), "hasSync": timing.hasSync,
                                          "horizontalHz": timing.horizontalHz, "verticalHz": timing.verticalHz]
            } catch {
                capture["inputTimingError"] = error.localizedDescription
            }
            let selector = DDC.decodeDualModeSelector(values["0xF0"]?["current"] as? Int)
            if let mode = monitor.mode(for: selector) {
                capture["dualMode"] = mode.label
            }
            if includeCapabilities {
                do { capture["capabilities"] = try ddc.capabilities() }
                catch { capture["capabilitiesError"] = error.localizedDescription }
            }
            return try JSONSerialization.data(withJSONObject: capture, options: [.prettyPrinted, .sortedKeys])
        }
        FileHandle.standardOutput.write(output)
        print()
        return 0
    } catch {
        FileHandle.standardError.write(Data("g80hs-probe: \(error.localizedDescription)\n".utf8))
        return 1
    }
}

if selection != nil {
    // CoreGraphics needs the desktop run loop to process display reconfiguration.
    let keepAlive = Port()
    RunLoop.main.add(keepAlive, forMode: .default)
    DispatchQueue.global(qos: .userInitiated).async {
        exit(runProbe(selection: selection, includeCapabilities: false))
    }
    RunLoop.main.run()
} else {
    exit(runProbe(selection: nil, includeCapabilities: arguments == ["--capabilities"]))
}
