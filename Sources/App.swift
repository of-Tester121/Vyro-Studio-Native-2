import SwiftUI
import AVKit
import PhotosUI
import Photos

struct Clip: Codable, Identifiable, Equatable {
    var id = UUID()
    var file: String
    var length: Double
    var start = 0.0
    var end: Double
    var speed = 1.0
    var look = "None"
    var text = ""
    var fade = false
    var mute = false
    var duration: Double { (end - start) / speed }
}

struct Project: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var ratio: String
    var clips: [Clip] = []
    var music: String?
    var size: CGSize {
        ratio == "16:9" ? CGSize(width: 1920, height: 1080) : ratio == "1:1" ? CGSize(width: 1080, height: 1080) : CGSize(width: 1080, height: 1920)
    }
}

final class Store: ObservableObject {
    @Published var projects: [Project] = []
    let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    func folder(_ p: Project) -> URL { root.appendingPathComponent(p.id.uuidString) }
    init() {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        projects = dirs.compactMap { try? JSONDecoder().decode(Project.self, from: Data(contentsOf: $0.appendingPathComponent("project.json"))) }
            .sorted { $0.name < $1.name }
    }
    func save(_ p: Project) {
        if let i = projects.firstIndex(where: { $0.id == p.id }) { projects[i] = p } else { projects.append(p) }
        try? FileManager.default.createDirectory(at: folder(p), withIntermediateDirectories: true)
        try? JSONEncoder().encode(p).write(to: folder(p).appendingPathComponent("project.json"), options: .atomic)
    }
    func delete(_ p: Project) {
        try? FileManager.default.removeItem(at: folder(p))
        projects.removeAll { $0.id == p.id }
    }
}

extension View {
    @ViewBuilder func glass() -> some View {
        if #available(iOS 26.0, *) { self.glassEffect(in: .rect(cornerRadius: 20)) }
        else { self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20)) }
    }
}

let backdrop = LinearGradient(colors: [Color(red: 0.27, green: 0.16, blue: 0.52), Color(red: 0.035, green: 0.035, blue: 0.05)], startPoint: .topLeading, endPoint: .bottom)

@main struct VyroApp: App {
    @StateObject var store = Store()
    init() { try? AVAudioSession.sharedInstance().setCategory(.playback) }
    var body: some Scene {
        WindowGroup { HomeView().environmentObject(store).preferredColorScheme(.dark).tint(.purple) }
    }
}

struct HomeView: View {
    @EnvironmentObject var store: Store
    var body: some View {
        NavigationStack {
            List {
                ForEach(store.projects) { p in
                    NavigationLink { EditorView(p: p) } label: {
                        VStack(alignment: .leading) {
                            Text(p.name).font(.headline)
                            Text("\(p.ratio), \(p.clips.count) clips").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { set in set.map { store.projects[$0] }.forEach(store.delete) }
                if store.projects.isEmpty { Text("Tap New project to start.") }
            }
            .scrollContentBackground(.hidden)
            .background(backdrop)
            .navigationTitle("VYRO Studio")
            .toolbar {
                Menu("New project") {
                    ForEach(["9:16", "16:9", "1:1"], id: \.self) { r in
                        Button(r) { store.save(Project(name: "Project \(store.projects.count + 1)", ratio: r)) }
                    }
                }
            }
        }
    }
}

struct EditorView: View {
    @EnvironmentObject var store: Store
    @State var p: Project
    @State private var player = AVPlayer()
    @State private var picks: [PhotosPickerItem] = []
    @State private var selected: UUID?
    @State private var busy = false
    @State private var pickMusic = false
    @State private var message: String?

    var body: some View {
        VStack(spacing: 10) {
            VideoPlayer(player: player).frame(maxHeight: 330)
            HStack {
                PhotosPicker("Add media", selection: $picks, matching: .any(of: [.videos, .images]))
                Spacer()
                Button(p.music == nil ? "Add music" : "Remove music") {
                    if p.music == nil { pickMusic = true } else { p.music = nil }
                }
                Spacer()
                Button("Export", action: export).disabled(p.clips.isEmpty)
            }.padding().glass()
            if busy { ProgressView("Working") }
            ScrollView(.horizontal) {
                HStack {
                    ForEach(Array(p.clips.enumerated()), id: \.element.id) { i, c in
                        Button("Clip \(i + 1)  \(String(format: "%.1f", c.duration))s") { selected = c.id }
                            .padding(10).glass()
                            .overlay(RoundedRectangle(cornerRadius: 20).stroke(selected == c.id ? Color.purple : .clear, lineWidth: 2))
                    }
                }.padding(2)
            }
            ScrollView {
                if let c = p.clips.first(where: { $0.id == selected }) { controls(c) }
                else { Text("Add media, then tap a clip to edit it.").foregroundStyle(.secondary) }
            }
        }
        .padding(.horizontal)
        .background(backdrop)
        .disabled(busy)
        .navigationTitle($p.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(busy)
        .task(id: p) {
            store.save(p)
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            if p.clips.isEmpty { player.replaceCurrentItem(with: nil); return }
            guard let (comp, video) = try? await build(p, folder: store.folder(p)) else { message = "Preview could not be built."; return }
            let item = AVPlayerItem(asset: comp)
            item.videoComposition = video
            player.replaceCurrentItem(with: item)
        }
        .onChange(of: picks) { _, items in
            if items.isEmpty { return }
            Task {
                busy = true
                for item in items {
                    do { p.clips.append(try await importMedia(item, size: p.size, folder: store.folder(p))) }
                    catch { message = "One item could not be imported." }
                }
                picks = []
                busy = false
            }
        }
        .fileImporter(isPresented: $pickMusic, allowedContentTypes: [.audio]) { result in
            guard let url = try? result.get() else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let name = UUID().uuidString + "." + url.pathExtension
            do { try FileManager.default.copyItem(at: url, to: store.folder(p).appendingPathComponent(name)); p.music = name }
            catch { message = "Music could not be imported." }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("OK") {} }
        .onDisappear { player.pause() }
    }

    func controls(_ c: Clip) -> some View {
        let b = Binding<Clip>(
            get: { p.clips.first { $0.id == c.id } ?? c },
            set: { v in if let i = p.clips.firstIndex(where: { $0.id == c.id }) { p.clips[i] = v } })
        return VStack(spacing: 12) {
            Text("Trim start")
            Slider(value: Binding(get: { b.wrappedValue.start }, set: { b.wrappedValue.start = min($0, b.wrappedValue.end - 0.2) }), in: 0...c.length)
            Text("Trim end")
            Slider(value: Binding(get: { b.wrappedValue.end }, set: { b.wrappedValue.end = max($0, b.wrappedValue.start + 0.2) }), in: 0...c.length)
            Picker("Speed", selection: b.speed) {
                ForEach([0.5, 1.0, 1.5, 2.0], id: \.self) { Text("\($0, specifier: "%g")x").tag($0) }
            }.pickerStyle(.segmented)
            Picker("Effect", selection: b.look) {
                ForEach(["None", "Mono", "Sepia", "Vivid", "Chrome", "Invert", "Blur", "Vignette"], id: \.self) { Text($0) }
            }
            TextField("Text on this clip", text: b.text).textFieldStyle(.roundedBorder)
            Toggle("Fade in from black", isOn: b.fade)
            Toggle("Mute", isOn: b.mute)
            HStack {
                Button("Move left") { move(c.id, -1) }
                Button("Move right") { move(c.id, 1) }
                Button("Split", action: split)
            }
            HStack {
                Button("Duplicate") {
                    var copy = b.wrappedValue
                    copy.id = UUID()
                    p.clips.append(copy)
                }
                Button("Delete", role: .destructive) { p.clips.removeAll { $0.id == c.id } }
            }
        }.buttonStyle(.bordered).padding().glass()
    }

    func move(_ id: UUID, _ step: Int) {
        guard let i = p.clips.firstIndex(where: { $0.id == id }), p.clips.indices.contains(i + step) else { return }
        p.clips.swapAt(i, i + step)
    }

    func split() {
        var t = player.currentTime().seconds
        for (i, c) in p.clips.enumerated() {
            if t > 0.2 && t < c.duration - 0.2 {
                var a = c, b = c
                a.end = c.start + t * c.speed
                b.id = UUID()
                b.start = a.end
                b.fade = false
                p.clips.replaceSubrange(i...i, with: [a, b])
                return
            }
            t -= c.duration
        }
        message = "Pause the video inside a clip, then tap Split."
    }

    func export() {
        player.pause()
        busy = true
        Task {
            do {
                let (comp, video) = try await build(p, folder: store.folder(p))
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
                try await render(comp, video, to: url)
                try await PHPhotoLibrary.shared().performChanges { _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url) }
                message = "Saved to Photos."
            } catch { message = "Export failed: \(error.localizedDescription)" }
            busy = false
        }
    }
}
