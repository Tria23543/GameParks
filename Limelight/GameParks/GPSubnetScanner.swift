//
//  GPSubnetScanner.swift
//  GameParks
//
//  Finds GameStream PCs (Sunshine / GeForce Experience) on the local
//  network WITHOUT Bonjour. It works out the phone's Wi-Fi subnet and
//  probes every address on it directly, so it needs only Local Network
//  permission.
//
//  Why this exists: GameParks runs inside LiveContainer, and Bonjour
//  browsing is governed by the RUNNING process's Info.plist — the
//  container's, not GameParks'. If the container's plist does not
//  declare _nvstream._tcp, Bonjour silently finds nothing (the same
//  code discovers fine in the standalone app, whose own plist governs).
//  A subnet scan has no such dependency.
//
//  The scan is only a fast TCP filter. Every address that answers on
//  the GameStream HTTP port is validated — and its TemporaryHost
//  built — by the exact same code as manual add-by-IP,
//  DiscoveryManager.discoverHost, so there is a single protocol path
//  and found hosts join the same discovery queue as any other host.
//

import Foundation

@objc final class GPSubnetScanner: NSObject {
    /// The GameStream HTTP port (Sunshine / GeForce Experience).
    private static let gameStreamPort: UInt16 = 47989
    private static let probeTimeoutMs: Int32 = 700
    /// Upper bound on one address's validation, DERIVED from what
    /// discoverHost can legitimately take — the old flat 8 s
    /// abandoned slow-but-legit hosts (and abandonment blocks the
    /// discovery-queue add, so the host was lost, not just late):
    ///   serverinfo: NORMAL_TIMEOUT_SEC 5 s request, HttpManager
    ///     overall deadline max(10, timeout + 5) = 10 s;
    ///   401 fallback: a second executeRequestSynchronously, +10 s;
    ///   STUN external-address lookup: 2 s bounded DNS +
    ///     3 s receive window = 5 s (Review-31);
    ///   slack for scheduling: 3 s.
    /// 10 + 10 + 5 + 3 = 28 s. A silent host still returns at the
    /// 10 s HttpManager deadline; this bound only abandons work
    /// that has exceeded every legitimate wait inside discoverHost.
    private static let validationTimeout: TimeInterval = 28
    private static let maxConcurrentProbes = 12 // audit-net V10/P7: gentler sweep, bounded validation memory

    /// Total in-flight discoverHost validations, INCLUDING
    /// abandoned ones. The probe queue bounds probe operations,
    /// but validate() runs discoverHost on a side queue: on the
    /// old design a timed-out validation's orphan kept running
    /// while its probe slot moved on and started another, so
    /// orphans accumulated well past the 12-probe bound (each
    /// orphan lives up to the derived bound above). A validation
    /// now holds one of these slots from dispatch until
    /// discoverHost actually returns — abandonment frees the
    /// probe, never the slot — so in-flight validations can
    /// never exceed maxConcurrentProbes, however many time out.
    private let validationSlots =
        DispatchSemaphore(value: GPSubnetScanner.maxConcurrentProbes)

    /// Bounded-concurrency probe pool. (v1.1 enqueued one block per
    /// address on a concurrent GCD queue and parked ~253 threads on a
    /// semaphore to gate them; an OperationQueue expresses the same
    /// limit structurally, without the parked threads.)
    private let probeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = maxConcurrentProbes
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var generation = 0
    private let generationLock = NSLock()

    /// Review-12 B-L13: extra HTTP ports to probe, from known
    /// hosts (their address ports, and httpsPort + 5 — Sunshine's
    /// HTTPS port sits 5 below its HTTP port). A PC on a custom
    /// port was invisible to a 47989-only sweep.
    @objc var candidatePorts: [NSNumber] = []

    /// Invalidates any sweep still running; its remaining probes are
    /// skipped and its hosts are dropped.
    @objc func cancel() {
        _ = bumpGeneration()
    }

    /// Increment-and-read as ONE locked operation: two concurrent
    /// scans can never end up sharing a generation (and so failing
    /// to invalidate each other).
    private func bumpGeneration() -> Int {
        generationLock.lock()
        generation += 1
        let gen = generation
        generationLock.unlock()
        return gen
    }

    private func currentGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }

    /// Sweeps the phone's Wi-Fi subnet once. `onHost` is called (on a
    /// background queue) for every newly validated host; `completion`
    /// is called exactly once, on the main queue, with true if the
    /// sweep ran to completion and false if it was superseded,
    /// cancelled, or there was no subnet to sweep.
    /// `removalGenerationsAtStart` is DiscoveryManager's per-UUID
    /// removal-generation snapshot from when the sweep started; it
    /// is handed to every probe's discoverHost so a PC removed at
    /// any point during the sweep is not re-queued by a later probe.
    @objc func scan(discoveryManager: DiscoveryManager,
              removalGenerationsAtStart: [String: NSNumber],
              onHost: @escaping (TemporaryHost) -> Void,
              completion: @escaping (Bool) -> Void) {
        let gen = bumpGeneration()
        // Review-13 B-L16: snapshot + validate the candidate
        // ports ONCE. Probes read the mutable property per
        // address (a mid-scan write changed the sweep), and
        // uint16Value truncated 70000 to a wrong port.
        // Deterministic port order: candidatePorts arrives
        // from an NSMutableSet (allObjects order is
        // arbitrary), so which custom ports survived the
        // cap — and which was probed/validated first —
        // varied run to run. Standard port first, then
        // custom ports ascending, cap applied after sorting.
        var customPorts = Set<UInt16>()
        for candidate in candidatePorts {
            let value = candidate.intValue
            if value >= 1 && value <= 65535 {
                let port = UInt16(value)
                if port != Self.gameStreamPort
                    && Self.isPlausibleGameStreamHTTPPort(port) {
                    customPorts.insert(port)
                }
            }
        }
        let snapshotPorts: [UInt16] = [Self.gameStreamPort]
            + customPorts.sorted().prefix(15)
        guard let addresses = Self.localSubnetAddresses() else {
            // No Wi-Fi subnet is NOT the same as "no PCs found" —
            // report it distinctly so the caller does not throttle
            // the next attempt as if a sweep had really run.
            DispatchQueue.main.async { completion(false) }
            return
        }
        let group = DispatchGroup()
        // UUIDs already reported by THIS sweep. Candidate identity
        // is (address, port) — two Sunshine instances on one IP
        // differ only by port — so every candidate port is tried
        // (below), and this set is what stops the SAME instance
        // answering on two ports from being reported twice.
        let reported = ReportedHosts()
        for address in addresses {
            group.enter()
            probeQueue.addOperation {
                // leave() is guaranteed whatever happens below,
                // including a validation that has to be abandoned.
                defer { group.leave() }
                // Review-12 B-L13 / Review-13 B-L16: the
                // snapshotted standard + custom ports.
                let ports = snapshotPorts
                for port in ports {
                    guard self.currentGeneration() == gen,
                          Self.isGameStreamPortOpen(address, port: port),
                          // Re-check after the probe: a cancel that landed
                          // during it must not start a full validation
                          // for a sweep already declared invalid.
                          self.currentGeneration() == gen else {
                        continue
                    }
                    let target = port == Self.gameStreamPort
                        ? address : "\(address):\(port)"
                    if let host = self.validate(address: target, discoveryManager: discoveryManager,
                                                removalGenerationsAtStart: removalGenerationsAtStart,
                                                isCurrent: { self.currentGeneration() == gen }),
                       self.currentGeneration() == gen,
                       reported.claim(host.uuid) {
                        onHost(host)
                        // No break: a second instance on this IP
                        // at another candidate port is a different
                        // PC (different UUID) and was invisible
                        // while the first find ended the address.
                        // The same instance on a second port is
                        // filtered by discoverHost's known-host
                        // marker and by `reported` above.
                    }
                }
            }
        }
        group.notify(queue: .main) {
            completion(self.currentGeneration() == gen)
        }
    }

    /// GP v2.6 (B-12): synchronised hand-off for one validation
    /// result. The discoverHost callback can land after the wait
    /// below has timed out and validate has returned; the lock +
    /// abandonment flag mean the orphaned block never writes the
    /// result unsynchronised after abandonment. (The orphan
    /// itself is bounded by validationSlots, held until
    /// discoverHost returns.)
    private final class ValidateBox {
        private let lock = NSLock()
        private var stored: TemporaryHost?
        private var abandoned = false

        func store(_ host: TemporaryHost?) {
            lock.lock()
            if !abandoned { stored = host }
            lock.unlock()
        }

        func abandon() {
            lock.lock()
            abandoned = true
            lock.unlock()
        }

        /// GP v2.7 (C-18): the same abandonment flag, read by the
        /// shouldAddToDiscovery closure in validate — abandoning a
        /// timed-out validation must also stop its orphaned
        /// discoverHost from adding the host to the discovery queue.
        var isAbandoned: Bool {
            lock.lock()
            defer { lock.unlock() }
            return abandoned
        }

        var host: TemporaryHost? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    /// Thread-safe set of host UUIDs one sweep has reported.
    private final class ReportedHosts {
        private let lock = NSLock()
        private var uuids = Set<String>()

        /// True the first time a UUID is claimed. A nil/empty UUID
        /// claims nothing and always reports (discoverHost already
        /// refuses UUID-less hosts; never let this set merge two
        /// distinct hosts under one empty key).
        func claim(_ uuid: String?) -> Bool {
            guard let uuid = uuid, !uuid.isEmpty else { return true }
            lock.lock()
            defer { lock.unlock() }
            return uuids.insert(uuid).inserted
        }
    }

    /// Candidate ports arrive from known hosts' address fields —
    /// including external/WAN addresses, whose forwarded port says
    /// nothing about the LAN, and httpsPort + 5, which is only the
    /// HTTP port if that httpsPort was the LAN base. Sweeping
    /// every such port probed unrelated LAN services (a WAN
    /// forward of 443/8080 swept every address's web server).
    /// Restrict the sweep to plausible GameStream HTTP ports:
    /// unprivileged (>= 1024; Sunshine/GFE bind 47989 by default
    /// and a custom base below 1024 needs admin rights nobody
    /// grants it) and not a well-known other service. A PC on an
    /// excluded port is still reachable by manual add-by-IP,
    /// which does not go through this filter.
    private static func isPlausibleGameStreamHTTPPort(_ port: UInt16) -> Bool {
        if port < 1024 {
            return false
        }
        // Well-known non-GameStream TCP services commonly found
        // on LAN PCs/NASes: MQTT, NFS, MySQL, RDP, Synology,
        // PostgreSQL, VNC, Redis, AirPlay, HTTP-alt, HTTPS-alt,
        // Plex, MongoDB.
        let otherServices: Set<UInt16> = [
            1883, 2049, 3306, 3389, 5000, 5001, 5357, 5432, 5900,
            6379, 7000, 8000, 8008, 8080, 8081, 8443, 8888, 9000,
            9090, 10000, 27017, 32400,
        ]
        return !otherServices.contains(port)
    }

    /// Runs DiscoveryManager.discoverHost on a side queue and waits
    /// with the derived bound. On timeout the probe is abandoned
    /// (nil) so one hung host cannot stall the sweep, but the
    /// orphan keeps its validation slot (see validationSlots)
    /// until discoverHost actually returns, so abandoned work is
    /// inside the same 12-validation cap as live work.
    private func validate(address: String, discoveryManager: DiscoveryManager,
                          removalGenerationsAtStart: [String: NSNumber],
                          isCurrent: @escaping () -> Bool) -> TemporaryHost? {
        // Acquire a validation slot before dispatching. Poll so a
        // cancelled/superseded sweep stops queueing, and bound the
        // wait by the same derived bound: if every slot is held
        // by work that has itself exceeded that bound, skip this
        // candidate rather than park the sweep behind orphans.
        let acquireDeadline = Date().addingTimeInterval(Self.validationTimeout)
        while validationSlots.wait(timeout: .now() + 0.25) != .success {
            if !isCurrent() || Date() >= acquireDeadline {
                return nil
            }
        }
        guard isCurrent() else {
            validationSlots.signal()
            return nil
        }
        let semaphore = DispatchSemaphore(value: 0)
        let box = ValidateBox()
        DispatchQueue.global(qos: .userInitiated).async {
            // The slot is released only when discoverHost returns,
            // however long after abandonment that is.
            defer { self.validationSlots.signal() }
            // GP v2.5 (A-57): the token-aware variant re-checks the
            // sweep generation immediately before discoverHost would
            // add the host to the discovery queue, so a validation that
            // finishes after this sweep was cancelled/superseded has
            // no discovery side effect. The sweep-start removal
            // generations are the baseline for its atomic
            // generation-check-and-add, so a PC removed earlier in
            // this sweep (before this address was probed) is not
            // re-queued either.
            discoveryManager.discoverHost(address, withCallback: { host, error in
                // Review-26: an already-known host comes back
                // as host + "Host information updated" (for
                // manual re-add select/publish). A sweep must
                // not adopt it — it is already in the list,
                // and adopting would persist/select nothing
                // new while claiming a find. Review-31: not
                // adopting no longer discards the find —
                // discoverHost itself relocates a known
                // paired host's activeAddress in memory to
                // the answering address and kicks its
                // pinned-HTTPS poll, which authenticates
                // before persisting, so a paired PC at a
                // new IP is reachable again after a sweep.
                box.store(error == nil ? host : nil)
                semaphore.signal()
            }, shouldAddToDiscovery: { !box.isAbandoned && isCurrent() },
               removalGenerationsAtStart: removalGenerationsAtStart)
        }
        guard semaphore.wait(timeout: .now() + Self.validationTimeout) == .success else {
            box.abandon()
            return nil
        }
        return box.host
    }

    // MARK: - Subnet

    /// Every usable address on the phone's Wi-Fi (en0) subnet except
    /// the phone's own — never wider than a /24: home networks are
    /// /24, and a wider sweep would be too slow to be useful.
    private static func localSubnetAddresses() -> [String]? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        // Private-only: consider only RFC1918 or CGNAT
        // (100.64.0.0/10) IPv4 entries on en0. The en0-only
        // rule is what makes CGNAT safe to sweep: a CGNAT
        // address on en0 is the Wi-Fi LAN itself (some
        // routers/ISP CPEs number their LAN from the shared
        // range, and the PC sits on it), while carrier CGNAT
        // lives on pdp_ip0 and Tailscale-style CGNAT on a
        // utun — neither is ever considered here. Ranking
        // public/link-local entries as fallbacks swept
        // whatever subnet the phone happened to be on —
        // probing strangers on a public-address Wi-Fi, or a
        // 169.254 DHCP-failure subnet. No private/shared
        // address means no sweep.
        var best: (addr: UInt32, mask: UInt32, rank: Int)?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            cursor = current.pointee.ifa_next
            let interface = current.pointee
            guard let addrPtr = interface.ifa_addr,
                  Int32(addrPtr.pointee.sa_family) == AF_INET,
                  String(cString: interface.ifa_name) == "en0" else {
                continue
            }
            let addr = UInt32(bigEndian: addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr
            })
            var mask: UInt32 = 0
            if let maskPtr = interface.ifa_netmask {
                mask = UInt32(bigEndian: maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr.s_addr
                })
            }
            guard isSweepableLANAddress(addr) else { continue }
            // Review-32: a non-contiguous netmask has no
            // prefix length and no subnet span. It used to
            // flow into the numeric max(mask, /24) below,
            // where e.g. 255.255.0.255 produced a span of
            // ~65k candidates — a sweep far wider than the
            // /24 cap, probing addresses outside the LAN
            // subnet entirely. Skip such an entry (another
            // en0 entry may still be usable); a zero mask
            // (missing netmask) keeps the /24 default
            // below, which is contiguous by construction.
            guard mask == 0 || prefixLength(ofContiguousMask: mask) != nil
            else { continue }
            // Deterministic pick if en0 somehow carries
            // several private addresses: RFC1918 before
            // CGNAT (the same ranking the mDNS/WoL paths
            // use), then lowest address — never getifaddrs
            // enumeration order.
            let rank = isRFC1918(addr) ? 0 : 1
            if best == nil || rank < best!.rank
                || (rank == best!.rank && addr < best!.addr) {
                best = (addr, mask, rank)
            }
        }
        guard let chosen = best, chosen.addr != 0 else { return nil }
        // Audit-net V15: no subnet/address in logs.
        NSLog("GPSubnetScanner: sweeping local subnet")
        // Review-32: work in prefix lengths, validated
        // contiguous above (a missing/zero mask defaults
        // to /24). The span is capped at /24 by flooring
        // the prefix length: a /25 stays /25, a /16 is
        // capped to the /24 around the phone, and no mask
        // value can widen the sweep past 256 addresses.
        // A /31 or /32 has no usable host pair and the
        // span guard below returns nil, as before.
        let prefix = chosen.mask == 0
            ? 24
            : (prefixLength(ofContiguousMask: chosen.mask) ?? 24)
        let effectivePrefix = max(prefix, 24)
        let effectiveMask: UInt32 = effectivePrefix >= 32
            ? 0xFFFFFFFF
            : UInt32(0xFFFFFFFF) << UInt32(32 - effectivePrefix)
        let network = chosen.addr & effectiveMask
        let broadcast = network | ~effectiveMask
        guard broadcast - network >= 2 else { return nil }

        var result: [String] = []
        var candidate = network + 1
        while candidate < broadcast {
            // Belt-and-braces: never probe outside
            // RFC1918/CGNAT, even if a weird mask straddles
            // the boundary. (The /24 cap means candidates
            // share the phone's own range in practice.)
            if candidate != chosen.addr && isSweepableLANAddress(candidate) {
                result.append(ipString(candidate))
            }
            candidate += 1
        }
        return result.isEmpty ? nil : result
    }

    /// Prefix length of a contiguous netmask (some number
    /// of leading one bits, then only zero bits), or nil
    /// for a non-contiguous mask, which names no subnet.
    /// A contiguous mask's inverse is of the form 2^k - 1.
    private static func prefixLength(ofContiguousMask mask: UInt32) -> Int? {
        let inverted = ~mask
        guard inverted & (inverted &+ 1) == 0 else { return nil }
        return mask.nonzeroBitCount
    }

    private static func isRFC1918(_ addr: UInt32) -> Bool {
        return (addr & 0xFF000000) == 0x0A000000        // 10.0.0.0/8
            || (addr & 0xFFF00000) == 0xAC100000        // 172.16.0.0/12
            || (addr & 0xFFFF0000) == 0xC0A80000        // 192.168.0.0/16
    }

    /// RFC1918, plus CGNAT shared address space — sweepable
    /// only because the caller restricts entries to en0
    /// (Wi-Fi), so a 100.64/10 address here is the LAN, not
    /// the carrier's or a VPN's.
    private static func isSweepableLANAddress(_ addr: UInt32) -> Bool {
        return isRFC1918(addr)
            || (addr & 0xFFC00000) == 0x64400000        // 100.64.0.0/10
    }

    private static func ipString(_ value: UInt32) -> String {
        return "\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }

    // MARK: - TCP probe

    /// Fast non-blocking connect with a short timeout: true only if
    /// something accepts TCP connections on the GameStream port.
    private static func isGameStreamPortOpen(_ address: String, port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        // If making the socket non-blocking fails, bail out: a failed
        // F_SETFL would silently turn the probe into a blocking
        // connect with no timeout bound at all.
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { return false }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult == 0 {
            return true
        }
        // errno is only meaningful read immediately after the call.
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd()
        pfd.fd = fd
        pfd.events = Int16(POLLOUT)
        // GP v2.5 (A-59): absolute deadline — an EINTR retry re-arms
        // only the time REMAINING to the deadline, so interruptions
        // can no longer stretch one probe to ~3x the timeout.
        let deadline = Date().addingTimeInterval(Double(probeTimeoutMs) / 1000.0)
        var ready: Int32 = -1
        while ready < 0 {
            let remainingMs = Int32(deadline.timeIntervalSinceNow * 1000)
            if remainingMs <= 0 { break }
            ready = poll(&pfd, 1, remainingMs)
            if ready < 0 && errno != EINTR {
                break // A real poll error, not an interruption.
            }
        }
        guard ready > 0, pfd.revents & Int16(POLLOUT) != 0 else { return false }

        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { return false }
        return error == 0
    }
}
