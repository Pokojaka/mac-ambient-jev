import AppKit
import ApplicationServices

// Drives a running app through Accessibility lookups and real mouse / keyboard events.
// One command per line, fields separated by a tab.

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let script = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)
var processName = "Mac Ambient Jev"
let start = Date()

func log(_ text: String) {
    print(String(format: "[%6.1f] ", Date().timeIntervalSince(start)) + text)
    fflush(stdout)
}

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func string(_ element: AXUIElement, _ name: String) -> String {
    guard let value = attribute(element, name) else { return "" }
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return ""
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute) else { return nil }
    var point = CGPoint.zero, extent = CGSize.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &point)
    AXValueGetValue(size as! AXValue, .cgSize, &extent)
    return CGRect(origin: point, size: extent)
}

struct Node { let element: AXUIElement; let depth: Int; let role: String; let labels: [String]; let enabled: Bool; let frame: CGRect? }

func pids(_ name: String) -> [pid_t] {
    // runningApplications only changes while the main run loop runs.
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    return NSWorkspace.shared.runningApplications.filter {
        $0.localizedName == name || $0.bundleIdentifier == name || $0.executableURL?.lastPathComponent == name
    }.map(\.processIdentifier)
}

func nodes(_ name: String, includeMenuBar: Bool) -> [Node] {
    var result: [Node] = []
    func visit(_ element: AXUIElement, _ depth: Int) {
        guard depth < 40, result.count < 3000 else { return }
        let role = string(element, kAXRoleAttribute)
        if role == "AXMenuBar", !includeMenuBar { return }
        let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute].map { string(element, $0) }
        let enabled = (attribute(element, kAXEnabledAttribute) as? Bool) ?? true
        result.append(Node(element: element, depth: depth, role: role, labels: labels, enabled: enabled, frame: frame(element)))
        for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { visit(child, depth + 1) }
    }
    for pid in pids(name) { visit(AXUIElementCreateApplication(pid), 0) }
    return result
}

func find(_ title: String, role: String?) -> Node? {
    let all = nodes(processName, includeMenuBar: true).filter { role == nil || $0.role == role }
    return all.first { $0.labels.prefix(3).contains(title) } ?? all.first { $0.labels.contains { $0.contains(title) } }
}

func post(_ type: CGEventType, _ point: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)!.post(tap: .cghidEventTap)
    usleep(80_000)
}

func click(_ point: CGPoint) { post(.mouseMoved, point); post(.leftMouseDown, point); post(.leftMouseUp, point) }

func run(_ path: String, _ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    do { try process.run() } catch { log("run failed: \(error)"); return -1 }
    process.waitUntilExit()
    return process.terminationStatus
}

func dump(_ name: String) {
    var text = ""
    for node in nodes(processName, includeMenuBar: false) {
        let labels = node.labels.enumerated().filter { !$0.element.isEmpty }.map { "\(["title", "desc", "value", "help"][$0.offset])=\($0.element)" }
        guard !labels.isEmpty || node.role == "AXWindow" else { continue }
        let box = node.frame.map { "(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))" } ?? ""
        text += String(repeating: " ", count: node.depth) + "\(node.role) \(box)\(node.enabled ? "" : " DISABLED") \(labels.joined(separator: " | "))\n"
    }
    try! text.write(to: out.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
}

log("accessibility trusted: \(AXIsProcessTrusted()), screen capture: \(CGPreflightScreenCaptureAccess())")
log("screen: \(NSScreen.main.map { "\($0.frame) x\($0.backingScaleFactor)" } ?? "none")")
var missed = 0
for line in script.split(separator: "\n") where !line.hasPrefix("#") {
    let fields = line.split(separator: "\t").map(String.init)
    let argument = fields.count > 1 ? fields[1] : ""
    log(fields.joined(separator: " "))
    switch fields[0] {
    case "app": processName = argument
    case "front": NSWorkspace.shared.runningApplications.first { pids(processName).contains($0.processIdentifier) }?.activate(); usleep(700_000)
    case "wait": usleep(UInt32(Double(argument)! * 1_000_000))
    case "waitfor":
        let deadline = Date().addingTimeInterval(Double(fields[2])!)
        while find(argument, role: nil) == nil, Date() < deadline { usleep(500_000) }
        if find(argument, role: nil) == nil { log("  NOT SEEN"); missed += 1 }
    case "click", "hover":
        guard let node = find(argument, role: fields.count > 2 ? fields[2] : nil), let box = node.frame else { log("  NOT FOUND"); missed += 1; continue }
        log("  -> \(node.role) \(box) enabled=\(node.enabled) \(node.labels)")
        let point = CGPoint(x: box.midX, y: box.midY)
        if fields[0] == "click" { click(point) } else { post(.mouseMoved, CGPoint(x: point.x - 3, y: point.y)); post(.mouseMoved, point) }
        usleep(700_000)
    case "resize":
        var extent = CGSize(width: Double(argument)!, height: Double(fields[2])!)
        guard let window = nodes(processName, includeMenuBar: false).first(where: { $0.role == "AXWindow" }) else { log("  NOT FOUND"); missed += 1; continue }
        AXUIElementSetAttributeValue(window.element, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &extent)!)
        usleep(900_000)
    case "clickxy": click(CGPoint(x: Double(argument)!, y: Double(fields[2])!)); usleep(700_000)
    case "scroll":
        post(.mouseMoved, CGPoint(x: Double(argument)!, y: Double(fields[2])!))
        CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(fields[3])!, wheel2: 0, wheel3: 0)!.post(tap: .cghidEventTap)
        usleep(700_000)
    case "key":
        let parts = argument.split(separator: "+")
        var flags: CGEventFlags = []
        if parts.contains("cmd") { flags.insert(.maskCommand) }
        if parts.contains("shift") { flags.insert(.maskShift) }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(parts.last!)!, keyDown: down)!
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
        usleep(700_000)
    case "type":
        for character in argument.utf16 {
            var unit = character
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
                event.post(tap: .cghidEventTap)
            }
            usleep(20_000)
        }
    case "dclick":
        guard let box = find(argument, role: fields.count > 2 ? fields[2] : nil)?.frame else { log("  NOT FOUND"); missed += 1; continue }
        let point = CGPoint(x: box.midX, y: box.midY)
        for state in [1, 2] {
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)!
                event.setIntegerValueField(.mouseEventClickState, value: Int64(state))
                event.post(tap: .cghidEventTap)
                usleep(40_000)
            }
        }
        usleep(900_000)
    case "shot":
        log("  screencapture \(run("/usr/sbin/screencapture", ["-x", out.appendingPathComponent(argument + ".png").path]))")
        dump(argument)
    case "sh": log("  exit \(run("/bin/bash", ["-c", argument]))")
    default: fatalError("unknown command \(fields[0])")
    }
}
log("done, missed=\(missed)")
