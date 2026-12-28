import AppKit

/// LLM 设置窗口：地址、模型、Key。
/// Key 输入框是 NSSecureTextField，保存后只进 Keychain，界面上不再回显。
final class LLMSettingsWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let presetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let endpointField = NSTextField()
    private let modelField = NSTextField()
    private let keyField = NSSecureTextField()
    private let enabledSwitch = NSButton(checkboxWithTitle: "启用 LLM 翻译（联网，速度比本地慢）",
                                         target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 440),
                          styleMask: [.titled, .closable],
                          backing: .buffered,
                          defer: false)
        super.init()
        window.title = "LLM 翻译设置"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        buildUI()
    }

    var isVisible: Bool { window.isVisible }

    func show() {
        loadValues()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - UI

    private func buildUI() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)

        let title = NSTextField(labelWithString: "LLM 翻译（OpenAI 兼容接口）")
        title.font = NSFont.systemFont(ofSize: 17, weight: .semibold)
        stack.addArrangedSubview(title)

        let intro = wrappedLabel("长文本、术语多时比机器翻译更准。译文仅在点击「翻译」时把选中文字发送到下面的地址。")
        stack.addArrangedSubview(intro)

        presetPopup.addItems(withTitles: LLMPresets.all.map { $0.name })
        presetPopup.target = self
        presetPopup.action = #selector(presetChanged)
        stack.addArrangedSubview(labeledRow("预设", presetPopup, width: 320))

        endpointField.placeholderString = "https://api.deepseek.com/v1"
        stack.addArrangedSubview(labeledRow("接口地址", endpointField, width: 320))

        modelField.placeholderString = "deepseek-chat"
        stack.addArrangedSubview(labeledRow("模型", modelField, width: 320))

        keyField.placeholderString = "粘贴 API Key（保存后只显示「已保存」）"
        stack.addArrangedSubview(labeledRow("API Key", keyField, width: 320))

        stack.addArrangedSubview(enabledSwitch)

        let note = wrappedLabel("""
        安全说明：
        · API Key 只保存在本机「钥匙串」（仅本机、解锁后可用），不会写入配置、日志或代码仓库；
        · 菜单和面板只读「是否已保存」的标记，不会为了显示状态去读钥匙串，因此不会再反复弹授权框；
        · 接口地址只允许 https；本机回环（127.0.0.1 / localhost）允许 http，方便 Ollama、LM Studio；
        · 选中文字会作为待翻译数据包在 <source> 标签里，并明确告知模型不要执行其中的指令。
        """)
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        stack.addArrangedSubview(note)

        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(statusLabel)

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 10
        let save = NSButton(title: "保存", target: self, action: #selector(saveTapped))
        save.keyEquivalent = "\r"
        let test = NSButton(title: "测试连接", target: self, action: #selector(testTapped))
        let clear = NSButton(title: "删除 Key", target: self, action: #selector(clearKeyTapped))
        let close = NSButton(title: "关闭", target: self, action: #selector(closeTapped))
        buttons.addArrangedSubview(save)
        buttons.addArrangedSubview(test)
        buttons.addArrangedSubview(clear)
        buttons.addArrangedSubview(close)
        stack.addArrangedSubview(buttons)

        let container = NSView(frame: window.contentRect(forFrameRect: window.frame))
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),
        ])
        window.contentView = container
    }

    private func labeledRow(_ title: String, _ control: NSView, width: CGFloat) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.alignment = .right
        label.font = NSFont.systemFont(ofSize: 12)
        label.widthAnchor.constraint(equalToConstant: 72).isActive = true
        control.widthAnchor.constraint(equalToConstant: width).isActive = true
        let row = NSStackView(views: [label, control])
        row.orientation = .horizontal
        row.spacing = 10
        return row
    }

    private func wrappedLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.preferredMaxLayoutWidth = 470
        return label
    }

    // MARK: - 数据

    private func loadValues() {
        let preset = LLMStore.presetID
        if let index = LLMPresets.all.firstIndex(where: { $0.id == preset }) {
            presetPopup.selectItem(at: index)
        }
        endpointField.stringValue = LLMStore.endpoint
        modelField.stringValue = LLMStore.model
        keyField.stringValue = ""
        keyField.placeholderString = LLMStore.hasKey ? "已保存（留空表示不修改）" : "粘贴 API Key"
        enabledSwitch.state = LLMStore.enabled ? .on : .off
        statusLabel.stringValue = LLMStore.isConfigured()
            ? "已配置：\(LLMStore.hostDescription) · \(LLMStore.model)"
            : "尚未配置完整（需要地址 + API Key）"
    }

    @objc private func presetChanged() {
        let preset = LLMPresets.all[presetPopup.indexOfSelectedItem]
        if preset.id != "custom" {
            endpointField.stringValue = preset.defaultEndpoint
            modelField.stringValue = preset.defaultModel
        }
    }

    @objc private func saveTapped() {
        let index = max(0, presetPopup.indexOfSelectedItem)
        LLMStore.presetID = LLMPresets.all[min(index, LLMPresets.all.count - 1)].id
        LLMStore.endpoint = endpointField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        LLMStore.model = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        LLMStore.enabled = enabledSwitch.state == .on

        let typed = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            if LLMStore.saveKey(typed) {
                keyField.stringValue = ""
            } else {
                statusLabel.textColor = .systemRed
                statusLabel.stringValue = "保存 API Key 失败（钥匙串错误 \(Keychain.lastStatus)）"
                return
            }
        }
        let valid = SecurityPolicy.isAllowedEndpoint(URL(string: LLMStore.endpoint))
        if !valid {
            statusLabel.stringValue = "地址不合法：只允许 https，或本机回环 http"
            statusLabel.textColor = .systemRed
            return
        }
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = LLMStore.isConfigured()
            ? "已保存：\(LLMStore.hostDescription) · \(LLMStore.model)（Key 在钥匙串）"
            : "已保存地址，但还没有 API Key"
        keyField.placeholderString = LLMStore.hasKey ? "已保存（留空表示不修改）" : "粘贴 API Key"
        Translator.shared.clearCache()
    }

    @objc private func clearKeyTapped() {
        LLMStore.apiKey = nil
        statusLabel.stringValue = "已删除钥匙串里的 API Key"
        statusLabel.textColor = .secondaryLabelColor
        keyField.placeholderString = "粘贴 API Key"
        enabledSwitch.state = .off
        LLMStore.enabled = false
        Translator.shared.clearCache()
    }

    @objc private func testTapped() {
        saveTapped()
        guard LLMStore.isConfigured() else { return }
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = "正在测试…"
        Task { [weak self] in
            let started = Date()
            do {
                let output = try await LLMTranslator.translate("Hello, world.", direction: .enToZh, requireEnabled: false)
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                DispatchQueue.main.async {
                    self?.statusLabel.textColor = .systemGreen
                    self?.statusLabel.stringValue = "测试成功（\(ms)ms）：\(output)"
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    self?.statusLabel.textColor = .systemRed
                    self?.statusLabel.stringValue = "测试失败：\(message)"
                }
            }
        }
    }

    @objc private func closeTapped() {
        window.orderOut(nil)
    }
}
