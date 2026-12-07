import AppKit
import ApplicationServices

/// Reads Notification Center banners through Accessibility and publishes them app-agnostically.
/// An `AXObserver` triggers immediate scans; a fast timer is the fallback when the observer misses events.
@MainActor
public final class NotificationBannerScanner {
    public var onBannersChanged: (([RawBanner]) -> Void)?

    /// When `true`, keeps the Notification Center window parked offscreen while idle so incoming
    /// banners render offscreen from frame 0, and restores it to `(0, 0)` when the tray opens.
    public var shouldParkOffscreen: Bool = false {
        didSet {
            guard oldValue != shouldParkOffscreen, AXIsProcessTrusted() else { return }
            if shouldParkOffscreen {
                scan()
            } else {
                NotificationBannerDismisser.restoreWindowsOnscreen()
            }
        }
    }

    /// Set to `true` by `NotificationBridgePlugin` when a live banner from a non-hidden app is active.
    public var allowOnscreenForCurrentBanner: Bool = false

    private static let notificationCenterBundleID = "com.apple.notificationcenterui"
    private static let bannerSubroles: Set<String> = [
        "AXNotificationCenterAlert",
        "AXNotificationCenterBanner",
        "AXNotificationCenterAlertStack",
        "AXNotificationCenterBannerStack"
    ]
    private static let stackSubroles: Set<String> = [
        "AXNotificationCenterAlertStack",
        "AXNotificationCenterBannerStack"
    ]
    private static let widgetGridRole = "AXOpaqueProviderGroup"
    private static let observedNotifications = [
        kAXWindowCreatedNotification,
        kAXCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXLayoutChangedNotification,
        kAXApplicationShownNotification,
        kAXFocusedUIElementChangedNotification
    ]
    private static let maxTreeDepth = 12
    private static let messagingTimeoutSeconds: Float = 0.25
    private static let fallbackPollInterval: TimeInterval = 0.04

    private var fallbackTimer: Timer?
    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var lastKeys: [String] = []
    private static var isPerformingBannerAction = false

    public init() {}

    public func start() {
        stop()
        if AXIsProcessTrusted() {
            if shouldParkOffscreen {
                NotificationBannerDismisser.parkWindowsOffscreen()
            } else {
                NotificationBannerDismisser.restoreWindowsOnscreen()
            }
        }
        guard AXIsProcessTrusted() else {
            IslandLogger.permissions.info("Notification scanner waiting for Accessibility permission")
            scheduleFallbackTimer()
            return
        }
        scheduleFallbackTimer()
        scan()
    }

    public func stop() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        removeObserver()
        lastKeys = []
        allowOnscreenForCurrentBanner = false
        if AXIsProcessTrusted() {
            NotificationBannerDismisser.restoreWindowsOnscreen()
        }
    }

    /// Dumps the whole Notification Center AX tree for diagnosing app-specific banner layouts.
    public func dumpAccessibilityTree() -> String {
        guard AXIsProcessTrusted() else { return "Accessibility permission not granted" }
        guard let app = Self.notificationCenterApp() else { return "Notification Center is not running" }
        var lines: [String] = []
        Self.describe(AXUIElementCreateApplication(app.processIdentifier), depth: 0, into: &lines)
        return lines.joined(separator: "\n")
    }

    fileprivate func scan() {
        guard AXIsProcessTrusted(), let app = Self.notificationCenterApp() else { return }
        registerObserverIfNeeded(for: app.processIdentifier)

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, Self.messagingTimeoutSeconds)
        let scanStart = DispatchTime.now()
        var banners: [RawBanner] = []
        var trayIsOpen = false
        Self.collectBanners(from: appElement, enclosingWindow: nil, depth: 0, into: &banners, trayIsOpen: &trayIsOpen)
        let scanMilliseconds = (DispatchTime.now().uptimeNanoseconds - scanStart.uptimeNanoseconds) / 1_000_000

        let keys = banners.map { "\($0.key)#\($0.canReply)" }
        if keys != lastKeys {
            lastKeys = keys
            if banners.isEmpty {
                allowOnscreenForCurrentBanner = false
            } else {
                IslandLogger.system.info("Notification scan found banners in \(scanMilliseconds, privacy: .public) ms")
            }
            onBannersChanged?(banners)
        }

        if trayIsOpen || allowOnscreenForCurrentBanner || !shouldParkOffscreen || Self.isPerformingBannerAction {
            NotificationBannerDismisser.restoreWindowsOnscreen()
        } else {
            NotificationBannerDismisser.parkWindowsOffscreen()
        }
    }

    private func scheduleFallbackTimer() {
        fallbackTimer = Timer.scheduledTimer(withTimeInterval: Self.fallbackPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan() }
        }
    }

    // MARK: - Observer

    private func registerObserverIfNeeded(for pid: pid_t) {
        guard observedPID != pid else { return }
        removeObserver()

        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let scanner = Unmanaged<NotificationBannerScanner>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { scanner.scan() }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else {
            IslandLogger.system.error("Notification scanner could not create AXObserver")
            return
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let appElement = AXUIElementCreateApplication(pid)
        for name in Self.observedNotifications {
            AXObserverAddNotification(created, appElement, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        observer = created
        observedPID = pid
    }

    private func removeObserver() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        observedPID = nil
    }

    // MARK: - Tree traversal

    private static func notificationCenterApp() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == notificationCenterBundleID }
    }

    /// The tray's scroll area also hosts the widget grid; the live banner's scroll area holds only the banner.
    static func isTray(children: [AXUIElement]) -> Bool {
        children.contains { string($0, kAXRoleAttribute) == widgetGridRole }
    }

    private static func collectBanners(
        from element: AXUIElement,
        enclosingWindow: AXUIElement? = nil,
        depth: Int,
        into banners: inout [RawBanner],
        trayIsOpen: inout Bool
    ) {
        guard depth <= maxTreeDepth else { return }

        // Notification Center exposes the frontmost app's entire menu bar; walking it takes seconds.
        let node = attributes(of: element)
        if node.role == kAXMenuBarRole { return }
        let currentWindow = (node.role == kAXWindowRole) ? element : enclosingWindow
        if node.role == kAXScrollAreaRole, isTray(children: node.children) {
            trayIsOpen = true
            return
        }

        if bannerSubroles.contains(node.subrole) {
            var texts: [String] = []
            var buttons: [BannerButton] = []
            gatherContent(from: element, depth: 0, texts: &texts, buttons: &buttons)
            let canReply = detectCanReply(on: element, texts: texts, buttons: buttons)
            let candidate = RawBanner(
                texts: texts,
                buttons: buttons,
                canReply: canReply,
                isBannerAlive: {
                    string(element, kAXRoleAttribute) != nil
                        || !matchingBanners(for: texts).isEmpty
                },
                pressBanner: { pressBanner(element, window: currentWindow, matchingTexts: texts) },
                hideBanner: { NotificationBannerDismisser.hideWindow(currentWindow) },
                beginReply: { beginReply(on: element, window: currentWindow, matchingTexts: texts) },
                cancelReply: { cancelReply(on: element, window: currentWindow, matchingTexts: texts) },
                sendReply: { text in sendReply(text, on: element, window: currentWindow, matchingTexts: texts) }
            )
            banners.append(candidate)
            return
        }

        for child in node.children {
            collectBanners(from: child, enclosingWindow: currentWindow, depth: depth + 1, into: &banners, trayIsOpen: &trayIsOpen)
        }
    }

    private static func gatherContent(
        from element: AXUIElement,
        depth: Int,
        texts: inout [String],
        buttons: inout [BannerButton]
    ) {
        guard depth <= maxTreeDepth else { return }

        let node = attributes(of: element)
        if node.role == kAXTextAreaRole || node.role == kAXTextFieldRole { return }
        for candidate in [node.title, node.value, node.description] where !candidate.isEmpty && !texts.contains(candidate) {
            texts.append(candidate)
        }

        if node.role == kAXButtonRole || node.role == kAXMenuButtonRole {
            let label = [node.title, node.description, node.value].first { !$0.isEmpty } ?? ""
            if !label.isEmpty {
                buttons.append(BannerButton(title: label, press: { press(element) }))
            }
        }

        for child in node.children {
            gatherContent(from: child, depth: depth + 1, texts: &texts, buttons: &buttons)
        }
    }

    private struct NodeAttributes {
        var role = ""
        var subrole = ""
        var title = ""
        var value = ""
        var description = ""
        var children: [AXUIElement] = []
    }

    /// Reads all traversal attributes in one accessibility round trip; each separate call costs an IPC.
    private static func attributes(of element: AXUIElement) -> NodeAttributes {
        let names = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
            kAXValueAttribute, kAXDescriptionAttribute, kAXChildrenAttribute
        ] as CFArray
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef) == .success,
              let values = valuesRef as? [Any], values.count == 6 else {
            return NodeAttributes()
        }
        return NodeAttributes(
            role: values[0] as? String ?? "",
            subrole: values[1] as? String ?? "",
            title: values[2] as? String ?? "",
            value: values[3] as? String ?? "",
            description: values[4] as? String ?? "",
            children: values[5] as? [AXUIElement] ?? []
        )
    }

    private static func describe(_ element: AXUIElement, depth: Int, into lines: inout [String]) {
        guard depth <= maxTreeDepth else { return }
        if string(element, kAXRoleAttribute) == kAXMenuBarRole { return }
        var actionNames: CFArray?
        AXUIElementCopyActionNames(element, &actionNames)
        let fields: [(String, String)] = [
            ("role", string(element, kAXRoleAttribute) ?? ""),
            ("subrole", string(element, kAXSubroleAttribute) ?? ""),
            ("title", string(element, kAXTitleAttribute) ?? ""),
            ("value", string(element, kAXValueAttribute) ?? ""),
            ("desc", string(element, kAXDescriptionAttribute) ?? ""),
            ("actions", ((actionNames as? [String]) ?? []).joined(separator: ","))
        ]
        let rendered = fields.filter { !$0.1.isEmpty }.map { "\($0.0)=\"\($0.1)\"" }.joined(separator: " ")
        lines.append(String(repeating: "  ", count: depth) + rendered)
        for child in children(of: element) {
            describe(child, depth: depth + 1, into: &lines)
        }
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success else {
            return []
        }
        return (ref as? [AXUIElement]) ?? []
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func press(_ element: AXUIElement) -> Bool {
        let error = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if error != .success {
            IslandLogger.system.error("AXPress failed (error: \(error.rawValue, privacy: .public))")
            return false
        }
        return true
    }

    private struct BannerSnapshot {
        let element: AXUIElement
        let window: AXUIElement?
        let subrole: String
        let texts: [String]
    }

    private static func allSnapshots() -> [BannerSnapshot] {
        guard let app = notificationCenterApp() else { return [] }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, messagingTimeoutSeconds)
        var snapshots: [BannerSnapshot] = []
        collectSnapshots(from: appElement, enclosingWindow: nil, depth: 0, into: &snapshots)
        return snapshots
    }

    private static func collectSnapshots(
        from element: AXUIElement,
        enclosingWindow: AXUIElement?,
        depth: Int,
        into snapshots: inout [BannerSnapshot]
    ) {
        guard depth <= maxTreeDepth else { return }
        let node = attributes(of: element)
        if node.role == kAXMenuBarRole { return }
        let currentWindow = (node.role == kAXWindowRole) ? element : enclosingWindow
        if node.role == kAXScrollAreaRole, isTray(children: node.children) {
            return
        }
        if bannerSubroles.contains(node.subrole) {
            var texts: [String] = []
            var unusedButtons: [BannerButton] = []
            gatherContent(from: element, depth: 0, texts: &texts, buttons: &unusedButtons)
            snapshots.append(BannerSnapshot(element: element, window: currentWindow, subrole: node.subrole, texts: texts))
            return
        }
        for child in node.children {
            collectSnapshots(from: child, enclosingWindow: currentWindow, depth: depth + 1, into: &snapshots)
        }
    }

    private static func appPrefix(from texts: [String]) -> String {
        guard let first = texts.first else { return "" }
        let head = first.split(separator: ",", maxSplits: 1).first.map(String.init) ?? first
        return BannerTextCleaner.trim(head).lowercased()
    }

    private static func meaningfulLines(from texts: [String]) -> [String] {
        let cleaned = texts
            .map { BannerTextCleaner.trim($0) }
            .filter {
                !$0.isEmpty
                    && !BannerTextCleaner.isTimeMarker($0)
                    && !BannerTextCleaner.isActionChrome($0)
                    && !BannerTextCleaner.isTrayText($0)
            }
        guard cleaned.count > 1 else { return cleaned }
        let individual = cleaned.filter { candidate in
            let containedCount = cleaned.filter { $0 != candidate && candidate.contains($0) }.count
            return containedCount < 2
        }
        return individual.isEmpty ? cleaned : individual
    }

    private static func bannerMatches(candidateTexts: [String], targetTexts: [String]) -> Bool {
        let targetApp = appPrefix(from: targetTexts)
        let candidateApp = appPrefix(from: candidateTexts)
        if !targetApp.isEmpty && !candidateApp.isEmpty && targetApp != candidateApp {
            return false
        }
        let targetLines = meaningfulLines(from: targetTexts)
        let candidateLines = meaningfulLines(from: candidateTexts)
        guard !targetLines.isEmpty else {
            return BannerTextCleaner.trim(targetTexts.first ?? "") == BannerTextCleaner.trim(candidateTexts.first ?? "")
        }
        let normalizedCandidates = candidateLines.map { $0.lowercased() }
        return targetLines.allSatisfy { target in
            let loweredTarget = target.lowercased()
            return normalizedCandidates.contains { candidate in
                candidate == loweredTarget
                    || (candidate.count >= 8 && loweredTarget.count >= 8 && (candidate.contains(loweredTarget) || loweredTarget.contains(candidate)))
            }
        }
    }

    private static func matchingBanners(for targetTexts: [String]) -> [BannerSnapshot] {
        allSnapshots().filter { bannerMatches(candidateTexts: $0.texts, targetTexts: targetTexts) }
    }

    private static func preferredMatchingBanner(for targetTexts: [String]) -> BannerSnapshot? {
        let matches = matchingBanners(for: targetTexts)
        return matches.first { !stackSubroles.contains($0.subrole) } ?? matches.first
    }

    private static func enclosingWindow(of element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<maxTreeDepth {
            guard let el = current else { return nil }
            if string(el, kAXRoleAttribute) == kAXWindowRole {
                return el
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
                  let rawParent = parentRef,
                  CFGetTypeID(rawParent) == AXUIElementGetTypeID() else {
                return nil
            }
            current = (rawParent as! AXUIElement)
        }
        return nil
    }

    private static func resolveLiveBanner(
        original: AXUIElement,
        window: AXUIElement?,
        matchingTexts: [String]
    ) -> BannerSnapshot? {
        if string(original, kAXRoleAttribute) != nil {
            let subrole = string(original, kAXSubroleAttribute) ?? ""
            return BannerSnapshot(
                element: original,
                window: window ?? enclosingWindow(of: original),
                subrole: subrole,
                texts: matchingTexts
            )
        }
        return preferredMatchingBanner(for: matchingTexts)
    }

    private static func expandStackAndMatch(_ stack: BannerSnapshot, matchingTexts: [String]) -> BannerSnapshot? {
        guard press(stack.element) else { return nil }
        for _ in 0..<4 {
            Thread.sleep(forTimeInterval: 0.04)
            let matches = matchingBanners(for: matchingTexts)
            if let unstacked = matches.first(where: { !stackSubroles.contains($0.subrole) }) {
                return unstacked
            }
        }
        return nil
    }

    private static func pressBanner(_ element: AXUIElement, window: AXUIElement?, matchingTexts: [String]) -> Bool {
        isPerformingBannerAction = true
        defer { isPerformingBannerAction = false }

        let wasOffscreen = window.map { NotificationBannerDismisser.isOffscreen($0) }
            ?? NotificationBannerDismisser.hasAnyOffscreenWindow()
        NotificationBannerDismisser.restoreWindowsOnscreen()

        if var live = resolveLiveBanner(original: element, window: window, matchingTexts: matchingTexts) {
            if findInputElement(in: live.element) != nil || findButton(in: live.element, matching: hideDetailsKeywords) != nil {
                _ = collapseIfExpanded(live.element)
                Thread.sleep(forTimeInterval: 0.05)
                if let refreshed = resolveLiveBanner(original: live.element, window: live.window, matchingTexts: matchingTexts) {
                    live = refreshed
                }
            }

            if stackSubroles.contains(live.subrole) {
                if let unstacked = expandStackAndMatch(live, matchingTexts: matchingTexts),
                   press(unstacked.element) {
                    Thread.sleep(forTimeInterval: 0.12)
                    return true
                }
            } else if press(live.element) {
                Thread.sleep(forTimeInterval: 0.12)
                return true
            }
        }

        if wasOffscreen {
            NotificationBannerDismisser.parkWindowsOffscreen()
        }
        return false
    }

    // MARK: - Banner Reply Support

    private static let replyKeywords: Set<String> = [
        "reply", "beantwoorden", "répondre", "antworten", "responder", "rispondi"
    ]
    private static let sendKeywords: Set<String> = [
        "send", "verstuur", "envoyer", "senden", "enviar", "invia"
    ]
    private static let showDetailsKeywords: Set<String> = [
        "show details", "details weergeven", "details einblenden",
        "afficher les détails", "ver detalles", "mostra dettagli"
    ]
    private static let hideDetailsKeywords: Set<String> = [
        "hide details", "details verbergen", "details ausblenden",
        "masquer les détails", "ocultar detalles", "nascondi dettagli"
    ]
    private static let callButtonKeywords: Set<String> = [
        "accept", "decline", "answer", "reject", "accepteren", "weiger"
    ]
    private static let replyableMessengerApps: [String] = [
        "whatsapp", "slack", "microsoft teams", "teams"
    ]

    private static func detectCanReply(on bannerElement: AXUIElement, texts: [String], buttons: [BannerButton]) -> Bool {
        let hasCallButtons = buttons.contains { button in
            let lowered = BannerTextCleaner.trim(button.title).lowercased()
            return callButtonKeywords.contains { lowered.contains($0) }
        }
        if hasCallButtons { return false }

        let actions = actionNames(of: bannerElement)
        if hasAction(in: actions, matching: replyKeywords) { return true }
        if findButton(in: bannerElement, matching: replyKeywords) != nil { return true }
        if findInputElement(in: bannerElement) != nil { return true }
        if hasAction(in: actions, matching: sendKeywords) { return true }

        return replyableMessengerApps.contains {
            BannerTextCleaner.mentionsApp(texts: texts, appName: $0)
        }
    }

    private static let inputRoles: Set<String> = [
        kAXTextAreaRole as String,
        kAXTextFieldRole as String
    ]

    private static func findInputElement(in element: AXUIElement) -> AXUIElement? {
        findElement(withRoles: inputRoles, in: element)
    }

    private static func findElement(withRoles targetRoles: Set<String>, in element: AXUIElement, depth: Int = 0) -> AXUIElement? {
        guard depth <= maxTreeDepth else { return nil }
        if let role = string(element, kAXRoleAttribute), targetRoles.contains(role) {
            return element
        }
        for child in children(of: element) {
            if let found = findElement(withRoles: targetRoles, in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func findButton(in element: AXUIElement, matching keywords: Set<String>, depth: Int = 0) -> AXUIElement? {
        guard depth <= maxTreeDepth else { return nil }
        let role = string(element, kAXRoleAttribute)
        if role == (kAXButtonRole as String) || role == (kAXMenuButtonRole as String) {
            let label = [
                string(element, kAXTitleAttribute),
                string(element, kAXDescriptionAttribute),
                string(element, kAXValueAttribute)
            ].compactMap { $0 }.first { !$0.isEmpty } ?? ""
            let trimmed = BannerTextCleaner.trim(label).lowercased()
            if keywords.contains(where: { trimmed.contains($0) }) {
                return element
            }
        }
        for child in children(of: element) {
            if let found = findButton(in: child, matching: keywords, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func isElementEnabled(_ element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &ref) == .success,
              let enabled = ref as? Bool else {
            return true
        }
        return enabled
    }

    private static func actionNames(of element: AXUIElement) -> [String] {
        var actionNamesRef: CFArray?
        guard AXUIElementCopyActionNames(element, &actionNamesRef) == .success,
              let names = actionNamesRef as? [String] else {
            return []
        }
        return names
    }

    private static func hasAction(in actions: [String], matching keywords: Set<String>) -> Bool {
        matchingAction(in: actions, matching: keywords) != nil
    }

    private static func matchingAction(in actions: [String], matching keywords: Set<String>) -> String? {
        actions.first { action in
            let lowered = BannerTextCleaner.trim(action).lowercased()
            return keywords.contains(where: { lowered.contains($0) })
        }
    }

    private static func performAction(on element: AXUIElement, matching keywords: Set<String>) -> Bool {
        let actions = actionNames(of: element)
        guard let action = matchingAction(in: actions, matching: keywords) else { return false }
        let error = AXUIElementPerformAction(element, action as CFString)
        if error != .success {
            IslandLogger.system.error("Banner action failed (error: \(error.rawValue, privacy: .public))")
            return false
        }
        return true
    }

    private static func triggerReplyAction(on bannerElement: AXUIElement) -> Bool {
        if performAction(on: bannerElement, matching: replyKeywords) {
            return true
        }
        if let replyButton = findButton(in: bannerElement, matching: replyKeywords) {
            return press(replyButton)
        }
        return false
    }

    @discardableResult
    private static func collapseIfExpanded(_ bannerElement: AXUIElement) -> Bool {
        if let inputArea = findInputElement(in: bannerElement) {
            AXUIElementSetAttributeValue(inputArea, kAXValueAttribute as CFString, "" as CFTypeRef)
        }
        if let hideButton = findButton(in: bannerElement, matching: hideDetailsKeywords) {
            return press(hideButton)
        }
        return performAction(on: bannerElement, matching: hideDetailsKeywords)
    }

    private static func ensureInputArea(
        in initial: BannerSnapshot,
        matchingTexts: [String],
        maxAttempts: Int,
        pollInterval: TimeInterval
    ) -> (snapshot: BannerSnapshot, inputArea: AXUIElement)? {
        var current = initial
        if let existing = findInputElement(in: current.element) {
            return (current, existing)
        }
        var triedShowDetails = false
        if !triggerReplyAction(on: current.element) {
            triedShowDetails = performAction(on: current.element, matching: showDetailsKeywords)
        }
        for attempt in 0..<maxAttempts {
            Thread.sleep(forTimeInterval: pollInterval)
            if let refreshed = preferredMatchingBanner(for: matchingTexts) {
                current = refreshed
            }
            if let found = findInputElement(in: current.element) {
                return (current, found)
            }
            if attempt == maxAttempts / 2 {
                if !triedShowDetails {
                    triedShowDetails = performAction(on: current.element, matching: showDetailsKeywords)
                }
                _ = triggerReplyAction(on: current.element)
            }
        }
        return nil
    }

    private static func dispatchEvent(_ event: CGEvent, toPid pid: pid_t, useHIDTap: Bool) {
        if useHIDTap {
            event.post(tap: .cghidEventTap)
        } else {
            event.postToPid(pid)
        }
    }

    private static func postUnicodeString(_ text: String, toPid pid: pid_t, useHIDTap: Bool) {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        let maxChunkSize = 20
        var index = 0
        while index < utf16.count {
            var end = min(index + maxChunkSize, utf16.count)
            if end < utf16.count, UTF16.isLeadSurrogate(utf16[end - 1]) {
                end -= 1
            }
            if end == index {
                end = min(index + 1, utf16.count)
            }
            let chunk = Array(utf16[index..<end])
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                down.flags = []
                up.flags = []
                chunk.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return }
                    down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: base)
                    up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: base)
                }
                dispatchEvent(down, toPid: pid, useHIDTap: useHIDTap)
                dispatchEvent(up, toPid: pid, useHIDTap: useHIDTap)
            }
            index = end
        }
    }

    private static func postVirtualKey(_ keyCode: CGKeyCode, toPid pid: pid_t, useHIDTap: Bool) {
        let source = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            down.flags = []
            up.flags = []
            dispatchEvent(down, toPid: pid, useHIDTap: useHIDTap)
            dispatchEvent(up, toPid: pid, useHIDTap: useHIDTap)
        }
    }

    private static func setCaretToEnd(of element: AXUIElement, length: Int) {
        var range = CFRange(location: length, length: 0)
        if let rangeValue = AXValueCreate(.cfRange, &range) {
            AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, rangeValue)
        }
    }

    private static func selectAllAndDelete(in element: AXUIElement, toPid pid: pid_t, useHIDTap: Bool) {
        let current = string(element, kAXValueAttribute) ?? ""
        var range = CFRange(location: 0, length: (current as NSString).length)
        if let rangeValue = AXValueCreate(.cfRange, &range) {
            AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, rangeValue)
        }
        postVirtualKey(51, toPid: pid, useHIDTap: useHIDTap)
    }

    private static func beginReply(on bannerElement: AXUIElement, window: AXUIElement?, matchingTexts: [String]) -> Bool {
        isPerformingBannerAction = true
        defer { isPerformingBannerAction = false }

        let wasOffscreen = window.map { NotificationBannerDismisser.isOffscreen($0) }
            ?? NotificationBannerDismisser.hasAnyOffscreenWindow()
        NotificationBannerDismisser.restoreWindowsOnscreen()

        guard let resolved = resolveLiveBanner(original: bannerElement, window: window, matchingTexts: matchingTexts) else {
            if wasOffscreen { NotificationBannerDismisser.hideWindow(window) }
            return false
        }

        let located = ensureInputArea(
            in: resolved,
            matchingTexts: matchingTexts,
            maxAttempts: 8,
            pollInterval: 0.025
        )
        let targetWindow = located?.snapshot.window ?? resolved.window ?? window
        if wasOffscreen {
            NotificationBannerDismisser.hideWindow(targetWindow)
        }
        return located != nil
    }

    private static func cancelReply(on bannerElement: AXUIElement, window: AXUIElement?, matchingTexts: [String]) {
        isPerformingBannerAction = true
        defer { isPerformingBannerAction = false }

        let wasOffscreen = window.map { NotificationBannerDismisser.isOffscreen($0) }
            ?? NotificationBannerDismisser.hasAnyOffscreenWindow()
        guard let resolved = resolveLiveBanner(original: bannerElement, window: window, matchingTexts: matchingTexts) else {
            return
        }
        if wasOffscreen {
            NotificationBannerDismisser.restoreWindowsOnscreen()
        }
        _ = collapseIfExpanded(resolved.element)
        if wasOffscreen {
            NotificationBannerDismisser.hideWindow(resolved.window ?? window)
        }
    }

    private static func sendReply(
        _ text: String,
        on bannerElement: AXUIElement,
        window: AXUIElement?,
        matchingTexts: [String]
    ) -> Bool {
        isPerformingBannerAction = true
        defer { isPerformingBannerAction = false }

        let wasOffscreen = window.map { NotificationBannerDismisser.isOffscreen($0) }
            ?? NotificationBannerDismisser.hasAnyOffscreenWindow()
        NotificationBannerDismisser.restoreWindowsOnscreen()
        defer {
            if wasOffscreen {
                NotificationBannerDismisser.parkWindowsOffscreen()
            }
        }

        guard var current = resolveLiveBanner(original: bannerElement, window: window, matchingTexts: matchingTexts) else {
            IslandLogger.system.error("sendReply failed: live banner is no longer available")
            return false
        }

        // Collapse and re-trigger Reply after Island resigned key focus so Notification Center
        // natively acquires SkyLight keyboard focus on its AXTextArea.
        if findInputElement(in: current.element) != nil || findButton(in: current.element, matching: hideDetailsKeywords) != nil {
            _ = collapseIfExpanded(current.element)
            Thread.sleep(forTimeInterval: 0.04)
            if let refreshed = resolveLiveBanner(original: current.element, window: current.window, matchingTexts: matchingTexts) {
                current = refreshed
            }
        }

        guard let (resolved, targetArea) = ensureInputArea(
            in: current,
            matchingTexts: matchingTexts,
            maxAttempts: 12,
            pollInterval: 0.03
        ) else {
            IslandLogger.system.error("sendReply failed: could not locate input area in banner")
            return false
        }

        guard let ncApp = notificationCenterApp() else {
            IslandLogger.system.error("sendReply failed: Notification Center process unavailable")
            return false
        }
        let ncPID = ncApp.processIdentifier

        AXUIElementSetAttributeValue(targetArea, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 0.025)

        if !(string(targetArea, kAXValueAttribute) ?? "").isEmpty {
            selectAllAndDelete(in: targetArea, toPid: ncPID, useHIDTap: true)
            Thread.sleep(forTimeInterval: 0.015)
        }

        postUnicodeString(text, toPid: ncPID, useHIDTap: true)
        Thread.sleep(forTimeInterval: 0.035)

        if (string(targetArea, kAXValueAttribute) ?? "") != text {
            AXUIElementSetAttributeValue(targetArea, kAXValueAttribute as CFString, "" as CFTypeRef)
            Thread.sleep(forTimeInterval: 0.015)
            postUnicodeString(text, toPid: ncPID, useHIDTap: false)
            Thread.sleep(forTimeInterval: 0.035)
        }

        if (string(targetArea, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = AXUIElementSetAttributeValue(targetArea, kAXValueAttribute as CFString, text as CFTypeRef)
            if (string(targetArea, kAXValueAttribute) ?? "") != text {
                _ = AXUIElementSetAttributeValue(targetArea, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
            }
            setCaretToEnd(of: targetArea, length: (text as NSString).length)
            postVirtualKey(49, toPid: ncPID, useHIDTap: true) // Space
            postVirtualKey(51, toPid: ncPID, useHIDTap: true) // Delete
            Thread.sleep(forTimeInterval: 0.03)
        }

        let currentValue = (string(targetArea, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentValue.isEmpty else {
            IslandLogger.system.error("sendReply failed: text area remained empty after input injection")
            return false
        }

        func currentSubmitButton() -> AXUIElement? {
            findButton(in: resolved.element, matching: sendKeywords)
                ?? findButton(in: resolved.element, matching: replyKeywords)
        }

        if var submitButton = currentSubmitButton() {
            for _ in 0..<10 where !isElementEnabled(submitButton) {
                Thread.sleep(forTimeInterval: 0.03)
                if let refreshedButton = currentSubmitButton() {
                    submitButton = refreshedButton
                }
            }
            let enabled = isElementEnabled(submitButton)
            if press(submitButton) {
                Thread.sleep(forTimeInterval: 0.08)
                if enabled || string(resolved.element, kAXRoleAttribute) == nil || findInputElement(in: resolved.element) == nil {
                    return true
                }
            }
        }

        if performAction(on: resolved.element, matching: sendKeywords)
            || performAction(on: resolved.element, matching: replyKeywords) {
            Thread.sleep(forTimeInterval: 0.08)
            return true
        }

        postVirtualKey(36, toPid: ncPID, useHIDTap: true) // Return key fallback
        Thread.sleep(forTimeInterval: 0.08)
        if string(resolved.element, kAXRoleAttribute) == nil || findInputElement(in: resolved.element) == nil {
            return true
        }

        IslandLogger.system.error("sendReply failed: text was set but submit action/button could not be performed")
        return false
    }
}
