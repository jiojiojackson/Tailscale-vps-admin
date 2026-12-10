import AppKit
import ApplicationServices
import Darwin
import Foundation

@MainActor
final class SessionLauncher {
    let configDir: URL
    let sessionsDir: URL
    let rdpDir: URL

    init(appSupportDir: URL) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.configDir = home.appendingPathComponent(".config/vps-updater", isDirectory: true)
        self.sessionsDir = configDir.appendingPathComponent("sessions", isDirectory: true)
        self.rdpDir = appSupportDir.appendingPathComponent("rdp", isDirectory: true)

        ensureDirectories()
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: rdpDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configDir.path)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessionsDir.path)
    }

    private func writeSecretFile(_ content: String, to url: URL) {
        try? content.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - One-Click SSH in macOS Built-in Terminal.app

    func launchTerminalSSH(host: VPSHost, sshpassPath: String?) throws {
        ensureDirectories()

        let fm = FileManager.default
        let shortId = host.id.uuidString.prefix(8).lowercased()
        let scriptURL = sessionsDir.appendingPathComponent("ssh-\(shortId).command")
        let pwFileURL = sessionsDir.appendingPathComponent("pw-\(shortId).secret")

        var sshArgs: [String] = [
            "/usr/bin/ssh",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=4"
        ]

        if host.port != 22 {
            sshArgs.append(contentsOf: ["-p", "\(host.port)"])
        }

        var useSSHPass = false
        switch host.sshAuthMode {
        case .defaultKey:
            break
        case .privateKey:
            let expanded = NSString(string: host.sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
            if !expanded.isEmpty {
                sshArgs.append(contentsOf: ["-i", expanded, "-o", "IdentitiesOnly=yes"])
            }
        case .password:
            if !host.sshPassword.isEmpty, let sshpassPath, !sshpassPath.isEmpty {
                writeSecretFile(host.sshPassword, to: pwFileURL)
                useSSHPass = true
                sshArgs.insert(contentsOf: [sshpassPath, "-f", pwFileURL.path], at: 0)
                sshArgs.append(contentsOf: ["-o", "PreferredAuthentications=password,keyboard-interactive", "-o", "PubkeyAuthentication=no"])
            } else {
                try? fm.removeItem(at: pwFileURL)
            }
        }

        if !useSSHPass {
            try? fm.removeItem(at: pwFileURL)
        }

        sshArgs.append("\(host.user)@\(host.address)")

        let quotedCommand = sshArgs.map(shellQuote).joined(separator: " ")
        let safeTitle = "\(host.displayName) (\(host.connectionLabel))"
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\\", with: "")

        let scriptContent = """
        #!/bin/zsh
        printf '\\033]0;\(safeTitle)\\007'
        clear
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  VPS 批量升级助手 · 一键 SSH 终端"
        echo "  主机: \(safeTitle)"
        echo "  通道: Tailscale / Direct SSH"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        exec \(quotedCommand)
        """

        try scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        removexattr(scriptURL.path, "com.apple.quarantine", 0)

        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([scriptURL], withApplicationAt: terminalURL, configuration: config)
    }

    // MARK: - One-Click RDP via Windows App.app

    func launchWindowsAppRDP(
        host: VPSHost,
        windowsAppURL: URL,
        onLog: @escaping @MainActor @Sendable (LogLevel, String) -> Void
    ) async throws {
        let targetAddr = host.effectiveRDPAddress
        guard !targetAddr.isEmpty else {
            throw NSError(domain: "VPSUpdater", code: 1, userInfo: [NSLocalizedDescriptionKey: "未配置有效的 RDP 目标地址"])
        }

        let rdpPort = (host.rdpPort > 0 && host.rdpPort <= 65535) ? host.rdpPort : 3389
        let fullAddress = rdpPort == 3389 ? targetAddr : "\(targetAddr):\(rdpPort)"

        let shortId = host.id.uuidString.prefix(8).lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safePrefix = host.displayName
            .components(separatedBy: allowed.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        let hostRdpDir = rdpDir.appendingPathComponent(shortId, isDirectory: true)
        try? FileManager.default.createDirectory(at: hostRdpDir, withIntermediateDirectories: true)
        let fileName = (safePrefix.isEmpty ? "rdp" : safePrefix) + ".rdp"
        let rdpFileURL = hostRdpDir.appendingPathComponent(fileName)

        let passwordToFill = host.rdpPassword
        let promptOnClient = passwordToFill.isEmpty ? 0 : 1

        var rdpLines: [String] = [
            "full address:s:\(fullAddress)",
            "prompt for credentials on client:i:\(promptOnClient)",
            "authentication level:i:0",
            "screen mode id:i:\(host.rdpFullScreen ? 2 : 1)",
            "use multimon:i:0",
            "desktopwidth:i:0",
            "desktopheight:i:0",
            "session bpp:i:32",
            "dynamic resolution:i:1",
            "smart sizing:i:1",
            "allow font smoothing:i:1",
            "forcehidpioptimizations:i:0",
            "redirectclipboard:i:1",
            "audiomode:i:0",
            "autoreconnection enabled:i:1"
        ]
        let cleanRdpUser = host.rdpUser.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanRdpUser.isEmpty {
            rdpLines.append("username:s:\(cleanRdpUser)")
        }
        let cleanDomain = host.rdpDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDomain.isEmpty {
            rdpLines.append("domain:s:\(cleanDomain)")
        }

        let rdpContent = rdpLines.joined(separator: "\r\n") + "\r\n"
        try rdpContent.write(to: rdpFileURL, atomically: true, encoding: .utf8)
        removexattr(rdpFileURL.path, "com.apple.quarantine", 0)

        if !passwordToFill.isEmpty {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(passwordToFill, forType: .string)
            pb.setString(passwordToFill, forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        _ = try await NSWorkspace.shared.open([rdpFileURL], withApplicationAt: windowsAppURL, configuration: config)

        if !passwordToFill.isEmpty {
            Task { @MainActor in
                await Self.autoFillWindowsAppPassword(password: passwordToFill, onLog: onLog)
            }
        }
    }

    // MARK: - Windows App Accessibility Auto-Fill

    private static func autoFillWindowsAppPassword(
        password: String,
        onLog: @escaping @MainActor @Sendable (LogLevel, String) -> Void
    ) async {
        var trusted = AXIsProcessTrusted()
        if !trusted {
            let promptKey = "AXTrustedCheckOptionPrompt" as CFString
            let opts = [promptKey: kCFBooleanTrue!] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(opts)
            onLog(.warning, "请在弹出的系统授权提示中允许「VPS 升级助手」控制电脑（系统设置 -> 隐私与安全性 -> 辅助功能），以便自动填入 RDP 密码；当前密码也已复制到剪贴板 (⌘V)。")
        }

        let deadline = Date().addingTimeInterval(15.0)
        while Date() < deadline {
            if AXIsProcessTrusted(),
               let runningApp = findRunningWindowsApp(),
               let appEl = Optional(AXUIElementCreateApplication(runningApp.processIdentifier)),
               let match = findCredentialSecureField(in: appEl) {
                runningApp.activate()
                AXUIElementSetAttributeValue(match.secureField, "AXFocused" as CFString, kCFBooleanTrue)

                let existingLen = axValueLength(match.secureField)
                if existingLen > 0, let selectAllItem = findMenuBarCommandItem(in: appEl, keyChar: "A", modifiers: 0) {
                    AXUIElementPerformAction(selectAllItem, "AXPress" as CFString)
                    try? await Task.sleep(for: .milliseconds(30))
                }

                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(password, forType: .string)
                pb.setString(password, forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))

                var pastedViaMenu = false
                if let pasteItem = findMenuBarCommandItem(in: appEl, keyChar: "V", modifiers: 0) {
                    let pasteErr = AXUIElementPerformAction(pasteItem, "AXPress" as CFString)
                    pastedViaMenu = (pasteErr == .success)
                    try? await Task.sleep(for: .milliseconds(60))
                }

                if !pastedViaMenu {
                    postCmdV(to: runningApp.processIdentifier)
                    try? await Task.sleep(for: .milliseconds(60))
                }

                try? await Task.sleep(for: .milliseconds(80))

                if let submitBtn = findContinueButton(in: match.container) {
                    AXUIElementPerformAction(submitBtn, "AXPress" as CFString)
                    onLog(.success, "已自动填入 RDP 密码并提交连接。")
                } else {
                    onLog(.info, "已自动填入 RDP 密码，请点击 Continue 继续连接。")
                }
                return
            }

            try? await Task.sleep(for: .milliseconds(120))
        }

        if AXIsProcessTrusted() {
            onLog(.info, "未检测到需要输入密码的窗口（可能已通过保存的凭据直接连接），密码仍保留在剪贴板中。")
        }
    }

    private static func findRunningWindowsApp() -> NSRunningApplication? {
        for bundleId in ["com.microsoft.rdc.macos", "com.microsoft.rdc.mac"] {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
                return app
            }
        }
        return nil
    }

    private static func findCredentialSecureField(in appEl: AXUIElement) -> (container: AXUIElement, secureField: AXUIElement)? {
        let windows = axElementArray(appEl, "AXWindows")
        for win in windows {
            let sheets = axElementArray(win, "AXSheets")
            for sheet in sheets {
                if let field = findElement(in: sheet, maxDepth: 8, predicate: { el in
                    axStringAttribute(el, "AXSubrole") == "AXSecureTextField"
                }) {
                    return (sheet, field)
                }
            }
            if let field = findElement(in: win, maxDepth: 8, predicate: { el in
                axStringAttribute(el, "AXSubrole") == "AXSecureTextField"
            }) {
                return (win, field)
            }
        }
        return nil
    }

    private static func findContinueButton(in container: AXUIElement) -> AXUIElement? {
        if let defBtn = axSingleElement(container, "AXDefaultButton") {
            return defBtn
        }
        return findElement(in: container, maxDepth: 8) { el in
            guard axStringAttribute(el, "AXRole") == "AXButton" else { return false }
            let title = axStringAttribute(el, "AXTitle")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title == "Continue" || title == "继续" || title == "OK" || title == "确定"
        }
    }

    private static func findMenuBarCommandItem(in appEl: AXUIElement, keyChar: String, modifiers: Int) -> AXUIElement? {
        guard let menuBar = axSingleElement(appEl, "AXMenuBar") else { return nil }
        return findElement(in: menuBar, maxDepth: 6) { el in
            guard axStringAttribute(el, "AXRole") == "AXMenuItem" else { return false }
            guard let ch = axStringAttribute(el, "AXMenuItemCmdChar"),
                  ch.caseInsensitiveCompare(keyChar) == .orderedSame else { return false }
            let mods = axIntAttribute(el, "AXMenuItemCmdModifiers") ?? 0
            return mods == modifiers
        }
    }

    private static func findElement(
        in root: AXUIElement,
        maxDepth: Int,
        predicate: (AXUIElement) -> Bool
    ) -> AXUIElement? {
        if predicate(root) { return root }
        guard maxDepth > 0 else { return nil }
        for child in axElementArray(root, "AXChildren") {
            if let found = findElement(in: child, maxDepth: maxDepth - 1, predicate: predicate) {
                return found
            }
        }
        return nil
    }

    private static func axSingleElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    private static func axElementArray(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let arr = ref as? [AXUIElement] else { return [] }
        return arr
    }

    private static func axStringAttribute(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success else { return nil }
        return ref as? String
    }

    private static func axValueLength(_ el: AXUIElement) -> Int {
        if let count = axIntAttribute(el, "AXNumberOfCharacters") {
            return count
        }
        return axStringAttribute(el, "AXValue")?.count ?? 0
    }

    private static func axIntAttribute(_ el: AXUIElement, _ attr: String) -> Int? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let num = ref as? NSNumber else { return nil }
        return num.intValue
    }

    private static func postCmdV(to pid: pid_t) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.postToPid(pid)
        keyUp.postToPid(pid)
    }

    // MARK: - Helpers

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
