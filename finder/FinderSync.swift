// Finder Sync extension: puts "Send to NAS" straight into Finder's right-click menu,
// next to the Quick Actions submenu instead of inside it.
//
// It is sandboxed (Finder Sync requires that), so it cannot run the engine itself.
// It writes the selected paths to the app's queue folder and opens the app, which
// runs `send-to-nas <paths>` — the same entry point the Quick Action uses.
//
// Do NOT pass the files to NSWorkspace.open(_:withApplicationAt:): for a sandboxed
// caller macOS refuses that (-10820 when the app does not claim the type, -54 when
// the extension may not read the file), with "cannot open the specified document".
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
        do { try writeRequest(urls.map(\.path)) } catch {
            NSLog("Send to NAS: could not write the request: \(error)")
            return
        }
        // the extension lives in Send to NAS.app/Contents/PlugIns/ — the app is three levels up
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: app, configuration: cfg) { _, err in
            if let err { NSLog("Send to NAS: opening the app failed: \(err)") }
        }
    }

    /// Write under a temporary name, then rename, so the app never reads half a file.
    /// The entitlements allow exactly this one folder outside the sandbox.
    private func writeRequest(_ paths: [String]) throws {
        // NSHomeDirectory() is the sandbox container here; ask for the real home.
        guard let pw = getpwuid(getuid()) else { throw CocoaError(.fileNoSuchFile) }
        let queue = URL(fileURLWithPath: String(cString: pw.pointee.pw_dir))
            .appendingPathComponent(".local/share/send-to-nas/queue")
        let id = UUID().uuidString
        let tmp = queue.appendingPathComponent(id + ".tmp")
        try JSONSerialization.data(withJSONObject: ["paths": paths]).write(to: tmp)
        try FileManager.default.moveItem(at: tmp, to: queue.appendingPathComponent(id + ".request"))
    }
}
