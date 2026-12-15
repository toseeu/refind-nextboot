// NextBootDialog — macOS 原生重启确认对话框（带真复选框）
//
// 用法: NextBootDialog <已选择项文字> <默认勾选 0|1>
// stdout:
//   SET<TAB>0|1     仅设置       + 复选框是否勾选
//   REBOOT<TAB>0|1  设置并重启   + 复选框是否勾选
//   CANCEL          关闭窗口/取消
//
// 复选框「再次登录时重新打开窗口」只由调用方存到 NextBoot 本机偏好，
// 本工具绝不读写系统 TALLogoutSavesState。

import AppKit

let args = CommandLine.arguments
let chosenText = args.count > 1 ? args[1] : ""
let defaultReopen = args.count > 2 && args[2] == "1"

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

final class Controller: NSObject {
    let win: NSWindow
    let checkbox: NSButton

    init(chosen: String, checked: Bool) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 198),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "NextBoot"
        w.isMovableByWindowBackground = true
        win = w

        // 顶部说明（已选择项 + 是否重启）
        let msg = NSTextField(frame: NSRect(x: 20, y: 132, width: 430, height: 52))
        msg.stringValue = "已选择：" + chosen + "\n\n是否设置后立即重启？"
        msg.isBezeled = false
        msg.drawsBackground = false
        msg.isEditable = false
        msg.isSelectable = false
        msg.font = NSFont.systemFont(ofSize: 13)
        msg.lineBreakMode = .byWordWrapping
        msg.maximumNumberOfLines = 3
        w.contentView!.addSubview(msg)

        // 两个按钮（同一行）
        let setBtn = NSButton(frame: NSRect(x: 180, y: 88, width: 120, height: 32))
        setBtn.title = "仅设置"
        setBtn.bezelStyle = .rounded
        setBtn.action = #selector(justSet(_:))
        w.contentView!.addSubview(setBtn)

        let rebootBtn = NSButton(frame: NSRect(x: 310, y: 88, width: 140, height: 32))
        rebootBtn.title = "设置并重启"
        rebootBtn.bezelStyle = .rounded
        rebootBtn.keyEquivalent = "\r"
        rebootBtn.action = #selector(reboot(_:))
        w.contentView!.addSubview(rebootBtn)

        // 按钮下方一行：真复选框 + 说明文字
        let cb = NSButton(checkboxWithTitle: "再次登录时重新打开窗口", target: nil, action: nil)
        cb.frame = NSRect(x: 20, y: 52, width: 430, height: 20)
        cb.state = checked ? .on : .off
        checkbox = cb
        w.contentView!.addSubview(cb)

        let note = NSTextField(frame: NSRect(x: 38, y: 18, width: 414, height: 30))
        note.stringValue = "不勾选：重启后不重新打开窗口；勾选状态仅记录在本机，供下次使用。"
        note.isBezeled = false
        note.drawsBackground = false
        note.isEditable = false
        note.isSelectable = false
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 2
        w.contentView!.addSubview(note)

        super.init()
        setBtn.target = self
        rebootBtn.target = self
    }

    @objc func justSet(_ sender: Any) { NSApp.stopModal(withCode: .init(rawValue: 1)) }
    @objc func reboot(_ sender: Any) { NSApp.stopModal(withCode: .init(rawValue: 2)) }
}

final class WinDelegate: NSObject, NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.stopModal(withCode: .init(rawValue: 0))   // 关窗 = CANCEL
        return false
    }
}

let ctrl = Controller(chosen: chosenText, checked: defaultReopen)
let winDelegate = WinDelegate()
ctrl.win.delegate = winDelegate
ctrl.win.center()
ctrl.win.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)

let modal = app.runModal(for: ctrl.win)
ctrl.win.orderOut(nil)

let bit = ctrl.checkbox.state == .on ? "1" : "0"
switch modal.rawValue {
case 1: print("SET\t" + bit)
case 2: print("REBOOT\t" + bit)
default: print("CANCEL")
}
fflush(stdout)
exit(0)
