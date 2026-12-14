import AppKit
import Combine
import CoreGraphics
import Foundation
import IOBluetooth
import SQLite3
import SwiftUI
@testable import IslandCore

@main
struct IslandTestsRunner {
    static func main() async {
        print("==> Running IslandCore Automated Test Suite...")
        var passed = 0
        var failed = 0

        func check(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
            if condition() {
                passed += 1
            } else {
                failed += 1
                print("  [FAIL] \(file):\(line) — \(message)")
            }
        }

        // 1. Test Notched MacBook Geometry Calculation
        do {
            let input = ScreenMetricsInput(
                displayID: 1,
                localizedName: "Built-in Retina Display",
                screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                topSafeAreaInset: 37,
                auxiliaryTopLeftArea: CGRect(x: 0, y: 945, width: 662, height: 37),
                auxiliaryTopRightArea: CGRect(x: 850, y: 945, width: 662, height: 37)
            )
            let geo = NotchGeometry.calculate(from: input)

            check(geo.hasPhysicalNotch == true, "Expected physical notch detected")
            check(geo.notchFrame.origin.x == 662, "Expected notch origin.x == 662")
            check(geo.notchFrame.width == 188, "Expected notch width == 188")
            check(geo.notchFrame.height == 37, "Expected notch height == 37")
            check(geo.notchFrame.maxY == 982, "Expected notch flush with top edge (maxY == 982)")
            check(abs(geo.canvasWindowFrame.midX - geo.notchFrame.midX) < 0.01, "Expected canvas horizontally centered on notch")
            print("  [PASS] testNotchedMacBookGeometryCalculation")
        }

        // 2. Test External Monitor Non-Notched Fallback Pill Calculation
        do {
            let input = ScreenMetricsInput(
                displayID: 2,
                localizedName: "LG UltraFine",
                screenFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
                topSafeAreaInset: 0,
                auxiliaryTopLeftArea: nil,
                auxiliaryTopRightArea: nil
            )
            let geo = NotchGeometry.calculate(from: input)

            check(geo.hasPhysicalNotch == false, "Expected non-notched external monitor")
            check(geo.notchFrame.width == NotchGeometry.fallbackPillWidth, "Expected fallback pill width")
            check(geo.notchFrame.height == NotchGeometry.fallbackPillHeight, "Expected fallback pill height")
            check(abs(geo.notchFrame.midX - input.screenFrame.midX) < 0.01, "Expected pill centered on external screen")
            check(geo.notchFrame.maxY == 1440, "Expected pill pinned to top of external screen")
            print("  [PASS] testExternalMonitorNonNotchedFallbackPillCalculation")
        }

        // 3. Test Multi-Monitor Display Selection Modes
        do {
            let builtIn = ScreenMetricsInput(
                displayID: 1,
                localizedName: "Built-in Retina Display",
                screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                topSafeAreaInset: 37,
                auxiliaryTopLeftArea: CGRect(x: 0, y: 945, width: 662, height: 37),
                auxiliaryTopRightArea: CGRect(x: 850, y: 945, width: 662, height: 37)
            )
            let external = ScreenMetricsInput(
                displayID: 2,
                localizedName: "Studio External",
                screenFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
                topSafeAreaInset: 0,
                auxiliaryTopLeftArea: nil,
                auxiliaryTopRightArea: nil
            )
            let screens = [external, builtIn]

            let autoSelected = NotchGeometry.selectScreen(
                from: screens,
                mode: .automaticNotch,
                preferredDisplayID: nil,
                cursorLocation: CGPoint(x: 2000, y: 500)
            )
            check(autoSelected?.displayID == 1, "Automatic mode should select notched display")

            let cursorSelected = NotchGeometry.selectScreen(
                from: screens,
                mode: .followCursor,
                preferredDisplayID: nil,
                cursorLocation: CGPoint(x: 2000, y: 500)
            )
            check(cursorSelected?.displayID == 2, "Follow cursor mode should select display under cursor")

            let specificSelected = NotchGeometry.selectScreen(
                from: screens,
                mode: .specificDisplay,
                preferredDisplayID: 2,
                cursorLocation: CGPoint(x: 100, y: 100)
            )
            check(specificSelected?.displayID == 2, "Specific display mode should select preferredDisplayID")
            print("  [PASS] testMultiMonitorDisplaySelectionModes")
        }

        // 4. Test State Machine Priority Preemption & 50ms Hover Expansion
        await MainActor.run {
            let coordinator = NotchStateCoordinator(hoverExpandDelayMs: 50)
            check(coordinator.posture == .resting, "Initial posture should be .resting")

            let mediaPayload = NotchActivityPayload(
                pluginID: "com.island.plugin.nowplaying",
                priority: .background,
                posture: .compactWings
            )
            coordinator.publishPersistentActivity(mediaPayload)
            check(coordinator.posture == .compactWings, "Publishing persistent activity should enter .compactWings")

            let soundHUD = NotchActivityPayload(
                pluginID: "com.island.plugin.systemhud",
                priority: .high,
                posture: .transientHUD,
                duration: 0.15,
                wingSizes: NotchWingSizes(leftWidth: 78, rightWidth: 76)
            )
            coordinator.presentTransientHUD(soundHUD)
            check(coordinator.posture == .transientHUD, "High-priority HUD should preempt .compactWings")

            let wifiHUD = NotchActivityPayload(
                pluginID: "com.island.plugin.wifi",
                priority: .normal,
                posture: .transientHUD,
                duration: 0.5
            )
            coordinator.presentTransientHUD(wifiHUD)
            check(coordinator.activeTransientHUD?.pluginID == "com.island.plugin.systemhud", "Lower-priority HUD must not preempt active high-priority HUD")

            let baseNotch = CGSize(width: 188, height: 37)
            let hudLayout = coordinator.targetLayout(for: baseNotch, hasPhysicalNotch: true)
            check(hudLayout.leftWingWidth == 78 && hudLayout.rightWingWidth == 76, "Transient HUD should use snug content-fitted wing widths")

            // Test asymmetric wing layout (e.g. Low Battery: leftWing = 108, rightWing = 46)
            let lowBatteryHUD = NotchActivityPayload(
                pluginID: "com.island.plugin.battery",
                priority: .critical,
                posture: .transientHUD,
                duration: 0.15,
                wingSizes: NotchWingSizes(leftWidth: 108, rightWidth: 46)
            )
            coordinator.presentTransientHUD(lowBatteryHUD)
            let asymLayout = coordinator.targetLayout(for: baseNotch, hasPhysicalNotch: true)
            check(asymLayout.leftWingWidth == 108 && asymLayout.rightWingWidth == 46, "Asymmetric HUD should preserve distinct left and right wing widths")
            check(asymLayout.horizontalCenterOffset == (46.0 - 108.0) / 2.0, "Horizontal center offset should shift left so center stays locked on hardware notch")

            // Test Notch Tuning Calibration (Notch width +2px, Notch height -1px) and Hover Exit Margin
            coordinator.notchWidthOffsetPx = 2
            coordinator.notchHeightOffsetPx = -1
            coordinator.hoverExitMarginPx = 48

            let tunedBase = coordinator.tunedBaseNotchSize(for: baseNotch)
            check(tunedBase.width == 190 && tunedBase.height == 36, "Tuned base notch size should apply +2px width and -1px height offsets")
            check(coordinator.activeTuningAxis == .exitMargin, "Adjusting tuning property should activate live calibration overlay")
            check(coordinator.hoverExitMarginPx == 48, "Hover exit margin should persist configured pixel radius")

            coordinator.notchWidthOffsetPx = 0
            coordinator.notchHeightOffsetPx = 0
            coordinator.clearPersistentActivity(pluginID: "com.island.plugin.nowplaying")
        }

        // 5. Test NotchSilhouetteShape Path Generation & Bluetooth Device Categorizer
        do {
            let shape = NotchSilhouetteShape(topEarRadius: 12, bottomCornerRadius: 18)
            let rect = CGRect(x: 0, y: 0, width: 320, height: 42)
            let path = shape.path(in: rect)

            check(!path.isEmpty, "Silhouette path should not be empty")
            check(abs(path.boundingRect.width - 320) <= 1.0, "Path bounding width should match rect")
            check(abs(path.boundingRect.height - 42) <= 1.0, "Path bounding height should match rect")

            check(BluetoothDeviceCategory.categorize(deviceName: "Erencan's AirPods Pro") == .airpodsPro, "Should categorize AirPods Pro")
            check(BluetoothDeviceCategory.categorize(deviceName: "AirPods Max") == .airpodsMax, "Should categorize AirPods Max")
            check(BluetoothDeviceCategory.categorize(deviceName: "Magic Keyboard") == .keyboard, "Should categorize Magic Keyboard")
            check(BluetoothDeviceCategory.categorize(deviceName: "WH-1000XM4") == .headphones, "Should categorize Sony WH-1000XM4 headphones")

            // If a Bluetooth device (e.g. WH-1000XM4) is currently connected on this Mac, verify battery KVC readout
            if let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice],
               let connected = paired.first(where: { $0.isConnected() }) {
                let pct = BluetoothStatusPlugin.resolveBatteryPercentage(
                    address: connected.addressString ?? "",
                    deviceName: connected.nameOrAddress ?? ""
                )
                print("  [INFO] Live connected Bluetooth device '\(connected.nameOrAddress ?? "?")' battery = \(pct.map { "\($0)%" } ?? "nil")")
                check(pct != nil, "Connected Bluetooth device should report non-nil battery percentage")
            }
            print("  [PASS] testStateCoordinatorSilhouetteAndBluetoothCategorizer")
        }

        // 6. Test Incoming AirDrop Receiver State Machine (Expand on Request -> Shrink to Compact Wings on Accept -> Collapse on Decline)
        await MainActor.run {
            UserDefaults.standard.removeObject(forKey: "island.airdrop.autoExpandIncomingAlerts")
            defer {
                UserDefaults.standard.removeObject(forKey: "island.airdrop.autoExpandIncomingAlerts")
            }

            let coordinator = NotchStateCoordinator(hoverExpandDelayMs: 50)
            let airDropPlugin = AirDropPlugin()
            airDropPlugin.isEnabled = true
            airDropPlugin.autoExpandIncomingAlerts = true
            airDropPlugin.start(coordinator: coordinator)

            // Simulate incoming file transfer request -> should auto-expand to .expandedCard without hover
            airDropPlugin.simulateIncomingFileRequest()
            check(coordinator.posture == .expandedCard, "Incoming AirDrop confirmation should automatically expand the Island into .expandedCard")
            check(airDropPlugin.receiverService.activeSession?.phase == .awaitingConfirmation, "Session phase should be .awaitingConfirmation")

            // Accept transfer -> should transition to .transferring and collapse Island into .compactWings
            airDropPlugin.acceptTransfer()
            check(airDropPlugin.receiverService.activeSession?.phase == .transferring, "Accepting AirDrop should transition session phase to .transferring")
            check(coordinator.posture == .compactWings, "Accepted AirDrop transfer should shrink Island to .compactWings while downloading")

            // Decline/Cancel transfer -> should clear activity and return Island to .resting
            airDropPlugin.declineTransfer()
            check(airDropPlugin.receiverService.activeSession == nil, "Declining AirDrop should clear active session")
            check(coordinator.posture == .resting, "Declining AirDrop should collapse Island back to .resting")

            // Test 6-digit AirDrop verification code banner parser with live AX tree string format
            let parsedCode = AirDropReceiverService.parseAirDropVerificationCodeStrings([
                "AirDrop Code for “Alex Rivera”, Ask Alex to enter “350896” on their device.",
                "AirDrop Code for “Alex Rivera”",
                "Ask Alex to enter “350896” on their device."
            ])
            check(parsedCode != nil, "6-digit AirDrop code banner should be recognized")
            check(parsedCode?.sender == "Alex Rivera", "Should extract sender 'Alex Rivera' from AirDrop Code header")
            check(parsedCode?.code == "350896", "Should extract 6-digit code '350896'")
            check(parsedCode?.instruction == "Ask Alex to enter “350896” on their device.", "Should preserve instruction subtitle")

            // Ensure regular file request banners are not mistaken for verification code banners
            let nonCode = AirDropReceiverService.parseAirDropVerificationCodeStrings([
                "AirDrop",
                "cashyos-desktop would like to share a photo",
                "Decline",
                "Accept"
            ])
            check(nonCode == nil, "Standard incoming file share banner should not match verification code parser")

            // Simulate incoming 6-digit verification code with autoExpandIncomingAlerts = true
            airDropPlugin.simulateIncomingCodeRequest()
            check(airDropPlugin.receiverService.activeSession?.phase == .awaitingVerificationCode, "Session phase should be .awaitingVerificationCode")
            check(airDropPlugin.receiverService.activeSession?.payloadKind == .verificationCode(code: "350896"), "Payload kind should carry the 6-digit code")
            check(coordinator.posture == .expandedCard, "Incoming 6-digit code should expand into .expandedCard when autoExpandIncomingAlerts is true")
            check(coordinator.persistentActivity?.wingSizes.rightWidth == 78, "Compact wing width for 6-digit code should be 78pt")

            // Toggling autoExpandIncomingAlerts = false should start/collapse incoming alerts to .compactWings
            airDropPlugin.autoExpandIncomingAlerts = false
            check(coordinator.posture == .compactWings, "Disabling autoExpandIncomingAlerts should present incoming code in .compactWings")

            airDropPlugin.declineTransfer()
            check(coordinator.posture == .resting, "Dismissing verification code session should return Island to .resting")

            // Simulate incoming code when autoExpandIncomingAlerts is false from the start
            airDropPlugin.simulateIncomingCodeRequest()
            check(coordinator.posture == .compactWings, "Incoming code should start in .compactWings when autoExpandIncomingAlerts is false")
            airDropPlugin.declineTransfer()
            airDropPlugin.autoExpandIncomingAlerts = true

            // Test NotificationCenter AirDrop alert string parser (e.g. "cashyos-desktop would like to share a photo")
            let parsedPhoto = AirDropReceiverService.parseAirDropAlertStrings([
                "AirDrop",
                "cashyos-desktop would like to share a photo",
                "Decline",
                "Accept"
            ])
            check(parsedPhoto.sender == "cashyos-desktop", "Should extract sender name 'cashyos-desktop'")
            check(parsedPhoto.itemTitle == "Photo", "Should extract clean item title 'Photo'")
            check(parsedPhoto.isLink == false, "Photo share should not be marked as link")
            check(parsedPhoto.symbolName == "photo.fill", "Photo share should use photo.fill icon")
            check(parsedPhoto.isIncomingRequest == true, "Banner with 'would like to share' should be marked as incoming request")

            // Test post-transfer completion banner (e.g. "Open" / "Show in Finder" without "would like to share")
            let parsedCompletion = AirDropReceiverService.parseAirDropAlertStrings([
                "AirDrop",
                "preferences.toml",
                "Open",
                "Show in Finder"
            ])
            check(parsedCompletion.isIncomingRequest == false, "Post-download completion banner must not be treated as a new incoming ask request")

            // Test priority preemption between persistent activities (AirDrop .critical over NowPlaying .background)
            let mediaPayload = NotchActivityPayload(
                pluginID: "com.island.plugin.nowplaying",
                priority: .background,
                posture: .compactWings
            )
            coordinator.publishPersistentActivity(mediaPayload)
            check(coordinator.persistentActivity?.pluginID == "com.island.plugin.nowplaying", "Now Playing should be active when alone")

            airDropPlugin.simulateIncomingFileRequest()
            check(coordinator.persistentActivity?.pluginID == airDropPlugin.id, "Critical AirDrop activity must preempt background Now Playing")
            check(coordinator.posture == .expandedCard, "Second incoming AirDrop must expand the Island into .expandedCard")

            // When AirDrop is dismissed, Now Playing should automatically resume as the active persistent activity
            airDropPlugin.declineTransfer()
            check(coordinator.persistentActivity?.pluginID == "com.island.plugin.nowplaying", "Now Playing should resume after AirDrop is dismissed")
            coordinator.clearPersistentActivity(pluginID: "com.island.plugin.nowplaying")

            // Test Outgoing AirDrop Drag-to-Send & In-Island Receiver Picker lifecycle
            let noHoverDelayCoordinator = NotchStateCoordinator(hoverExpandDelayMs: 0)
            airDropPlugin.start(coordinator: noHoverDelayCoordinator)

            // 1. Dragging files near the notch expands into .dropzoneHover (.expandedCard)
            airDropPlugin.handleFileDragHoverChanged(true)
            check(airDropPlugin.senderService.activeSession?.phase == .dropzoneHover, "Dragging files near notch should enter .dropzoneHover phase")
            check(noHoverDelayCoordinator.posture == .expandedCard, "Dropzone hover should expand Island into .expandedCard")

            // Dragging away without dropping returns to .resting
            airDropPlugin.handleFileDragHoverChanged(false)
            check(airDropPlugin.senderService.activeSession == nil, "Dragging away without dropping should clear dropzone session")
            check(noHoverDelayCoordinator.posture == .resting, "Dragging away without dropping should collapse Island back to .resting")

            // 2. Dropping files stages them in .selectingRecipient and opens .expandedCard
            airDropPlugin.simulateOutgoingDrop()
            check(airDropPlugin.senderService.activeSession?.phase == .selectingRecipient, "Dropping files should transition to .selectingRecipient")
            check(airDropPlugin.senderService.activeSession?.fileURLs.count == 2, "Simulated drop should stage 2 files")
            check(airDropPlugin.senderService.activeSession?.compactWingBadgeText == "2 Files", "Compact badge should read '2 Files'")
            check(noHoverDelayCoordinator.posture == .expandedCard, "Dropping files should keep Island open in .expandedCard to pick a receiver")

            // 3. Moving cursor away minimizes into .compactWings while keeping staged files & session alive
            noHoverDelayCoordinator.handleHoverExited()
            check(noHoverDelayCoordinator.posture == .compactWings, "Moving cursor away from staged outgoing AirDrop should minimize into .compactWings")
            check(airDropPlugin.senderService.activeSession?.phase == .selectingRecipient, "Staged outgoing session must stay alive in .selectingRecipient when minimized")

            // 4. Clicking/hovering back onto the Island re-expands into .expandedCard
            noHoverDelayCoordinator.handleNotchClicked()
            check(noHoverDelayCoordinator.posture == .expandedCard, "Returning to minimized outgoing AirDrop should re-expand into .expandedCard")

            // 5. Clicking a recipient starts sending
            if let recipient = airDropPlugin.senderService.activeSession?.recipients.first {
                airDropPlugin.sendOutgoingToRecipient(recipient)
                check(airDropPlugin.senderService.activeSession?.phase == .sending(recipientName: recipient.displayName), "Clicking a recipient should transition outgoing session to .sending")
            } else {
                check(false, "Simulated outgoing drop should provide at least one recipient")
            }

            // 6. Cancelling outgoing session clears state and returns Island to .resting
            airDropPlugin.cancelOutgoingSession()
            check(airDropPlugin.senderService.activeSession == nil, "Cancelling outgoing session should clear activeSession")
            check(noHoverDelayCoordinator.posture == .resting, "Cancelling outgoing session should return Island to .resting")

            airDropPlugin.stop()
            print("  [PASS] testIncomingAndOutgoingAirDropStateMachine")
        }

        // WindowController drag proximity & pasteboard isolation test
        do {
            let coordinator = NotchStateCoordinator()
            let geometryMonitor = ScreenGeometryMonitor()
            let windowController = NotchWindowController(
                coordinator: coordinator,
                geometryMonitor: geometryMonitor,
                defaultExpandedContent: { AnyView(EmptyView()) }
            )
            var dragHoverState: Bool?
            windowController.onFileDragHoverChanged = { active in
                dragHoverState = active
            }

            // Stale items on NSPasteboard(name: .drag) from prior system sessions must be ignored on startup
            check(dragHoverState == nil, "Initial drag hover state must be idle (no false dropzone trigger)")

            windowController.close()
            print("  [PASS] testWindowControllerDragSessionIsolation")
        }

        // Notification parsers
        do {
            check(BannerTextCleaner.isTimeMarker("now"), "Time marker 'now'")
            check(BannerTextCleaner.isTimeMarker("nu"), "Time marker 'nu'")
            check(BannerTextCleaner.isTimeMarker("yesterday"), "Time marker 'yesterday'")
            check(BannerTextCleaner.isTimeMarker("gisteren"), "Time marker 'gisteren'")
            check(BannerTextCleaner.isTimeMarker("10m ago"), "Relative time marker '10m ago'")
            check(BannerTextCleaner.isTimeMarker("10m"), "Relative time marker '10m'")
            check(BannerTextCleaner.isTimeMarker("19m ago"), "Relative time marker '19m ago'")
            check(BannerTextCleaner.isTimeMarker("2h ago"), "Relative time marker '2h ago'")
            check(BannerTextCleaner.isTimeMarker("vor 10 Min"), "Relative time marker 'vor 10 Min'")
            check(BannerTextCleaner.isTimeMarker("il y a 5 min"), "Relative time marker 'il y a 5 min'")
            check(!BannerTextCleaner.isTimeMarker("Bob Niroomand"), "Normal name is not time marker")
            check(!BannerTextCleaner.isTimeMarker("team-stock-allocation-engineering"), "Channel is not time marker")

            let parsers = NotificationParserSet()

            let slackChannelRecord = DatabaseNotificationRecord(
                recID: 1,
                bundleID: "com.tinyspeck.slackmacgap",
                identifier: "E03S0LWNZUH|msg|C0481QZFTUM|1796647495.371119|1796646954.436869",
                threadIdentifier: "E03S0LWNZUH|msg|C0481QZFTUM",
                categoryIdentifier: "CATEGORY_648636724514100322",
                title: "bol",
                subtitle: "#team-stock-allocation-alerts",
                body: "Lydia van Dam: ah okay!",
                canReply: true
            )
            let slack = parsers.parse(slackChannelRecord)
            check(slack?.appName == "Slack", "Slack record should be recognised")
            check(slack?.bundleID == "com.tinyspeck.slackmacgap", "Slack bundleID preserved")
            check(slack?.sender == "Lydia van Dam", "Slack sender extracted from body prefix")
            check(slack?.channel == "#team-stock-allocation-alerts", "Slack channel preserved")
            check(slack?.body == "ah okay!", "Slack body stripped of sender prefix")
            check(slack?.headline == "Lydia van Dam · #team-stock-allocation-alerts", "Slack headline joins sender and channel")
            check(slack?.canReply == true, "Slack canReply comes from database record")
            check(slack?.threadKey == "slack|E03S0LWNZUH|msg|C0481QZFTUM", "Slack uses native threadIdentifier")
            check(
                slack?.deepLinkURL == URL(string: "slack://channel?team=E03S0LWNZUH&id=C0481QZFTUM&message=1796647495.371119&thread_ts=1796646954.436869"),
                "Slack deepLinkURL includes team, channel, message, and thread_ts"
            )

            let slackUnprefixedChannel = parsers.parse(DatabaseNotificationRecord(
                recID: 2,
                bundleID: "com.tinyspeck.slackmacgap",
                identifier: "E03S0LWNZUH|msg|C0CJ72PG1JQ|1796637905.105549",
                threadIdentifier: "E03S0LWNZUH|msg|C0CJ72PG1JQ",
                title: "bol",
                subtitle: "engineering",
                body: "Lydia van Dam: Build passed",
                canReply: true
            ))
            check(slackUnprefixedChannel?.channel == "#engineering", "Unprefixed Slack channel gets # prefix")
            check(
                slackUnprefixedChannel?.deepLinkURL == URL(string: "slack://channel?team=E03S0LWNZUH&id=C0CJ72PG1JQ&message=1796637905.105549"),
                "Slack deepLinkURL omits thread_ts when not present in req.iden"
            )

            let slackGroup = parsers.parse(DatabaseNotificationRecord(
                recID: 3,
                bundleID: "com.tinyspeck.slackmacgap",
                title: "acme",
                subtitle: "Alex Rivera, Jordan Lee",
                body: "Alex Rivera: Looking into it now"
            ))
            check(slackGroup?.sender == "Alex Rivera", "Group DM sender extracted")
            check(slackGroup?.channel == "Alex Rivera, Jordan Lee", "Group DM channel preserved")
            check(slackGroup?.body == "Looking into it now", "Group DM body extracted")

            let slack1on1 = parsers.parse(DatabaseNotificationRecord(
                recID: 4,
                bundleID: "com.tinyspeck.slackmacgap",
                title: "acme",
                subtitle: "Alex Rivera",
                body: "Alex Rivera: Looking into it now"
            ))
            check(slack1on1?.sender == "Alex Rivera", "1-on-1 DM sender extracted")
            check(slack1on1?.channel == nil, "1-on-1 DM has no channel")
            check(slack1on1?.headline == "Alex Rivera", "Headline is sender only")
            check(slack1on1?.subtext == "Looking into it now", "Subtext is message")

            let slackDirectNoColon = parsers.parse(DatabaseNotificationRecord(
                recID: 5,
                bundleID: "com.tinyspeck.slackmacgap",
                title: "bol",
                subtitle: "Guus Eijsvogels",
                body: "Hier lijkt wat mis te gaan"
            ))
            check(slackDirectNoColon?.sender == "Guus Eijsvogels", "Direct DM sender extracted without colon")
            check(slackDirectNoColon?.channel == nil, "Direct DM has no channel")
            check(slackDirectNoColon?.subtext == "Hier lijkt wat mis te gaan", "Direct DM subtext is message body")

            let teamsMessage = parsers.parse(DatabaseNotificationRecord(
                recID: 6,
                bundleID: "com.microsoft.teams2",
                categoryIdentifier: "actions:",
                title: "Dana",
                body: "See you at 3",
                canReply: true
            ))
            check(teamsMessage?.kind == .message && teamsMessage?.sender == "Dana" && teamsMessage?.channel == nil && teamsMessage?.body == "See you at 3" && teamsMessage?.canReply == true, "Teams DM record should parse as replyable message")

            let teamsChannelMessage = parsers.parse(DatabaseNotificationRecord(
                recID: 7,
                bundleID: "com.microsoft.teams2",
                categoryIdentifier: "actions:",
                title: "Dana",
                subtitle: "Engineering",
                body: "Standup starts now",
                canReply: true
            ))
            check(teamsChannelMessage?.kind == .message && teamsChannelMessage?.sender == "Dana" && teamsChannelMessage?.channel == "Engineering" && teamsChannelMessage?.body == "Standup starts now", "Teams channel record should parse channel and body")

            let teamsJoinOnly = parsers.parse(DatabaseNotificationRecord(
                recID: 8,
                bundleID: "com.microsoft.teams2",
                categoryIdentifier: "actions:Join,Message,",
                title: "Weekly Sync",
                body: "",
                canReply: false,
                categoryActions: [NotificationCategoryAction(id: "0", title: "Join", isTextInput: false)]
            ))
            check(teamsJoinOnly == nil, "Teams empty-body Join-only meeting alert is ignored")

            let email = parsers.parse(DatabaseNotificationRecord(
                recID: 9,
                bundleID: "com.microsoft.outlook",
                categoryIdentifier: "OLAlertsNotificationCategorydentifier",
                title: "Q4 notes",
                subtitle: "Dana Lee",
                body: "See attached",
                canReply: false
            ))
            check(email?.kind == .email && email?.sender == "Dana Lee", "Outlook record should parse as an email from the sender")
            check(email?.headline == "Dana Lee", "Email headline should be the sender only")
            check(email?.title == "Q4 notes", "Email title should be the subject")
            check(email?.body == "See attached", "Email body should be the preview")
            check(email?.canReply == false, "Outlook email is never replyable")

            let noPreview = parsers.parse(DatabaseNotificationRecord(
                recID: 10,
                bundleID: "com.microsoft.outlook",
                title: "Lunch?",
                subtitle: "Dana Lee"
            ))
            check(noPreview?.title == "Lunch?", "Email without preview carries subject in title")
            check(noPreview?.body == "", "Email without preview has empty body")

            let outlookReminder = parsers.parse(DatabaseNotificationRecord(
                recID: 11,
                bundleID: "com.microsoft.outlook",
                categoryIdentifier: "OLAlertsNotificationRemindersWithJoinCategoryIdentifier",
                title: "Weekly sync",
                subtitle: "Starts in 5 minutes",
                categoryActions: [NotificationCategoryAction(id: "OLAlertsNotificationSnoozeActionIdentifier", title: "Snooze", isTextInput: false)]
            ))
            check(outlookReminder == nil, "Outlook calendar reminders are ignored by category")

            let whatsAppGroup = parsers.parse(DatabaseNotificationRecord(
                recID: 12,
                bundleID: "net.whatsapp.whatsapp",
                categoryIdentifier: "message",
                title: "\u{200E}Sam Carter",
                subtitle: "Weekend Plans",
                body: "See you all at 7!",
                canReply: true
            ))
            check(whatsAppGroup?.appName == "WhatsApp", "WhatsApp parser recognizes WhatsApp record")
            check(whatsAppGroup?.sender == "Sam Carter", "WhatsApp group sender trimmed of U+200E")
            check(whatsAppGroup?.channel == "Weekend Plans", "WhatsApp group name extracted as channel")
            check(whatsAppGroup?.headline == "Sam Carter · Weekend Plans", "WhatsApp group headline combines sender and group")
            check(whatsAppGroup?.body == "See you all at 7!", "WhatsApp group message body extracted")
            check(whatsAppGroup?.canReply == true, "WhatsApp message inherits canReply from category")

            let whatsAppDirect = parsers.parse(DatabaseNotificationRecord(
                recID: 13,
                bundleID: "net.whatsapp.whatsapp",
                categoryIdentifier: "message",
                contentType: "UNNotificationContentTypeMessagingDirect",
                senderHandle: "+31 6 1234-5678",
                title: "Sam Carter",
                body: "Hey are you around?",
                canReply: true
            ))
            check(whatsAppDirect?.sender == "Sam Carter" && whatsAppDirect?.channel == nil && whatsAppDirect?.body == "Hey are you around?", "WhatsApp DM parsed cleanly")
            check(whatsAppDirect?.deepLinkURL == URL(string: "whatsapp://send?phone=31612345678"), "WhatsApp DM builds whatsapp://send?phone=... deepLinkURL")

            let whatsAppGroupWithHandle = parsers.parse(DatabaseNotificationRecord(
                recID: 1301,
                bundleID: "net.whatsapp.whatsapp",
                categoryIdentifier: "message",
                contentType: "UNNotificationContentTypeMessagingGroup",
                senderHandle: "+31612345678",
                title: "Sam Carter",
                subtitle: "Weekend Plans",
                body: "On my way",
                canReply: true
            ))
            check(whatsAppGroupWithHandle?.deepLinkURL == nil, "WhatsApp group chat does not build a 1-on-1 phone deep link")

            let whatsAppCall = parsers.parse(DatabaseNotificationRecord(
                recID: 14,
                bundleID: "net.whatsapp.whatsapp",
                categoryIdentifier: "incoming-voice-call",
                title: "Sam Carter",
                body: "Incoming voice call",
                canReply: false,
                categoryActions: [
                    NotificationCategoryAction(id: "accept-call", title: "Accept", isTextInput: false),
                    NotificationCategoryAction(id: "decline-call", title: "Decline", isTextInput: false)
                ]
            ))
            check(whatsAppCall?.kind == .incomingCall && whatsAppCall?.sender == "Sam Carter" && whatsAppCall?.canReply == false, "WhatsApp voice call category recognized as incomingCall")

            let whatsAppUpdate = parsers.parse(DatabaseNotificationRecord(
                recID: 15,
                bundleID: "net.whatsapp.whatsapp",
                identifier: "mac-app-updated",
                categoryIdentifier: "launch-app",
                title: "Updated to version 2.26.48.19"
            ))
            check(whatsAppUpdate == nil, "WhatsApp launch-app update alert is ignored")

            let unknownRecord = DatabaseNotificationRecord(
                recID: 16,
                bundleID: "com.apple.mail",
                title: "Eve",
                body: "Hello",
                canReply: true
            )
            check(parsers.parse(unknownRecord) == nil, "Unknown bundle IDs are not handled by app parsers")
            let genericMail = parsers.parseGeneric(unknownRecord)
            check(genericMail?.bundleID == "com.apple.mail" && genericMail?.sender == "Eve" && genericMail?.body == "Hello" && genericMail?.canReply == true, "Generic parser parses unknown bundle IDs cleanly")

            // Thread keys for conversation grouping
            let slackDMThread = parsers.parse(DatabaseNotificationRecord(recID: 17, bundleID: "com.tinyspeck.slackmacgap", title: "bol", subtitle: "Lydia van Dam", body: "Hey"))
            let slackChannelThread = parsers.parse(DatabaseNotificationRecord(recID: 18, bundleID: "com.tinyspeck.slackmacgap", title: "bol", subtitle: "engineering", body: "Bob: Build passed"))
            let whatsAppDMThread = parsers.parse(DatabaseNotificationRecord(recID: 19, bundleID: "net.whatsapp.whatsapp", categoryIdentifier: "message", title: "Alex", body: "Ping"))
            let whatsAppGroupThread = parsers.parse(DatabaseNotificationRecord(recID: 20, bundleID: "net.whatsapp.whatsapp", categoryIdentifier: "message", title: "Sam", subtitle: "Weekend Plans", body: "Hi!"))
            check(slackDMThread?.threadKey == "slack|dm|lydia van dam", "Slack DM threadKey groups by sender")
            check(slackChannelThread?.threadKey == "slack|channel|#engineering", "Slack channel threadKey groups by channel")
            check(whatsAppDMThread?.threadKey == "whatsapp|dm|alex", "WhatsApp DM threadKey groups by sender")
            check(whatsAppGroupThread?.threadKey == "whatsapp|channel|weekend plans", "WhatsApp group threadKey groups by group channel")
            check(whatsAppCall?.threadKey == nil, "Incoming call has nil threadKey")
            check(email?.threadKey == nil, "Outlook email has nil threadKey")

            print("  [PASS] testNotificationParsers")
        }

        // NotificationDatabaseMonitor SQLite & binary plist decoding test
        do {
            let tempDBURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("island-test-notif-\(UUID().uuidString).db")
            defer {
                try? FileManager.default.removeItem(at: tempDBURL)
                try? FileManager.default.removeItem(atPath: tempDBURL.path + "-wal")
                try? FileManager.default.removeItem(atPath: tempDBURL.path + "-shm")
            }

            var db: OpaquePointer?
            let openResult = sqlite3_open(tempDBURL.path, &db)
            check(openResult == SQLITE_OK && db != nil, "Temporary SQLite notification DB created")

            if let db {
                defer { sqlite3_close(db) }
                let schemaSQL = """
                    CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier TEXT);
                    CREATE TABLE categories (app_id INTEGER PRIMARY KEY, categories BLOB);
                    CREATE TABLE record (
                        rec_id INTEGER PRIMARY KEY,
                        app_id INTEGER,
                        uuid BLOB,
                        data BLOB,
                        request_date REAL,
                        request_last_date REAL,
                        delivered_date REAL,
                        presented INTEGER,
                        style INTEGER,
                        snooze_fire_date REAL
                    );
                    INSERT INTO app (app_id, identifier) VALUES (1, 'com.tinyspeck.slackmacgap');
                    INSERT INTO app (app_id, identifier) VALUES (2, 'com.microsoft.teams2');
                    INSERT INTO app (app_id, identifier) VALUES (3, 'net.whatsapp.whatsapp');
                    INSERT INTO app (app_id, identifier) VALUES (4, 'com.microsoft.outlook');
                    """
                check(sqlite3_exec(db, schemaSQL, nil, nil, nil) == SQLITE_OK, "SQLite fixture schema created")

                func insertCategories(appID: Int64, list: [[String: Any]]) {
                    let data = try! PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0)
                    var stmt: OpaquePointer?
                    sqlite3_prepare_v2(db, "INSERT INTO categories (app_id, categories) VALUES (?, ?);", -1, &stmt, nil)
                    sqlite3_bind_int64(stmt, 1, appID)
                    _ = data.withUnsafeBytes { bytes in
                        sqlite3_bind_blob(stmt, 2, bytes.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    }
                    sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }

                func insertRecord(recID: Int64, appID: Int64, bundleID: String, req: [String: Any], deliveredOffset: TimeInterval = 0) {
                    let plist: [String: Any] = [
                        "app": bundleID,
                        "date": Date().timeIntervalSinceReferenceDate + deliveredOffset,
                        "req": req
                    ]
                    let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
                    var uuidBytes = UUID().uuid
                    let uuidData = Data(bytes: &uuidBytes, count: MemoryLayout.size(ofValue: uuidBytes))
                    var stmt: OpaquePointer?
                    sqlite3_prepare_v2(db, "INSERT INTO record (rec_id, app_id, uuid, delivered_date, presented, style, data) VALUES (?, ?, ?, ?, 1, 1, ?);", -1, &stmt, nil)
                    sqlite3_bind_int64(stmt, 1, recID)
                    sqlite3_bind_int64(stmt, 2, appID)
                    _ = uuidData.withUnsafeBytes { bytes in
                        sqlite3_bind_blob(stmt, 3, bytes.baseAddress, Int32(uuidData.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    }
                    sqlite3_bind_double(stmt, 4, Date().timeIntervalSinceReferenceDate + deliveredOffset)
                    _ = data.withUnsafeBytes { bytes in
                        sqlite3_bind_blob(stmt, 5, bytes.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    }
                    sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }

                insertCategories(appID: 1, list: [
                    ["id": "CATEGORY_648636724514100322", "acts": [["id": "REPLY_ACTION", "ti": "Reply", "st": 1]]]
                ])
                insertCategories(appID: 2, list: [
                    ["id": "actions:", "acts": [["id": "textInput", "ti": "Reply", "st": 1]]]
                ])
                insertCategories(appID: 3, list: [
                    ["id": "message", "acts": [["id": "reply", "ti": "Reply", "st": 1]]],
                    ["id": "message-react-only", "acts": []]
                ])
                insertCategories(appID: 4, list: [
                    ["id": "OLAlertsNotificationCategorydentifier", "acts": [["id": "OLAlertsNotificationActionIdentifier", "ti": "Delete", "op": 0]]]
                ])

                // Pre-existing historical row should be skipped by startup watermark
                insertRecord(recID: 1, appID: 1, bundleID: "com.tinyspeck.slackmacgap", req: [
                    "iden": "E03S0LWNZUH|msg|C0481QZFTUM|100.1",
                    "cate": "CATEGORY_648636724514100322",
                    "titl": "bol",
                    "subt": "#general",
                    "body": "Old: should not replay"
                ])

                let monitor = NotificationDatabaseMonitor(databaseURL: tempDBURL)
                monitor.start()
                defer { monitor.stop() }
                check(monitor.fetchNewRecords().isEmpty, "Startup watermark prevents replaying pre-existing records")

                insertRecord(recID: 2, appID: 1, bundleID: "com.tinyspeck.slackmacgap", req: [
                    "iden": "E03S0LWNZUH|msg|C0481QZFTUM|1796647495.371119|1796646954.436869",
                    "thre": "E03S0LWNZUH|msg|C0481QZFTUM",
                    "cate": "CATEGORY_648636724514100322",
                    "titl": "bol",
                    "subt": "#team-stock-allocation-alerts",
                    "body": "Lydia van Dam: ah okay!"
                ])
                insertRecord(recID: 3, appID: 2, bundleID: "com.microsoft.teams2", req: [
                    "cate": "actions:",
                    "titl": "Bob Niroomand",
                    "subt": "Project Sync",
                    "body": "Align before standup?"
                ])
                let unccData = try! NSKeyedArchiver.archivedData(
                    withRootObject: TestCommunicationContext(senderHandle: "+31634387215", handleType: 2),
                    requiringSecureCoding: false
                )
                insertRecord(recID: 4, appID: 3, bundleID: "net.whatsapp.whatsapp", req: [
                    "cate": "message-react-only",
                    "unct": "UNNotificationContentTypeMessagingDirect",
                    "uncc": unccData,
                    "titl": "Alex",
                    "body": "Reacted 👍"
                ])
                insertRecord(recID: 5, appID: 4, bundleID: "com.microsoft.outlook", req: [
                    "cate": "OLAlertsNotificationCategorydentifier",
                    "titl": "Q4 Plan",
                    "subt": "Dana Lee",
                    "body": "Please review"
                ])

                let fetched = monitor.fetchNewRecords()
                check(fetched.count == 4, "Fetched 4 new records above watermark")
                if fetched.count == 4 {
                    check(fetched[0].recID == 2 && fetched[0].canReply == true, "Slack record resolves canReply=true from categories")
                    check(fetched[1].recID == 3 && fetched[1].canReply == true, "Teams record resolves canReply=true from categories")
                    check(fetched[2].recID == 4 && fetched[2].canReply == false, "WhatsApp message-react-only resolves canReply=false")
                    check(fetched[2].contentType == "UNNotificationContentTypeMessagingDirect", "WhatsApp record decodes req.unct")
                    check(fetched[2].senderHandle == "+31634387215", "WhatsApp record decodes sender phone handle from req.uncc")
                    check(fetched[3].recID == 5 && fetched[3].canReply == false, "Outlook record resolves canReply=false")
                }

                // Clearing Notification Center empties `record` and resets SQLite `rec_id` back to 1
                check(sqlite3_exec(db, "DELETE FROM record;", nil, nil, nil) == SQLITE_OK, "Cleared record table")
                insertRecord(recID: 1, appID: 4, bundleID: "com.microsoft.outlook", req: [
                    "cate": "OLAlertsNotificationCategorydentifier",
                    "titl": "Testing 123",
                    "subt": "Erencan Kanmaz",
                    "body": "Hello after clearing Notification Center"
                ], deliveredOffset: 5.0)
                let afterReset = monitor.fetchNewRecords()
                check(afterReset.count == 1 && afterReset[0].recID == 1 && afterReset[0].title == "Testing 123", "New notification with reused rec_id=1 after clearing DB is still emitted")

                let dumpText = monitor.dumpRecentRecords(limit: 5)
                check(dumpText.contains("Testing 123"), "DB dump renders recent record")
                check(dumpText.contains("Delete(Delete, textInput=false)") || dumpText.contains("OLAlertsNotificationActionIdentifier(Delete, textInput=false)"), "DB dump renders category actions")
            }

            print("  [PASS] testNotificationDatabaseMonitor")
        }

        // Notification bridge plugin
        do {
            let notificationDefaultsKeys = [
                "island.plugin.com.island.plugin.notifications.enabled",
                "island.notifications.slack",
                "island.notifications.teams",
                "island.notifications.outlook",
                "island.notifications.whatsapp",
                "island.notifications.hideBanner.slack",
                "island.notifications.hideBanner.teams",
                "island.notifications.hideBanner.outlook",
                "island.notifications.hideBanner.whatsapp",
                "island.notifications.otherApps",
                "island.notifications.messageDuration",
                "island.notifications.maxWingWidth",
                "island.notifications.keepUntilDismissed"
            ]
            for key in notificationDefaultsKeys {
                UserDefaults.standard.removeObject(forKey: key)
            }
            defer {
                for key in notificationDefaultsKeys {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }

            var openedURLs: [URL] = []
            let dummyDBURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("island-unused-test-\(UUID().uuidString).db")
            let coordinator = NotchStateCoordinator()
            let plugin = NotificationBridgePlugin(
                dbMonitor: NotificationDatabaseMonitor(databaseURL: dummyDBURL),
                fullDiskAccess: FullDiskAccessManager(databaseURL: dummyDBURL),
                openURLHandler: { url in
                    openedURLs.append(url)
                    return true
                }
            )
            plugin.slackEnabled = true
            plugin.teamsEnabled = true
            plugin.whatsAppEnabled = true
            plugin.otherAppsEnabled = false
            plugin.start(coordinator: coordinator)

            var nextRecID: Int64 = 1
            func makeRecord(
                bundleID: String,
                identifier: String? = nil,
                threadIdentifier: String? = nil,
                categoryIdentifier: String? = nil,
                title: String? = nil,
                subtitle: String? = nil,
                body: String? = nil,
                canReply: Bool = false
            ) -> DatabaseNotificationRecord {
                defer { nextRecID += 1 }
                return DatabaseNotificationRecord(
                    recID: nextRecID,
                    bundleID: bundleID,
                    identifier: identifier,
                    threadIdentifier: threadIdentifier,
                    categoryIdentifier: categoryIdentifier,
                    title: title,
                    subtitle: subtitle,
                    body: body,
                    canReply: canReply
                )
            }

            var accepted = false
            let callRecord = makeRecord(
                bundleID: "net.whatsapp.whatsapp",
                categoryIdentifier: "incoming-voice-call",
                title: "Bob",
                body: "Incoming voice call"
            )
            let callActions = BannerActions(
                isBannerAlive: { true },
                acceptCall: { accepted = true; return true },
                declineCall: { true }
            )
            plugin.handle(records: [callRecord], actionsProvider: { _ in callActions })
            check(coordinator.persistentActivity?.pluginID == plugin.id, "WhatsApp call should publish an activity")
            check(coordinator.persistentActivity?.priority == .critical, "Calls should be critical priority")

            plugin.handle(records: [
                makeRecord(bundleID: "com.tinyspeck.slackmacgap", title: "bol", subtitle: "Alice", body: "hi")
            ], actionsProvider: { _ in BannerActions() })
            check(coordinator.persistentActivity?.priority == .critical, "A message must not replace an active call")

            plugin.acceptCurrent()
            check(accepted, "Accept should invoke acceptCall action")
            check(coordinator.persistentActivity == nil, "Activity should clear after accepting")

            plugin.slackEnabled = false
            plugin.handle(records: [
                makeRecord(bundleID: "com.tinyspeck.slackmacgap", title: "bol", subtitle: "Zed", body: "ignored")
            ], actionsProvider: { _ in BannerActions() })
            check(coordinator.persistentActivity == nil, "Disabled app should not publish")
            plugin.slackEnabled = true

            var hideCalls = 0
            plugin.hideOutlookBanner = true
            let outlookRec1 = makeRecord(bundleID: "com.microsoft.outlook", title: "S", subtitle: "Dana", body: "P")
            plugin.handle(records: [outlookRec1], actionsProvider: { _ in
                BannerActions(hideBanner: { hideCalls += 1 })
            })
            check(hideCalls == 1, "Banner should be hidden once when hide option is enabled")
            plugin.hideOutlookBanner = false
            let outlookRec2 = makeRecord(bundleID: "com.microsoft.outlook", title: "S2", subtitle: "Dana", body: "P2")
            plugin.handle(records: [outlookRec2], actionsProvider: { _ in
                BannerActions(hideBanner: { hideCalls += 1 })
            })
            check(hideCalls == 1, "Banner must not be hidden when hide option is disabled")
            plugin.dismissCurrent()

            // Duplicate recID must not be processed or hidden again
            plugin.hideOutlookBanner = true
            plugin.handle(records: [outlookRec2], actionsProvider: { _ in
                BannerActions(hideBanner: { hideCalls += 1 })
            })
            check(hideCalls == 1, "Duplicate recID must not be dismissed or presented again")
            check(coordinator.persistentActivity == nil, "Duplicate recID must not publish")
            plugin.hideOutlookBanner = false

            plugin.outlookEnabled = false
            plugin.handle(records: [
                makeRecord(bundleID: "com.microsoft.outlook", title: "Subject", subtitle: "Dana", body: "Preview")
            ], actionsProvider: { _ in BannerActions() })
            check(coordinator.persistentActivity == nil, "Disabled Outlook should not publish")
            plugin.outlookEnabled = true
            plugin.handle(records: [
                makeRecord(bundleID: "com.microsoft.outlook", title: "Subject", subtitle: "Dana", body: "Preview")
            ], actionsProvider: { _ in BannerActions() })
            check(coordinator.persistentActivity?.priority == .high, "Outlook email should publish with high priority")
            plugin.dismissCurrent()

            // openCurrent prefers deepLinkURL without needing pressBanner
            var pressBannerCalls = 0
            let deepLinkSlack = makeRecord(
                bundleID: "com.tinyspeck.slackmacgap",
                identifier: "E03S0LWNZUH|msg|C0481QZFTUM|1796647495.371119|1796646954.436869",
                threadIdentifier: "E03S0LWNZUH|msg|C0481QZFTUM",
                title: "bol",
                subtitle: "#team-stock-allocation-alerts",
                body: "Lydia van Dam: Check this",
                canReply: true
            )
            plugin.handle(records: [deepLinkSlack], actionsProvider: { _ in
                BannerActions(pressBanner: { pressBannerCalls += 1; return false })
            })
            plugin.openCurrent()
            check(
                openedURLs == [URL(string: "slack://channel?team=E03S0LWNZUH&id=C0481QZFTUM&message=1796647495.371119&thread_ts=1796646954.436869")!],
                "openCurrent opens Slack deepLinkURL directly"
            )
            check(pressBannerCalls == 0, "openCurrent skips AX pressBanner when deepLinkURL succeeds")
            check(coordinator.persistentActivity == nil, "openCurrent dismisses current notification")

            let deepLinkWhatsApp = DatabaseNotificationRecord(
                recID: nextRecID,
                bundleID: "net.whatsapp.whatsapp",
                categoryIdentifier: "message",
                contentType: "UNNotificationContentTypeMessagingDirect",
                senderHandle: "+31634387215",
                title: "Aylin",
                body: "Hi!",
                canReply: true
            )
            nextRecID += 1
            plugin.handle(records: [deepLinkWhatsApp], actionsProvider: { _ in
                BannerActions(pressBanner: { pressBannerCalls += 1; return false })
            })
            plugin.openCurrent()
            check(
                openedURLs.last == URL(string: "whatsapp://send?phone=31634387215"),
                "openCurrent opens WhatsApp DM deepLinkURL directly"
            )
            check(pressBannerCalls == 0, "openCurrent skips AX pressBanner for WhatsApp DM deepLinkURL")

            let emailNotif = IslandNotification(appName: "Microsoft Outlook", kind: .email, sender: "Sarah Connor", title: "Q4 planning", channel: nil, body: "See attached")
            let computedWidth = NotificationBridgePlugin.messageWingWidth(for: emailNotif, maxAllowedWidth: 185)
            check(computedWidth >= 70 && computedWidth <= 185, "Message wing width should fit content and clamp to max")

            let cappedWidth = NotificationBridgePlugin.messageWingWidth(for: emailNotif, maxAllowedWidth: 100)
            check(cappedWidth <= 100, "Message wing width respects custom max limit")

            plugin.maxWingWidth = 210
            check(plugin.maxWingWidth == 210, "Max wing width update")

            check(plugin.messageDuration >= 2.0 && plugin.messageDuration <= 10.0, "Message duration is within valid bounds")
            plugin.messageDuration = 6.5
            check(UserDefaults.standard.double(forKey: "island.notifications.messageDuration") == 6.5, "Message duration persists to UserDefaults")

            plugin.triggerWidthPreview(isEditing: true)
            check(plugin.isCalibratingWidth == true, "Trigger width preview should enter calibrating state")
            check(coordinator.persistentActivity != nil, "Width preview should publish activity")
            check(coordinator.persistentActivity?.wingSizes.rightWidth == 210, "Right wing width should match calibrating width")
            plugin.triggerWidthPreview(isEditing: false)
            check(plugin.isCalibratingWidth == false, "Stopping width preview resets calibrating state")
            plugin.dismissCurrent()

            // Test inline reply lifecycle
            var beginReplyCalled = false
            var cancelReplyCalled = false
            var replySentText: String?
            let replyableRecord = makeRecord(
                bundleID: "com.tinyspeck.slackmacgap",
                title: "bol",
                subtitle: "Alex",
                body: "Can you review this?",
                canReply: true
            )
            let replyActions = BannerActions(
                isBannerAlive: { true },
                beginReply: {
                    beginReplyCalled = true
                    return true
                },
                cancelReply: {
                    cancelReplyCalled = true
                },
                sendReply: { text in
                    replySentText = text
                    return true
                }
            )
            plugin.handle(records: [replyableRecord], actionsProvider: { _ in replyActions })
            check(coordinator.persistentActivity != nil, "Replyable record should publish persistent activity")

            // Begin reply
            plugin.beginReply()
            check(plugin.isReplying == true, "beginReply sets isReplying to true")
            check(coordinator.isTextInputActive == true, "beginReply activates isTextInputActive on coordinator")
            check(beginReplyCalled == true, "beginReply invokes actions.beginReply closure")

            // Hover exit should NOT collapse while isTextInputActive is true
            coordinator.handleHoverExited()
            check(coordinator.posture == .expandedCard, "Expanded card remains open when hover exits during text input")

            // Cancel reply
            plugin.cancelReply()
            check(plugin.isReplying == false, "cancelReply sets isReplying to false")
            check(coordinator.isTextInputActive == false, "cancelReply deactivates isTextInputActive on coordinator")
            check(cancelReplyCalled == true, "cancelReply invokes actions.cancelReply cleanup closure")

            // Begin reply again and submit
            plugin.beginReply()
            plugin.replyDraft = "  LGTM!  "
            plugin.submitReply()
            check(replySentText == "LGTM!", "submitReply trims and delivers reply text")
            check(plugin.isReplying == false, "submitReply resets isReplying to false")
            check(coordinator.isTextInputActive == false, "submitReply resets isTextInputActive to false")
            check(coordinator.persistentActivity == nil, "submitReply dismisses current active notification")

            // Failed submitReply preserves draft, keeps reply composer open, and does not dismiss notification
            var shouldFailReply = true
            let failingReplyRecord = makeRecord(
                bundleID: "com.tinyspeck.slackmacgap",
                title: "bol",
                subtitle: "Guus",
                body: "Focus on MWHR?",
                canReply: true
            )
            plugin.handle(records: [failingReplyRecord], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true }, sendReply: { _ in !shouldFailReply })
            })
            plugin.beginReply()
            plugin.replyDraft = "Ja prima!"
            plugin.submitReply()
            check(plugin.isReplying == true, "Failed submitReply preserves isReplying == true")
            check(plugin.replyDraft == "Ja prima!", "Failed submitReply preserves typed replyDraft")
            check(plugin.isSendingReply == false, "Failed submitReply resets isSendingReply")
            check(coordinator.isTextInputActive == true, "Failed submitReply restores isTextInputActive == true")
            check(coordinator.persistentActivity != nil, "Failed submitReply does not dismiss active notification")
            shouldFailReply = false
            plugin.submitReply()
            check(plugin.isReplying == false && coordinator.persistentActivity == nil, "Retry after failed submitReply succeeds and dismisses")

            // Simulated Teams message publishes message activity
            plugin.simulateTeamsMessage()
            check(coordinator.persistentActivity != nil && coordinator.persistentActivity?.priority == .high, "simulateTeamsMessage publishes message notification")
            plugin.dismissCurrent()

            // Dismissing mid-reply invokes cancelReply cleanup
            var dismissCancelCount = 0
            let dismissMidReplyRecord = makeRecord(
                bundleID: "com.tinyspeck.slackmacgap",
                title: "bol",
                subtitle: "Alex",
                body: "Ping",
                canReply: true
            )
            plugin.handle(records: [dismissMidReplyRecord], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true }, cancelReply: { dismissCancelCount += 1 })
            })
            plugin.beginReply()
            plugin.dismissCurrent()
            check(dismissCancelCount == 1, "dismissCurrent while replying invokes actions.cancelReply cleanup")

            // Test keepUntilDismissed history & swipe navigation
            check(plugin.keepUntilDismissed == false, "keepUntilDismissed defaults to false")
            plugin.keepUntilDismissed = true
            check(UserDefaults.standard.bool(forKey: "island.notifications.keepUntilDismissed") == true, "keepUntilDismissed persists to UserDefaults")

            var firstBannerAlive = true
            let olderRecord = makeRecord(
                bundleID: "com.tinyspeck.slackmacgap",
                title: "bol",
                subtitle: "Lydia",
                body: "Nice, ik ga er morgen even doorheen.",
                canReply: true
            )
            let newerRecord = makeRecord(
                bundleID: "net.whatsapp.whatsapp",
                categoryIdentifier: "message",
                title: "Sam",
                body: "Are we still on for 7?",
                canReply: true
            )
            plugin.handle(records: [olderRecord], actionsProvider: { _ in
                BannerActions(isBannerAlive: { firstBannerAlive })
            })
            plugin.handle(records: [newerRecord], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true })
            })
            check(plugin.history.count == 2, "keepUntilDismissed retains both incoming notifications in history")
            check(coordinator.keptNotificationCount == 2, "Coordinator reflects keptNotificationCount == 2")
            check(coordinator.notificationHistoryState == NotchNotificationHistoryState(totalCount: 2, selectedIndex: 0, isBrowsing: false, isReplying: false), "Coordinator notificationHistoryState reflects non-browsing kept count")
            check(plugin.history.first?.notification.appName == "WhatsApp", "Newest notification is at index 0")

            // Simulate toast expiry (banner gone from screen)
            firstBannerAlive = false
            let olderEntry = plugin.history[1]
            check(plugin.canReply(to: olderEntry.notification, entryID: olderEntry.id) == false, "Expired banner cannot inline-reply")
            let newerEntry = plugin.history[0]
            check(plugin.canReply(to: newerEntry.notification, entryID: newerEntry.id) == true, "Live banner can still inline-reply")

            // Swipe down while viewing expanded card opens history
            coordinator.clearPersistentActivity(pluginID: plugin.id, forceCollapseHover: false)
            coordinator.handleNotchClicked()
            coordinator.handleExpandedSwipe(.down)
            check(plugin.isBrowsingHistory == true, "Swiping down in expanded card opens kept notification history")
            check(plugin.selectedHistoryIndex == 0, "History opens at newest notification (index 0)")

            // Swiping left cycles to older notification; swiping down does not cycle further
            coordinator.handleExpandedSwipe(.down)
            check(plugin.selectedHistoryIndex == 0, "Swiping down while browsing history does not advance")
            coordinator.handleExpandedSwipe(.left)
            check(plugin.selectedHistoryIndex == 1, "Swiping left moves to older notification (index 1)")
            check(coordinator.notificationHistoryState == NotchNotificationHistoryState(totalCount: 2, selectedIndex: 1, isBrowsing: true, isReplying: false), "Coordinator notificationHistoryState updates selectedIndex and isBrowsing")

            // Reply lock blocks swipe navigation and updates notificationHistoryState.isReplying
            plugin.beginReply()
            check(coordinator.notificationHistoryState.isReplying == true, "Coordinator notificationHistoryState reflects active reply")
            coordinator.handleExpandedSwipe(.right)
            check(plugin.selectedHistoryIndex == 1, "Swiping is locked while typing a reply")
            plugin.cancelReply()
            check(coordinator.notificationHistoryState.isReplying == false, "Coordinator notificationHistoryState clears isReplying after cancelReply")

            // Coordinator top-ear history actions mirror open/next/previous/close/clearAll
            coordinator.notificationHistoryActions?.previous()
            check(plugin.selectedHistoryIndex == 0, "notificationHistoryActions.previous moves to newer notification")
            coordinator.notificationHistoryActions?.next()
            check(plugin.selectedHistoryIndex == 1, "notificationHistoryActions.next moves to older notification")
            coordinator.notificationHistoryActions?.close()
            check(plugin.isBrowsingHistory == false && coordinator.notificationHistoryState.isBrowsing == false, "notificationHistoryActions.close closes history drawer")
            coordinator.notificationHistoryActions?.open()
            check(plugin.isBrowsingHistory == true && plugin.selectedHistoryIndex == 0, "notificationHistoryActions.open reopens history at index 0")
            coordinator.handleExpandedSwipe(.left)
            check(plugin.selectedHistoryIndex == 1, "Moved to index 1 via swipe")

            // Swiping right returns to newer notification and stays at index 0
            coordinator.handleExpandedSwipe(.right)
            check(plugin.selectedHistoryIndex == 0, "Swiping right returns to newer notification (index 0)")
            coordinator.handleExpandedSwipe(.right)
            check(plugin.isBrowsingHistory == true && plugin.selectedHistoryIndex == 0, "Swiping right at index 0 stays in history")

            // Swiping up from any index immediately closes history back to default card
            coordinator.handleExpandedSwipe(.left)
            check(plugin.selectedHistoryIndex == 1, "Moved back to index 1")
            coordinator.handleExpandedSwipe(.up)
            check(plugin.isBrowsingHistory == false, "Swiping up from index 1 immediately closes history drawer")
            check(plugin.history.count == 2, "Closing history drawer preserves kept notifications")

            // Moving cursor away (hover exit) closes history drawer and collapses posture (never trapped open)
            coordinator.handleExpandedSwipe(.down)
            check(plugin.isBrowsingHistory == true && coordinator.posture == .expandedCard, "History opened in expanded posture")
            coordinator.handleHoverExited()
            check(plugin.isBrowsingHistory == false, "Hover exit closes history drawer")
            check(coordinator.posture == .resting, "Hover exit collapses expanded card to resting")
            check(plugin.history.count == 2, "Hover exit preserves kept notifications")
            coordinator.handleNotchClicked()

            // Dismissing while browsing removes only the dismissed notification and advances
            plugin.openHistory(at: 0)
            plugin.dismissCurrent()
            check(plugin.history.count == 1, "Dismissing removes only the dismissed notification")
            check(plugin.history[0].notification.sender == "Lydia", "Remaining notification stays in history")
            check(plugin.isBrowsingHistory == true, "Dismissing advances to remaining kept notification")

            plugin.clearAllHistory()
            check(plugin.history.isEmpty, "clearAllHistory empties kept notifications")
            check(coordinator.keptNotificationCount == 0, "Coordinator badge count resets to 0")

            // Test thread grouping across consecutive DMs and group messages
            var waMsg1Sent: String?
            var waMsg2Sent: String?
            let waDM1 = makeRecord(bundleID: "net.whatsapp.whatsapp", categoryIdentifier: "message", title: "Alexandre", body: "Boulderen?", canReply: true)
            let slackGroup1 = makeRecord(bundleID: "com.tinyspeck.slackmacgap", threadIdentifier: "E1|msg|C1", title: "bol", subtitle: "dev", body: "Lydia: Checking PR", canReply: true)
            let waDM2 = makeRecord(bundleID: "net.whatsapp.whatsapp", categoryIdentifier: "message", title: "Alexandre", body: "18:30?", canReply: true)
            let slackGroup2 = makeRecord(bundleID: "com.tinyspeck.slackmacgap", threadIdentifier: "E1|msg|C1", title: "bol", subtitle: "dev", body: "Bob: Looks good!", canReply: true)

            plugin.handle(records: [waDM1], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true }, sendReply: { text in waMsg1Sent = text; return true })
            })
            plugin.handle(records: [slackGroup1], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true })
            })
            check(plugin.history.count == 2, "Two distinct conversations create 2 thread entries")
            check(plugin.history[0].notification.channel == "#dev", "Newest conversation is Slack #dev at index 0")

            // A second DM from Alexandre merges into the existing WhatsApp DM thread and moves it to top
            plugin.handle(records: [waDM2], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true }, sendReply: { text in waMsg2Sent = text; return true })
            })
            check(plugin.history.count == 2, "Second WhatsApp DM from same sender merges into existing thread")
            check(plugin.history[0].notification.sender == "Alexandre", "Updated WhatsApp DM thread moves to index 0")
            check(plugin.history[0].messages.map(\.body) == ["Boulderen?", "18:30?"], "Merged DM thread preserves chronological message bodies")

            // A second message from a different sender in Slack #dev merges into the #dev thread
            plugin.handle(records: [slackGroup2], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true })
            })
            check(plugin.history.count == 2, "Different sender in same Slack channel merges into #dev thread")
            check(plugin.history[0].messages.map { "\($0.sender): \($0.body)" } == [
                "Lydia: Checking PR",
                "Bob: Looks good!"
            ], "Merged channel thread preserves sender + body per message")

            // Preserving active reply draft when a third message arrives in the same thread
            plugin.beginReply()
            plugin.replyDraft = "Omw!"
            var slackMsg3Sent: String?
            let slackGroup3 = makeRecord(bundleID: "com.tinyspeck.slackmacgap", threadIdentifier: "E1|msg|C1", title: "bol", subtitle: "dev", body: "Lydia: Merging now", canReply: true)
            plugin.handle(records: [slackGroup3], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true }, sendReply: { text in slackMsg3Sent = text; return true })
            })
            check(plugin.isReplying == true, "Incoming message in active reply thread preserves isReplying")
            check(plugin.replyDraft == "Omw!", "Incoming message in active reply thread preserves replyDraft")
            check(plugin.history[0].messages.count == 3, "Third message appended to thread while replying")

            plugin.submitReply()
            check(slackMsg3Sent == "Omw!", "submitReply uses latest live banner in the grouped thread")
            check(waMsg1Sent == nil && waMsg2Sent == nil, "Other threads' banners were not invoked")

            // Cancel reply after preserveReply still allows hover exit to collapse posture
            let slackGroup4 = makeRecord(bundleID: "com.tinyspeck.slackmacgap", threadIdentifier: "E1|msg|C1", title: "bol", subtitle: "dev", body: "Bob: Still checking?", canReply: true)
            let slackGroup5 = makeRecord(bundleID: "com.tinyspeck.slackmacgap", threadIdentifier: "E1|msg|C1", title: "bol", subtitle: "dev", body: "Lydia: Yes, almost done", canReply: true)
            plugin.handle(records: [slackGroup4], actionsProvider: { _ in BannerActions(isBannerAlive: { true }) })
            plugin.beginReply()
            plugin.handle(records: [slackGroup5], actionsProvider: { _ in BannerActions(isBannerAlive: { true }) })
            plugin.cancelReply()
            coordinator.handleHoverExited()
            check(coordinator.posture == .compactWings, "After cancelReply, hover exit returns posture from expandedCard to compactWings")

            // Disabling keepUntilDismissed clears history so collapsing active and re-enabling does not resurrect old items
            plugin.keepUntilDismissed = false
            check(plugin.history.isEmpty, "Disabling keepUntilDismissed clears kept history")
            coordinator.handleNotchClicked()
            coordinator.handleExpandedSwipe(.up)
            plugin.keepUntilDismissed = true
            check(plugin.history.isEmpty, "Re-enabling keepUntilDismissed after toast collapse does not resurrect cleared notifications")

            // Swiping down while an incoming call is active must not overwrite the call with history
            let keptMsg = makeRecord(bundleID: "com.tinyspeck.slackmacgap", title: "bol", subtitle: "Lydia", body: "Kept message", canReply: true)
            plugin.handle(records: [keptMsg], actionsProvider: { _ in BannerActions(isBannerAlive: { true }) })
            coordinator.handleNotchClicked()
            coordinator.handleExpandedSwipe(.up)
            let incomingCallRecord = makeRecord(bundleID: "net.whatsapp.whatsapp", categoryIdentifier: "incoming-voice-call", title: "Sam", body: "Incoming voice call")
            plugin.handle(records: [incomingCallRecord], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true }, acceptCall: { true }, declineCall: { true })
            })
            coordinator.handleExpandedSwipe(.down)
            check(plugin.isBrowsingHistory == false, "Swiping down during an incoming call does not open history")
            check(coordinator.persistentActivity?.priority == .critical, "Incoming call remains active after swipe down")
            plugin.declineCurrent()

            // Swiping down during another plugin's critical activity must not overwrite it
            let criticalOther = NotchActivityPayload(
                id: "airdrop-critical",
                pluginID: "com.island.plugin.airdrop",
                priority: .critical,
                posture: .expandedCard,
                wingSizes: NotchWingSizes(leftWidth: 34, rightWidth: 34),
                compactLeadingView: AnyView(EmptyView()),
                compactTrailingView: AnyView(EmptyView()),
                expandedView: AnyView(EmptyView())
            )
            coordinator.publishPersistentActivity(criticalOther)
            coordinator.handleExpandedSwipe(.down)
            check(plugin.isBrowsingHistory == false, "Swiping down during another plugin's critical activity does not open history")
            check(coordinator.persistentActivity?.pluginID == "com.island.plugin.airdrop", "Critical activity from another plugin remains active")
            coordinator.clearPersistentActivity(pluginID: "com.island.plugin.airdrop", forceCollapseHover: false)

            // canReply returns false when no live banner exists for the notification/entry
            let orphanNotification = IslandNotification(appName: "Slack", kind: .message, sender: "Lydia", body: "Hi", canReply: true)
            check(plugin.canReply(to: orphanNotification, entryID: "non-existent") == false, "canReply returns false when no live banner is tracked")

            // Stopping plugin mid-reply clears reply state and text input lock
            let replyBeforeStop = makeRecord(bundleID: "com.tinyspeck.slackmacgap", title: "bol", subtitle: "Lydia", body: "Stopping mid-reply", canReply: true)
            plugin.handle(records: [replyBeforeStop], actionsProvider: { _ in BannerActions(isBannerAlive: { true }) })
            plugin.beginReply()
            plugin.replyDraft = "Draft"
            check(coordinator.isTextInputActive == true && plugin.isReplying == true, "Reply state active before stop()")
            plugin.stop()
            check(plugin.isReplying == false && plugin.replyDraft.isEmpty && coordinator.isTextInputActive == false, "stop() clears active reply state and text input lock")

            print("  [PASS] testNotificationBridgePlugin")
        }

        // 8. Test Now Playing Track Change Animation Models, Directions, and Settings
        do {
            let trackA = NowPlayingTrack(title: "Track 1", artist: "Artist A")
            let trackB = NowPlayingTrack(title: "Track 1", artist: "Artist B")
            let trackC = NowPlayingTrack(title: "Track 2", artist: "Artist A")

            check(trackA.trackIdentity != trackB.trackIdentity, "Different artists must have distinct track identities")
            check(trackA.trackIdentity != trackC.trackIdentity, "Different titles must have distinct track identities")
            check(trackA.trackIdentity == "\(trackA.title)///\(trackA.artist)", "Identity format check")

            let mediaService = MediaRemoteStreamService()
            check(mediaService.latestTrackChange == nil, "Initial latestTrackChange should be nil")

            mediaService.setSimulatedTrack(trackA)
            check(mediaService.latestTrackChange == nil, "First simulated track load should not emit track change event")

            mediaService.setSimulatedTrack(trackB, direction: .forward)
            check(mediaService.latestTrackChange?.title == "Track 1", "Track change title should match")
            check(mediaService.latestTrackChange?.artist == "Artist B", "Track change artist should match")
            check(mediaService.latestTrackChange?.direction == .forward, "Forward direction should match")

            mediaService.sendCommand(.previousTrack)
            mediaService.setSimulatedTrack(trackC)
            check(mediaService.latestTrackChange?.direction == .backward, "Track change after previousTrack command should infer backward direction")

            let nowPlayingDefaultsKeys = [
                "island.plugin.com.island.plugin.nowplaying.enabled",
                "island.nowplaying.showWhenPaused",
                "island.nowplaying.themeStyle",
                "island.nowplaying.disableWaveform",
                "island.nowplaying.hideSourceActive",
                "island.nowplaying.auxAction",
                "island.nowplaying.waveformIntensity",
                "island.nowplaying.showTrackInfoOnChange",
                "island.nowplaying.trackInfoDuration"
            ]
            for key in nowPlayingDefaultsKeys {
                UserDefaults.standard.removeObject(forKey: key)
            }
            defer {
                for key in nowPlayingDefaultsKeys {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }

            let plugin = NowPlayingPlugin()
            check(plugin.showTrackInfoOnChange == true, "showTrackInfoOnChange should default to true")
            check(plugin.trackInfoDisplayDuration == 2.5, "trackInfoDisplayDuration should default to 2.5 seconds")
            check(plugin.waveformIntensity == .medium, "waveformIntensity should default to .medium")

            plugin.waveformIntensity = .calm
            check(plugin.waveformIntensity == .calm, "waveformIntensity update to .calm")
            plugin.waveformIntensity = .intense
            check(plugin.waveformIntensity == .intense, "waveformIntensity update to .intense")

            // Verify AudioWaveformView initializes across all intensities playing and paused
            for intensity in WaveformIntensity.allCases {
                let wavePlaying = AudioWaveformView(isPlaying: true, tintColor: .accentColor, intensity: intensity)
                _ = wavePlaying.body
                let wavePaused = AudioWaveformView(isPlaying: false, tintColor: .accentColor, intensity: intensity)
                _ = wavePaused.body
            }

            plugin.trackInfoDisplayDuration = 4.5
            check(plugin.trackInfoDisplayDuration == 4.5, "trackInfoDisplayDuration update")

            let coordinator = NotchStateCoordinator()
            plugin.start(coordinator: coordinator)

            plugin.simulateNextTrack()
            check(coordinator.persistentActivity != nil, "Persistent activity should be published for simulated track")
            check(coordinator.persistentActivity?.wingSizes.leftWidth ?? 0 > 34, "Left wing should expand to reveal track info")
            check(plugin.mediaService.latestTrackChange?.direction == .forward, "simulateNextTrack direction should be forward")

            plugin.simulatePreviousTrack()
            check(coordinator.persistentActivity?.wingSizes.leftWidth ?? 0 > 34, "Left wing should remain expanded on previous track")
            check(plugin.mediaService.latestTrackChange?.direction == .backward, "simulatePreviousTrack direction should be backward")

            plugin.showTrackInfoOnChange = false
            plugin.clearSimulatedTrack()
            plugin.simulateTrack()
            check(coordinator.persistentActivity?.wingSizes.leftWidth == 34, "Left wing should stay standard 34 width when track info reveal is disabled")

            // Expanded swipe gestures control Next / Previous track when swipeToSkipMediaEnabled is true
            let previousSwipeToSkip = UserDefaults.standard.object(forKey: "island.gestures.swipeToSkip")
            coordinator.handleNotchClicked()
            coordinator.swipeToSkipMediaEnabled = true
            coordinator.handleExpandedSwipe(.left)
            check(plugin.mediaService.lastNavCommand == .nextTrack, "Swiping left on expanded Now Playing sends nextTrack")
            check(plugin.mediaService.latestNavigationPulse?.direction == .forward, "Swiping left emits forward navigation pulse")
            coordinator.handleExpandedSwipe(.right)
            check(plugin.mediaService.lastNavCommand == .previousTrack, "Swiping right on expanded Now Playing sends previousTrack")
            check(plugin.mediaService.latestNavigationPulse?.direction == .backward, "Swiping right emits backward navigation pulse")

            let expandedCard = NowPlayingExpandedCardView(
                mediaService: plugin.mediaService,
                themeStyle: plugin.themeStyle,
                auxiliaryAction: plugin.auxiliaryAction,
                waveformIntensity: plugin.waveformIntensity
            )
            _ = expandedCard.body

            coordinator.swipeToSkipMediaEnabled = false
            plugin.simulateTrack()
            coordinator.handleExpandedSwipe(.left)
            check(plugin.mediaService.currentTrack?.elapsedTime == 122, "Swipe left does not skip track when swipeToSkipMediaEnabled is false")
            if let previousSwipeToSkip {
                UserDefaults.standard.set(previousSwipeToSkip, forKey: "island.gestures.swipeToSkip")
            } else {
                UserDefaults.standard.removeObject(forKey: "island.gestures.swipeToSkip")
            }
            coordinator.handleHoverExited()

            // Verify swipe routing when both NowPlayingPlugin and NotificationBridgePlugin are active
            let unusedDBURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("island-unused-swipe-\(UUID().uuidString).db")
            let notifPlugin = NotificationBridgePlugin(
                dbMonitor: NotificationDatabaseMonitor(databaseURL: unusedDBURL),
                fullDiskAccess: FullDiskAccessManager(databaseURL: unusedDBURL)
            )
            notifPlugin.start(coordinator: coordinator)
            notifPlugin.keepUntilDismissed = true
            let savedRecord = DatabaseNotificationRecord(
                recID: 999,
                bundleID: "com.tinyspeck.slackmacgap",
                title: "bol",
                subtitle: "Lydia",
                body: "Saved for later",
                canReply: true
            )
            notifPlugin.handle(records: [savedRecord], actionsProvider: { _ in
                BannerActions(isBannerAlive: { true })
            })
            coordinator.handleNotchClicked()
            notifPlugin.handleExpandedSwipe(.up)
            plugin.simulateTrack()
            coordinator.swipeToSkipMediaEnabled = true
            coordinator.handleExpandedSwipe(.left)
            check(plugin.mediaService.lastNavCommand == .nextTrack, "Left swipe routes to active NowPlayingPlugin")
            check(notifPlugin.isBrowsingHistory == false, "Left swipe consumed by NowPlaying does not open notification history")
            coordinator.handleExpandedSwipe(.down)
            check(notifPlugin.isBrowsingHistory == true, "Down swipe falls through to NotificationBridgePlugin to open kept history")
            notifPlugin.clearAllHistory()
            notifPlugin.keepUntilDismissed = false
            notifPlugin.stop()

            plugin.stop()
            check(coordinator.persistentActivity == nil, "Persistent activity should clear on stop")
            print("  [PASS] testNowPlayingTrackChangeAnimationAndSettings")
        }

        // Top-ear Notification History controls: hit-testing in flipped NSHostingView & click dispatch
        do {
            _ = NSApplication.shared
            let monitor = ScreenGeometryMonitor()
            let geo = monitor.activeGeometry

            var openCount = 0
            var prevCount = 0
            var nextCount = 0
            var clearCount = 0
            var closeCount = 0

            func configureActions(on coordinator: NotchStateCoordinator) {
                coordinator.notificationHistoryActions = NotchNotificationHistoryActions(
                    open: { openCount += 1 },
                    close: { closeCount += 1 },
                    previous: { prevCount += 1 },
                    next: { nextCount += 1 },
                    clearAll: { clearCount += 1 }
                )
            }

            func presentPanel(
                for coordinator: NotchStateCoordinator,
                withProvider: Bool = true
            ) -> (panel: NotchPanel, hosting: NotchHitTestHostingView<NotchCanvasView>) {
                let canvas = NotchCanvasView(
                    coordinator: coordinator,
                    geometryMonitor: monitor,
                    defaultExpandedContent: { AnyView(Text("Default")) }
                )
                let hosting = NotchHitTestHostingView(rootView: canvas)
                hosting.frame = NSRect(x: 0, y: 0, width: NotchGeometry.canvasWidth, height: NotchGeometry.canvasHeight)

                if withProvider {
                    let layout = coordinator.targetLayout(for: geo.notchFrame.size, hasPhysicalNotch: geo.hasPhysicalNotch)
                    let earPadding: CGFloat = coordinator.posture == .expandedCard ? 16 : 11
                    let width = layout.totalWidth + (earPadding * 2)
                    let height = layout.height
                    let originX = ((NotchGeometry.canvasWidth - width) / 2.0) + layout.horizontalCenterOffset
                    let hitRect = CGRect(x: originX, y: 0, width: width, height: height)
                    hosting.activeHitRectProvider = { hitRect }
                }

                let panel = NotchPanel(contentRect: geo.canvasWindowFrame)
                panel.contentView = hosting
                panel.allowsKeyFocus = false
                panel.ignoresMouseEvents = false
                panel.orderFrontRegardless()
                hosting.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                return (panel, hosting)
            }

            @discardableResult
            func clickFlipped(_ flippedPt: NSPoint, in hosting: NotchHitTestHostingView<NotchCanvasView>, panel: NotchPanel) -> NSView? {
                let superviewPt = hosting.convert(flippedPt, to: panel.contentView?.superview)
                let hit = hosting.hitTest(superviewPt)
                guard let down = NSEvent.mouseEvent(
                    with: .leftMouseDown,
                    location: superviewPt,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber,
                    context: nil,
                    eventNumber: 1,
                    clickCount: 1,
                    pressure: 1
                ), let up = NSEvent.mouseEvent(
                    with: .leftMouseUp,
                    location: superviewPt,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime + 0.02,
                    windowNumber: panel.windowNumber,
                    context: nil,
                    eventNumber: 2,
                    clickCount: 1,
                    pressure: 0
                ) else {
                    return hit
                }
                panel.sendEvent(down)
                panel.sendEvent(up)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                return hit
            }

            // 1. Bell badge opens history from .expandedCard top-right ear
            let badgeCoordinator = NotchStateCoordinator(hoverExpandDelayMs: 0)
            configureActions(on: badgeCoordinator)
            badgeCoordinator.notificationHistoryState = NotchNotificationHistoryState(
                totalCount: 2,
                selectedIndex: 0,
                isBrowsing: false,
                isReplying: false
            )
            badgeCoordinator.handleNotchClicked()

            let (badgePanel, badgeHosting) = presentPanel(for: badgeCoordinator)
            let badgeProxies = badgeHosting.subviews
                .filter { String(describing: type(of: $0)).contains("KeyViewProxy") }
                .map(\.frame)
                .sorted { $0.minX < $1.minX }
            check(badgeProxies.count == 1, "Expected 1 top-ear button proxy for keptNotificationsBadge, got \(badgeProxies.count)")
            if let bellRect = badgeProxies.first {
                check(bellRect.midY < 45, "Bell badge sits inside top ear band (flipped y=\(bellRect.midY))")
                let hit = clickFlipped(NSPoint(x: bellRect.midX, y: bellRect.midY), in: badgeHosting, panel: badgePanel)
                check(hit != nil, "hitTest must succeed on top-ear bell badge")
            }
            check(openCount == 1, "Clicking top-ear bell badge triggers open action")

            // Fallback interactive rect (activeHitRectProvider == nil) must also cover top ear (y: 0..<38)
            badgeHosting.activeHitRectProvider = nil
            let fallbackTopSuperviewPt = badgeHosting.convert(NSPoint(x: NotchGeometry.canvasWidth / 2, y: 20), to: badgePanel.contentView?.superview)
            let fallbackBottomSuperviewPt = badgeHosting.convert(NSPoint(x: NotchGeometry.canvasWidth / 2, y: NotchGeometry.canvasHeight - 20), to: badgePanel.contentView?.superview)
            check(badgeHosting.hitTest(fallbackTopSuperviewPt) != nil, "Fallback hit rect covers top-ear y=20 in flipped hosting coordinates")
            check(badgeHosting.hitTest(fallbackBottomSuperviewPt) == nil, "Fallback hit rect rejects bottom-edge y=canvasHeight-20")
            badgePanel.orderOut(nil)

            // 2. Pager (<, >), Clear, and Close buttons fire in top ears while browsing history
            let historyCoordinator = NotchStateCoordinator(hoverExpandDelayMs: 0)
            configureActions(on: historyCoordinator)
            historyCoordinator.publishPersistentActivity(
                NotchActivityPayload(
                    id: "test-notif-hittest",
                    pluginID: "com.island.plugin.notifications",
                    priority: .high,
                    posture: .compactWings,
                    wingSizes: NotchWingSizes(leftWidth: 36, rightWidth: 80),
                    compactLeadingView: AnyView(Text("L")),
                    compactTrailingView: AnyView(Text("R")),
                    expandedView: AnyView(Text("Notification Body"))
                )
            )
            historyCoordinator.notificationHistoryState = NotchNotificationHistoryState(
                totalCount: 3,
                selectedIndex: 1,
                isBrowsing: true,
                isReplying: false
            )
            historyCoordinator.handleNotchClicked()

            let (historyPanel, historyHosting) = presentPanel(for: historyCoordinator)
            let historyProxies = historyHosting.subviews
                .filter { String(describing: type(of: $0)).contains("KeyViewProxy") }
                .map(\.frame)
                .sorted { $0.minX < $1.minX }
            check(historyProxies.count == 4, "Expected 4 top-ear button proxies (<, >, Clear, Close), got \(historyProxies.count)")
            for (idx, rect) in historyProxies.enumerated() {
                check(rect.midY < 45, "History top-ear button \(idx) sits inside top ear band (flipped y=\(rect.midY))")
                let hit = clickFlipped(NSPoint(x: rect.midX, y: rect.midY), in: historyHosting, panel: historyPanel)
                check(hit != nil, "hitTest must succeed on history top-ear button \(idx)")
            }
            historyPanel.orderOut(nil)

            check(prevCount == 1, "Clicking '<' arrow triggers previous action")
            check(nextCount == 1, "Clicking '>' arrow triggers next action")
            check(clearCount == 1, "Clicking 'Clear' triggers clearAll action")
            check(closeCount == 1, "Clicking close button triggers close action")
            print("  [PASS] testTopEarHistoryButtonHitTestingAndClicks")
        }

        // 12. Performance Optimization Tests: NowPlaying Sync Gating, Live Elapsed, DB Stat Skip, Geometry Timer
        await MainActor.run {
            let refDate = Date(timeIntervalSince1970: 1_700_000_000)
            let playingTrack = NowPlayingTrack(
                title: "Track A",
                artist: "Artist A",
                duration: 100,
                elapsedTime: 20,
                elapsedReferenceDate: refDate,
                playbackRate: 1.0,
                isPlaying: true
            )
            check(abs(playingTrack.liveElapsedTime(at: refDate.addingTimeInterval(15)) - 35.0) < 0.001, "liveElapsedTime advances when playing")
            check(abs(playingTrack.liveElapsedTime(at: refDate.addingTimeInterval(200)) - 100.0) < 0.001, "liveElapsedTime clamps to track duration")

            let pausedTrack = NowPlayingTrack(
                title: "Track A",
                artist: "Artist A",
                duration: 100,
                elapsedTime: 20,
                elapsedReferenceDate: refDate,
                playbackRate: 0.0,
                isPlaying: false
            )
            check(abs(pausedTrack.liveElapsedTime(at: refDate.addingTimeInterval(15)) - 20.0) < 0.001, "liveElapsedTime stays static when paused")

            let coordinator = NotchStateCoordinator()
            let plugin = NowPlayingPlugin()
            plugin.showWhenPaused = true
            plugin.showTrackInfoOnChange = false
            plugin.start(coordinator: coordinator)

            var activityPublications = 0
            var observedIdentitiesDuringPublish: [String?] = []
            let cancellable = coordinator.$persistentActivity
                .dropFirst()
                .sink { _ in
                    activityPublications += 1
                    observedIdentitiesDuringPublish.append(plugin.mediaService.currentTrack?.trackIdentity)
                }

            let t1 = NowPlayingTrack(title: "Song 1", artist: "Artist 1", duration: 200, elapsedTime: 10, isPlaying: true)
            plugin.mediaService.setSimulatedTrack(t1)
            check(activityPublications == 1, "Initial track publishes persistent activity once")
            check(observedIdentitiesDuringPublish.last ?? nil == t1.trackIdentity, "mediaService.currentTrack is already updated when persistentActivity publishes")

            let t1ElapsedOnly = NowPlayingTrack(title: "Song 1", artist: "Artist 1", duration: 200, elapsedTime: 45, isPlaying: true)
            plugin.mediaService.setSimulatedTrack(t1ElapsedOnly)
            check(activityPublications == 1, "Elapsed-only update does not republish persistent activity")

            let t1Paused = NowPlayingTrack(title: "Song 1", artist: "Artist 1", duration: 200, elapsedTime: 45, isPlaying: false)
            plugin.mediaService.setSimulatedTrack(t1Paused)
            check(activityPublications == 2, "Play/pause change republishes persistent activity")

            let t2 = NowPlayingTrack(title: "Song 2", artist: "Artist 2", duration: 180, elapsedTime: 0, isPlaying: true)
            plugin.mediaService.setSimulatedTrack(t2)
            check(activityPublications == 3, "Track identity change republishes persistent activity")
            check(observedIdentitiesDuringPublish.last ?? nil == t2.trackIdentity, "mediaService.currentTrack already equals Song 2 when persistentActivity publishes")

            let artworkImg = NSImage(size: NSSize(width: 16, height: 16))
            let t2WithArtwork = NowPlayingTrack(
                title: "Song 2",
                artist: "Artist 2",
                duration: 180,
                elapsedTime: 0,
                isPlaying: true,
                artworkImage: artworkImg
            )
            plugin.mediaService.setSimulatedTrack(t2WithArtwork)
            check(activityPublications == 4, "Artwork arrival for same track republishes persistent activity")

            let t2SameArtwork = NowPlayingTrack(
                title: "Song 2",
                artist: "Artist 2",
                duration: 180,
                elapsedTime: 5,
                isPlaying: true,
                artworkImage: artworkImg
            )
            plugin.mediaService.setSimulatedTrack(t2SameArtwork)
            check(activityPublications == 4, "Elapsed-only update with unchanged artwork does not republish")

            cancellable.cancel()
            plugin.stop()
            print("  [PASS] testNowPlayingCoordinatorSyncGatingAndLiveElapsed")
        }

        do {
            let tempDBURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("island-test-stat-skip-\(UUID().uuidString).db")
            defer {
                try? FileManager.default.removeItem(at: tempDBURL)
                try? FileManager.default.removeItem(atPath: tempDBURL.path + "-wal")
                try? FileManager.default.removeItem(atPath: tempDBURL.path + "-shm")
            }

            var db: OpaquePointer?
            check(sqlite3_open(tempDBURL.path, &db) == SQLITE_OK && db != nil, "Created temp DB for stat skip test")
            if let db {
                defer { sqlite3_close(db) }
                let schemaSQL = """
                    CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier TEXT);
                    CREATE TABLE categories (app_id INTEGER PRIMARY KEY, categories BLOB);
                    CREATE TABLE record (
                        rec_id INTEGER PRIMARY KEY,
                        app_id INTEGER,
                        uuid BLOB,
                        data BLOB,
                        delivered_date REAL
                    );
                    INSERT INTO app (app_id, identifier) VALUES (1, 'com.tinyspeck.slackmacgap');
                    """
                check(sqlite3_exec(db, schemaSQL, nil, nil, nil) == SQLITE_OK, "Stat skip schema created")

                func insertRow(recID: Int64, body: String) {
                    let plist: [String: Any] = [
                        "app": "com.tinyspeck.slackmacgap",
                        "req": ["titl": "Slack", "body": body]
                    ]
                    let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
                    var uuidBytes = UUID().uuid
                    let uuidData = Data(bytes: &uuidBytes, count: MemoryLayout.size(ofValue: uuidBytes))
                    var stmt: OpaquePointer?
                    sqlite3_prepare_v2(db, "INSERT INTO record (rec_id, app_id, uuid, delivered_date, data) VALUES (?, 1, ?, ?, ?);", -1, &stmt, nil)
                    sqlite3_bind_int64(stmt, 1, recID)
                    _ = uuidData.withUnsafeBytes { bytes in
                        sqlite3_bind_blob(stmt, 2, bytes.baseAddress, Int32(uuidData.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    }
                    sqlite3_bind_double(stmt, 3, Date().timeIntervalSinceReferenceDate)
                    _ = data.withUnsafeBytes { bytes in
                        sqlite3_bind_blob(stmt, 4, bytes.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    }
                    sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }

                insertRow(recID: 1, body: "Initial")
                let monitor = NotificationDatabaseMonitor(databaseURL: tempDBURL)
                monitor.start()
                defer { monitor.stop() }

                let countAfterStart = monitor.openConnectionCountForTesting
                monitor.pollIfFilesChangedForTesting()
                check(monitor.openConnectionCountForTesting == countAfterStart, "Unchanged DB files skip opening SQLite")

                insertRow(recID: 2, body: "New message")
                monitor.pollIfFilesChangedForTesting()
                check(monitor.openConnectionCountForTesting == countAfterStart + 1, "Modified DB file triggers single SQLite read")
            }
            print("  [PASS] testNotificationDatabaseMonitorStatSkip")
        }

        await MainActor.run {
            let modeKey = "island.displaySelectionMode"
            let previousMode = UserDefaults.standard.object(forKey: modeKey)
            defer {
                if let previousMode {
                    UserDefaults.standard.set(previousMode, forKey: modeKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: modeKey)
                }
            }

            let monitor = ScreenGeometryMonitor()
            monitor.selectionMode = .automaticNotch
            check(!monitor.isCursorMonitorTimerActive, "Cursor monitor timer inactive in automaticNotch mode")

            monitor.selectionMode = .specificDisplay
            check(!monitor.isCursorMonitorTimerActive, "Cursor monitor timer inactive in specificDisplay mode")

            monitor.selectionMode = .followCursor
            check(monitor.isCursorMonitorTimerActive, "Cursor monitor timer active in followCursor mode")

            monitor.selectionMode = .automaticNotch
            check(!monitor.isCursorMonitorTimerActive, "Cursor monitor timer stops when leaving followCursor mode")
            print("  [PASS] testScreenGeometryMonitorCursorTimerLifecycle")
        }

        print("==> Test Results: \(passed) checks passed, \(failed) failed.")
        if failed > 0 {
            Foundation.exit(1)
        }
    }
}

@objc(IslandTestCommunicationContact)
private final class TestCommunicationContact: NSObject, NSCoding {
    let handle: String
    let handleType: Int

    init(handle: String, handleType: Int) {
        self.handle = handle
        self.handleType = handleType
    }

    required init?(coder: NSCoder) { nil }

    func encode(with coder: NSCoder) {
        coder.encode(handle, forKey: "handle")
        coder.encode(handleType, forKey: "handleType")
    }
}

@objc(IslandTestCommunicationContext)
private final class TestCommunicationContext: NSObject, NSCoding {
    let sender: TestCommunicationContact

    init(senderHandle: String, handleType: Int) {
        self.sender = TestCommunicationContact(handle: senderHandle, handleType: handleType)
    }

    required init?(coder: NSCoder) { nil }

    func encode(with coder: NSCoder) {
        coder.encode(sender, forKey: "sender")
    }
}
