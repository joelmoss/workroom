// Compares the accessibility text interface of the two editors in the Editor check app.
import AppKit
import ApplicationServices

print("trusted:", AXIsProcessTrusted())
guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.workroom.spike.editorcheck").first
else { print("app not running"); exit(1) }
let root = AXUIElementCreateApplication(app.processIdentifier)

func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
  var v: AnyObject?
  return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}
func param(_ e: AXUIElement, _ a: String, _ arg: AnyObject) -> (AXError, AnyObject?) {
  var v: AnyObject?
  let err = AXUIElementCopyParameterizedAttributeValue(e, a as CFString, arg, &v)
  return (err, v)
}
func find(_ e: AXUIElement, id: String) -> AXUIElement? {
  if (attr(e, "AXIdentifier") as? String) == id { return e }
  for c in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] { if let f = find(c, id: id) { return f } }
  return nil
}
func rangeValue(_ r: NSRange) -> AXValue {
  var cf = CFRange(location: r.location, length: r.length)
  return AXValueCreate(.cfRange, &cf)!
}
func show(_ v: AnyObject?) -> String {
  guard let v else { return "nil" }
  if CFGetTypeID(v) == AXValueGetTypeID() {
    let ax = v as! AXValue
    switch AXValueGetType(ax) {
    case .cfRange: var r = CFRange(); AXValueGetValue(ax, .cfRange, &r); return "{\(r.location), \(r.length)}"
    case .cgRect: var r = CGRect(); AXValueGetValue(ax, .cgRect, &r); return "rect(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)))"
    case .cgPoint: var p = CGPoint(); AXValueGetValue(ax, .cgPoint, &p); return "pt(\(Int(p.x)),\(Int(p.y)))"
    default: return "\(ax)"
    }
  }
  if let s = v as? String { return "\"\(s.replacingOccurrences(of: "\n", with: "⏎"))\"" }
  if let a = v as? NSAttributedString { return "attr\"\(a.string.replacingOccurrences(of: "\n", with: "⏎"))\"" }
  return "\(v)"
}

for id in ["cetv", "reference"] {
  guard let e = find(root, id: id) else { print(id, "not found"); continue }
  print("\n=== \(id)")
  var names: CFArray?
  AXUIElementCopyAttributeNames(e, &names)
  var pnames: CFArray?
  AXUIElementCopyParameterizedAttributeNames(e, &pnames)
  print("attributes:", (names as? [String] ?? []).sorted().joined(separator: ", "))
  print("parameterized:", (pnames as? [String] ?? []).sorted().joined(separator: ", "))
  for a in ["AXRole", "AXRoleDescription", "AXNumberOfCharacters", "AXSelectedTextRange", "AXSelectedText",
            "AXInsertionPointLineNumber", "AXVisibleCharacterRange", "AXFocused"] {
    print("  \(a):", show(attr(e, a)))
  }
  let value = (attr(e, "AXValue") as? String) ?? ""
  let ns = value as NSString
  let vo = ns.range(of: "// 4. VoiceOver").location
  let rocket = ns.range(of: "🚀").location
  let jp = ns.range(of: "日本語").location
  print("  value length:", ns.length, " '// 4.' at", vo, " rocket at", rocket)
  let (_, lineV) = param(e, "AXLineForIndex", vo as NSNumber)
  print("  AXLineForIndex(\(vo)):", show(lineV))
  if let line = lineV as? Int {
    let (_, r) = param(e, "AXRangeForLine", line as NSNumber)
    print("  AXRangeForLine(\(line)):", show(r))
    if let r { let (_, s) = param(e, "AXStringForRange", r); print("  AXStringForRange:", show(s)) }
  }
  let (_, b) = param(e, "AXBoundsForRange", rangeValue(NSRange(location: vo, length: 5)))
  print("  AXBoundsForRange(\(vo),5):", show(b))
  let (_, rr) = param(e, "AXRangeForIndex", rocket as NSNumber)
  print("  AXRangeForIndex(rocket \(rocket)) [composed char]:", show(rr))
  let (_, sj) = param(e, "AXStringForRange", rangeValue(NSRange(location: jp, length: 3)))
  print("  AXStringForRange(日本語):", show(sj))
  let (_, st) = param(e, "AXStyleRangeForIndex", vo as NSNumber)
  print("  AXStyleRangeForIndex(\(vo)):", show(st))
  let (aerr, astr) = param(e, "AXAttributedStringForRange", rangeValue(NSRange(location: vo, length: 15)))
  print("  AXAttributedStringForRange:", aerr == .success ? show(astr) : "error \(aerr.rawValue)")
  if let b, CFGetTypeID(b) == AXValueGetTypeID() {
    var rect = CGRect(); AXValueGetValue(b as! AXValue, .cgRect, &rect)
    var p = CGPoint(x: rect.midX, y: rect.midY)
    let (_, rp) = param(e, "AXRangeForPosition", AXValueCreate(.cgPoint, &p)!)
    print("  AXRangeForPosition(mid of '// 4.'):", show(rp))
  }
  // Move the selection through accessibility, as VoiceOver does, and read it back.
  let target = NSRange(location: vo + 3, length: 0)
  let setErr = AXUIElementSetAttributeValue(e, "AXSelectedTextRange" as CFString, rangeValue(target))
  print("  set AXSelectedTextRange(\(target.location),0):", setErr == .success ? "ok" : "error \(setErr.rawValue)",
        "→ reads back", show(attr(e, "AXSelectedTextRange")), " line", show(attr(e, "AXInsertionPointLineNumber")))
}
