import SwiftUI
import AudioToolbox
import UIKit
import UniformTypeIdentifiers

enum ActiveModal { case none, models, irs, irsB, presets, stereo, tuner }

struct ShareFileItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

final class PluginModel: ObservableObject {
    let au: ToneVaultAudioUnit
    @Published var values: [Double]
    @Published var chainOrder: [Int]
    @Published var selected: EffectBlock = .amp
    @Published var modelName: String?
    @Published var irName: String?
    @Published var irBName: String?
    @Published var presetName: String
    @Published var loading = false
    @Published var modal: ActiveModal = .none
    @Published var models: [ModelFile] = []
    @Published var irs: [ModelFile] = []
    @Published var userPresets: [RigPreset] = []
    @Published var noiseState: Int = 0
    @Published var noiseProgress: Double = 0

    // A/B compare state
    @Published var abSlot: Int = 0
    private var abValues: [[Double]?] = [nil, nil]
    private var abOrders: [[Int]?] = [nil, nil]

    // Chromatic Tuner state
    @Published var tunerFreq: Float = 0
    @Published var tunerClarity: Float = 0
    @Published var tunerMute: Bool = false
    private var tunerTimer: Timer?

    // Tap Tempo state
    private var tapTimes: [TimeInterval] = []

    var importAction: (() -> Void)?
    var importPresetsAction: (() -> Void)?
    private var token: AUParameterObserverToken?
    private var obs: NSObjectProtocol?
    private var learnTimer: Timer?

    init(au: ToneVaultAudioUnit) {
        self.au = au
        values = au.params.map { Double($0.value) }
        chainOrder = au.chainOrder
        modelName = au.modelName
        irName = au.irName
        irBName = au.irBName
        presetName = au.presetName
        noiseState = au.noiseLearnState
        noiseProgress = au.noiseLearnProgress

        token = au.parameterTree?.token(byAddingParameterObserver: { [weak self] addr, val in
            DispatchQueue.main.async {
                if let self, Int(addr) < self.values.count { self.values[Int(addr)] = Double(val) }
            }
        })
        obs = NotificationCenter.default.addObserver(forName: .toneVaultStateChanged, object: au, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.modelName = self.au.modelName
            self.irName = self.au.irName
            self.irBName = self.au.irBName
            self.chainOrder = self.au.chainOrder
            self.presetName = self.au.presetName
            self.noiseState = self.au.noiseLearnState
            self.noiseProgress = self.au.noiseLearnProgress
        }
    }

    deinit {
        learnTimer?.invalidate()
        tunerTimer?.invalidate()
        au.setTuner(enabled: false, mute: false)
        if let obs { NotificationCenter.default.removeObserver(obs) }
    }

    func set(_ i: Int, _ v: Double) {
        guard i < values.count else { return }
        values[i] = v
        au.params[i].setValue(Float(v), originator: token)
    }

    func isEnabled(_ b: EffectBlock) -> Bool {
        values[b.enableParamIndex] >= 0.5
    }

    func toggle(_ b: EffectBlock) {
        set(b.enableParamIndex, isEnabled(b) ? 0 : 1)
    }

    // MARK: - A/B Tone Compare
    func toggleAB() {
        let next = abSlot == 0 ? 1 : 0
        abValues[abSlot] = values
        abOrders[abSlot] = chainOrder

        if let savedVals = abValues[next], let savedOrder = abOrders[next] {
            au.setChainOrder(savedOrder)
            for (i, v) in savedVals.enumerated() where i < values.count {
                set(i, v)
            }
        } else {
            // First flip initializes B from A so user can tweak & compare immediately
            abValues[next] = values
            abOrders[next] = chainOrder
        }
        abSlot = next
    }

    // MARK: - Tap Tempo
    func tapTempo() {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = tapTimes.last, now - last > 2.5 {
            tapTimes.removeAll()
        }
        tapTimes.append(now)
        if tapTimes.count > 5 {
            tapTimes.removeFirst(tapTimes.count - 5)
        }
        guard tapTimes.count >= 2 else { return }
        var sum = 0.0
        for i in 1..<tapTimes.count { sum += tapTimes[i] - tapTimes[i - 1] }
        let avg = sum / Double(tapTimes.count - 1)
        guard avg > 0.1 else { return }
        let bpm = max(40.0, min(240.0, round(60.0 / avg)))
        set(78, bpm)
    }

    // MARK: - Tuner Controls
    func startTuner() {
        au.setTuner(enabled: true, mute: tunerMute)
        tunerTimer?.invalidate()
        tunerTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 25.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let st = self.au.tunerState()
            self.tunerFreq = st.freq
            self.tunerClarity = st.clarity
        }
    }

    func stopTuner() {
        tunerTimer?.invalidate()
        tunerTimer = nil
        au.setTuner(enabled: false, mute: false)
        tunerFreq = 0
        tunerClarity = 0
    }

    func toggleTunerMute() {
        tunerMute.toggle()
        if modal == .tuner {
            au.setTuner(enabled: true, mute: tunerMute)
        }
    }

    func toggleNoiseLearn() {
        if noiseState == 1 {
            au.startNoiseLearn(seconds: 0) // cancel
            stopLearnTimer()
            noiseState = au.noiseLearnState
            noiseProgress = au.noiseLearnProgress
            return
        }
        // Auto-enable Denoise so audio flows into the analyzer immediately
        if !isEnabled(.denoise) { set(EffectBlock.denoise.enableParamIndex, 1) }
        au.startNoiseLearn(seconds: 1.5)
        noiseState = 1
        noiseProgress = 0
        learnTimer?.invalidate()
        learnTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let st = self.au.noiseLearnState
            self.noiseState = st
            self.noiseProgress = self.au.noiseLearnProgress
            if st != 1 { self.stopLearnTimer() }
        }
    }

    func clearNoiseProfile() {
        stopLearnTimer()
        au.clearNoiseProfile()
        noiseState = 0
        noiseProgress = 0
    }

    private func stopLearnTimer() {
        learnTimer?.invalidate()
        learnTimer = nil
    }

    func move(_ b: EffectBlock, by delta: Int) {
        guard let idx = chainOrder.firstIndex(of: b.rawValue) else { return }
        let target = idx + delta
        guard target >= 0 && target < chainOrder.count else { return }
        var next = chainOrder
        next.swapAt(idx, target)
        au.setChainOrder(next)
    }

    func moveBlock(id sourceID: Int, toTargetID targetID: Int) {
        guard sourceID != targetID,
              let from = chainOrder.firstIndex(of: sourceID),
              let to = chainOrder.firstIndex(of: targetID) else { return }
        var next = chainOrder
        let item = next.remove(at: from)
        next.insert(item, at: to)
        au.setChainOrder(next)
    }

    func canMove(_ b: EffectBlock, by delta: Int) -> Bool {
        guard let idx = chainOrder.firstIndex(of: b.rawValue) else { return false }
        let target = idx + delta
        return target >= 0 && target < chainOrder.count
    }

    func refreshLists() {
        models = ModelStore.list()
        irs = IRStore.list()
        userPresets = PresetStore.listUser()
    }

    func open(_ m: ActiveModal) {
        if modal == .tuner && m != .tuner { stopTuner() }
        refreshLists()
        modal = m
        if m == .tuner { startTuner() }
    }

    func closeModal() {
        if modal == .tuner { stopTuner() }
        modal = .none
    }

    func chooseModel(_ f: ModelFile?) {
        loading = true
        au.loadModel(url: f?.url) { [weak self] ok in
            self?.loading = false
            if ok { self?.modal = .none }
        }
    }

    func chooseIR(_ f: ModelFile?) {
        loading = true
        au.loadIR(url: f?.url) { [weak self] ok in
            self?.loading = false
            if ok { self?.modal = .none }
        }
    }

    func chooseIRB(_ f: ModelFile?) {
        loading = true
        au.loadIRB(url: f?.url) { [weak self] ok in
            self?.loading = false
            if ok { self?.modal = .none }
        }
    }

    func loadPreset(_ p: RigPreset) {
        au.applyPreset(p)
        values = au.params.map { Double($0.value) }
        modal = .none
    }

    func stepPreset(by delta: Int) {
        let all = PresetStore.factory + PresetStore.listUser()
        guard !all.isEmpty else { return }
        let cur = all.firstIndex(where: { $0.name == presetName }) ?? 0
        let next = (cur + delta + all.count) % all.count
        loadPreset(all[next])
    }

    func savePreset(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        PresetStore.save(au.snapshotPreset(named: trimmed))
        refreshLists()
    }

    func exportPresetsURL() -> URL? {
        refreshLists()
        let payload = userPresets.isEmpty ? [au.snapshotPreset(named: presetName)] : userPresets
        guard let data = PresetStore.exportJSON(payload) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ToneVault-Presets.json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}

private struct ChainDropDelegate: DropDelegate {
    let targetID: Int
    let model: PluginModel
    @Binding var draggingID: Int?

    func dropEntered(info: DropInfo) {
        guard let src = draggingID, src != targetID else { return }
        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
            model.moveBlock(id: src, toTargetID: targetID)
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingID = nil
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }
}

struct PluginView: View {
    @ObservedObject var model: PluginModel
    var showTitle: Bool = true
    @State private var newPresetName = ""
    @State private var presetFilter = 0 // 0: All, 1: Electric, 2: Acoustic, 3: FX, 4: Saved
    @State private var fileSearch = ""
    @State private var presetSearch = ""
    @State private var draggingBlockID: Int?
    @State private var shareItem: ShareFileItem?
    private let cols = [GridItem(.adaptive(minimum: 74), spacing: 8)]

    var body: some View {
        ZStack {
            Backdrop()
            VStack(spacing: 10) {
                header
                chainStrip
                editorCard
            }
            .padding(14)

            if model.modal != .none { modalOverlay }
        }
        .preferredColorScheme(.dark)
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
        .onChange(of: model.modal) { next in
            if next == .models || next == .irs || next == .irsB {
                fileSearch = ""
            } else if next == .presets {
                presetSearch = ""
            }
        }
    }

    // MARK: - Top Header
    private var header: some View {
        HStack(spacing: 7) {
            if showTitle {
                Text("TONEVAULT")
                    .font(.system(size: 13.5, weight: .heavy, design: .rounded)).tracking(2.0)
                    .foregroundStyle(Theme.gradient)
                    .lineLimit(1)
            } else {
                HStack(spacing: 5) {
                    Text(model.modelName ?? "No Amp")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(model.modelName == nil ? Color.secondary : Color.white)
                        .lineLimit(1)
                    if let ir = model.irName {
                        Text("· \(ir)")
                            .font(.system(size: 10.5, design: .rounded))
                            .foregroundStyle(Theme.accent)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)

            Button { model.open(.tuner) } label: {
                Image(systemName: "tuningfork")
                    .font(.system(size: 10.5, weight: .bold))
                    .frame(width: 26, height: 24)
                    .background(model.modal == .tuner ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.1)))
                    .foregroundStyle(Color.white)
            }.buttonStyle(.plain)

            abPill
            stereoPill

            Button { model.open(.presets) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "slider.horizontal.3").font(.caption2)
                    Text(model.presetName).font(.system(size: 11, weight: .semibold, design: .rounded)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 8.5))
                }
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(Theme.card, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.1)))
                .foregroundStyle(Color.white)
            }.buttonStyle(.plain)

            HStack(spacing: 3) {
                Circle().fill(model.modelName == nil ? Color.gray.opacity(0.5) : Color.green).frame(width: 6, height: 6)
                Circle().fill(model.irName == nil ? Color.gray.opacity(0.5) : Theme.accent).frame(width: 6, height: 6)
                if model.irBName != nil {
                    Circle().fill(Color.cyan).frame(width: 6, height: 6)
                }
            }
        }
    }

    private var abPill: some View {
        Button { model.toggleAB() } label: {
            Text(model.abSlot == 0 ? "A" : "B")
                .font(.system(size: 10, weight: .heavy, design: .rounded))
                .frame(width: 24, height: 24)
                .background(model.abSlot == 1 ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card), in: Capsule())
                .overlay(Capsule().stroke(model.abSlot == 1 ? Theme.accent.opacity(0.6) : Color.white.opacity(0.12)))
                .foregroundStyle(Color.white)
        }.buttonStyle(.plain)
    }

    private var stereoPill: some View {
        let mode = model.values.count > 73 ? Int(round(model.values[73])) : 1
        let label = mode == 0 ? "MONO" : (mode == 2 ? "WIDE" : "ST")
        let icon = mode == 0 ? "speaker.wave.1" : (mode == 2 ? "dot.radiowaves.left.and.right" : "speaker.wave.2")
        return Button { model.open(.stereo) } label: {
            HStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 9, weight: .bold))
                Text(label).font(.system(size: 9.5, weight: .heavy, design: .rounded))
            }
            .padding(.horizontal, 7).padding(.vertical, 5)
            .background(mode == 2 ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card), in: Capsule())
            .overlay(Capsule().stroke(mode == 0 ? Color.white.opacity(0.1) : Theme.accent.opacity(0.45)))
            .foregroundStyle(mode == 0 ? Color.secondary : Color.white)
        }.buttonStyle(.plain)
    }

    // MARK: - Horizontal Reorderable Signal Chain Strip (Drag or < / >)
    private var chainStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(model.chainOrder.enumerated()), id: \.element) { idx, raw in
                    if let blk = EffectBlock(rawValue: raw) {
                        chainTile(blk)
                            .onDrag {
                                draggingBlockID = blk.rawValue
                                return NSItemProvider(object: String(blk.rawValue) as NSString)
                            }
                            .onDrop(of: [UTType.text],
                                    delegate: ChainDropDelegate(targetID: blk.rawValue,
                                                                model: model,
                                                                draggingID: $draggingBlockID))
                        if idx < model.chainOrder.count - 1 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(Color.white.opacity(0.22))
                        }
                    }
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func chainTile(_ blk: EffectBlock) -> some View {
        let on = model.isEnabled(blk)
        let isSel = model.selected == blk
        let isDragging = draggingBlockID == blk.rawValue
        return VStack(spacing: 4) {
            Button { model.toggle(blk) } label: {
                Circle()
                    .fill(on ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.white.opacity(0.16)))
                    .frame(width: 7, height: 7)
                    .shadow(color: on ? Theme.accent.opacity(0.8) : .clear, radius: 4)
                    .padding(.top, 4)
                    .frame(maxWidth: .infinity)
            }.buttonStyle(.plain)

            Image(systemName: blk.icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(on ? Color.white : Color.secondary)

            Text(blk.shortName)
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .foregroundStyle(on ? Color.white : Color.secondary)
                .padding(.bottom, 5)
        }
        .frame(width: 50)
        .background(isSel ? Color.white.opacity(0.14) : Theme.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSel ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.white.opacity(on ? 0.14 : 0.06)),
                        lineWidth: isSel ? 1.5 : 1)
        )
        .opacity(isDragging ? 0.55 : 1.0)
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture { model.selected = blk }
    }

    // MARK: - Focused Active Block Editor Card
    private var editorCard: some View {
        let blk = model.selected
        let on = model.isEnabled(blk)
        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button { model.toggle(blk) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "power").font(.system(size: 10, weight: .bold))
                        Text(on ? "ON" : "OFF").font(.system(size: 10, weight: .heavy, design: .rounded))
                    }
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(on ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.white.opacity(0.08)), in: Capsule())
                    .foregroundStyle(on ? Color.white : Color.secondary)
                }.buttonStyle(.plain)

                Text(blk.title)
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white)

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Button { model.move(blk, by: -1) } label: {
                        Image(systemName: "chevron.left").font(.system(size: 10, weight: .bold))
                            .frame(width: 24, height: 22)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.canMove(blk, by: -1) ? Color.white : Color.white.opacity(0.25))
                    .disabled(!model.canMove(blk, by: -1))

                    Button { model.move(blk, by: 1) } label: {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                            .frame(width: 24, height: 22)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.canMove(blk, by: 1) ? Color.white : Color.white.opacity(0.25))
                    .disabled(!model.canMove(blk, by: 1))
                }
            }

            if let modeIdx = blk.modeParamIndex {
                SegmentBar(
                    options: blk.modeOptions,
                    selection: Binding(
                        get: { Int(round(model.values[modeIdx])) },
                        set: { model.set(modeIdx, Double($0)) }
                    )
                )
            }

            if blk == .amp {
                fileBar(icon: "waveform",
                        badge: nil,
                        label: model.loading ? "Loading…" : (model.modelName ?? "Load a .nam model"),
                        action: { model.open(.models) })
            } else if blk == .cab {
                VStack(spacing: 6) {
                    fileBar(icon: "hifispeaker.fill",
                            badge: "A",
                            label: model.loading ? "Loading…" : (model.irName ?? "Load Cab / Body IR A"),
                            action: { model.open(.irs) })
                    fileBar(icon: "hifispeaker.2.fill",
                            badge: "B",
                            label: model.loading ? "Loading…" : (model.irBName ?? "Optional IR B (Dual / Blend)"),
                            action: { model.open(.irsB) })
                }
            } else if blk == .denoise {
                denoiseLearnBar
            } else if blk == .delay {
                delaySyncBar
            }

            if blk == .eq {
                VStack(spacing: 8) {
                    HStack {
                        Text("Double-tap any band to zero")
                            .font(.system(size: 10, design: .rounded))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Button("Flat") {
                            for idx in blk.knobIndices {
                                model.set(idx, Double(ToneVaultAudioUnit.specs[idx].def))
                            }
                        }
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .foregroundStyle(Color.white)
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 4) {
                        ForEach(blk.knobIndices, id: \.self) { i in
                            let s = ToneVaultAudioUnit.specs[i]
                            EQFader(label: i == 58 ? "LVL" : s.name,
                                    value: Binding(get: { model.values[i] }, set: { model.set(i, $0) }),
                                    range: Double(s.min)...Double(s.max),
                                    def: Double(s.def))
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 12))
                }
                .opacity(on ? 1.0 : 0.45)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVGrid(columns: cols, spacing: 10) {
                        ForEach(blk.knobIndices, id: \.self) { i in
                            let s = ToneVaultAudioUnit.specs[i]
                            Knob(label: s.name,
                                 value: Binding(get: { model.values[i] }, set: { model.set(i, $0) }),
                                 range: Double(s.min)...Double(s.max),
                                 def: Double(s.def),
                                 unit: s.unit)
                        }
                    }
                    .padding(.top, 2)
                }
                .opacity(on ? 1.0 : 0.45)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.09)))
    }

    private var delaySyncBar: some View {
        let bpm = model.values.count > 78 ? model.values[78] : 120
        let syncIdx = model.values.count > 79 ? Int(round(model.values[79])) : 0
        let mults: [Double] = [0, 2.0, 1.0, 0.75, 0.5, 0.25]
        let syncedMs = (syncIdx > 0 && syncIdx < mults.count)
            ? min(1200, max(20, (60000.0 / max(40, bpm)) * mults[syncIdx]))
            : model.values[33]

        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button { model.tapTempo() } label: {
                    Text("TAP")
                        .font(.system(size: 10.5, weight: .heavy, design: .rounded))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Theme.gradient, in: Capsule())
                        .foregroundStyle(.white)
                }.buttonStyle(.plain)

                HStack(spacing: 4) {
                    Button { model.set(78, max(40, bpm - 1)) } label: {
                        Image(systemName: "minus").font(.system(size: 9, weight: .bold))
                            .frame(width: 22, height: 22)
                            .background(Color.white.opacity(0.08), in: Circle())
                    }.buttonStyle(.plain).foregroundStyle(.white)

                    Text("\(Int(round(bpm))) BPM")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(minWidth: 62)

                    Button { model.set(78, min(240, bpm + 1)) } label: {
                        Image(systemName: "plus").font(.system(size: 9, weight: .bold))
                            .frame(width: 22, height: 22)
                            .background(Color.white.opacity(0.08), in: Circle())
                    }.buttonStyle(.plain).foregroundStyle(.white)
                }

                Spacer()

                if syncIdx > 0 {
                    Text("\(Int(round(syncedMs))) ms")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.accent)
                }
            }

            SegmentBar(
                options: ["Free", "1/2", "1/4", "1/8D", "1/8", "1/16"],
                selection: Binding(
                    get: { model.values.count > 79 ? Int(round(model.values[79])) : 0 },
                    set: { model.set(79, Double($0)) }
                )
            )
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.08)))
    }

    private var denoiseLearnBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: model.noiseState == 2 ? "checkmark.circle.fill" : "mic.fill")
                    .foregroundStyle(model.noiseState == 2 ? Color.green : Theme.accent)

                Text(model.noiseState == 1 ? "Listening to hiss — stay quiet…"
                     : (model.noiseState == 2 ? "Noise profile active" : "Stay quiet & tap Learn"))
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if model.noiseState == 2 {
                    Button("Clear") { model.clearNoiseProfile() }
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.secondary)
                        .buttonStyle(.plain)
                }

                Button { model.toggleNoiseLearn() } label: {
                    Text(model.noiseState == 1 ? "Stop" : (model.noiseState == 2 ? "Re-Learn" : "Learn Noise"))
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(model.noiseState == 1 ? AnyShapeStyle(Color.red.opacity(0.85)) : AnyShapeStyle(Theme.gradient),
                                    in: Capsule())
                        .foregroundStyle(Color.white)
                }.buttonStyle(.plain)
            }

            if model.noiseState == 1 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.1))
                        Capsule().fill(Theme.gradient)
                            .frame(width: max(6, geo.size.width * model.noiseProgress))
                    }
                }
                .frame(height: 4)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 8)
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.1)))
    }

    private func fileBar(icon: String, badge: String?, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(badge == "B" ? Color.cyan : Theme.accent)
                if let badge {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background((badge == "B" ? Color.cyan : Theme.accent).opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(badge == "B" ? Color.cyan : Theme.accent)
                }
                Text(label).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(Color.secondary)
            }
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.1)))
        }.buttonStyle(.plain).foregroundStyle(Color.white)
    }

    // MARK: - Modal Pickers (Models / Cab IRs / Presets / Stereo / Tuner)
    private var modalOverlay: some View {
        ZStack {
            Color.black.opacity(0.58).ignoresSafeArea().onTapGesture { model.closeModal() }
            VStack(spacing: 8) {
                switch model.modal {
                case .models:
                    filePickerContent(title: "NAM Models", files: model.models, current: model.modelName,
                                      emptyText: "No .nam files yet. Download in the ToneVault app or tap Import.",
                                      onPick: { model.chooseModel($0) })
                case .irs:
                    filePickerContent(title: "Cabinet / Body IR A", files: model.irs, current: model.irName,
                                      emptyText: "No .wav IR files yet. Download in Browse or tap Import.",
                                      onPick: { model.chooseIR($0) })
                case .irsB:
                    filePickerContent(title: "Cabinet / Body IR B", files: model.irs, current: model.irBName,
                                      emptyText: "No .wav IR files yet. Load a second IR for dual-cab or stereo blend.",
                                      onPick: { model.chooseIRB($0) })
                case .presets:
                    presetPickerContent
                case .stereo:
                    stereoModalContent
                case .tuner:
                    tunerModalContent
                case .none:
                    EmptyView()
                }
            }
            .padding(14)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
            .padding(12)
        }
    }

    private var tunerModalContent: some View {
        let valid = model.tunerFreq >= 55 && model.tunerClarity > 0.6
        let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let midi = valid ? (69.0 + 12.0 * log2(Double(model.tunerFreq) / 440.0)) : 69.0
        let nearest = Int(round(midi))
        let cents = valid ? ((midi - Double(nearest)) * 100.0) : 0.0
        let noteName = valid ? noteNames[((nearest % 12) + 12) % 12] : "—"
        let octave = valid ? "\(nearest / 12 - 1)" : ""
        let inTune = valid && abs(cents) <= 3.5

        return VStack(spacing: 14) {
            HStack {
                Text("Chromatic Tuner").font(.headline)
                Spacer()
                Button("Done") { model.closeModal() }
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(noteName)
                    .font(.system(size: 58, weight: .heavy, design: .rounded))
                    .foregroundStyle(inTune ? Color.green : (valid ? Color.white : Color.secondary))
                if valid {
                    Text(octave)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.secondary)
                }
            }

            // Cents bar (-50 .. +50)
            GeometryReader { geo in
                let w = geo.size.width
                let norm = valid ? max(0.0, min(1.0, (cents + 50.0) / 100.0)) : 0.5
                ZStack {
                    Capsule().fill(Color.white.opacity(0.1)).frame(height: 10)
                    Rectangle()
                        .fill(inTune ? Color.green : Color.white.opacity(0.35))
                        .frame(width: 2, height: 22)
                    if valid {
                        Circle()
                            .fill(inTune ? AnyShapeStyle(Color.green) : AnyShapeStyle(Theme.gradient))
                            .frame(width: 16, height: 16)
                            .shadow(color: inTune ? Color.green.opacity(0.8) : Theme.accent.opacity(0.6), radius: 5)
                            .position(x: w * norm, y: geo.size.height * 0.5)
                    }
                }
            }
            .frame(height: 28)
            .padding(.horizontal, 6)

            HStack {
                Text(valid ? String(format: "%.1f Hz", model.tunerFreq) : "Play a single string")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if valid {
                    Text(String(format: "%+.0f ¢", cents))
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(inTune ? Color.green : Color.white)
                }
            }
            .padding(.horizontal, 6)

            Button { model.toggleTunerMute() } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.tunerMute ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    Text(model.tunerMute ? "Output Muted" : "Mute While Tuning")
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(model.tunerMute ? AnyShapeStyle(Color.red.opacity(0.32)) : AnyShapeStyle(Theme.card), in: Capsule())
                .overlay(Capsule().stroke(model.tunerMute ? Color.red.opacity(0.65) : Color.white.opacity(0.12)))
                .foregroundStyle(.white)
            }.buttonStyle(.plain)
        }
        .padding(.bottom, 4)
    }

    private var stereoModalContent: some View {
        let modeBinding = Binding<Int>(
            get: { model.values.count > 73 ? Int(round(model.values[73])) : 1 },
            set: { model.set(73, Double($0)) }
        )
        let widthSpec = ToneVaultAudioUnit.specs[74]
        let widthBinding = Binding<Double>(
            get: { model.values.count > 74 ? model.values[74] : 100 },
            set: { model.set(74, $0) }
        )
        let mode = modeBinding.wrappedValue
        let hint: String = {
            switch mode {
            case 0: return "Sums L+R to centered mono — ideal for single PA speakers or mono tracks."
            case 2: return "Adds a subtle double-tracked micro-delay on R so even mono guitars feel wide."
            default: return "True stereo imaging across modulation, delay, reverb, and dual-IR cabs."
            }
        }()

        return VStack(spacing: 12) {
            HStack {
                Text("Stereo Mode").font(.headline)
                Spacer()
                Button("Done") { model.closeModal() }
            }
            SegmentBar(options: ["Mono", "Stereo", "Wide"], selection: modeBinding)
            Knob(label: "Width",
                 value: widthBinding,
                 range: Double(widthSpec.min)...Double(widthSpec.max),
                 def: Double(widthSpec.def),
                 unit: widthSpec.unit,
                 size: 62)
                .opacity(mode == 0 ? 0.35 : 1.0)
                .disabled(mode == 0)
            Text(hint)
                .font(.system(size: 11.5, design: .rounded))
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
        }
    }

    private func filePickerContent(title: String, files: [ModelFile], current: String?,
                                   emptyText: String, onPick: @escaping (ModelFile?) -> Void) -> some View {
        let q = fileSearch.trimmingCharacters(in: .whitespaces).lowercased()
        let filtered = q.isEmpty ? files : files.filter { $0.name.lowercased().contains(q) }

        return VStack(spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if current != nil { Button("Unload") { onPick(nil) }.foregroundStyle(Color.secondary) }
                Button("Import…") { model.importAction?() }
                Button("Done") { model.closeModal() }
            }
            if !files.isEmpty {
                searchField(placeholder: "Filter files…", text: $fileSearch)
            }
            if filtered.isEmpty {
                Text(files.isEmpty ? emptyText : "No matches for \"\(fileSearch)\".")
                    .font(.footnote).foregroundStyle(Color.secondary)
                    .multilineTextAlignment(.center).padding()
            }
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(filtered) { f in
                        Button { onPick(f) } label: {
                            HStack {
                                Text(f.name).lineLimit(1)
                                Spacer()
                                if f.name == current { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                            }
                            .padding(10).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var presetPickerContent: some View {
        let q = presetSearch.trimmingCharacters(in: .whitespaces).lowercased()
        let match: (RigPreset) -> Bool = { p in
            q.isEmpty || p.name.lowercased().contains(q) || (p.summary?.lowercased().contains(q) ?? false)
        }
        let userList = model.userPresets.filter(match)
        let electric = PresetStore.factory.filter { $0.category == "electric" && match($0) }
        let acoustic = PresetStore.factory.filter { $0.category == "acoustic" && match($0) }
        let fx = PresetStore.factory.filter { $0.category == "fx" && match($0) }

        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text("Rig Presets").font(.headline)
                Spacer()
                Button {
                    if let url = model.exportPresetsURL() {
                        shareItem = ShareFileItem(url: url)
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up").font(.subheadline)
                }
                if let importPresets = model.importPresetsAction {
                    Button {
                        importPresets()
                    } label: {
                        Image(systemName: "square.and.arrow.down").font(.subheadline)
                    }
                }
                Button("Done") { model.closeModal() }
            }
            HStack(spacing: 6) {
                TextField("Save current rig as…", text: $newPresetName)
                    .font(.system(size: 13))
                    .padding(8).background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
                Button("Save") {
                    model.savePreset(named: newPresetName)
                    newPresetName = ""
                }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
                .disabled(newPresetName.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            searchField(placeholder: "Search presets…", text: $presetSearch)
            SegmentBar(options: ["All", "Electric", "Acoustic", "FX", "Saved"], selection: $presetFilter)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if (presetFilter == 0 || presetFilter == 4) && !userList.isEmpty {
                        presetSectionHeader("SAVED RIGS")
                        ForEach(userList) { p in
                            HStack {
                                presetRow(p)
                                Button {
                                    PresetStore.delete(named: p.name)
                                    model.refreshLists()
                                } label: {
                                    Image(systemName: "trash").font(.caption).foregroundStyle(Color.red.opacity(0.8))
                                }.buttonStyle(.plain).padding(.leading, 6)
                            }
                            .padding(10).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                        }
                    } else if presetFilter == 4 {
                        Text(q.isEmpty ? "No saved rigs yet. Enter a name above and tap Save." : "No matching saved rigs.")
                            .font(.footnote).foregroundStyle(Color.secondary)
                            .frame(maxWidth: .infinity).padding()
                    }

                    if (presetFilter == 0 || presetFilter == 1) && !electric.isEmpty {
                        presetSectionHeader("ELECTRIC")
                        ForEach(electric) { p in
                            presetRow(p)
                                .padding(10).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    if (presetFilter == 0 || presetFilter == 2) && !acoustic.isEmpty {
                        presetSectionHeader("ACOUSTIC")
                        ForEach(acoustic) { p in
                            presetRow(p)
                                .padding(10).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    if (presetFilter == 0 || presetFilter == 3) && !fx.isEmpty {
                        presetSectionHeader("AMBIENT / FX")
                        ForEach(fx) { p in
                            presetRow(p)
                                .padding(10).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
        }
    }

    private func searchField(placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .font(.system(size: 13))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !text.wrappedValue.isEmpty {
                Button { text.wrappedValue = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
    }

    private func presetSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(Color.secondary)
            .padding(.top, 4)
    }

    private func presetRow(_ p: RigPreset) -> some View {
        Button { model.loadPreset(p) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                    if let sub = p.summary, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: 10.5, design: .rounded))
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if p.name == model.presetName {
                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                }
            }
        }.buttonStyle(.plain)
    }
}