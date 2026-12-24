import SwiftUI
import UniformTypeIdentifiers

@main
struct ToneVaultApp: App {
    @StateObject private var api = TONE3000()
    @StateObject private var ampHost = StandaloneAmpHost()
    init() {
        ModelStore.syncLocalToGroup()
        IRStore.syncLocalToGroup()
    }
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(api)
                .environmentObject(ampHost)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var ampHost: StandaloneAmpHost
    var body: some View {
        TabView {
            StandaloneAmpView(host: ampHost).tabItem { Label("Amp", systemImage: "guitars.fill") }
            BrowseView().tabItem { Label("Browse", systemImage: "magnifyingglass") }
            LibraryView().tabItem { Label("Library", systemImage: "waveform") }
            SettingsView().tabItem { Label("Account", systemImage: "person.crop.circle") }
        }
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.08)))
    }
}

struct BrowseView: View {
    @EnvironmentObject var api: TONE3000
    @State private var q = ""
    @State private var formatIndex = 0 // 0: NAM, 1: IR, 2: All
    @State private var sort: ToneSort = .trending
    @State private var gear: ToneGear = .all
    @State private var arch: ToneArch = .a2
    @State private var tones: [Tone] = []
    @State private var page = 1
    @State private var totalPages = 1
    @State private var busy = false
    @State private var error: String?
    @State private var requestID = 0

    private var activeFormat: ToneFormat {
        let all = ToneFormat.allCases
        return (formatIndex >= 0 && formatIndex < all.count) ? all[formatIndex] : .nam
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Backdrop()
                if !api.signedIn {
                    VStack(spacing: 8) {
                        Image(systemName: "lock.circle").font(.system(size: 44)).foregroundStyle(Theme.accent)
                        Text("Sign in to TONE3000").font(.headline)
                        Text("Open the Account tab to add your key and connect.").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    VStack(spacing: 8) {
                        filterBar
                            .padding(.horizontal, 16)
                            .padding(.top, 4)

                        ScrollView {
                            LazyVStack(spacing: 10) {
                                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                                if !busy && tones.isEmpty && error == nil {
                                    Text("No matching captures found.")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .padding(.vertical, 32)
                                }
                                ForEach(tones) { t in
                                    NavigationLink(value: t) {
                                        Card {
                                            VStack(alignment: .leading, spacing: 5) {
                                                HStack(spacing: 8) {
                                                    Text(t.title)
                                                        .font(.system(.body, design: .rounded).weight(.semibold))
                                                        .foregroundStyle(.white)
                                                        .lineLimit(1)
                                                    Spacer(minLength: 4)
                                                    Text(t.format.uppercased())
                                                        .font(.system(size: 9.5, weight: .heavy, design: .rounded))
                                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                                        .background(
                                                            t.isIR ? AnyShapeStyle(Color.cyan.opacity(0.24)) : AnyShapeStyle(Theme.accent.opacity(0.24)),
                                                            in: Capsule()
                                                        )
                                                        .foregroundStyle(t.isIR ? Color.cyan : Theme.accent)
                                                }
                                                if !t.subtitle.isEmpty {
                                                    Text(t.subtitle)
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                }
                                                if t.downloads > 0 || t.favorites > 0 {
                                                    HStack(spacing: 10) {
                                                        if t.downloads > 0 {
                                                            Label(Self.compactCount(t.downloads), systemImage: "arrow.down.circle")
                                                        }
                                                        if t.favorites > 0 {
                                                            Label(Self.compactCount(t.favorites), systemImage: "heart")
                                                        }
                                                    }
                                                    .font(.system(size: 10.5, design: .rounded))
                                                    .foregroundStyle(.white.opacity(0.55))
                                                }
                                            }
                                        }
                                    }.buttonStyle(.plain)
                                }
                                if busy {
                                    ProgressView().padding()
                                } else if page < totalPages {
                                    Button("Load more") {
                                        Task { await run(reset: false) }
                                    }
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .padding(.horizontal, 18).padding(.vertical, 9)
                                    .background(Theme.card, in: Capsule())
                                    .overlay(Capsule().stroke(Color.white.opacity(0.12)))
                                    .foregroundStyle(.white)
                                    .padding(.vertical, 6)
                                }
                            }.padding(.horizontal, 16).padding(.bottom, 16)
                        }
                        .refreshable { await run(reset: true) }
                    }
                }
            }
            .navigationTitle("Browse")
            .searchable(text: $q, prompt: "Search amps, cabs, pedals, IRs")
            .onSubmit(of: .search) { Task { await run(reset: true) } }
            .onChange(of: formatIndex) { _ in Task { await run(reset: true) } }
            .onChange(of: sort) { _ in Task { await run(reset: true) } }
            .onChange(of: gear) { _ in Task { await run(reset: true) } }
            .onChange(of: arch) { _ in Task { await run(reset: true) } }
            .navigationDestination(for: Tone.self) { ToneDetailView(tone: $0) }
            .task { if api.signedIn && tones.isEmpty { await run(reset: true) } }
        }
    }

    private var filterBar: some View {
        VStack(spacing: 8) {
            SegmentBar(options: ToneFormat.allCases.map(\.label), selection: $formatIndex)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Menu {
                        ForEach(ToneSort.allCases) { opt in
                            Button {
                                sort = opt
                            } label: {
                                if sort == opt {
                                    Label(opt.label, systemImage: "checkmark")
                                } else {
                                    Label(opt.label, systemImage: opt.icon)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: sort.icon).font(.caption2).foregroundStyle(Theme.accent)
                            Text(sort.label).font(.system(size: 12, weight: .semibold, design: .rounded))
                            Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 11).padding(.vertical, 6)
                        .background(Theme.card, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.1)))
                        .foregroundStyle(.white)
                    }

                    Menu {
                        ForEach(ToneGear.allCases) { opt in
                            Button {
                                gear = opt
                            } label: {
                                if gear == opt {
                                    Label(opt.label, systemImage: "checkmark")
                                } else {
                                    Text(opt.label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "guitars").font(.caption2).foregroundStyle(gear == .all ? Color.secondary : Theme.accent)
                            Text(gear.label).font(.system(size: 12, weight: .semibold, design: .rounded))
                            Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 11).padding(.vertical, 6)
                        .background(Theme.card, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.1)))
                        .foregroundStyle(.white)
                    }

                    if activeFormat != .ir {
                        Menu {
                            ForEach(ToneArch.allCases) { opt in
                                Button {
                                    arch = opt
                                } label: {
                                    if arch == opt {
                                        Label(opt.label, systemImage: "checkmark")
                                    } else {
                                        Text(opt.label)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "cpu").font(.caption2).foregroundStyle(arch == .a2 ? Theme.accent : Color.secondary)
                                Text(arch.label).font(.system(size: 12, weight: .semibold, design: .rounded))
                                Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 11).padding(.vertical, 6)
                            .background(Theme.card, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(arch == .a2 ? 0.3 : 0.1)))
                            .foregroundStyle(.white)
                        }
                    }
                }
            }
        }
    }

    private static func compactCount(_ n: Int) -> String {
        if n >= 1000 { return String(format: "%.1fk", Double(n) / 1000.0) }
        return "\(n)"
    }

    private func run(reset: Bool) async {
        requestID += 1
        let myID = requestID
        let targetPage = reset ? 1 : (page + 1)
        busy = true
        error = nil
        do {
            let res = try await api.search(q, format: activeFormat, sort: sort, gear: gear, arch: arch, page: targetPage)
            guard myID == requestID else { return }
            if reset {
                tones = res.tones
            } else {
                let seen = Set(tones.map(\.id))
                tones.append(contentsOf: res.tones.filter { !seen.contains($0.id) })
            }
            page = res.page
            totalPages = res.totalPages
        } catch {
            guard myID == requestID else { return }
            self.error = error.localizedDescription
        }
        if myID == requestID { busy = false }
    }
}

struct ToneDetailView: View {
    @EnvironmentObject var api: TONE3000
    let tone: Tone
    @State private var models: [RemoteModel] = []
    @State private var done: Set<String> = []
    @State private var working: Set<String> = []
    @State private var error: String?

    var body: some View {
        ZStack {
            Backdrop()
            ScrollView {
                LazyVStack(spacing: 10) {
                    Text(tone.isIR ? "Saves to Library › Cab IRs (.wav)" : "Saves to Library › Amps (.nam)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                    ForEach(models) { m in
                        Card {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(m.name).foregroundStyle(.white)
                                    if !m.size.isEmpty { Text(m.size).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                if working.contains(m.id) { ProgressView() }
                                else if done.contains(m.id) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                                else { Button { Task { await get(m) } } label: { Image(systemName: "arrow.down.circle.fill").font(.title2) } }
                            }
                        }
                    }
                }.padding(16)
            }
        }
        .navigationTitle(tone.title).navigationBarTitleDisplayMode(.inline)
        .task { do { models = try await api.models(for: tone) } catch { self.error = error.localizedDescription } }
    }

    private func get(_ m: RemoteModel) async {
        working.insert(m.id)
        do { try await api.download(m, tone: tone); done.insert(m.id) } catch { self.error = error.localizedDescription }
        working.remove(m.id)
    }
}

struct LibraryView: View {
    @State private var tab = 0 // 0 = Amps (.nam), 1 = Cab IRs (.wav)
    @State private var search = ""
    @State private var models = ModelStore.list()
    @State private var irs = IRStore.list()
    @State private var showImporter = false

    private var activeFiles: [ModelFile] {
        let base = tab == 0 ? models : irs
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? base : base.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Backdrop()
                VStack(spacing: 10) {
                    SegmentBar(options: ["Amps (.nam)", "Cab IRs (.wav)"], selection: $tab)
                        .padding(.top, 6)

                    if activeFiles.isEmpty {
                        Spacer()
                        Text(!search.trimmingCharacters(in: .whitespaces).isEmpty
                             ? "No matches for \"\(search)\"."
                             : (tab == 0
                                ? "No amp models yet.\nDownload from Browse, tap +, or drop .nam files into\nFiles › On My iPhone › ToneVault › Models."
                                : "No cabinet IRs yet.\nTap + to import .wav files, or drop them into\nFiles › On My iPhone › ToneVault › IRs."))
                            .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
                        Spacer()
                    } else {
                        List {
                            ForEach(activeFiles) { f in
                                HStack {
                                    Image(systemName: tab == 0 ? "waveform" : "hifispeaker.fill")
                                        .foregroundStyle(Theme.accent)
                                    Text(f.name)
                                }
                                .listRowBackground(Theme.card)
                            }
                            .onDelete { idx in
                                let items = idx.map { activeFiles[$0] }
                                if tab == 0 { items.forEach(ModelStore.delete) }
                                else { items.forEach(IRStore.delete) }
                                reload()
                            }
                        }.scrollContentBackground(.hidden)
                    }
                }
            }
            .navigationTitle("Library")
            .searchable(text: $search, prompt: tab == 0 ? "Search models" : "Search IRs")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showImporter = true } label: { Image(systemName: "plus") }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.data, .audio, .wav, .aiff],
                          allowsMultipleSelection: true) { result in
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
                reload()
            }
            .onAppear { reload() }
            .refreshable { reload() }
        }
    }

    private func reload() {
        ModelStore.syncLocalToGroup()
        IRStore.syncLocalToGroup()
        models = ModelStore.list()
        irs = IRStore.list()
    }
}

struct SettingsView: View {
    @EnvironmentObject var api: TONE3000
    @State private var pasted = ""
    @State private var msg: String?
    var body: some View {
        NavigationStack {
            ZStack {
                Backdrop()
                ScrollView {
                    VStack(spacing: 12) {
                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Publishable key").font(.headline)
                                TextField("t3k_pub_…", text: $api.clientID).textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .padding(10).background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
                                Text("Create one in TONE3000 › Settings › API Keys and add this redirect URI:").font(.caption).foregroundStyle(.secondary)
                                Text(Config.redirectURI).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(api.signedIn ? "Connected" : "Not connected").font(.headline)
                                Button(api.signedIn ? "Reconnect" : "Sign in with TONE3000") {
                                    Task { do { try await api.login(); msg = "Signed in." } catch { msg = error.localizedDescription } }
                                }.buttonStyle(.borderedProminent)
                                if api.signedIn { Button("Sign out", role: .destructive) { api.signOut() } }
                                if let msg { Text(msg).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Fallback: paste an access token").font(.headline)
                                SecureField("access token", text: $pasted).padding(10).background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
                                Button("Use token") { api.access = pasted; pasted = "" }.disabled(pasted.isEmpty)
                            }
                        }
                    }.padding(16)
                }
            }.navigationTitle("Account")
        }
    }
}