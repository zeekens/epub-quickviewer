import ApplicationServices
import AppKit
import Darwin
import Foundation

// Drive only the isolated fixture bundle. Never bind to the installed reader
// or click any system authorization prompts.
let args = CommandLine.arguments
guard args.count >= 4, args[1].range(of: #"^com\.zeekens\.epubquickviewer\.updatertest\.[0-9a-f]{12}$"#, options: .regularExpression) != nil,
      let timeout = Double(args[2]), let operation = args.dropFirst(3).first,
      AXIsProcessTrusted() else {
    fatalError("Usage: updater-ui fixture-bundle-id timeout menu|window|click [title]. Accessibility access is required.")
}
let deadline = Date().addingTimeInterval(timeout)
let requested = args.count == 5 ? args[4] : ""
func value<T>(_ element: AXUIElement, _ attribute: String, _ type: T.Type = T.self) -> T? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
    return raw as? T
}
func elements(_ element: AXUIElement) -> [AXUIElement] {
    value(element, kAXChildrenAttribute) ?? []
}
func lookup(_ element: AXUIElement, role: String, title: String, remaining: Int = 12) -> AXUIElement? {
    if value(element, kAXRoleAttribute, String.self) == role,
       value(element, kAXTitleAttribute, String.self) == title {
        return element
    }
    guard remaining > 0 else { return nil }
    return elements(element).lazy.compactMap {
        lookup($0, role: role, title: title, remaining: remaining - 1)
    }.first
}
func containsText(_ node: AXUIElement, _ text: String, remaining: Int = 12) -> Bool {
    guard remaining > 0 else { return false }
    if value(node, kAXRoleAttribute, String.self) == kAXStaticTextRole,
       let value = value(node, kAXValueAttribute, String.self),
       value.localizedCaseInsensitiveContains(text) { return true }
    return elements(node).contains { containsText($0, text, remaining: remaining - 1) }
}
func describe(_ node: AXUIElement, depth: Int = 0) {
    guard depth < 8 else { return }
    let role = value(node, kAXRoleAttribute, String.self) ?? "?"
    let title = value(node, kAXTitleAttribute, String.self) ??
        value(node, kAXValueAttribute, String.self) ?? ""
    print(String(repeating: " ", count: depth) + role + " " + title)
    for child in elements(node) { describe(child, depth: depth + 1) }
}
func roots(_ app: NSRunningApplication) -> (AXUIElement?, [AXUIElement]) {
    let element = AXUIElementCreateApplication(app.processIdentifier)
    var rawMenu: CFTypeRef?
    let menu: AXUIElement?
    if AXUIElementCopyAttributeValue(element, kAXMenuBarAttribute as CFString, &rawMenu) == .success,
       let rawMenu, CFGetTypeID(rawMenu) == AXUIElementGetTypeID() {
        menu = unsafeBitCast(rawMenu, to: AXUIElement.self)
    } else {
        menu = nil
    }
    return (menu, value(element, kAXWindowsAttribute) ?? [])
}
repeat {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: args[1])
    if let app = apps.first {
        let (menu, windows) = roots(app)
        switch operation {
        case "dump":
            for window in windows { describe(window) }
            exit(0)
        case "pid":
            print(app.processIdentifier)
            exit(0)
        case "menu":
            if let menu, let item = lookup(menu, role: kAXMenuItemRole, title: requested),
               AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                print("Menu: " + requested)
                exit(0)
            }
        case "text":
            if windows.contains(where: { containsText($0, requested) }) {
                print("Text: " + requested)
                exit(0)
            }
        case "window":
            if windows.contains(where: { value($0, kAXTitleAttribute, String.self) == requested }) {
                print("Window: " + requested)
                exit(0)
            }
        case "click":
            if let button = windows.lazy.compactMap({ lookup($0, role: kAXButtonRole, title: requested) }).first,
               AXUIElementPerformAction(button, kAXPressAction as CFString) == .success {
                print("Button: " + requested)
                exit(0)
            }
        default:
            fatalError("Invalid fixture operation")
        }
    }
    Thread.sleep(forTimeInterval: 0.2)
} while Date() < deadline
if let app = NSRunningApplication.runningApplications(withBundleIdentifier: args[1]).first {
    let (menu, windows) = roots(app)
    _ = menu
    for window in windows { describe(window) }
}
fputs("Timed out: \(operation) \(requested)\n", stderr)
exit(1)
