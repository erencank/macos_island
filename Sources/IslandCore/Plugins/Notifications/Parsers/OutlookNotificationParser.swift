import Foundation

public struct OutlookNotificationParser: AppNotificationParser {
    public static let appName = "Microsoft Outlook"
    public var appName: String { Self.appName }
    public let bundleIdentifiers: Set<String> = ["com.microsoft.outlook"]

    public init() {}

    public func parse(_ record: DatabaseNotificationRecord) -> IslandNotification? {
        let categoryLower = (record.categoryIdentifier ?? "").lowercased()
        let isReminderOrMeeting = categoryLower.contains("reminder")
            || categoryLower.contains("meeting")
            || record.categoryActions.contains { $0.title.lowercased().contains("snooze") }
        if isReminderOrMeeting {
            return nil
        }

        let subject = BannerTextCleaner.trim(record.title ?? "")
        let subtitle = BannerTextCleaner.trim(record.subtitle ?? "")
        let preview = BannerTextCleaner.trim(record.body ?? "")

        let sender = !subtitle.isEmpty ? subtitle : subject
        guard !sender.isEmpty else { return nil }

        return IslandNotification(
            appName: appName,
            bundleID: record.bundleID,
            kind: .email,
            sender: sender,
            title: subject.isEmpty ? nil : subject,
            channel: nil,
            body: preview,
            canReply: false
        )
    }
}
