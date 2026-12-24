import CoreMIDI
import Foundation

enum MIDIAction: String, Codable, CaseIterable, Identifiable {
    case toggleDenoise = "toggle_denoise"
    case toggleGate = "toggle_gate"
    case toggleComp = "toggle_comp"
    case toggleOct = "toggle_oct"
    case toggleWah = "toggle_wah"
    case toggleDrive = "toggle_drive"
    case toggleAmp = "toggle_amp"
    case toggleCab = "toggle_cab"
    case toggleEQ = "toggle_eq"
    case toggleMod = "toggle_mod"
    case toggleLoFi = "toggle_lofi"
    case toggleDelay = "toggle_delay"
    case toggleReverb = "toggle_reverb"
    case prevPreset = "prev_preset"
    case nextPreset = "next_preset"
    case tapTempo = "tap_tempo"
    case toggleTuner = "toggle_tuner"
    case looperCycle = "looper_cycle"
    case looperStop = "looper_stop"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .toggleDenoise: return "Toggle Denoiser"
        case .toggleGate: return "Toggle Gate"
        case .toggleComp: return "Toggle Comp"
        case .toggleOct: return "Toggle Octave"
        case .toggleWah: return "Toggle Auto-Wah"
        case .toggleDrive: return "Toggle Drive"
        case .toggleAmp: return "Toggle Amp"
        case .toggleCab: return "Toggle Cab"
        case .toggleEQ: return "Toggle EQ"
        case .toggleMod: return "Toggle Mod"
        case .toggleLoFi: return "Toggle Lo-Fi"
        case .toggleDelay: return "Toggle Delay"
        case .toggleReverb: return "Toggle Reverb"
        case .prevPreset: return "Previous Preset"
        case .nextPreset: return "Next Preset"
        case .tapTempo: return "Tap Tempo"
        case .toggleTuner: return "Toggle Tuner"
        case .looperCycle: return "Looper Rec/Play/Ovr"
        case .looperStop: return "Looper Stop"
        }
    }

    var block: EffectBlock? {
        switch self {
        case .toggleDenoise: return .denoise
        case .toggleGate: return .gate
        case .toggleComp: return .comp
        case .toggleOct: return .oct
        case .toggleWah: return .wah
        case .toggleDrive: return .drive
        case .toggleAmp: return .amp
        case .toggleCab: return .cab
        case .toggleEQ: return .eq
        case .toggleMod: return .mod
        case .toggleLoFi: return .lofi
        case .toggleDelay: return .delay
        case .toggleReverb: return .reverb
        default: return nil
        }
    }
}

/// CoreMIDI listener with CC Learn support for USB and Bluetooth MIDI footswitches.
final class MIDIManager: ObservableObject {
    private static let storeKey = "tonevault.midiMappings"

    @Published var mappings: [MIDIAction: Int] = [:]
    @Published var learningAction: MIDIAction? = nil
    @Published var connectedSources: [String] = []
    @Published var lastEventText: String = "No MIDI CC received yet"

    var onTrigger: ((MIDIAction) -> Void)?

    private var client: MIDIClientRef = 0
    private var inputPort: MIDIPortRef = 0

    init() {
        loadMappings()
        setupMIDI()
    }

    deinit {
        if inputPort != 0 { MIDIPortDispose(inputPort) }
        if client != 0 { MIDIClientDispose(client) }
    }

    func startLearn(for action: MIDIAction) {
        learningAction = (learningAction == action) ? nil : action
    }

    func cancelLearn() {
        learningAction = nil
    }

    func clearMapping(for action: MIDIAction) {
        mappings.removeValue(forKey: action)
        saveMappings()
    }

    func clearAllMappings() {
        mappings.removeAll()
        learningAction = nil
        saveMappings()
    }

    private func loadMappings() {
        guard let data = UserDefaults.standard.data(forKey: Self.storeKey),
              let raw = try? JSONDecoder().decode([String: Int].self, from: data) else { return }
        var out: [MIDIAction: Int] = [:]
        for (k, v) in raw {
            if let a = MIDIAction(rawValue: k) { out[a] = v }
        }
        mappings = out
    }

    private func saveMappings() {
        var raw: [String: Int] = [:]
        for (k, v) in mappings { raw[k.rawValue] = v }
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: Self.storeKey)
        }
    }

    private func setupMIDI() {
        let status = MIDIClientCreateWithBlock("ToneVaultMIDI" as CFString, &client) { [weak self] _ in
            DispatchQueue.main.async { self?.connectAllSources() }
        }
        guard status == noErr else { return }

        let portStatus = MIDIInputPortCreateWithProtocol(
            client,
            "ToneVaultInput" as CFString,
            ._1_0,
            &inputPort
        ) { [weak self] eventListPtr, _ in
            self?.handleEventList(eventListPtr)
        }
        guard portStatus == noErr else { return }
        connectAllSources()
    }

    func connectAllSources() {
        guard inputPort != 0 else { return }
        let count = MIDIGetNumberOfSources()
        var names: [String] = []
        for i in 0..<count {
            let src = MIDIGetSource(i)
            guard src != 0 else { continue }
            MIDIPortConnectSource(inputPort, src, nil)
            var cfName: Unmanaged<CFString>?
            if MIDIObjectGetStringProperty(src, kMIDIPropertyDisplayName, &cfName) == noErr,
               let n = cfName?.takeRetainedValue() as String? {
                names.append(n)
            } else {
                names.append("MIDI Source \(i + 1)")
            }
        }
        connectedSources = names
    }

    private func handleEventList(_ listPtr: UnsafePointer<MIDIEventList>) {
        let numPackets = listPtr.pointee.numPackets
        guard numPackets > 0, let packetOffset = MemoryLayout<MIDIEventList>.offset(of: \.packet) else { return }
        var ptr = UnsafeRawPointer(listPtr)
            .advanced(by: packetOffset)
            .assumingMemoryBound(to: MIDIEventPacket.self)

        for idx in 0..<numPackets {
            let wordCount = Int(ptr.pointee.wordCount)
            if wordCount > 0 {
                withUnsafeBytes(of: ptr.pointee.words) { raw in
                    let words = raw.bindMemory(to: UInt32.self)
                    for w in 0..<min(wordCount, words.count) {
                        let word = words[w]
                        let mt = (word >> 28) & 0xF
                        // MIDI 1.0 Channel Voice message in UMP format
                        if mt == 0x2 {
                            let status = UInt8((word >> 16) & 0xFF)
                            let data1 = UInt8((word >> 8) & 0xFF)
                            let data2 = UInt8(word & 0xFF)
                            if (status & 0xF0) == 0xB0 {
                                let cc = Int(data1 & 0x7F)
                                let val = Int(data2 & 0x7F)
                                DispatchQueue.main.async {
                                    self.handleCC(cc: cc, value: val)
                                }
                            }
                        }
                    }
                }
            }
            if idx + 1 < numPackets {
                ptr = UnsafePointer(MIDIEventPacketNext(ptr))
            }
        }
    }

    private func handleCC(cc: Int, value: Int) {
        lastEventText = "CC \(cc)  val \(value)"
        if let learning = learningAction {
            // Bind on button press or knob movement
            mappings[learning] = cc
            learningAction = nil
            saveMappings()
            return
        }
        // Trigger momentary/toggle actions on press (val >= 64)
        guard value >= 64 else { return }
        for (action, mappedCC) in mappings where mappedCC == cc {
            onTrigger?(action)
        }
    }
}
