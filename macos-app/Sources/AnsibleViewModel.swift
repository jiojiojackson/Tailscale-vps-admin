import AppKit
import Combine
import Foundation

private final class WeakBox<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) {
        self.value = value
    }
}

final class StreamLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        var lines: [String] = []
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: 0..<newlineIndex)
            buffer.removeSubrange(0...newlineIndex)
            var text = String(decoding: lineData, as: UTF8.self)
            if text.hasSuffix("\r") {
                text.removeLast()
            }
            lines.append(text)
        }
        return lines
    }

    func flushRemainder() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty else { return nil }
        var text = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll()
        if text.hasSuffix("\r") {
            text.removeLast()
        }
        return text.isEmpty ? nil : text
    }
}

enum RunMode: Sendable {
    case ping
    case upgrade
    case reboot
}

@MainActor
final class AnsibleViewModel: ObservableObject {
    @Published var hosts: [VPSHost] = []
    @Published var runtimeStates: [UUID: HostRuntimeState] = [:]
    @Published var logs: [LogEntry] = []
    @Published var focusedHostId: UUID? = nil

    @Published var autoInstallDependencies: Bool = true
    @Published var isRunning: Bool = false
    @Published var currentMode: RunMode = .upgrade
    @Published var autoRemovePackages: Bool = false
    @Published var autoScrollLogs: Bool = true
    @Published var elapsedSeconds: Int = 0

    @Published var isLoadingTailscale: Bool = false
    @Published var tailscalePeers: [TailscalePeer] = []
    @Published var tailscaleError: String? = nil
    @Published var tailscaleSessions: [UUID: TailscaleActiveSession] = [:]

    @Published var showingAddSheet: Bool = false
    @Published var editingHost: VPSHost? = nil
    @Published var showingDependencySheet: Bool = false
    @Published var copiedToast: Bool = false
    @Published var showingRebootConfirm: Bool = false
    @Published var pendingRebootTargets: [VPSHost] = []

    let dependencyManager = DependencyManager()
    let sessionLauncher: SessionLauncher

    private var currentProcess: Process? = nil
    private var keyToHostId: [String: UUID] = [:]
    private var activeHostIds: Set<UUID> = []
    private var timerTask: Task<Void, Never>? = nil
    private var tailscaleMonitorTask: Task<Void, Never>? = nil
    private var cachedTailscaleRoutes: [UUID: TailscaleRouteKind] = [:]
    private var isProbingTailscaleSessions: Bool = false
    private var wasCancelledByUser: Bool = false
    private var receivedStatsEvent: Bool = false
    private var cancellables: Set<AnyCancellable> = []

    let appSupportDir: URL
    let runtimeDir: URL

    init() {
        let fm = FileManager.default
        let baseSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        self.appSupportDir = baseSupport.appendingPathComponent("VPSUpdater", isDirectory: true)
        self.runtimeDir = URL(fileURLWithPath: "/tmp/vps-updater-\(NSUserName())", isDirectory: true)

        try? fm.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeDir.path)

        self.sessionLauncher = SessionLauncher(appSupportDir: appSupportDir)
        self.autoInstallDependencies = UserDefaults.standard.object(forKey: "autoInstallDependencies") as? Bool ?? true

        dependencyManager.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        loadHosts()
        syncInventoryFiles()

        Task {
            await bootstrapEnvironment()
        }
        startTailscaleMonitoring()
    }

    private func startTailscaleMonitoring() {
        tailscaleMonitorTask?.cancel()
        tailscaleMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if let self {
                    await self.refreshTailscaleSessionsNow()
                }
                try? await Task.sleep(for: .milliseconds(2500))
            }
        }
    }

    func refreshTailscaleSessionsNow() async {
        guard !isProbingTailscaleSessions else { return }
        let snapshotHosts = hosts
        let previousRoutes = cachedTailscaleRoutes
        let cliPath = dependencyManager.tailscaleCLIPath

        guard !snapshotHosts.isEmpty else {
            if !tailscaleSessions.isEmpty {
                tailscaleSessions = [:]
            }
            cachedTailscaleRoutes = [:]
            return
        }

        isProbingTailscaleSessions = true
        defer { isProbingTailscaleSessions = false }

        let result = await Task.detached(priority: .utility) {
            TailscaleMonitor.probeSnapshot(
                hosts: snapshotHosts,
                tailscaleCLIPath: cliPath,
                previousRoutes: previousRoutes
            )
        }.value

        cachedTailscaleRoutes = result.updatedRoutes
        if tailscaleSessions != result.sessions {
            tailscaleSessions = result.sessions
        }
    }

    private func bootstrapEnvironment() async {
        await dependencyManager.refreshAll()

        if let ansiblePath = dependencyManager.ansiblePlaybookPath, !ansiblePath.isEmpty {
            let tsNote = dependencyManager.tailscaleCLIPath.map { " · Tailscale: \($0)" } ?? ""
            appendLog(hostId: nil, level: .info, message: "系统就绪 · Ansible 引擎: \(ansiblePath)\(tsNote)")
        } else {
            appendLog(hostId: nil, level: .warning, message: "未检测到核心依赖 Ansible (ansible-playbook)")
            if autoInstallDependencies {
                _ = await dependencyManager.ensureInstalled([.ansible], autoInstall: true) { [weak self] level, msg in
                    self?.appendLog(hostId: nil, level: level, message: msg)
                }
            }
        }
    }

    func setAutoInstallDependencies(_ enabled: Bool) {
        autoInstallDependencies = enabled
        UserDefaults.standard.set(enabled, forKey: "autoInstallDependencies")
    }

    // MARK: - Computed Stats

    var selectedHosts: [VPSHost] {
        hosts.filter(\.isSelected)
    }

    var activeTailscaleHostCount: Int {
        tailscaleSessions.count
    }

    var overallProgress: Double {
        guard !activeHostIds.isEmpty else { return 0.0 }
        let total = activeHostIds.reduce(0.0) { sum, id in
            sum + (runtimeStates[id]?.progress ?? 0.0)
        }
        return total / Double(activeHostIds.count)
    }

    var completedCount: Int {
        activeHostIds.filter { id in
            guard let phase = runtimeStates[id]?.phase else { return false }
            return phase == .succeededChanged || phase == .succeededUpToDate || phase == .reachable || phase == .rebooted
        }.count
    }

    var failedCount: Int {
        activeHostIds.filter { id in
            guard let phase = runtimeStates[id]?.phase else { return false }
            return phase == .failed || phase == .unreachable
        }.count
    }

    var rebootRequiredHosts: [VPSHost] {
        hosts.filter { runtimeStates[$0.id]?.rebootRequired == true }
    }

    var rebootRequiredCount: Int {
        rebootRequiredHosts.count
    }

    var formattedElapsed: String {
        let mins = elapsedSeconds / 60
        let secs = elapsedSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    var filteredLogs: [LogEntry] {
        guard let focusedHostId else { return logs }
        return logs.filter { $0.hostId == nil || $0.hostId == focusedHostId }
    }

    // MARK: - Host Persistence

    private var hostsFileURL: URL {
        appSupportDir.appendingPathComponent("hosts.json")
    }

    func loadHosts() {
        let fm = FileManager.default
        if fm.fileExists(atPath: hostsFileURL.path),
           let data = try? Data(contentsOf: hostsFileURL),
           let decoded = try? JSONDecoder().decode([VPSHost].self, from: data) {
            self.hosts = decoded
            for host in decoded {
                runtimeStates[host.id] = HostRuntimeState(
                    phase: .idle,
                    progress: 0.0,
                    statusDetail: host.needsReboot
                        ? (host.rebootReason.isEmpty ? "上次检测到建议重启" : "建议重启 · \(host.rebootReason)")
                        : "等待操作",
                    rebootRequired: host.needsReboot,
                    rebootReason: host.rebootReason
                )
            }
        }
    }

    func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            try? data.write(to: hostsFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hostsFileURL.path)
        }
        syncInventoryFiles()
    }

    func syncInventoryFiles() {
        let content = buildInventoryContent(for: hosts)
        let supportInv = appSupportDir.appendingPathComponent("inventory.ini")
        try? content.write(to: supportInv, atomically: true, encoding: .utf8)

        if let workspaceAnsible = locateAdjacentAnsibleDir() {
            let workspaceInv = workspaceAnsible.appendingPathComponent("inventory.ini")
            try? content.write(to: workspaceInv, atomically: true, encoding: .utf8)
        }
    }

    private func buildInventoryContent(for targetHosts: [VPSHost]) -> String {
        var lines: [String] = [
            "# 由 VPS 升级助手自动生成",
            "# 命令行手动升级命令: ansible-playbook -i inventory.ini upgrade.yml",
            "",
            "[vps]"
        ]
        for host in targetHosts {
            lines.append("# \(host.displayName)\(host.hasValidRDP ? " | RDP: \(host.rdpConnectionLabel)" : "")")
            var parts = [
                host.inventoryKey,
                "ansible_host=\(host.address)",
                "ansible_user=\(host.user)",
                "ansible_port=\(host.port)"
            ]
            if let commonArgs = buildSSHCommonArgs(for: host) {
                let escaped = commonArgs.replacingOccurrences(of: "'", with: "'\\''")
                parts.append("ansible_ssh_common_args='\(escaped)'")
            }
            if host.sshAuthMode == .privateKey {
                let keyPath = NSString(string: host.sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
                if !keyPath.isEmpty {
                    parts.append("ansible_ssh_private_key_file='\(keyPath)'")
                }
            }
            lines.append(parts.joined(separator: " "))
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private func buildJSONInventoryData(for targetHosts: [VPSHost]) throws -> Data {
        var hostvars: [String: Any] = [:]

        for host in targetHosts {
            var vars: [String: Any] = [
                "ansible_host": host.address,
                "ansible_user": host.user,
                "ansible_port": host.port
            ]
            if let commonArgs = buildSSHCommonArgs(for: host) {
                vars["ansible_ssh_common_args"] = commonArgs
            }
            if host.sshAuthMode == .privateKey {
                let keyPath = NSString(string: host.sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
                if !keyPath.isEmpty {
                    vars["ansible_ssh_private_key_file"] = keyPath
                }
            } else if host.sshAuthMode == .password && !host.sshPassword.isEmpty {
                vars["ansible_password"] = host.sshPassword
            }
            if !host.sudoPassword.isEmpty {
                vars["ansible_become_pass"] = host.sudoPassword
            }
            hostvars[host.inventoryKey] = vars
        }

        let root: [String: Any] = [
            "all": [
                "children": [
                    "vps": [
                        "hosts": hostvars
                    ]
                ]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    private func buildSSHCommonArgs(for host: VPSHost) -> String? {
        var args: [String] = []
        if host.sshAuthMode == .privateKey && !host.sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append("-o IdentitiesOnly=yes")
        }
        if host.sshAuthMode == .password {
            args.append("-o PreferredAuthentications=password,keyboard-interactive -o PubkeyAuthentication=no")
        } else {
            args.append("-o BatchMode=yes")
        }
        return args.isEmpty ? nil : args.joined(separator: " ")
    }

    // MARK: - Host CRUD

    func addHost(_ draft: VPSHost) {
        let parsed = VPSHost.parseEndpoint(raw: draft.address, defaultUser: draft.user, defaultPort: draft.port)
        guard !parsed.address.isEmpty else { return }

        var host = draft
        host.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        host.address = parsed.address
        host.user = parsed.user
        host.port = parsed.port
        host.rdpAddress = VPSHost.normalizeHostname(draft.rdpAddress)
        if host.rdpPort <= 0 || host.rdpPort > 65535 {
            host.rdpPort = 3389
        }

        if let idx = hosts.firstIndex(where: { $0.address == host.address && $0.port == host.port && $0.user == host.user }) {
            if !host.name.isEmpty {
                hosts[idx].name = host.name
            }
            hosts[idx].sshAuthMode = host.sshAuthMode
            hosts[idx].sshKeyPath = host.sshKeyPath
            hosts[idx].sshPassword = host.sshPassword
            hosts[idx].sudoPassword = host.sudoPassword
            if host.rdpEnabled {
                hosts[idx].rdpEnabled = true
                hosts[idx].rdpAddress = host.rdpAddress
                hosts[idx].rdpPort = host.rdpPort
                hosts[idx].rdpUser = host.rdpUser
                hosts[idx].rdpPassword = host.rdpPassword
                hosts[idx].rdpDomain = host.rdpDomain
                hosts[idx].rdpFullScreen = host.rdpFullScreen
            }
            hosts[idx].isSelected = true
            saveHosts()
            appendLog(hostId: hosts[idx].id, level: .info, message: "已更新主机配置 \(hosts[idx].displayName)")
            return
        }

        hosts.append(host)
        runtimeStates[host.id] = HostRuntimeState()
        saveHosts()
        let rdpMsg = host.hasValidRDP ? " · RDP: \(host.rdpConnectionLabel)" : ""
        appendLog(hostId: host.id, level: .info, message: "已添加云主机 \(host.displayName) (\(host.connectionLabel)\(rdpMsg))")
        Task { await refreshTailscaleSessionsNow() }
    }

    func updateHost(_ updated: VPSHost) {
        guard let idx = hosts.firstIndex(where: { $0.id == updated.id }) else { return }
        let parsed = VPSHost.parseEndpoint(raw: updated.address, defaultUser: updated.user, defaultPort: updated.port)
        guard !parsed.address.isEmpty else { return }

        var normalized = updated
        normalized.name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.address = parsed.address
        normalized.user = parsed.user
        normalized.port = parsed.port
        normalized.rdpAddress = VPSHost.normalizeHostname(updated.rdpAddress)
        if normalized.rdpPort <= 0 || normalized.rdpPort > 65535 {
            normalized.rdpPort = 3389
        }
        hosts[idx] = normalized
        saveHosts()
        appendLog(hostId: normalized.id, level: .info, message: "已保存主机 \(normalized.displayName) 的配置")
        Task { await refreshTailscaleSessionsNow() }
    }

    func removeHost(_ host: VPSHost) {
        hosts.removeAll { $0.id == host.id }
        runtimeStates.removeValue(forKey: host.id)
        tailscaleSessions.removeValue(forKey: host.id)
        cachedTailscaleRoutes.removeValue(forKey: host.id)
        if focusedHostId == host.id {
            focusedHostId = nil
        }
        saveHosts()
    }

    func setAllSelected(_ selected: Bool) {
        for idx in hosts.indices {
            hosts[idx].isSelected = selected
        }
        saveHosts()
    }

    func toggleSelection(for hostId: UUID) {
        guard let idx = hosts.firstIndex(where: { $0.id == hostId }) else { return }
        hosts[idx].isSelected.toggle()
        saveHosts()
    }

    /// Parses batch lines: supports `100.x.y.z`, `ubuntu@100.x.y.z`, `alias 100.x.y.z`, `alias ubuntu@100.x.y.z:2222 rdp=ubuntu` / `rdp=Administrator@100.x.y.z:3389`
    func importBatchLines(_ text: String, defaultUser: String = "ubuntu", defaultPort: Int = 22) -> Int {
        var added = 0
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            var tokens = trimmed.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
            var rdpEnabled = false
            var rdpAddress = ""
            var rdpPort = 3389
            var rdpUser = defaultUser

            if let rdpIdx = tokens.firstIndex(where: { $0.lowercased().hasPrefix("rdp=") }) {
                let rawRdp = String(tokens[rdpIdx].dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                tokens.remove(at: rdpIdx)
                if !rawRdp.isEmpty {
                    rdpEnabled = true
                    if !rawRdp.contains("@") && !rawRdp.contains(".") && !rawRdp.contains(":") {
                        rdpUser = rawRdp
                    } else {
                        let parsedRdp = VPSHost.parseEndpoint(raw: rawRdp, defaultUser: defaultUser, defaultPort: 3389)
                        rdpAddress = parsedRdp.address
                        rdpUser = parsedRdp.user
                        rdpPort = parsedRdp.port
                    }
                }
            }

            guard !tokens.isEmpty else { continue }
            var alias = ""
            var targetToken = ""

            if tokens.count == 1 {
                targetToken = tokens[0]
            } else {
                if tokens[0].contains("@") || Self.looksLikeIPv4(tokens[0]) || tokens[0].contains(".") {
                    targetToken = tokens[0]
                    alias = tokens.dropFirst().joined(separator: " ")
                } else {
                    alias = tokens[0]
                    targetToken = tokens[1]
                }
            }

            let parsed = VPSHost.parseEndpoint(raw: targetToken, defaultUser: defaultUser, defaultPort: defaultPort)
            guard !parsed.address.isEmpty else { continue }

            let beforeCount = hosts.count
            addHost(VPSHost(
                name: alias,
                address: parsed.address,
                user: parsed.user,
                port: parsed.port,
                rdpEnabled: rdpEnabled,
                rdpAddress: rdpAddress,
                rdpPort: rdpPort,
                rdpUser: rdpUser
            ))
            if hosts.count > beforeCount {
                added += 1
            }
        }
        return added
    }

    private static func looksLikeIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".")
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { Int($0) != nil }
    }

    // MARK: - Tailscale Node Discovery

    func discoverTailscalePeers() {
        let candidates = [
            dependencyManager.tailscaleCLIPath,
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale"
        ].compactMap { $0 }

        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            self.tailscaleError = "未在本机检测到 Tailscale 客户端命令行工具，可在「环境依赖」中自动安装。"
            return
        }

        isLoadingTailscale = true
        tailscaleError = nil
        tailscalePeers = []
        let existingAddresses = Set(hosts.map(\.address))

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            proc.arguments = ["status", "--json"]
            proc.environment = TailscaleMonitor.cleanCLIEnvironment()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()

                final class PipeBox: @unchecked Sendable {
                    var data = Data()
                }
                let outBox = PipeBox()
                let errBox = PipeBox()
                let readGroup = DispatchGroup()

                readGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
                    readGroup.leave()
                }

                readGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    readGroup.leave()
                }

                proc.waitUntilExit()
                readGroup.wait()

                let outData = outBox.data
                let errData = errBox.data

                guard proc.terminationStatus == 0 else {
                    let errStr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    let msg = errStr.isEmpty ? "Tailscale 状态读取失败，请确认 Tailscale 正在运行。" : errStr
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.isLoadingTailscale = false
                            self?.tailscaleError = msg
                        }
                    }
                    return
                }

                guard let root = try JSONSerialization.jsonObject(with: outData) as? [String: Any],
                      let peersDict = root["Peer"] as? [String: [String: Any]] else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.isLoadingTailscale = false
                            self?.tailscaleError = "未从 Tailscale 获取到其他节点。"
                        }
                    }
                    return
                }

                var discovered: [TailscalePeer] = []
                for (_, info) in peersDict {
                    let hostName = (info["HostName"] as? String) ?? ""
                    let dnsRaw = (info["DNSName"] as? String) ?? ""
                    let dnsShort = dnsRaw.split(separator: ".").first.map(String.init) ?? hostName
                    let os = (info["OS"] as? String) ?? "unknown"
                    let online = (info["Online"] as? Bool) ?? false
                    let ips = (info["TailscaleIPs"] as? [String]) ?? []
                    guard let ipv4 = ips.first(where: { $0.contains(".") }) ?? ips.first else { continue }

                    let already = existingAddresses.contains(ipv4) || (!dnsShort.isEmpty && existingAddresses.contains(dnsShort))
                    let shouldPreselect = online && os.lowercased() == "linux" && !already
                    let displayHostName = (hostName.lowercased().hasPrefix("instance-") && !dnsShort.isEmpty) ? dnsShort : (hostName.isEmpty ? dnsShort : hostName)
                    discovered.append(
                        TailscalePeer(
                            hostName: displayHostName,
                            dnsName: dnsShort,
                            ip: ipv4,
                            os: os,
                            online: online,
                            isSelected: shouldPreselect,
                            alreadyAdded: already
                        )
                    )
                }

                discovered.sort { lhs, rhs in
                    if lhs.online != rhs.online { return lhs.online && !rhs.online }
                    let lhsLinux = lhs.os.lowercased() == "linux"
                    let rhsLinux = rhs.os.lowercased() == "linux"
                    if lhsLinux != rhsLinux { return lhsLinux }
                    return lhs.hostName.localizedCaseInsensitiveCompare(rhs.hostName) == .orderedAscending
                }

                let finalDiscovered = discovered
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.isLoadingTailscale = false
                        self?.tailscalePeers = finalDiscovered
                        if finalDiscovered.isEmpty {
                            self?.tailscaleError = "当前 Tailscale 网络下暂无其他节点。"
                        }
                    }
                }
            } catch {
                let errMsg = "调用 Tailscale 失败: \(error.localizedDescription)"
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.isLoadingTailscale = false
                        self?.tailscaleError = errMsg
                    }
                }
            }
        }
    }

    func importSelectedTailscalePeers(user: String = "ubuntu", port: Int = 22) -> Int {
        var count = 0
        for peer in tailscalePeers where peer.isSelected && !peer.alreadyAdded {
            let before = hosts.count
            addHost(VPSHost(name: peer.hostName, address: peer.ip, user: user, port: port))
            if hosts.count > before {
                count += 1
            }
        }
        return count
    }

    // MARK: - One-Click Terminal SSH & Windows App RDP

    func connectTerminalSSH(for host: VPSHost) {
        Task { [weak self] in
            guard let self else { return }

            if host.sshAuthMode == .password && !host.sshPassword.isEmpty {
                let ok = await dependencyManager.ensureInstalled([.sshpass], autoInstall: autoInstallDependencies) { [weak self] level, msg in
                    self?.appendLog(hostId: host.id, level: level, message: msg)
                }
                guard ok else { return }
            }

            do {
                try sessionLauncher.launchTerminalSSH(host: host, sshpassPath: dependencyManager.sshpassPath)
                appendLog(hostId: host.id, level: .success, message: "已打开 macOS 终端连接 SSH (\(host.connectionLabel))。")
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(1200))
                    await self?.refreshTailscaleSessionsNow()
                }
            } catch {
                appendLog(hostId: host.id, level: .error, message: "启动 SSH 终端失败: \(error.localizedDescription)")
            }
        }
    }

    func connectWindowsAppRDP(for host: VPSHost) {
        guard host.hasValidRDP else {
            appendLog(hostId: host.id, level: .warning, message: "该主机尚未启用或配置有效的 RDP 地址。")
            editingHost = host
            return
        }

        Task { [weak self] in
            guard let self else { return }

            let ok = await dependencyManager.ensureInstalled([.windowsApp], autoInstall: autoInstallDependencies) { [weak self] level, msg in
                self?.appendLog(hostId: host.id, level: level, message: msg)
            }
            guard ok else { return }

            guard let winAppURL = dependencyManager.windowsAppURL else {
                appendLog(hostId: host.id, level: .error, message: "未找到 Windows App，请检查「环境依赖」。")
                return
            }

            do {
                try await sessionLauncher.launchWindowsAppRDP(host: host, windowsAppURL: winAppURL) { [weak self] level, msg in
                    self?.appendLog(hostId: host.id, level: level, message: msg)
                }
                appendLog(hostId: host.id, level: .success, message: "已启动 Windows App 连接 RDP (\(host.rdpConnectionLabel))。")
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(1200))
                    await self?.refreshTailscaleSessionsNow()
                }
            } catch {
                appendLog(hostId: host.id, level: .error, message: "启动 RDP 连接失败: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Ansible Execution

    func runPingCheck(onlyHost: VPSHost? = nil) {
        let targets = onlyHost.map { [$0] } ?? selectedHosts
        Task { await startPlaybookWithPreflight(mode: .ping, targets: targets) }
    }

    func runUpgrade(onlyHost: VPSHost? = nil) {
        let targets = onlyHost.map { [$0] } ?? selectedHosts
        Task { await startPlaybookWithPreflight(mode: .upgrade, targets: targets) }
    }

    func requestRebootSuggestedHosts() {
        let targets = rebootRequiredHosts
        guard !targets.isEmpty else {
            appendLog(hostId: nil, level: .info, message: "当前没有标记为「建议重启」的云主机（可先执行一键升级或测试连接）。")
            return
        }
        pendingRebootTargets = targets
        showingRebootConfirm = true
    }

    func requestRebootSingleHost(_ host: VPSHost) {
        pendingRebootTargets = [host]
        showingRebootConfirm = true
    }

    func confirmReboot() {
        let targets = pendingRebootTargets
        pendingRebootTargets = []
        guard !targets.isEmpty else { return }
        Task { await startPlaybookWithPreflight(mode: .reboot, targets: targets) }
    }

    func stopCurrentTask() {
        guard isRunning, let proc = currentProcess else { return }
        wasCancelledByUser = true
        appendLog(hostId: nil, level: .warning, message: "正在终止当前 Ansible 任务...")

        let parentPid = proc.processIdentifier
        if parentPid > 0 {
            let killChildren = Process()
            killChildren.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            killChildren.arguments = ["-TERM", "-P", "\(parentPid)"]
            try? killChildren.run()
        }
        proc.terminate()

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.0) {
            if proc.isRunning {
                if parentPid > 0 {
                    let forceKillChildren = Process()
                    forceKillChildren.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
                    forceKillChildren.arguments = ["-KILL", "-P", "\(parentPid)"]
                    try? forceKillChildren.run()
                }
                kill(parentPid, SIGKILL)
            }
        }
    }

    private func startPlaybookWithPreflight(mode: RunMode, targets: [VPSHost]) async {
        guard !isRunning else { return }
        guard !targets.isEmpty else {
            appendLog(hostId: nil, level: .warning, message: "请先添加并勾选至少一台云主机。")
            return
        }

        var requiredDeps: [DependencyKind] = [.ansible]
        if targets.contains(where: { $0.sshAuthMode == .password && !$0.sshPassword.isEmpty }) {
            requiredDeps.append(.sshpass)
        }

        let depsReady = await dependencyManager.ensureInstalled(requiredDeps, autoInstall: autoInstallDependencies) { [weak self] level, msg in
            self?.appendLog(hostId: nil, level: level, message: msg)
        }
        guard depsReady else { return }

        guard let ansibleBin = dependencyManager.ansiblePlaybookPath,
              FileManager.default.isExecutableFile(atPath: ansibleBin) else {
            appendLog(hostId: nil, level: .error, message: "未找到 ansible-playbook 可执行文件，请检查「环境依赖」。")
            return
        }

        startPlaybook(mode: mode, targets: targets, ansibleBinaryPath: ansibleBin)
    }

    private func startPlaybook(mode: RunMode, targets: [VPSHost], ansibleBinaryPath: String) {
        guard !isRunning else { return }
        guard let prepared = prepareRuntimeAssets(for: targets) else {
            appendLog(hostId: nil, level: .error, message: "准备 Ansible 运行文件失败。")
            return
        }

        isRunning = true
        wasCancelledByUser = false
        receivedStatsEvent = false
        currentMode = mode
        elapsedSeconds = 0
        keyToHostId.removeAll()
        activeHostIds = Set(targets.map(\.id))

        for host in targets {
            keyToHostId[host.inventoryKey] = host.id
            let existingRebootFlag = runtimeStates[host.id]?.rebootRequired ?? host.needsReboot
            let existingRebootReason = runtimeStates[host.id]?.rebootReason ?? host.rebootReason
            let existingRebootPkgs = runtimeStates[host.id]?.rebootPackages ?? []
            let queueText: String
            switch mode {
            case .upgrade: queueText = "排队等待升级..."
            case .ping: queueText = "等待连接检测..."
            case .reboot: queueText = "准备重启主机..."
            }
            runtimeStates[host.id] = HostRuntimeState(
                phase: .queued,
                progress: 0.05,
                statusDetail: queueText,
                upgradablePackages: [],
                didUpgradePackages: false,
                upgradedPackageCount: 0,
                rebootRequired: existingRebootFlag,
                rebootReason: existingRebootReason,
                rebootPackages: existingRebootPkgs
            )
        }

        let actionTitle: String
        switch mode {
        case .upgrade:
            actionTitle = "开始批量升级 \(targets.count) 台云主机 (sudo apt update && sudo apt upgrade -y)"
        case .ping:
            actionTitle = "开始检测 \(targets.count) 台云主机的 SSH 连接、Sudo 权限与待重启状态"
        case .reboot:
            actionTitle = "开始重启 \(targets.count) 台建议重启的云主机并自动等待恢复上线"
        }
        appendLog(hostId: nil, level: .step, message: "━━━ \(actionTitle) ━━━")

        startElapsedTimer()

        let playbookURL: URL
        switch mode {
        case .upgrade: playbookURL = prepared.upgradePlaybook
        case .ping: playbookURL = prepared.pingPlaybook
        case .reboot: playbookURL = prepared.rebootPlaybook
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ansibleBinaryPath)
        proc.currentDirectoryURL = runtimeDir

        var args = [
            "-i", prepared.inventoryURL.path,
            playbookURL.path
        ]
        if mode == .upgrade {
            args.append(contentsOf: ["-e", "auto_remove=\(autoRemovePackages ? "true" : "false")"])
        }
        proc.arguments = args

        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:\(home)/.local/bin:\(existingPath)"
        env["HOME"] = home
        env["LANG"] = "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONWARNINGS"] = "ignore:DSA is deprecated"
        env["ANSIBLE_FORCE_COLOR"] = "0"
        env["ANSIBLE_NOCOLOR"] = "1"
        env["ANSIBLE_HOST_KEY_CHECKING"] = "False"
        env["ANSIBLE_DEPRECATION_WARNINGS"] = "False"
        env["ANSIBLE_CONFIG"] = prepared.configURL.path
        env["ANSIBLE_CALLBACK_PLUGINS"] = prepared.callbackDirURL.path
        env["ANSIBLE_STDOUT_CALLBACK"] = "vps_stream"
        env["ANSIBLE_LOCAL_TEMP"] = runtimeDir.appendingPathComponent("local_tmp").path
        let cpDir = runtimeDir.appendingPathComponent("cp", isDirectory: true)
        try? FileManager.default.createDirectory(at: cpDir, withIntermediateDirectories: true)
        env["ANSIBLE_SSH_CONTROL_PATH_DIR"] = cpDir.path
        proc.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let stdoutBuffer = StreamLineBuffer()
        let stderrBuffer = StreamLineBuffer()
        let ioGroup = DispatchGroup()

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        let weakSelf = WeakBox(self)

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let data = stdoutHandle.availableData
                if data.isEmpty { break }
                let lines = stdoutBuffer.append(data)
                if !lines.isEmpty {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            for line in lines {
                                weakSelf.value?.handleStdoutLine(line)
                            }
                        }
                    }
                }
            }
            if let remOut = stdoutBuffer.flushRemainder() {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        weakSelf.value?.handleStdoutLine(remOut)
                    }
                }
            }
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let data = stderrHandle.availableData
                if data.isEmpty { break }
                let lines = stderrBuffer.append(data)
                if !lines.isEmpty {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            for line in lines {
                                weakSelf.value?.handleStderrLine(line)
                            }
                        }
                    }
                }
            }
            if let remErr = stderrBuffer.flushRemainder() {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        weakSelf.value?.handleStderrLine(remErr)
                    }
                }
            }
            ioGroup.leave()
        }

        proc.terminationHandler = { finishedProc in
            let exitCode = finishedProc.terminationStatus
            ioGroup.notify(queue: .main) {
                MainActor.assumeIsolated {
                    weakSelf.value?.handleProcessTermination(exitCode: exitCode)
                }
            }
        }

        do {
            try proc.run()
            self.currentProcess = proc
        } catch {
            stopElapsedTimer()
            isRunning = false
            appendLog(hostId: nil, level: .error, message: "启动 ansible-playbook 失败: \(error.localizedDescription)")
        }
    }

    private func startElapsedTimer() {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.isRunning else { break }
                self.elapsedSeconds += 1
            }
        }
    }

    private func stopElapsedTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    // MARK: - Event Stream Parsing

    private func handleStdoutLine(_ line: String) {
        let prefix = "@@VPS_EVENT@@"
        if line.hasPrefix(prefix) {
            let jsonText = String(line.dropFirst(prefix.count))
            guard let data = jsonText.data(using: .utf8) else {
                appendLog(hostId: nil, level: .warning, message: "事件编码异常: \(jsonText)")
                return
            }
            do {
                let ev = try JSONDecoder().decode(AnsibleEvent.self, from: data)
                processAnsibleEvent(ev)
            } catch {
                appendLog(hostId: nil, level: .warning, message: "事件 JSON 解析失败 (\(error.localizedDescription)): \(jsonText.prefix(200))")
            }
        } else {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                appendLog(hostId: nil, level: .detail, message: trimmed)
            }
        }
    }

    private func handleStderrLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.contains("[WARNING]") || trimmed.contains("DEPRECATION") {
            return
        }
        appendLog(hostId: nil, level: .warning, message: trimmed)
    }

    private struct ParsedShellInfo {
        var osInfo: String = ""
        var kernel: String = ""
        var uptime: String = ""
        var rebootRequired: Bool = false
        var rebootReason: String = ""
        var rebootPackages: [String] = []
    }

    private func parseKeyValueOutput(_ lines: [String]) -> ParsedShellInfo {
        var parsed = ParsedShellInfo()
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("OS_INFO=") {
                parsed.osInfo = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("KERNEL=") {
                parsed.kernel = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("UPTIME=") {
                parsed.uptime = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("REBOOT_REQUIRED=") {
                let val = String(line.dropFirst(16)).trimmingCharacters(in: .whitespaces).lowercased()
                parsed.rebootRequired = (val == "yes" || val == "true" || val == "1")
            } else if line.hasPrefix("REBOOT_REASON=") {
                parsed.rebootReason = String(line.dropFirst(14)).trimmingCharacters(in: .whitespaces)
            } else {
                parsed.rebootPackages.append(line)
            }
        }
        return parsed
    }

    private func parseUpgradedCountFromAptOutput(_ lines: [String]) -> Int? {
        for line in lines {
            if let range = line.range(of: #"(\d+)\s+upgraded"#, options: .regularExpression) {
                let match = String(line[range])
                if let numStr = match.split(whereSeparator: { !$0.isNumber }).first, let count = Int(numStr) {
                    return count
                }
            }
        }
        return nil
    }

    private func updatePersistedHostMetadata(
        hostId: UUID,
        osInfo: String? = nil,
        kernelInfo: String? = nil,
        needsReboot: Bool? = nil,
        rebootReason: String? = nil,
        markUpgraded: Bool = false
    ) {
        guard let idx = hosts.firstIndex(where: { $0.id == hostId }) else { return }
        var changed = false

        if let osInfo, !osInfo.isEmpty, hosts[idx].osInfo != osInfo {
            hosts[idx].osInfo = osInfo
            changed = true
        }
        if let kernelInfo, !kernelInfo.isEmpty, hosts[idx].kernelInfo != kernelInfo {
            hosts[idx].kernelInfo = kernelInfo
            changed = true
        }
        if let needsReboot, hosts[idx].needsReboot != needsReboot {
            hosts[idx].needsReboot = needsReboot
            changed = true
        }
        if let rebootReason, hosts[idx].rebootReason != rebootReason {
            hosts[idx].rebootReason = rebootReason
            changed = true
        }
        if markUpgraded {
            hosts[idx].lastUpgradedAt = Date()
            changed = true
        }

        if changed {
            saveHosts()
        }
    }

    private func processAnsibleEvent(_ ev: AnsibleEvent) {
        let hostId = ev.host.flatMap { keyToHostId[$0] }
        let taskName = ev.task ?? ""

        switch ev.event {
        case "runner_start":
            guard let hostId else { return }
            var state = runtimeStates[hostId] ?? HostRuntimeState()

            if currentMode == .reboot {
                if taskName.contains("[STEP:1]") {
                    state.phase = .rebooting
                    state.progress = 0.45
                    state.statusDetail = "正在重启主机并等待 SSH 恢复上线..."
                    appendLog(hostId: hostId, level: .step, message: "已下发重启指令，正在等待云主机重启并重新恢复 SSH 连接...")
                } else if taskName.contains("[STEP:2]") {
                    state.phase = .checkingReboot
                    state.progress = 0.88
                    state.statusDetail = "正在验证重启后内核与系统状态..."
                }
                runtimeStates[hostId] = state
                return
            }

            if currentMode == .ping {
                if taskName.contains("[STEP:1]") {
                    state.phase = .connecting
                    state.progress = 0.50
                    state.statusDetail = "正在检测 SSH、Sudo 与待重启状态..."
                    appendLog(hostId: hostId, level: .info, message: "正在检测 SSH 连接、Sudo 权限与系统待重启状态...")
                }
                runtimeStates[hostId] = state
                return
            }

            if taskName.contains("[STEP:1]") {
                state.phase = .connecting
                state.progress = 0.15
                state.statusDetail = "正在建立 SSH 连接并检测系统环境..."
                appendLog(hostId: hostId, level: .info, message: "正在通过 SSH 连接主机并检测系统信息...")
            } else if taskName.contains("[STEP:2]") {
                state.phase = .updatingCache
                state.progress = 0.35
                state.statusDetail = "正在执行 sudo apt update..."
                appendLog(hostId: hostId, level: .step, message: "正在更新 APT 软件源索引 (sudo apt update)...")
            } else if taskName.contains("[STEP:3]") {
                state.phase = .checkingPackages
                state.progress = 0.52
                state.statusDetail = "正在检查可升级软件包..."
            } else if taskName.contains("[STEP:4]") {
                state.phase = .upgrading
                state.progress = 0.72
                let count = state.upgradablePackages.count
                state.statusDetail = count > 0
                    ? "正在升级 \(count) 个软件包 (sudo apt upgrade -y)..."
                    : "正在校验系统升级状态 (sudo apt upgrade -y)..."
                appendLog(
                    hostId: hostId,
                    level: .step,
                    message: count > 0
                        ? "开始安装升级 \(count) 个软件包 (sudo apt upgrade -y)..."
                        : "执行 apt upgrade -y 校验..."
                )
            } else if taskName.contains("[STEP:5]") {
                state.phase = .checkingReboot
                state.progress = 0.92
                state.statusDetail = "正在检查系统重启要求..."
            }
            runtimeStates[hostId] = state

        case "runner_ok":
            guard let hostId else { return }
            var state = runtimeStates[hostId] ?? HostRuntimeState()

            if currentMode == .reboot {
                if taskName.contains("[STEP:1]") {
                    state.progress = 0.80
                    let secsText = ev.elapsed.map { " (耗时 \($0) 秒)" } ?? ""
                    state.statusDetail = "主机已重新上线\(secsText)，正在核验内核..."
                    appendLog(hostId: hostId, level: .success, message: "主机已完成重启并重新建立 SSH 连接\(secsText)。")
                } else if taskName.contains("[STEP:2]") {
                    let info = parseKeyValueOutput(ev.stdout_lines ?? [])
                    state.rebootRequired = info.rebootRequired
                    state.rebootReason = info.rebootReason
                    state.rebootPackages = info.rebootRequired ? info.rebootPackages : []
                    state.phase = .rebooted
                    state.progress = 1.0

                    updatePersistedHostMetadata(
                        hostId: hostId,
                        osInfo: info.osInfo,
                        kernelInfo: info.kernel,
                        needsReboot: info.rebootRequired,
                        rebootReason: info.rebootReason
                    )

                    let kernelLabel = info.kernel.isEmpty ? "" : " · 内核 \(info.kernel)"
                    if info.rebootRequired {
                        let reasonText = info.rebootReason.isEmpty ? "仍检测到待重启标记" : info.rebootReason
                        state.statusDetail = "已重启上线\(kernelLabel) · \(reasonText)"
                        appendLog(hostId: hostId, level: .warning, message: "重启完成（当前内核 \(info.kernel.isEmpty ? "未知" : info.kernel)，运行时间 \(info.uptime.isEmpty ? "刚刚启动" : info.uptime)），但仍检测到：\(reasonText)")
                    } else {
                        state.statusDetail = "重启成功并已上线\(kernelLabel)"
                        appendLog(hostId: hostId, level: .success, message: "重启验证完成：当前内核 \(info.kernel.isEmpty ? "未知" : info.kernel)，运行时间 \(info.uptime.isEmpty ? "刚刚启动" : info.uptime)，无待重启项。")
                    }
                }
                runtimeStates[hostId] = state
                return
            }

            if currentMode == .ping {
                if taskName.contains("[STEP:1]") {
                    let info = parseKeyValueOutput(ev.stdout_lines ?? [])
                    let osLabel = !info.osInfo.isEmpty ? info.osInfo : (ev.os_info ?? "Linux")
                    let kernelVal = !info.kernel.isEmpty ? info.kernel : (ev.kernel ?? "")

                    state.rebootRequired = info.rebootRequired
                    state.rebootReason = info.rebootReason
                    state.rebootPackages = info.rebootRequired ? info.rebootPackages : []
                    state.phase = .reachable
                    state.progress = 1.0

                    updatePersistedHostMetadata(
                        hostId: hostId,
                        osInfo: osLabel,
                        kernelInfo: kernelVal,
                        needsReboot: info.rebootRequired,
                        rebootReason: info.rebootReason
                    )

                    let kernelPart = kernelVal.isEmpty ? "" : " · 内核 \(kernelVal)"
                    if info.rebootRequired {
                        let reasonText = info.rebootReason.isEmpty ? "存在待生效更新" : info.rebootReason
                        state.statusDetail = "连接正常 · \(osLabel) · 建议重启 (\(reasonText))"
                        appendLog(hostId: hostId, level: .warning, message: "连接正常：\(osLabel)\(kernelPart)，Sudo 正常；检测到建议重启：\(reasonText)。")
                    } else {
                        state.statusDetail = "连接正常 · \(osLabel)\(kernelPart) · 无需重启"
                        appendLog(hostId: hostId, level: .success, message: "连接验证成功：\(osLabel)\(kernelPart)，Sudo 权限正常，无需重启。")
                    }
                }
                runtimeStates[hostId] = state
                return
            }

            if taskName.contains("[STEP:1]") {
                let info = parseKeyValueOutput(ev.stdout_lines ?? [])
                let osLabel = !info.osInfo.isEmpty ? info.osInfo : (ev.os_info ?? "Linux")
                let kernelVal = !info.kernel.isEmpty ? info.kernel : (ev.kernel ?? "")
                updatePersistedHostMetadata(hostId: hostId, osInfo: osLabel, kernelInfo: kernelVal)

                state.progress = 0.22
                state.statusDetail = "已连接 · \(osLabel)"
                let kernelLabel = kernelVal.isEmpty ? "" : " (Kernel \(kernelVal))"
                appendLog(hostId: hostId, level: .info, message: "已连接主机：\(osLabel)\(kernelLabel)")
            } else if taskName.contains("[STEP:2]") {
                state.progress = 0.45
                state.statusDetail = "APT 软件源索引已更新"
                appendLog(hostId: hostId, level: .info, message: "软件源索引更新完成 (apt update)。")
            } else if taskName.contains("[STEP:3]") {
                let pkgLines = (ev.stdout_lines ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("Listing...") }
                state.upgradablePackages = pkgLines
                state.progress = 0.60
                if pkgLines.isEmpty {
                    state.statusDetail = "未发现待升级软件包"
                    appendLog(hostId: hostId, level: .info, message: "当前所有软件包均已是最新版本。")
                } else {
                    state.statusDetail = "发现 \(pkgLines.count) 个可升级软件包"
                    appendLog(hostId: hostId, level: .info, message: "发现 \(pkgLines.count) 个待升级软件包：")
                    for line in pkgLines.prefix(25) {
                        appendLog(hostId: hostId, level: .detail, message: "  • \(line)")
                    }
                    if pkgLines.count > 25 {
                        appendLog(hostId: hostId, level: .detail, message: "  ... 以及其余 \(pkgLines.count - 25) 个软件包")
                    }
                }
            } else if taskName.contains("[STEP:4]") {
                state.progress = 0.88
                let outLines = (ev.stdout_lines ?? []).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                for line in outLines {
                    appendLog(hostId: hostId, level: .detail, message: "  \(line)")
                }
                let didChange = (ev.changed == true)
                state.didUpgradePackages = didChange
                if didChange {
                    state.upgradedPackageCount = parseUpgradedCountFromAptOutput(outLines) ?? state.upgradablePackages.count
                    state.statusDetail = "软件包升级安装完成"
                    appendLog(hostId: hostId, level: .success, message: "软件包升级安装已完成。")
                } else {
                    state.upgradedPackageCount = 0
                    if !state.upgradablePackages.isEmpty {
                        state.statusDetail = "有保持暂缓(phased/kept back)包未升级"
                        appendLog(hostId: hostId, level: .info, message: "apt upgrade -y 未实际变更软件包（部分包可能处于 Ubuntu phased/kept-back 状态）。")
                    } else {
                        state.statusDetail = "无需变更，系统已是最新"
                    }
                }
            } else if taskName.contains("[STEP:5]") {
                let info = parseKeyValueOutput(ev.stdout_lines ?? [])
                state.rebootRequired = info.rebootRequired
                state.rebootReason = info.rebootReason
                state.rebootPackages = info.rebootRequired ? info.rebootPackages : []
                state.progress = 1.0

                let upgradedCount = state.didUpgradePackages ? max(state.upgradedPackageCount, 1) : 0
                if state.didUpgradePackages {
                    state.phase = .succeededChanged
                    state.statusDetail = info.rebootRequired
                        ? "已升级 \(upgradedCount) 个包 · 建议重启"
                        : "升级完成 (已更新 \(upgradedCount) 个包)"
                } else {
                    state.phase = .succeededUpToDate
                    if info.rebootRequired {
                        let reasonSuffix = info.rebootReason.isEmpty ? "" : " (\(info.rebootReason))"
                        state.statusDetail = "已是最新 · 建议重启\(reasonSuffix)"
                    } else {
                        state.statusDetail = "已是最新，无需升级"
                    }
                }

                updatePersistedHostMetadata(
                    hostId: hostId,
                    needsReboot: info.rebootRequired,
                    rebootReason: info.rebootReason,
                    markUpgraded: true
                )

                if info.rebootRequired {
                    let reasonDesc = info.rebootReason.isEmpty ? "检测到待生效更新" : info.rebootReason
                    appendLog(hostId: hostId, level: .warning, message: "升级流程完成！\(reasonDesc)，建议重启主机。")
                } else {
                    appendLog(hostId: hostId, level: .success, message: "升级流程全部完成，无需重启。")
                }
            }
            runtimeStates[hostId] = state

        case "runner_failed":
            guard let hostId else { return }
            if ev.ignore_errors == true { return }
            var state = runtimeStates[hostId] ?? HostRuntimeState()
            state.phase = .failed
            state.progress = 1.0
            let reason = firstNonEmpty(ev.msg, ev.stderr, ev.stdout) ?? "任务执行失败"
            state.statusDetail = "失败: \(reason.prefix(60))"
            runtimeStates[hostId] = state

            appendLog(hostId: hostId, level: .error, message: "任务失败 (\(taskName)): \(reason)")
            for errLine in (ev.stderr_lines ?? []).prefix(15) where !errLine.isEmpty {
                appendLog(hostId: hostId, level: .error, message: "  \(errLine)")
            }

        case "runner_unreachable":
            guard let hostId else { return }
            var state = runtimeStates[hostId] ?? HostRuntimeState()
            state.phase = .unreachable
            state.progress = 1.0
            let reason = ev.msg ?? "SSH 无法连接"
            state.statusDetail = "SSH 无法连接"
            runtimeStates[hostId] = state
            appendLog(hostId: hostId, level: .error, message: "无法连接主机: \(reason)")

        case "no_hosts":
            for id in activeHostIds {
                var state = runtimeStates[id] ?? HostRuntimeState()
                state.phase = .failed
                state.progress = 1.0
                state.statusDetail = "未匹配到主机，请检查配置"
                runtimeStates[id] = state
            }
            appendLog(hostId: nil, level: .error, message: "Ansible 未匹配到任何可执行主机，请检查 Inventory 配置。")

        case "stats":
            receivedStatsEvent = true
            let okHosts = completedCount
            let failHosts = failedCount
            if okHosts == 0 && failHosts == 0 && !activeHostIds.isEmpty {
                for id in activeHostIds {
                    if let st = runtimeStates[id], st.phase.isRunning {
                        var updated = st
                        updated.phase = .failed
                        updated.progress = 1.0
                        updated.statusDetail = "任务未执行，请查看日志错误"
                        runtimeStates[id] = updated
                    }
                }
                appendLog(
                    hostId: nil,
                    level: .error,
                    message: "━━━ 执行未完成：未匹配或 Inventory 解析失败，总耗时 \(formattedElapsed) ━━━"
                )
            } else {
                appendLog(
                    hostId: nil,
                    level: failHosts == 0 ? .success : .warning,
                    message: "━━━ 执行汇总：成功 \(okHosts) 台，失败/不可达 \(failHosts) 台，总耗时 \(formattedElapsed) ━━━"
                )
            }

        default:
            break
        }
    }

    private func handleProcessTermination(exitCode: Int32) {
        stopElapsedTimer()
        isRunning = false
        currentProcess = nil

        // Terminate Ansible's temporary ControlMaster mux sockets so they don't keep port 22 ESTABLISHED
        let cpPath = runtimeDir.appendingPathComponent("cp").path
        let muxCleanup = Process()
        muxCleanup.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        muxCleanup.arguments = ["-TERM", "-f", cpPath]
        try? muxCleanup.run()

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            await self?.refreshTailscaleSessionsNow()
        }

        if wasCancelledByUser {
            for id in activeHostIds {
                if var st = runtimeStates[id], st.phase.isRunning {
                    st.phase = .cancelled
                    st.statusDetail = "已手动停止"
                    runtimeStates[id] = st
                }
            }
            appendLog(hostId: nil, level: .warning, message: "任务已由用户手动停止。")
            return
        }

        for id in activeHostIds {
            if var st = runtimeStates[id], st.phase.isRunning {
                st.phase = .failed
                st.progress = 1.0
                st.statusDetail = exitCode == 0
                    ? "未收到完整状态回执，请重试"
                    : "异常退出 (代码 \(exitCode))"
                runtimeStates[id] = st
            }
        }

        if exitCode != 0 && !receivedStatsEvent {
            appendLog(hostId: nil, level: .error, message: "Ansible 进程异常退出 (代码 \(exitCode))。")
        }
    }

    private func firstNonEmpty(_ values: String?...) -> String? {
        for v in values {
            if let t = v?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                return t
            }
        }
        return nil
    }

    // MARK: - Logging & Helpers

    func appendLog(hostId: UUID?, level: LogLevel, message: String) {
        let hostName = hostId.flatMap { id in hosts.first(where: { $0.id == id })?.displayName }
        logs.append(LogEntry(timestamp: Date(), hostId: hostId, hostName: hostName, level: level, message: message))
        if logs.count > 3000 {
            logs.removeFirst(logs.count - 3000)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    func copyLogsToClipboard() {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let text = filteredLogs.map { entry in
            let ts = formatter.string(from: entry.timestamp)
            if let hostName = entry.hostName {
                return "[\(ts)] [\(hostName)] \(entry.message)"
            } else {
                return "[\(ts)] \(entry.message)"
            }
        }.joined(separator: "\n")

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openConfigFolder() {
        if let workspaceAnsible = locateAdjacentAnsibleDir() {
            NSWorkspace.shared.open(workspaceAnsible)
        } else {
            NSWorkspace.shared.open(appSupportDir)
        }
    }

    // MARK: - Runtime Asset Preparation

    private struct PreparedAssets {
        let configURL: URL
        let inventoryURL: URL
        let upgradePlaybook: URL
        let pingPlaybook: URL
        let rebootPlaybook: URL
        let callbackDirURL: URL
    }

    private func prepareRuntimeAssets(for targets: [VPSHost]) -> PreparedAssets? {
        let fm = FileManager.default
        let cbDir = runtimeDir.appendingPathComponent("callback_plugins", isDirectory: true)
        try? fm.createDirectory(at: cbDir, withIntermediateDirectories: true)

        guard let sourceAnsible = locateSourceAnsibleDir() else {
            return nil
        }

        let filesToCopy: [(String, URL)] = [
            ("ansible.cfg", runtimeDir.appendingPathComponent("ansible.cfg")),
            ("upgrade.yml", runtimeDir.appendingPathComponent("upgrade.yml")),
            ("ping.yml", runtimeDir.appendingPathComponent("ping.yml")),
            ("reboot.yml", runtimeDir.appendingPathComponent("reboot.yml")),
            ("callback_plugins/vps_stream.py", cbDir.appendingPathComponent("vps_stream.py"))
        ]

        for (relPath, destURL) in filesToCopy {
            let srcURL = sourceAnsible.appendingPathComponent(relPath)
            guard fm.fileExists(atPath: srcURL.path) else { return nil }
            try? fm.removeItem(at: destURL)
            do {
                try fm.copyItem(at: srcURL, to: destURL)
            } catch {
                return nil
            }
        }

        let runInventoryURL = runtimeDir.appendingPathComponent("run_inventory.json")
        do {
            let invData = try buildJSONInventoryData(for: targets)
            try invData.write(to: runInventoryURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: runInventoryURL.path)
        } catch {
            return nil
        }

        return PreparedAssets(
            configURL: runtimeDir.appendingPathComponent("ansible.cfg"),
            inventoryURL: runInventoryURL,
            upgradePlaybook: runtimeDir.appendingPathComponent("upgrade.yml"),
            pingPlaybook: runtimeDir.appendingPathComponent("ping.yml"),
            rebootPlaybook: runtimeDir.appendingPathComponent("reboot.yml"),
            callbackDirURL: cbDir
        )
    }

    private func locateSourceAnsibleDir() -> URL? {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("ansible"),
           fm.fileExists(atPath: bundled.appendingPathComponent("upgrade.yml").path) {
            return bundled
        }
        if let adjacent = locateAdjacentAnsibleDir() {
            return adjacent
        }
        return nil
    }

    private func locateAdjacentAnsibleDir() -> URL? {
        let fm = FileManager.default
        let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent()
        let candidate = bundleParent.appendingPathComponent("ansible", isDirectory: true)
        if fm.fileExists(atPath: candidate.appendingPathComponent("upgrade.yml").path) {
            return candidate
        }
        let cwdCandidate = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("ansible", isDirectory: true)
        if fm.fileExists(atPath: cwdCandidate.appendingPathComponent("upgrade.yml").path) {
            return cwdCandidate
        }
        return nil
    }
}
