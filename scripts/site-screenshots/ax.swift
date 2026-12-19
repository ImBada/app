import AppKit
import ApplicationServices

// Small AX/CG helper that drives one app by pid without mouse or keyboard input.
// Everything goes through Accessibility actions on that app's own elements.
// ax wins <pid>                         CG windows (id layer x y w h name)
// ax axwins <pid>                       AX windows (index title x y w h)
// ax frame <pid> <winIdx> x y w h       set AX window position/size
// ax tree <pid> <winIdx> [depth]        dump AX tree
// ax find <pid> <winIdx> <text>         list elements whose title/desc/id/value contains text
// ax pressf <pid> <winIdx> <text> [n]   press nth element matching text
// ax pressx <pid> <winIdx> <label> [n]  press nth button whose title or description is exactly label
// ax menu <pid> <item1> [item2 ...]     press menu bar path
// ax raise <pid> <winIdx>               AXRaise window
// ax pressin <pid> <winIdx> <dx> <dy>   press the smallest pressable element at a window-relative point
// ax waitfor <pid> <winIdx> <text> <s>  wait until an element matching text exists
// ax gone <pid> <winIdx> <text> <s>     wait until no element matches text
// ax pressw <pid> <winIdx> <text> <s>   wait until an element matches text, then press it
// ax waitwin <pid> <title> <s>          wait for a window whose title contains text; print its index
// ax index <pid> <x> <y>                AX index of the window whose origin is x,y
// ax cgid <pid> <x> <y>                 CGWindowID of the window whose origin is x,y
//
// <winIdx> is an AX window index, or @x,y for the window whose top-left corner is at x,y.
// AX indexes change as windows open and take focus, so @x,y saves a separate lookup.

func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}
func str(_ e: AXUIElement, _ a: String) -> String { (attr(e, a) as? String) ?? "" }
func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func pos(_ e: AXUIElement) -> CGPoint {
    guard let v = attr(e, kAXPositionAttribute) else { return .zero }
    var p = CGPoint.zero; AXValueGetValue(v as! AXValue, .cgPoint, &p); return p
}
func size(_ e: AXUIElement) -> CGSize {
    guard let v = attr(e, kAXSizeAttribute) else { return .zero }
    var s = CGSize.zero; AXValueGetValue(v as! AXValue, .cgSize, &s); return s
}
func actions(_ e: AXUIElement) -> [String] {
    var a: CFArray?
    AXUIElementCopyActionNames(e, &a)
    return (a as? [String]) ?? []
}
func describe(_ e: AXUIElement) -> String {
    let p = pos(e), s = size(e)
    var parts = [str(e, kAXRoleAttribute)]
    for k in [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXHelpAttribute] {
        let v = str(e, k); if !v.isEmpty { parts.append("\(k.replacingOccurrences(of: "AX", with: ""))=\(v)") }
    }
    if let v = attr(e, kAXValueAttribute) { parts.append("value=\(String(describing: v).prefix(60))") }
    parts.append("@\(Int(p.x)),\(Int(p.y)) \(Int(s.width))x\(Int(s.height))")
    let acts = actions(e).filter { $0 != "AXScrollToVisible" && $0 != "AXShowDefaultUI" && $0 != "AXShowAlternateUI" }
    if !acts.isEmpty { parts.append("[\(acts.joined(separator: ","))]") }
    return parts.joined(separator: " ")
}
func app(_ pid: Int32) -> AXUIElement {
    let a = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(a, 3)
    return a
}
func windows(_ pid: Int32) -> [AXUIElement] { (attr(app(pid), kAXWindowsAttribute) as? [AXUIElement]) ?? [] }
/// The window an argument names: an AX index, or "@x,y" for the window at that origin.
func window(_ pid: Int32, _ spec: String) -> AXUIElement? {
    let ws = windows(pid)
    if spec.hasPrefix("@") {
        let xy = spec.dropFirst().split(separator: ",").compactMap { Double($0) }
        guard xy.count == 2 else { return nil }
        return ws.first { pos($0) == CGPoint(x: xy[0], y: xy[1]) }
    }
    guard let i = Int(spec), i < ws.count else { return nil }
    return ws[i]
}
func root(_ pid: Int32, _ spec: String) -> AXUIElement {
    if spec == "app" { return app(pid) }
    guard let w = window(pid, spec) else { print("no window \(spec)"); exit(1) }
    return w
}
func first(_ root: AXUIElement, _ t: String) -> AXUIElement? {
    var found: AXUIElement?
    walk(root, 0, 30) { e, _ in if found == nil, matches(e, t) { found = e } }
    return found
}

func walk(_ e: AXUIElement, _ depth: Int, _ max: Int, _ f: (AXUIElement, Int) -> Void) {
    f(e, depth)
    if depth >= max { return }
    for c in children(e) { walk(c, depth + 1, max, f) }
}
func matches(_ e: AXUIElement, _ t: String) -> Bool {
    for k in [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXHelpAttribute] where str(e, k).localizedCaseInsensitiveContains(t) { return true }
    if let v = attr(e, kAXValueAttribute) as? String, v.localizedCaseInsensitiveContains(t) { return true }
    return false
}
func press(_ e: AXUIElement) -> Bool {
    var cur: AXUIElement? = e
    while let c = cur {
        if actions(c).contains(kAXPressAction) {
            let r = AXUIElementPerformAction(c, kAXPressAction as CFString)
            print("press \(describe(c)) -> \(r.rawValue)")
            return r == .success || r.rawValue == -25204
        }
        cur = attr(c, kAXParentAttribute) as! AXUIElement?
    }
    print("no pressable element"); return false
}

let args = CommandLine.arguments
guard args.count >= 3, let pid = Int32(args[2]) else { print("usage"); exit(2) }
switch args[1] {
case "wins":
    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as! [[String: Any]]
    for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
        let b = w[kCGWindowBounds as String] as! [String: CGFloat]
        let on = (w[kCGWindowIsOnscreen as String] as? Bool) ?? false
        print(w[kCGWindowNumber as String]!, "L\(w[kCGWindowLayer as String]!)", on ? "on" : "off", Int(b["X"]!), Int(b["Y"]!), Int(b["Width"]!), Int(b["Height"]!), w[kCGWindowName as String] ?? "")
    }
case "axwins":
    for (i, w) in windows(pid).enumerated() { print(i, describe(w)) }
case "frame":
    let w = root(pid, args[3])
    var p = CGPoint(x: Double(args[4])!, y: Double(args[5])!)
    // A size of 0 0 keeps the current size (deck windows size themselves).
    var s = CGSize(width: Double(args[6])!, height: Double(args[7])!)
    if s.width > 0 { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!) }
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
    if s.width > 0 { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!) }
    print(describe(w))
case "raise":
    let w = root(pid, args[3])
    print(AXUIElementPerformAction(w, kAXRaiseAction as CFString).rawValue)
case "tree":
    let max = args.count > 4 ? Int(args[4])! : 12
    walk(root(pid, args[3]), 0, max) { e, d in print(String(repeating: "  ", count: d) + describe(e)) }
case "find", "pressf", "pressx":
    var found: [AXUIElement] = []
    walk(root(pid, args[3]), 0, 30) { e, _ in
        if args[1] == "pressx" {
            // Exact title or description, on an element that can be pressed.
            if actions(e).contains(kAXPressAction),
               str(e, kAXTitleAttribute) == args[4] || str(e, kAXDescriptionAttribute) == args[4] { found.append(e) }
        } else if matches(e, args[4]) { found.append(e) }
    }
    if args[1] == "find" { for e in found { print(describe(e)) } }
    else {
        let n = args.count > 5 ? Int(args[5])! : 0
        guard n < found.count else { print("not found"); exit(1) }
        exit(press(found[n]) ? 0 : 1)
    }
case "pressin":
    // pressin <pid> <winIdx> <dx> <dy>: press the smallest pressable element of that window
    // containing the point, given relative to the window's top-left corner.
    let w = root(pid, args[3])
    let o = pos(w)
    let pt = CGPoint(x: o.x + Double(args[4])!, y: o.y + Double(args[5])!)
    var best: AXUIElement?
    var bestArea = Double.infinity
    walk(w, 0, 30) { e, _ in
        let p = pos(e), s = size(e)
        guard actions(e).contains(kAXPressAction), CGRect(origin: p, size: s).contains(pt) else { return }
        let area = Double(s.width * s.height)
        if area < bestArea { best = e; bestArea = area }
    }
    guard let b = best else { print("nothing pressable there"); exit(1) }
    exit(press(b) ? 0 : 1)
case "waitfor":
    // waitfor <pid> <winIdx> <text> <seconds>: wait until an element matching text exists.
    let deadline = Date().addingTimeInterval(Double(args[5])!)
    while Date() < deadline {
        if let w = window(pid, args[3]), let f = first(w, args[4]) { print(describe(f)); exit(0) }
        usleep(100_000)
    }
    print("timed out waiting for \(args[4])"); exit(1)
case "pressw":
    let deadline = Date().addingTimeInterval(Double(args[5])!)
    while Date() < deadline {
        if let w = window(pid, args[3]), let f = first(w, args[4]) { exit(press(f) ? 0 : 1) }
        usleep(50_000)
    }
    print("timed out waiting for \(args[4])"); exit(1)
case "gone":
    let deadline = Date().addingTimeInterval(Double(args[5])!)
    while Date() < deadline {
        if let w = window(pid, args[3]), first(w, args[4]) == nil { exit(0) }
        usleep(100_000)
    }
    print("\(args[4]) is still there"); exit(1)
case "waitwin":
    let deadline = Date().addingTimeInterval(Double(args[4])!)
    while Date() < deadline {
        if let i = windows(pid).firstIndex(where: { str($0, kAXTitleAttribute).contains(args[3]) }) { print(i); exit(0) }
        usleep(50_000)
    }
    print("no window titled \(args[3])"); exit(1)
case "index":
    // index <pid> <x> <y>: AX index of the window whose top-left corner is at x,y.
    for (i, w) in windows(pid).enumerated() where pos(w) == CGPoint(x: Double(args[3])!, y: Double(args[4])!) {
        print(i); exit(0)
    }
    exit(1)
case "cgid":
    // cgid <pid> <x> <y>: CGWindowID of the on-screen window whose top-left corner is at x,y.
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
    for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
        let b = w[kCGWindowBounds as String] as! [String: CGFloat]
        if b["X"]! == CGFloat(Double(args[3])!) && b["Y"]! == CGFloat(Double(args[4])!) {
            print(w[kCGWindowNumber as String]!); exit(0)
        }
    }
    exit(1)
case "menu":
    var cur: AXUIElement = attr(app(pid), kAXMenuBarAttribute) as! AXUIElement
    let path = Array(args.dropFirst(3))
    for (i, title) in path.enumerated() {
        let items = children(cur).flatMap { str($0, kAXRoleAttribute) == "AXMenu" ? children($0) : [$0] }
        guard let m = items.first(where: { str($0, kAXTitleAttribute) == title }) else {
            print("missing \(title); have:", items.map { str($0, kAXTitleAttribute) }); exit(1)
        }
        if i == path.count - 1 { print(AXUIElementPerformAction(m, kAXPressAction as CFString).rawValue) }
        else { cur = m }
    }
default:
    print("unknown command"); exit(2)
}
