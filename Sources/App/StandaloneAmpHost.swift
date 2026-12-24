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

    private let engine = AVAudioEngine()
    private var avUnit: AVAudioUnit?
    private(set) var audioUnit: ToneVaultAudioUnit?
    @Published private(set) var pluginModel: PluginModel?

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
    @Published private(set) var inLevel: Double = 0
    @Published private(set) var outLevel: Double = 0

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
            try? session.setPreferredIOBufferDuration(0.0029)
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

    private func startMetering() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, let au = self.audioUnit else { return }
            self.inLevel = min(1.0, Double(au.inputPeak) * 1.4)
            self.outLevel = min(1.0, Double(au.outputPeak) * 1.2)
        }
    }

    private func stopMetering() {
        meterTimer?.invalidate()
        meterTimer = nil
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
            irName: au.irName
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

    var body: some View {
        ZStack {
            Backdrop()
            VStack(spacing: 8) {
                transportBar
                    .padding(.horizontal, 14)
                    .padding(.top, 8)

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
    }

    private var transportBar: some View {
        HStack(spacing: 10) {
            Button { host.toggleAudio() } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(host.isRunning ? Color.green : (host.isStarting ? Color.yellow : Color.white.opacity(0.3)))
                        .frame(width: 8, height: 8)
                        .shadow(color: host.isRunning ? Color.green.opacity(0.8) : .clear, radius: 4)
                    Text(host.isRunning ? "LIVE" : (host.isStarting ? "STARTING" : "PLAY"))
                        .font(.system(size: 11.5, weight: .heavy, design: .rounded))
                        .tracking(1)
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(
                    host.isRunning ? AnyShapeStyle(Color.green.opacity(0.24)) : AnyShapeStyle(Theme.gradient),
                    in: Capsule()
                )
                .overlay(Capsule().stroke(host.isRunning ? Color.green.opacity(0.6) : Color.clear, lineWidth: 1))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(host.isStarting || host.pluginModel == nil)

            VStack(alignment: .leading, spacing: 2) {
                Text(host.routeLabel)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(host.latencyLabel)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if host.inputChannelCount >= 2 {
                Button {
                    host.cycleInputChannel()
                } label: {
                    Text(host.inputChannelLabel)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(host.inputChannel == 2 ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.white.opacity(0.08)),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 3) {
                meterRow(label: "IN", level: host.inLevel)
                meterRow(label: "OUT", level: host.outLevel)
            }
            .frame(width: 78)
        }
        .padding(.horizontal, 11).padding(.vertical, 8)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.09)))
    }

    private func meterRow(label: String, level: Double) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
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
        }
    }
}
