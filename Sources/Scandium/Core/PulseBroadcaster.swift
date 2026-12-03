// PulseBroadcaster.swift — Sends what's playing to a pulseSSS relay (e.g. forbandelse.com)
// Project: Scandium (pulseSSS fork) | License: GPL-3.0
//
// Linked from the pulseSSS phone app (admin panel → "link scandium"), which opens
// scandiumpulse://pair?relay=<https url>&key=<phone key>. The key is kept in the Keychain.
// Every track change, pause, resume and seek is posted to <relay>/track right away, with the playback
// position, so the site can show a progress bar. While playing it is re-sent every 60 s so the relay
// knows it's still current. Stopping (nothing loaded) clears it. Background audio keeps the app awake
// while music plays, so this works with the screen locked too.

import Foundation
import Combine

@MainActor
final class PulseBroadcaster: ObservableObject {
    static let shared = PulseBroadcaster()

    /// The Settings toggle. Off = the relay is told nothing is playing, and nothing more is sent.
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            lastSent = nil
            send(force: true)
        }
    }
    @Published private(set) var relayURL: URL?
    @Published private(set) var status: String = ""

    private static let enabledKey = "pulse.enabled"
    private static let relayKey = "pulse.relay"
    private static let keychainKey = "pulse.phoneKey"

    private weak var player: AudioPlayerEngine?
    private var cancellables = Set<AnyCancellable>()
    private var heartbeat: Timer?
    private var seekWatch: Timer?
    private var lastSent: (trackID: Int?, playing: Bool)?
    /// Position we last told the relay (ms) and when, to notice seeks.
    private var sentPosition: (ms: Int, at: Date)?
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        return URLSession(configuration: config)
    }()

    private init() {
        enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        if let raw = UserDefaults.standard.string(forKey: Self.relayKey), let url = URL(string: raw),
           KeychainHelper.loadString(key: Self.keychainKey) != nil {
            relayURL = url
        }
    }

    var linked: Bool { relayURL != nil }
    var host: String { relayURL?.host ?? "" }

    func attach(_ player: AudioPlayerEngine) {
        self.player = player
        player.$currentTrack
            .combineLatest(player.$playbackState)
            // Track changes go loading -> playing; wait a moment so we send the settled state once.
            .debounce(for: .milliseconds(800), scheduler: RunLoop.main)
            .sink { [weak self] _, _ in self?.send(force: false) }
            .store(in: &cancellables)
        heartbeat = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.beat() }
        }
        seekWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkSeek() }
        }
    }

    // MARK: - Linking

    /// Handles scandiumpulse://pair?relay=…&key=…. Returns false if the link isn't one.
    @discardableResult
    func pair(with link: URL) -> Bool {
        guard link.scheme == "scandiumpulse", link.host == "pair",
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems,
              let relayText = items.first(where: { $0.name == "relay" })?.value,
              let relay = URL(string: relayText), relay.scheme == "https",
              let key = items.first(where: { $0.name == "key" })?.value, key.count >= 16 else { return false }
        _ = KeychainHelper.saveString(key: Self.keychainKey, value: key)
        UserDefaults.standard.set(relay.absoluteString, forKey: Self.relayKey)
        relayURL = relay
        status = "linked to \(relay.host ?? "relay")"
        lastSent = nil
        send(force: true)
        return true
    }

    func unlink() {
        post(["playing": false])  // clear the site before forgetting the key
        _ = KeychainHelper.delete(key: Self.keychainKey)
        UserDefaults.standard.removeObject(forKey: Self.relayKey)
        relayURL = nil
        status = ""
    }

    // MARK: - Sending

    private func beat() {
        guard let player, isPlaying(player.playbackState) else { return }
        send(force: true)
    }

    private func isPlaying(_ state: AudioPlayerEngine.PlaybackState) -> Bool {
        state == .playing || state == .loading
    }

    private var positionMs: Int { Int(((player?.currentTime ?? 0) * 1000).rounded()) }

    /// A seek (or a stall) moves the real position away from where the site thinks it is.
    private func checkSeek() {
        guard let player, let sent = sentPosition, lastSent?.trackID != nil else { return }
        let elapsed = isPlaying(player.playbackState) ? Int(Date().timeIntervalSince(sent.at) * 1000) : 0
        if abs(positionMs - (sent.ms + elapsed)) > 3000 { send(force: true) }
    }

    private func send(force: Bool) {
        guard linked else { return }
        let track = player?.currentTrack
        let state = player?.playbackState ?? .idle
        let paused = state == .paused
        // Something is loaded (playing or paused) and sharing is on. Stopped / nothing loaded clears it.
        let showing = enabled && track != nil && (isPlaying(state) || paused)
        let playing = showing && !paused
        let key = (trackID: showing ? track?.id : nil, playing: playing)
        if !force, let last = lastSent, last.trackID == key.trackID, last.playing == key.playing { return }
        lastSent = key

        guard showing, let track else {
            sentPosition = nil
            post(["playing": false])
            return
        }
        let playerDuration = Int(((player?.duration ?? 0) * 1000).rounded())
        let position = positionMs
        sentPosition = (position, Date())
        var body: [String: Any] = [
            "playing": playing,
            "paused": paused,
            "title": track.title,
            "artist": track.user?.username ?? "",
            "duration": playerDuration > 0 ? playerDuration : (track.fullDuration ?? track.duration),
            "position": position,
        ]
        if let url = track.permalinkURL { body["url"] = url }
        if let art = track.artworkURL { body["artwork"] = art }
        post(body)
    }

    private func post(_ body: [String: Any]) {
        guard let base = relayURL, let key = KeychainHelper.loadString(key: Self.keychainKey) else { return }
        var request = URLRequest(url: base.appendingPathComponent("track"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        session.dataTask(with: request) { [weak self] _, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            Task { @MainActor in
                guard let self else { return }
                if error != nil {
                    self.status = "can't reach \(self.host)"
                } else if code == 401 {
                    self.status = "link no longer valid. link again from pulseSSS"
                } else if code == 404 {
                    self.status = "relay doesn't support this yet. redeploy it"
                } else if code == 200 {
                    self.status = body["title"] != nil ? "sent to \(self.host)" : "nothing playing"
                } else {
                    self.status = "relay error \(code)"
                }
            }
        }.resume()
    }
}
