// Finder Sync extension: puts "Send to NAS" straight into Finder's right-click menu,
// next to the Quick Actions submenu instead of inside it.
//
// It is sandboxed (Finder Sync requires that), so it cannot run the engine itself.
// It hands the selection to the app, which runs `send-to-nas <paths>` — the same
// entry point the Quick Action uses.
import Cocoa
import FinderSync

@objc(FinderSync)
final class FinderSync: FIFinderSync {
    override init() {
        super.init()
        // watch every volume, so the item appears wherever files are selected
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems else { return nil }
        let menu = NSMenu(title: "")
        let item = NSMenuItem(title: "Send to NAS", action: #selector(send(_:)), keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "externaldrive.badge.plus", accessibilityDescription: nil)
        menu.addItem(item)
        return menu
    }

    @objc func send(_ sender: AnyObject?) {
        guard let urls = FIFinderSyncController.default().selectedItemURLs(), !urls.isEmpty else { return }
        // the extension lives in Send to NAS.app/Contents/PlugIns/ — the app is three levels up
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: cfg) { _, err in
            if let err { NSLog("Send to NAS: handing the selection to the app failed: \(err)") }
        }
    }
}
