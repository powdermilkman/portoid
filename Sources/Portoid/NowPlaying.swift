import AppKit
import MediaPlayer
import SwiftUI

/// What the phone is playing. Shown in the menu, and published as the Mac's own "Now Playing"
/// while the phone plays, so the media keys, Control Center and the menu bar's Now Playing
/// control the phone. Updates arrive on the companion's live stream.
@MainActor
final class NowPlaying: ObservableObject {
    static let shared = NowPlaying()
    weak var device: DeviceManager?
    weak var catalog: AppCatalog?

    @Published private(set) var active = false
    @Published private(set) var app = ""
    @Published private(set) var title = ""
    @Published private(set) var artist = ""
    @Published private(set) var album = ""
    @Published private(set) var playing = false
    @Published private(set) var art: NSImage?
    @Published private(set) var canNext = true
    @Published private(set) var canPrevious = true
    @Published private(set) var canSeek = false
    private(set) var duration: TimeInterval = 0
    private var position: TimeInterval = 0
    private var positionAt = Date()
    private var commandsInstalled = false
    private var claimed = false   // currently the Mac's Now Playing app

    /// The position now, extrapolated from the last update while playing.
    var elapsed: TimeInterval {
        playing ? min(duration > 0 ? duration : .infinity, position + Date().timeIntervalSince(positionAt)) : position
    }

    func update(_ e: [String: Any]) {
        let wasPlaying = playing, wasApp = app
        defer {
            if playing != wasPlaying || app != wasApp {
                NotificationForwarder.log("media: \(active ? app : "none")\(playing ? " playing" : "")\(art != nil ? " (art)" : "")")
            }
        }
        active = e["active"] as? Bool ?? false
        guard active else { clear(); return }
        app = e["app"] as? String ?? ""
        title = e["title"] as? String ?? ""
        artist = e["artist"] as? String ?? ""
        album = e["album"] as? String ?? ""
        playing = e["playing"] as? Bool ?? false
        canNext = e["canNext"] as? Bool ?? true
        canPrevious = e["canPrevious"] as? Bool ?? true
        canSeek = e["canSeek"] as? Bool ?? false
        duration = Double(e["duration"] as? Int ?? 0) / 1000
        position = max(0, Double(e["position"] as? Int ?? 0) / 1000)
        positionAt = Date()
        if let b64 = e["art"] as? String {
            art = b64.isEmpty ? nil : Data(base64Encoded: b64).flatMap(NSImage.init(data:))
        }
        publish()
    }

    func clear() {
        active = false; playing = false; title = ""; artist = ""; album = ""; art = nil
        publish()
    }

    // MARK: Controls (through the companion)

    func send(_ op: String, ms: Int? = nil) {
        guard device?.reachable == true else { return }
        let t = device?.current
        if op == "toggle" { playing.toggle(); positionAt = Date(); publish() }   // feels instant
        Task { _ = await Companion.media(t, op: op, ms: ms) }
    }

    // MARK: The Mac's Now Playing

    private func publish() {
        guard Prefs.d.bool(forKey: Prefs.Key.phoneMediaKeys) else { release(); return }
        let center = MPNowPlayingInfoCenter.default()
        // Only take over the media keys while the phone has something playing, and hand them
        // back when it stops, so the Mac's own players get them again.
        guard active, playing || claimed else { release(); return }
        installCommands()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title.isEmpty ? appName : title,
            MPMediaItemPropertyArtist: artist.isEmpty ? appName : artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
        ]
        if !album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = album }
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let art {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: art.size) { _ in art }
        }
        center.nowPlayingInfo = info
        center.playbackState = playing ? .playing : .paused
        claimed = true
        let cc = MPRemoteCommandCenter.shared()
        cc.nextTrackCommand.isEnabled = canNext
        cc.previousTrackCommand.isEnabled = canPrevious
        cc.changePlaybackPositionCommand.isEnabled = canSeek
        // Paused for a while: give the keys back.
        if !playing {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(120))
                guard let self, !self.playing else { return }
                self.release()
            }
        }
    }

    private func release() {
        guard claimed else { return }
        claimed = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    private var appName: String {
        catalog?.apps.first { $0.package == app }?.name ?? "Phone"
    }

    private func installCommands() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let cc = MPRemoteCommandCenter.shared()
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in self?.send("toggle"); return .success }
        cc.playCommand.addTarget { [weak self] _ in
            if self?.playing == false { self?.send("toggle") }; return .success
        }
        cc.pauseCommand.addTarget { [weak self] _ in
            if self?.playing == true { self?.send("toggle") }; return .success
        }
        cc.nextTrackCommand.addTarget { [weak self] _ in self?.send("next"); return .success }
        cc.previousTrackCommand.addTarget { [weak self] _ in self?.send("previous"); return .success }
        cc.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.send("seek", ms: Int(e.positionTime * 1000)); return .success
        }
    }
}

/// The menu's Now Playing strip.
struct NowPlayingStrip: View {
    @ObservedObject var np = NowPlaying.shared

    var body: some View {
        if np.active {
            HStack(spacing: 10) {
                Group {
                    if let art = np.art {
                        Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
                    } else if let icon = IconStore.shared.image(for: np.app) {
                        Image(nsImage: icon).resizable()
                    } else {
                        Image(systemName: "music.note").foregroundStyle(.secondary)
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 1) {
                    Text(np.title.isEmpty ? "Playing" : np.title).font(.callout.weight(.medium)).lineLimit(1)
                    Text(np.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                HStack(spacing: 12) {
                    Button { np.send("previous") } label: { Image(systemName: "backward.fill") }
                        .disabled(!np.canPrevious)
                    Button { np.send("toggle") } label: {
                        Image(systemName: np.playing ? "pause.fill" : "play.fill").font(.title3)
                    }
                    Button { np.send("next") } label: { Image(systemName: "forward.fill") }
                        .disabled(!np.canNext)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }
}
