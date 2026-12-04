import AppKit
import AVFoundation

struct Track: Identifiable, Hashable {
    let id: Int
    let title: String
    let selected: Bool
}

/// Playback state mirrored from mpv for SwiftUI, plus every player action. Main thread only.
final class Player: ObservableObject {
    static let shared = Player()

    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg", "ts", "m2ts", "mts", "3gp", "ogv", "vob", "hevc"]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "flac", "wav", "aif", "aiff", "caf", "alac", "ogg", "oga", "opus", "wma", "ape", "wv", "mka", "dsf", "dff"]

    let mpv: MPV
    weak var window: NSWindow?

    @Published var idle = true
    @Published var paused = true
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var volume: Double = 100
    @Published var muted = false
    @Published var speed: Double = 1
    @Published var title = ""
    @Published var artist = ""
    @Published var album = ""
    @Published var isAudio = false
    @Published var artwork: NSImage?
    @Published var audioTracks: [Track] = []
    @Published var subtitleTracks: [Track] = []
    @Published var playlistIndex = 0
    @Published var playlistCount = 0
    @Published var toast: String?
    @Published var showInfo = false
    @Published var onTop = false
    @Published var isFullscreen = false

    private var path: String?
    private var toastWork: DispatchWorkItem?
    private var noSleep: NSObjectProtocol?
    /// Files asked for before the video output existed (Finder launches, the command line).
    private var pendingOpen: [URL] = []

    private init() {
        Pref.register()
        let watchLater = Pref.supportDirectory.appendingPathComponent("watch_later")
        try? FileManager.default.createDirectory(at: watchLater, withIntermediateDirectories: true)
        mpv = MPV(
            options: [
                ("vo", "libmpv"), ("idle", "yes"), ("terminal", "no"), ("ytdl", "no"),
                ("input-default-bindings", "no"), ("input-vo-keyboard", "no"), ("osd-level", "0"),
                ("audio-display", "no"), ("volume-max", "150"),
                ("watch-later-directory", watchLater.path), ("watch-later-options", "start"),
            ],
            observe: ["pause", "time-pos", "duration", "volume", "mute", "speed", "track-list", "playlist-pos", "playlist-count",
                      "media-title", "metadata", "idle-active", "path"]
        )
        mpv.onEvent = { [weak self] in self?.handle($0) }
        mpv.onRenderReady = { [weak self] in
            guard let self, !self.pendingOpen.isEmpty else { return }
            let urls = self.pendingOpen
            self.pendingOpen = []
            self.open(urls)
        }
        applySettings()
    }

    func applySettings() {
        let d = UserDefaults.standard
        let resume = d.bool(forKey: Pref.resume) ? "yes" : "no"
        mpv.set("hwdec", d.bool(forKey: Pref.hwdec) ? "auto-safe" : "no")
        mpv.set("loop-file", d.bool(forKey: Pref.loop) ? "inf" : "no")
        // "always" stops at the end of each file even when the folder has more
        mpv.set("keep-open", d.bool(forKey: Pref.autoplay) ? "yes" : "always")
        mpv.set("save-position-on-quit", resume)
        mpv.set("resume-playback", resume)
        mpv.set("audio-spdif", d.bool(forKey: Pref.passthrough) ? "ac3,eac3,dts,dts-hd,truehd" : "")
    }

    // MARK: mpv events

    private func handle(_ event: MPVEvent) {
        switch event {
        case .property(let name):
            switch name {
            case "pause":
                paused = mpv.flag("pause")
                updateSleep()
            case "time-pos":
                let p = mpv.double("time-pos")
                // a few updates a second are enough for the clock and the slider
                if abs(p - position) >= 0.25 { position = p }
            case "duration": duration = mpv.double("duration")
            case "volume": volume = mpv.double("volume")
            case "mute": muted = mpv.flag("mute")
            case "speed": speed = mpv.double("speed")
            case "track-list": readTracks()
            case "playlist-pos": playlistIndex = mpv.int("playlist-pos")
            case "playlist-count": playlistCount = mpv.int("playlist-count")
            case "media-title", "metadata": readMetadata()
            case "idle-active":
                idle = mpv.flag("idle-active")
                if idle { reset() }
                updateSleep()
            case "path":
                path = mpv.string("path")
                position = 0
                loadArtwork()
            default: break
            }
        case .endFile(let error):
            if error {
                let ext = (path.map { URL(fileURLWithPath: $0).pathExtension.lowercased() }) ?? ""
                showToast(ext == "m4p" ? tr("Protected iTunes files (.m4p) can't be played") : tr("Can't play this file"))
            }
        case .shutdown:
            break
        }
    }

    private func reset() {
        title = ""; artist = ""; album = ""
        isAudio = false; artwork = nil
        position = 0; duration = 0
        audioTracks = []; subtitleTracks = []
        window?.title = "Reyer"
    }

    private func readTracks() {
        var audio: [Track] = [], subs: [Track] = []
        var types = Set<String>()
        for i in 0..<mpv.int("track-list/count") {
            let p = "track-list/\(i)/"
            let type = mpv.string(p + "type") ?? ""
            let id = mpv.int(p + "id")
            if type == "video" && !mpv.flag(p + "albumart") { types.insert("video") }
            if type == "audio" { types.insert("audio") }
            let parts = [mpv.string(p + "title"), mpv.string(p + "lang")?.uppercased(), mpv.string(p + "codec")]
            let name = parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            let track = Track(id: id, title: name.isEmpty ? "\(tr("Track")) \(id)" : name, selected: mpv.flag(p + "selected"))
            if type == "audio" { audio.append(track) }
            if type == "sub" { subs.append(track) }
        }
        audioTracks = audio
        subtitleTracks = subs
        isAudio = types == ["audio"]
        updateSleep()
    }

    private func readMetadata() {
        let tag = { (k: String) in self.mpv.string("metadata/by-key/\(k)") ?? "" }
        title = tag("title").isEmpty ? (mpv.string("media-title") ?? "") : tag("title")
        artist = tag("artist")
        album = tag("album")
        window?.title = title.isEmpty ? "Reyer" : title
    }

    /// Embedded cover through AVFoundation (mp3, m4a, aac, aiff…); other files get generated art.
    private func loadArtwork() {
        artwork = nil
        guard let path else { return }
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        Task {
            guard let items = try? await asset.load(.commonMetadata) else { return }
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork) {
                if let data = try? await item.load(.dataValue), let image = NSImage(data: data) {
                    await MainActor.run {
                        if self.path == path { self.artwork = image }
                    }
                    return
                }
            }
        }
    }

    /// Keeps the display awake while a video plays.
    private func updateSleep() {
        let want = !idle && !paused && !isAudio
        if want, noSleep == nil {
            noSleep = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Playing video")
        } else if !want, let token = noSleep {
            ProcessInfo.processInfo.endActivity(token)
            noSleep = nil
        }
    }

    // MARK: opening

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        if panel.runModal() == .OK { open(panel.urls) }
    }

    /// One file queues the rest of its folder (natural order); folders open their media files.
    func open(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard mpv.hasRenderContext else {
            debug("open deferred until the video output is ready")
            let first = pendingOpen.isEmpty
            pendingOpen = urls
            if first {
                // never wait forever: without video output, sound still plays
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, !self.pendingOpen.isEmpty else { return }
                    debug("no video output after 2 s, opening anyway")
                    let pending = self.pendingOpen
                    self.pendingOpen = []
                    self.load(pending)
                }
            }
            return
        }
        load(urls)
    }

    private func load(_ urls: [URL]) {
        var files: [URL] = []
        var start = 0
        if urls.count == 1, !isDirectory(urls[0]) {
            let file = urls[0].standardizedFileURL
            let siblings = UserDefaults.standard.bool(forKey: Pref.autoplay) ? mediaFiles(in: file.deletingLastPathComponent()) : []
            if let i = siblings.firstIndex(of: file) {
                files = siblings
                start = i
            } else {
                files = [file] // unknown extensions are still tried
            }
        } else {
            for url in urls {
                files += isDirectory(url) ? mediaFiles(in: url) : [url]
            }
        }
        guard !files.isEmpty else {
            showToast(tr("No playable files"))
            return
        }
        saveResume()
        // the chosen file starts at once; its neighbours are queued around it
        mpv.command(["loadfile", files[start].path, "replace"])
        for (i, f) in files.enumerated() where i != start {
            if i < start {
                mpv.command(["loadfile", f.path, "insert-at", String(i)])
            } else {
                mpv.command(["loadfile", f.path, "append"])
            }
        }
        mpv.set("pause", "no")
        NSDocumentController.shared.noteNewRecentDocumentURL(files[start])
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private func mediaFiles(in folder: URL) -> [URL] {
        let known = Player.videoExtensions.union(Player.audioExtensions)
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return items
            .filter { known.contains($0.pathExtension.lowercased()) }
            .map(\.standardizedFileURL)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func addSubtitleFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            mpv.command(["sub-add", url.path, "select"])
        }
    }

    private func saveResume() {
        if !idle && UserDefaults.standard.bool(forKey: Pref.resume) {
            mpv.command(["write-watch-later-config"])
        }
    }

    func shutdown() {
        saveResume()
        mpv.destroy()
    }

    // MARK: playback

    func togglePause() {
        if idle { openPanel() } else { mpv.command(["cycle", "pause"]) }
    }

    func seek(by seconds: Double) {
        guard !idle else { return }
        mpv.command(["seek", String(seconds), "relative"])
    }

    func seek(to seconds: Double, exact: Bool = true) {
        guard !idle else { return }
        mpv.command(["seek", String(seconds), exact ? "absolute" : "absolute+keyframes"])
    }

    func setVolume(_ v: Double) {
        mpv.set("volume", min(max(v, 0), 150))
        if muted { mpv.set("mute", "no") }
    }

    /// Up to 150%: past 100 is a boost for quiet files.
    func changeVolume(_ delta: Double) {
        let v = min(max(volume + delta, 0), 150)
        setVolume(v)
        showToast("\(tr("Volume")) \(Int(v.rounded()))%")
    }

    func toggleMute() {
        mpv.command(["cycle", "mute"])
        showToast(muted ? tr("Sound On") : tr("Muted"))
    }

    func setSpeed(_ s: Double) {
        let v = min(max(s, 0.25), 4)
        mpv.set("speed", v)
        showToast("\(tr("Speed")) \(speedText(v))")
    }

    func stepSpeed(_ direction: Int) {
        setSpeed(((speed / 0.25).rounded() + Double(direction)) * 0.25)
    }

    func next() {
        guard playlistIndex + 1 < playlistCount else { return }
        saveResume()
        mpv.command(["playlist-next"])
    }

    /// Restarts the track when more than 4 s in, otherwise goes to the previous one.
    func previous() {
        if position > 4 || playlistIndex == 0 {
            seek(to: 0)
        } else {
            saveResume()
            mpv.command(["playlist-prev"])
        }
    }

    func selectAudio(_ id: Int) { mpv.set("aid", String(id)) }
    func selectSubtitle(_ id: Int?) { mpv.set("sid", id.map { String($0) } ?? "no") }
    func cycleAudio() { mpv.command(["cycle", "aid"]) }
    func cycleSubtitle() { mpv.command(["cycle", "sid"]) }

    // MARK: window

    func attach(_ window: NSWindow) {
        guard self.window !== window else { return }
        debug("window attached, frame \(window.frame), visible \(window.isVisible)")
        self.window = window
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        window.backgroundColor = .black
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in self?.isFullscreen = true }
        nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in self?.isFullscreen = false }
    }

    func toggleFullscreen() { window?.toggleFullScreen(nil) }

    func setOnTop(_ on: Bool) {
        onTop = on
        window?.level = on ? .floating : .normal
    }

    /// The traffic lights fade with the dock over a playing video.
    func setChromeVisible(_ visible: Bool) {
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            for b in buttons { self.window?.standardWindowButton(b)?.animator().alphaValue = visible ? 1 : 0 }
        }
    }

    func showToast(_ text: String) {
        toastWork?.cancel()
        toast = text
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    // MARK: file information

    func fileInfo() -> [(String, String)] {
        var rows: [(String, String)] = []
        func add(_ key: String, _ value: String?) {
            if let value, !value.isEmpty { rows.append((tr(key), value)) }
        }
        add("File", mpv.string("filename"))
        add("Format", mpv.string("file-format"))
        let size = mpv.int("file-size")
        add("Size", size > 0 ? ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) : nil)
        add("Duration", duration > 0 ? timeText(duration) : nil)
        if !isAudio {
            add("Video", mpv.string("video-codec"))
            let w = mpv.int("video-params/w"), h = mpv.int("video-params/h")
            add("Resolution", w > 0 ? "\(w) × \(h)" : nil)
            let fps = mpv.double("container-fps")
            add("Frame Rate", fps > 0 ? String(format: "%.3g fps", fps) : nil)
            let color = [mpv.string("video-params/primaries"), mpv.string("video-params/gamma")].compactMap { $0 }
            add("Color", color.joined(separator: ", "))
        }
        add("Audio", mpv.string("audio-codec"))
        add("Channels", mpv.string("audio-params/hr-channels"))
        let rate = mpv.int("audio-params/samplerate")
        add("Sample Rate", rate > 0 ? "\(rate) Hz" : nil)
        add("Title", title)
        add("Artist", artist)
        add("Album", album)
        add("Audio Tracks", audioTracks.count > 1 ? String(audioTracks.count) : nil)
        add("Subtitles", subtitleTracks.isEmpty ? nil : String(subtitleTracks.count))
        return rows
    }
}

func timeText(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "0:00" }
    let s = Int(t)
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

/// 1.0×, 1.25×, 0.5×
func speedText(_ s: Double) -> String {
    var t = String(format: "%.2f", s)
    if t.hasSuffix("0") { t.removeLast() }
    return t + "×"
}
