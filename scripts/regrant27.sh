#!/bin/bash
# macOS 27+ 的「系统与 App 保护覆盖」授权辅助。
#
# 行为：
#  - 最近一次 launched trusted=true → 直接返回；
#  - 调用终端无辅助功能权限（无法驱动系统设置）→ 打印手动步骤并打开面板；
#  - 终端有辅助功能权限 → 受保护半自动：打开面板 → 添加 App → 覆盖系统保护 → 逐项确认 → 允许；
#    不删除任何已有条目；任何一步找不到控件就回退到手动引导。
#
# 环境变量（供测试/脚本覆盖）：
#  REGRANT_APP   App 路径（默认 ~/Applications/SelectTranslate.app）
#  REGRANT_LOG   日志路径（默认 ~/Library/Logs/SelectTranslate.log）
#  DRY_RUN=1     只探测/打印计划，不点击任何 UI
#  REGRANT_DUMP=1 打印面板控件树
set -euo pipefail

APP="${REGRANT_APP:-$HOME/Applications/SelectTranslate.app}"
BIN="$APP/Contents/MacOS/SelectTranslate"
LOG="${REGRANT_LOG:-$HOME/Library/Logs/SelectTranslate.log}"
OS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROBE="$ROOT/.tmp/regrant27-probe"

if [[ ! -x "$BIN" ]]; then
  echo "找不到 ${BIN}，请先运行 scripts/install.sh" >&2
  exit 1
fi
mkdir -p "$ROOT/.tmp"

log_trusted() {
  local last
  last="$(grep -E 'launched .*trusted=|accessibility granted' "$LOG" 2>/dev/null | tail -1 || true)"
  [[ "$last" == *"trusted=true"* || "$last" == *"accessibility granted"* ]]
}

if [[ -f "$LOG" ]] && log_trusted; then
  echo "✅ 划词翻译已获得授权（launched trusted=true / accessibility granted），无需重新授权。"
  exit 0
fi

cat > "${PROBE}.swift" <<'SWIFT'
import AppKit
import ApplicationServices
import CoreGraphics

let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "ax"
func arg(_ i: Int) -> String { args.count > i ? args[i] : "" }

func axValue(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success else { return nil }
    return v
}
func s(_ e: AXUIElement, _ a: String) -> String { (axValue(e, a) as? String) ?? "" }
func children(_ e: AXUIElement) -> [AXUIElement] { (axValue(e, kAXChildrenAttribute as String) as? [AXUIElement]) ?? [] }
func findAll(_ e: AXUIElement, _ depth: Int, _ pred: (AXUIElement) -> Bool, _ out: inout [AXUIElement]) {
    if pred(e) { out.append(e) }
    guard depth < 26 else { return }
    for c in children(e) { findAll(c, depth + 1, pred, &out) }
}
func findFirst(_ e: AXUIElement, _ depth: Int, _ pred: (AXUIElement) -> Bool) -> AXUIElement? {
    var out: [AXUIElement] = []
    findAll(e, depth, pred, &out)
    return out.first
}
func press(_ e: AXUIElement) -> AXError { AXUIElementPerformAction(e, kAXPressAction as CFString) }
func frame(_ e: AXUIElement) -> CGRect? {
    guard let p = axValue(e, kAXPositionAttribute as String), let sz = axValue(e, kAXSizeAttribute as String) else { return nil }
    var pt = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &pt)
    AXValueGetValue(unsafeBitCast(sz, to: AXValue.self), .cgSize, &size)
    return CGRect(origin: pt, size: size)
}
let src = CGEventSource(stateID: .combinedSessionState)
func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
    let d = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true); d?.flags = flags; d?.post(tap: .cghidEventTap)
    usleep(50_000)
    let u = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false); u?.flags = flags; u?.post(tap: .cghidEventTap)
}
func typeString(_ text: String) {
    for scalar in text.unicodeScalars {
        var unit = UniChar(scalar.value)
        let d = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true); d?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit); d?.post(tap: .cghidEventTap)
        let u = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false); u?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit); u?.post(tap: .cghidEventTap)
        usleep(8_000)
    }
}
func click(_ p: CGPoint) {
    CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(80_000)
    CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(80_000)
    CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
}
func cancelUI() { key(53); usleep(250_000); key(53); usleep(250_000) }
func fail(_ message: String, _ rc: Int32 = 2) -> Never {
    print(message)
    exit(rc)
}

if mode == "ax" {
    print("AX=\(AXIsProcessTrusted() ? 1 : 0)")
    exit(0)
}

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first else {
    fail("NO_SETTINGS")
}
app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
usleep(900_000)
let ax = AXUIElementCreateApplication(app.processIdentifier)

func mainWindow() -> AXUIElement? {
    let windows = (axValue(ax, kAXWindowsAttribute as String) as? [AXUIElement]) ?? []
    return windows.first(where: {
        let t = s($0, kAXTitleAttribute as String)
        return t.contains("保护覆盖") || t.contains("辅助功能") || t.contains("Accessibility")
    }) ?? windows.first(where: { s($0, kAXIdentifierAttribute as String) == "Main" })
}
func rowNames() -> [String] {
    guard let win = mainWindow() else { return [] }
    var texts: [AXUIElement] = []
    findAll(win, 0, {
        s($0, kAXRoleAttribute as String) == "AXStaticText" && s($0, kAXIdentifierAttribute as String).hasSuffix("_Title")
    }, &texts)
    return texts.map { s($0, kAXValueAttribute as String) }
}
func hasRow(displayName: String, bundleFile: String) -> Bool {
    var candidates = [displayName, bundleFile].filter { !$0.isEmpty }.map { $0.lowercased() }
    // 真实 App 历史上可能以这些名字出现在面板里（含同 bundle id 的测试包装器名）
    let isRealApp = bundleFile.lowercased().contains("selecttranslate")
        || displayName.lowercased().contains("selecttranslate")
        || displayName.contains("划词")
    if isRealApp {
        candidates += ["selecttranslate", "划词翻译", "e2eumbrella"]
    }
    for row in rowNames() {
        if candidates.contains(row.lowercased()) { return true }
    }
    return false
}
func buttons() -> [(String, String, String, AXUIElement)] {
    var els: [AXUIElement] = []
    findAll(ax, 0, { s($0, kAXRoleAttribute as String) == "AXButton" }, &els)
    return els.map { (s($0, kAXTitleAttribute as String), s($0, kAXDescriptionAttribute as String), s($0, kAXIdentifierAttribute as String), $0) }
}
func anyButton(contains text: String, in root: AXUIElement? = nil) -> AXUIElement? {
    let target = text.replacingOccurrences(of: " ", with: "")
    let scope = root ?? ax
    var out: [AXUIElement] = []
    findAll(scope, 0, {
        guard s($0, kAXRoleAttribute as String) == "AXButton" else { return false }
        let t = s($0, kAXTitleAttribute as String).replacingOccurrences(of: " ", with: "")
        let d = s($0, kAXDescriptionAttribute as String).replacingOccurrences(of: " ", with: "")
        return t.contains(target) || d.contains(target)
    }, &out)
    return out.first
}

let appPath = arg(2)
let displayName = arg(3)
let bundleFile = arg(4)

switch mode {
case "dump":
    if let win = mainWindow() {
        print("PANE_TITLE=\(s(win, kAXTitleAttribute as String))")
    } else {
        print("PANE_TITLE=<none>")
    }
    print("ROWS=\(rowNames().joined(separator: ","))")
    for b in buttons() where !b.0.isEmpty || !b.1.isEmpty {
        print("BUTTON t='\(b.0)' d='\(b.1)' id='\(b.2)'")
    }
    exit(0)

case "status":
    let pane = mainWindow() != nil
    let row = hasRow(displayName: displayName, bundleFile: bundleFile)
    print("PANE=\(pane ? "YES" : "NO") ROW=\(row ? "YES" : "NO") ROWS=\(rowNames().joined(separator: ","))")
    exit(0)

case "plan":
    let row = hasRow(displayName: displayName, bundleFile: bundleFile)
    let addBtn = findFirst(mainWindow() ?? ax, 0, {
        let role = s($0, kAXRoleAttribute as String)
        return (role == "AXButton" || role == "AXMenuButton")
            && (s($0, kAXDescriptionAttribute as String) == "添加" || s($0, kAXTitleAttribute as String) == "添加" || s($0, kAXIdentifierAttribute as String) == "plus")
    })
    print("PLAN app=\(appPath) displayName=\(displayName) bundleFile=\(bundleFile)")
    print("PLAN rowExists=\(row ? "YES" : "NO") addButton=\(addBtn != nil ? "YES" : "NO")")
    if row {
        print("PLAN 已存在条目：不会删除/重加，改为提示手动检查")
    } else {
        print("PLAN 步骤：打开面板 → 点「添加」→ 文件框 ⌘⇧G 输入路径 → 确认添加 → 覆盖系统保护 → 逐项「好」→ 允许系统与App保护覆盖")
    }
    exit(0)

case "add":
    let root = mainWindow()
    guard let root else { fail("NO_PANE") }
    if hasRow(displayName: displayName, bundleFile: bundleFile) { fail("ROW_EXISTS", 3) }

    // 1. 点「添加」：列表为空时是普通按钮，有条目时是 AXMenuButton（菜单里有「最近请求」/「选取App…」）
    guard let add = findFirst(root, 0, {
        let role = s($0, kAXRoleAttribute as String)
        return (role == "AXButton" || role == "AXMenuButton")
            && (s($0, kAXDescriptionAttribute as String) == "添加" || s($0, kAXTitleAttribute as String) == "添加" || s($0, kAXIdentifierAttribute as String) == "plus")
    }) else { fail("NO_ADD_BUTTON") }
    _ = press(add)
    usleep(1_000_000)
    func panelOpen() -> Bool { findFirst(ax, 0, { s($0, kAXIdentifierAttribute as String) == "open-panel" }) != nil }
    if !panelOpen() {
        // 菜单按钮：选择「选取App…」/「选择 App…」
        if let choose = findFirst(ax, 0, {
            guard s($0, kAXRoleAttribute as String) == "AXMenuItem" else { return false }
            let t = s($0, kAXTitleAttribute as String).replacingOccurrences(of: " ", with: "")
            let d = s($0, kAXDescriptionAttribute as String).replacingOccurrences(of: " ", with: "")
            return t.contains("选取App") || t.contains("选择App") || d.contains("选取App") || d.contains("选择App")
        }) {
            _ = press(choose)
            usleep(1_400_000)
        }
    }
    guard panelOpen() else {
        cancelUI(); fail("NO_OPEN_PANEL")
    }
    print("STEP opened-file-panel")

    // 2. ⌘⇧G → 输入路径
    key(5, [.maskCommand, .maskShift])
    usleep(1_300_000)
    guard let pathField = findFirst(ax, 0, { s($0, kAXIdentifierAttribute as String) == "PathTextField" }) else {
        cancelUI(); fail("NO_PATH_FIELD")
    }
    let path = appPath
    // 直接写 AXValue；若回读不一致再回退到键盘输入（避免键盘输入干扰「前往文件夹」自动补全）
    _ = AXUIElementSetAttributeValue(pathField, kAXValueAttribute as CFString, path as CFString)
    usleep(250_000)
    if s(pathField, kAXValueAttribute as String) != path {
        if let f = frame(pathField) { click(CGPoint(x: f.midX, y: f.midY)) }
        usleep(300_000)
        key(0, [.maskCommand])
        usleep(150_000)
        typeString(path)
        usleep(450_000)
    }
    guard s(pathField, kAXValueAttribute as String) == path else {
        cancelUI(); fail("PATH_SET_FAILED")
    }
    print("STEP typed-path")

    // 3. 回车确认路径（必要时多按一次 / 点「前往」）
    key(36)
    usleep(1_600_000)
    if findFirst(ax, 0, { s($0, kAXIdentifierAttribute as String) == "GoToWindow" }) != nil {
        key(36)
        usleep(1_200_000)
    }
    if findFirst(ax, 0, { s($0, kAXIdentifierAttribute as String) == "GoToWindow" }) != nil {
        if let go = anyButton(contains: "前往") { _ = press(go); usleep(1_400_000) }
    }
    if findFirst(ax, 0, { s($0, kAXIdentifierAttribute as String) == "GoToWindow" }) != nil {
        cancelUI(); fail("GOTO_FAILED")
    }
    print("STEP navigated")

    // 4. 文件框「添加」按钮（OKButton）
    guard let ok = findFirst(ax, 0, {
        s($0, kAXRoleAttribute as String) == "AXButton" && s($0, kAXIdentifierAttribute as String) == "OKButton"
    }), (axValue(ok, kAXEnabledAttribute as String) as? Bool) != false else {
        cancelUI(); fail("OK_BUTTON_UNAVAILABLE")
    }
    _ = press(ok)
    usleep(1_900_000)
    print("STEP selected-app")

    // 5. 选择范围弹窗 → 「覆盖系统保护」
    guard let bypass = anyButton(contains: "覆盖系统保护") else { cancelUI(); fail("NO_OVERRIDE_BUTTON") }
    _ = press(bypass)
    usleep(1_700_000)
    print("STEP override-selected")

    // 6. 逐项确认「好，…」
    for round in 0..<10 {
        var oks: [AXUIElement] = []
        findAll(ax, 0, {
            guard s($0, kAXRoleAttribute as String) == "AXButton" else { return false }
            let t = s($0, kAXTitleAttribute as String), d = s($0, kAXDescriptionAttribute as String)
            return t == "好" || d == "好" || d.hasPrefix("好，")
        }, &oks)
        if oks.isEmpty { print("STEP acknowledged round=\(round)"); break }
        for b in oks { _ = press(b); usleep(500_000) }
    }

    // 7. 允许系统与 App 保护覆盖
    guard let allow = anyButton(contains: "允许系统与App保护覆盖") else { fail("NO_ALLOW_BUTTON") }
    let enabled = (axValue(allow, kAXEnabledAttribute as String) as? Bool) ?? false
    guard enabled else { cancelUI(); fail("ALLOW_BUTTON_DISABLED") }
    _ = press(allow)
    usleep(2_200_000)
    print("STEP allow-pressed")

    // 若系统中还有认证/安全输入框，提示需要用户确认；脚本随后会通过日志校验
    var secure: [AXUIElement] = []
    findAll(ax, 0, {
        s($0, kAXRoleAttribute as String) == "AXTextField" && s($0, kAXSubroleAttribute as String) == "AXSecureTextField"
    }, &secure)
    if !secure.isEmpty { print("AUTH_HINT secure-field-present") }
    print("ADD_FLOW_DONE")
    exit(0)

default:
    fail("UNKNOWN_MODE")
}
SWIFT

echo "==> macOS ${OS_MAJOR}：使用「系统与 App 保护覆盖」面板授权"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
  -module-cache-path "$ROOT/.tmp/modcache" "${PROBE}.swift" -o "$PROBE" || {
    echo "编译探测工具失败" >&2
    exit 1
  }

AXTRUST="$("$PROBE" ax)"
if [[ "$AXTRUST" != "AX=1" ]]; then
  echo "⚠️ 当前终端没有「系统与 App 保护覆盖 / 辅助功能」权限，无法自动点击系统设置。"
  echo "   请手动操作："
  echo "   1) 系统设置 → 隐私与安全性 → 系统与 App 保护覆盖"
  echo "   2) 点列表左下角 + → 选取 ${APP} → 添加"
  echo "   3) 点「覆盖系统保护」→ 逐项点「好」→「允许系统与 App 保护覆盖」"
  echo "   （控制范围选「控制整台 Mac 和所有 App」，时机选「始终」）"
  if [[ "${DRY_RUN:-0}" != "1" ]]; then
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  fi
  exit 0
fi

if [[ "${REGRANT_DUMP:-0}" == "1" ]]; then
  "$PROBE" dump || true
  exit 0
fi

if [[ "${DRY_RUN:-0}" != "1" ]]; then
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  sleep 2
else
  # 读取态也需要面板窗口存在
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  sleep 2
fi

DISPLAY_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$APP/Contents/Info.plist" 2>/dev/null || true)"
[[ -n "$DISPLAY_NAME" ]] || DISPLAY_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$APP/Contents/Info.plist" 2>/dev/null || true)"
BUNDLE_FILE="$(basename "$APP" .app)"

STATUS="$("$PROBE" status "$APP" "$DISPLAY_NAME" "$BUNDLE_FILE")"
echo "  $STATUS"
if grep -q "ROW=YES" <<<"$STATUS"; then
  echo "⚠️ 面板中已有该 App 的条目，但最近一次启动仍未授权（trusted=false）。"
  echo "   为避免破坏已有条目，不自动删除/重加；请在面板里点该行右侧的 ⓘ 检查权限状态，或手动移除后重新添加。"
  if [[ "${DRY_RUN:-0}" != "1" ]]; then
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  fi
  exit 0
fi

if [[ "${DRY_RUN:-0}" == "1" ]]; then
  "$PROBE" plan "$APP" "$DISPLAY_NAME" "$BUNDLE_FILE" || true
  echo "DRY_RUN=1：未点击任何控件。"
  exit 0
fi

if "$PROBE" add "$APP" "$DISPLAY_NAME" "$BUNDLE_FILE"; then
  :
else
  echo "⚠️ 自动添加未完成（控件未找到或系统弹窗需要确认）。请按上面的手动步骤操作。"
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  exit 0
fi

# 重启 App 校验（只杀指定路径的进程，避免误杀其他实例）
for pid in $(pgrep -f "^${BIN}" 2>/dev/null || true); do
  kill "$pid" 2>/dev/null || true
done
sleep 0.6
open -n "$APP" --args --log "$LOG" >/dev/null 2>&1 || open "$APP" >/dev/null 2>&1 || true
for _ in $(seq 1 120); do
  sleep 0.5
  if [[ -f "$LOG" ]] && log_trusted; then
    echo "✅ 已重新授权：划词按钮应该恢复了。"
    echo "   截图翻译还需要「屏幕录制」权限：系统设置 → 隐私与安全性 → 屏幕录制与系统录音 → 勾选「划词翻译」→ 重启 App。"
    exit 0
  fi
done
echo "⚠️ 授权看起来尚未生效（未看到 launched trusted=true）。"
echo "   若系统弹出了密码 / Touch ID 确认，请先完成确认后重试 scripts/regrant.sh；"
echo "   或手动检查：系统设置 → 隐私与安全性 → 系统与 App 保护覆盖 → 划词翻译。"
exit 0
