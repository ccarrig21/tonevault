import Foundation

struct ModelFile: Identifiable, Hashable {
    let url: URL
    var id: String { url.path }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

private enum StoreHelper {
    static func make(_ u: URL?) -> URL? {
        guard let u else { return nil }
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static func groupDir(_ folder: String) -> URL? {
        make(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Config.appGroup)?
            .appendingPathComponent(folder, isDirectory: true))
    }
    static func localDir(_ folder: String) -> URL {
        make(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folder, isDirectory: true))!
    }
    static func list(folder: String, exts: Set<String>) -> [ModelFile] {
        var seen = Set<String>()
        var out: [ModelFile] = []
        for d in [groupDir(folder), localDir(folder)].compactMap({ $0 }) {
            let items = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? []
            for u in items where exts.contains(u.pathExtension.lowercased()) {
                let f = ModelFile(url: u)
                if seen.insert(f.name.lowercased()).inserted { out.append(f) }
            }
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    static func sync(folder: String, exts: Set<String>) {
        guard let g = groupDir(folder) else { return }
        let local = localDir(folder)
        let items = (try? FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: nil)) ?? []
        for u in items where exts.contains(u.pathExtension.lowercased()) {
            let dest = g.appendingPathComponent(u.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.copyItem(at: u, to: dest)
        }
    }
}

/// NAM models (.nam) shared through the App Group with local Documents fallback.
enum ModelStore {
    static let exts: Set<String> = ["nam"]
    static var groupDir: URL? { StoreHelper.groupDir("Models") }
    static var localDir: URL { StoreHelper.localDir("Models") }
    static var writeDir: URL { groupDir ?? localDir }

    static func list() -> [ModelFile] { StoreHelper.list(folder: "Models", exts: exts) }
    static func url(named n: String) -> URL? { list().first { $0.name == n }?.url }
    static func delete(_ f: ModelFile) { try? FileManager.default.removeItem(at: f.url) }
    static func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?*\"<>|")
        return s.components(separatedBy: bad).joined(separator: "_").trimmingCharacters(in: .whitespaces)
    }
    static func syncLocalToGroup() { StoreHelper.sync(folder: "Models", exts: exts) }
}

/// Cabinet Impulse Responses (.wav / .aif / .aiff) mirroring ModelStore.
enum IRStore {
    static let exts: Set<String> = ["wav", "aif", "aiff"]
    static var groupDir: URL? { StoreHelper.groupDir("IRs") }
    static var localDir: URL { StoreHelper.localDir("IRs") }
    static var writeDir: URL { groupDir ?? localDir }

    static func list() -> [ModelFile] { StoreHelper.list(folder: "IRs", exts: exts) }
    static func url(named n: String) -> URL? { list().first { $0.name == n }?.url }
    static func delete(_ f: ModelFile) { try? FileManager.default.removeItem(at: f.url) }
    static func syncLocalToGroup() { StoreHelper.sync(folder: "IRs", exts: exts) }
}

/// Full pedalboard rig presets (order, params, optional amp & IR references).
struct RigPreset: Identifiable, Codable, Hashable {
    var id: String { name }
    let name: String
    let isFactory: Bool
    let category: String? // "electric", "acoustic", or "user"
    let summary: String?
    let chainOrder: [Int]
    let params: [Int: Float]
    let modelName: String?
    let irName: String?
    let irBName: String?

    init(name: String,
         isFactory: Bool,
         category: String? = nil,
         summary: String? = nil,
         chainOrder: [Int],
         params: [Int: Float],
         modelName: String? = nil,
         irName: String? = nil,
         irBName: String? = nil) {
        self.name = name
        self.isFactory = isFactory
        self.category = category
        self.summary = summary
        self.chainOrder = chainOrder
        self.params = params
        self.modelName = modelName
        self.irName = irName
        self.irBName = irBName
    }
}

enum PresetStore {
    static var dir: URL { StoreHelper.groupDir("Presets") ?? StoreHelper.localDir("Presets") }

    private static let stdOrder = [8, 0, 1, 10, 11, 2, 3, 4, 9, 5, 12, 6, 7]
    private static let tightOrder = [8, 0, 10, 11, 2, 3, 4, 9, 1, 5, 12, 6, 7]
    private static let piezoOrder = [8, 0, 1, 9, 12, 10, 11, 2, 3, 4, 5, 6, 7]

    static let factory: [RigPreset] = [
        // =====================================================================
        // ELECTRIC GUITAR (21)
        // =====================================================================
        RigPreset(
            name: "Clean Studio", isFactory: true, category: "electric",
            summary: "Parallel Comp · Subtle Chorus · Plate",
            chainOrder: stdOrder,
            params: [6: 1, 7: 1, 8: 0, 9: 1, 10: 1, 11: 1, 12: 0, 13: 1,
                     15: -24, 16: 3.5, 17: 14, 18: 130, 19: 3, 20: 70,
                     28: 0, 29: 0.9, 30: 40, 31: 28,
                     37: 1, 38: 2.0, 39: 22, 40: 7500, 41: 22]
        ),
        RigPreset(
            name: "Funk Spank", isFactory: true, category: "electric",
            summary: "Snappy Comp · Bright EQ · Tight Room",
            chainOrder: stdOrder,
            params: [2: -1.5, 3: 1.0, 4: 2.5,
                     6: 1, 7: 1, 8: 0, 9: 1, 10: 1, 11: 0, 12: 0, 13: 1,
                     15: -28, 16: 6.0, 17: 4, 18: 75, 19: 5.5, 20: 85,
                     25: 100, 26: 11500,
                     37: 0, 38: 0.6, 39: 10, 40: 8500, 41: 12]
        ),
        RigPreset(
            name: "Funk Auto-Wah", isFactory: true, category: "electric",
            summary: "Comp · Envelope Auto-Wah · Tight Room",
            chainOrder: stdOrder,
            params: [6: 1, 7: 1, 8: 0, 9: 1, 10: 1, 11: 0, 12: 0, 13: 1, 49: 1,
                     15: -26, 16: 4.5, 17: 8, 18: 90, 19: 4.0, 20: 80,
                     63: 0, 64: 62, 65: 76, 66: 82, 67: 85,
                     37: 0, 38: 0.7, 39: 10, 40: 8000, 41: 14]
        ),
        RigPreset(
            name: "Surf Spring", isFactory: true, category: "electric",
            summary: "Clean Boost · Slapback · Drip Spring Reverb",
            chainOrder: stdOrder,
            params: [2: -1.0, 4: 2.5,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 1, 13: 1,
                     21: 22, 22: 78, 23: 1.5, 24: 4,
                     32: 4, 33: 115, 34: 18, 35: 4800, 36: 18,
                     37: 3, 38: 3.1, 39: 28, 40: 8200, 41: 42]
        ),
        RigPreset(
            name: "Classic Slapback", isFactory: true, category: "electric",
            summary: "Comp · Wide Stereo Slap · Warm Spring",
            chainOrder: stdOrder,
            params: [4: 1.5,
                     6: 1, 7: 1, 8: 0, 9: 1, 10: 1, 11: 0, 12: 1, 13: 1,
                     15: -24, 16: 3.5, 17: 10, 18: 110, 19: 3.0, 20: 75,
                     32: 4, 33: 98, 34: 14, 35: 4200, 36: 34,
                     37: 3, 38: 1.5, 39: 14, 40: 6600, 41: 20]
        ),
        RigPreset(
            name: "Edge of Breakup", isFactory: true, category: "electric",
            summary: "Klone Boost · Warm Tape · Room",
            chainOrder: stdOrder,
            params: [6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 1, 13: 1,
                     21: 32, 22: 60, 23: 2.5, 24: 1,
                     32: 1, 33: 370, 34: 30, 35: 3600, 36: 22,
                     37: 0, 38: 1.4, 39: 15, 40: 6200, 41: 18]
        ),
        RigPreset(
            name: "Indie Pop Sparkle", isFactory: true, category: "electric",
            summary: "Comp · Klone · Wide Chorus · Digital Dly · Plate",
            chainOrder: stdOrder,
            params: [2: -1.0, 4: 2.0,
                     6: 1, 7: 1, 8: 1, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1,
                     15: -24, 16: 4.0, 17: 12, 18: 110, 19: 3.5, 20: 75,
                     21: 22, 22: 68, 23: 1.5, 24: 1,
                     28: 0, 29: 1.1, 30: 55, 31: 38,
                     32: 0, 33: 330, 34: 34, 35: 6800, 36: 24,
                     37: 1, 38: 2.4, 39: 28, 40: 8200, 41: 26]
        ),
        RigPreset(
            name: "Rotary Gospel", isFactory: true, category: "electric",
            summary: "Comp · Clean Boost · Leslie Rotary · Plate",
            chainOrder: stdOrder,
            params: [6: 1, 7: 1, 8: 1, 9: 1, 10: 1, 11: 1, 12: 0, 13: 1,
                     15: -25, 16: 3.8, 17: 16, 18: 140, 19: 3.5, 20: 75,
                     21: 28, 22: 64, 23: 1.5, 24: 4,
                     28: 5, 29: 1.8, 30: 72, 31: 68,
                     37: 1, 38: 2.2, 39: 20, 40: 7000, 41: 24]
        ),
        RigPreset(
            name: "Blues Vibrato", isFactory: true, category: "electric",
            summary: "Klone OD · Pitch Vibrato · Analog Dly · Spring",
            chainOrder: stdOrder,
            params: [3: 1.5,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1,
                     21: 44, 22: 56, 23: 2.0, 24: 1,
                     28: 4, 29: 3.2, 30: 36, 31: 52,
                     32: 3, 33: 320, 34: 32, 35: 2700, 36: 22,
                     37: 3, 38: 2.0, 39: 18, 40: 5600, 41: 24]
        ),
        RigPreset(
            name: "Blues Lead", isFactory: true, category: "electric",
            summary: "Tube OD · Warm Tape Delay · Hall",
            chainOrder: stdOrder,
            params: [3: 2.0, 4: -0.5,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 1, 13: 1,
                     21: 52, 22: 52, 23: 2.0, 24: 0,
                     32: 1, 33: 410, 34: 36, 35: 2900, 36: 26,
                     37: 2, 38: 2.1, 39: 24, 40: 5400, 41: 22]
        ),
        RigPreset(
            name: "Vintage Tremolo", isFactory: true, category: "electric",
            summary: "Amp · Pulsing Tremolo · Tape Slap · Room",
            chainOrder: stdOrder,
            params: [2: 1.0, 4: 1.5,
                     6: 1, 7: 0, 8: 0, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1,
                     28: 2, 29: 3.8, 30: 68, 31: 85,
                     32: 1, 33: 135, 34: 18, 35: 3400, 36: 20,
                     37: 0, 38: 1.7, 39: 12, 40: 5800, 41: 26]
        ),
        RigPreset(
            name: "70s Phaser Rock", isFactory: true, category: "electric",
            summary: "Tube Drive · 4-Stage Phaser · Analog Dly · Room",
            chainOrder: [8, 0, 1, 10, 11, 5, 2, 3, 4, 9, 12, 6, 7],
            params: [3: 1.5,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1,
                     21: 58, 22: 58, 23: 2.0, 24: 0,
                     28: 3, 29: 0.45, 30: 78, 31: 72,
                     32: 3, 33: 340, 34: 34, 35: 2900, 36: 22,
                     37: 0, 38: 1.1, 39: 12, 40: 6200, 41: 16]
        ),
        RigPreset(
            name: "Crunch Rhythm", isFactory: true, category: "electric",
            summary: "Gate · Klone Drive · Punchy Mid EQ · Room",
            chainOrder: tightOrder,
            params: [1: -62, 2: 0.5, 3: 2.0, 4: 1.5,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 0, 13: 1,
                     14: 55,
                     21: 42, 22: 64, 23: 3.0, 24: 1,
                     25: 90, 26: 9000,
                     37: 0, 38: 0.8, 39: 10, 40: 6000, 41: 12]
        ),
        RigPreset(
            name: "Lead Cut Boost", isFactory: true, category: "electric",
            summary: "Clean Boost · 800Hz EQ Push · Tape Dly · Plate",
            chainOrder: tightOrder,
            params: [1: -62,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 1, 13: 1, 47: 1,
                     21: 48, 22: 66, 23: 3.0, 24: 4,
                     51: -2.0, 52: -1.5, 53: 1.0, 54: 4.5, 55: 3.0, 56: 1.0, 57: -1.0, 58: 1.5,
                     32: 1, 33: 380, 34: 34, 35: 3600, 36: 26,
                     37: 1, 38: 2.2, 39: 24, 40: 6400, 41: 22]
        ),
        RigPreset(
            name: "80s Shred", isFactory: true, category: "electric",
            summary: "Dist · Mid-Scoop EQ · Ping-Pong · Hall",
            chainOrder: tightOrder,
            params: [1: -56,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 1, 13: 1, 47: 1,
                     14: 45,
                     21: 68, 22: 62, 23: 2.0, 24: 3,
                     51: 3.0, 52: 1.5, 53: -3.5, 54: -2.5, 55: 1.5, 56: 4.0, 57: 2.0, 58: 0.0,
                     32: 2, 33: 375, 34: 38, 35: 4400, 36: 28,
                     37: 2, 38: 2.6, 39: 28, 40: 6200, 41: 24]
        ),
        RigPreset(
            name: "Tight High-Gain", isFactory: true, category: "electric",
            summary: "Fast Gate · Tube Boost · Tight Cab Cuts",
            chainOrder: tightOrder,
            params: [1: -54, 2: -1.0, 3: 1.5, 4: 1.5,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 0, 13: 0,
                     14: 40,
                     21: 16, 22: 70, 23: 4.5, 24: 0,
                     25: 105, 26: 8000]
        ),
        RigPreset(
            name: "Modern Djent", isFactory: true, category: "electric",
            summary: "Hard Gate · Tight Dist · Surgical 7-Band EQ",
            chainOrder: tightOrder,
            params: [1: -48,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 0, 13: 0, 47: 1,
                     14: 25,
                     21: 28, 22: 74, 23: 3.5, 24: 3,
                     25: 120, 26: 7800,
                     51: 1.5, 52: -3.5, 53: -4.0, 54: 2.0, 55: 4.5, 56: 2.5, 57: -2.0, 58: 0.5]
        ),
        RigPreset(
            name: "Doom Octave Fuzz", isFactory: true, category: "electric",
            summary: "Sub -1 Octave · Heavy Fuzz · Dark EQ · Deep Hall",
            chainOrder: stdOrder,
            params: [6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 0, 13: 1, 47: 1, 48: 1,
                     59: 0, 60: 85, 61: 68, 62: 2400,
                     21: 86, 22: 36, 23: -1.0, 24: 2,
                     51: 4.5, 52: 3.0, 53: -2.0, 54: 1.0, 55: 0.0, 56: -2.5, 57: -4.0, 58: 0.0,
                     37: 2, 38: 3.6, 39: 26, 40: 4200, 41: 24]
        ),
        RigPreset(
            name: "Liquid Solo", isFactory: true, category: "electric",
            summary: "Gate · Tube OD · Ping-Pong Dly · Hall",
            chainOrder: tightOrder,
            params: [1: -60, 3: 2.5, 4: 0.5,
                     6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 0, 12: 1, 13: 1,
                     14: 75,
                     21: 58, 22: 58, 23: 3.5, 24: 0,
                     25: 95, 26: 8800,
                     32: 2, 33: 420, 34: 42, 35: 3800, 36: 30,
                     37: 2, 38: 2.8, 39: 30, 40: 5600, 41: 26]
        ),
        RigPreset(
            name: "Fuzz Shoegaze", isFactory: true, category: "electric",
            summary: "Hall Reverb → Fuzz → Flanger → Tape Dly",
            chainOrder: [8, 0, 1, 10, 11, 7, 2, 3, 4, 9, 5, 12, 6],
            params: [6: 0, 7: 0, 8: 1, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1,
                     21: 78, 22: 48, 23: -1.0, 24: 2,
                     28: 1, 29: 0.35, 30: 55, 31: 35,
                     32: 1, 33: 480, 34: 48, 35: 2800, 36: 32,
                     37: 2, 38: 4.2, 39: 15, 40: 4800, 41: 42]
        ),
        RigPreset(
            name: "Ambient Wash", isFactory: true, category: "electric",
            summary: "Comp · Slow Chorus · Ping-Pong · Huge Hall",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1,
                     15: -26, 16: 4.0, 17: 18, 18: 160, 19: 4.0, 20: 85,
                     28: 0, 29: 0.55, 30: 68, 31: 42,
                     32: 2, 33: 440, 34: 58, 35: 3200, 36: 38,
                     37: 2, 38: 6.0, 39: 38, 40: 5000, 41: 50]
        ),

        // =====================================================================
        // ACOUSTIC GUITAR (18) — Amp & Cab bypassed by default (except Body IR)
        // =====================================================================
        RigPreset(
            name: "Piezo → Condenser Mic", isFactory: true, category: "acoustic",
            summary: "De-Quack EQ · Preamp Warmth · Parallel Comp · Wide Room",
            chainOrder: piezoOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1, 47: 1, 50: 1,
                     15: -25, 16: 2.6, 17: 22, 18: 155, 19: 2.5, 20: 55,
                     51: 1.5, 52: -4.0, 53: -2.0, 54: -2.5, 55: -5.5, 56: -3.5, 57: 2.5, 58: 2.5,
                     68: 14, 69: 0, 70: 0, 71: 8800, 72: 26,
                     37: 0, 38: 1.2, 39: 18, 40: 6600, 41: 20,
                     73: 2, 74: 115]
        ),
        RigPreset(
            name: "Piezo Dreadnought Body", isFactory: true, category: "acoustic",
            summary: "Woody 100Hz Lift · Deep 1.6k Quack Notch · Warm Room",
            chainOrder: piezoOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1, 47: 1, 50: 1,
                     15: -24, 16: 2.4, 17: 24, 18: 165, 19: 2.0, 20: 50,
                     51: 3.0, 52: -3.5, 53: -2.5, 54: -3.0, 55: -6.0, 56: -4.0, 57: 2.0, 58: 3.0,
                     68: 16, 69: 0, 70: 0, 71: 8200, 72: 28,
                     37: 0, 38: 1.3, 39: 20, 40: 6200, 41: 22,
                     73: 1, 74: 110]
        ),
        RigPreset(
            name: "Piezo Fingerstyle Warm", isFactory: true, category: "acoustic",
            summary: "Transient-Safe Comp · Velvet EQ · Subtle Air · Wide Plate",
            chainOrder: piezoOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1, 47: 1, 50: 1,
                     15: -27, 16: 2.8, 17: 28, 18: 185, 19: 3.5, 20: 60,
                     51: 2.0, 52: -3.0, 53: -1.5, 54: -2.0, 55: -4.5, 56: -3.0, 57: 3.0, 58: 2.0,
                     68: 12, 69: 0, 70: 0, 71: 9200, 72: 22,
                     37: 1, 38: 1.9, 39: 26, 40: 6400, 41: 24,
                     73: 2, 74: 125]
        ),
        RigPreset(
            name: "Piezo Strummer Studio", isFactory: true, category: "acoustic",
            summary: "Peak-Taming Comp · Anti-Boom / Anti-Zing EQ · Tight Room",
            chainOrder: piezoOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1, 47: 1, 50: 1,
                     15: -22, 16: 4.0, 17: 10, 18: 110, 19: 3.0, 20: 65,
                     51: -1.5, 52: -5.0, 53: -3.0, 54: -2.5, 55: -5.0, 56: -4.5, 57: 2.0, 58: 3.0,
                     68: 10, 69: 0, 70: 0, 71: 9500, 72: 20,
                     37: 0, 38: 0.9, 39: 14, 40: 6800, 41: 15,
                     73: 1, 74: 105]
        ),
        RigPreset(
            name: "Piezo Live Anti-Quack", isFactory: true, category: "acoustic",
            summary: "Mono Mix-Ready · Tight Low End · Deep Quack Notch",
            chainOrder: piezoOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1, 47: 1,
                     15: -23, 16: 3.5, 17: 12, 18: 115, 19: 3.0, 20: 70,
                     51: -3.5, 52: -5.5, 53: -2.5, 54: -1.5, 55: -6.5, 56: -3.5, 57: 1.5, 58: 3.0,
                     37: 0, 38: 0.8, 39: 14, 40: 6000, 41: 12,
                     73: 0, 74: 0]
        ),
        RigPreset(
            name: "Piezo Nylon / Classical", isFactory: true, category: "acoustic",
            summary: "Round Mellow EQ · Tamed Attack · Warm Preamp · Hall",
            chainOrder: piezoOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1, 47: 1, 50: 1,
                     15: -28, 16: 2.2, 17: 30, 18: 190, 19: 2.5, 20: 45,
                     51: 2.5, 52: -3.0, 53: -1.0, 54: -1.5, 55: -4.0, 56: -5.0, 57: -2.5, 58: 2.5,
                     68: 18, 69: 0, 70: 0, 71: 6800, 72: 28,
                     37: 2, 38: 2.1, 39: 28, 40: 5200, 41: 24,
                     73: 2, 74: 120]
        ),
        RigPreset(
            name: "Acoustic Natural", isFactory: true, category: "acoustic",
            summary: "Gentle Parallel Comp · Warm Room",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1,
                     15: -24, 16: 2.5, 17: 20, 18: 150, 19: 2.5, 20: 55,
                     37: 0, 38: 1.1, 39: 16, 40: 7800, 41: 18]
        ),
        RigPreset(
            name: "Acoustic De-Boom", isFactory: true, category: "acoustic",
            summary: "Gentle Comp · 7-Band EQ (cut 200Hz, air) · Room",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1, 47: 1,
                     15: -24, 16: 2.8, 17: 18, 18: 140, 19: 2.5, 20: 60,
                     51: -2.5, 52: -4.5, 53: -1.5, 54: 0.5, 55: 1.5, 56: 2.5, 57: 3.5, 58: 1.0,
                     37: 0, 38: 1.0, 39: 16, 40: 8200, 41: 16]
        ),
        RigPreset(
            name: "Acoustic 12-String", isFactory: true, category: "acoustic",
            summary: "Comp · Subtle Oct +1 · Lush Chorus · Plate",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 1, 12: 0, 13: 1, 48: 1,
                     15: -24, 16: 3.2, 17: 14, 18: 130, 19: 3.0, 20: 68,
                     59: 1, 60: 100, 61: 30, 62: 6800,
                     28: 0, 29: 0.85, 30: 46, 31: 28,
                     37: 1, 38: 2.2, 39: 22, 40: 8200, 41: 24]
        ),
        RigPreset(
            name: "Fingerstyle Intimate", isFactory: true, category: "acoustic",
            summary: "Soft Comp (Transient Safe) · Plate · Subtle Dly",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 1, 13: 1,
                     15: -28, 16: 3.0, 17: 26, 18: 180, 19: 4.5, 20: 70,
                     32: 1, 33: 320, 34: 22, 35: 4400, 36: 12,
                     37: 1, 38: 2.3, 39: 26, 40: 7200, 41: 24]
        ),
        RigPreset(
            name: "Strummer Studio", isFactory: true, category: "acoustic",
            summary: "Peak-Taming Fast Comp · Tight Room",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1,
                     15: -22, 16: 4.5, 17: 6, 18: 95, 19: 3.5, 20: 80,
                     37: 0, 38: 0.8, 39: 12, 40: 8200, 41: 14]
        ),
        RigPreset(
            name: "Acoustic Chorus", isFactory: true, category: "acoustic",
            summary: "Comp · Lush Stereo Chorus · Plate",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 1, 12: 0, 13: 1,
                     15: -24, 16: 3.0, 17: 18, 18: 140, 19: 3.0, 20: 65,
                     28: 0, 29: 0.75, 30: 52, 31: 32,
                     37: 1, 38: 2.2, 39: 24, 40: 7600, 41: 24]
        ),
        RigPreset(
            name: "Acoustic Slapback", isFactory: true, category: "acoustic",
            summary: "Comp · Short Tape Slap · Warm Room",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 1, 13: 1,
                     15: -24, 16: 3.2, 17: 14, 18: 120, 19: 3.0, 20: 65,
                     32: 4, 33: 115, 34: 18, 35: 3800, 36: 22,
                     37: 0, 38: 1.0, 39: 10, 40: 6800, 41: 15]
        ),
        RigPreset(
            name: "Acoustic Funk Wah", isFactory: true, category: "acoustic",
            summary: "Fast Comp · Gentle Auto-Wah · Tight Room",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1, 49: 1,
                     15: -24, 16: 4.0, 17: 8, 18: 95, 19: 3.5, 20: 75,
                     63: 0, 64: 58, 65: 62, 66: 65, 67: 55,
                     37: 0, 38: 0.8, 39: 12, 40: 8000, 41: 14]
        ),
        RigPreset(
            name: "Acoustic Lo-Fi Porch", isFactory: true, category: "acoustic",
            summary: "Gentle Tape Wobble · Warm Roll-Off · Spring",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1, 50: 1,
                     15: -24, 16: 3.0, 17: 16, 18: 140, 19: 2.5, 20: 60,
                     68: 22, 69: 12, 70: 42, 71: 4200, 72: 68,
                     37: 3, 38: 1.8, 39: 18, 40: 5600, 41: 22]
        ),
        RigPreset(
            name: "Acoustic Ambient", isFactory: true, category: "acoustic",
            summary: "Comp · Slow Chorus · Ping-Pong · Deep Hall",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 1, 12: 1, 13: 1,
                     15: -26, 16: 3.2, 17: 22, 18: 170, 19: 3.5, 20: 70,
                     28: 0, 29: 0.5, 30: 50, 31: 28,
                     32: 2, 33: 410, 34: 48, 35: 4200, 36: 32,
                     37: 2, 38: 4.8, 39: 36, 40: 6400, 41: 42]
        ),
        RigPreset(
            name: "Acoustic Mic Clean", isFactory: true, category: "acoustic",
            summary: "Denoiser (Tap Learn) · Gentle Comp · Room",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 0, 13: 1,
                     15: -26, 16: 2.8, 17: 20, 18: 150, 19: 3.0, 20: 60,
                     37: 0, 38: 1.2, 39: 18, 40: 7500, 41: 20,
                     42: 1, 43: 18, 44: 2, 45: 55, 46: 100]
        ),
        RigPreset(
            name: "Acoustic Body IR", isFactory: true, category: "acoustic",
            summary: "Comp · Wide-Band Cab IR Slot · Plate",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 1, 11: 0, 12: 0, 13: 1,
                     15: -24, 16: 3.0, 17: 18, 18: 140, 19: 3.0, 20: 65,
                     25: 75, 26: 16500, 27: 0,
                     37: 1, 38: 2.0, 39: 22, 40: 8000, 41: 22]
        ),

        // =====================================================================
        // AMBIENT / EXPERIMENTAL / FX (8)
        // =====================================================================
        RigPreset(
            name: "Cathedral Shimmer", isFactory: true, category: "fx",
            summary: "Comp · Slow Chorus · Analog Dly · Shimmer Reverb",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1,
                     15: -26, 16: 3.8, 17: 22, 18: 160, 19: 4.0, 20: 80,
                     28: 0, 29: 0.48, 30: 62, 31: 42,
                     32: 3, 33: 460, 34: 52, 35: 2800, 36: 34,
                     37: 4, 38: 6.5, 39: 42, 40: 7800, 41: 58]
        ),
        RigPreset(
            name: "Organ Synth Guitar", isFactory: true, category: "fx",
            summary: "Dual Octave (-1/+1) · Comp · Rotary · Hall",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 1, 10: 1, 11: 1, 12: 0, 13: 1, 48: 1,
                     15: -28, 16: 5.5, 17: 18, 18: 160, 19: 4.5, 20: 90,
                     59: 2, 60: 35, 61: 90, 62: 4600,
                     28: 5, 29: 4.4, 30: 75, 31: 78,
                     37: 2, 38: 3.0, 39: 24, 40: 6400, 41: 32]
        ),
        RigPreset(
            name: "Bedroom Lo-Fi Tape", isFactory: true, category: "fx",
            summary: "Tape Crush & Wobble · Vibrato · Analog Dly · Room",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 1, 12: 1, 13: 1, 50: 1,
                     15: -24, 16: 3.5, 17: 14, 18: 130, 19: 3.0, 20: 75,
                     28: 4, 29: 1.4, 30: 44, 31: 58,
                     68: 42, 69: 28, 70: 65, 71: 2800, 72: 85,
                     32: 3, 33: 390, 34: 44, 35: 2200, 36: 30,
                     37: 0, 38: 1.9, 39: 18, 40: 4200, 41: 28]
        ),
        RigPreset(
            name: "Space Echo Drift", isFactory: true, category: "fx",
            summary: "Slow Phaser · Long Tape Delay · Shimmer Halo",
            chainOrder: stdOrder,
            params: [6: 0, 7: 0, 8: 0, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1,
                     28: 3, 29: 0.25, 30: 72, 31: 55,
                     32: 1, 33: 540, 34: 66, 35: 2600, 36: 46,
                     37: 4, 38: 5.5, 39: 48, 40: 6800, 41: 48]
        ),
        RigPreset(
            name: "Broken AM Radio", isFactory: true, category: "fx",
            summary: "Heavy Lo-Fi Crush · Narrow Mid EQ · Slap",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 0, 10: 0, 11: 0, 12: 1, 13: 0, 47: 1, 50: 1,
                     15: -26, 16: 6.0, 17: 6, 18: 80, 19: 5.0, 20: 95,
                     51: -10.0, 52: -8.0, 53: 2.0, 54: 6.5, 55: 5.0, 56: -4.0, 57: -10.0, 58: 2.0,
                     68: 68, 69: 62, 70: 50, 71: 1900, 72: 95,
                     32: 4, 33: 75, 34: 20, 35: 2000, 36: 22]
        ),
        RigPreset(
            name: "Dreamy Pitch Pad", isFactory: true, category: "fx",
            summary: "Oct +1 · Slow Vibrato · Ping-Pong · Shimmer",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1, 48: 1,
                     15: -28, 16: 4.0, 17: 30, 18: 190, 19: 4.5, 20: 85,
                     59: 1, 60: 55, 61: 72, 62: 4800,
                     28: 4, 29: 1.9, 30: 32, 31: 48,
                     32: 2, 33: 480, 34: 60, 35: 3400, 36: 44,
                     37: 4, 38: 7.2, 39: 55, 40: 7600, 41: 66]
        ),
        RigPreset(
            name: "Psychedelic Filter", isFactory: true, category: "fx",
            summary: "LFO Sweep Wah · Dist · Flanger · Ping-Pong",
            chainOrder: stdOrder,
            params: [6: 1, 7: 0, 8: 1, 9: 1, 10: 1, 11: 1, 12: 1, 13: 1, 49: 1,
                     63: 2, 64: 28, 65: 80, 66: 86, 67: 82,
                     21: 60, 22: 56, 23: 0.5, 24: 3,
                     28: 1, 29: 0.5, 30: 66, 31: 46,
                     32: 2, 33: 400, 34: 54, 35: 3600, 36: 36,
                     37: 2, 38: 3.4, 39: 24, 40: 5800, 41: 30]
        ),
        RigPreset(
            name: "Tape Warble Drift", isFactory: true, category: "fx",
            summary: "Soft Comp · Vibrato · Lo-Fi Wobble · Spring",
            chainOrder: stdOrder,
            params: [6: 0, 7: 1, 8: 0, 9: 1, 10: 1, 11: 1, 12: 0, 13: 1, 50: 1,
                     15: -24, 16: 3.2, 17: 16, 18: 150, 19: 3.0, 20: 70,
                     28: 4, 29: 0.85, 30: 56, 31: 54,
                     68: 26, 69: 6, 70: 78, 71: 3800, 72: 75,
                     37: 3, 38: 2.8, 39: 22, 40: 5400, 41: 34]
        ),
    ]

    static func listUser() -> [RigPreset] {
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension.lowercased() == "json" }.compactMap { u in
            guard let d = try? Data(contentsOf: u) else { return nil }
            return try? JSONDecoder().decode(RigPreset.self, from: d)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func save(_ p: RigPreset) {
        let safe = ModelStore.sanitize(p.name)
        guard !safe.isEmpty, let d = try? JSONEncoder().encode(p) else { return }
        try? d.write(to: dir.appendingPathComponent(safe + ".json"))
    }

    static func delete(named name: String) {
        let safe = ModelStore.sanitize(name)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(safe + ".json"))
    }

    static func exportJSON(_ presets: [RigPreset]) -> Data? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? enc.encode(presets)
    }

    static func importJSON(_ data: Data) -> [RigPreset] {
        let dec = JSONDecoder()
        if let list = try? dec.decode([RigPreset].self, from: data) {
            return list.map {
                RigPreset(name: $0.name, isFactory: false, category: $0.category ?? "user",
                          summary: $0.summary, chainOrder: $0.chainOrder, params: $0.params,
                          modelName: $0.modelName, irName: $0.irName, irBName: $0.irBName)
            }
        }
        if let single = try? dec.decode(RigPreset.self, from: data) {
            return [RigPreset(name: single.name, isFactory: false, category: single.category ?? "user",
                              summary: single.summary, chainOrder: single.chainOrder, params: single.params,
                              modelName: single.modelName, irName: single.irName, irBName: single.irBName)]
        }
        return []
    }
}