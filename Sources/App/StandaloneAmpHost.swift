import AVFoundation
import AudioToolbox
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class StandaloneAmpHost: ObservableObject {
    private static let standaloneDesc = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x546e7653,      // 'TnvS' (distinct from AUv3 'Tnv1' so it runs in-process)
        componentManufacturer: 0x546e7674, // 'Tnvt'
        componentFlags: 0,
        componentFlagsMask: 0
    )

    private static var registered = false
    private static let rigKey = "standalone_last_rig_v1"
    private static let noiseKey = "standalone_noise_profile_v1"
    private static let inChKey = "standalone_input_channel_v1"
    private static let bufSizeKey = "standalone_buffer_size_v1"
    static let bufferSizes = [64, 128, 256, 512]

    private let engine = AVAudioEngine()
    private var avUnit: AVAudioUnit?
    private(set) var audioUnit: ToneVaultAudioUnit?
    @Published private(set) var pluginModel: PluginModel?
    let midi = MIDIManager()

    @Published private(set) var isRunning = false
    @Published private(set) var isStarting = false
    @Published private(set) var statusError: String?
    @Published private(set) var routeLabel = "Stopped"
    @Published private(set) var latencyLabel = ""
    @Published private(set) var feedbackRisk = false
    @Published private(set) var inputChannelCount = 1
    @Published var inputChannel: Int = 0 {
        didSet {
            audioUnit?.inputChannel = inputChannel
            UserDefaults.standard.set(inputChannel, forKey: Self.inChKey)
        }
    }
    @Published var bufferSize: Int = 128 {
        didSet {
            UserDefaults.standard.set(bufferSize, forKey: Self.bufSizeKey)
            applyBufferDuration()
        }
    }
    @Published private(set) var inLevel: Double = 0
    @Published private(set) var outLevel: Double = 0
    @Published private(set) var inputClipped = false

    // Phrase looper UI state (standalone only)
    @Published var showLooper = false
    @Published private(set) var looperState = 0
    @Published private(set) var looperProgress: Double = 0
    @Published private(set) var looperLength = 0
    @Published var looperLevel: Double = 0.85 {
        didSet { audioUnit?.setLooperLevel(Float(looperLevel)) }
    }

    private var clipHoldUntil: TimeInterval = 0
    private var meterTimer: Timer?
    private var stateObs: NSObjectProtocol?
    private var routeObs: NSObjectProtocol?
    private var interruptObs: NSObjectProtocol?
    private var paramToken: AUParameterObserverToken?
    private var saveWork: DispatchWorkItem?
    private var graphWired = false
    private var stopGeneration = 0

    init() {
        inputChannel = UserDefaults.standard.integer(forKey: Self.inChKey)
        let savedBuf = UserDefaults.standard.integer(forKey: Self.bufSizeKey)
        if Self.bufferSizes.contains(savedBuf) {
            bufferSize = savedBuf
        }
        if !Self.registered {
            AUAudioUnit.registerSubclass(
                ToneVaultAudioUnit.self,
                as: Self.standaloneDesc,
                name: "ToneVault Standalone",
                version: 1
            )
            Self.registered = true
        }
        installSessionObservers()
        wireMIDI()
        instantiateUnit()
    }

    deinit {
        meterTimer?.invalidate()
        saveWork?.cancel()
        if let stateObs { NotificationCenter.default.removeObserver(stateObs) }
        if let routeObs { NotificationCenter.default.removeObserver(routeObs) }
        if let interruptObs { NotificationCenter.default.removeObserver(interruptObs) }
        engine.stop()
    }

    private func wireMIDI() {
        midi.onTrigger = { [weak self] action in
            Task { @MainActor in
                guard let self, let model = self.pluginModel else { return }
                if let blk = action.block {
                    model.toggle(blk)
                    return
                }
                switch action {
                case .prevPreset: model.stepPreset(by: -1)
                case .nextPreset: model.stepPreset(by: 1)
                case .tapTempo: model.tapTempo()
                case .toggleTuner:
                    if model.modal == .tuner { model.closeModal() }
                    else { model.open(.tuner) }
                case .looperCycle:
                    if !self.showLooper { self.showLooper = true }
                    self.looperAction(0)
                case .looperStop:
                    self.looperAction(1)
                default: break
                }
            }
        }
    }

    private func instantiateUnit() {
        AVAudioUnit.instantiate(with: Self.standaloneDesc, options: []) { [weak self] avAudioUnit, err in
            Task { @MainActor in
                guard let self else { return }
                guard let avAudioUnit, let au = avAudioUnit.auAudioUnit as? ToneVaultAudioUnit else {
                    self.statusError = err?.localizedDescription ?? "Failed to initialize audio engine."
                    return
                }
                self.avUnit = avAudioUnit
                self.audioUnit = au
                au.inputChannel = self.inputChannel
                au.enableLooper(maxSeconds: 30.0)
                au.setLooperLevel(Float(self.looperLevel))
                self.engine.attach(avAudioUnit)
                self.restoreState(into: au)

                let model = PluginModel(au: au)
                model.refreshLists()
                self.pluginModel = model

                self.stateObs = NotificationCenter.default.addObserver(
                    forName: .toneVaultStateChanged, object: au, queue: .main
                ) { [weak self] _ in
                    self?.scheduleSave()
                }
                self.paramToken = au.parameterTree?.token(byAddingParameterObserver: { [weak self] _, _ in
                    DispatchQueue.main.async { self?.scheduleSave() }
                })
                self.refreshRouteInfo()
            }
        }
    }

    func toggleAudio() {
        if isRunning {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isRunning, !isStarting else { return }
        guard avUnit != nil else {
            statusError = "Audio engine is still initializing."
            return
        }
        stopGeneration += 1
        isStarting = true
        statusError = nil

        let session = AVAudioSession.sharedInstance()
        session.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                guard granted else {
                    self.isStarting = false
                    self.statusError = "Microphone / audio input access denied. Enable it in Settings › ToneVault."
                    return
                }
                self.activateAndRun()
            }
        }
    }

    private func activateAndRun() {
        do {
            stopGeneration += 1
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers]
            )
            try? session.setPreferredSampleRate(48000)
            try? session.setPreferredIOBufferDuration(Double(bufferSize) / 48000.0)
            try session.setActive(true)

            audioUnit?.resetBuffers()
            audioUnit?.setOutputFade(muted: false)

            try wireGraph()
            engine.prepare()
            try engine.start()

            isRunning = true
            isStarting = false
            statusError = nil
            refreshRouteInfo()
            startMetering()
        } catch {
            isRunning = false
            isStarting = false
            statusError = "Could not start audio: \(error.localizedDescription)"
        }
    }

    func stop() {
        stopGeneration += 1
        let gen = stopGeneration
        stopMetering()
        isRunning = false
        isStarting = false
        inLevel = 0
        outLevel = 0

        // Sample-accurate 20 ms fade-out prevents popping when stopping loud reverb/FX tails
        audioUnit?.setOutputFade(muted: true)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            guard let self, self.stopGeneration == gen else { return }
            if self.engine.isRunning {
                self.engine.stop()
            }
            self.audioUnit?.resetBuffers()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            self.refreshRouteInfo()
        }
    }

    func cycleInputChannel() {
        guard inputChannelCount >= 2 else { return }
        inputChannel = (inputChannel + 1) % 3 // 0: CH 1, 1: CH 2, 2: ST 1+2
    }

    var inputChannelLabel: String {
        switch inputChannel {
        case 1: return "CH 2"
        case 2: return "ST"
        default: return "CH 1"
        }
    }

    private func wireGraph() throws {
        guard let avUnit else { return }
        if graphWired {
            engine.disconnectNodeInput(avUnit)
            engine.disconnectNodeInput(engine.mainMixerNode)
            graphWired = false
        }

        let inputNode = engine.inputNode
        let hwFmt = inputNode.outputFormat(forBus: 0)
        guard hwFmt.sampleRate > 0, hwFmt.channelCount > 0 else {
            throw NSError(domain: "ToneVault", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No active audio input device detected."])
        }

        inputChannelCount = Int(hwFmt.channelCount)
        if inputChannelCount < 2 && inputChannel != 0 {
            inputChannel = 0
        }

        let inCh = min(2, hwFmt.channelCount)
        guard let inFmt = AVAudioFormat(standardFormatWithSampleRate: hwFmt.sampleRate, channels: inCh),
              let outFmt = AVAudioFormat(standardFormatWithSampleRate: hwFmt.sampleRate, channels: 2) else {
            throw NSError(domain: "ToneVault", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported audio format."])
        }

        engine.connect(inputNode, to: avUnit, format: inFmt)
        engine.connect(avUnit, to: engine.mainMixerNode, format: outFmt)
        graphWired = true
    }

    private func installSessionObservers() {
        routeObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                if self.isRunning {
                    self.engine.stop()
                    do {
                        self.audioUnit?.setOutputFade(muted: false)
                        try self.wireGraph()
                        self.engine.prepare()
                        try self.engine.start()
                        self.statusError = nil
                    } catch {
                        self.isRunning = false
                        self.stopMetering()
                        self.statusError = "Audio route changed: \(error.localizedDescription)"
                    }
                }
                self.refreshRouteInfo()
            }
        }

        interruptObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = rawType.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            Task { @MainActor in
                switch type {
                case .began:
                    self.stopMetering()
                    self.engine.stop()
                    self.audioUnit?.resetBuffers()
                    self.isRunning = false
                    self.refreshRouteInfo()
                case .ended:
                    let rawOpts = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    if AVAudioSession.InterruptionOptions(rawValue: rawOpts).contains(.shouldResume) {
                        self.activateAndRun()
                    }
                default:
                    break
                }
            }
        }
    }

    private func refreshRouteInfo() {
        let session = AVAudioSession.sharedInstance()
        let inPort = session.currentRoute.inputs.first
        let outPort = session.currentRoute.outputs.first

        let inName = inPort?.portName ?? "Input"
        let srKhz = Int(round(session.sampleRate / 1000.0))
        let latMs = max(0.0, (session.ioBufferDuration + session.inputLatency + session.outputLatency) * 1000.0)

        feedbackRisk = (inPort?.portType == .builtInMic && outPort?.portType == .builtInSpeaker)

        if isRunning {
            inputChannelCount = max(1, Int(engine.inputNode.outputFormat(forBus: 0).channelCount))
            routeLabel = inName
            latencyLabel = String(format: "%d kHz · %.1f ms", srKhz > 0 ? srKhz : 48, latMs)
        } else {
            inputChannelCount = max(1, inPort?.channels?.count ?? 1)
            routeLabel = "Standby"
            latencyLabel = inPort.map { $0.portName } ?? "Tap Play to start"
        }
    }

    private func applyBufferDuration() {
        let session = AVAudioSession.sharedInstance()
        try? session.setPreferredIOBufferDuration(Double(bufferSize) / 48000.0)
        refreshRouteInfo()
    }

    func looperAction(_ action: Int) {
        audioUnit?.looperAction(action)
        if let au = audioUnit {
            looperState = au.looperState
            looperProgress = Double(au.looperProgress)
            looperLength = au.looperLength
        }
    }

    func exportLoopWAV() -> URL? {
        guard let au = audioUnit, let audio = au.exportLoopAudio() else { return nil }
        let sr = au.sampleRate > 1000 ? au.sampleRate : 48000.0
        let count = audio.left.count
        guard count > 0,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(count)),
              let ch0 = buf.floatChannelData?[0],
              let ch1 = buf.floatChannelData?[1] else { return nil }

        buf.frameLength = AVAudioFrameCount(count)
        audio.left.withUnsafeBufferPointer { lPtr in
            if let base = lPtr.baseAddress { ch0.update(from: base, count: count) }
        }
        audio.right.withUnsafeBufferPointer { rPtr in
            if let base = rPtr.baseAddress { ch1.update(from: base, count: count) }
        }

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ToneVault-Loop-\(df.string(from: Date())).wav")
        try? FileManager.default.removeItem(at: outURL)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let file = try AVAudioFile(forWriting: outURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buf)
            return outURL
        } catch {
            return nil
        }
    }

    private func startMetering() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, let au = self.audioUnit else { return }
            self.inLevel = min(1.0, Double(au.inputPeak) * 1.4)
            self.outLevel = min(1.0, Double(au.outputPeak) * 1.2)
            let now = ProcessInfo.processInfo.systemUptime
            if au.consumeInputClip() {
                self.clipHoldUntil = now + 1.2
                self.inputClipped = true
            } else if self.inputClipped && now >= self.clipHoldUntil {
                self.inputClipped = false
            }
            self.looperState = au.looperState
            self.looperProgress = Double(au.looperProgress)
            self.looperLength = au.looperLength
        }
    }

    private func stopMetering() {
        meterTimer?.invalidate()
        meterTimer = nil
        inputClipped = false
    }

    // MARK: - Standalone Rig Persistence
    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.saveStateNow()
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func saveStateNow() {
        guard let au = audioUnit else { return }
        let snap = RigPreset(
            name: au.presetName,
            isFactory: false,
            category: "user",
            summary: nil,
            chainOrder: au.chainOrder,
            params: Dictionary(uniqueKeysWithValues: au.params.enumerated().map { ($0.offset, $0.element.value) }),
            modelName: au.modelName,
            irName: au.irName,
            irBName: au.irBName
        )
        if let data = try? JSONEncoder().encode(snap) {
            UserDefaults.standard.set(data, forKey: Self.rigKey)
        }
        if let noise = au.exportNoiseProfile() {
            UserDefaults.standard.set(noise, forKey: Self.noiseKey)
        }
    }

    private func restoreState(into au: ToneVaultAudioUnit) {
        if let data = UserDefaults.standard.data(forKey: Self.rigKey),
           let rig = try? JSONDecoder().decode(RigPreset.self, from: data) {
            au.applyPreset(rig)
        }
        if let noise = UserDefaults.standard.data(forKey: Self.noiseKey) {
            au.importNoiseProfile(noise)
        }
    }
}

struct StandaloneAmpView: View {
    @ObservedObject var host: StandaloneAmpHost
    @State private var showImporter = false
    @State private var showPresetImporter = false
    @State private var showAudioSettings = false
    @State private var shareItem: ShareFileItem?

    var body: some View {
        ZStack {
            Backdrop()
            VStack(spacing: 8) {
                transportBar
                    .padding(.horizontal, 14)
                    .padding(.top, 8)

                if host.showLooper {
                    looperBar
                        .padding(.horizontal, 14)
                }

                if let err = host.statusError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                        Text(err)
                            .font(.system(size: 11.5, design: .rounded))
                            .foregroundStyle(.white)
                        Spacer()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color.red.opacity(0.22), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 14)
                } else if host.isRunning && host.feedbackRisk {
                    HStack(spacing: 6) {
                        Image(systemName: "ear.trianglebadge.exclamationmark")
                            .foregroundStyle(Theme.accent)
                        Text("Built-in mic + speaker active — use headphones or an interface to avoid feedback.")
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Theme.accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 14)
                }

                if let model = host.pluginModel {
                    PluginView(model: model, showTitle: false)
                        .onAppear {
                            model.importAction = { showImporter = true }
                            model.importPresetsAction = { showPresetImporter = true }
                            ModelStore.syncLocalToGroup()
                            IRStore.syncLocalToGroup()
                            model.refreshLists()
                        }
                } else {
                    Spacer()
                    ProgressView("Starting ToneVault engine…")
                    Spacer()
                }
            }
        }
        .sheet(isPresented: $showAudioSettings) {
            if let model = host.pluginModel {
                AudioSettingsSheet(host: host, model: model, midi: host.midi)
            }
        }
        .background(
            Color.clear
                .sheet(item: $shareItem) { item in
                    ShareSheet(items: [item.url])
                }
        )
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.data, .audio, .wav, .aiff],
            allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result else { return }
            for u in urls {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                let ext = u.pathExtension.lowercased()
                let dir: URL? = ModelStore.exts.contains(ext) ? ModelStore.writeDir
                    : (IRStore.exts.contains(ext) ? IRStore.writeDir : nil)
                guard let dir else { continue }
                let dest = dir.appendingPathComponent(u.lastPathComponent)
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.copyItem(at: u, to: dest)
            }
            host.pluginModel?.refreshLists()
        }
        .background(
            Color.clear
                .fileImporter(
                    isPresented: $showPresetImporter,
                    allowedContentTypes: [.json],
                    allowsMultipleSelection: true
                ) { result in
                    guard case .success(let urls) = result else { return }
                    for u in urls {
                        let scoped = u.startAccessingSecurityScopedResource()
                        defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                        guard let data = try? Data(contentsOf: u) else { continue }
                        let imported = PresetStore.importJSON(data)
                        imported.forEach { PresetStore.save($0) }
                    }
                    host.pluginModel?.refreshLists()
                }
        )
    }

    private var transportBar: some View {
        HStack(spacing: 8) {
            Button { host.toggleAudio() } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(host.isRunning ? Color.green : (host.isStarting ? Color.yellow : Color.white.opacity(0.3)))
                        .frame(width: 8, height: 8)
                        .shadow(color: host.isRunning ? Color.green.opacity(0.8) : .clear, radius: 4)
                    Text(host.isRunning ? "LIVE" : (host.isStarting ? "START…" : "PLAY"))
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .tracking(0.8)
                }
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(
                    host.isRunning ? AnyShapeStyle(Color.green.opacity(0.24)) : AnyShapeStyle(Theme.gradient),
                    in: Capsule()
                )
                .overlay(Capsule().stroke(host.isRunning ? Color.green.opacity(0.6) : Color.clear, lineWidth: 1))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(host.isStarting || host.pluginModel == nil)

            VStack(alignment: .leading, spacing: 1) {
                Text(host.routeLabel)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(host.latencyLabel)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 2)

            if host.inputChannelCount >= 2 {
                Button {
                    host.cycleInputChannel()
                } label: {
                    Text(host.inputChannelLabel)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 5)
                        .background(host.inputChannel == 2 ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.white.opacity(0.08)),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) { host.showLooper.toggle() }
            } label: {
                Image(systemName: "repeat.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .background(
                        host.looperState == 1 ? AnyShapeStyle(Color.red.opacity(0.4))
                        : (host.showLooper ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.white.opacity(0.08))),
                        in: Circle()
                    )
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)

            Button {
                showAudioSettings = true
            } label: {
                Image(systemName: "slider.horizontal.below.rectangle")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.08), in: Circle())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)

            VStack(spacing: 3) {
                meterRow(label: "IN", level: host.inLevel, clipped: host.inputClipped)
                meterRow(label: "OUT", level: host.outLevel, clipped: false)
            }
            .frame(width: 72)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.09)))
    }

    private var looperBar: some View {
        let st = host.looperState
        let mainLabel: String = {
            switch st {
            case 1: return "PLAY"
            case 2: return "OVR"
            case 3: return "PLAY"
            case 4: return "PLAY"
            default: return "REC"
            }
        }()
        let mainIcon: String = {
            switch st {
            case 1: return "play.fill"
            case 2: return "record.circle"
            case 3: return "play.fill"
            case 4: return "play.fill"
            default: return "record.circle.fill"
            }
        }()
        let stateColor: Color = {
            switch st {
            case 1: return .red
            case 2: return .green
            case 3: return .orange
            default: return Theme.accent
            }
        }()
        let statusText: String = {
            switch st {
            case 1: return "Recording…"
            case 2: return "Playing"
            case 3: return "Overdubbing…"
            case 4: return "Stopped"
            default: return "Ready (30s stereo)"
            }
        }()

        return VStack(spacing: 6) {
            HStack(spacing: 7) {
                Button { host.looperAction(0) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mainIcon).font(.system(size: 11, weight: .bold))
                        Text(mainLabel).font(.system(size: 10.5, weight: .heavy, design: .rounded))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(stateColor.opacity(0.32), in: Capsule())
                    .overlay(Capsule().stroke(stateColor.opacity(0.75)))
                    .foregroundStyle(.white)
                }.buttonStyle(.plain)

                Button { host.looperAction(1) } label: {
                    Image(systemName: "stop.fill").font(.system(size: 10))
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.08), in: Circle())
                }.buttonStyle(.plain).foregroundStyle(.white).disabled(st == 0)

                Button { host.looperAction(3) } label: {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 10, weight: .bold))
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.08), in: Circle())
                }.buttonStyle(.plain).foregroundStyle(.white).disabled(host.looperLength == 0)

                Button { host.looperAction(2) } label: {
                    Image(systemName: "trash").font(.system(size: 10, weight: .bold))
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.08), in: Circle())
                }.buttonStyle(.plain).foregroundStyle(host.looperLength > 0 ? Color.red.opacity(0.9) : Color.secondary)
                .disabled(host.looperLength == 0 && st == 0)

                Text(statusText)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 2)

                Button {
                    if let url = host.exportLoopWAV() {
                        shareItem = ShareFileItem(url: url)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "square.and.arrow.up").font(.system(size: 9.5))
                        Text("WAV").font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .foregroundStyle(host.looperLength > 0 ? .white : .secondary)
                }
                .buttonStyle(.plain)
                .disabled(host.looperLength == 0)
            }

            HStack(spacing: 8) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.1))
                        Capsule().fill(stateColor)
                            .frame(width: max(0, geo.size.width * min(1, host.looperProgress)))
                    }
                }
                .frame(height: 5)

                Image(systemName: "speaker.wave.2").font(.system(size: 9)).foregroundStyle(.secondary)
                Slider(value: $host.looperLevel, in: 0...1.25)
                    .frame(width: 78)
                    .tint(Theme.accent)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 8)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.09)))
    }

    private func meterRow(label: String, level: Double, clipped: Bool) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                .foregroundStyle(clipped ? Color.red : Color.secondary)
                .frame(width: 18, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.1))
                    Capsule()
                        .fill(level > 0.92 ? AnyShapeStyle(Color.red) : AnyShapeStyle(Theme.gradient))
                        .frame(width: max(0, geo.size.width * min(1, level)))
                }
            }
            .frame(height: 5)
            if label == "IN" {
                Circle()
                    .fill(clipped ? Color.red : Color.white.opacity(0.12))
                    .frame(width: 5, height: 5)
                    .shadow(color: clipped ? Color.red.opacity(0.9) : .clear, radius: 3)
            }
        }
    }
}

struct AudioSettingsSheet: View {
    @ObservedObject var host: StandaloneAmpHost
    @ObservedObject var model: PluginModel
    @ObservedObject var midi: MIDIManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let bufIdx = Binding<Int>(
            get: { StandaloneAmpHost.bufferSizes.firstIndex(of: host.bufferSize) ?? 1 },
            set: { host.bufferSize = StandaloneAmpHost.bufferSizes[$0] }
        )
        let trim = model.values.isEmpty ? 0.0 : model.values[0]

        NavigationStack {
            ZStack {
                Backdrop()
                ScrollView {
                    VStack(spacing: 12) {
                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("Input Trim").font(.headline)
                                    Spacer()
                                    Text(String(format: "%+.1f dB", trim))
                                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                                        .foregroundStyle(Theme.accent)
                                }
                                Slider(value: Binding(
                                    get: { model.values.isEmpty ? 0 : model.values[0] },
                                    set: { model.set(0, $0) }
                                ), in: -20...20)
                                .tint(Theme.accent)
                                Text("Adjust to keep your pickup below the red IN clip LED.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }

                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("Audio Buffer Size").font(.headline)
                                    Spacer()
                                    Text("\(host.bufferSize) frames")
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Theme.accent)
                                }
                                SegmentBar(options: StandaloneAmpHost.bufferSizes.map { "\($0)" }, selection: bufIdx)
                                Text("Lower values reduce latency (best on modern iPhones). Raise to 256 or 512 if you hear crackles.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }

                        NavigationLink {
                            MIDISettingsView(midi: midi)
                        } label: {
                            Card {
                                HStack {
                                    Image(systemName: "pianokeys").foregroundStyle(Theme.accent)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("MIDI / Bluetooth Footswitch").font(.headline).foregroundStyle(.white)
                                        Text(midi.connectedSources.isEmpty
                                             ? "No MIDI devices connected"
                                             : midi.connectedSources.joined(separator: ", "))
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }
                            }
                        }.buttonStyle(.plain)
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Audio & MIDI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct MIDISettingsView: View {
    @ObservedObject var midi: MIDIManager

    var body: some View {
        ZStack {
            Backdrop()
            List {
                Section {
                    HStack {
                        Text("Connected")
                        Spacer()
                        Text(midi.connectedSources.isEmpty ? "None" : midi.connectedSources.joined(separator: ", "))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .listRowBackground(Theme.card)

                    HStack {
                        Text("Last Event")
                        Spacer()
                        Text(midi.lastEventText)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(Theme.accent)
                    }
                    .listRowBackground(Theme.card)

                    Button("Rescan MIDI Devices") { midi.connectAllSources() }
                        .listRowBackground(Theme.card)
                }

                Section("CC Learn Mappings") {
                    ForEach(MIDIAction.allCases) { action in
                        let learning = midi.learningAction == action
                        HStack {
                            Text(action.label)
                                .font(.system(size: 13.5, design: .rounded))
                            Spacer()
                            if let cc = midi.mappings[action] {
                                Text("CC \(cc)")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(Color.white.opacity(0.1), in: Capsule())
                            }
                            Button(learning ? "Press CC…" : "Learn") {
                                midi.startLearn(for: action)
                            }
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(learning ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.white.opacity(0.08)),
                                        in: Capsule())
                            .foregroundStyle(.white)
                            .buttonStyle(.plain)

                            if midi.mappings[action] != nil {
                                Button {
                                    midi.clearMapping(for: action)
                                } label: {
                                    Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                                }.buttonStyle(.plain)
                            }
                        }
                        .listRowBackground(Theme.card)
                    }
                }

                if !midi.mappings.isEmpty {
                    Section {
                        Button("Clear All Mappings", role: .destructive) {
                            midi.clearAllMappings()
                        }
                        .listRowBackground(Theme.card)
                    }
                }
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("MIDI Learn")
        .navigationBarTitleDisplayMode(.inline)
    }
}
