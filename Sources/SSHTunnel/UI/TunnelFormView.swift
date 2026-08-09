import AppKit
import SwiftUI

/// 单条隧道的编辑表单：编辑草稿副本，保存时写钥匙串并经 manager 持久化；
/// 若该隧道当前正在运行，提示「重连以生效？」（设计文档 §8）。
struct TunnelFormView: View {
    /// 认证方式的表单侧枚举（Picker 选择用；keyFile 细节由独立字段承载）
    private enum AuthChoice: Hashable, CaseIterable {
        case defaultKey, keyFile, password
    }

    @EnvironmentObject private var manager: TunnelManager
    @ObservedObject var controller: TunnelController

    @State private var draft: TunnelConfig
    @State private var authChoice: AuthChoice
    @State private var keyPath: String
    @State private var hasPassphrase: Bool
    @State private var passphrase = ""
    @State private var password = ""
    @State private var sshPortText: String
    @State private var localPortText: String
    @State private var remotePortText: String
    /// 上次保存时已声明包含秘密（密码 / 带口令密钥）→ 秘密输入框留空表示保持不变
    @State private var hasStoredSecret: Bool
    @State private var showReconnectAlert = false
    @State private var saveError: String?
    @State private var justSaved = false

    init(controller: TunnelController) {
        self.controller = controller
        let config = controller.config
        _draft = State(initialValue: config)
        _sshPortText = State(initialValue: String(config.sshPort))
        _localPortText = State(initialValue: String(config.localPort))
        _remotePortText = State(
            initialValue: config.remotePort > 0 ? String(config.remotePort) : "")
        switch config.auth {
        case .defaultKey:
            _authChoice = State(initialValue: .defaultKey)
            _keyPath = State(initialValue: "")
            _hasPassphrase = State(initialValue: false)
            _hasStoredSecret = State(initialValue: false)
        case .keyFile(let path, let hasPass):
            _authChoice = State(initialValue: .keyFile)
            _keyPath = State(initialValue: path)
            _hasPassphrase = State(initialValue: hasPass)
            _hasStoredSecret = State(initialValue: hasPass)
        case .password:
            _authChoice = State(initialValue: .password)
            _keyPath = State(initialValue: "")
            _hasPassphrase = State(initialValue: false)
            _hasStoredSecret = State(initialValue: true)
        }
    }

    var body: some View {
        Form {
            Section {
                TextField(L("form.name"), text: $draft.name)
                Picker(L("form.mode"), selection: $draft.mode) {
                    Text(L("form.mode.socks5")).tag(TunnelMode.socks5)
                    Text(L("form.mode.localForward")).tag(TunnelMode.localForward)
                }
                .pickerStyle(.segmented)
            }

            Section {
                TextField(L("form.host"), text: $draft.sshHost)
                TextField(L("form.sshPort"), text: $sshPortText)
                TextField(
                    L("form.username"), text: $draft.username,
                    prompt: Text(L("form.username.prompt")))
            }

            Section {
                Picker(L("form.auth"), selection: $authChoice) {
                    Text(L("form.auth.defaultKey")).tag(AuthChoice.defaultKey)
                    Text(L("form.auth.keyFile")).tag(AuthChoice.keyFile)
                    Text(L("form.auth.password")).tag(AuthChoice.password)
                }
                switch authChoice {
                case .defaultKey:
                    EmptyView()
                case .keyFile:
                    HStack {
                        TextField(L("form.keyPath"), text: $keyPath)
                        Button(L("form.browse")) { browseKeyFile() }
                    }
                    Toggle(L("form.hasPassphrase"), isOn: $hasPassphrase)
                    if hasPassphrase {
                        SecureField(
                            L("form.passphrase"), text: $passphrase,
                            prompt: Text(secretPrompt))
                    }
                case .password:
                    SecureField(
                        L("form.password"), text: $password,
                        prompt: Text(secretPrompt))
                }
            }

            Section {
                TextField(L("form.localPort"), text: $localPortText)
                if draft.mode == .localForward {
                    TextField(L("form.remoteHost"), text: $draft.remoteHost)
                    TextField(L("form.remotePort"), text: $remotePortText)
                }
                Toggle(L("form.autoConnect"), isOn: $draft.autoConnect)
            }

            Section {
                if let saveError {
                    Text(saveError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                HStack {
                    if let validationError {
                        Text(validationError)
                            .font(.caption)
                            .foregroundColor(.orange)
                    } else if justSaved {
                        Text(L("form.savedFeedback"))
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                    Spacer()
                    Button(L("form.save")) { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(validationError != nil)
                }
            }
        }
        .formStyle(.grouped)
        .alert(L("form.reconnectTitle"), isPresented: $showReconnectAlert) {
            Button(L("form.reconnectConfirm")) {
                manager.reconnect(id: draft.id)
            }
            Button(L("form.reconnectLater"), role: .cancel) {}
        } message: {
            Text(L("form.reconnectMessage"))
        }
    }

    // MARK: - 校验

    private static func validPort(_ text: String) -> Int? {
        guard let value = Int(text), (1...65535).contains(value) else { return nil }
        return value
    }

    /// 首个未通过校验项的具体提示；nil 表示表单有效
    private var validationError: String? {
        if draft.sshHost.trimmingCharacters(in: .whitespaces).isEmpty {
            return L("form.invalid.host")
        }
        if Self.validPort(sshPortText) == nil { return L("form.invalid.sshPort") }
        if Self.validPort(localPortText) == nil { return L("form.invalid.localPort") }
        if draft.mode == .localForward {
            if draft.remoteHost.trimmingCharacters(in: .whitespaces).isEmpty {
                return L("form.invalid.remoteHost")
            }
            if Self.validPort(remotePortText) == nil { return L("form.invalid.remotePort") }
        }
        if authChoice == .keyFile,
            keyPath.trimmingCharacters(in: .whitespaces).isEmpty
        {
            return L("form.invalid.keyPath")
        }
        // 需要秘密的认证方式：首次保存必须输入秘密；已有存量时留空表示保持不变
        if needsSecret {
            let secretInput = authChoice == .password ? password : passphrase
            if secretInput.isEmpty && !hasStoredSecret { return L("form.invalid.secret") }
        }
        return nil
    }

    /// 当前选择的认证方式是否需要秘密（密码 / 带口令密钥）
    private var needsSecret: Bool {
        authChoice == .password || (authChoice == .keyFile && hasPassphrase)
    }

    /// 秘密输入框占位：提示是否已有存量秘密（绝不回显既有秘密本身）
    private var secretPrompt: String {
        hasStoredSecret ? L("form.secret.existing") : L("form.secret.none")
    }

    // MARK: - 动作

    private func browseKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            keyPath = url.path
        }
    }

    private func save() {
        guard let sshPort = Self.validPort(sshPortText),
            let localPort = Self.validPort(localPortText)
        else { return }
        draft.sshPort = sshPort
        draft.localPort = localPort
        if draft.mode == .localForward {
            guard let remotePort = Self.validPort(remotePortText) else { return }
            draft.remotePort = remotePort
        }
        switch authChoice {
        case .defaultKey:
            draft.auth = .defaultKey
        case .keyFile:
            draft.auth = .keyFile(path: keyPath, hasPassphrase: hasPassphrase)
        case .password:
            draft.auth = .password
        }

        // 秘密仅在用户输入非空值时覆盖（留空 = 保持既有钥匙串条目）
        var secretToStore: String?
        switch authChoice {
        case .password where !password.isEmpty:
            secretToStore = password
        case .keyFile where hasPassphrase && !passphrase.isEmpty:
            secretToStore = passphrase
        default:
            break
        }
        if let secret = secretToStore {
            do {
                try KeychainStore().set(id: draft.id, secret: secret)
            } catch {
                saveError = L("form.error.keychain")
                return
            }
        } else if !needsSecret {
            // 切换到无秘密认证：清理既有钥匙串条目，避免旧秘密日后被静默复用
            do {
                try KeychainStore().delete(id: draft.id)
            } catch {
                saveError = L("form.error.keychain")
                return
            }
        }
        saveError = nil
        manager.updateTunnel(draft)
        justSaved = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { justSaved = false }
        if secretToStore != nil {
            hasStoredSecret = true
            passphrase = ""
            password = ""
        } else if !needsSecret {
            hasStoredSecret = false
        }

        // 正在运行的隧道：确认后重连以生效，否则下次连接生效
        switch controller.state {
        case .connected, .connecting, .reconnecting:
            showReconnectAlert = true
        case .disconnected, .error:
            break
        }
    }
}
