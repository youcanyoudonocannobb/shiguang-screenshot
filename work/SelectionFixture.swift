import AppKit

final class FixtureDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 260, y: 260, width: 680, height: 300),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "拾光划词翻译测试窗口"
        let text = """
        拾光划词翻译测试

        A selected sentence for translation.
        这是用于验证选区和快捷键的无隐私测试内容。
        """
        let textView = NSTextView(frame: window.contentView!.bounds)
        textView.string = text
        textView.font = .systemFont(ofSize: 20)
        textView.isEditable = true
        textView.isSelectable = true
        textView.autoresizingMask = [.width, .height]
        textView.textContainerInset = NSSize(width: 24, height: 24)
        textView.setSelectedRange((text as NSString).range(of: "A selected sentence for translation."))

        let scroll = NSScrollView(frame: window.contentView!.bounds)
        scroll.hasVerticalScroller = true
        scroll.documentView = textView
        scroll.autoresizingMask = [.width, .height]
        window.contentView = scroll
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }
}

let app = NSApplication.shared
let delegate = FixtureDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
