import CoreWLAN
import Darwin
import Foundation

final class NetworkCollector: @unchecked Sendable {
    private var prevRxBytes: UInt64 = 0
    private var prevTxBytes: UInt64 = 0
    private var prevTime: TimeInterval = 0

    private var cachedInterfaceName: String = "未连接"
    private var cachedLocalIP: String = "--"
    private var lastIPResolveUptime: TimeInterval = 0

    // Wi-Fi metadata (CoreWLAN)
    private var cachedWifiSSID: String? = nil
    private var cachedWifiRSSI: Int? = nil
    private var cachedWifiTxRate: Double? = nil
    private var lastWifiQueryUptime: TimeInterval = 0

    // Async on-demand Public IP & TCP Ping (protected by lock, never blocks sampler queue)
    private let asyncLock = NSLock()
    private var _cachedPublicIP: String? = nil
    private var _lastPublicIPUptime: TimeInterval = 0
    private var _isFetchingPublicIP: Bool = false

    private var _cachedPingMs: Int? = nil
    private var _cachedPingReachable: Bool? = nil
    private var _lastPingUptime: TimeInterval = 0
    private var _isProbingPing: Bool = false

    private let capacity = 40
    private var ring: [NetworkHistorySample] = []
    private var ringHead: Int = 0
    private var nextSampleID: Int = 0

    init() {
        ring.reserveCapacity(capacity)
    }

    func resetBaseline() {
        prevTime = 0
        lastIPResolveUptime = 0
        lastWifiQueryUptime = 0
    }

    func refreshPublicIPNow() {
        asyncLock.lock()
        _lastPublicIPUptime = 0
        asyncLock.unlock()
        triggerPublicIPFetchIfNeeded(force: true)
    }

    /// Lightweight rate-only path for menu bar `Network` metric.
    func sampleRatesOnly() -> (download: Double, upload: Double) {
        let counters = readInterfaceCounters(resolveIPv4: false)
        let now = ProcessInfo.processInfo.systemUptime
        var down = 0.0
        var up = 0.0

        if prevTime > 0 {
            let dt = now - prevTime
            if dt > 0.2 {
                let dRx = counters.rx >= prevRxBytes ? Double(counters.rx - prevRxBytes) : 0
                let dTx = counters.tx >= prevTxBytes ? Double(counters.tx - prevTxBytes) : 0
                down = dRx / dt
                up = dTx / dt
                appendHistory(down: down, up: up)
            }
        }

        prevRxBytes = counters.rx
        prevTxBytes = counters.tx
        prevTime = now
        return (down, up)
    }

    func sampleDetailed() -> NetworkSnapshot {
        var snap = NetworkSnapshot()
        let now = ProcessInfo.processInfo.systemUptime
        let shouldResolveIP = (lastIPResolveUptime == 0 || (now - lastIPResolveUptime) >= 15.0)
        let counters = readInterfaceCounters(resolveIPv4: shouldResolveIP)
        if shouldResolveIP {
            lastIPResolveUptime = now
            cachedInterfaceName = counters.primaryInterface
            cachedLocalIP = counters.primaryIP
        }

        if lastWifiQueryUptime == 0 || (now - lastWifiQueryUptime) >= 10.0 {
            lastWifiQueryUptime = now
            refreshWiFiMetadata()
        }

        // Trigger non-blocking TCP RTT probe (every 10s) only while popover is open;
        // Public IP is fetched strictly on-demand when the user toggles to public IP view.
        triggerPingProbeIfNeeded()

        let (pubIP, pingMs, pingOk) = readAsyncNetworkExtras()

        // Enforce >=0.85s delta window so opening popover right after a background tick reuses steady rates
        if prevTime > 0 && (now - prevTime) < 0.85, let last = lastSample() {
            snap.downloadBytesPerSec = last.downloadBytesPerSec
            snap.uploadBytesPerSec = last.uploadBytesPerSec
            snap.interfaceName = cachedInterfaceName
            snap.localIP = cachedLocalIP
            snap.publicIP = pubIP
            snap.wifiSSID = cachedWifiSSID
            snap.wifiRSSI = cachedWifiRSSI
            snap.wifiTxRateMbps = cachedWifiTxRate
            snap.pingMs = pingMs
            snap.pingReachable = pingOk
            snap.totalDownloadBytes = counters.rx
            snap.totalUploadBytes = counters.tx
            snap.history = orderedHistory()
            return snap
        }

        if prevTime > 0 {
            let dt = now - prevTime
            if dt > 0.2 {
                let dRx = counters.rx >= prevRxBytes ? Double(counters.rx - prevRxBytes) : 0
                let dTx = counters.tx >= prevTxBytes ? Double(counters.tx - prevTxBytes) : 0
                snap.downloadBytesPerSec = dRx / dt
                snap.uploadBytesPerSec = dTx / dt
                appendHistory(down: snap.downloadBytesPerSec, up: snap.uploadBytesPerSec)
            } else if let last = lastSample() {
                snap.downloadBytesPerSec = last.downloadBytesPerSec
                snap.uploadBytesPerSec = last.uploadBytesPerSec
            }
        }

        prevRxBytes = counters.rx
        prevTxBytes = counters.tx
        prevTime = now

        snap.interfaceName = cachedInterfaceName
        snap.localIP = cachedLocalIP
        snap.publicIP = pubIP
        snap.wifiSSID = cachedWifiSSID
        snap.wifiRSSI = cachedWifiRSSI
        snap.wifiTxRateMbps = cachedWifiTxRate
        snap.pingMs = pingMs
        snap.pingReachable = pingOk
        snap.totalDownloadBytes = counters.rx
        snap.totalUploadBytes = counters.tx
        snap.history = orderedHistory()
        return snap
    }

    // MARK: - CoreWLAN Wi-Fi Info

    private func refreshWiFiMetadata() {
        guard let iface = CWWiFiClient.shared().interface(), iface.powerOn() else {
            cachedWifiSSID = nil
            cachedWifiRSSI = nil
            cachedWifiTxRate = nil
            return
        }
        let rssi = iface.rssiValue()
        let tx = iface.transmitRate()
        if rssi != 0 || tx > 0 {
            cachedWifiSSID = iface.ssid()
            cachedWifiRSSI = rssi != 0 ? rssi : nil
            cachedWifiTxRate = tx > 0 ? tx : nil
        } else {
            cachedWifiSSID = nil
            cachedWifiRSSI = nil
            cachedWifiTxRate = nil
        }
    }

    // MARK: - Async On-Demand Public IP & Non-Blocking TCP Ping

    private func readAsyncNetworkExtras() -> (String?, Int?, Bool?) {
        asyncLock.lock()
        defer { asyncLock.unlock() }
        return (_cachedPublicIP, _cachedPingMs, _cachedPingReachable)
    }

    private func triggerPublicIPFetchIfNeeded(force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        asyncLock.lock()
        if _isFetchingPublicIP || (!force && _lastPublicIPUptime > 0 && (now - _lastPublicIPUptime) < 120.0) {
            asyncLock.unlock()
            return
        }
        _isFetchingPublicIP = true
        _lastPublicIPUptime = now
        asyncLock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let endpoints = [
                "https://api.ipify.org",
                "https://ifconfig.me/ip"
            ]
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 3.5
            config.timeoutIntervalForResource = 4.0
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            var resolved: String? = nil
            for rawURL in endpoints {
                guard let url = URL(string: rawURL) else { continue }
                let sem = DispatchSemaphore(value: 0)
                let box = LockedStringBox()
                let task = session.dataTask(with: url) { data, resp, _ in
                    if let http = resp as? HTTPURLResponse,
                       (200..<300).contains(http.statusCode),
                       let data,
                       let text = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       !text.isEmpty, text.count <= 45 {
                        box.set(text)
                    }
                    sem.signal()
                }
                task.resume()
                _ = sem.wait(timeout: .now() + 4.0)
                if let fetched = box.get() {
                    resolved = fetched
                    break
                }
            }

            guard let self else { return }
            self.asyncLock.lock()
            if let resolved {
                self._cachedPublicIP = resolved
            }
            self._isFetchingPublicIP = false
            self.asyncLock.unlock()
        }
    }

    private func triggerPingProbeIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        asyncLock.lock()
        if _isProbingPing || (_lastPingUptime > 0 && (now - _lastPingUptime) < 10.0) {
            asyncLock.unlock()
            return
        }
        _isProbingPing = true
        _lastPingUptime = now
        asyncLock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Fast TCP connect latency to well-known anycast DNS over TLS/HTTPS (no root/ICMP required)
            let targets: [(String, UInt16)] = [("223.5.5.5", 443), ("1.1.1.1", 443)]
            var measuredMs: Int? = nil
            for (host, port) in targets {
                if let ms = Self.tcpConnectRTTMs(host: host, port: port, timeoutMs: 1200) {
                    measuredMs = ms
                    break
                }
            }

            guard let self else { return }
            self.asyncLock.lock()
            self._cachedPingMs = measuredMs
            self._cachedPingReachable = (measuredMs != nil)
            self._isProbingPing = false
            self.asyncLock.unlock()
        }
    }

    private static func tcpConnectRTTMs(host: String, port: UInt16, timeoutMs: Int32) -> Int? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }

        let start = ProcessInfo.processInfo.systemUptime
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if res == 0 {
            return max(1, Int(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded()))
        }
        guard errno == EINPROGRESS else { return nil }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRes = Darwin.poll(&pfd, 1, timeoutMs)
        guard pollRes > 0, (pfd.revents & Int16(POLLOUT)) != 0 else { return nil }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0, soError == 0 else {
            return nil
        }
        return max(1, Int(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded()))
    }

    // MARK: - Ring Buffer

    private func lastSample() -> NetworkHistorySample? {
        guard !ring.isEmpty else { return nil }
        if ring.count < capacity { return ring.last }
        return ring[(ringHead + capacity - 1) % capacity]
    }

    private func appendHistory(down: Double, up: Double) {
        let sample = NetworkHistorySample(
            id: nextSampleID,
            timestamp: Date(),
            downloadBytesPerSec: down,
            uploadBytesPerSec: up
        )
        nextSampleID &+= 1
        if ring.count < capacity {
            ring.append(sample)
        } else {
            ring[ringHead] = sample
            ringHead = (ringHead + 1) % capacity
        }
    }

    private func orderedHistory() -> [NetworkHistorySample] {
        guard ring.count == capacity, ringHead > 0 else { return ring }
        var ordered = [NetworkHistorySample]()
        ordered.reserveCapacity(capacity)
        ordered.append(contentsOf: ring[ringHead..<capacity])
        ordered.append(contentsOf: ring[0..<ringHead])
        return ordered
    }

    // MARK: - Interface Counters

    private struct InterfaceCounters {
        var rx: UInt64 = 0
        var tx: UInt64 = 0
        var primaryInterface: String = "未连接"
        var primaryIP: String = "--"
    }

    private func readInterfaceCounters(resolveIPv4: Bool) -> InterfaceCounters {
        var result = InterfaceCounters()
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return result
        }
        defer { freeifaddrs(firstAddr) }

        var bestRank = 999
        var cur: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let ifa = cur {
            let flags = Int32(ifa.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback, let addr = ifa.pointee.ifa_addr {
                let family = Int32(addr.pointee.sa_family)
                let c0 = ifa.pointee.ifa_name[0]
                let c1 = ifa.pointee.ifa_name[1]
                let isEn = (c0 == 101 && c1 == 110)   // 'e', 'n'
                let isPdp = (c0 == 112 && c1 == 100)  // 'p', 'd' (pdp_ip*)

                if family == AF_LINK, (isEn || isPdp), let data = ifa.pointee.ifa_data {
                    let netData = data.assumingMemoryBound(to: if_data.self)
                    result.rx &+= UInt64(netData.pointee.ifi_ibytes)
                    result.tx &+= UInt64(netData.pointee.ifi_obytes)
                } else if resolveIPv4 && family == AF_INET && (isEn || isPdp || c0 == 98) {
                    let name = String(cString: ifa.pointee.ifa_name)
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        addr,
                        socklen_t(addr.pointee.sa_len),
                        &hostBuf,
                        socklen_t(hostBuf.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        let utf8Bytes = hostBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                        let ip = String(decoding: utf8Bytes, as: UTF8.self)
                        if !ip.hasPrefix("169.254.") {
                            let rank = name == "en0" ? 0 : (isEn ? 1 : 2)
                            if rank < bestRank {
                                bestRank = rank
                                result.primaryIP = ip
                                result.primaryInterface = friendlyInterfaceName(name)
                            }
                        }
                    }
                }
            }
            cur = ifa.pointee.ifa_next
        }

        return result
    }

    private func friendlyInterfaceName(_ bsdName: String) -> String {
        if bsdName == "en0" {
            return "Wi-Fi (\(bsdName))"
        } else if bsdName.hasPrefix("en") {
            return "以太网 (\(bsdName))"
        } else if bsdName.hasPrefix("pdp_ip") {
            return "热点 (\(bsdName))"
        }
        return bsdName
    }
}

private final class LockedStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String? = nil

    func set(_ newValue: String) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
