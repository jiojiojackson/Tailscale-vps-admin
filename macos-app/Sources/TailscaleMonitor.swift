import Foundation

enum TailscaleMonitor {
    private struct PeerSnapshot {
        let tailscaleIPs: [String]
        let hostName: String
        let dnsFull: String
        let dnsShort: String
        let active: Bool
        let curAddr: String
        let relay: String
        let peerRelay: String
    }

    static func probeSnapshot(
        hosts: [VPSHost],
        tailscaleCLIPath: String?,
        previousRoutes: [UUID: TailscaleRouteKind]
    ) -> (sessions: [UUID: TailscaleActiveSession], updatedRoutes: [UUID: TailscaleRouteKind]) {
        guard !hosts.isEmpty else {
            return ([:], [:])
        }

        let lsofOutput = runCommandOutput("/usr/sbin/lsof", args: ["-nP", "-iTCP", "-sTCP:ESTABLISHED", "-F", "n"], allowNonZeroExit: true)
        let remotePortsByIP = parseEstablishedRemotePortsFromLsof(lsofOutput)

        var peers: [PeerSnapshot] = []
        if let cli = resolveTailscaleCLI(preferred: tailscaleCLIPath) {
            let tsJson = runCommandOutput(cli, args: ["status", "--json"])
            peers = parseTailscalePeers(jsonString: tsJson)
        }

        // Index peers by lowercased IP, dnsShort, dnsFull, hostName for fast matching
        var peerByKey: [String: PeerSnapshot] = [:]
        for peer in peers {
            for ip in peer.tailscaleIPs where !ip.isEmpty {
                peerByKey[ip] = peer
            }
            if !peer.dnsShort.isEmpty && peerByKey[peer.dnsShort] == nil {
                peerByKey[peer.dnsShort] = peer
            }
            if !peer.dnsFull.isEmpty && peerByKey[peer.dnsFull] == nil {
                peerByKey[peer.dnsFull] = peer
            }
            if !peer.hostName.isEmpty && peerByKey[peer.hostName] == nil {
                peerByKey[peer.hostName] = peer
            }
        }

        var sessions: [UUID: TailscaleActiveSession] = [:]
        var updatedRoutes: [UUID: TailscaleRouteKind] = [:]

        for host in hosts {
            let sshAddr = VPSHost.normalizeHostname(host.address).lowercased()
            let rdpAddr = host.effectiveRDPAddress.lowercased()

            let matchedPeer = peerByKey[sshAddr] ?? peerByKey[rdpAddr]
            guard let peer = matchedPeer else {
                continue
            }

            // Collect all established remote ports across this peer's Tailscale IPs (and configured addresses)
            var candidateIPs = Set(peer.tailscaleIPs)
            if !sshAddr.isEmpty { candidateIPs.insert(sshAddr) }
            if !rdpAddr.isEmpty { candidateIPs.insert(rdpAddr) }

            var activePorts = Set<Int>()
            for ip in candidateIPs {
                if let ports = remotePortsByIP[ip] {
                    activePorts.formUnion(ports)
                }
            }

            let sshPort = host.port > 0 ? host.port : 22
            let sshActive = activePorts.contains(sshPort)
            let rdpPort = host.rdpPort > 0 ? host.rdpPort : 3389
            let rdpActive = activePorts.contains(3389) || activePorts.contains(rdpPort)

            guard sshActive || rdpActive else {
                continue
            }

            let route: TailscaleRouteKind
            if !peer.curAddr.isEmpty {
                route = .direct(endpoint: peer.curAddr)
                updatedRoutes[host.id] = route
            } else if !peer.peerRelay.isEmpty {
                route = .relay(code: "Peer")
                updatedRoutes[host.id] = route
            } else if peer.active {
                route = .relay(code: peer.relay)
                updatedRoutes[host.id] = route
            } else if let cached = previousRoutes[host.id] {
                route = cached
                updatedRoutes[host.id] = cached
            } else {
                route = .relay(code: peer.relay)
            }

            sessions[host.id] = TailscaleActiveSession(
                sshActive: sshActive,
                rdpActive: rdpActive,
                route: route
            )
        }

        return (sessions, updatedRoutes)
    }

    static func parseEstablishedRemotePortsFromLsof(_ lsofOutput: String) -> [String: Set<Int>] {
        var result: [String: Set<Int>] = [:]
        for rawLine in lsofOutput.components(separatedBy: .newlines) {
            guard rawLine.hasPrefix("n"),
                  let arrowRange = rawLine.range(of: "->") else { continue }

            let remote = rawLine[arrowRange.upperBound...]
            guard let lastColon = remote.lastIndex(of: ":") else { continue }
            let portStr = remote[remote.index(after: lastColon)...]
            guard let port = Int(portStr), port > 0 && port <= 65535 else { continue }

            var ip = String(remote[..<lastColon]).trimmingCharacters(in: .whitespacesAndNewlines)
            if ip.hasPrefix("[") && ip.hasSuffix("]") && ip.count >= 2 {
                ip = String(ip.dropFirst().dropLast())
            }
            if let pctIdx = ip.firstIndex(of: "%") {
                ip = String(ip[..<pctIdx])
            }
            ip = ip.lowercased()
            guard !ip.isEmpty else { continue }
            result[ip, default: []].insert(port)
        }
        return result
    }

    private static func parseTailscalePeers(jsonString: String) -> [PeerSnapshot] {
        guard let data = jsonString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let peersDict = root["Peer"] as? [String: [String: Any]] else {
            return []
        }

        var peers: [PeerSnapshot] = []
        peers.reserveCapacity(peersDict.count)

        for (_, info) in peersDict {
            let rawHostName = (info["HostName"] as? String) ?? ""
            let rawDNS = (info["DNSName"] as? String) ?? ""
            let dnsFull = rawDNS.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let dnsShort = dnsFull.split(separator: ".").first.map(String.init) ?? ""
            let rawIPs = (info["TailscaleIPs"] as? [String]) ?? []
            let ips = rawIPs.map { $0.lowercased() }
            let active = (info["Active"] as? Bool) ?? false
            let curAddr = ((info["CurAddr"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let relay = ((info["Relay"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let peerRelay = ((info["PeerRelay"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            peers.append(
                PeerSnapshot(
                    tailscaleIPs: ips,
                    hostName: rawHostName.lowercased(),
                    dnsFull: dnsFull,
                    dnsShort: dnsShort,
                    active: active,
                    curAddr: curAddr,
                    relay: relay,
                    peerRelay: peerRelay
                )
            )
        }
        return peers
    }

    private static func resolveTailscaleCLI(preferred: String?) -> String? {
        let fm = FileManager.default
        if let preferred, !preferred.isEmpty, fm.isExecutableFile(atPath: preferred) {
            return preferred
        }
        let candidates = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale"
        ]
        return candidates.first(where: { fm.isExecutableFile(atPath: $0) })
    }

    static func cleanCLIEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "XPC_SERVICE_NAME")
        env.removeValue(forKey: "XPC_FLAGS")
        env.removeValue(forKey: "__CFBundleIdentifier")
        env["TAILSCALE_BE_CLI"] = "1"
        env["TERM"] = "xterm-256color"
        env["SHLVL"] = "1"
        env["HOME"] = NSHomeDirectory()
        env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return env
    }

    private static func runCommandOutput(_ executable: String, args: [String], allowNonZeroExit: Bool = false) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = cleanCLIEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        final class PipeBox: @unchecked Sendable {
            var data = Data()
        }
        let outBox = PipeBox()
        let readGroup = DispatchGroup()

        do {
            try proc.run()

            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }

            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                _ = errPipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }

            proc.waitUntilExit()
            readGroup.wait()

            guard allowNonZeroExit || proc.terminationStatus == 0 else { return "" }
            return String(decoding: outBox.data, as: UTF8.self)
        } catch {
            return ""
        }
    }
}
