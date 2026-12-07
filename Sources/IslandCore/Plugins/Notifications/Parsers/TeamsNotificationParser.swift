import Foundation

public struct TeamsNotificationParser: AppNotificationParser {
    public static let appName = "Microsoft Teams"
    public var appName: String { Self.appName }
    public let bundleIdentifiers: Set<String> = ["com.microsoft.teams2", "com.microsoft.teams"]

    public init() {}

    public func parse(_ record: DatabaseNotificationRecord) -> IslandNotification? {
        let title = BannerTextCleaner.trim(record.title ?? "")
        let subtitle = BannerTextCleaner.trim(record.subtitle ?? "")
        let body = BannerTextCleaner.trim(record.body ?? "")

        let hasJoinWithoutReply = !record.canReply
            && record.categoryActions.contains { $0.title.caseInsensitiveCompare("Join") == .orderedSame }
        if hasJoinWithoutReply && body.isEmpty {
            return nil
        }

        let sender = !title.isEmpty ? title : subtitle
        guard !sender.isEmpty else { return nil }

        let channel = (!subtitle.isEmpty && subtitle.caseInsensitiveCompare(sender) != .orderedSame) ? subtitle : nil
        let threadKey: String?
        if let nativeThread = record.threadIdentifier.map(BannerTextCleaner.trim), !nativeThread.isEmpty {
            threadKey = "teams|\(nativeThread)"
        } else {
            threadKey = IslandNotification.messageThreadKey(appName: appName, sender: sender, channel: channel)
        }

        return IslandNotification(
            appName: appName,
            bundleID: record.bundleID,
            kind: .message,
            sender: sender,
            channel: channel,
            body: body,
            canReply: record.canReply,
            threadKey: threadKey
        )
    }
}
