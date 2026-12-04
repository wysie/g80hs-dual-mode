import Foundation

struct DisplayResolution: Codable, Equatable, Sendable {
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int

    var title: String { "\(width) × \(height)" }
}

struct DisplaySettings: Equatable {
    let resolution: DisplayResolution
    let refreshRate: Double

    func matches(rate: Double, resolution: DisplayResolution) -> Bool {
        self.resolution == resolution && abs(refreshRate - rate) < 0.5
    }

    static func preferred(resolution: DisplayResolution?, rate: Double, working: Self,
                          available: [Self]) -> Self {
        let preferredResolution = resolution ?? working.resolution
        if working.matches(rate: rate, resolution: preferredResolution) { return working }
        if let exact = available.first(where: { $0.matches(rate: rate, resolution: preferredResolution) }) {
            return exact
        }
        if working.resolution == preferredResolution { return working }

        let sameResolution = available.filter { $0.resolution == preferredResolution }
        if let sameRate = sameResolution.first(where: { abs($0.refreshRate - working.refreshRate) < 0.5 }) {
            return sameRate
        }
        if let closest = sameResolution.filter({ $0.refreshRate > 0 }).min(by: {
            abs($0.refreshRate - rate) < abs($1.refreshRate - rate)
        }) { return closest }
        if let variableRefresh = sameResolution.first { return variableRefresh }

        return available.first { $0.matches(rate: rate, resolution: working.resolution) } ?? working
    }
}

struct ResolutionPreferences {
    private struct SavedResolution: Codable {
        let preferred: DisplayResolution
        var fallback: DisplayResolution?
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = UserDefaults(suiteName: "local.odyssey.G80HSDualMode.DisplayResolutions") ?? .standard) {
        self.defaults = defaults
    }

    func resolution(for mode: DualMode, serial: UInt32) -> DisplayResolution? {
        savedResolution(forKey: key(mode, serial: serial))?.preferred
    }

    func remember(_ resolution: DisplayResolution, for mode: DualMode, serial: UInt32) {
        let key = key(mode, serial: serial)
        let saved = savedResolution(forKey: key)
        // An automatic fallback should not replace a resolution the user selected.
        guard saved?.preferred != resolution, saved?.fallback != resolution else { return }
        save(SavedResolution(preferred: resolution), forKey: key)
    }

    func recordApplied(_ resolution: DisplayResolution, for mode: DualMode, serial: UInt32) {
        let key = key(mode, serial: serial)
        guard var saved = savedResolution(forKey: key) else { return }
        let fallback = resolution == saved.preferred ? nil : resolution
        guard saved.fallback != fallback else { return }
        saved.fallback = fallback
        save(saved, forKey: key)
    }

    private func key(_ mode: DualMode, serial: UInt32) -> String { "Resolution-\(serial)-\(mode.label)" }

    private func savedResolution(forKey key: String) -> SavedResolution? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? PropertyListDecoder().decode(SavedResolution.self, from: data)
    }

    private func save(_ value: SavedResolution, forKey key: String) {
        if let encoded = try? PropertyListEncoder().encode(value) { defaults.set(encoded, forKey: key) }
    }
}
