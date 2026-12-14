import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

public enum MediaPlaybackCommand: Int32 {
    case play = 0
    case pause = 1
    case togglePlayPause = 2
    case stop = 3
    case nextTrack = 4
    case previousTrack = 5
    case toggleShuffle = 6
}

@MainActor
public final class MediaRemoteStreamService: ObservableObject {
    @Published public private(set) var currentTrack: NowPlayingTrack? {
        didSet {
            currentTrackDidChange.send(currentTrack)
        }
    }
    @Published public private(set) var latestTrackChange: TrackChangeEvent? {
        didSet {
            if let latestTrackChange {
                latestTrackChangeDidEmit.send(latestTrackChange)
            }
        }
    }
    @Published public private(set) var latestNavigationPulse: TrackNavigationPulse?

    internal let currentTrackDidChange = PassthroughSubject<NowPlayingTrack?, Never>()
    internal let latestTrackChangeDidEmit = PassthroughSubject<TrackChangeEvent, Never>()

    private final class StreamProcessHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var stdinPipe: Pipe?
        private var stdoutPipe: Pipe?

        func set(process: Process, stdinPipe: Pipe, stdoutPipe: Pipe) {
            lock.lock()
            self.process = process
            self.stdinPipe = stdinPipe
            self.stdoutPipe = stdoutPipe
            lock.unlock()
        }

        func terminate() {
            lock.lock()
            let proc = process
            let inPipe = stdinPipe
            let outPipe = stdoutPipe
            process = nil
            stdinPipe = nil
            stdoutPipe = nil
            lock.unlock()

            outPipe?.fileHandleForReading.readabilityHandler = nil
            try? outPipe?.fileHandleForReading.close()
            try? inPipe?.fileHandleForWriting.close()
            if let proc, proc.isRunning {
                proc.terminate()
            }
        }
    }

    private let streamHandle = StreamProcessHandle()
    private let streamParseQueue = DispatchQueue(label: "com.island.mr-stream-parse", qos: .utility)
    private var streamRestartTask: Task<Void, Never>?
    private var artworkFallbackTask: Task<Void, Never>?
    private var artworkFallbackTimeoutTask: Task<Void, Never>?
    private var artworkFallbackIdentity: String?
    private var pendingTrackAwaitingArtwork: NowPlayingTrack?
    private var isStreamingActive: Bool = false
    private var streamRestartBackoffSeconds: Double = 2.0
    private var cachedTrackIdentifier: String = ""
    private var cachedArtworkImage: NSImage?
    private var cachedDominantColor: Color = Color(red: 0.85, green: 0.35, blue: 0.48)
    private var isSimulatedTrackActive: Bool = false
    /// Prevents a poll during the first 1.2s after a user clicks Play/Pause from overwriting the optimistic toggle
    private var lastUserCommandTimestamp: Date = .distantPast
    public private(set) var lastNavCommand: MediaPlaybackCommand?
    private var lastNavCommandTimestamp: Date = .distantPast

    public init() {}

    deinit {
        streamHandle.terminate()
    }

    public func start() {
        stop()
        isStreamingActive = true
        streamRestartBackoffSeconds = 2.0
        startMediaRemoteStreamHelper()
    }

    public func stop() {
        isStreamingActive = false
        streamRestartTask?.cancel()
        streamRestartTask = nil
        cancelArtworkFallback()
        streamHandle.terminate()
    }

    private func cancelArtworkFallback() {
        artworkFallbackTask?.cancel()
        artworkFallbackTask = nil
        artworkFallbackTimeoutTask?.cancel()
        artworkFallbackTimeoutTask = nil
        artworkFallbackIdentity = nil
        pendingTrackAwaitingArtwork = nil
    }

    public func setSimulatedTrack(_ track: NowPlayingTrack?, direction: TrackChangeDirection? = nil) {
        let prev = currentTrack
        isSimulatedTrackActive = (track != nil)

        if let track {
            if direction != nil || (prev != nil && track.trackIdentity != prev?.trackIdentity) {
                let dir = direction ?? (lastNavCommand == .previousTrack && Date().timeIntervalSince(lastNavCommandTimestamp) < 3.0 ? .backward : .forward)
                latestTrackChange = TrackChangeEvent(
                    title: track.title,
                    artist: track.artist,
                    direction: dir
                )
            }
        } else {
            latestTrackChange = nil
        }

        currentTrack = track
    }

    public func sendCommand(_ command: MediaPlaybackCommand) {
        lastUserCommandTimestamp = Date()
        if command == .nextTrack || command == .previousTrack {
            lastNavCommand = command
            lastNavCommandTimestamp = Date()
            latestNavigationPulse = TrackNavigationPulse(
                direction: command == .previousTrack ? .backward : .forward
            )
        }

        if isSimulatedTrackActive, var track = currentTrack {
            let now = Date()
            let currentElapsed = track.liveElapsedTime(at: now)
            switch command {
            case .play:
                track.elapsedTime = currentElapsed
                track.elapsedReferenceDate = now
                track.isPlaying = true
                track.playbackRate = 1.0
            case .pause:
                track.elapsedTime = currentElapsed
                track.elapsedReferenceDate = now
                track.isPlaying = false
                track.playbackRate = 0.0
            case .togglePlayPause:
                track.elapsedTime = currentElapsed
                track.elapsedReferenceDate = now
                track.isPlaying.toggle()
                track.playbackRate = track.isPlaying ? 1.0 : 0.0
            case .nextTrack:
                track.elapsedTime = 0
                track.elapsedReferenceDate = now
            case .previousTrack:
                track.elapsedTime = 0
                track.elapsedReferenceDate = now
            case .toggleShuffle:
                track.isShuffled.toggle()
            case .stop:
                track.elapsedTime = currentElapsed
                track.elapsedReferenceDate = now
                track.isPlaying = false
                track.playbackRate = 0.0
            }
            currentTrack = track
            return
        }

        // Optimistically update UI state immediately so the Play/Pause icon flips on click without lag
        if var track = currentTrack {
            let now = Date()
            let currentElapsed = track.liveElapsedTime(at: now)
            switch command {
            case .togglePlayPause:
                track.elapsedTime = currentElapsed
                track.elapsedReferenceDate = now
                track.isPlaying.toggle()
                track.playbackRate = track.isPlaying ? 1.0 : 0.0
            case .play:
                track.elapsedTime = currentElapsed
                track.elapsedReferenceDate = now
                track.isPlaying = true
                track.playbackRate = 1.0
            case .pause:
                track.elapsedTime = currentElapsed
                track.elapsedReferenceDate = now
                track.isPlaying = false
                track.playbackRate = 0.0
            case .toggleShuffle:
                track.isShuffled.toggle()
            default:
                break
            }
            currentTrack = track
        }

        let appName = currentTrack?.appName ?? ""
        Task.detached { [weak self] in
            let mrHandled = Self.sendMediaRemoteCommandViaPerlBridge(command)
            if !mrHandled {
                Self.sendFallbackCommand(command, targetApp: appName)
                try? await Task.sleep(nanoseconds: 350_000_000)
                await self?.refreshNowPlaying()
            }
        }
    }

    public func seek(to seconds: TimeInterval) {
        lastUserCommandTimestamp = Date()
        if var track = currentTrack {
            track.elapsedTime = max(0, min(seconds, track.duration))
            track.elapsedReferenceDate = Date()
            currentTrack = track
        }

        guard !isSimulatedTrackActive else { return }
        let appName = currentTrack?.appName ?? ""
        Task.detached { [weak self] in
            if !Self.seekViaMediaRemotePerlBridge(seconds) {
                Self.seekViaAppleScript(seconds, targetApp: appName)
                try? await Task.sleep(nanoseconds: 350_000_000)
                await self?.refreshNowPlaying()
            }
        }
    }

    private func startMediaRemoteStreamHelper() {
        guard isStreamingActive, let dylibPath = Self.helperDylibPath() else {
            return
        }

        let perlScript = """
        use DynaLoader;
        my $lib = DynaLoader::dl_load_file($ARGV[0], 0x01) or exit(1);
        my $sym = DynaLoader::dl_find_symbol($lib, "island_mr_stream_now_playing_json") or exit(1);
        DynaLoader::dl_install_xsub("main::stream_mr", $sym);
        stream_mr();
        """

        let proc = Process()
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = ["-e", perlScript, dylibPath]
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        var lineBuffer = Data()
        let parseQueue = streamParseQueue

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            parseQueue.async { [weak self] in
                lineBuffer.append(chunk)
                while let newlineRange = lineBuffer.firstRange(of: Data([0x0A])) {
                    let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<newlineRange.lowerBound)
                    lineBuffer.removeSubrange(lineBuffer.startIndex...newlineRange.lowerBound)
                    guard !lineData.isEmpty else { continue }
                    let parsed = Self.parseMediaRemoteJSONData(
                        lineData,
                        previousTitle: nil,
                        previousArtwork: nil,
                        previousColor: Color(red: 0.85, green: 0.35, blue: 0.48)
                    )
                    Task { @MainActor [weak self] in
                        self?.applyStreamUpdate(track: parsed.track, artworkUnchanged: parsed.artworkUnchanged)
                    }
                }
            }
        }

        proc.terminationHandler = { [weak self] _ in
            outPipe.fileHandleForReading.readabilityHandler = nil
            try? outPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
            Task { @MainActor [weak self] in
                self?.handleStreamProcessTerminated()
            }
        }

        do {
            try proc.run()
            streamHandle.set(process: proc, stdinPipe: inPipe, stdoutPipe: outPipe)
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            try? outPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
            handleStreamProcessTerminated()
        }
    }

    private func handleStreamProcessTerminated() {
        guard isStreamingActive else { return }
        let delay = streamRestartBackoffSeconds
        streamRestartBackoffSeconds = min(30.0, streamRestartBackoffSeconds * 2.0)
        streamRestartTask?.cancel()
        streamRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isStreamingActive else { return }
            self.startMediaRemoteStreamHelper()
        }
    }

    private func applyStreamUpdate(track incoming: NowPlayingTrack?, artworkUnchanged: Bool) {
        streamRestartBackoffSeconds = 2.0
        guard !isSimulatedTrackActive else { return }

        guard var fetched = incoming else {
            cancelArtworkFallback()
            if currentTrack != nil {
                currentTrack = nil
            }
            cachedTrackIdentifier = ""
            cachedArtworkImage = nil
            return
        }

        if (artworkUnchanged || fetched.artworkImage == nil),
           fetched.title == cachedTrackIdentifier,
           let cachedArtwork = cachedArtworkImage {
            fetched.artworkImage = cachedArtwork
            fetched.dominantColor = cachedDominantColor
        } else if fetched.artworkImage != nil {
            cachedTrackIdentifier = fetched.title
            cachedArtworkImage = fetched.artworkImage
            cachedDominantColor = fetched.dominantColor
        }

        if fetched.artworkImage != nil {
            cancelArtworkFallback()
            applyFetchedTrack(fetched)
            return
        }

        // Brand-new track arrived without artwork: resolve via running player (e.g. Spotify)
        // before publishing `currentTrack` so the expanded card transitions directly with cover art.
        let isNewTrack = (fetched.trackIdentity != currentTrack?.trackIdentity)
        if isNewTrack {
            if artworkFallbackIdentity == fetched.trackIdentity, artworkFallbackTask != nil {
                pendingTrackAwaitingArtwork = fetched
                return
            }
            resolveMissingArtworkBeforePublishing(fetched)
            return
        }

        applyFetchedTrack(fetched)
    }

    private func resolveMissingArtworkBeforePublishing(_ track: NowPlayingTrack) {
        cancelArtworkFallback()
        let targetIdentity = track.trackIdentity
        artworkFallbackIdentity = targetIdentity
        pendingTrackAwaitingArtwork = track

        // Ensure UI still updates within 250ms so the track slide animation fires in sync with the pulse.
        artworkFallbackTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled,
                  let self,
                  !self.isSimulatedTrackActive,
                  self.artworkFallbackIdentity == targetIdentity,
                  let pending = self.pendingTrackAwaitingArtwork else {
                return
            }
            self.pendingTrackAwaitingArtwork = nil
            self.applyFetchedTrack(pending)
        }

        let fallbackColor = track.dominantColor
        artworkFallbackTask = Task { @MainActor [weak self] in
            let playerTrack = await Task.detached(priority: .utility) {
                Self.queryViaRunningPlayers(
                    previousTitle: nil,
                    previousArtwork: nil,
                    previousColor: fallbackColor
                )
            }.value

            guard !Task.isCancelled,
                  let self,
                  !self.isSimulatedTrackActive,
                  self.artworkFallbackIdentity == targetIdentity else {
                return
            }

            self.artworkFallbackTimeoutTask?.cancel()
            self.artworkFallbackTimeoutTask = nil

            var resolved = self.pendingTrackAwaitingArtwork ?? self.currentTrack ?? track
            self.pendingTrackAwaitingArtwork = nil
            self.artworkFallbackTask = nil
            self.artworkFallbackIdentity = nil

            guard resolved.trackIdentity == targetIdentity else { return }

            if resolved.artworkImage == nil,
               let playerTrack,
               playerTrack.title.caseInsensitiveCompare(resolved.title) == .orderedSame,
               let playerArtwork = playerTrack.artworkImage {
                resolved.artworkImage = playerArtwork
                resolved.dominantColor = playerTrack.dominantColor
                self.cachedTrackIdentifier = resolved.title
                self.cachedArtworkImage = playerArtwork
                self.cachedDominantColor = playerTrack.dominantColor
            }

            self.applyFetchedTrack(resolved)
        }
    }

    private func applyFetchedTrack(_ incoming: NowPlayingTrack) {
        var fetched = incoming
        // If the user just clicked Play/Pause within the last 0.8s, keep their optimistic play/pause state
        // while mediaremoted catches up.
        if Date().timeIntervalSince(lastUserCommandTimestamp) < 0.8,
           let existing = currentTrack,
           existing.title == fetched.title {
            fetched.isPlaying = existing.isPlaying
            fetched.playbackRate = existing.isPlaying ? max(0.01, fetched.playbackRate) : 0.0
        }

        let isNewTrack = (currentTrack != nil && fetched.trackIdentity != currentTrack?.trackIdentity)

        if fetched.title != cachedTrackIdentifier || cachedArtworkImage == nil {
            cachedTrackIdentifier = fetched.title
            cachedArtworkImage = fetched.artworkImage
            cachedDominantColor = fetched.dominantColor
        }
        if isNewTrack {
            let direction: TrackChangeDirection
            if lastNavCommand == .previousTrack && Date().timeIntervalSince(lastNavCommandTimestamp) < 3.0 {
                direction = .backward
            } else {
                direction = .forward
            }
            self.latestTrackChange = TrackChangeEvent(
                title: fetched.title,
                artist: fetched.artist,
                direction: direction
            )
        }

        self.currentTrack = fetched
    }

    private var isRefreshingNowPlaying: Bool = false

    public func refreshNowPlaying() async {
        guard !isSimulatedTrackActive, !isRefreshingNowPlaying else { return }
        isRefreshingNowPlaying = true
        defer { isRefreshingNowPlaying = false }

        let prevTitle = currentTrack?.title
        let prevArtwork = cachedArtworkImage
        let prevColor = cachedDominantColor

        let fetched = await Task.detached(priority: .utility) { () -> NowPlayingTrack? in
            if var mrTrack = Self.queryViaMediaRemoteBridge(
                previousTitle: prevTitle,
                previousArtwork: prevArtwork,
                previousColor: prevColor
            ) {
                if mrTrack.title != prevTitle && mrTrack.artworkImage == nil {
                    for _ in 0..<3 {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        if let retried = Self.queryViaMediaRemoteBridge(
                            previousTitle: nil,
                            previousArtwork: nil,
                            previousColor: mrTrack.dominantColor
                        ) {
                            mrTrack = retried
                            if mrTrack.artworkImage != nil {
                                break
                            }
                        }
                    }
                    if mrTrack.artworkImage == nil,
                       let playerTrack = Self.queryViaRunningPlayers(
                           previousTitle: nil,
                           previousArtwork: nil,
                           previousColor: mrTrack.dominantColor
                       ),
                       playerTrack.title.caseInsensitiveCompare(mrTrack.title) == .orderedSame,
                       let playerArtwork = playerTrack.artworkImage {
                        mrTrack.artworkImage = playerArtwork
                        mrTrack.dominantColor = playerTrack.dominantColor
                    }
                }
                return mrTrack
            }
            return Self.queryViaRunningPlayers(
                previousTitle: prevTitle,
                previousArtwork: prevArtwork,
                previousColor: prevColor
            )
        }.value

        if let fetched {
            applyFetchedTrack(fetched)
        } else if currentTrack != nil && !isSimulatedTrackActive {
            self.currentTrack = nil
        }
    }

    // MARK: - MediaRemote Bridge Helper Invocation

    private nonisolated static func helperDylibPath() -> String? {
        if let bundled = Bundle.main.path(forResource: "libIslandMediaRemoteBridge", ofType: "dylib") {
            return URL(fileURLWithPath: bundled).standardizedFileURL.path
        }
        let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let adjacentResources = execURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/libIslandMediaRemoteBridge.dylib")
            .path
        if FileManager.default.fileExists(atPath: adjacentResources) {
            return adjacentResources
        }
        let localBuildPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/libIslandMediaRemoteBridge.dylib")
            .standardizedFileURL.path
        if FileManager.default.fileExists(atPath: localBuildPath) {
            return localBuildPath
        }
        return nil
    }

    private nonisolated static func parseMediaRemoteJSONData(
        _ data: Data,
        previousTitle: String?,
        previousArtwork: NSImage?,
        previousColor: Color
    ) -> (track: NowPlayingTrack?, artworkUnchanged: Bool) {
        guard !data.isEmpty,
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let title = dict["title"] as? String,
              !title.isEmpty else {
            return (nil, false)
        }

        let artist = (dict["artist"] as? String) ?? "Unknown Artist"
        let album = (dict["album"] as? String) ?? ""
        let duration = (dict["duration"] as? Double) ?? 200.0
        let elapsed = (dict["elapsedTime"] as? Double) ?? 0.0
        let isPlaying = (dict["isPlaying"] as? Bool) ?? false
        let playbackRate = (dict["playbackRate"] as? Double) ?? (isPlaying ? 1.0 : 0.0)
        let refDate: Date
        if let ts = dict["timestamp"] as? Double, ts > 0 {
            refDate = Date(timeIntervalSince1970: ts)
        } else {
            refDate = Date()
        }
        let artworkUnchanged = (dict["artworkUnchanged"] as? Bool) ?? false

        var artwork: NSImage? = (title == previousTitle) ? previousArtwork : nil
        var dominantColor: Color = (title == previousTitle && previousArtwork != nil)
            ? previousColor
            : Color(red: 0.85, green: 0.35, blue: 0.48)

        if artwork == nil,
           !artworkUnchanged,
           let base64 = dict["artworkBase64"] as? String,
           let imgData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
           let nsImg = NSImage(data: imgData) {
            artwork = nsImg
            dominantColor = ArtworkColorExtractor.dominantAccentColor(from: nsImg)
        }

        let track = NowPlayingTrack(
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            elapsedTime: elapsed,
            elapsedReferenceDate: refDate,
            playbackRate: playbackRate,
            isPlaying: isPlaying,
            appName: "Now Playing",
            artworkImage: artwork,
            dominantColor: dominantColor
        )
        return (track, artworkUnchanged)
    }

    private nonisolated static func queryViaMediaRemoteBridge(
        previousTitle: String?,
        previousArtwork: NSImage?,
        previousColor: Color
    ) -> NowPlayingTrack? {
        guard let dylibPath = helperDylibPath() else { return nil }

        let perlScript = """
        use DynaLoader;
        my $lib = DynaLoader::dl_load_file($ARGV[0], 0x01) or exit(1);
        my $sym = DynaLoader::dl_find_symbol($lib, "island_mr_query_now_playing_json") or exit(1);
        DynaLoader::dl_install_xsub("main::query_mr", $sym);
        query_mr();
        """

        let proc = Process()
        let outPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = ["-e", perlScript, dylibPath]
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            // IMPORTANT: Read stdout to EOF *before* waitUntilExit() so large base64 album art
            // (>64KB pipe buffer) never deadlocks the subprocess!
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return parseMediaRemoteJSONData(
                data,
                previousTitle: previousTitle,
                previousArtwork: previousArtwork,
                previousColor: previousColor
            ).track
        } catch {
            return nil
        }
    }

    private nonisolated static func sendMediaRemoteCommandViaPerlBridge(_ command: MediaPlaybackCommand) -> Bool {
        guard let dylibPath = helperDylibPath() else { return false }
        let perlScript = """
        use DynaLoader;
        my $lib = DynaLoader::dl_load_file($ARGV[0], 0x01) or exit(1);
        my $sym = DynaLoader::dl_find_symbol($lib, "island_mr_send_command_" . $ARGV[1]) or exit(1);
        DynaLoader::dl_install_xsub("main::cmd_mr", $sym);
        cmd_mr();
        """
        let cmdName: String
        switch command {
        case .play: cmdName = "play"
        case .pause: cmdName = "pause"
        case .togglePlayPause: cmdName = "toggle"
        case .nextTrack: cmdName = "next"
        case .previousTrack: cmdName = "prev"
        default: return false
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = ["-e", perlScript, dylibPath, cmdName]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private nonisolated static func seekViaMediaRemotePerlBridge(_ seconds: TimeInterval) -> Bool {
        guard let dylibPath = helperDylibPath(),
              let handle = dlopen(dylibPath, RTLD_LAZY) else { return false }
        defer { dlclose(handle) }
        typealias SeekFn = @convention(c) (Double) -> Int32
        guard let sym = dlsym(handle, "island_mr_seek_to") else { return false }
        let fn = unsafeBitCast(sym, to: SeekFn.self)
        return fn(seconds) != 0
    }

    // MARK: - Spotify & Apple Music Native Bridge (with Spotify Album Cover Fetching)

    private nonisolated static func queryViaRunningPlayers(
        previousTitle: String?,
        previousArtwork: NSImage?,
        previousColor: Color
    ) -> NowPlayingTrack? {
        let runningBundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })

        if runningBundleIDs.contains("com.spotify.client") {
            if let track = querySpotify(previousTitle: previousTitle, previousArtwork: previousArtwork, previousColor: previousColor) {
                return track
            }
        }

        if runningBundleIDs.contains("com.apple.Music") {
            if let track = queryAppleMusic(previousTitle: previousTitle, previousArtwork: previousArtwork, previousColor: previousColor) {
                return track
            }
        }

        return nil
    }

    private nonisolated static func querySpotify(
        previousTitle: String?,
        previousArtwork: NSImage?,
        previousColor: Color
    ) -> NowPlayingTrack? {
        let script = """
        tell application "Spotify"
            if player state is stopped then return ""
            set tName to name of current track
            set tArtist to artist of current track
            set tAlbum to album of current track
            set tDur to (duration of current track) / 1000.0
            set tPos to player position
            set tState to (player state is playing)
            set tArtUrl to artwork url of current track
            set tShuf to shuffling
            return tName & "|||" & tArtist & "|||" & tAlbum & "|||" & tDur & "|||" & tPos & "|||" & tState & "|||" & tArtUrl & "|||" & tShuf
        end tell
        """
        guard let output = runOsascript(script), !output.isEmpty else { return nil }
        let parts = output.components(separatedBy: "|||")
        guard parts.count >= 8 else { return nil }

        let title = parts[0]
        let artist = parts[1]
        let album = parts[2]
        let duration = Double(parts[3]) ?? 200.0
        let elapsed = Double(parts[4]) ?? 0.0
        let isPlaying = (parts[5] == "true")
        let artworkURLString = parts[6]
        let isShuffled = (parts[7] == "true")

        var artwork: NSImage? = (title == previousTitle) ? previousArtwork : nil
        var dominantColor: Color = (title == previousTitle && previousArtwork != nil)
            ? previousColor
            : Color(red: 0.85, green: 0.35, blue: 0.48)

        if artwork == nil, let url = URL(string: artworkURLString), let data = try? Data(contentsOf: url), let img = NSImage(data: data) {
            artwork = img
            dominantColor = ArtworkColorExtractor.dominantAccentColor(from: img)
        }

        return NowPlayingTrack(
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            elapsedTime: elapsed,
            isPlaying: isPlaying,
            isShuffled: isShuffled,
            appName: "Spotify",
            artworkImage: artwork,
            dominantColor: dominantColor
        )
    }

    private nonisolated static func queryAppleMusic(
        previousTitle: String?,
        previousArtwork: NSImage?,
        previousColor: Color
    ) -> NowPlayingTrack? {
        let script = """
        tell application "Music"
            if player state is stopped then return ""
            set tName to name of current track
            set tArtist to artist of current track
            set tAlbum to album of current track
            set tDur to duration of current track
            set tPos to player position
            set tState to (player state is playing)
            return tName & "|||" & tArtist & "|||" & tAlbum & "|||" & tDur & "|||" & tPos & "|||" & tState
        end tell
        """
        guard let output = runOsascript(script), !output.isEmpty else { return nil }
        let parts = output.components(separatedBy: "|||")
        guard parts.count >= 6 else { return nil }

        let title = parts[0]
        let artist = parts[1]
        let album = parts[2]
        let duration = Double(parts[3]) ?? 200.0
        let elapsed = Double(parts[4]) ?? 0.0
        let isPlaying = (parts[5] == "true")

        return NowPlayingTrack(
            title: title,
            artist: artist,
            album: album,
            duration: duration,
            elapsedTime: elapsed,
            isPlaying: isPlaying,
            appName: "Music",
            artworkImage: previousArtwork,
            dominantColor: previousColor
        )
    }

    private nonisolated static func sendFallbackCommand(_ command: MediaPlaybackCommand, targetApp: String) {
        let runningBundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })
        let app: String
        if targetApp == "Music" || (!runningBundleIDs.contains("com.spotify.client") && runningBundleIDs.contains("com.apple.Music")) {
            app = "Music"
        } else {
            app = "Spotify"
        }

        let action: String
        switch command {
        case .play:
            action = "play"
        case .pause:
            action = "pause"
        case .togglePlayPause:
            action = "playpause"
        case .nextTrack:
            action = "next track"
        case .previousTrack:
            action = "previous track"
        case .toggleShuffle:
            action = "set shuffling to not shuffling"
        case .stop:
            action = "pause"
        }
        _ = runOsascript("tell application \"\(app)\" to \(action)")
    }

    private nonisolated static func seekViaAppleScript(_ seconds: TimeInterval, targetApp: String) {
        let app = targetApp == "Music" ? "Music" : "Spotify"
        _ = runOsascript("tell application \"\(app)\" to set player position to \(seconds)")
    }

    private nonisolated static func runOsascript(_ source: String) -> String? {
        let proc = Process()
        let outPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source]
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }
}
