import AppKit
import Foundation

// Nits — Native macOS screen-annotation app for coding agents.
// Programmatic AppKit application (no Xcode project, no storyboard, no xib).

let rawArgs = Array(CommandLine.arguments.dropFirst())
let smokeTest = rawArgs.contains("--smoke")
let selfTest = rawArgs.contains("--selftest")

var overrideOutputDir: URL?
if let idx = rawArgs.firstIndex(of: "--output"), idx + 1 < rawArgs.count {
    let expanded = (rawArgs[idx + 1] as NSString).expandingTildeInPath
    overrideOutputDir = URL(fileURLWithPath: expanded, isDirectory: true)
}

let app = NSApplication.shared
let controller = AppController(overrideOutputDir: overrideOutputDir)
let delegate = AppDelegate(controller: controller)

app.delegate = delegate
app.setActivationPolicy(.regular)
app.mainMenu = MainMenu.build(controller: controller)

if selfTest {
    controller.runSelfTest()
} else {
    controller.showMainWindow()
    if !smokeTest {
        controller.requestStartupPermissions()
    }
}

if smokeTest {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        print("SMOKE-OK")
        NSApp.terminate(nil)
    }
}

app.run()

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controller: AppController

    init(controller: AppController) {
        self.controller = controller
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            controller.showMainWindow()
        }
        return true
    }
}

// MARK: - Main menu

enum MainMenu {
    static func build(controller: AppController) -> NSMenu {
        let main = NSMenu()

        let appMenuItem = NSMenuItem(title: "Nits", action: nil, keyEquivalent: "")
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "About Nits",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Hide Nits",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthers = appMenu.addItem(
            withTitle: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit Nits",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        main.addItem(appMenuItem)

        let actionsMenuItem = NSMenuItem(title: "Actions", action: nil, keyEquivalent: "")
        let actionsMenu = NSMenu(title: "Actions")
        let lassoItem = actionsMenu.addItem(
            withTitle: "Lasso Screen",
            action: #selector(AppController.triggerLassoAction),
            keyEquivalent: "1"
        )
        lassoItem.keyEquivalentModifierMask = [.control, .command]
        lassoItem.target = controller

        let highlightItem = actionsMenu.addItem(
            withTitle: "Highlight Text",
            action: #selector(AppController.triggerHighlightAction),
            keyEquivalent: "2"
        )
        highlightItem.keyEquivalentModifierMask = [.control, .command]
        highlightItem.target = controller

        let copyFolderItem = actionsMenu.addItem(
            withTitle: "Copy Folder Path",
            action: #selector(AppController.copyFolderPathAction),
            keyEquivalent: "c"
        )
        copyFolderItem.keyEquivalentModifierMask = [.command, .shift]
        copyFolderItem.target = controller

        let copyLatestItem = actionsMenu.addItem(
            withTitle: "Copy Latest Nit Path",
            action: #selector(AppController.copyLatestNitAction),
            keyEquivalent: "l"
        )
        copyLatestItem.keyEquivalentModifierMask = [.command, .shift]
        copyLatestItem.target = controller

        actionsMenuItem.submenu = actionsMenu
        main.addItem(actionsMenuItem)

        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        main.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        let mainItem = windowMenu.addItem(
            withTitle: "Nits Window",
            action: #selector(AppController.showMainWindowAction),
            keyEquivalent: "0"
        )
        mainItem.target = controller
        windowMenuItem.submenu = windowMenu
        main.addItem(windowMenuItem)

        return main
    }
}
