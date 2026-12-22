import Foundation
import Darwin
import Combine
import AppKit
import SwiftUI
import Network
import SystemConfiguration
import UserNotifications

class ShareManager: ObservableObject {
    static let shared = ShareManager()

    @Published var shares: [SMBShare] = []

    private let stateQueue = DispatchQueue(label: "com.smbmounter.state")
    private var manuallyDisconnected: Set<UUID> = []
    private var pendingMounts: Set<UUID> = []
    private var mountAttempts: [UUID: UUID] = [:]
    private var extraRetryCount: [UUID: Int] = [:]
    private var failCount: [UUID: Int] = [:]
    private let maxExtraRetriesAfterDisconnect = 3

    private let mountQueue = DispatchQueue(label: "com.smbmounter.mount.serial", qos: .utility)
    private let unmountQueue = DispatchQueue(label: "com.smbmounter.unmount", qos: .utility)
    private let monitorQueue = DispatchQueue(label: "com.smbmounter.monitor", qos: .background)
    private let volumeStatusQueue = DispatchQueue(label: "com.smbmounter.volume-status", qos: .utility)
    private var volumeStatusRefreshRunning = false
    private var reconnectAfterVolumeRefresh = false

    private var recoveryTimer: Timer?
    private var networkMonitor: NWPathMonitor?
    private var unavailablePathSince: DispatchTime?
    private static let disconnectGracePeriod: TimeInterval = 2
    private static let serverProbeRetryDelay: TimeInterval = 1
    private var ethernetLinkTimer: DispatchSourceTimer?
    private struct ServerProbeKey: Hashable {
        let hosts: [String]
        let port: UInt16
    }
    private var serverMonitor: Timer?
    private var serverMonitorTick = 0
    private var serverRetryAfter: [ServerProbeKey: DispatchTime] = [:]
    private var serverProbes: Set<ServerProbeKey> = []
    private let serverProbeQueue = DispatchQueue(label: "com.smbmounter.server-probe", qos: .utility, attributes: .concurrent)
    private var networkLossRevision = UUID()
    private var networkLossUnmounts: Set<UUID> = []
    private nonisolated struct MountLocation: Equatable, Sendable {
        let path: String
        let fileSystemID: Data
    }
    private var mountLocations: [UUID: (connectionURL: String, location: MountLocation)] = [:]
    private var serverLossUnmounts: [UUID: UUID] = [:]
    private var recoveredUnmounts: Set<UUID> = []
    private let networkLossUnmountQueue = DispatchQueue(label: "com.smbmounter.network-loss-unmount", qos: .userInitiated, attributes: .concurrent)
    private var isNetworkAvailable = false

    private let unmountStatusRefreshDelay: TimeInterval = 1.0
    private let unmountReconnectDelay: TimeInterval = 1.0
    private let initialReconnectAttemptDelay: TimeInterval = 1.0
    private let reconnectTickInterval: TimeInterval = 1.5
    private let shortRetryInterval: TimeInterval = 0.35

    private let requiredStableSuccesses = 2
    private let bonjourCheckCycles = 4
    private let connectionReachabilityTimeout: TimeInterval = 2.0
    private let bonjourQueryTimeout: TimeInterval = 2.0

    private let finderAppleScriptTimeoutSeconds = 2.0
    private let interactiveFinderAppleScriptTimeoutSeconds = 120.0
    private let finderExecutionTimeout: TimeInterval = 10.0
    private let interactiveFinderExecutionTimeout: TimeInterval = 125.0
    private let postMountVerifyTimeout: TimeInterval = 5.0

    private let postBootAutoConnectDelay: TimeInterval = 15.0
    private let normalLaunchAutoConnectDelay: TimeInterval = 1.0
    private var startupReadyAt: Date?
    private var startupReconnectScheduled = false

    private var hostProbeWindow: TimeInterval {
        let reachabilityBudget = Double(requiredStableSuccesses) * ((connectionReachabilityTimeout * 2.0) + shortRetryInterval)
        let bonjourBudget = Double(bonjourCheckCycles) * (bonjourQueryTimeout + shortRetryInterval)
        return max(8.0, reachabilityBudget + bonjourBudget)
    }

    private var mountCycleTimeout: TimeInterval {
        hostProbeWindow + 10.0
    }

    private init() {
        loadShares()
    }

    // MARK: - State

    private func markManuallyDisconnected(_ id: UUID) {
        stateQueue.sync {
            _ = manuallyDisconnected.insert(id)
        }
    }

    private func clearManuallyDisconnected(_ id: UUID) {
        stateQueue.sync {
            _ = manuallyDisconnected.remove(id)
        }
    }

    private func isManuallyDisconnected(_ id: UUID) -> Bool {
        stateQueue.sync { manuallyDisconnected.contains(id) }
    }

    private func beginPendingMount(_ id: UUID) -> Bool {
        stateQueue.sync {
            if pendingMounts.contains(id) {
                return false
            }
            _ = pendingMounts.insert(id)
            return true
        }
    }

    private func endPendingMount(_ id: UUID) {
        stateQueue.sync {
            _ = pendingMounts.remove(id)
        }
    }

    private func invalidateMountAttempt(_ id: UUID) {
        stateQueue.sync {
            mountAttempts[id] = UUID()
            pendingMounts.remove(id)
        }
    }

    private func isCurrentMountAttempt(_ id: UUID, token: UUID) -> Bool {
        stateQueue.sync { mountAttempts[id] == token }
    }

    private func isPendingMount(_ id: UUID) -> Bool {
        stateQueue.sync { pendingMounts.contains(id) }
    }

    private func consumeExtraRetry(_ id: UUID) -> Bool {
        stateQueue.sync {
            let current = extraRetryCount[id] ?? 0
            if current >= maxExtraRetriesAfterDisconnect {
                return false
            }
            extraRetryCount[id] = current + 1
            return true
        }
    }

    private func clearExtraRetry(_ id: UUID) {
        stateQueue.sync {
            extraRetryCount[id] = nil
        }
    }

    private func scheduleOneExtraRetryIfNeeded(for shareID: UUID, delay: TimeInterval = 0.8) {
        guard consumeExtraRetry(shareID) else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard self.isNetworkAvailable else { return }
            guard !self.isManuallyDisconnected(shareID) else { return }
            guard let share = self.shares.first(where: { $0.id == shareID }) else { return }
            guard share.status == .disconnected else { return }
            self.updateMountStatuses(reconnect: true)
        }
    }

    // MARK: - Persistence

    private var savePath: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appDir = dir.appendingPathComponent("SMBMounter")
        try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        return appDir.appendingPathComponent("shares.json")
    }

    func saveShares() {
        if let data = try? JSONEncoder().encode(shares) {
            try? data.write(to: savePath)
        }
    }

    func loadShares() {
        guard let data = try? Data(contentsOf: savePath),
              let decoded = try? JSONDecoder().decode([SMBShare].self, from: data) else { return }
        shares = decoded
    }

    // MARK: - Monitoring

    func startMonitoring() {
        let uptime = ProcessInfo.processInfo.systemUptime
        let remainingBootDelay = max(0, postBootAutoConnectDelay - uptime)
        let startupDelay = max(normalLaunchAutoConnectDelay, remainingBootDelay)

        startupReadyAt = Date().addingTimeInterval(startupDelay)
        startupReconnectScheduled = false

        let nm = NWPathMonitor()
        nm.pathUpdateHandler = { [weak self, weak nm] path in
            guard let self, let nm else { return }
            let available = path.status == .satisfied
            DispatchQueue.main.async { [self, nm] in
                guard self.networkMonitor === nm else { return }
                if available {
                    self.unavailablePathSince = nil
                    guard !self.isNetworkAvailable else { return }
                    self.isNetworkAvailable = true
                    self.networkLossRevision = UUID()
                    self.startReconnectTimer()
                } else {
                    guard self.isNetworkAvailable, self.unavailablePathSince == nil else { return }
                    let started = DispatchTime.now()
                    self.unavailablePathSince = started
                    DispatchQueue.main.asyncAfter(deadline: started + Self.disconnectGracePeriod) { [weak self, weak nm] in
                        guard let self, let nm, self.networkMonitor === nm,
                              self.unavailablePathSince == started else { return }
                        self.unavailablePathSince = nil
                        guard self.isNetworkAvailable, nm.currentPath.status != .satisfied else { return }
                        self.isNetworkAvailable = false
                        self.handleNetworkLoss()
                    }
                }
            }
        }
        networkMonitor = nm
        nm.start(queue: monitorQueue)
        startEthernetLinkMonitoring()
        serverMonitor?.invalidate()
        serverMonitorTick = 0
        serverMonitor = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.serverMonitorTick = (self.serverMonitorTick + 1) % 4
            self.checkMountedServers(includeStable: self.serverMonitorTick == 0)
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(volumeDidUnmount(_:)),
            name: NSWorkspace.didUnmountNotification,
            object: nil
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + startupDelay) {
            guard self.isNetworkAvailable else { return }
            self.startReconnectTimer()
        }
    }

    func stopMonitoring() {
        stopReconnectTimer()
        networkMonitor?.cancel()
        networkMonitor = nil
        unavailablePathSince = nil
        ethernetLinkTimer?.cancel()
        ethernetLinkTimer = nil
        serverMonitor?.invalidate()
        serverMonitor = nil
        networkLossRevision = UUID()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private func startEthernetLinkMonitoring() {
        ethernetLinkTimer?.cancel()
        let queue = DispatchQueue(label: "com.smbmounter.ethernet-link", qos: .utility)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        var previousLinks: Set<String>?
        var missingSince: [String: DispatchTime] = [:]
        var cachedInterfaces: [String: UInt32]?
        var ethernetNames: [String] = []
        var nextInterfaceRefresh = DispatchTime.now()
        timer.schedule(deadline: .now(), repeating: .seconds(2), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now()
            if now >= nextInterfaceRefresh {
                nextInterfaceRefresh = now + .seconds(10)
                if let interfaces = Self.networkInterfaces(), cachedInterfaces != interfaces,
                   let names = Self.physicalEthernetNames() {
                    ethernetNames = names
                    cachedInterfaces = interfaces
                }
            }
            guard cachedInterfaces != nil,
                  let links = Self.activeEthernetLinks(names: ethernetNames) else { return }
            missingSince = missingSince.filter { !links.contains($0.key) }
            for link in previousLinks?.subtracting(links) ?? [] {
                missingSince[link] = now
            }
            previousLinks = links
            let confirmedLosses = missingSince.filter { now >= $0.value + Self.disconnectGracePeriod }
            guard !confirmedLosses.isEmpty else { return }
            for link in confirmedLosses.keys {
                missingSince.removeValue(forKey: link)
            }
            DispatchQueue.main.async {
                guard self.ethernetLinkTimer != nil, self.isNetworkAvailable else { return }
                self.handleNetworkLoss()
                self.startReconnectTimer()
            }
        }
        ethernetLinkTimer = timer
        timer.resume()
    }

    private nonisolated static func networkInterfaces() -> [String: UInt32]? {
        guard let interfaces = if_nameindex() else { return nil }
        defer { if_freenameindex(interfaces) }
        var result: [String: UInt32] = [:]
        var interface = interfaces
        while let name = interface.pointee.if_name {
            result[String(cString: name)] = interface.pointee.if_index
            interface = interface.advanced(by: 1)
        }
        return result
    }

    private nonisolated static func physicalEthernetNames() -> [String]? {
        guard let adapters = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return nil }
        return adapters.compactMap { adapter -> String? in
            guard SCNetworkInterfaceGetInterfaceType(adapter) == kSCNetworkInterfaceTypeEthernet else { return nil }
            return SCNetworkInterfaceGetBSDName(adapter) as String?
        }
    }

    private nonisolated static func activeEthernetLinks(names: [String]) -> Set<String>? {
        guard !names.isEmpty else { return [] }
        let socketDescriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard socketDescriptor >= 0 else { return nil }
        defer { close(socketDescriptor) }

        let request = UInt(0xc0000000) | (UInt(MemoryLayout<ifmediareq>.size) << 16) | 0x6938
        var links: Set<String> = []
        for name in names {
            var media = ifmediareq()
            withUnsafeMutableBytes(of: &media.ifm_name) {
                $0.copyBytes(from: name.utf8.prefix($0.count - 1))
            }
            guard ioctl(socketDescriptor, request, &media) == 0,
                  media.ifm_current & IFM_NMASK == IFM_ETHER,
                  media.ifm_status & IFM_AVALID != 0,
                  media.ifm_status & IFM_ACTIVE != 0 else { continue }
            links.insert(name)
        }
        return links
    }

    @objc private func volumeDidUnmount(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + unmountStatusRefreshDelay) {
            self.updateMountStatuses()
            let hasDisconnected = self.shares.contains {
                $0.autoMount && !self.isManuallyDisconnected($0.id)
            }
            if hasDisconnected {
                DispatchQueue.main.asyncAfter(deadline: .now() + self.unmountReconnectDelay) {
                    self.startReconnectTimer()
                }
            }
        }
    }

    // MARK: - Reconnect Timer

    private func startReconnectTimer() {
        guard recoveryTimer == nil else { return }
        guard isNetworkAvailable else { return }

        if let readyAt = startupReadyAt, Date() < readyAt {
            guard !startupReconnectScheduled else { return }
            startupReconnectScheduled = true
            let delay = max(0, readyAt.timeIntervalSinceNow)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                self.startupReconnectScheduled = false
                self.startReconnectTimer()
            }
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + initialReconnectAttemptDelay) {
            guard self.isNetworkAvailable else { return }
            self.mountAllAutoShares()
        }

        recoveryTimer = Timer.scheduledTimer(withTimeInterval: reconnectTickInterval, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard self.isNetworkAvailable else { return }
            self.mountAllAutoShares()

        }
    }

    private func stopReconnectTimer() {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
    }

    private func setAllDisconnectedSilently() {
        serverRetryAfter.removeAll()
        for i in shares.indices {
            if shares[i].status != .disconnected {
                shares[i].status = .disconnected
                shares[i].lastError = nil
            }
        }
        stateQueue.sync {
            manuallyDisconnected.removeAll()
            pendingMounts.removeAll()
            mountAttempts.removeAll()
            extraRetryCount.removeAll()
        }
        failCount = [:]
        updateAppIcon()
    }

    func mountAllAutoShares() {
        updateMountStatuses(reconnect: true)
    }

    // MARK: - Host Resolution

    private enum ConfiguredHostType {
        case local(base: String)
        case plain(host: String)
        case ip(host: String)
    }

    private func baseHostName(from host: String) -> String {
        if host.contains("._smb._tcp") {
            return host.components(separatedBy: "._smb._tcp").first ?? host
        }
        if host.hasSuffix(".local") {
            return String(host.dropLast(6))
        }
        return host
    }

    private func isIPAddress(_ host: String) -> Bool {
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        return host.withCString { inet_pton(AF_INET, $0, &ipv4) } == 1 ||
               host.withCString { inet_pton(AF_INET6, $0, &ipv6) } == 1
    }

    private func configuredHostType(for host: String) -> ConfiguredHostType {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)

        if normalized.contains("._smb._tcp.local") || normalized.hasSuffix(".local") {
            return .local(base: baseHostName(from: normalized))
        }
        if isIPAddress(normalized) {
            return .ip(host: normalized)
        }
        return .plain(host: normalized)
    }

    private func hostCandidates(for host: String) -> [String] {
        switch configuredHostType(for: host) {
        case .local(let base):
            return ["\(base).local", base]
        case .plain(let plain):
            return [plain]
        case .ip(let ip):
            return [ip]
        }
    }

    private func shouldKeepRetrying(_ share: SMBShare) -> Bool {
        if let token = Thread.current.threadDictionary["SMBMounterMountAttempt"] as? UUID,
           !isCurrentMountAttempt(share.id, token: token) { return false }
        guard isNetworkAvailable else { return false }
        guard !isManuallyDisconnected(share.id) else { return false }
        return shares.contains { $0.id == share.id }
    }

    @discardableResult
    private func waitRetry(for share: SMBShare, interval: TimeInterval = 0.35, until: Date? = nil) -> Bool {
        let slice: TimeInterval = 0.05
        var elapsed: TimeInterval = 0

        while elapsed < interval {
            if let until, Date() >= until { return false }
            if !shouldKeepRetrying(share) { return false }
            let remaining = interval - elapsed
            let sleepTime = min(slice, remaining)
            Thread.sleep(forTimeInterval: sleepTime)
            elapsed += sleepTime
        }

        if let until, Date() >= until { return false }
        return shouldKeepRetrying(share)
    }

    private func webDAVHostAndPort(for share: SMBShare) -> (host: String, port: UInt16) {
        webDAVHostAndPort(from: share.host, scheme: share.webDAVScheme, configuredPort: share.port)
    }

    private func webDAVHostAndPort(from host: String, scheme: WebDAVScheme, configuredPort: Int = 0) -> (host: String, port: UInt16) {
        var normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.contains("://") {
            return (normalized, UInt16(configuredPort > 0 ? configuredPort : scheme.defaultPort))
        }

        guard let components = URLComponents(string: normalized),
              let parsedHost = components.host else {
            normalized = normalized
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
            return (normalized, UInt16(configuredPort > 0 ? configuredPort : scheme.defaultPort))
        }

        return (parsedHost, UInt16(configuredPort > 0 ? configuredPort : (components.port ?? scheme.defaultPort)))
    }

    private func isTCPReachable(host: String, port: UInt16, timeout: TimeInterval? = nil) -> Bool {
        let effectiveTimeout = timeout ?? connectionReachabilityTimeout
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }

        let semaphore = DispatchSemaphore(value: 0)
        var reachable = false

        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                reachable = true
                semaphore.signal()
            case .failed, .cancelled:
                semaphore.signal()
            default:
                break
            }
        }

        connection.start(queue: monitorQueue)
        _ = semaphore.wait(timeout: .now() + effectiveTimeout)
        connection.cancel()
        return reachable
    }

    private func isSMBReachable(host: String, timeout: TimeInterval? = nil) -> Bool {
        isTCPReachable(host: host, port: 445, timeout: timeout)
    }

    private func isWebDAVReachable(share: SMBShare, timeout: TimeInterval? = nil) -> Bool {
        let endpoint = webDAVHostAndPort(for: share)
        return isTCPReachable(host: endpoint.host, port: endpoint.port, timeout: timeout)
    }

    private func isBonjourAvailable(for serverName: String) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        var found = false

        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_smb._tcp", domain: "local"), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint,
                   name.lowercased() == serverName.lowercased() {
                    found = true
                    semaphore.signal()
                    break
                }
            }
        }
        browser.stateUpdateHandler = { state in
            if case .failed = state {
                semaphore.signal()
            }
        }

        browser.start(queue: monitorQueue)
        _ = semaphore.wait(timeout: .now() + bonjourQueryTimeout)
        browser.cancel()
        return found
    }

    private func isReachable(host: String, for share: SMBShare) -> Bool {
        switch share.connectionProtocol {
        case .smb:
            return isSMBReachable(host: host)
        case .webdav:
            return isWebDAVReachable(share: share)
        }
    }

    private func stableReachability(for hosts: [String], share: SMBShare, until: Date) -> [String: Int] {
        var scores: [String: Int] = [:]
        while shouldKeepRetrying(share) && Date() < until {
            for host in hosts {
                if isReachable(host: host, for: share) {
                    scores[host.lowercased(), default: 0] += 1
                }
            }
            if scores.isEmpty { break }
            if scores.values.contains(where: { $0 >= requiredStableSuccesses }) {
                break
            }
            if !waitRetry(for: share, interval: shortRetryInterval, until: until) {
                break
            }
        }
        return scores
    }

    private func isBonjourStable(base: String, share: SMBShare, until: Date) -> Bool {
        var successes = 0
        for i in 0..<bonjourCheckCycles {
            guard shouldKeepRetrying(share), Date() < until else { return false }
            if isBonjourAvailable(for: base) {
                successes += 1
                if successes >= requiredStableSuccesses {
                    return true
                }
            } else {
                successes = 0
            }

            if i < (bonjourCheckCycles - 1), !waitRetry(for: share, interval: shortRetryInterval, until: until) {
                return false
            }
        }
        return false
    }

    private func chooseMountHost(for share: SMBShare, until: Date) -> String? {
        if share.connectionProtocol == .webdav {
            let host = share.host.trimmingCharacters(in: .whitespacesAndNewlines)
            let scores = stableReachability(for: [host], share: share, until: until)
            return (scores[host.lowercased()] ?? 0) >= requiredStableSuccesses ? host : nil
        }

        let hostType = configuredHostType(for: share.host)

        switch hostType {
        case .plain(let host):
            let scores = stableReachability(for: [host], share: share, until: until)
            return (scores[host.lowercased()] ?? 0) >= requiredStableSuccesses ? host : nil

        case .ip(let host):
            let scores = stableReachability(for: [host], share: share, until: until)
            return (scores[host.lowercased()] ?? 0) >= requiredStableSuccesses ? host : nil

        case .local(let base):
            let localHost = "\(base).local"
            let plainHost = base
            let reachabilityScores = stableReachability(for: [localHost, plainHost], share: share, until: until)

            let localReachable = (reachabilityScores[localHost.lowercased()] ?? 0) >= requiredStableSuccesses
            let plainReachable = (reachabilityScores[plainHost.lowercased()] ?? 0) >= requiredStableSuccesses

            guard localReachable || plainReachable else { return nil }

            if isBonjourStable(base: base, share: share, until: until) {
                return "\(base)._smb._tcp.local"
            }
            if localReachable { return localHost }
            if plainReachable { return plainHost }
            return nil
        }
    }

    private func finalPreflight(share: SMBShare, selectedHost: String, until: Date) -> Bool {
        if selectedHost.contains("._smb._tcp.local") {
            let base = baseHostName(from: share.host)
            let localHost = "\(base).local"
            let plainHost = base

            guard isBonjourAvailable(for: base) else { return false }
            return isSMBReachable(host: localHost) || isSMBReachable(host: plainHost)
        }

        var successCount = 0
        while shouldKeepRetrying(share) && Date() < until {
            if isReachable(host: selectedHost, for: share) {
                successCount += 1
                if successCount >= requiredStableSuccesses {
                    return true
                }
            }
            if !waitRetry(for: share, interval: shortRetryInterval, until: until) {
                return false
            }
        }
        return false
    }

    private func waitForConnectionAvailability(for share: SMBShare) -> String? {
        guard shouldKeepRetrying(share) else { return nil }

        let cycleDeadline = Date().addingTimeInterval(mountCycleTimeout)
        let resolutionDeadline = min(cycleDeadline, Date().addingTimeInterval(hostProbeWindow))
        guard let selectedHost = chooseMountHost(for: share, until: resolutionDeadline),
              finalPreflight(share: share, selectedHost: selectedHost, until: cycleDeadline) else { return nil }
        return selectedHost
    }

    // MARK: - Mount Status

    func isMounted(_ share: SMBShare) -> Bool {
        mountedVolumeURL(for: share) != nil
    }

    func mountedVolumeURL(for share: SMBShare) -> URL? {
        mountedVolume(for: share)?.volume
    }

    private func cachedMountLocation(for share: SMBShare) -> MountLocation? {
        guard let cached = mountLocations[share.id], cached.connectionURL == share.connectionURL else { return nil }
        return cached.location
    }

    private func resolveMountedVolume(for share: SMBShare, cached: MountLocation?) -> URL? {
        if let cached, mountLocation(at: cached.path) == cached {
            return URL(fileURLWithPath: cached.path, isDirectory: true)
        }
        return mountedVolumeURL(for: share)
    }

    func openInFinder(_ share: SMBShare) {
        let cached = cachedMountLocation(for: share)
        volumeStatusQueue.async {
            guard let volume = self.resolveMountedVolume(for: share, cached: cached) else { return }
            DispatchQueue.main.async {
                guard self.shares.contains(where: { $0.id == share.id && $0.connectionURL == share.connectionURL }) else { return }
                NSWorkspace.shared.open(volume)
            }
        }
    }

    private func mountLocation(at path: String) -> MountLocation? {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return nil }
        let emptyEntry: statfs = .init()
        var entries = Array(repeating: emptyEntry, count: Int(count) + 16)
        let capacity = Int32(entries.count * MemoryLayout.stride(ofValue: emptyEntry))
        let readCount = entries.withUnsafeMutableBufferPointer {
            getfsstat($0.baseAddress, capacity, MNT_NOWAIT)
        }
        guard readCount > 0, Int(readCount) < entries.count else { return nil }
        for var entry in entries.prefix(Int(readCount)) {
            let matches = withUnsafeBytes(of: &entry.f_mntonname) {
                $0.prefix { $0 != 0 }.elementsEqual(path.utf8)
            }
            if matches {
                return MountLocation(path: path, fileSystemID: withUnsafeBytes(of: &entry.f_fsid) { Data($0) })
            }
        }
        return nil
    }

    func mountedAddress(for share: SMBShare) async -> String? {
        await withCheckedContinuation { continuation in
            volumeStatusQueue.async {
                var address = self.mountedVolume(for: share).flatMap {
                    URLComponents(url: $0.address, resolvingAgainstBaseURL: false)
                }
                address?.password = nil
                address?.user = nil
                continuation.resume(returning: address?.string)
            }
        }
    }

    private func mountedVolume(for share: SMBShare) -> (volume: URL, address: URL)? {
        let baseHost: String
        if share.connectionProtocol == .webdav {
            baseHost = webDAVHostAndPort(for: share).host.lowercased()
        } else if share.host.hasSuffix(".local") && !share.host.contains("._smb._tcp") {
            baseHost = String(share.host.dropLast(6)).lowercased()
        } else if share.host.contains("._smb._tcp") {
            baseHost = (share.host.components(separatedBy: "._smb._tcp").first ?? share.host).lowercased()
        } else {
            baseHost = share.host.lowercased()
        }
        let shareName = share.shareName.lowercased()

        let vols = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeURLForRemountingKey],
            options: []
        ) ?? []

        for vol in vols {
            if let r = try? vol.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting {
                if remountURL(r, matches: share.connectionProtocol, host: baseHost, shareName: shareName) {
                    return (vol, r)
                }
            }
        }
        return nil
    }

    private func remountURL(_ url: URL, matches shareProtocol: ShareProtocol, host: String, shareName: String) -> Bool {
        guard remountScheme(url.scheme, matches: shareProtocol),
              normalizedRemountHost(url.host) == normalizedRemountHost(host) else {
            return false
        }

        switch shareProtocol {
        case .smb:
            return firstPathComponent(from: url) == shareName
        case .webdav:
            return normalizedPath(url.path) == normalizedPath(shareName)
        }
    }

    private func remountScheme(_ scheme: String?, matches shareProtocol: ShareProtocol) -> Bool {
        let normalized = scheme?.lowercased() ?? ""
        switch shareProtocol {
        case .smb:
            return normalized == "smb"
        case .webdav:
            return normalized == "http" || normalized == "https" || normalized == "webdav"
        }
    }

    private func normalizedRemountHost(_ host: String?) -> String {
        var normalized = (host ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if normalized.contains("._smb._tcp") {
            normalized = normalized.components(separatedBy: "._smb._tcp").first ?? normalized
        }
        if normalized.hasSuffix(".local") {
            normalized = String(normalized.dropLast(6))
        }
        return normalized
    }

    private func firstPathComponent(from url: URL) -> String {
        let components = url.pathComponents
            .filter { $0 != "/" }
            .map { ($0.removingPercentEncoding ?? $0).lowercased() }
        return components.first ?? ""
    }

    private func normalizedPath(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        return decoded
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }

    func updateMountStatuses(reconnect: Bool = false) {
        guard isNetworkAvailable else { return }
        reconnectAfterVolumeRefresh = reconnectAfterVolumeRefresh || reconnect
        guard !volumeStatusRefreshRunning else { return }
        volumeStatusRefreshRunning = true
        let revision = networkLossRevision
        let snapshot = shares.filter { !networkLossUnmounts.contains($0.id) && !isPendingMount($0.id) }
        volumeStatusQueue.async {
            let results = snapshot.map { share in
                let volume = self.mountedVolumeURL(for: share)
                return (share, volume != nil, volume.flatMap { self.mountLocation(at: $0.path) })
            }
            DispatchQueue.main.async {
                self.volumeStatusRefreshRunning = false
                let reconnect = self.reconnectAfterVolumeRefresh
                self.reconnectAfterVolumeRefresh = false
                guard self.isNetworkAvailable else { return }
                guard self.networkLossRevision == revision else {
                    self.updateMountStatuses(reconnect: reconnect)
                    return
                }
                var needsReconnect = false
                for (share, mounted, location) in results {
                    guard let i = self.shares.firstIndex(where: {
                        $0.id == share.id && $0.connectionURL == share.connectionURL && $0.status == share.status
                    }), !self.networkLossUnmounts.contains(share.id), !self.isPendingMount(share.id) else { continue }
                    self.mountLocations[share.id] = location.map { (share.connectionURL, $0) }
                    if mounted && self.shares[i].status != .mounted {
                        self.shares[i].status = .mounted
                        self.shares[i].lastConnected = Date()
                        self.shares[i].lastError = nil
                    } else if !mounted && self.shares[i].status == .mounted {
                        self.shares[i].status = .disconnected
                        self.shares[i].lastError = nil
                    }
                    if reconnect && !mounted && self.shares[i].autoMount && !self.isManuallyDisconnected(share.id) {
                        guard !self.isWaitingToRetry(self.serverProbeKey(for: self.shares[i])) else { continue }
                        needsReconnect = true
                        self.mount(self.shares[i], automatic: true)
                    }
                }
                if reconnect && !needsReconnect && self.networkLossUnmounts.isEmpty &&
                    !self.shares.contains(where: { self.isPendingMount($0.id) }) {
                    self.stopReconnectTimer()
                }
                self.updateAppIcon()
            }
        }
    }

    private func updateAppIcon() {
        let hasError = shares.contains { $0.status == .error || ($0.status == .disconnected && $0.autoMount) }
        DispatchQueue.main.async {
            if let delegate = NSApp.delegate as? AppDelegate {
                delegate.updateStatusIcon(hasError: hasError)
            }
        }
    }

    // MARK: - Finder Mount

    private func runFinderMount(urlString: String, allowsUserInteraction: Bool, isMounted: () -> Bool) {
        let appleScriptTimeout = allowsUserInteraction ? interactiveFinderAppleScriptTimeoutSeconds : finderAppleScriptTimeoutSeconds
        let executionTimeout = allowsUserInteraction ? interactiveFinderExecutionTimeout : finderExecutionTimeout
        let script = """
        try
            tell application "Finder"
                with timeout of \(appleScriptTimeout) seconds
                    mount volume "\(urlString.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n"))"
                end timeout
            end tell
        on error
        end try
        """

        let task = Process()
        task.launchPath = "/usr/bin/osascript"
        task.arguments = ["-"]
        let input = Pipe()
        task.standardInput = input
        task.standardError = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice

        do {
            try task.run()
            try input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
            try input.fileHandleForWriting.close()

            let deadline = Date().addingTimeInterval(executionTimeout)
            while task.isRunning && Date() < deadline {
                if isMounted() {
                    task.terminate()
                    break
                }
                Thread.sleep(forTimeInterval: 0.1)
            }

            if task.isRunning {
                task.terminate()
            }

            task.waitUntilExit()
        } catch {
            try? input.fileHandleForWriting.close()
            if task.isRunning {
                task.terminate()
                task.waitUntilExit()
            }
            return
        }
    }

    private func waitUntilMounted(_ share: SMBShare, timeout: TimeInterval) -> URL? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard shouldKeepRetrying(share) else { return nil }
            if let volume = mountedVolumeURL(for: share) {
                return volume
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return mountedVolumeURL(for: share)
    }

    // MARK: - Mount / Unmount

    private func mountURLScheme(for share: SMBShare, host: String) -> String {
        switch share.connectionProtocol {
        case .smb:
            return "smb"
        case .webdav:
            return share.webDAVScheme.urlScheme
        }
    }

    private func mountURLHost(for share: SMBShare, selectedHost: String) -> String {
        guard share.connectionProtocol == .webdav else {
            return selectedHost
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
        }

        guard let components = URLComponents(string: selectedHost),
              components.scheme != nil,
              let host = components.host else {
            let hostWithoutScheme = selectedHost
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
            if share.port > 0 {
                return "\(hostWithoutScheme):\(share.port)"
            }
            return hostWithoutScheme
        }

        if let port = components.port {
            return "\(host):\(share.port > 0 ? share.port : port)"
        }
        if share.connectionProtocol == .webdav, share.port > 0 {
            return "\(host):\(share.port)"
        }
        return host
    }

    private func percentEncodedCredential(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func pauseMount(_ id: UUID, reason: String) {
        let token = Thread.current.threadDictionary["SMBMounterMountAttempt"] as? UUID
        DispatchQueue.main.async {
            if let token, !self.isCurrentMountAttempt(id, token: token) { return }
            guard let index = self.shares.firstIndex(where: { $0.id == id }) else { return }
            let message = "Auto-Mount paused: " + reason
            guard self.shares[index].status != .disconnected || self.shares[index].lastError != message else { return }
            self.shares[index].status = .disconnected
            self.shares[index].lastError = message
            self.updateAppIcon()
        }
    }

    private func networkPolicyFailure(for share: SMBShare) -> String? {
        guard share.restrictAutoMountNetworks else { return nil }
        let networks = share.allowedIPv4Networks.compactMap(IPv4Network.init)
        guard !networks.isEmpty, networks.count == share.allowedIPv4Networks.count else {
            return "Missing or invalid IPv4 network policy."
        }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else {
            return "Local IPv4 addresses could not be determined."
        }
        defer { freeifaddrs(first) }
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = current {
            defer { current = interface.pointee.ifa_next }
            let flags = Int32(interface.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                  flags & IFF_LOOPBACK == 0,
                  let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer,
                              socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buffer)
            if networks.contains(where: { $0.contains(ip) }) { return nil }
        }
        return "No active local IPv4 address matches an allowed network."
    }

    private func isWaitingToRetry(_ key: ServerProbeKey) -> Bool {
        guard let deadline = serverRetryAfter[key] else { return false }
        return DispatchTime.now() < deadline
    }

    private func delayServerRetry(_ key: ServerProbeKey) {
        let deadline = DispatchTime.now() + .seconds(20)
        serverRetryAfter[key] = deadline
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, self.serverRetryAfter[key] == deadline else { return }
            self.serverRetryAfter[key] = nil
            guard self.shares.contains(where: {
                $0.autoMount && !self.isManuallyDisconnected($0.id) && self.serverProbeKey(for: $0) == key
            }) else { return }
            self.startReconnectTimer()
            self.mountAllAutoShares()
        }
    }

    func mount(_ share: SMBShare, automatic: Bool = false) {
        clearManuallyDisconnected(share.id)

        guard let idx = shares.firstIndex(where: { $0.id == share.id }) else { return }
        guard shares[idx].status != .mounted else { return }
        guard !isPendingMount(share.id) else { return }
        if automatic && isWaitingToRetry(serverProbeKey(for: shares[idx])) { return }
        if automatic, let reason = networkPolicyFailure(for: shares[idx]) {
            pauseMount(share.id, reason: reason)
            return
        }
        var networkOverride = false
        if !automatic, let reason = networkPolicyFailure(for: shares[idx]) {
            let alert = NSAlert()
            alert.messageText = "Connect outside allowed networks?"
            alert.informativeText = reason + " Connect this share manually anyway?"
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Connect")
            AppUpdateController.shared.present(alert) { response in
                networkOverride = response == .alertSecondButtonReturn
            }
            guard networkOverride else { return }
        }
        guard beginPendingMount(share.id) else { return }
        let token = UUID()
        stateQueue.sync { mountAttempts[share.id] = token }

        shares[idx].status = .connecting
        shares[idx].lastError = nil
        updateAppIcon()

        mountQueue.async {
            Thread.current.threadDictionary["SMBMounterMountAttempt"] = token
            defer {
                Thread.current.threadDictionary.removeObject(forKey: "SMBMounterMountAttempt")
                self.stateQueue.sync {
                    if self.mountAttempts[share.id] == token {
                        self.pendingMounts.remove(share.id)
                    }
                }
            }
            guard self.isCurrentMountAttempt(share.id, token: token) else { return }
            self.performMount(for: share.id, automatic: automatic, networkOverride: networkOverride, token: token)
        }
    }

    private func performMount(for shareID: UUID, automatic: Bool, networkOverride: Bool, token: UUID) {
        guard let share = shares.first(where: { $0.id == shareID }) else { return }
        guard shouldKeepRetrying(share) else { return }
        let serverKey = serverProbeKey(for: share)
        if automatic, DispatchQueue.main.sync(execute: { self.isWaitingToRetry(serverKey) }) {
            DispatchQueue.main.async {
                guard self.isCurrentMountAttempt(shareID, token: token),
                      let index = self.shares.firstIndex(where: { $0.id == shareID }) else { return }
                self.shares[index].status = .disconnected
                self.updateAppIcon()
            }
            return
        }

        if !networkOverride, let reason = networkPolicyFailure(for: share) {
            pauseMount(shareID, reason: reason)
            return
        }

        guard let host = waitForConnectionAvailability(for: share) else {
            DispatchQueue.main.sync {
                guard self.isCurrentMountAttempt(shareID, token: token) else { return }
                guard let idx = self.shares.firstIndex(where: { $0.id == shareID }) else { return }
                if self.isManuallyDisconnected(shareID) {
                    self.shares[idx].status = .disconnected
                    self.shares[idx].lastError = nil
                    self.clearExtraRetry(shareID)
                } else {
                    self.failCount[shareID, default: 0] += 1
                    self.shares[idx].status = .disconnected
                    switch self.shares[idx].connectionProtocol {
                    case .smb:
                        self.shares[idx].lastError = "Server unreachable (SMB port 445)."
                    case .webdav:
                        let port = self.webDAVHostAndPort(for: self.shares[idx]).port
                        self.shares[idx].lastError = "Server unreachable (WebDAV port \(port))."
                    }
                    self.delayServerRetry(serverKey)
                }
                self.updateAppIcon()
            }
            return
        }

        DispatchQueue.main.sync { self.serverRetryAfter[serverKey] = nil }
        let password = KeychainHelper.shared.getPassword(for: shareID) ?? ""
        let authority = "\(mountURLScheme(for: share, host: host))://\(mountURLHost(for: share, selectedHost: host))"
        guard var components = URLComponents(string: authority),
              let parsedHost = components.host, !parsedHost.isEmpty,
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil else {
            setError(for: share, message: "Invalid server address.")
            return
        }
        var pathCharacters = CharacterSet.urlPathAllowed
        pathCharacters.remove(charactersIn: "%?#")
        let decodedPath = share.shareName.removingPercentEncoding ?? share.shareName
        components.percentEncodedPath = "/" + (decodedPath.addingPercentEncoding(withAllowedCharacters: pathCharacters) ?? "")
        if !share.username.isEmpty {
            components.percentEncodedUser = percentEncodedCredential(share.username)
            if !password.isEmpty {
                components.percentEncodedPassword = percentEncodedCredential(password)
            }
        }
        guard let urlString = components.url?.absoluteString else {
            setError(for: share, message: "Invalid share address.")
            return
        }

        guard shouldKeepRetrying(share) else { return }
        let allowsUserInteraction = !automatic || share.username.isEmpty || password.isEmpty
        if !networkOverride, let reason = networkPolicyFailure(for: share) {
            pauseMount(shareID, reason: reason)
            return
        }
        runFinderMount(urlString: urlString, allowsUserInteraction: allowsUserInteraction) {
            !self.isCurrentMountAttempt(shareID, token: token) || self.isMounted(share)
        }

        let volume = waitUntilMounted(share, timeout: postMountVerifyTimeout)
        let location = volume.flatMap { mountLocation(at: $0.path) }

        DispatchQueue.main.async {
            guard self.isCurrentMountAttempt(shareID, token: token) else { return }
            guard let idx = self.shares.firstIndex(where: { $0.id == shareID }) else { return }

            if self.isManuallyDisconnected(shareID) {
                self.shares[idx].status = .disconnected
                self.shares[idx].lastError = nil
                self.clearExtraRetry(shareID)
                self.updateAppIcon()
                return
            }

            if volume != nil {
                self.mountLocations[shareID] = location.map { (share.connectionURL, $0) }
                self.failCount[shareID] = nil
                self.clearExtraRetry(shareID)
                self.shares[idx].status = .mounted
                self.shares[idx].lastConnected = Date()
                self.shares[idx].lastError = nil
                self.sendNotification(title: "Connected", body: "\(self.shares[idx].name) successfully connected.")
            } else {
                self.failCount[shareID, default: 0] += 1
                self.shares[idx].status = .disconnected
                self.shares[idx].lastError = nil
                self.scheduleOneExtraRetryIfNeeded(for: shareID)
            }

            self.updateAppIcon()
        }
    }


    private func checkMountedServers(includeStable: Bool) {
        guard isNetworkAvailable else { return }
        let revision = networkLossRevision
        let pendingRecovery = serverLossUnmounts
        guard includeStable || !pendingRecovery.isEmpty else { return }
        let mounted = shares.filter {
            pendingRecovery[$0.id] != nil ||
                (includeStable && $0.status == .mounted && !networkLossUnmounts.contains($0.id))
        }
        let groups = Dictionary(grouping: mounted) { serverProbeKey(for: $0) }
        for (key, group) in groups {
            guard serverProbes.insert(key).inserted else { continue }
            serverProbeQueue.async {
                let reachable: Bool
                if self.isMountedServerReachable(key) {
                    reachable = true
                } else {
                    if includeStable && !group.contains(where: { pendingRecovery[$0.id] != nil }) {
                        Thread.sleep(forTimeInterval: Self.serverProbeRetryDelay)
                    }
                    reachable = self.isMountedServerReachable(key)
                }
                DispatchQueue.main.async {
                    self.serverProbes.remove(key)
                    guard self.isNetworkAvailable, self.networkLossRevision == revision else { return }
                    if reachable {
                        for share in group {
                            if let attempt = pendingRecovery[share.id], self.serverLossUnmounts[share.id] == attempt {
                                self.recoveredUnmounts.insert(attempt)
                            }
                        }
                        return
                    }
                    let affected = self.shares.filter { current in
                        current.status == .mounted && group.contains {
                            $0.id == current.id && $0.connectionURL == current.connectionURL
                        }
                    }
                    self.unmountAfterNetworkLoss(affected, revision: revision, monitorRecovery: true)
                }
            }
        }
    }

    private func serverProbeKey(for share: SMBShare) -> ServerProbeKey {
        switch share.connectionProtocol {
        case .smb:
            return ServerProbeKey(hosts: hostCandidates(for: share.host).map { $0.lowercased() }, port: 445)
        case .webdav:
            let endpoint = webDAVHostAndPort(for: share)
            return ServerProbeKey(hosts: [endpoint.host.lowercased()], port: endpoint.port)
        }
    }

    private func isMountedServerReachable(_ key: ServerProbeKey) -> Bool {
        key.hosts.contains { isTCPReachable(host: $0, port: key.port, timeout: 0.25) }
    }

    private func handleNetworkLoss() {
        setAllDisconnectedSilently()
        stopReconnectTimer()
        unmountAfterNetworkLoss(shares, revision: networkLossRevision)
    }

    private func unmountAfterNetworkLoss(_ affectedShares: [SMBShare], revision: UUID, monitorRecovery: Bool = false) {
        for share in affectedShares {
            let cached = mountLocations[share.id]
            let location = cached?.connectionURL == share.connectionURL ? cached?.location : nil
            networkLossUnmountQueue.async {
                let attempt = UUID()
                let shouldUnmount = DispatchQueue.main.sync {
                    guard self.networkLossRevision == revision,
                          !self.networkLossUnmounts.contains(share.id),
                          let index = self.shares.firstIndex(where: {
                              $0.id == share.id && $0.connectionURL == share.connectionURL
                          }) else { return false }
                    self.networkLossUnmounts.insert(share.id)
                    if monitorRecovery {
                        self.serverLossUnmounts[share.id] = attempt
                    }
                    self.shares[index].status = .disconnected
                    self.shares[index].lastError = nil
                    self.updateAppIcon()
                    return true
                }
                guard shouldUnmount else { return }
                defer {
                    DispatchQueue.main.async {
                        self.networkLossUnmounts.remove(share.id)
                        self.serverLossUnmounts.removeValue(forKey: share.id)
                        if self.recoveredUnmounts.remove(attempt) != nil {
                            self.updateMountStatuses(reconnect: true)
                        }
                        if self.isNetworkAvailable { self.startReconnectTimer() }
                    }
                }
                let path: String
                if let location {
                    path = location.path
                } else {
                    guard let volume = self.mountedVolumeURL(for: share) else { return }
                    path = volume.path
                }
                while true {
                    if let location, self.mountLocation(at: path) != location { return }
                    let shouldContinue = DispatchQueue.main.sync {
                        self.networkLossRevision == revision && !self.recoveredUnmounts.contains(attempt) && self.shares.contains {
                            $0.id == share.id && $0.connectionURL == share.connectionURL
                        }
                    }
                    guard shouldContinue else { return }
                    let task = Process()
                    task.executableURL = URL(fileURLWithPath: "/sbin/umount")
                    task.arguments = [path]
                    task.standardError = FileHandle.nullDevice
                    do {
                        try task.run()
                        task.waitUntilExit()
                    } catch {
                        DispatchQueue.main.async {
                            guard self.networkLossRevision == revision,
                                  let index = self.shares.firstIndex(where: { $0.id == share.id }) else { return }
                            self.shares[index].lastError = "Could not start unmount: \(error.localizedDescription)"
                        }
                        return
                    }
                    if task.terminationStatus == 0 { return }
                    Thread.sleep(forTimeInterval: 0.001)
                    if location == nil, self.mountedVolumeURL(for: share)?.path != path { return }
                }
            }
        }
    }

    func unmount(_ share: SMBShare) {
        markManuallyDisconnected(share.id)
        endPendingMount(share.id)
        clearExtraRetry(share.id)
        failCount[share.id] = nil
        let cached = cachedMountLocation(for: share)

        unmountQueue.async {
            var volume = self.resolveMountedVolume(for: share, cached: cached)
            let location = volume.flatMap { self.mountLocation(at: $0.path) }
            for _ in 0..<6 {
                guard let volumeURL = volume else { break }
                if let location, self.mountLocation(at: location.path) != location { break }
                let task = Process()
                task.launchPath = "/sbin/umount"
                task.arguments = [volumeURL.path]
                do {
                    try task.run()
                    task.waitUntilExit()
                    if task.terminationStatus == 0 { break }
                } catch {
                    break
                }
                Thread.sleep(forTimeInterval: 0.3)
                if location == nil {
                    volume = self.mountedVolumeURL(for: share)
                }
            }

            let remainingVolume = self.resolveMountedVolume(for: share, cached: location)
            let remainingLocation = remainingVolume.flatMap { self.mountLocation(at: $0.path) }
            DispatchQueue.main.async {
                guard let idx = self.shares.firstIndex(where: {
                    $0.id == share.id && $0.connectionURL == share.connectionURL
                }) else { return }
                let stillMounted = remainingVolume != nil
                self.mountLocations[share.id] = remainingLocation.map { (share.connectionURL, $0) }
                self.shares[idx].status = stillMounted ? .mounted : .disconnected
                self.shares[idx].lastError = stillMounted ? "The volume could not be disconnected. It may be in use." : nil
                self.updateAppIcon()
            }
        }
    }

    // MARK: - CRUD

    func addShare(_ share: SMBShare, password: String) -> Bool {
        if !password.isEmpty, !KeychainHelper.shared.savePassword(password, for: share.id) { return false }
        var s = share
        s.status = .disconnected
        shares.append(s)
        saveShares()
        if s.autoMount {
            mount(s, automatic: true)
        }
        return true
    }

    func updateShare(_ share: SMBShare, password: String?) -> Bool {
        guard let idx = shares.firstIndex(where: { $0.id == share.id }) else { return false }
        let previous = shares[idx]
        let passwordChanged = password.map { !$0.isEmpty && $0 != KeychainHelper.shared.getPassword(for: share.id) } ?? false
        if passwordChanged, let password, !KeychainHelper.shared.savePassword(password, for: share.id) { return false }
        invalidateMountAttempt(share.id)
        let connectionChanged = previous.host != share.host || previous.shareName != share.shareName ||
            previous.connectionProtocol != share.connectionProtocol || previous.webDAVScheme != share.webDAVScheme ||
            previous.port != share.port || previous.username != share.username || previous.mountPoint != share.mountPoint || passwordChanged
        if !connectionChanged {
            var updated = share
            updated.status = isMounted(share) ? .mounted : .disconnected
            updated.lastConnected = previous.lastConnected
            updated.lastError = nil
            shares[idx] = updated
            saveShares()
            if share.autoMount && !isMounted(share) { mount(share, automatic: true) }
            return true
        }
        let wasAutoMount = shares[idx].autoMount
        let wasMounted = isMounted(shares[idx])

        if wasMounted {
            unmount(shares[idx])
        }

        shares[idx] = share

        saveShares()

        if share.autoMount || (wasAutoMount && wasMounted) {
            mount(share, automatic: true)
        }
        return true
    }

    func removeShare(_ share: SMBShare) {
        mountLocations.removeValue(forKey: share.id)
        if isMounted(share) {
            unmount(share)
        }
        clearManuallyDisconnected(share.id)
        endPendingMount(share.id)
        clearExtraRetry(share.id)
        failCount[share.id] = nil
        KeychainHelper.shared.deletePassword(for: share.id)
        shares.removeAll { $0.id == share.id }
        saveShares()
    }

    func moveShares(from source: IndexSet, to destination: Int) {
        shares.move(fromOffsets: source, toOffset: destination)
        saveShares()
    }

    // MARK: - Helpers

    private func setError(for share: SMBShare, message: String) {
        DispatchQueue.main.async {
            guard let idx = self.shares.firstIndex(where: { $0.id == share.id }) else { return }
            self.shares[idx].status = .error
            self.shares[idx].lastError = message
            self.updateAppIcon()
        }
    }

    private func sendNotification(title: String, body: String) {
        DispatchQueue.main.async {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
        }
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}
