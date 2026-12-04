import SwiftUI

// MARK: glass

extension View {
    /// System Liquid Glass on macOS 26, the blurred system material before it.
    /// `clear` is the see-through variant Apple uses over media; it needs a dim behind it for legibility.
    @ViewBuilder func reyerGlass<S: Shape>(in shape: S, clear: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(clear ? Glass.clear : Glass.regular, in: shape)
        } else {
            self.background(clear ? .ultraThinMaterial : .regularMaterial, in: shape)
        }
    }

    @ViewBuilder func reyerGlassButton() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}

// MARK: window content

/// The window's content: the video view with the SwiftUI interface in a transparent view on top.
/// Two sibling AppKit views keep the order fixed, so the glass always lies over the picture.
struct PlayerWindowContent: NSViewRepresentable {
    func makeNSView(context: Context) -> PlayerContainerView { PlayerContainerView(player: .shared) }
    func updateNSView(_ view: PlayerContainerView, context: Context) {}
}

final class PlayerContainerView: NSView {
    private let player: Player
    private let video: VideoView
    private let overlay: NSHostingView<ContentView>

    init(player: Player) {
        self.player = player
        video = VideoView(renderer: player.mpv.renderer)
        overlay = NSHostingView(rootView: ContentView(player: player))
        super.init(frame: .zero)
        overlay.sizingOptions = []
        overlay.appearance = NSAppearance(named: .darkAqua)
        for v in [video, overlay] as [NSView] {
            v.frame = bounds
            v.autoresizingMask = [.width, .height]
            addSubview(v)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { player.attach(window) }
    }
}

/// The interface over the video: empty state, Now Playing, the dock, toasts.
struct ContentView: View {
    @ObservedObject var player: Player
    @State private var controlsVisible = true
    @State private var hoveringDock = false
    /// Last pointer move: a plain reference, so moving the mouse does not redraw the interface.
    @State private var activity = Activity()
    @State private var dropTargeted = false
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    private var showControls: Bool { controlsVisible || player.paused || player.isAudio || player.idle }

    var body: some View {
        ZStack {
            // the bare video: drag to move the window, double click for full screen
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { player.toggleFullscreen() }
                .windowDrag()

            if player.isAudio && !player.idle {
                NowPlayingView(player: player)
                    .allowsHitTesting(false)
            }

            if player.idle {
                EmptyStateView(player: player)
            }

            // over a video: a soft dim under the window buttons and under the dock keeps them legible
            if !player.idle && !player.isAudio {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 90)
                    Spacer()
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 200)
                }
                .opacity(showControls ? 1 : 0)
                .allowsHitTesting(false)
            }

            VStack {
                Spacer()
                if !player.idle {
                    ControlDock(player: player, overVideo: !player.isAudio)
                        .onHover { hoveringDock = $0 }
                        .padding(.horizontal, 24)
                        .padding(.bottom, 20)
                }
            }
            .opacity(showControls ? 1 : 0)
            .allowsHitTesting(showControls)

            VStack {
                if let text = player.toast {
                    Text(text)
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .reyerGlass(in: Capsule())
                        .padding(.top, 44)
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
                Spacer()
            }
            .allowsHitTesting(false)

            if dropTargeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .animation(.smooth(duration: 0.3), value: showControls)
        .animation(.smooth(duration: 0.3), value: player.toast)
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
        .onContinuousHover { phase in
            if case .active = phase {
                activity.lastMove = Date()
                if !controlsVisible { controlsVisible = true }
            }
        }
        .onReceive(tick) { _ in
            // REYER_DEBUG keeps the dock up for screenshots
            if controlsVisible && !hoveringDock && !debugEnabled && Date().timeIntervalSince(activity.lastMove) > 2.5 {
                controlsVisible = false
                if player.isFullscreen { NSCursor.setHiddenUntilMouseMoves(true) }
            }
        }
        .onChange(of: showControls) { _, visible in player.setChromeVisible(visible) }
        .dropDestination(for: URL.self) { urls, _ in
            player.open(urls)
            return !urls.isEmpty
        } isTargeted: { dropTargeted = $0 }
        .sheet(isPresented: $player.showInfo) { FileInfoView(player: player) }
    }
}

final class Activity {
    var lastMove = Date()
}

extension View {
    @ViewBuilder func windowDrag() -> some View {
        if #available(macOS 15.0, *) {
            self.gesture(WindowDragGesture())
        } else {
            self
        }
    }
}

// MARK: dock

struct ControlDock: View {
    @ObservedObject var player: Player
    var overVideo = false
    @State private var scrub: Double?

    private var shown: Double { scrub ?? player.position }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text(timeText(shown))
                    .frame(minWidth: 46, alignment: .trailing)
                Slider(
                    value: Binding(get: { shown }, set: { v in
                        scrub = v
                        player.seek(to: v, exact: false)
                    }),
                    in: 0...max(player.duration, 1),
                    onEditingChanged: { editing in
                        if !editing, let v = scrub {
                            player.seek(to: v)
                            scrub = nil
                        }
                    }
                )
                .controlSize(.small)
                .disabled(player.duration <= 0)
                Text("-" + timeText(max(player.duration - shown, 0)))
                    .frame(minWidth: 46, alignment: .leading)
            }
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                DockButton(symbol: volumeSymbol, help: tr("Mute")) { player.toggleMute() }
                Slider(value: Binding(get: { player.muted ? 0 : min(player.volume, 100) }, set: { player.setVolume($0) }), in: 0...100)
                    .controlSize(.mini)
                    .frame(width: 84)

                Spacer(minLength: 12)

                DockButton(symbol: "backward.fill", help: tr("Previous")) { player.previous() }
                DockButton(symbol: player.paused ? "play.fill" : "pause.fill", size: 24, help: player.paused ? tr("Play") : tr("Pause")) { player.togglePause() }
                DockButton(symbol: "forward.fill", help: tr("Next")) { player.next() }
                    .disabled(player.playlistIndex + 1 >= player.playlistCount)

                Spacer(minLength: 12)

                SpeedControl(player: player)
                TrackMenus(player: player)
                DockButton(symbol: "info.circle", help: tr("File Info")) { player.showInfo = true }
                DockButton(symbol: player.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", help: tr("Full Screen")) { player.toggleFullscreen() }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: 680)
        .reyerGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous), clear: overVideo)
    }

    private var volumeSymbol: String {
        if player.muted || player.volume == 0 { return "speaker.slash.fill" }
        return player.volume < 34 ? "speaker.wave.1.fill" : player.volume < 67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
    }
}

struct DockButton: View {
    let symbol: String
    var size: CGFloat = 15
    var help: String = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .frame(width: size + 18, height: size + 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// [ − ] 1.0× [ + ]: steps of 0.25×, a click on the number resets, right click shows presets.
struct SpeedControl: View {
    @ObservedObject var player: Player

    var body: some View {
        HStack(spacing: 0) {
            DockButton(symbol: "minus", size: 10, help: tr("Slower")) { player.stepSpeed(-1) }
            Button { player.setSpeed(1) } label: {
                Text(speedText(player.speed))
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .frame(minWidth: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tr("Normal Speed"))
            .contextMenu {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { s in
                    Button(speedText(s)) { player.setSpeed(s) }
                }
            }
            DockButton(symbol: "plus", size: 10, help: tr("Faster")) { player.stepSpeed(1) }
        }
    }
}

struct TrackMenus: View {
    @ObservedObject var player: Player

    var body: some View {
        HStack(spacing: 0) {
            Menu {
                Toggle(tr("Off"), isOn: Binding(get: { !player.subtitleTracks.contains { $0.selected } }, set: { _ in player.selectSubtitle(nil) }))
                ForEach(player.subtitleTracks) { t in
                    Toggle(t.title, isOn: Binding(get: { t.selected }, set: { _ in player.selectSubtitle(t.id) }))
                }
                Divider()
                Button(tr("Add Subtitle File…")) { player.addSubtitleFile() }
            } label: {
                Image(systemName: "captions.bubble")
                    .font(.system(size: 15, weight: .semibold))
            }
            .help(tr("Subtitles"))

            if player.audioTracks.count > 1 {
                Menu {
                    ForEach(player.audioTracks) { t in
                        Toggle(t.title, isOn: Binding(get: { t.selected }, set: { _ in player.selectAudio(t.id) }))
                    }
                } label: {
                    Image(systemName: "waveform")
                        .font(.system(size: 15, weight: .semibold))
                }
                .help(tr("Audio"))
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

// MARK: now playing

struct NowPlayingView: View {
    @ObservedObject var player: Player

    var body: some View {
        ZStack {
            Color.black
                .overlay {
                    if let art = player.artwork {
                        Image(nsImage: art)
                            .resizable()
                            .scaledToFill()
                            .blur(radius: 70)
                            .opacity(0.6)
                    } else {
                        placeholder.opacity(0.45).blur(radius: 40)
                    }
                }
                .clipped()

            VStack(spacing: 22) {
                Group {
                    if let art = player.artwork {
                        Image(nsImage: art).resizable().scaledToFill()
                    } else {
                        placeholder.overlay {
                            Image(systemName: "music.note")
                                .font(.system(size: 72, weight: .light))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                }
                .frame(width: 240, height: 240)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 30, y: 14)

                VStack(spacing: 6) {
                    Text(player.title.isEmpty ? " " : player.title)
                        .font(.title2.weight(.semibold))
                    if !player.artist.isEmpty {
                        Text(player.artist).font(.title3).foregroundStyle(.secondary)
                    }
                    if !player.album.isEmpty {
                        Text(player.album).font(.callout).foregroundStyle(.tertiary)
                    }
                }
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.horizontal, 40)
            }
            .padding(.bottom, 110)
        }
    }

    /// Generated cover: a gradient whose hue comes from the title, the same every time.
    private var placeholder: some View {
        let seed = player.title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        let hue = Double(seed % 360) / 360
        return LinearGradient(
            colors: [Color(hue: hue, saturation: 0.6, brightness: 0.8), Color(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.35)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
    }
}

// MARK: empty window

struct EmptyStateView: View {
    @ObservedObject var player: Player
    @State private var background: NSImage? = EmptyStateView.ambient()

    var body: some View {
        ZStack {
            Color.black
                .overlay {
                    if let bg = background {
                        Image(nsImage: bg).resizable().scaledToFill().blur(radius: 30).opacity(0.7)
                    }
                }
                .clipped()
                .allowsHitTesting(false)

            VStack(spacing: 18) {
                Image(systemName: "play.rectangle.on.rectangle")
                    .font(.system(size: 52, weight: .light))
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)
                Text(tr("Drop a video or audio file here"))
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)
                Button { player.openPanel() } label: {
                    Label(tr("Open…"), systemImage: "folder")
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                }
                .controlSize(.large)
                .reyerGlassButton()
            }
        }
    }

    /// One of the bundled ambient pictures, picked at random.
    private static func ambient() -> NSImage? {
        let n = Int.random(in: 1...4)
        guard let url = Bundle.main.url(forResource: "ambient_\(n)", withExtension: "jpg", subdirectory: "backgrounds") else { return nil }
        return NSImage(contentsOf: url)
    }
}

// MARK: file information

struct FileInfoView: View {
    @ObservedObject var player: Player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let rows = player.fileInfo()
        VStack(spacing: 0) {
            Form {
                ForEach(rows.indices, id: \.self) { i in
                    LabeledContent(rows[i].0) {
                        Text(rows[i].1).textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(tr("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 460, height: 500)
    }
}
