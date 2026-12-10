import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

enum AddHostTab: String, CaseIterable, Identifiable {
    case single = "单台添加"
    case batch = "批量导入"
    case tailscale = "Tailscale 发现"

    var id: String { rawValue }
}

@MainActor
final class HostFormModel: ObservableObject {
    @Published var selectedTab: AddHostTab = .single

    // Single / Edit Fields
    @Published var name: String = ""
    @Published var address: String = ""
    @Published var user: String = "ubuntu"
    @Published var portText: String = "22"
    @Published var sshAuthMode: SSHAuthMode = .defaultKey
    @Published var sshKeyPath: String = ""
    @Published var sshPassword: String = ""
    @Published var sudoPassword: String = ""

    // Optional RDP Fields
    @Published var rdpEnabled: Bool = false
    @Published var rdpAddress: String = ""
    @Published var rdpPortText: String = "3389"
    @Published var rdpUser: String = "ubuntu"
    @Published var rdpPassword: String = ""
    @Published var rdpDomain: String = ""
    @Published var rdpFullScreen: Bool = false

    // Batch Fields
    @Published var batchText: String = ""
    @Published var batchUser: String = "ubuntu"
    @Published var batchPortText: String = "22"

    // Tailscale Discovery Fields
    @Published var tsUser: String = "ubuntu"
    @Published var tsPortText: String = "22"

    private var loaded = false

    func loadIfNeeded(from host: VPSHost) {
        guard !loaded else { return }
        loaded = true
        name = host.name
        address = host.address
        user = host.user
        portText = "\(host.port)"
        sshAuthMode = host.sshAuthMode
        sshKeyPath = host.sshKeyPath
        sshPassword = host.sshPassword
        sudoPassword = host.sudoPassword

        rdpEnabled = host.rdpEnabled
        rdpAddress = host.rdpAddress
        rdpPortText = "\(host.rdpPort > 0 ? host.rdpPort : 3389)"
        rdpUser = host.rdpUser
        rdpPassword = host.rdpPassword
        rdpDomain = host.rdpDomain
        rdpFullScreen = host.rdpFullScreen
    }

    func buildDraft(id: UUID = UUID(), base: VPSHost? = nil) -> VPSHost {
        let sshPort = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 22
        let parsedRdpPort = Int(rdpPortText.trimmingCharacters(in: .whitespaces)) ?? 3389

        var host = base ?? VPSHost(name: name, address: address)
        host.id = id
        host.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        host.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        host.user = cleanUser.isEmpty ? "ubuntu" : cleanUser
        host.port = (sshPort > 0 && sshPort <= 65535) ? sshPort : 22
        host.sshAuthMode = sshAuthMode
        host.sshKeyPath = sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        host.sshPassword = sshPassword
        host.sudoPassword = sudoPassword

        host.rdpEnabled = rdpEnabled
        host.rdpAddress = VPSHost.normalizeHostname(rdpAddress)
        host.rdpPort = (parsedRdpPort > 0 && parsedRdpPort <= 65535) ? parsedRdpPort : 3389
        host.rdpUser = rdpUser.trimmingCharacters(in: .whitespacesAndNewlines)
        host.rdpPassword = rdpPassword
        host.rdpDomain = rdpDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        host.rdpFullScreen = rdpFullScreen
        return host
    }
}

struct AddHostSheet: View {
    @ObservedObject var vm: AnsibleViewModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = HostFormModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("添加云主机")
                        .font(.title3.weight(.semibold))
                    Text("配置 Tailscale / SSH 接入（默认密钥免密）与可选 RDP 远程桌面")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $form.selectedTab) {
                    ForEach(AddHostTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider()

            Group {
                switch form.selectedTab {
                case .single:
                    HostDetailFormFields(form: form)
                case .batch:
                    batchFormView
                case .tailscale:
                    tailscaleDiscoveryView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack {
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                switch form.selectedTab {
                case .single:
                    Button("添加主机") {
                        let draft = form.buildDraft()
                        vm.addHost(draft)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(form.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)

                case .batch:
                    Button("批量导入") {
                        let p = Int(form.batchPortText.trimmingCharacters(in: .whitespaces)) ?? 22
                        _ = vm.importBatchLines(form.batchText, defaultUser: form.batchUser, defaultPort: p)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(form.batchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                case .tailscale:
                    let selectedCount = vm.tailscalePeers.filter { $0.isSelected && !$0.alreadyAdded }.count
                    Button("导入已选 (\(selectedCount) 台)") {
                        let p = Int(form.tsPortText.trimmingCharacters(in: .whitespaces)) ?? 22
                        _ = vm.importSelectedTailscalePeers(user: form.tsUser, port: p)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedCount == 0)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 610, height: 590)
        .onChange(of: form.selectedTab) { _, newValue in
            if newValue == .tailscale && vm.tailscalePeers.isEmpty && !vm.isLoadingTailscale {
                vm.discoverTailscalePeers()
            }
        }
    }

    private var batchFormView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("每行输入一台云主机，支持可选 rdp= 参数：")
                .font(.callout.weight(.medium))
            Text("100.64.0.11\nhk-node1 100.64.0.12\nubuntu@100.64.0.13:22 rdp=ubuntu")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))

            TextEditor(text: $form.batchText)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )

            HStack(spacing: 16) {
                HStack(spacing: 6) {
                    Text("默认用户:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("ubuntu", text: $form.batchUser)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                }
                HStack(spacing: 6) {
                    Text("默认端口:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("22", text: $form.batchPortText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                }
                Spacer()
            }
        }
        .padding(20)
    }

    private var tailscaleDiscoveryView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("自动读取本机 Tailscale 组网中的节点（默认勾选在线 Linux 主机）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    vm.discoverTailscalePeers()
                } label: {
                    Label("刷新节点", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .disabled(vm.isLoadingTailscale)
            }

            if vm.isLoadingTailscale {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在从 Tailscale 获取组网主机...")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = vm.tailscaleError {
                VStack(spacing: 8) {
                    Image(systemName: "network.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach($vm.tailscalePeers) { $peer in
                        HStack(spacing: 10) {
                            Toggle("", isOn: $peer.isSelected)
                                .labelsHidden()
                                .disabled(peer.alreadyAdded)

                            Circle()
                                .fill(peer.online ? Color.green : Color.gray.opacity(0.45))
                                .frame(width: 8, height: 8)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(peer.hostName)
                                        .font(.body.weight(.medium))
                                    Text(peer.os)
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.14), in: Capsule())
                                    if peer.alreadyAdded {
                                        Text("已添加")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(peer.ip)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(peer.online ? "在线" : "离线")
                                .font(.caption)
                                .foregroundStyle(peer.online ? .green : .secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
            }

            HStack(spacing: 16) {
                HStack(spacing: 6) {
                    Text("SSH 用户:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("ubuntu", text: $form.tsUser)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                }
                HStack(spacing: 6) {
                    Text("SSH 端口:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("22", text: $form.tsPortText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                }
                Spacer()
            }
        }
        .padding(18)
    }
}

struct EditHostSheet: View {
    @ObservedObject var vm: AnsibleViewModel
    let originalHost: VPSHost
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = HostFormModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("编辑云主机")
                        .font(.title3.weight(.semibold))
                    Text(originalHost.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)

            Divider()

            HostDetailFormFields(form: form)

            Divider()

            HStack {
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存修改") {
                    let updated = form.buildDraft(id: originalHost.id, base: originalHost)
                    vm.updateHost(updated)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(form.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 600, height: 570)
        .onAppear {
            form.loadIfNeeded(from: originalHost)
        }
    }
}

private struct HostDetailFormFields: View {
    @ObservedObject var form: HostFormModel

    var body: some View {
        Form {
            Section("基本信息") {
                TextField("主机备注名称 (选填)", text: $form.name, prompt: Text("例如 东京轻量云-1"))
            }

            Section {
                TextField("IP 地址或 Tailscale 主机名 (必填)", text: $form.address, prompt: Text("例如 100.86.12.34 或 ubuntu@100.86.12.34"))
                    .font(.system(.body, design: .monospaced))
                TextField("SSH 用户名", text: $form.user, prompt: Text("ubuntu"))
                TextField("SSH 端口", text: $form.portText, prompt: Text(verbatim: "22"))
                    .font(.system(.body, design: .monospaced))

                Picker("SSH 认证方式", selection: $form.sshAuthMode) {
                    ForEach(SSHAuthMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                if form.sshAuthMode == .privateKey {
                    HStack {
                        TextField("私钥路径", text: $form.sshKeyPath, prompt: Text("例如 ~/.ssh/id_ed25519"))
                            .font(.system(.body, design: .monospaced))
                        Button("选择文件...") {
                            choosePrivateKeyFile()
                        }
                    }
                } else if form.sshAuthMode == .password {
                    SecureField("SSH 登录密码", text: $form.sshPassword)
                }

                SecureField("Sudo 密码 (若服务器已配置免密 sudo 可留空)", text: $form.sudoPassword)
            } header: {
                Text("SSH 配置")
            }

            Section {
                Toggle("启用 RDP 远程桌面配置 (可选)", isOn: $form.rdpEnabled)

                if form.rdpEnabled {
                    TextField("RDP 地址 (选填，留空则沿用主机 IP)", text: $form.rdpAddress, prompt: Text(form.address.isEmpty ? "例如 100.86.12.34" : form.address))
                        .font(.system(.body, design: .monospaced))
                    TextField("RDP 端口", text: $form.rdpPortText, prompt: Text(verbatim: "3389"))
                        .font(.system(.body, design: .monospaced))
                    TextField("RDP 用户名", text: $form.rdpUser, prompt: Text("例如 ubuntu 或 Administrator"))
                    SecureField("RDP 密码 (选填，连接时自动填入登录)", text: $form.rdpPassword, prompt: Text("选填"))
                    TextField("域 / Domain (选填)", text: $form.rdpDomain, prompt: Text("无域环境留空即可"))
                    Toggle("以全屏模式打开 Windows App", isOn: $form.rdpFullScreen)
                }
            } header: {
                Text("RDP 配置 (Windows App)")
            } footer: {
                if form.rdpEnabled {
                    Text("点击卡片上的「RDP」图标时，将直接通过 Tailscale / IP 弹出已连接的 Windows App，若填写了 RDP 密码会自动填入登录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func choosePrivateKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panel.allowedContentTypes = [.item]
        if panel.runModal() == .OK, let url = panel.url {
            form.sshKeyPath = url.path
        }
    }
}
