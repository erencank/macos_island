import AppKit
import Foundation

public protocol AppNotificationParser: Sendable {
    var appName: String { get }
    var bundleIdentifiers: Set<String> { get }
    func parse(_ record: DatabaseNotificationRecord) -> IslandNotification?
}

enum BannerTextCleaner {
    private static let trimCharacterSet: CharacterSet = {
        var set = CharacterSet.whitespacesAndNewlines
        set.insert(charactersIn: "\u{200E}\u{200F}\u{200B}\u{200C}\u{200D}\u{FEFF}")
        return set
    }()

    static func trim(_ text: String) -> String {
        text.trimmingCharacters(in: trimCharacterSet)
    }

    private static let timeMarkers: Set<String> = ["now", "nu", "jetzt", "ahora", "maintenant", "yesterday", "gisteren", "gestern", "hier"]
    private static let relativeTimeRegex = try? NSRegularExpression(
        pattern: #"^(?:vor\s+|il y a\s+)?\d+\s*(?:s|sec|secs|sek|seks|m|min|mins|minute|minutes|minuten|h|hr|hrs|hour|hours|uur|stunde|stunden|d|day|days|dag|dagen|tag|tage|w|wk|wks|week|weken|woche|mo|yr|y|jaar|jahre?)\.?\s*(?:ago|geleden|vor|her)?$"#,
        options: .caseInsensitive
    )
    private static let clockTimeRegex = try? NSRegularExpression(
        pattern: #"^(?:[01]?\d|2[0-3]):[0-5]\d(?:\s*(?:am|pm|vm|nm))?$"#,
        options: .caseInsensitive
    )

    private static let trayControlTexts: Set<String> = [
        "show details", "show less", "details weergeven", "minder weergeven",
        "details einblenden", "weniger anzeigen", "afficher les détails", "afficher moins",
        "ver detalles", "mostrar menos", "mostra dettagli", "mostra meno",
        "clear all", "wis alles", "alle löschen", "tout effacer", "borrar todo", "cancella tutto"
    ]

    private static let actionChromeTexts: Set<String> = [
        "hide details", "show details", "more actions…", "more actions...",
        "send", "reply", "close", "options",
        "details verbergen", "details weergeven", "meer acties…", "meer acties...", "verstuur", "beantwoorden", "sluit",
        "details ausblenden", "details einblenden", "weitere aktionen…", "weitere aktionen...", "senden", "antworten", "schließen",
        "masquer les détails", "afficher les détails", "plus d’actions…", "plus d'actions…", "plus d'actions...", "envoyer", "répondre", "fermer",
        "ocultar detalles", "ver detalles", "más acciones…", "más acciones...", "enviar", "responder", "cerrar",
        "nascondi dettagli", "mostra dettagli", "altre azioni…", "altre azioni...", "invia", "rispondi", "chiudi"
    ]

    static func isActionChrome(_ text: String) -> Bool {
        actionChromeTexts.contains(trim(text).lowercased())
    }

    static func isRelativeTimeMarker(_ text: String) -> Bool {
        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered == "yesterday" || lowered == "gisteren" || lowered == "gestern" || lowered == "hier" { return true }
        guard let regex = relativeTimeRegex else { return false }
        let range = NSRange(lowered.startIndex..., in: lowered)
        return regex.firstMatch(in: lowered, range: range) != nil
    }

    static func isClockTimeMarker(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let regex = clockTimeRegex else { return false }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return regex.firstMatch(in: trimmed, range: range) != nil
    }

    static func isTrayText(_ text: String) -> Bool {
        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trayControlTexts.contains(lowered) { return true }
        if lowered == "notification centre" || lowered == "notification center" || lowered == "berichtencentrum" || lowered == "mitteilungszentrale" || lowered == "centre de notifications" {
            return true
        }
        return false
    }

    static func isTimeMarker(_ text: String) -> Bool {
        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if timeMarkers.contains(lowered) { return true }
        return isRelativeTimeMarker(lowered) || isClockTimeMarker(lowered)
    }
}

/// Fallback for apps without a dedicated parser. Must be opted in by the user.
public struct GenericNotificationParser: Sendable {
    public init() {}

    public func parse(_ record: DatabaseNotificationRecord) -> IslandNotification? {
        let title = BannerTextCleaner.trim(record.title ?? "")
        let subtitle = BannerTextCleaner.trim(record.subtitle ?? "")
        let bodyText = BannerTextCleaner.trim(record.body ?? "")

        let sender = !title.isEmpty ? title : subtitle
        guard !sender.isEmpty else { return nil }

        let body: String
        if !bodyText.isEmpty {
            body = bodyText
        } else if !title.isEmpty && !subtitle.isEmpty {
            body = subtitle
        } else {
            body = ""
        }

        let appName = Self.resolveAppName(forBundleID: record.bundleID)
        return IslandNotification(
            appName: appName,
            bundleID: record.bundleID,
            kind: .message,
            sender: sender,
            channel: nil,
            body: body,
            canReply: record.canReply
        )
    }

    static func resolveAppName(forBundleID bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
           let bundle = Bundle(url: url) {
            if let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
               !BannerTextCleaner.trim(displayName).isEmpty {
                return BannerTextCleaner.trim(displayName)
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
               !BannerTextCleaner.trim(name).isEmpty {
                return BannerTextCleaner.trim(name)
            }
            let filename = url.deletingPathExtension().lastPathComponent
            if !filename.isEmpty { return filename }
        }
        return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
    }
}

public struct NotificationParserSet: Sendable {
    private let appParsers: [any AppNotificationParser]

    public init(
        appParsers: [any AppNotificationParser] = [
            SlackNotificationParser(),
            TeamsNotificationParser(),
            OutlookNotificationParser(),
            WhatsAppNotificationParser()
        ]
    ) {
        self.appParsers = appParsers
    }

    public var knownAppNames: [String] { appParsers.map(\.appName) }

    public func parse(_ record: DatabaseNotificationRecord) -> IslandNotification? {
        let loweredBundleID = record.bundleID.lowercased()
        for parser in appParsers where parser.bundleIdentifiers.contains(loweredBundleID) {
            return parser.parse(record)
        }
        return nil
    }

    public func parseGeneric(_ record: DatabaseNotificationRecord) -> IslandNotification? {
        GenericNotificationParser().parse(record)
    }
}
