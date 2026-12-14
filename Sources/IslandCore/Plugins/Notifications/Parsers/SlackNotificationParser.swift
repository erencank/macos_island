import Foundation

public struct SlackNotificationParser: AppNotificationParser {
    public static let appName = "Slack"
    public var appName: String { Self.appName }
    public let bundleIdentifiers: Set<String> = ["com.tinyspeck.slackmacgap"]

    public init() {}

    public func parse(_ record: DatabaseNotificationRecord) -> IslandNotification? {
        let workspace = BannerTextCleaner.trim(record.title ?? "")
        let target = BannerTextCleaner.trim(record.subtitle ?? "")
        let rawBody = BannerTextCleaner.trim(record.body ?? "")

        var sender = ""
        var body = rawBody

        if let colonIndex = rawBody.firstIndex(of: ":") {
            let candidateSender = String(rawBody[..<colonIndex]).trimmingCharacters(in: .whitespaces)
            let candidateBody = String(rawBody[rawBody.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            if !candidateSender.isEmpty, candidateSender.count <= 40, !candidateSender.contains("\n") {
                sender = candidateSender
                body = candidateBody
            }
        }

        var channel: String?
        if sender.isEmpty {
            sender = !target.isEmpty ? target : workspace
            channel = nil
        } else if target.isEmpty || target.caseInsensitiveCompare(sender) == .orderedSame {
            channel = nil
        } else {
            channel = target.hasPrefix("#") ? target : (target.contains(",") ? target : "#\(target)")
        }

        guard !sender.isEmpty else { return nil }

        let threadKey: String?
        if let nativeThread = record.threadIdentifier.map(BannerTextCleaner.trim), !nativeThread.isEmpty {
            threadKey = "slack|\(nativeThread)"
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
            threadKey: threadKey,
            deepLinkURL: Self.deepLinkURL(from: record.identifier)
        )
    }

    static func deepLinkURL(from identifier: String?) -> URL? {
        guard let identifier else { return nil }
        let parts = identifier.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[1] == "msg", !parts[0].isEmpty, !parts[2].isEmpty else {
            return nil
        }

        var queryItems = [
            URLQueryItem(name: "team", value: parts[0]),
            URLQueryItem(name: "id", value: parts[2])
        ]
        if parts.count >= 4, !parts[3].isEmpty {
            queryItems.append(URLQueryItem(name: "message", value: parts[3]))
        }
        if parts.count >= 5, !parts[4].isEmpty {
            queryItems.append(URLQueryItem(name: "thread_ts", value: parts[4]))
        }

        var components = URLComponents()
        components.scheme = "slack"
        components.host = "channel"
        components.queryItems = queryItems
        return components.url
    }
}
