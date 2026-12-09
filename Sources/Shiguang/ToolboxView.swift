import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class ToolboxPanel: NSPanel {
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        if accepted, let editor = firstResponder as? NSTextView {
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
        }
        return accepted
    }
}

struct ToolboxView: View {
    let onCopySuccess: () -> Void

    enum Tab: String, CaseIterable, Identifiable {
        case json
        case encoding

        var id: String { rawValue }
        var title: String { self == .json ? "JSON 转换" : "编码转换" }
        var symbol: String { self == .json ? "curlybraces" : "arrow.left.arrow.right" }
    }

    @StoredState private var tab: Tab = .json
    @StoredState private var jsonText = ""
    @StoredState private var jsonStatus: String?
    @StoredState private var jsonStatusIsError = false
    @StoredState private var encodingMode: EncodingMode = .base64
    @StoredState private var encodingInput = ""
    @StoredState private var encodingOutput = ""
    @StoredState private var encodingError: String?
    @StoredState private var encodingStatus: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Palette.line).frame(height: 1)
            if tab == .json { jsonPane } else { encodingPane }
        }
        .frame(minWidth: 760, minHeight: 520)
        .background(Palette.background)
        .foregroundStyle(Palette.ink)
        .tint(Palette.accent)
        .preferredColorScheme(.light)
        .animation(nil, value: tab)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Palette.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text("工具箱").font(.system(size: 15, weight: .semibold))
            Spacer(minLength: 16)
            HStack(spacing: 4) {
                ForEach(Tab.allCases) { item in
                    Button {
                        tab = item
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: item.symbol).font(.system(size: 11, weight: .semibold))
                            Text(L(item.title)).font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(tab == item ? Color.white : Palette.ink)
                        .padding(.horizontal, 14)
                        .frame(height: 28)
                        .background(tab == item ? Palette.accent : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Palette.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Palette.line))
        }
        .padding(.horizontal, 18)
        .frame(height: 54)
        .background(Palette.panel)
    }

    // MARK: - JSON

    private var jsonPane: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(Palette.line).frame(height: 1)
            TextEditor(text: Binding(get: { jsonText }, set: { value in
                jsonText = value
                jsonStatus = nil
                jsonStatusIsError = false
            }))
                .font(.system(size: 12.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Palette.panel)
                .accessibilityLabel("JSON 输入")
                .overlay(alignment: .topLeading) {
                    if jsonText.isEmpty {
                        Text("粘贴 JSON 后点击格式化")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Palette.muted)
                            .padding(.horizontal, 18).padding(.vertical, 18)
                            .allowsHitTesting(false)
                    }
                }
            Rectangle().fill(Palette.line).frame(height: 1)
            statusBar
        }
        .task(id: jsonText) {
            let input = jsonText
            guard !input.isEmpty, jsonStatus == nil else { return }
            do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
            let error = await Task.detached(priority: .utility) { () -> String? in
                do { _ = try JSONTool.parse(input); return nil }
                catch { return error.localizedDescription }
            }.value
            guard !Task.isCancelled, input == jsonText, jsonStatus == nil else { return }
            jsonStatusIsError = error != nil
            jsonStatus = error ?? L("JSON 有效")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            toolButton("格式化", symbol: "wand.and.stars") { transform { try JSONTool.format($0) } }
            toolButton("压缩", symbol: "arrow.down.right.and.arrow.up.left") { transform { try JSONTool.minify($0) } }
            toolButton("字段升序", symbol: "arrow.up.arrow.down") {
                transform { try JSONTool.reorder($0, ascending: true) }
            }
            toolButton("字段降序", symbol: "arrow.down.arrow.up") {
                transform { try JSONTool.reorder($0, ascending: false) }
            }
            toolButton("转义", symbol: "text.quote") {
                let escaped = JSONTool.escape(jsonText)
                setJSON(escaped, status: "已转义")
            }
            toolButton("去转义", symbol: "text.quote") {
                do {
                    setJSON(try JSONTool.unescape(jsonText), status: "已去转义")
                } catch {
                    fail(error)
                }
            }
            toolButton("删除注释", symbol: "trash") {
                setJSON(JSONTool.stripComments(jsonText), status: "已删除注释")
            }
            Spacer(minLength: 8)
            toolButton("复制", symbol: "doc.on.doc") {
                copyAndClose(jsonText)
            }
            toolButton("清空", symbol: "xmark") {
                jsonText = ""
                jsonStatus = nil
                jsonStatusIsError = false
            }
            toolButton("下载", symbol: "square.and.arrow.down") { saveJSON() }
        }
        .buttonStyle(ToolboxChipStyle())
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(Palette.background)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Image(systemName: jsonStatus == nil ? "ellipsis.circle" : jsonStatusIsError ? "exclamationmark.circle" : "checkmark.circle")
                .foregroundStyle(jsonStatus == nil ? Palette.muted : jsonStatusIsError ? Palette.danger : Palette.success)
            Text(jsonStatus ?? (jsonText.isEmpty ? L("等待输入") : "…"))
                .font(.system(size: 11))
                .foregroundStyle(jsonStatusIsError ? Palette.danger : Palette.muted)
            Spacer()
            Text("\(jsonText.count) 字符")
                .font(.system(size: 10)).foregroundStyle(Palette.muted)
        }
        .padding(.horizontal, 16)
        .frame(height: 34)
        .background(Palette.panel)
    }

    // MARK: - Encoding

    private var encodingPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(EncodingMode.allCases) { mode in
                        Button {
                            guard encodingMode != mode else { return }
                            encodingMode = mode
                            encodingOutput = ""
                            encodingError = nil
                            encodingStatus = nil
                        } label: {
                            Text(mode.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(encodingMode == mode ? Color.white : Palette.ink)
                                .padding(.horizontal, 12)
                                .frame(height: 26)
                                .background(encodingMode == mode ? Palette.accent : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.line))

                Spacer(minLength: 12)
                Button {
                    runEncoding(decoding: false)
                } label: {
                    Label("编码", systemImage: "arrow.right")
                }
                .buttonStyle(ToolboxAccentStyle())
                .disabled(encodingInput.isEmpty)

                Button {
                    runEncoding(decoding: true)
                } label: {
                    Label("解码", systemImage: "arrow.left")
                }
                .buttonStyle(ToolboxSecondaryAccentStyle())
                .disabled(encodingInput.isEmpty)

                Button {
                    swapEncoding()
                } label: {
                    Label("交换", systemImage: "arrow.left.arrow.right")
                }
                .buttonStyle(ToolboxChipStyle())
                .disabled(encodingOutput.isEmpty)

                Button {
                    clearEncoding()
                } label: {
                    Label("清空", systemImage: "xmark")
                }
                .buttonStyle(ToolboxChipStyle())
                .disabled(encodingInput.isEmpty && encodingOutput.isEmpty)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)

            Rectangle().fill(Palette.line).frame(height: 1)

            HStack(spacing: 0) {
                encodingInputColumn
                Rectangle().fill(Palette.line).frame(width: 1)
                encodingOutputColumn
            }
            .frame(maxHeight: .infinity)

            Rectangle().fill(Palette.line).frame(height: 1)
            HStack(spacing: 8) {
                if let encodingError {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(Palette.danger)
                    Text(encodingError).font(.system(size: 11)).foregroundStyle(Palette.danger)
                } else if let encodingStatus {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(Palette.success)
                    Text(encodingStatus).font(.system(size: 11)).foregroundStyle(Palette.muted)
                } else {
                    Text("所有转换都在本机完成").font(.system(size: 11)).foregroundStyle(Palette.muted)
                }
                Spacer()
                Button("复制结果") {
                    copyAndClose(encodingOutput)
                }
                .buttonStyle(ToolboxChipStyle())
                .disabled(encodingOutput.isEmpty)
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .background(Palette.panel)
        }
    }

    private var encodingInputColumn: some View {
        VStack(spacing: 0) {
            Text("输入")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Palette.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(height: 34)
            TextEditor(text: $encodingInput)
                .font(.system(size: 12.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Palette.panel)
                .onChange(of: encodingInput) { _, _ in
                    encodingOutput = ""
                    encodingError = nil
                    encodingStatus = nil
                }
                .overlay(alignment: .topLeading) {
                    if encodingInput.isEmpty {
                        Text("粘贴或输入要编码或解码的内容")
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(Palette.muted)
                            .padding(.horizontal, 16).padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var encodingOutputColumn: some View {
        VStack(spacing: 0) {
            Text("结果")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Palette.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(height: 34)
            ScrollView {
                Text(encodingOutput.isEmpty ? L("结果将在这里显示") : encodingOutput)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(encodingOutput.isEmpty ? Palette.muted : Palette.ink)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.sage.opacity(0.6))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func runEncoding(decoding: Bool) {
        encodingError = nil
        encodingStatus = nil
        do {
            encodingOutput = try EncodingTool.convert(encodingInput,
                                                      mode: encodingMode,
                                                      decoding: decoding)
            encodingStatus = L(decoding ? "已解码" : "已编码")
        } catch {
            encodingOutput = ""
            encodingError = error.localizedDescription
        }
    }

    private func swapEncoding() {
        guard !encodingOutput.isEmpty else { return }
        encodingInput = encodingOutput
        encodingOutput = ""
        encodingError = nil
        encodingStatus = nil
    }

    private func clearEncoding() {
        encodingInput = ""
        encodingOutput = ""
        encodingError = nil
        encodingStatus = nil
    }

    // MARK: - Helpers

    private func toolButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(L(title), systemImage: symbol)
        }
        .disabled(jsonText.isEmpty && title != "清空")
    }

    private func transform(_ operation: (String) throws -> String) {
        do {
            let result = try operation(jsonText)
            setJSON(result, status: "转换完成")
        } catch {
            fail(error)
        }
    }

    private func setJSON(_ value: String, status: String) {
        jsonText = value
        jsonStatus = L(status)
        jsonStatusIsError = false
    }

    private func fail(_ error: Error) {
        jsonStatus = error.localizedDescription
        jsonStatusIsError = true
    }

    private func copyAndClose(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            let message = L("无法写入系统剪贴板，请重试。")
            if tab == .json {
                jsonStatus = message
                jsonStatusIsError = true
            } else {
                encodingError = message
            }
            return
        }
        onCopySuccess()
    }

    private func saveJSON() {
        guard !jsonText.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "NookBox.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try jsonText.write(to: url, atomically: true, encoding: .utf8)
            jsonStatus = L("已保存")
            jsonStatusIsError = false
        } catch {
            fail(error)
        }
    }
}

private struct ToolboxChipStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @StoredState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Palette.ink)
            .padding(.horizontal, 9)
            .frame(height: 27)
            .background(configuration.isPressed ? Palette.line : hovered ? Palette.accentSoft : Palette.panel,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Palette.line))
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { hovered = $0 }
    }
}

private struct ToolboxAccentStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(configuration.isPressed ? Palette.accentDeep : Palette.accent,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
    }
}

private struct ToolboxSecondaryAccentStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @StoredState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Palette.accentDeep)
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(configuration.isPressed ? Palette.accent.opacity(0.24)
                        : hovered ? Palette.accent.opacity(0.16)
                        : Palette.accentSoft,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Palette.accent.opacity(0.45), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { hovered = $0 }
    }
}
