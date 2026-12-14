import AppKit
import Combine
import Darwin
import Foundation

@MainActor
public final class FullDiskAccessManager: ObservableObject {
    public static let shared = FullDiskAccessManager()

    @Published public private(set) var isGranted: Bool = false

    private var pollTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private let databaseURL: URL

    public init(databaseURL: URL = FullDiskAccessManager.notificationDatabaseURL()) {
        self.databaseURL = databaseURL
        refreshStatus()
        updatePollingTimer()

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshStatus()
            }
            .store(in: &cancellables)
    }

    public nonisolated static func notificationDatabaseURL() -> URL {
        let groupContainerURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.usernoted/db2/db")

        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15 {
            return groupContainerURL
        }

        if let darwinUserDir = darwinUserDirectoryURL() {
            let legacyURL = darwinUserDir.appendingPathComponent("com.apple.notificationcenter/db2/db")
            if FileManager.default.fileExists(atPath: legacyURL.path) {
                return legacyURL
            }
        }
        return groupContainerURL
    }

    private nonisolated static func darwinUserDirectoryURL() -> URL? {
        let length = confstr(_CS_DARWIN_USER_DIR, nil, 0)
        guard length > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: length)
        guard confstr(_CS_DARWIN_USER_DIR, &buffer, length) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
    }

    public nonisolated static func hasAccess(to url: URL = notificationDatabaseURL()) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY)
        if fd >= 0 {
            Darwin.close(fd)
            return true
        }
        return false
    }

    public func refreshStatus() {
        let granted = Self.hasAccess(to: databaseURL)
        if granted != isGranted {
            isGranted = granted
            IslandLogger.permissions.info("Full Disk Access status changed: \(granted, privacy: .public)")
        }
        updatePollingTimer()
    }

    public func openFullDiskAccessSettings() {
        if let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(settingsURL)
        }
    }

    private func updatePollingTimer() {
        if isGranted {
            pollTimer?.invalidate()
            pollTimer = nil
        } else if pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshStatus()
                }
            }
        }
    }
}
