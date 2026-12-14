import Foundation

/// Action metadata decoded from macOS Notification Center's `categories` table.
public struct NotificationCategoryAction: Equatable, Sendable {
    public let id: String
    public let title: String
    public let isTextInput: Bool

    public init(id: String, title: String, isTextInput: Bool) {
        self.id = id
        self.title = title
        self.isTextInput = isTextInput
    }
}

/// Structured notification record read from macOS Notification Center's SQLite database (`db2/db`).
public struct DatabaseNotificationRecord: Equatable, Sendable {
    public let recID: Int64
    public let uuid: String
    public let bundleID: String
    public let deliveredDate: Date
    public let identifier: String?
    public let threadIdentifier: String?
    public let categoryIdentifier: String?
    public let contentType: String?
    public let senderHandle: String?
    public let title: String?
    public let subtitle: String?
    public let body: String?
    public let canReply: Bool
    public let categoryActions: [NotificationCategoryAction]

    public init(
        recID: Int64,
        uuid: String? = nil,
        bundleID: String,
        deliveredDate: Date = Date(),
        identifier: String? = nil,
        threadIdentifier: String? = nil,
        categoryIdentifier: String? = nil,
        contentType: String? = nil,
        senderHandle: String? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        body: String? = nil,
        canReply: Bool = false,
        categoryActions: [NotificationCategoryAction] = []
    ) {
        self.recID = recID
        self.uuid = uuid ?? "\(recID)"
        self.bundleID = bundleID
        self.deliveredDate = deliveredDate
        self.identifier = identifier
        self.threadIdentifier = threadIdentifier
        self.categoryIdentifier = categoryIdentifier
        self.contentType = contentType
        self.senderHandle = senderHandle
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.canReply = canReply
        self.categoryActions = categoryActions
    }

    /// Non-empty trimmed text segments used to locate the matching live Notification Center banner via Accessibility.
    public var matchingTexts: [String] {
        [title, subtitle, body]
            .compactMap { $0.map(BannerTextCleaner.trim) }
            .filter { !$0.isEmpty }
    }
}

/// On-demand Accessibility actions bound to a notification's live system banner.
public struct BannerActions {
    public let isBannerAlive: () -> Bool
    public let pressBanner: () -> Bool
    public let hideBanner: () -> Void
    public let beginReply: () -> Bool
    public let cancelReply: () -> Void
    public let sendReply: (String) -> Bool
    public let acceptCall: () -> Bool
    public let declineCall: () -> Bool

    public init(
        isBannerAlive: @escaping () -> Bool = { false },
        pressBanner: @escaping () -> Bool = { false },
        hideBanner: @escaping () -> Void = {},
        beginReply: @escaping () -> Bool = { false },
        cancelReply: @escaping () -> Void = {},
        sendReply: @escaping (String) -> Bool = { _ in false },
        acceptCall: @escaping () -> Bool = { false },
        declineCall: @escaping () -> Bool = { false }
    ) {
        self.isBannerAlive = isBannerAlive
        self.pressBanner = pressBanner
        self.hideBanner = hideBanner
        self.beginReply = beginReply
        self.cancelReply = cancelReply
        self.sendReply = sendReply
        self.acceptCall = acceptCall
        self.declineCall = declineCall
    }
}

public enum IslandNotificationKind: Equatable, Sendable {
    case message
    case email
    case incomingCall
}

/// Parsed, display-ready notification.
public struct IslandNotification: Equatable, Sendable {
    public let appName: String
    public let bundleID: String?
    public let kind: IslandNotificationKind
    public let sender: String
    public let title: String?
    public let channel: String?
    public let body: String
    public let canReply: Bool
    public let threadKey: String?
    public let deepLinkURL: URL?

    public init(
        appName: String,
        bundleID: String? = nil,
        kind: IslandNotificationKind,
        sender: String,
        title: String? = nil,
        channel: String? = nil,
        body: String,
        canReply: Bool = false,
        threadKey: String? = nil,
        deepLinkURL: URL? = nil
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.kind = kind
        self.sender = sender
        self.title = title
        self.channel = channel
        self.body = body
        self.canReply = canReply
        self.threadKey = threadKey
        self.deepLinkURL = deepLinkURL
    }

    public static func messageThreadKey(appName: String, sender: String, channel: String?) -> String? {
        if let channel = channel?.trimmingCharacters(in: .whitespacesAndNewlines), !channel.isEmpty {
            return "\(appName.lowercased())|channel|\(channel.lowercased())"
        }
        let cleanSender = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSender.isEmpty else { return nil }
        return "\(appName.lowercased())|dm|\(cleanSender.lowercased())"
    }

    public var headline: String {
        guard let channel, !channel.isEmpty else { return sender }
        return sender.isEmpty ? channel : "\(sender) · \(channel)"
    }

    public var subtext: String? {
        if kind == .email {
            if let title, !title.isEmpty { return title }
            let firstLine = body.split(separator: "\n", maxSplits: 1).first.map(String.init)
            return firstLine?.isEmpty == false ? firstLine : nil
        }
        if kind == .incomingCall { return nil }
        let firstLine = body.split(separator: "\n", maxSplits: 1).first.map(String.init)
        return firstLine?.isEmpty == false ? firstLine : nil
    }
}

/// Single message within a grouped chat notification thread.
public struct NotificationThreadMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let sender: String
    public let body: String
    public let receivedAt: Date

    public init(id: String = UUID().uuidString, sender: String, body: String, receivedAt: Date = Date()) {
        self.id = id
        self.sender = sender
        self.body = body
        self.receivedAt = receivedAt
    }

    public init(notification: IslandNotification, receivedAt: Date = Date()) {
        self.init(sender: notification.sender, body: notification.body, receivedAt: receivedAt)
    }
}

/// In-memory notification record (or grouped thread) kept while "Keep notifications until dismissed" is enabled.
public struct NotificationHistoryEntry: Identifiable, Equatable, Sendable {
    public static let maxMessagesPerThread = 20

    public let id: String
    public let notification: IslandNotification
    public let messages: [NotificationThreadMessage]
    public let receivedAt: Date

    public init(
        id: String = UUID().uuidString,
        notification: IslandNotification,
        messages: [NotificationThreadMessage]? = nil,
        receivedAt: Date = Date()
    ) {
        self.id = id
        self.notification = notification
        self.messages = messages ?? [NotificationThreadMessage(notification: notification, receivedAt: receivedAt)]
        self.receivedAt = receivedAt
    }

    public func appending(_ newer: IslandNotification, at date: Date = Date()) -> NotificationHistoryEntry {
        var updated = messages
        updated.append(NotificationThreadMessage(notification: newer, receivedAt: date))
        if updated.count > Self.maxMessagesPerThread {
            updated = Array(updated.suffix(Self.maxMessagesPerThread))
        }
        return NotificationHistoryEntry(id: id, notification: newer, messages: updated, receivedAt: date)
    }
}
