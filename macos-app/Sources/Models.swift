import Foundation
import SwiftUI

enum SSHAuthMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case defaultKey = "defaultKey"
    case privateKey = "privateKey"
    case password = "password"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .defaultKey: return "默认 SSH 密钥 (免密)"
        case .privateKey: return "指定私钥文件"
        case .password: return "SSH 密码"
        }
    }
}

struct VPSHost: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String

    // SSH Configuration
    var address: String
    var user: String = "ubuntu"
    var port: Int = 22
    var sshAuthMode: SSHAuthMode = .defaultKey
    var sshKeyPath: String = ""
    var sshPassword: String = ""
    var sudoPassword: String = ""

    // Optional RDP Configuration
    var rdpEnabled: Bool = false
    var rdpAddress: String = ""
    var rdpPort: Int = 3389
    var rdpUser: String = "ubuntu"
    var rdpPassword: String = ""
    var rdpDomain: String = ""
    var rdpFullScreen: Bool = false

    // Selection & Persisted Runtime Metadata
    var isSelected: Bool = true
    var osInfo: String = ""
    var kernelInfo: String = ""
    var needsReboot: Bool = false
    var rebootReason: String = ""
    var lastUpgradedAt: Date? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case address
        case user
        case port
        case sshAuthMode
        case sshKeyPath
        case sshPassword
        case sudoPassword
        case rdpEnabled
        case rdpAddress
        case rdpPort
        case rdpUser
        case rdpPassword
        case rdpDomain
        case rdpFullScreen
        case isSelected
        case osInfo
        case kernelInfo
        case needsReboot
        case rebootReason
        case lastUpgradedAt
    }

    init(
        id: UUID = UUID(),
        name: String,
        address: String,
        user: String = "ubuntu",
        port: Int = 22,
        sshAuthMode: SSHAuthMode = .defaultKey,
        sshKeyPath: String = "",
        sshPassword: String = "",
        sudoPassword: String = "",
        rdpEnabled: Bool = false,
        rdpAddress: String = "",
        rdpPort: Int = 3389,
        rdpUser: String = "ubuntu",
        rdpPassword: String = "",
        rdpDomain: String = "",
        rdpFullScreen: Bool = false,
        isSelected: Bool = true,
        osInfo: String = "",
        kernelInfo: String = "",
        needsReboot: Bool = false,
        rebootReason: String = "",
        lastUpgradedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.user = user
        self.port = port
        self.sshAuthMode = sshAuthMode
        self.sshKeyPath = sshKeyPath
        self.sshPassword = sshPassword
        self.sudoPassword = sudoPassword
        self.rdpEnabled = rdpEnabled
        self.rdpAddress = rdpAddress
        self.rdpPort = rdpPort
        self.rdpUser = rdpUser
        self.rdpPassword = rdpPassword
        self.rdpDomain = rdpDomain
        self.rdpFullScreen = rdpFullScreen
        self.isSelected = isSelected
        self.osInfo = osInfo
        self.kernelInfo = kernelInfo
        self.needsReboot = needsReboot
        self.rebootReason = rebootReason
        self.lastUpgradedAt = lastUpgradedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.address = try container.decode(String.self, forKey: .address)
        self.user = try container.decodeIfPresent(String.self, forKey: .user) ?? "ubuntu"
        self.port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 22
        self.sshAuthMode = try container.decodeIfPresent(SSHAuthMode.self, forKey: .sshAuthMode) ?? .defaultKey
        self.sshKeyPath = try container.decodeIfPresent(String.self, forKey: .sshKeyPath) ?? ""
        self.sshPassword = try container.decodeIfPresent(String.self, forKey: .sshPassword) ?? ""
        self.sudoPassword = try container.decodeIfPresent(String.self, forKey: .sudoPassword) ?? ""
        self.rdpEnabled = try container.decodeIfPresent(Bool.self, forKey: .rdpEnabled) ?? false
        self.rdpAddress = try container.decodeIfPresent(String.self, forKey: .rdpAddress) ?? ""
        self.rdpPort = try container.decodeIfPresent(Int.self, forKey: .rdpPort) ?? 3389
        self.rdpUser = try container.decodeIfPresent(String.self, forKey: .rdpUser) ?? "ubuntu"
        self.rdpPassword = try container.decodeIfPresent(String.self, forKey: .rdpPassword) ?? ""
        self.rdpDomain = try container.decodeIfPresent(String.self, forKey: .rdpDomain) ?? ""
        self.rdpFullScreen = try container.decodeIfPresent(Bool.self, forKey: .rdpFullScreen) ?? false
        self.isSelected = try container.decodeIfPresent(Bool.self, forKey: .isSelected) ?? true
        self.osInfo = try container.decodeIfPresent(String.self, forKey: .osInfo) ?? ""
        self.kernelInfo = try container.decodeIfPresent(String.self, forKey: .kernelInfo) ?? ""
        self.needsReboot = try container.decodeIfPresent(Bool.self, forKey: .needsReboot) ?? false
        self.rebootReason = try container.decodeIfPresent(String.self, forKey: .rebootReason) ?? ""
        self.lastUpgradedAt = try container.decodeIfPresent(Date.self, forKey: .lastUpgradedAt)
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? address : trimmed
    }

    var connectionLabel: String {
        port == 22 ? "\(user)@\(address)" : "\(user)@\(address):\(port)"
    }

    var effectiveRDPAddress: String {
        let custom = Self.normalizeHostname(rdpAddress)
        return custom.isEmpty ? Self.normalizeHostname(address) : custom
    }

    var hasValidRDP: Bool {
        rdpEnabled && !effectiveRDPAddress.isEmpty
    }

    var rdpConnectionLabel: String {
        let cleanUser = rdpUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = effectiveRDPAddress
        let portSuffix = rdpPort != 3389 && rdpPort > 0 ? ":\(rdpPort)" : ""
        return cleanUser.isEmpty ? "\(host)\(portSuffix)" : "\(cleanUser)@\(host)\(portSuffix)"
    }

    var inventoryKey: String {
        let shortId = id.uuidString.prefix(8).lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = displayName
            .components(separatedBy: allowed.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        if cleaned.isEmpty {
            return "vps_\(shortId)"
        }
        return "\(cleaned)_\(shortId)"
    }

    static func normalizeHostname(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "ssh://", "rdp://", "tcp://"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if let slashIdx = s.firstIndex(of: "/") {
            s = String(s[..<slashIdx])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseEndpoint(
        raw: String,
        defaultUser: String,
        defaultPort: Int
    ) -> (user: String, address: String, port: Int) {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if working.lowercased().hasPrefix("ssh ") {
            working = String(working.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }
        working = normalizeHostname(working)

        var user = defaultUser.trimmingCharacters(in: .whitespacesAndNewlines)
        if user.isEmpty { user = "ubuntu" }
        var port = (defaultPort > 0 && defaultPort <= 65535) ? defaultPort : 22

        if let atIdx = working.firstIndex(of: "@") {
            let extractedUser = String(working[..<atIdx]).trimmingCharacters(in: .whitespaces)
            if !extractedUser.isEmpty {
                user = extractedUser
            }
            working = String(working[working.index(after: atIdx)...])
        }

        let colonCount = working.filter { $0 == ":" }.count
        if colonCount == 1, let colonIdx = working.lastIndex(of: ":") {
            let portStr = String(working[working.index(after: colonIdx)...])
            if let p = Int(portStr), p > 0 && p <= 65535 {
                port = p
                working = String(working[..<colonIdx])
            }
        }

        return (user, normalizeHostname(working), port)
    }
}

enum HostPhase: String, Equatable, Sendable {
    case idle
    case queued
    case connecting
    case updatingCache
    case checkingPackages
    case upgrading
    case checkingReboot
    case rebooting
    case rebooted
    case succeededChanged
    case succeededUpToDate
    case reachable
    case failed
    case unreachable
    case cancelled

    var isRunning: Bool {
        switch self {
        case .queued, .connecting, .updatingCache, .checkingPackages, .upgrading, .checkingReboot, .rebooting:
            return true
        default:
            return false
        }
    }

    var badgeText: String {
        switch self {
        case .idle: return "待命"
        case .queued: return "等待执行"
        case .connecting: return "连接检测中"
        case .updatingCache: return "更新软件源"
        case .checkingPackages: return "检查更新包"
        case .upgrading: return "升级安装中"
        case .checkingReboot: return "收尾检查"
        case .rebooting: return "重启恢复中"
        case .rebooted: return "已重启上线"
        case .succeededChanged: return "升级完成"
        case .succeededUpToDate: return "已是最新"
        case .reachable: return "连接正常"
        case .failed: return "执行失败"
        case .unreachable: return "无法连接"
        case .cancelled: return "已停止"
        }
    }

    var badgeColor: Color {
        switch self {
        case .idle: return .secondary
        case .queued: return .blue.opacity(0.75)
        case .connecting, .updatingCache, .checkingPackages, .upgrading, .checkingReboot:
            return .blue
        case .rebooting:
            return .orange
        case .succeededChanged, .reachable, .rebooted:
            return .green
        case .succeededUpToDate:
            return .teal
        case .failed, .unreachable:
            return .red
        case .cancelled:
            return .orange
        }
    }
}

struct HostRuntimeState: Equatable, Sendable {
    var phase: HostPhase = .idle
    var progress: Double = 0.0
    var statusDetail: String = "等待操作"
    var upgradablePackages: [String] = []
    var didUpgradePackages: Bool = false
    var upgradedPackageCount: Int = 0
    var rebootRequired: Bool = false
    var rebootReason: String = ""
    var rebootPackages: [String] = []
}

enum LogLevel: String, Sendable {
    case info
    case step
    case detail
    case success
    case warning
    case error
}

struct LogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let hostId: UUID?
    let hostName: String?
    let level: LogLevel
    let message: String
}

struct AnsibleEvent: Decodable, Sendable {
    let event: String
    let play: String?
    let task: String?
    let host: String?
    let changed: Bool?
    let ignore_errors: Bool?
    let msg: String?
    let stdout: String?
    let stderr: String?
    let stdout_lines: [String]?
    let stderr_lines: [String]?
    let os_info: String?
    let kernel: String?
    let elapsed: Int?
    let stats: [String: AnsibleHostStat]?
}

struct AnsibleHostStat: Decodable, Sendable {
    let ok: Int?
    let failures: Int?
    let unreachable: Int?
    let changed: Int?
    let skipped: Int?
}

struct TailscalePeer: Identifiable, Equatable, Sendable {
    var id: String { ip }
    let hostName: String
    let dnsName: String
    let ip: String
    let os: String
    let online: Bool
    var isSelected: Bool
    let alreadyAdded: Bool
}

enum TailscaleRouteKind: Equatable, Sendable {
    case direct(endpoint: String)
    case relay(code: String)

    var shortLabel: String {
        switch self {
        case .direct:
            return "直连"
        case .relay:
            return "Tailscale 中转"
        }
    }

    var detailLabel: String {
        switch self {
        case let .direct(endpoint):
            return endpoint.isEmpty ? "P2P 直连" : "P2P 直连 (\(endpoint))"
        case let .relay(code):
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "DERP 中转" : "DERP 中转 (\(trimmed.uppercased()))"
        }
    }
}

struct TailscaleActiveSession: Equatable, Sendable {
    let sshActive: Bool
    let rdpActive: Bool
    let route: TailscaleRouteKind

    var serviceText: String {
        switch (sshActive, rdpActive) {
        case (true, true): return "SSH + RDP 活跃"
        case (true, false): return "SSH 活跃"
        case (false, true): return "RDP 活跃"
        case (false, false): return ""
        }
    }

    var badgeText: String {
        "\(serviceText) · \(route.shortLabel)"
    }

    var tooltipText: String {
        "检测到活跃的 Tailscale \(serviceText)，传输路径：\(route.detailLabel)"
    }
}

enum DependencyKind: String, CaseIterable, Identifiable, Sendable {
    case homebrew
    case ansible
    case tailscale
    case sshpass
    case windowsApp

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .homebrew: return "Homebrew"
        case .ansible: return "Ansible (ansible-playbook)"
        case .tailscale: return "Tailscale 客户端"
        case .sshpass: return "sshpass (SSH 密码自动登录)"
        case .windowsApp: return "Windows App (RDP 客户端)"
        }
    }

    var description: String {
        switch self {
        case .homebrew:
            return "macOS 软件包管理器，用于自动安装缺失的命令行或桌面依赖"
        case .ansible:
            return "用于并发执行远程主机检测、系统升级 (apt) 与重启等待"
        case .tailscale:
            return "可选：用于自动发现 Tailscale 组网节点及组网直连"
        case .sshpass:
            return "按需：当主机配置为 SSH 密码登录时用于自动填充密码"
        case .windowsApp:
            return "微软官方 RDP 客户端，用于一键连接配置了 RDP 的远程桌面"
        }
    }

    var isCore: Bool {
        switch self {
        case .homebrew, .ansible:
            return true
        case .tailscale, .sshpass, .windowsApp:
            return false
        }
    }

    var brewInstallArgs: [String]? {
        switch self {
        case .homebrew: return nil
        case .ansible: return ["install", "ansible"]
        case .tailscale: return ["install", "--cask", "tailscale"]
        case .sshpass: return ["install", "sshpass"]
        case .windowsApp: return ["install", "--cask", "windows-app"]
        }
    }
}

struct DependencyState: Identifiable, Equatable, Sendable {
    var id: DependencyKind { kind }
    let kind: DependencyKind
    var isInstalled: Bool = false
    var path: String = ""
    var version: String = ""
    var isInstalling: Bool = false
}
