import Foundation

public struct WhatsAppNotificationParser: AppNotificationParser {
    public static let appName = "WhatsApp"
    public var appName: String { Self.appName }
    public let bundleIdentifiers: Set<String> = ["net.whatsapp.whatsapp"]

    private static let callActionIDs: Set<String> = [
        "accept-call", "end-and-accept-call", "decline-call", "decline-pending-call"
    ]

    public init() {}

    public func parse(_ record: DatabaseNotificationRecord) -> IslandNotification? {
        if record.categoryIdentifier == "launch-app" || record.identifier == "mac-app-updated" {
            return nil
        }

        let title = BannerTextCleaner.trim(record.title ?? "")
        let subtitle = BannerTextCleaner.trim(record.subtitle ?? "")
        let body = BannerTextCleaner.trim(record.body ?? "")
        let categoryLower = (record.categoryIdentifier ?? "").lowercased()

        let isCall = (categoryLower.contains("incoming") && categoryLower.contains("call"))
            || record.categoryActions.contains(where: { Self.callActionIDs.contains($0.id.lowercased()) })

        if isCall {
            let caller = !title.isEmpty ? title : "WhatsApp"
            return IslandNotification(
                appName: appName,
                bundleID: record.bundleID,
                kind: .incomingCall,
                sender: caller,
                channel: nil,
                body: "Incoming call",
                canReply: false
            )
        }

        guard !subtitle.isEmpty || !body.isEmpty else { return nil }
        let sender = !title.isEmpty ? title : subtitle
        guard !sender.isEmpty else { return nil }

        let channel = (!subtitle.isEmpty && subtitle.caseInsensitiveCompare(sender) != .orderedSame) ? subtitle : nil
        let threadKey: String?
        if let nativeThread = record.threadIdentifier.map(BannerTextCleaner.trim), !nativeThread.isEmpty {
            threadKey = "whatsapp|\(nativeThread)"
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
