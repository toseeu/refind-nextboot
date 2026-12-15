// NextBootDialog — macOS 原生单窗口：选择启动项 + 决定是否重启（带真复选框）
//
// 用法: NextBootDialog <labels(制表符分隔)> <默认选中索引 0起> <默认勾选 0|1>
// stdout:
//   SET<TAB><index><TAB><bit>      仅设置       + 选中项索引 + 复选框是否勾选
//   REBOOT<TAB><index><TAB><bit>   设置并重启   + 选中项索引 + 复选框是否勾选
//   CANCEL                          关闭窗口/取消
//
// 架构（v2，根治两个历史问题）：
// 1) 列表用「自绘静态行」——每一行是一个固定的 NSView，点击选中、双击重启。
//    完全没有 NSTableView / NSScrollView，也就没有 scrollRowToVisible 这条
//    会导致内容位移的代码路径。选中任何行，所有行的位置都不可能变化。
// 2) 激活顺序：先把窗口显示出来 (orderFrontRegardless) 再 activate。
//    macOS 要求窗口已在屏幕上，activate 才能把它设为 key window；顺序反了
//    窗口就是非 key，候选灰、按钮灰、点击无反应（历史「全灰」问题的根因）。
// 观感跟随系统主题、无列头、全部一次展开、默认按钮「设置并重启」蓝色。

import AppKit

let args = CommandLine.arguments
let rawLabels = args.count > 1 ? args[1] : ""
let labels = rawLabels.isEmpty ? [] : rawLabels.components(separatedBy: "\t")
let defaultIndex: Int = {
    if args.count > 2, let n = Int(args[2]), n >= 0, n < labels.count { return n }
    return 0
}()
let defaultReopen = args.count > 3 && args[3] == "1"

let app = NSApplication.shared
app.setActivationPolicy(.regular)

// ---------- 自绘静态行：点击选中，双击「设置并重启」 ----------
final class BootRow: NSView {
    let index: Int
    let label: String
    var selected: Bool = false
    var onSelect: ((Int) -> Void)?
    var onDouble: (() -> Void)?
    private let text = NSTextField()

    init(index: Int, label: String, width: CGFloat, height: CGFloat) {
        self.index = index
        self.label = label
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        wantsLayer = true

        text.frame = NSRect(x: 8, y: 0, width: width - 16, height: height)
        text.stringValue = label
        text.isBezeled = false
        text.drawsBackground = false
        text.isEditable = false
        text.isSelectable = false
        text.font = NSFont.systemFont(ofSize: 13)
        text.isEnabled = false          // 文字不抢点击事件，交给本 view
        addSubview(text)
        applyStyle()
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    private func applyStyle() {
        if selected {
            layer?.backgroundColor = NSColor.selectedContentBackgroundColor.cgColor
            text.textColor = NSColor.alternateSelectedControlTextColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            text.textColor = .controlTextColor
        }
        needsDisplay = true
    }
    func setSelected(_ s: Bool) { selected = s; applyStyle() }

    override func mouseDown(with event: NSEvent) {
        onSelect?(index)
        let isDouble = event.clickCount >= 2
        if isDouble { onDouble?() }
    }
}

final class Controller: NSObject {
    let win: NSWindow
    let rows: [BootRow]
    let checkbox: NSButton
    let rebootBtn: NSButton
    var selectedIndex: Int

    init(labels: [String], defaultIndex: Int, checked: Bool) {
        self.labels = labels
        self.selectedIndex = defaultIndex

        let margin: CGFloat = 20
        let rowH: CGFloat = 22
        let gap: CGFloat = 2                       // 行间距，让选中块略有呼吸
        let contentW: CGFloat = 460
        let listPad: CGFloat = 4
        let listH: CGFloat = CGFloat(max(labels.count, 1)) * rowH + listPad
        let tableY: CGFloat = 116
        let titleY: CGFloat = tableY + listH + 10
        let h: CGFloat = titleY + 18 + 16

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: h),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "NextBoot"
        win = w

        let title = NSTextField(frame: NSRect(x: margin, y: titleY, width: contentW, height: 18))
        title.stringValue = "选择下次启动进入的系统："
        title.isBezeled = false; title.drawsBackground = false
        title.isEditable = false; title.isSelectable = false
        title.font = NSFont.systemFont(ofSize: 13)
        w.contentView!.addSubview(title)

        // 列表容器（普通 NSView，无滚动）：画一个系统风格边框
        let list = NSView(frame: NSRect(x: margin, y: tableY, width: contentW, height: listH))
        list.wantsLayer = true
        list.layer?.borderWidth = 1
        list.layer?.borderColor = NSColor.gridColor.cgColor
        list.layer?.cornerRadius = 3
        list.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        w.contentView!.addSubview(list)

        var built: [BootRow] = []
        for (i, lab) in labels.enumerated() {
            // 自下而上排列：第 0 项在最上
            let y = listH - listPad - CGFloat(i + 1) * rowH - CGFloat(i) * gap
            let row = BootRow(index: i, label: lab, width: contentW - 2, height: rowH)
            row.frame.origin.x = 1
            row.frame.origin.y = y
            list.addSubview(row)
            built.append(row)
        }
        rows = built

        let cb = NSButton(checkboxWithTitle: "再次登录时重新打开窗口", target: nil, action: nil)
        cb.frame = NSRect(x: margin, y: 82, width: 300, height: 20)
        cb.state = checked ? .on : .off
        checkbox = cb
        w.contentView!.addSubview(cb)

        let note = NSTextField(frame: NSRect(x: margin, y: 58, width: contentW, height: 18))
        note.stringValue = "不勾选：重启后不重新打开窗口；勾选状态仅记录在本机，供下次使用。"
        note.isBezeled = false; note.drawsBackground = false
        note.isEditable = false; note.isSelectable = false
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        w.contentView!.addSubview(note)

        let cancelBtn = NSButton(frame: NSRect(x: 90, y: 20, width: 90, height: 32))
        cancelBtn.title = "取消"; cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"
        w.contentView!.addSubview(cancelBtn)

        let setBtn = NSButton(frame: NSRect(x: 188, y: 20, width: 100, height: 32))
        setBtn.title = "仅设置"; setBtn.bezelStyle = .rounded
        w.contentView!.addSubview(setBtn)

        let rb = NSButton(frame: NSRect(x: 296, y: 20, width: 120, height: 32))
        rb.title = "设置并重启"; rb.bezelStyle = .rounded
        rb.keyEquivalent = "\r"
        w.contentView!.addSubview(rb)
        rebootBtn = rb

        super.init()
        cancelBtn.target = self; cancelBtn.action = #selector(cancel(_:))
        setBtn.target = self; setBtn.action = #selector(justSet(_:))
        rb.target = self; rb.action = #selector(reboot(_:))
        for row in rows {
            row.onSelect = { [weak self] i in self?.select(i) }
            row.onDouble = { [weak self] in self?.reboot(nil) }
        }
        if defaultIndex < rows.count { select(defaultIndex) }
    }
    // 仅用于编译器类型推断（init 里对 self.labels 的赋值已声明，这里补声明）
    let labels: [String]

    func select(_ i: Int) {
        selectedIndex = i
        for (j, row) in rows.enumerated() { row.setSelected(j == i) }
    }

    @objc func cancel(_ sender: Any?) { NSApp.stopModal(withCode: .init(rawValue: 0)) }
    @objc func justSet(_ sender: Any?) { NSApp.stopModal(withCode: .init(rawValue: 1)) }
    @objc func reboot(_ sender: Any?) { NSApp.stopModal(withCode: .init(rawValue: 2)) }
}

final class WinDelegate: NSObject, NSWindowDelegate {
    var onKey: (() -> Void)?
    func windowDidBecomeKey(_ notification: Notification) { onKey?() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.stopModal(withCode: .init(rawValue: 0))
        return false
    }
}

let ctrl = Controller(labels: labels, defaultIndex: defaultIndex, checked: defaultReopen)
let winDelegate = WinDelegate()
winDelegate.onKey = { ctrl.win.defaultButtonCell = ctrl.rebootBtn.cell as? NSButtonCell }
ctrl.win.delegate = winDelegate
ctrl.win.center()

// 关键顺序：先让窗口出现在屏幕上，再 activate —— 这样窗口才能成为 key，
// 候选与按钮才是激活色、点击才有响应（顺序反了就是「全灰点不动」）。
ctrl.win.makeKeyAndOrderFront(nil)
ctrl.win.orderFrontRegardless()
app.activate(ignoringOtherApps: true)

// 兜底：若首帧仍未成为 key，短暂等待并重试，确保进入模态前窗口已激活。
if !ctrl.win.isKeyWindow {
    let deadline = Date().addingTimeInterval(0.5)
    while Date() < deadline {
        app.activate(ignoringOtherApps: true)
        ctrl.win.makeKey()
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        if ctrl.win.isKeyWindow { break }
    }
}
ctrl.win.defaultButtonCell = ctrl.rebootBtn.cell as? NSButtonCell

let modal = app.runModal(for: ctrl.win)
ctrl.win.orderOut(nil)

let bit = ctrl.checkbox.state == .on ? "1" : "0"
let idx = String(ctrl.selectedIndex)
switch modal.rawValue {
case 1: print("SET\t" + idx + "\t" + bit)
case 2: print("REBOOT\t" + idx + "\t" + bit)
default: print("CANCEL")
}
fflush(stdout)
exit(0)
