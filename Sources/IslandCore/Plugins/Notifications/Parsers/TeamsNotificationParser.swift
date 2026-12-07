import Foundation

public struct TeamsNotificationParser: AppNotificationParser {
    public static let appName = "Microsoft Teams"
    public var appName: String { Self.appName }
    private static let appAliases = ["microsoft teams", "teams"]

    public init() {}

    public func parse(_ banner: RawBanner) -> IslandNotification? {
        guard let alias = Self.appAliases.first(where: { BannerTextCleaner.mentionsApp(banner, appName: $0) }) else {
            return nil
        }
        let content = BannerTextCleaner.contentTexts(of: banner, appName: alias)
            .filter { $0.caseInsensitiveCompare(appName) != .orderedSame }
        guard let sender = content.first else { return nil }

        let channel: String? = if content.count >= 3 {
            content[1].caseInsensitiveCompare(sender) == .orderedSame ? nil : content[1]
        } else {
            nil
        }
        let body = content.count > 1 ? content[content.count - 1] : ""

        return IslandNotification(
            appName: appName,
            kind: .message,
            sender: sender,
            channel: channel,
            body: body,
            canReply: banner.canReply,
            threadKey: IslandNotification.messageThreadKey(appName: appName, sender: sender, channel: channel)
        )
    }
}
