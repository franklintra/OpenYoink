import AppKit

@MainActor
final class MenuBarController: NSObject {
    private let isShelfExpanded: () -> Bool
    private let recents: RecentItemsService
    private let onToggleShelf: () -> Void
    /// Puts a recent item back on the shelf.
    private let onReaddRecent: (RecentEntry) -> Void
    private let onShowSettings: () -> Void
    private let onShowClipboardHistory: () -> Void
    private let onSaveClipboardImage: () -> Void
    /// Replays the two-step drag exercise.
    private let onShowQuickStart: () -> Void
    /// Opens the public usage help; changes no state.
    private let onOpenHelp: () -> Void
    /// Opens a GitHub issue prefilled with a diagnostics summary free of content
/// and paths.
    private let onReportIssue: () -> Void
    /// A manual Sparkle check.
    private let onCheckForUpdates: () -> Void
    /// Opens GitHub Releases when installing automatically failed.
    private let onOpenManualUpdate: () -> Void

    private let statusItem: NSStatusItem
    private let toggleItem = NSMenuItem()
    /// Rebuilt every time the menu opens (entries change with every drag out).
    private let recentParentItem = NSMenuItem()
    /// Fork: depot.tranie.org upload status, Cancel, and the ring in the button.
    private let shareStatusItem = NSMenuItem()
    private let shareCancelItem = NSMenuItem()
    private let shareCancelAllItem = NSMenuItem()
    private let shareSeparator = NSMenuItem.separator()
    private var shareActivity: ShareActivity?
    private var defaultButtonImage: NSImage?

    init(isShelfExpanded: @escaping () -> Bool,
         recents: RecentItemsService,
         onToggleShelf: @escaping () -> Void,
         onReaddRecent: @escaping (RecentEntry) -> Void,
         onShowSettings: @escaping () -> Void,
         onShowQuickStart: @escaping () -> Void,
         onOpenHelp: @escaping () -> Void,
         onReportIssue: @escaping () -> Void,
         onCheckForUpdates: @escaping () -> Void,
         onOpenManualUpdate: @escaping () -> Void,
         onShowClipboardHistory: @escaping () -> Void = {},
         onSaveClipboardImage: @escaping () -> Void = {}) {
        self.isShelfExpanded = isShelfExpanded
        self.recents = recents
        self.onToggleShelf = onToggleShelf
        self.onReaddRecent = onReaddRecent
        self.onShowSettings = onShowSettings
        self.onShowClipboardHistory = onShowClipboardHistory
        self.onSaveClipboardImage = onSaveClipboardImage
        self.onShowQuickStart = onShowQuickStart
        self.onOpenHelp = onOpenHelp
        self.onReportIssue = onReportIssue
        self.onCheckForUpdates = onCheckForUpdates
        self.onOpenManualUpdate = onOpenManualUpdate

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        configureButton()
        configureMenu()
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        // A template symbol, so the system tints it for light and dark menu bars
        // and the highlight.
        let image = NSImage(systemSymbolName: "tray.and.arrow.down.fill",
                            accessibilityDescription: "OpenYoink")
        image?.isTemplate = true
        button.image = image
        button.imageScaling = .scaleProportionallyDown
        defaultButtonImage = image
    }

    private func configureMenu() {
        let menu = NSMenu()

        shareStatusItem.isEnabled = false
        shareCancelItem.title = "Annuler l'envoi"
        shareCancelItem.action = #selector(cancelShareUpload(_:))
        shareCancelItem.target = self
        shareCancelAllItem.title = "Annuler tous les envois"
        shareCancelAllItem.action = #selector(cancelAllShareUploads(_:))
        shareCancelAllItem.target = self
        for item in [shareStatusItem, shareCancelItem, shareCancelAllItem, shareSeparator] {
            item.isHidden = true
            menu.addItem(item)
        }
        let partages = NSMenuItem(title: "Partages…", action: #selector(showPartages(_:)), keyEquivalent: "")
        partages.target = self
        partages.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        menu.addItem(partages)

        toggleItem.action = #selector(toggleShelf(_:))
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        // Recent drag-outs (rebuilt on every open, see rebuildRecentSubmenu).
        recentParentItem.title = String(localized: "Recent Items")
        recentParentItem.submenu = NSMenu()
        menu.addItem(recentParentItem)

        let clipboardItem = NSMenuItem(title: String(localized: "Clipboard History…"),
                                       action: #selector(showClipboardHistory(_:)), keyEquivalent: "")
        clipboardItem.target = self
        menu.addItem(clipboardItem)

        let saveImageItem = NSMenuItem(title: String(localized: "Add Clipboard Image to Shelf"),
                                       action: #selector(saveClipboardImage(_:)), keyEquivalent: "")
        saveImageItem.target = self
        menu.addItem(saveImageItem)

        menu.addItem(.separator())

        let quickStartItem = NSMenuItem(title: String(localized: "Quick Start…"),
                                        action: #selector(showQuickStart(_:)),
                                        keyEquivalent: "")
        quickStartItem.target = self
        menu.addItem(quickStartItem)

        let helpItem = NSMenuItem(title: String(localized: "Usage Help"),
                                  action: #selector(openHelp(_:)),
                                  keyEquivalent: "")
        helpItem.target = self
        menu.addItem(helpItem)

        let reportItem = NSMenuItem(title: String(localized: "Report an Issue…"),
                                    action: #selector(reportIssue(_:)),
                                    keyEquivalent: "")
        reportItem.target = self
        menu.addItem(reportItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: String(localized: "Settings…"),
                                      action: #selector(showSettings(_:)),
                                      keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        // Fork: no update menu items (Sparkle removed).

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: String(localized: "Quit OpenYoink"),
                                  action: #selector(NSApplication.terminate(_:)),
                                  keyEquivalent: "q")
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem.menu = menu
    }

    @objc private func toggleShelf(_ sender: NSMenuItem) {
        onToggleShelf()
    }

    /// Opens the self-managed `SettingsWindowController`.
    ///
    /// Not SwiftUI's `showSettingsWindow:`: in an agent (LSUIElement) app that
    /// responder-chain action silently does nothing. The window controller
    /// handles activation.
    @objc private func showSettings(_ sender: Any?) {
        onShowSettings()
    }

    @objc private func showClipboardHistory(_ sender: Any?) {
        onShowClipboardHistory()
    }

    @objc private func saveClipboardImage(_ sender: Any?) {
        onSaveClipboardImage()
    }

    @objc private func showQuickStart(_ sender: Any?) {
        onShowQuickStart()
    }

    @objc private func openHelp(_ sender: Any?) {
        onOpenHelp()
    }

    @objc private func reportIssue(_ sender: Any?) {
        onReportIssue()
    }

    /// A manual Sparkle check (an empty feed safely reports up to date).
    @objc private func checkForUpdates(_ sender: Any?) {
        onCheckForUpdates()
    }

    @objc private func openManualUpdate(_ sender: Any?) {
        onOpenManualUpdate()
    }

    // MARK: - Recent Items submenu

    /// Newest first (`RecentItemsService` caps it at 20), with kind icons.
    /// Entries that can't be accessed or faithfully restored (a text summary)
    /// are disabled; "Clear Recent" comes last.
    private func rebuildRecentSubmenu() {
        guard let submenu = recentParentItem.submenu else { return }
        submenu.removeAllItems()
        let entries = recents.entries
        guard !entries.isEmpty else {
            let emptyItem = NSMenuItem(title: String(localized: "No Recent Items"),
                                       action: nil,
                                       keyEquivalent: "")
            emptyItem.isEnabled = false
            submenu.addItem(emptyItem)
            return
        }
        for entry in entries {
            let item = NSMenuItem(title: entry.displayName,
                                  action: #selector(readdRecent(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = entry
            item.image = Self.menuIcon(for: entry)
            item.isEnabled = Self.canReadd(entry)
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let clearItem = NSMenuItem(title: String(localized: "Clear Recent"),
                                   action: #selector(clearRecent(_:)),
                                   keyEquivalent: "")
        clearItem.target = self
        submenu.addItem(clearItem)
    }

    /// Files need a readable path (no sandbox access → disabled); URLs must
    /// parse. Text keeps only a 100-character summary and stacks were expanded
    /// on drag, so neither can be restored faithfully.
    nonisolated static func canReadd(_ entry: RecentEntry) -> Bool {
        switch entry.kind {
        case .file, .folder, .image:
            guard let path = entry.path else { return false }
            return FileManager.default.isReadableFile(atPath: path)
        case .url:
            return entry.urlString.flatMap(URL.init(string:)) != nil
        case .text, .stack:
            return false
        }
    }

    /// 16 pt icons: workspace icons for files, symbols otherwise.
    private static func menuIcon(for entry: RecentEntry) -> NSImage? {
        let size = NSSize(width: 16, height: 16)
        let image: NSImage?
        if let path = entry.path, FileManager.default.fileExists(atPath: path) {
            image = NSWorkspace.shared.icon(forFile: path)
        } else {
            let symbolName = switch entry.kind {
            case .file: "doc"
            case .folder: "folder"
            case .image: "photo"
            case .text: "doc.text"
            case .url: "link"
            case .stack: "square.stack.3d.up"
            }
            image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        }
        image?.size = size
        return image
    }

    @objc private func readdRecent(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? RecentEntry,
              Self.canReadd(entry) else { return }
        onReaddRecent(entry)
    }

    @objc private func clearRecent(_ sender: NSMenuItem) {
        recents.clear()
    }
}

extension MenuBarController: NSMenuDelegate {
    /// On every open: refresh the check mark and title (from the shelf's real
    /// visibility) and rebuild Recent Items.
    func menuWillOpen(_ menu: NSMenu) {
        let isVisible = isShelfExpanded()
        toggleItem.title = isVisible
            ? String(localized: "Hide Shelf")
            : String(localized: "Show Shelf")
        toggleItem.state = isVisible ? .on : .off
        rebuildRecentSubmenu()
    }
}

// MARK: - Fork: depot.tranie.org upload progress

extension MenuBarController {
    /// Shows a progress ring in the menu bar while a large upload runs, a
    /// waiting cloud while files wait for the network, and the file, its
    /// ETA and Cancel at the top of the menu.
    func updateShareActivity(_ activity: ShareActivity?) {
        shareActivity = activity
        let visible = activity?.showsProgress == true
        for item in [shareStatusItem, shareCancelItem, shareSeparator] { item.isHidden = !visible }
        shareCancelAllItem.isHidden = !visible || (activity?.queuedCount ?? 0) < 2
        guard let button = statusItem.button else { return }
        guard let activity, visible else {
            button.image = defaultButtonImage
            button.toolTip = nil
            return
        }
        shareStatusItem.title = Self.statusLine(for: activity)
        switch activity.phase {
        case .uploading:
            shareCancelItem.title = "Annuler l'envoi"
            shareCancelItem.isHidden = false
            button.image = Self.progressRing(activity.fraction ?? 0)
        case .failed:
            shareCancelItem.title = "Effacer ce message"
            shareCancelAllItem.isHidden = true
            let image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: shareStatusItem.title)
            image?.isTemplate = true
            button.image = image
        case .waitingForNetwork, .paused:
            shareCancelItem.title = activity.queuedCount > 1 ? "Annuler les envois en attente" : "Annuler l'envoi en attente"
            shareCancelAllItem.isHidden = true
            let symbol = activity.phase == .paused ? "exclamationmark.icloud" : "icloud.slash"
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: shareStatusItem.title)
            image?.isTemplate = true
            button.image = image
        }
        button.toolTip = shareStatusItem.title
    }

    static func statusLine(for activity: ShareActivity) -> String {
        let more = activity.queuedCount > 1 ? " (+\(activity.queuedCount - 1))" : ""
        switch activity.phase {
        case .uploading:
            var line = "Envoi : \(activity.fileName)"
            if let fraction = activity.fraction { line += " · \(Int(fraction * 100)) %" }
            if let seconds = activity.secondsRemaining { line += " · " + eta(seconds) }
            return line + more
        case .waitingForNetwork:
            return "En attente du réseau : \(activity.fileName)" + more
        case .paused:
            return "Envoi en pause : \(activity.fileName)" + more
        case .failed:
            let text = activity.fileName.replacingOccurrences(of: "\n", with: " ")
            return text.count > 120 ? String(text.prefix(119)) + "…" : text
        }
    }

    private static func eta(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(max(total, 1)) s restantes" }
        if total < 3600 { return "\(total / 60) min restantes" }
        return "\(total / 3600) h \(total % 3600 / 60) min restantes"
    }

    /// A template ring: faint track, full-alpha arc from 12 o'clock.
    static func progressRing(_ fraction: Double) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let inset = rect.insetBy(dx: 2.5, dy: 2.5)
            let center = NSPoint(x: inset.midX, y: inset.midY)
            let radius = inset.width / 2
            let track = NSBezierPath(ovalIn: inset)
            track.lineWidth = 2
            NSColor.black.withAlphaComponent(0.3).setStroke()
            track.stroke()
            let clamped = min(max(fraction, 0), 1)
            if clamped > 0 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                              endAngle: 90 - 360 * clamped, clockwise: true)
                arc.lineWidth = 2
                arc.lineCapStyle = .round
                NSColor.black.setStroke()
                arc.stroke()
            }
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: center.x, y: center.y - 3))
            arrow.line(to: NSPoint(x: center.x, y: center.y + 3))
            arrow.move(to: NSPoint(x: center.x - 2.5, y: center.y + 0.5))
            arrow.line(to: NSPoint(x: center.x, y: center.y + 3))
            arrow.line(to: NSPoint(x: center.x + 2.5, y: center.y + 0.5))
            arrow.lineWidth = 1.4
            arrow.lineCapStyle = .round
            NSColor.black.setStroke()
            arrow.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc fileprivate func cancelShareUpload(_ sender: Any?) {
        if shareActivity?.phase == .failed {
            ShareCoordinator.shared.dismissFailure()
        } else if shareActivity?.phase == .uploading {
            ShareCoordinator.shared.cancelCurrentUpload()
        } else {
            ShareCoordinator.shared.cancelAllUploads()
        }
    }

    @objc fileprivate func showPartages(_ sender: Any?) {
        PartagesWindowController.shared.show()
    }

    @objc fileprivate func cancelAllShareUploads(_ sender: Any?) {
        ShareCoordinator.shared.cancelAllUploads()
    }
}
