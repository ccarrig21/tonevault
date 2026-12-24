import AudioToolbox
import AVFoundation
import CoreAudioKit

extension Notification.Name {
    static let toneVaultStateChanged = Notification.Name("toneVaultStateChanged")
}

struct ParamSpec {
    let name: String
    let min: Float, max: Float, def: Float
    let unit: String
}

enum EffectBlock: Int, CaseIterable, Identifiable {
    case gate = 0, comp, drive, amp, cab, mod, delay, reverb, denoise, eq, oct, wah, lofi
    var id: Int { rawValue }

    var shortName: String {
        switch self {
        case .denoise: return "DNS"
        case .gate: return "GATE"
        case .comp: return "COMP"
        case .oct: return "OCT"
        case .wah: return "WAH"
        case .drive: return "DRIVE"
        case .amp: return "AMP"
        case .cab: return "CAB"
        case .eq: return "EQ"
        case .mod: return "MOD"
        case .lofi: return "LOFI"
        case .delay: return "DLY"
        case .reverb: return "REV"
        }
    }

    var title: String {
        switch self {
        case .denoise: return "Spectral Denoiser"
        case .gate: return "Noise Gate"
        case .comp: return "Compressor"
        case .oct: return "Octave"
        case .wah: return "Auto-Wah"
        case .drive: return "Overdrive"
        case .amp: return "NAM Amp"
        case .cab: return "Cab IR"
        case .eq: return "7-Band EQ"
        case .mod: return "Modulation"
        case .lofi: return "Lo-Fi Tape"
        case .delay: return "Stereo Delay"
        case .reverb: return "Stereo Reverb"
        }
    }

    var icon: String {
        switch self {
        case .denoise: return "wand.and.stars"
        case .gate: return "door.left.hand.closed"
        case .comp: return "arrow.down.right.and.arrow.up.left"
        case .oct: return "arrow.up.arrow.down"
        case .wah: return "waveform.path.ecg"
        case .drive: return "flame.fill"
        case .amp: return "waveform"
        case .cab: return "hifispeaker.fill"
        case .eq: return "slider.vertical.3"
        case .mod: return "wind"
        case .lofi: return "cassette"
        case .delay: return "repeat"
        case .reverb: return "sparkles"
        }
    }

    var enableParamIndex: Int {
        switch self {
        case .denoise: return 42
        case .eq: return 47
        case .oct: return 48
        case .wah: return 49
        case .lofi: return 50
        default: return 6 + rawValue
        }
    }

    var knobIndices: [Int] {
        switch self {
        case .denoise: return [43, 44, 45, 46]
        case .gate:    return [1, 14]
        case .comp:    return [15, 16, 17, 18, 19, 20]
        case .oct:     return [60, 61, 62]
        case .wah:     return [64, 65, 66, 67]
        case .drive:   return [21, 22, 23]
        case .amp:     return [0, 2, 3, 4, 5]
        case .cab:     return [25, 26, 27, 75, 76, 77]
        case .eq:      return [51, 52, 53, 54, 55, 56, 57, 58]
        case .mod:     return [29, 30, 31]
        case .lofi:    return [68, 69, 70, 71, 72]
        case .delay:   return [33, 34, 35, 36]
        case .reverb:  return [38, 39, 40, 41]
        }
    }

    var modeParamIndex: Int? {
        switch self {
        case .drive:  return 24
        case .mod:    return 28
        case .delay:  return 32
        case .reverb: return 37
        case .oct:    return 59
        case .wah:    return 63
        default:      return nil
        }
    }

    var modeOptions: [String] {
        switch self {
        case .drive:  return ["Tube", "Klone", "Fuzz", "Dist", "Boost"]
        case .mod:    return ["Chorus", "Flanger", "Tremolo", "Phaser", "Vibrato", "Rotary"]
        case .delay:  return ["Digital", "Tape", "Ping-Pong", "Analog", "Slap"]
        case .reverb: return ["Room", "Plate", "Hall", "Spring", "Shimmer"]
        case .oct:    return ["Sub -1", "Oct +1", "Dual"]
        case .wah:    return ["Env Up", "Env Down", "LFO"]
        default:      return []
        }
    }
}

public final class ToneVaultAudioUnit: AUAudioUnit {
    static let noiseBinCount = 129
    static let defaultChainOrder: [Int] = [8, 0, 1, 10, 11, 2, 3, 4, 9, 5, 12, 6, 7]

    static let specs: [ParamSpec] = [
        // 0..5 Legacy core
        .init(name: "Input", min: -20, max: 20, def: 0, unit: "dB"),
        .init(name: "Threshold", min: -90, max: -30, def: -70, unit: "dB"),
        .init(name: "Bass", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "Mid", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "Treble", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "Output", min: -24, max: 12, def: 0, unit: "dB"),
        // 6..13 Block enables
        .init(name: "Gate On", min: 0, max: 1, def: 1, unit: ""),
        .init(name: "Comp On", min: 0, max: 1, def: 0, unit: ""),
        .init(name: "Drive On", min: 0, max: 1, def: 0, unit: ""),
        .init(name: "Amp On", min: 0, max: 1, def: 1, unit: ""),
        .init(name: "Cab On", min: 0, max: 1, def: 1, unit: ""),
        .init(name: "Mod On", min: 0, max: 1, def: 0, unit: ""),
        .init(name: "Delay On", min: 0, max: 1, def: 0, unit: ""),
        .init(name: "Reverb On", min: 0, max: 1, def: 0, unit: ""),
        // 14 Gate extra
        .init(name: "Release", min: 10, max: 300, def: 60, unit: "ms"),
        // 15..20 Compressor
        .init(name: "Threshold", min: -48, max: 0, def: -22, unit: "dB"),
        .init(name: "Ratio", min: 1, max: 12, def: 4, unit: ":1"),
        .init(name: "Attack", min: 1, max: 80, def: 10, unit: "ms"),
        .init(name: "Release", min: 30, max: 400, def: 120, unit: "ms"),
        .init(name: "Makeup", min: -12, max: 18, def: 3, unit: "dB"),
        .init(name: "Mix", min: 0, max: 100, def: 100, unit: "%"),
        // 21..24 Overdrive
        .init(name: "Drive", min: 0, max: 100, def: 45, unit: "%"),
        .init(name: "Tone", min: 0, max: 100, def: 55, unit: "%"),
        .init(name: "Level", min: -12, max: 18, def: 0, unit: "dB"),
        .init(name: "Drive Mode", min: 0, max: 4, def: 0, unit: ""),
        // 25..27 Cab IR
        .init(name: "Lo-Cut", min: 20, max: 400, def: 80, unit: "Hz"),
        .init(name: "Hi-Cut", min: 2000, max: 18000, def: 9500, unit: "Hz"),
        .init(name: "Level", min: -18, max: 12, def: 0, unit: "dB"),
        // 28..31 Modulation
        .init(name: "Mod Mode", min: 0, max: 5, def: 0, unit: ""),
        .init(name: "Rate", min: 0.1, max: 8.0, def: 1.2, unit: "Hz"),
        .init(name: "Depth", min: 0, max: 100, def: 50, unit: "%"),
        .init(name: "Mix", min: 0, max: 100, def: 45, unit: "%"),
        // 32..36 Delay
        .init(name: "Delay Mode", min: 0, max: 4, def: 1, unit: ""),
        .init(name: "Time", min: 20, max: 1200, def: 360, unit: "ms"),
        .init(name: "Feedback", min: 0, max: 92, def: 38, unit: "%"),
        .init(name: "Tone", min: 500, max: 12000, def: 4200, unit: "Hz"),
        .init(name: "Mix", min: 0, max: 100, def: 28, unit: "%"),
        // 37..41 Reverb
        .init(name: "Rev Mode", min: 0, max: 4, def: 1, unit: ""),
        .init(name: "Decay", min: 0.2, max: 8.0, def: 2.2, unit: "s"),
        .init(name: "Pre-Delay", min: 0, max: 120, def: 20, unit: "ms"),
        .init(name: "Damping", min: 1000, max: 14000, def: 6500, unit: "Hz"),
        .init(name: "Mix", min: 0, max: 100, def: 25, unit: "%"),
        // 42..46 Spectral Denoiser
        .init(name: "Denoise On", min: 0, max: 1, def: 0, unit: ""),
        .init(name: "Reduction", min: 0, max: 42, def: 24, unit: "dB"),
        .init(name: "Sensitivity", min: -12, max: 18, def: 3, unit: "dB"),
        .init(name: "Smooth", min: 0, max: 100, def: 45, unit: "%"),
        .init(name: "Mix", min: 0, max: 100, def: 100, unit: "%"),
        // 47..50 New block enables
        .init(name: "EQ On", min: 0, max: 1, def: 0, unit: ""),
        .init(name: "Octave On", min: 0, max: 1, def: 0, unit: ""),
        .init(name: "Auto-Wah On", min: 0, max: 1, def: 0, unit: ""),
        .init(name: "Lo-Fi On", min: 0, max: 1, def: 0, unit: ""),
        // 51..58 7-Band Graphic EQ
        .init(name: "100", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "200", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "400", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "800", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "1.6k", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "3.2k", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "6.4k", min: -12, max: 12, def: 0, unit: "dB"),
        .init(name: "Level", min: -12, max: 12, def: 0, unit: "dB"),
        // 59..62 Octave / Pitch Shifter
        .init(name: "Oct Mode", min: 0, max: 2, def: 0, unit: ""),
        .init(name: "Dry", min: 0, max: 100, def: 100, unit: "%"),
        .init(name: "Octave", min: 0, max: 100, def: 50, unit: "%"),
        .init(name: "Tone", min: 800, max: 12000, def: 5500, unit: "Hz"),
        // 63..67 Auto-Wah / Envelope Filter
        .init(name: "Wah Mode", min: 0, max: 2, def: 0, unit: ""),
        .init(name: "Sens/Rate", min: 0, max: 100, def: 55, unit: "%"),
        .init(name: "Reso", min: 10, max: 95, def: 65, unit: "%"),
        .init(name: "Range", min: 0, max: 100, def: 70, unit: "%"),
        .init(name: "Mix", min: 0, max: 100, def: 80, unit: "%"),
        // 68..72 Lo-Fi / Vintage Tape
        .init(name: "Drive", min: 0, max: 100, def: 25, unit: "%"),
        .init(name: "Crush", min: 0, max: 100, def: 0, unit: "%"),
        .init(name: "Wobble", min: 0, max: 100, def: 35, unit: "%"),
        .init(name: "Tone", min: 600, max: 12000, def: 5200, unit: "Hz"),
        .init(name: "Mix", min: 0, max: 100, def: 60, unit: "%"),
        // 73..74 Stereo Output Mode
        .init(name: "Stereo Mode", min: 0, max: 2, def: 1, unit: ""),
        .init(name: "Width", min: 0, max: 200, def: 100, unit: "%"),
        // 75..77 Dual-IR Cab & Wet/Dry Blend
        .init(name: "Blend", min: 0, max: 100, def: 0, unit: "%"),
        .init(name: "Dry", min: 0, max: 100, def: 0, unit: "%"),
        .init(name: "Spread", min: 0, max: 100, def: 0, unit: "%"),
        // 78..79 Tempo & Delay Note-Division Sync
        .init(name: "BPM", min: 40, max: 240, def: 120, unit: "BPM"),
        .init(name: "Delay Sync", min: 0, max: 5, def: 0, unit: ""),
    ]

    private let engine: NAMEngineRef = NAMEngineCreate()
    private var inBuses: AUAudioUnitBusArray!
    private var outBuses: AUAudioUnitBusArray!
    private var tree: AUParameterTree!
    private(set) var params: [AUParameter] = []
    private var inScratch: AVAudioPCMBuffer?
    private var outScratch: AVAudioPCMBuffer?
    private let loadQueue = DispatchQueue(label: "tonevault.load", qos: .userInitiated)
    private var activeSampleRate: Double = 48000.0
    private var loadedIRURL: URL?
    private var loadedIRURLB: URL?
    private var lastHostTempo: Float = 0

    // Lightweight metering & input channel select (0: Ch 1, 1: Ch 2, 2: Stereo L+R)
    var inputChannel: Int = 2
    private(set) var inputPeak: Float = 0
    private(set) var outputPeak: Float = 0
    private var inputClipFlag: Bool = false

    private(set) var modelName: String?
    private(set) var irName: String?
    private(set) var irBName: String?
    private(set) var presetName: String = "Default"
    private(set) var chainOrder: [Int] = ToneVaultAudioUnit.defaultChainOrder
    var sampleRate: Double { activeSampleRate }

    public override init(componentDescription: AudioComponentDescription,
                         options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let inBus = try AUAudioUnitBus(format: fmt)
        let outBus = try AUAudioUnitBus(format: fmt)
        inBus.maximumChannelCount = 2
        outBus.maximumChannelCount = 2
        inBuses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inBus])
        outBuses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outBus])

        let eng = engine
        params = Self.specs.enumerated().map { i, s in
            let p = AUParameterTree.createParameter(
                withIdentifier: "p\(i)", name: s.name, address: AUParameterAddress(i),
                min: s.min, max: s.max, unit: .generic, unitName: nil,
                flags: [.flag_IsReadable, .flag_IsWritable], valueStrings: nil, dependentParameters: nil)
            p.value = s.def
            NAMEngineSetParam(eng, Int32(i), s.def)
            return p
        }
        tree = AUParameterTree.createTree(withChildren: params)
        tree.implementorValueObserver = { p, v in NAMEngineSetParam(eng, Int32(p.address), v) }
        parameterTree = tree
        let initOrder = Self.defaultChainOrder.map { Int32($0) }
        initOrder.withUnsafeBufferPointer { ptr in
            NAMEngineSetChainOrder(eng, ptr.baseAddress, Int32(ptr.count))
        }
        maximumFramesToRender = 4096
    }

    deinit { NAMEngineDestroy(engine) }

    public override var inputBusses: AUAudioUnitBusArray { inBuses }
    public override var outputBusses: AUAudioUnitBusArray { outBuses }

    public override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        let fmt = outBuses[0].format
        let srChanged = abs(fmt.sampleRate - activeSampleRate) > 1.0
        activeSampleRate = fmt.sampleRate
        NAMEnginePrepare(engine, fmt.sampleRate, Int32(maximumFramesToRender))
        inScratch = AVAudioPCMBuffer(pcmFormat: inBuses[0].format, frameCapacity: maximumFramesToRender)
        outScratch = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: maximumFramesToRender)
        if srChanged {
            if let irURL = loadedIRURL { loadIR(url: irURL) }
            if let irURLB = loadedIRURLB { loadIRB(url: irURLB) }
        }
    }

    public override func deallocateRenderResources() {
        super.deallocateRenderResources()
        inScratch = nil; outScratch = nil
        inputPeak = 0; outputPeak = 0
        inputClipFlag = false
    }

    public override var internalRenderBlock: AUInternalRenderBlock {
        let eng = engine
        return { [unowned self] flags, ts, frames, _, outList, _, pull in
            guard let pull, let inBuf = self.inScratch, let outBuf = self.outScratch else {
                return kAudioUnitErr_Uninitialized
            }
            guard frames <= inBuf.frameCapacity, frames <= outBuf.frameCapacity else {
                return kAudioUnitErr_TooManyFramesToProcess
            }
            let bytes = frames * 4
            let inABL = inBuf.mutableAudioBufferList
            let inList = UnsafeMutableAudioBufferListPointer(inABL)
            for i in 0..<inList.count { inList[i].mDataByteSize = bytes }
            let st = pull(flags, ts, frames, 0, inABL)
            if st != noErr { return st }

            let out = UnsafeMutableAudioBufferListPointer(outList)
            let spare = UnsafeMutableAudioBufferListPointer(outBuf.mutableAudioBufferList)
            for i in 0..<out.count {
                out[i].mDataByteSize = bytes
                if out[i].mData == nil, i < spare.count { out[i].mData = spare[i].mData }
            }
            let stereoIn = (self.inputChannel == 2 && inList.count >= 2)
            let chIdx = (self.inputChannel == 1 && inList.count >= 2) ? 1 : 0
            guard out.count > 0, inList.count > 0,
                  let inL = inList[stereoIn ? 0 : chIdx].mData?.assumingMemoryBound(to: Float.self),
                  let l = out[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let inR = (stereoIn ? inList[1].mData?.assumingMemoryBound(to: Float.self) : nil) ?? inL
            let r = out.count > 1 ? (out[1].mData?.assumingMemoryBound(to: Float.self) ?? l) : l

            // Sync AUv3 host tempo (real-time safe atomic store)
            if let ctx = self.musicalContextBlock {
                var tempo: Double = 0
                if ctx(&tempo, nil, nil, nil, nil, nil), tempo >= 40.0, tempo <= 240.0 {
                    let t = Float(tempo)
                    if abs(t - self.lastHostTempo) > 0.25 {
                        self.lastHostTempo = t
                        NAMEngineSetParam(eng, 78, t)
                    }
                }
            }

            let n = Int(frames)
            var inMax: Float = 0
            for i in 0..<n {
                let a = max(abs(inL[i]), abs(inR[i]))
                if a > inMax { inMax = a }
            }
            if inMax >= 0.99 { self.inputClipFlag = true }
            NAMEngineProcessStereo(eng, inL, inR, l, r, Int32(frames))
            var outMax: Float = 0
            for i in 0..<n {
                let a = max(abs(l[i]), abs(r[i]))
                if a > outMax { outMax = a }
            }
            self.inputPeak = max(inMax, self.inputPeak * 0.85)
            self.outputPeak = max(outMax, self.outputPeak * 0.85)
            return noErr
        }
    }

    func consumeInputClip() -> Bool {
        let hit = inputClipFlag
        inputClipFlag = false
        return hit
    }

    // MARK: - Clickless Fade & Tail Reset
    func setOutputFade(muted: Bool) {
        NAMEngineSetOutputFade(engine, muted)
    }

    func resetBuffers() {
        NAMEngineReset(engine)
        inputPeak = 0
        outputPeak = 0
    }

    // MARK: - Spectral Denoiser Controls
    var noiseLearnState: Int { Int(NAMEngineGetNoiseLearnState(engine)) }
    var noiseLearnProgress: Double { Double(NAMEngineGetNoiseLearnProgress(engine)) }

    func startNoiseLearn(seconds: Float = 1.5) {
        NAMEngineStartNoiseLearn(engine, seconds)
    }

    func clearNoiseProfile() {
        NAMEngineClearNoiseProfile(engine)
    }

    // MARK: - Chromatic Tuner Controls
    func setTuner(enabled: Bool, mute: Bool) {
        NAMEngineSetTunerEnabled(engine, enabled, mute)
    }

    func tunerState() -> (freq: Float, clarity: Float) {
        var f: Float = 0
        var c: Float = 0
        NAMEngineGetTunerState(engine, &f, &c)
        return (f, c)
    }

    // MARK: - Stereo Phrase Looper (standalone app only)
    var looperState: Int { Int(NAMEngineGetLooperState(engine)) }
    var looperProgress: Float { NAMEngineGetLooperProgress(engine) }
    var looperLength: Int { Int(NAMEngineGetLooperLength(engine)) }

    func enableLooper(maxSeconds: Double = 30.0) {
        NAMEngineEnableLooper(engine, maxSeconds)
    }

    func looperAction(_ action: Int) {
        NAMEngineLooperAction(engine, Int32(action))
    }

    func setLooperLevel(_ level: Float) {
        NAMEngineLooperSetLevel(engine, level)
    }

    func exportLoopAudio() -> (left: [Float], right: [Float])? {
        let len = looperLength
        guard len > 0 else { return nil }
        var left = [Float](repeating: 0, count: len)
        var right = [Float](repeating: 0, count: len)
        let copied = left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                Int(NAMEngineCopyLooperAudio(engine, lPtr.baseAddress, rPtr.baseAddress, Int32(len)))
            }
        }
        guard copied > 0 else { return nil }
        if copied < len {
            left = Array(left.prefix(copied))
            right = Array(right.prefix(copied))
        }
        return (left, right)
    }

    // MARK: - NAM Model Loading
    func loadModel(url: URL?, completion: ((Bool) -> Void)? = nil) {
        loadQueue.async {
            let ok = NAMEngineLoadModel(self.engine, url?.path ?? "")
            DispatchQueue.main.async {
                if ok { self.modelName = url?.deletingPathExtension().lastPathComponent }
                NotificationCenter.default.post(name: .toneVaultStateChanged, object: self)
                completion?(ok)
            }
        }
    }

    // MARK: - Cab IR Loading & Resampling
    func loadIR(url: URL?, completion: ((Bool) -> Void)? = nil) {
        let targetSR = activeSampleRate
        loadQueue.async {
            guard let url else {
                _ = NAMEngineLoadIR(self.engine, nil, 0)
                DispatchQueue.main.async {
                    self.loadedIRURL = nil
                    self.irName = nil
                    NotificationCenter.default.post(name: .toneVaultStateChanged, object: self)
                    completion?(true)
                }
                return
            }
            guard let samples = Self.decodeIR(url: url, targetSampleRate: targetSR), !samples.isEmpty else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let ok = samples.withUnsafeBufferPointer { ptr in
                NAMEngineLoadIR(self.engine, ptr.baseAddress, Int32(ptr.count))
            }
            DispatchQueue.main.async {
                if ok {
                    self.loadedIRURL = url
                    self.irName = url.deletingPathExtension().lastPathComponent
                }
                NotificationCenter.default.post(name: .toneVaultStateChanged, object: self)
                completion?(ok)
            }
        }
    }

    func loadIRB(url: URL?, completion: ((Bool) -> Void)? = nil) {
        let targetSR = activeSampleRate
        loadQueue.async {
            guard let url else {
                _ = NAMEngineLoadIRB(self.engine, nil, 0)
                DispatchQueue.main.async {
                    self.loadedIRURLB = nil
                    self.irBName = nil
                    NotificationCenter.default.post(name: .toneVaultStateChanged, object: self)
                    completion?(true)
                }
                return
            }
            guard let samples = Self.decodeIR(url: url, targetSampleRate: targetSR), !samples.isEmpty else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let ok = samples.withUnsafeBufferPointer { ptr in
                NAMEngineLoadIRB(self.engine, ptr.baseAddress, Int32(ptr.count))
            }
            DispatchQueue.main.async {
                if ok {
                    self.loadedIRURLB = url
                    self.irBName = url.deletingPathExtension().lastPathComponent
                }
                NotificationCenter.default.post(name: .toneVaultStateChanged, object: self)
                completion?(ok)
            }
        }
    }

    private static func decodeIR(url: URL, targetSampleRate: Double) -> [Float]? {
        do {
            let file = try AVAudioFile(forReading: url)
            let srcFmt = file.processingFormat
            let maxRead = AVAudioFrameCount(min(Double(file.length), srcFmt.sampleRate * 1.0))
            guard maxRead > 0, let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: maxRead) else { return nil }
            try file.read(into: srcBuf, frameCount: maxRead)

            guard let dstFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate, channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: srcFmt, to: dstFmt) else { return nil }

            let ratio = targetSampleRate / srcFmt.sampleRate
            let outCap = AVAudioFrameCount(ceil(Double(srcBuf.frameLength) * ratio)) + 64
            guard let dstBuf = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: outCap) else { return nil }

            var provided = false
            var convErr: NSError?
            converter.convert(to: dstBuf, error: &convErr) { _, outStatus in
                if provided {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return srcBuf
            }
            guard convErr == nil, dstBuf.frameLength > 0, let ptr = dstBuf.floatChannelData?[0] else { return nil }
            return Array(UnsafeBufferPointer(start: ptr, count: Int(dstBuf.frameLength)))
        } catch {
            return nil
        }
    }

    // MARK: - Chain Order & Presets
    func setChainOrder(_ order: [Int]) {
        let valid = Set(EffectBlock.allCases.map(\.rawValue))
        var normalized: [Int] = []
        var seen = Set<Int>()
        for id in order where valid.contains(id) && seen.insert(id).inserted {
            normalized.append(id)
        }
        // Auto-migrate older 8- or 9-block presets by inserting any missing blocks in default slots
        let defaults: [(id: Int, anchorAfter: Int?)] = [
            (EffectBlock.denoise.rawValue, nil),
            (EffectBlock.oct.rawValue, EffectBlock.comp.rawValue),
            (EffectBlock.wah.rawValue, EffectBlock.oct.rawValue),
            (EffectBlock.eq.rawValue, EffectBlock.cab.rawValue),
            (EffectBlock.lofi.rawValue, EffectBlock.mod.rawValue),
        ]
        for item in defaults where !seen.contains(item.id) {
            if let after = item.anchorAfter, let idx = normalized.firstIndex(of: after) {
                normalized.insert(item.id, at: idx + 1)
            } else {
                normalized.insert(item.id, at: item.anchorAfter == nil ? 0 : normalized.count)
            }
            seen.insert(item.id)
        }
        for id in Self.defaultChainOrder where !seen.contains(id) {
            normalized.append(id)
            seen.insert(id)
        }
        guard normalized.count == EffectBlock.allCases.count else { return }
        chainOrder = normalized
        let cOrder = normalized.map { Int32($0) }
        cOrder.withUnsafeBufferPointer { ptr in
            NAMEngineSetChainOrder(engine, ptr.baseAddress, Int32(ptr.count))
        }
        NotificationCenter.default.post(name: .toneVaultStateChanged, object: self)
    }

    func applyPreset(_ preset: RigPreset) {
        setChainOrder(preset.chainOrder)
        for (i, s) in Self.specs.enumerated() where i < params.count {
            params[i].value = s.def
        }
        for (idx, val) in preset.params where idx < params.count {
            params[idx].value = val
        }
        if let m = preset.modelName, let u = ModelStore.url(named: m) { loadModel(url: u) }
        if let i = preset.irName, let u = IRStore.url(named: i) { loadIR(url: u) }
        if let b = preset.irBName, let u = IRStore.url(named: b) { loadIRB(url: u) }
        presetName = preset.name
        NotificationCenter.default.post(name: .toneVaultStateChanged, object: self)
    }

    func snapshotPreset(named name: String) -> RigPreset {
        var map: [Int: Float] = [:]
        for (i, p) in params.enumerated() { map[i] = p.value }
        presetName = name
        NotificationCenter.default.post(name: .toneVaultStateChanged, object: self)
        return RigPreset(name: name, isFactory: false, category: "user", summary: nil,
                         chainOrder: chainOrder, params: map, modelName: modelName, irName: irName, irBName: irBName)
    }

    func exportNoiseProfile() -> Data? {
        var bins = [Float](repeating: 0, count: Self.noiseBinCount)
        let got = bins.withUnsafeMutableBufferPointer { ptr in
            Int(NAMEngineGetNoiseProfile(engine, ptr.baseAddress, Int32(ptr.count)))
        }
        guard got == Self.noiseBinCount else { return nil }
        return bins.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    func importNoiseProfile(_ data: Data) {
        guard data.count == Self.noiseBinCount * MemoryLayout<Float>.size else { return }
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Float.self)
            NAMEngineSetNoiseProfile(engine, ptr.baseAddress, Int32(ptr.count))
        }
        NotificationCenter.default.post(name: .toneVaultStateChanged, object: self)
    }

    public override var fullState: [String: Any]? {
        get {
            var s = super.fullState ?? [:]
            if let n = modelName { s["modelName"] = n }
            if let ir = irName { s["irName"] = ir }
            if let irB = irBName { s["irBName"] = irB }
            s["chainOrder"] = chainOrder
            s["presetName"] = presetName
            if let data = exportNoiseProfile() { s["noiseProfile"] = data }
            return s
        }
        set {
            super.fullState = newValue
            if let o = newValue?["chainOrder"] as? [Int] { setChainOrder(o) }
            if let p = newValue?["presetName"] as? String { presetName = p }
            if let n = newValue?["modelName"] as? String, let u = ModelStore.url(named: n) { loadModel(url: u) }
            if let ir = newValue?["irName"] as? String, let u = IRStore.url(named: ir) { loadIR(url: u) }
            if let irB = newValue?["irBName"] as? String, let u = IRStore.url(named: irB) { loadIRB(url: u) }
            if let data = newValue?["noiseProfile"] as? Data { importNoiseProfile(data) }
        }
    }
}