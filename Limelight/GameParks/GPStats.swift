//
//  GPStats.swift
//  GameParks
//
//  Local play statistics, counted on this phone: every stream
//  session's app, start, duration and bitrate. Backs the Stats
//  screen and the "Played / Last played" figures on Home and the
//  game page. Stored in UserDefaults; nothing leaves the device.
//
//  The active session is persisted as it runs (A-15): beginSession
//  writes it to UserDefaults and a heartbeat keeps it fresh, so a
//  crash, kill or reboot mid-stream is reconciled on next launch
//  instead of vanishing. Duration is accumulated from the
//  monotonic system-uptime clock and pauses while the app is
//  backgrounded (A-44). Lifetime totals live in their own persisted
//  counters that record pruning never reduces (A-46).
//

import UIKit

struct GPSessionRecord {
    let appKey: String
    let appName: String
    let start: Date
    let duration: TimeInterval
    let bitrateKbps: Int
    /// Review-10 B-L4: a bitrate change splits one session into
    /// several records; exactly one of them (the first) carries
    /// this marker, so session counts (thisWeek, lifetime) count
    /// sessions, not segments. Legacy records have no marker on
    /// disk and load as sessions.
    let countsAsSession: Bool
    /// v2.60 session history: the PC the session ran on and
    /// the stream quality sampled while it ran (5 s samples
    /// from the stream screen, averaged). All optional —
    /// records written before v2.60, and sessions too short
    /// or too broken to sample, simply have none.
    var hostName: String? = nil
    var averageRttMs: Double? = nil
    var averageFps: Double? = nil
    /// Audit R-22: how many samples each average came
    /// from, so merged history weights by sample count
    /// (a paused segment's duration has no samples).
    /// 0 = unknown (older records); history then falls
    /// back to duration weighting.
    var rttSampleCount: Int = 0
    var fpsSampleCount: Int = 0

    /// Estimated streamed data for this record/segment.
    var estimatedBytes: Double {
        duration * Double(bitrateKbps) * 1000.0 / 8.0
    }
}

@objc(GPStats) final class GPStats: NSObject {
    // Review-14 B-F15: corrupt-persistence clamps. NaN/infinite/
    // negative/huge durations, bitrates, timestamps and
    // aggregates reached formatting (Int overflow) and totals.
    static func clampDuration(_ value: Double) -> TimeInterval {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 7 * 24 * 3600)
    }
    static func clampBitrate(_ value: Int) -> Int {
        min(max(value, 1000), 200000)
    }
    static func clampTimestamp(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        let now = Date().timeIntervalSince1970
        guard value >= 1_577_836_800, value <= now + 86_400 else { return nil }
        return value
    }
    /// v2.60: a stored/sampled average outside any real
    /// stream's range is corrupt — drop it, don't render it.
    static func clampSample(_ value: Double?, max: Double) -> Double? {
        guard let value = value, value.isFinite, value > 0, value <= max else {
            return nil
        }
        return value
    }
    static func clampAggregateSeconds(_ value: Double) -> TimeInterval {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 100 * 365.25 * 24 * 3600)
    }

    /// App keys now carry the app name (GPCatalog.appKey:
    /// "v2|host|id|name") so a reused Sunshine app id
    /// cannot inherit another game's playtime. Stored
    /// legacy keys (host|id, no name) migrate by
    /// appending the app name every stats record already
    /// stores alongside its key — exact, unlike
    /// favourites, whose legacy keys carry no name.
    /// Idempotent: a v2 key passes through unchanged.
    static func migratedAppKey(_ key: String, appName: String) -> String {
        let v2 = key.hasPrefix("v2|") ? key : "v2|" + key + "|" + appName
        // Round-32: canonicalise the UUID-less host segment
        // onto the current identity form — the old
        // nouuid:<name>|<MAC or address> component becomes
        // nouuid:mac:<colon MAC> / nouuid:addr:<canonical
        // address> / nouuid:name:<canonical name>, exactly
        // what a lookup for that host builds today, so
        // pre-change UUID-less playtime matches instead of
        // canonicalising to a form no lookup produces. A
        // host GAINING a UUID changes the key wholesale;
        // that alias needs the host and is claimed through
        // the catalog's alias registry (see
        // aliasStoredKeys below).
        return GPAppPrefs.canonicalAppKey(v2)
    }

    /// Round-32: a stored empty/whitespace app name must
    /// not render as a blank most-played row — fall back
    /// to the name segment of the key, then "Game".
    static func displayName(storedName: String, key: String) -> String {
        let trimmed = storedName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let keyName = (key.components(separatedBy: "|").last ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return keyName.isEmpty ? "Game" : keyName
    }

    /// Keys are stored truncated to 256 characters (a long
    /// app name pushes the full v2 key past that), so a
    /// lookup must truncate the same way — looking up the
    /// full key missed every such game and reported
    /// 0 / "Never" for playtime that was recorded.
    static func storedKey(forLookupKey key: String) -> String {
        return String(GPAppPrefs.canonicalAppKey(key).prefix(256))
    }

    /// The stored forms a current key's old-style aliases
    /// may sit under in the records/aggregates: each alias
    /// raw, migrated to the name-bearing format, and
    /// canonicalised — all truncated as stored. The
    /// current key's own stored form is excluded.
    static func aliasStoredKeys(currentKey: String,
                                aliases: [String],
                                appName: String) -> [String] {
        var result: [String] = []
        var seen: Set<String> = [storedKey(forLookupKey: currentKey)]
        for alias in aliases {
            for form in [String(alias.prefix(256)),
                         String(migratedAppKey(alias,
                                               appName: appName)
                             .prefix(256)),
                         storedKey(forLookupKey: alias)]
            where seen.insert(form).inserted {
                result.append(form)
            }
        }
        return result
    }

    @objc static let shared = GPStats()
    /// Audit D-08: all mutable state below is guarded by
    /// this recursive lock (public entry points call
    /// each other: confirm -> begin -> end...).
    private let lock = NSRecursiveLock()

    private let storageKey = "GPSessionsV2"
    private let activeSessionKey = "GPActiveSessionV1"
    private let aggregatesKey = "GPLifetimeAggregatesV1"
    private var records: [GPSessionRecord] = []
    /// Audit D-05: stored record entries that do not
    /// parse, preserved verbatim and written back on
    /// every save instead of being destroyed by it.
    private var preservedRawRecords: [Any] = []
    /// Same for malformed per-game aggregate entries.
    private var preservedPerGameEntries: [Any] = []
    /// Aggregate fields present in the store but
    /// unparseable: their raw values are kept untouched
    /// (never overwritten by a reseed from the pruned
    /// record list); in-memory figures for them are
    /// derived from the records for display only.
    private var blockedAggregateFields: Set<String> = []

    private var activeKey: String?
    private var activeName: String?
    private var activeHostName: String?
    // v2.60: running stream-quality sample totals for the
    // active segment; averaged into the record it closes as.
    private var sampleRttTotal: Double = 0
    private var sampleRttCount: Int = 0
    private var sampleFpsTotal: Double = 0
    private var sampleFpsCount: Int = 0
    private var activeStart: Date?
    private var activeBitrateKbps: Int = 20000
    /// Review-10 B-L4: whether a segment of the active session
    /// has already been recorded carrying the session marker.
    private var activeSessionRecorded = false
    // Round-30: a launched-but-not-yet-connected session.
    // Pending sessions are memory-only: never persisted,
    // never heartbeated, and discarded without a record if
    // the stream never connects — a failed connection must
    // not count as playtime/session/last-played/data.
    private var pendingKey: String?
    private var pendingName: String?
    private var pendingHostName: String?
    private var pendingBitrateKbps: Int = 20000

    // Monotonic accumulation (A-44): banked seconds plus the
    // uptime at which the current un-paused stretch began.
    private var activeAccumulated: TimeInterval = 0
    private var activeStretchStartUptime: TimeInterval?
    private var heartbeatTimer: Timer?

    // Lifetime aggregates (A-46), persisted separately so pruning
    // the record list can never shrink them.
    private var lifetimeSeconds: TimeInterval = 0
    private var lifetimeSessions: Int = 0
    /// A-46: lifetime streamed bits and per-game lifetime seconds,
    /// in the same pruning-proof aggregates — the "Est. streamed
    /// data" tile and the per-game totals must not shrink when the
    /// record list is pruned either.
    private var lifetimeStreamedBits: Double = 0
    /// C-21: the per-game aggregate also carries the game's
    /// last-played date (the end of its most recent session), so
    /// "Last played" survives record pruning like the other
    /// per-game figures instead of reverting to "Never".
    private var lifetimePerGame: [String: (name: String, seconds: TimeInterval, lastPlayed: Date?)] = [:]
    /// Current stored keys with a deferred alias migration
    /// already queued (see scheduleAliasMigration).
    private var pendingAliasMigrations: Set<String> = []
    /// Alias stored forms per current key, cached against
    /// the registered alias list they were derived from —
    /// deriving them canonicalises every alias, and
    /// lookups run per tile per render.
    private var aliasStoredKeyCache: [String: (
        aliases: [String], appName: String, storedKeys: [String])] = [:]

    private override init() {
        let loaded = Self.loadFromDisk()
        records = loaded.records
        preservedRawRecords = loaded.preserved
        super.init()
        loadAggregates()
        reconcilePersistedActiveSession()
        NotificationCenter.default.addObserver(self, selector: #selector(appWillResignActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    // MARK: - Recording

    func beginSession(appKey: String, appName: String, hostName: String? = nil, bitrateKbps: Int) {
        lock.lock(); defer { lock.unlock() }
        // Audit D-17: an empty key/name can never be
        // recorded or looked up; refuse to start.
        guard !appKey.isEmpty else { return }
        discardPendingSession()
        // A-42: never silently overwrite a session in progress.
        if hasActiveSession {
            endSession()
        }
        activeKey = appKey
        activeName = appName
        activeHostName = hostName
        resetSamples()
        activeStart = Date()
        activeBitrateKbps = Self.clampBitrate(bitrateKbps)
        activeSessionRecorded = false
        activeAccumulated = 0
        // Review-23 B5: a stretch only runs while the app
        // is active. Beginning (or bitrate-splitting) a
        // session while backgrounded/inactive started the
        // stretch anyway, so background time counted as
        // playtime until the next resign banked it.
        // appDidBecomeActive starts the stretch then.
        activeStretchStartUptime =
            UIApplication.shared.applicationState == .active
            ? ProcessInfo.processInfo.systemUptime : nil
        persistActiveSession()
        startHeartbeat()
    }

    @objc var hasActiveSession: Bool {
        lock.lock(); defer { lock.unlock() }
        return activeStart != nil
    }

    /// Round-30: stage a session at launch. Nothing counts
    /// until confirmPendingSession() — the stream screen
    /// calls it from connectionStarted (first video is on
    /// its way), so negotiation/failure time never counts.
    @objc func beginPendingSession(appKey: String, appName: String, hostName: String?, bitrateKbps: Int) {
        // Audit L7: main-confined; off-main calls hop.
        if !Thread.isMainThread {
            DispatchQueue.main.async {
                self.beginPendingSession(appKey: appKey, appName: appName,
                                         hostName: hostName, bitrateKbps: bitrateKbps)
            }
            return
        }
        lock.lock(); defer { lock.unlock() }
        if hasActiveSession {
            endSession()
        }
        pendingKey = appKey
        pendingName = appName
        pendingHostName = hostName
        pendingBitrateKbps = Self.clampBitrate(bitrateKbps)
    }

    @objc var hasPendingSession: Bool {
        lock.lock(); defer { lock.unlock() }
        return pendingKey != nil
    }

    /// The stream connected: the pending session becomes a
    /// real one, starting now. Idempotent — a restart swap
    /// reconnecting must not reset a running session.
    @objc func confirmPendingSession() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.confirmPendingSession() }
            return
        }
        lock.lock(); defer { lock.unlock() }
        guard !hasActiveSession,
              let key = pendingKey, let name = pendingName else { return }
        let bitrate = pendingBitrateKbps
        let hostName = pendingHostName
        pendingKey = nil
        pendingName = nil
        pendingHostName = nil
        beginSession(appKey: key, appName: name, hostName: hostName, bitrateKbps: bitrate)
    }

    /// The stream never connected (or ended before it did):
    /// drop the pending session with no record at all.
    /// Safe to call when a confirmed session is running —
    /// it only ever clears the pending slot.
    @objc func discardPendingSession() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.discardPendingSession() }
            return
        }
        lock.lock(); defer { lock.unlock() }
        pendingKey = nil
        pendingName = nil
        pendingHostName = nil
    }

    /// v2.60 session history: one stream-quality sample from
    /// the stream screen (every 5 s while connected). A
    /// negative value means that metric was unavailable for
    /// this sample and is skipped, never averaged in as 0.
    /// Samples with no confirmed session running are dropped,
    /// so a late timer tick after End Stream records nothing.
    @objc(recordStreamSampleRttMs:fps:) func recordStreamSample(rttMs: Double, fps: Double) {
        if !Thread.isMainThread {
            DispatchQueue.main.async {
                self.recordStreamSample(rttMs: rttMs, fps: fps)
            }
            return
        }
        lock.lock(); defer { lock.unlock() }
        guard hasActiveSession else { return }
        if rttMs.isFinite, rttMs >= 0, rttMs <= 10_000 {
            sampleRttTotal += rttMs
            sampleRttCount += 1
        }
        if fps.isFinite, fps > 0, fps <= 480 {
            sampleFpsTotal += fps
            sampleFpsCount += 1
        }
    }

    private func resetSamples() {
        sampleRttTotal = 0
        sampleRttCount = 0
        sampleFpsTotal = 0
        sampleFpsCount = 0
    }

    private var sampledAverageRttMs: Double? {
        sampleRttCount > 0 ? sampleRttTotal / Double(sampleRttCount) : nil
    }

    private var sampledAverageFps: Double? {
        sampleFpsCount > 0 ? sampleFpsTotal / Double(sampleFpsCount) : nil
    }

    /// Review-7: a stream-panel Apply & restart can change the
    /// bitrate mid-session; the session previously kept the
    /// launch bitrate for its whole duration, so the data
    /// estimate was wrong after any bitrate change. Close the
    /// elapsed stretch as a segment at the old bitrate (not a
    /// new session) and continue at the new one.
    @objc func updateActiveBitrate(_ bitrateKbps: Int) {
        lock.lock(); defer { lock.unlock() }
        let newBitrate = Self.clampBitrate(bitrateKbps)
        // Round-30: a bitrate change before connection just
        // re-stages the pending session's bitrate.
        if !hasActiveSession, pendingKey != nil {
            pendingBitrateKbps = newBitrate
            return
        }
        guard let key = activeKey, let name = activeName, let start = activeStart,
              newBitrate != activeBitrateKbps else {
            return
        }
        let duration = currentAccumulatedDuration()
        // Review-12 B-L14: sub-second stretches are real
        // playtime; discarding them lost time at every
        // bitrate change and for short sessions.
        if duration > 0 {
            appendRecord(GPSessionRecord(appKey: key, appName: name, start: start,
                                         duration: duration, bitrateKbps: activeBitrateKbps,
                                         countsAsSession: !activeSessionRecorded,
                                         hostName: activeHostName,
                                         averageRttMs: sampledAverageRttMs,
                                         averageFps: sampledAverageFps,
                                         rttSampleCount: sampleRttCount,
                                         fpsSampleCount: sampleFpsCount))
            activeSessionRecorded = true
            resetSamples()
        }
        activeStart = Date()
        activeBitrateKbps = newBitrate
        activeAccumulated = 0
        // Review-23 B5: same rule as beginSession — a
        // bitrate split while backgrounded must not start
        // a stretch that counts background time.
        activeStretchStartUptime =
            UIApplication.shared.applicationState == .active
            ? ProcessInfo.processInfo.systemUptime : nil
        persistActiveSession()
    }

    @objc func endSession() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.endSession() }
            return
        }
        lock.lock(); defer { lock.unlock() }
        // Round-30: ending with only a pending session means
        // it never connected — discard, record nothing.
        discardPendingSession()
        guard let key = activeKey, let name = activeName, let start = activeStart else {
            return
        }
        let duration = currentAccumulatedDuration()
        let bitrate = activeBitrateKbps
        let countsAsSession = !activeSessionRecorded
        let hostName = activeHostName
        let averageRttMs = sampledAverageRttMs
        let averageFps = sampledAverageFps
        let rttSamples = sampleRttCount
        let fpsSamples = sampleFpsCount
        activeSessionRecorded = false
        activeKey = nil
        activeName = nil
        activeHostName = nil
        resetSamples()
        activeStart = nil
        activeAccumulated = 0
        activeStretchStartUptime = nil
        stopHeartbeat()
        guard duration > 0 else {
            UserDefaults.standard.removeObject(forKey: activeSessionKey)
            return
        }
        // Review-12 B-L14: record + aggregates + active-session
        // removal land in one synchronised batch — a crash
        // between removing the active session and saving the
        // record lost the session; the reverse duplicated it
        // on reconcile.
        appendRecord(GPSessionRecord(appKey: key, appName: name, start: start,
                                     duration: duration, bitrateKbps: bitrate,
                                     countsAsSession: countsAsSession,
                                     hostName: hostName,
                                     averageRttMs: averageRttMs,
                                     averageFps: averageFps,
                                     rttSampleCount: rttSamples,
                                     fpsSampleCount: fpsSamples),
                     clearingActiveSession: true)
    }

    private func currentAccumulatedDuration() -> TimeInterval {
        var total = activeAccumulated
        if let stretchStart = activeStretchStartUptime {
            total += ProcessInfo.processInfo.systemUptime - stretchStart
        }
        return total
    }

    private func appendRecord(_ rawRecord: GPSessionRecord,
                              clearingActiveSession: Bool = false) {
        var record = GPSessionRecord(
            // Stored keys are always the name-bearing v2
            // format, whatever format the caller (or a
            // reconciled persisted session) handed in.
            appKey: String(Self.migratedAppKey(rawRecord.appKey,
                                               appName: rawRecord.appName).prefix(256)),
            appName: String(Self.displayName(
                storedName: rawRecord.appName,
                key: rawRecord.appKey).prefix(256)),
            start: rawRecord.start,
            duration: Self.clampDuration(rawRecord.duration),
            bitrateKbps: Self.clampBitrate(rawRecord.bitrateKbps),
            countsAsSession: rawRecord.countsAsSession,
            hostName: rawRecord.hostName.map { String($0.prefix(256)) },
            averageRttMs: Self.clampSample(rawRecord.averageRttMs, max: 10_000),
            averageFps: Self.clampSample(rawRecord.averageFps, max: 480),
            rttSampleCount: min(max(rawRecord.rttSampleCount, 0), 1_000_000),
            fpsSampleCount: min(max(rawRecord.fpsSampleCount, 0), 1_000_000))
        guard record.duration > 0, !record.appKey.isEmpty else {
            if clearingActiveSession {
                UserDefaults.standard.removeObject(forKey: activeSessionKey)
            }
            return
        }
        // Host-aware alias claim: if this key is an old
        // form of a registered current key (the host has
        // gained a UUID since the session was keyed), or
        // the current key itself with old forms still
        // stored, migrate those forms onto the current key
        // first — the new session then aggregates with the
        // playtime it belongs to instead of beside it.
        if let owner = resolveAliasOwner(storedKey: record.appKey) {
            migrateAliasKeys(currentKey: owner.currentKey,
                             aliasKeys: owner.aliasKeys,
                             appName: owner.appName)
            let ownerStoredKey = Self.storedKey(
                forLookupKey: owner.currentKey)
            if ownerStoredKey != record.appKey {
                record = GPSessionRecord(
                    appKey: ownerStoredKey,
                    appName: record.appName,
                    start: record.start,
                    duration: record.duration,
                    bitrateKbps: record.bitrateKbps,
                    countsAsSession: record.countsAsSession,
                    hostName: record.hostName,
                    averageRttMs: record.averageRttMs,
                    averageFps: record.averageFps,
                    rttSampleCount: record.rttSampleCount,
                    fpsSampleCount: record.fpsSampleCount)
            }
        }
        // Dedupe: an exact repeat (same key, start,
        // duration, bitrate and session marker) is the
        // same session recorded twice — e.g. a crash
        // after the record/aggregates batch persisted
        // but before the active-session removal did, so
        // reconcile replays it on next launch. Two real
        // sessions never share a start instant, and
        // bitrate segments start where the last ended.
        // Skipping here keeps the aggregates from
        // double-counting it too.
        if records.contains(where: {
            $0.appKey == record.appKey && $0.start == record.start
                && $0.duration == record.duration
                && $0.bitrateKbps == record.bitrateKbps
                && $0.countsAsSession == record.countsAsSession
        }) {
            if clearingActiveSession {
                UserDefaults.standard.removeObject(forKey: activeSessionKey)
            }
            return
        }
        records.append(record)
        lifetimeSeconds += record.duration
        if record.countsAsSession {
            lifetimeSessions += 1
        }
        lifetimeStreamedBits += record.duration * Double(record.bitrateKbps) * 1000.0
        var gameEntry = lifetimePerGame[record.appKey] ?? (name: record.appName, seconds: 0, lastPlayed: nil)
        gameEntry.seconds += record.duration
        gameEntry.name = record.appName
        // C-21: session end is when this aggregate's last-played
        // date advances — the session's end (A-45), never backwards.
        let sessionEnd = record.start.addingTimeInterval(record.duration)
        if let existing = gameEntry.lastPlayed {
            gameEntry.lastPlayed = max(existing, sessionEnd)
        } else {
            gameEntry.lastPlayed = sessionEnd
        }
        lifetimePerGame[record.appKey] = gameEntry
        if lifetimePerGame.count > 500 { // Review-14 B-F15 cap
            // Round-31: top-500-by-seconds evicted the game
            // just played whenever it was new/short — its
            // playtime and last-played vanished immediately
            // after the session that created them. Pin the
            // just-recorded game and keep the best 499 others.
            var keep = lifetimePerGame
                .filter { $0.key != record.appKey }
                .sorted { $0.value.seconds > $1.value.seconds }
                .prefix(499)
                .map { ($0.key, $0.value) }
            keep.append((record.appKey, gameEntry))
            lifetimePerGame = Dictionary(uniqueKeysWithValues: keep)
        }
        lifetimeSeconds = Self.clampAggregateSeconds(lifetimeSeconds)
        lifetimeSessions = min(max(lifetimeSessions, 0), 1_000_000)
        if !lifetimeStreamedBits.isFinite || lifetimeStreamedBits < 0 {
            lifetimeStreamedBits = 0
        }
        saveAggregates(synchronize: false)
        // Keep the store bounded and reasonably recent. Pruning
        // touches only the record list, never the aggregates above.
        let cutoff = Date().addingTimeInterval(-180 * 24 * 3600)
        records = records.filter { $0.start > cutoff }
        if records.count > 500 {
            records = Array(records.suffix(500))
        }
        save(synchronize: false)
        if clearingActiveSession {
            UserDefaults.standard.removeObject(forKey: activeSessionKey)
        }
        // Review-12 B-L14: one flush for the whole batch.
    }

    // MARK: - Background pausing (A-44)

    @objc private func appWillResignActive() {
        guard hasActiveSession, let stretchStart = activeStretchStartUptime else { return }
        activeAccumulated += ProcessInfo.processInfo.systemUptime - stretchStart
        activeStretchStartUptime = nil
        persistActiveSession()
    }

    @objc private func appDidBecomeActive() {
        guard hasActiveSession, activeStretchStartUptime == nil else { return }
        activeStretchStartUptime = ProcessInfo.processInfo.systemUptime
    }

    // MARK: - Active-session persistence (A-15)

    /// B-10: the persisted record carries the pause-aware
    /// accumulated duration itself, not just a wall-clock
    /// heartbeat — reconciliation credits `accumulated`, so time
    /// spent backgrounded/locked is never counted. The wall-clock
    /// heartbeat is kept only as a legacy fallback for records
    /// written before `accumulated` existed.
    // Audit M10: heartbeat persists without synchronize()
    // (the 10 s main-thread flush mid-stream); explicit
    // persists (begin/resign/end) still flush. A crash
    // loses at most the last heartbeat interval of the
    // accumulated figure, which reconciliation clamps.
    private func persistActiveSession(flush: Bool = true) {
        guard let key = activeKey, let name = activeName, let start = activeStart else { return }
        var dict: [String: Any] = ["key": key, "name": name,
                                   "start": start.timeIntervalSince1970,
                                   "heartbeat": Date().timeIntervalSince1970,
                                   "accumulated": currentAccumulatedDuration(),
                                   "recorded": activeSessionRecorded,
                                   "bitrate": activeBitrateKbps,
                                   // v2.60: history fields ride the
                                   // heartbeat too, so a crash mid-
                                   // stream reconciles with them.
                                   "rttTotal": sampleRttTotal,
                                   "rttCount": sampleRttCount,
                                   "fpsTotal": sampleFpsTotal,
                                   "fpsCount": sampleFpsCount]
        if let activeHostName = activeHostName {
            dict["host"] = activeHostName
        }
        UserDefaults.standard.set(dict, forKey: activeSessionKey)
        if flush {
            UserDefaults.standard.synchronize()
        }
    }

    private func startHeartbeat() {
        stopHeartbeat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self = self, self.hasActiveSession else { return }
            self.persistActiveSession(flush: false) // Audit M10
        }
        heartbeatTimer?.tolerance = 2 // Audit L1
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    /// A persisted active session at launch means the previous
    /// process died mid-stream: credit it up to its last heartbeat.
    private func reconcilePersistedActiveSession() {
        guard let dict = UserDefaults.standard.dictionary(forKey: activeSessionKey) else { return }
        guard let key = dict["key"] as? String, !key.isEmpty, key.count <= 1024,
              let name = dict["name"] as? String, name.count <= 1024,
              let rawStartTs = dict["start"] as? Double,
              let startTs = Self.clampTimestamp(rawStartTs),
              let heartbeatTs = dict["heartbeat"] as? Double,
              heartbeatTs.isFinite,
              // Audit D-17: a heartbeat from the future
              // (clock change/corruption) must not credit
              // time that has not happened.
              heartbeatTs <= Date().timeIntervalSince1970 + 300,
              heartbeatTs >= startTs - 300,
              let bitrate = dict["bitrate"] as? Int else {
            UserDefaults.standard.removeObject(forKey: activeSessionKey)
            return
        }
        // B-10: credit the pause-aware accumulated duration the
        // heartbeat persisted; wall-clock elapsed is only the
        // fallback for pre-B-10 records that never stored it.
        let duration: TimeInterval
        if let accumulated = dict["accumulated"] as? Double {
            duration = Self.clampDuration(accumulated)
        } else {
            duration = Self.clampDuration(heartbeatTs - startTs)
        }
        guard duration > 0 else {
            UserDefaults.standard.removeObject(forKey: activeSessionKey)
            return
        }
        // Review-12 B-L14: atomic batch (see endSession).
        let rttCount = min(max(dict["rttCount"] as? Int ?? 0, 0), 1_000_000)
        let fpsCount = min(max(dict["fpsCount"] as? Int ?? 0, 0), 1_000_000)
        appendRecord(GPSessionRecord(appKey: key, appName: name,
                                     start: Date(timeIntervalSince1970: startTs),
                                     duration: duration, bitrateKbps: bitrate,
                                     countsAsSession: !(dict["recorded"] as? Bool ?? false),
                                     hostName: (dict["host"] as? String).flatMap {
                                         $0.count <= 1024 ? $0 : nil
                                     },
                                     averageRttMs: rttCount > 0
                                         ? (dict["rttTotal"] as? Double).map { $0 / Double(rttCount) }
                                         : nil,
                                     averageFps: fpsCount > 0
                                         ? (dict["fpsTotal"] as? Double).map { $0 / Double(fpsCount) }
                                         : nil,
                                     rttSampleCount: rttCount,
                                     fpsSampleCount: fpsCount),
                     clearingActiveSession: true)
    }

    /// Audit D-15: an app renamed on the PC keeps its
    /// playtime — records and per-game aggregates move
    /// from the old name-bearing key to the new one.
    func migrateAppKey(from oldKey: String, to newKey: String) {
        lock.lock(); defer { lock.unlock() }
        let oldStored = Self.storedKey(forLookupKey: oldKey)
        let newStored = Self.storedKey(forLookupKey: newKey)
        guard oldStored != newStored else { return }
        var changed = false
        records = records.map { record in
            guard record.appKey == oldStored else { return record }
            changed = true
            return GPSessionRecord(
                appKey: newStored, appName: record.appName,
                start: record.start, duration: record.duration,
                bitrateKbps: record.bitrateKbps,
                countsAsSession: record.countsAsSession,
                hostName: record.hostName,
                averageRttMs: record.averageRttMs,
                averageFps: record.averageFps,
                rttSampleCount: record.rttSampleCount,
                fpsSampleCount: record.fpsSampleCount)
        }
        if let entry = lifetimePerGame[oldStored] {
            lifetimePerGame.removeValue(forKey: oldStored)
            if var existing = lifetimePerGame[newStored] {
                existing.seconds += entry.seconds
                if let last = entry.lastPlayed {
                    existing.lastPlayed = max(
                        existing.lastPlayed ?? last, last)
                }
                lifetimePerGame[newStored] = existing
            } else {
                lifetimePerGame[newStored] = entry
            }
            changed = true
        }
        if changed {
            saveAggregates(synchronize: false)
            save(synchronize: false)
        }
    }

    /// Audit D-07: explicit PC removal forgets its
    /// per-game playtime/history too. Lifetime totals
    /// stay (they are the phone's totals, not the PC's).
    func removeAppKeys(matchingPrefixes prefixes: [String],
                       exactKeys: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        func matches(_ key: String) -> Bool {
            exactKeys.contains(key)
                || exactKeys.contains(
                    Self.storedKey(forLookupKey: key))
                || prefixes.contains { key.hasPrefix($0) }
        }
        let beforeRecords = records.count
        records = records.filter { !matches($0.appKey) }
        let beforeGames = lifetimePerGame.count
        lifetimePerGame = lifetimePerGame.filter {
            !matches($0.key)
        }
        if records.count != beforeRecords
            || lifetimePerGame.count != beforeGames {
            saveAggregates(synchronize: false)
            save(synchronize: false)
        }
    }

    // MARK: - Aggregates

    /// Lifetime playtime (A-46): never reduced by pruning.
    var totalSeconds: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return lifetimeSeconds
    }

    /// Lifetime session count (A-46): never reduced by pruning.
    var sessionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return lifetimeSessions
    }

    /// Estimated from each session's duration × its bitrate,
    /// accumulated into the lifetime aggregates (A-46) so pruning
    /// the record list never shrinks it.
    var totalStreamedGB: Double {
        lock.lock(); defer { lock.unlock() }
        return lifetimeStreamedBits / 8.0 / 1_000_000_000.0
    }

    // MARK: - Host-aware alias claiming

    /// The alias stored keys registered for a current key
    /// (GPCatalog learns them from appKey, the host-aware
    /// call every screen makes before a key-only lookup),
    /// with the app name they were registered under.
    private func registeredAliasKeys(
        forCurrentKey key: String
    ) -> (aliasKeys: [String], appName: String) {
        guard let registered = GPCatalog
            .registeredAppKeyAliases(forCurrentKey: key)
        else { return ([], "") }
        return (aliasStoredKeys(currentKey: key,
                                aliases: registered.aliases,
                                appName: registered.appName),
                registered.appName)
    }

    private func aliasStoredKeys(currentKey: String,
                                 aliases: [String],
                                 appName: String) -> [String] {
        if let cached = aliasStoredKeyCache[currentKey],
           cached.aliases == aliases, cached.appName == appName {
            return cached.storedKeys
        }
        let storedKeys = Self.aliasStoredKeys(currentKey: currentKey,
                                              aliases: aliases,
                                              appName: appName)
        if aliasStoredKeyCache.count > 1000 {
            aliasStoredKeyCache.removeAll()
        }
        aliasStoredKeyCache[currentKey] = (aliases, appName, storedKeys)
        return storedKeys
    }

    /// Queue the one deferred migration of any alias
    /// forms actually stored for this key. Lookups sum
    /// across aliases in the meantime, so the figures are
    /// right before the flush; the flush itself is kept
    /// out of the render path, as favourites keep theirs.
    /// If the app dies first the alias forms are still
    /// stored and simply claim again next launch.
    private func scheduleAliasMigration(currentKey: String,
                                        aliasKeys: [String],
                                        appName: String) {
        guard !aliasKeys.isEmpty else { return }
        let currentStoredKey = Self.storedKey(forLookupKey: currentKey)
        guard !pendingAliasMigrations.contains(currentStoredKey)
        else { return }
        let aliasSet = Set(aliasKeys)
        let present = aliasKeys.contains {
            lifetimePerGame[$0] != nil
        } || records.contains { aliasSet.contains($0.appKey) }
        guard present else { return }
        pendingAliasMigrations.insert(currentStoredKey)
        DispatchQueue.main.async { [weak self] in
            self?.migrateAliasKeys(currentKey: currentKey,
                                   aliasKeys: aliasKeys,
                                   appName: appName)
        }
    }

    /// Merge every stored alias form of a current key into
    /// it: per-game aggregates sum (last-played takes the
    /// latest), records are re-keyed, and both stores are
    /// persisted in one batch. Lifetime totals are
    /// untouched — the playtime was already counted there;
    /// only its per-game attribution moves.
    private func migrateAliasKeys(currentKey: String,
                                  aliasKeys: [String],
                                  appName: String) {
        let currentStoredKey = Self.storedKey(forLookupKey: currentKey)
        pendingAliasMigrations.remove(currentStoredKey)
        let aliasSet = Set(aliasKeys).subtracting([currentStoredKey])
        guard !aliasSet.isEmpty else { return }
        var changed = false
        for aliasKey in aliasKeys where aliasSet.contains(aliasKey) {
            guard let entry = lifetimePerGame
                .removeValue(forKey: aliasKey) else { continue }
            var merged = lifetimePerGame[currentStoredKey]
                ?? (name: entry.name, seconds: 0, lastPlayed: nil)
            merged.seconds = Self.clampAggregateSeconds(
                merged.seconds + entry.seconds)
            if !appName.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty {
                merged.name = String(Self.displayName(
                    storedName: appName, key: currentKey).prefix(256))
            } else if merged.name.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty {
                merged.name = entry.name
            }
            if let lastPlayed = entry.lastPlayed {
                merged.lastPlayed = merged.lastPlayed.map {
                    max($0, lastPlayed)
                } ?? lastPlayed
            }
            lifetimePerGame[currentStoredKey] = merged
            changed = true
        }
        if records.contains(where: { aliasSet.contains($0.appKey) }) {
            records = records.map { record in
                guard aliasSet.contains(record.appKey) else {
                    return record
                }
                return GPSessionRecord(
                    appKey: currentStoredKey,
                    appName: appName.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty
                        ? record.appName
                        : String(Self.displayName(
                            storedName: appName,
                            key: currentKey).prefix(256)),
                    start: record.start,
                    duration: record.duration,
                    bitrateKbps: record.bitrateKbps,
                    countsAsSession: record.countsAsSession,
                    hostName: record.hostName,
                    averageRttMs: record.averageRttMs,
                    averageFps: record.averageFps)
            }
            // Re-keying can surface an exact duplicate (the
            // same session recorded under both forms):
            // first wins, as in load().
            struct DedupeKey: Hashable {
                let appKey: String
                let start: Double
                let duration: Double
                let bitrateKbps: Int
                let countsAsSession: Bool
            }
            var seen = Set<DedupeKey>()
            records = records.filter {
                seen.insert(DedupeKey(
                    appKey: $0.appKey,
                    start: $0.start.timeIntervalSince1970,
                    duration: $0.duration,
                    bitrateKbps: $0.bitrateKbps,
                    countsAsSession: $0.countsAsSession)).inserted
            }
            changed = true
        }
        guard changed else { return }
        saveAggregates(synchronize: false)
        save(synchronize: false)
    }

    /// The registered current key a stored key belongs to
    /// — itself, or an alias form of it — if any screen
    /// has built that key from its host this run.
    private func resolveAliasOwner(
        storedKey: String
    ) -> (currentKey: String, aliasKeys: [String], appName: String)? {
        for set in GPCatalog.registeredAppKeyAliasSets() {
            if Self.storedKey(forLookupKey: set.currentKey)
                == storedKey {
                return (set.currentKey,
                        aliasStoredKeys(currentKey: set.currentKey,
                                        aliases: set.aliases,
                                        appName: set.appName),
                        set.appName)
            }
        }
        for set in GPCatalog.registeredAppKeyAliasSets() {
            let aliasKeys = aliasStoredKeys(
                currentKey: set.currentKey,
                aliases: set.aliases,
                appName: set.appName)
            if aliasKeys.contains(storedKey) {
                return (set.currentKey, aliasKeys, set.appName)
            }
        }
        return nil
    }

    /// A-46: per-game playtime reads the lifetime per-game
    /// aggregates, not the pruned record list.
    /// Round-31: when the aggregate has no entry (evicted
    /// by the cap in an earlier build, or predating the
    /// aggregates), fall back to the records still on
    /// disk — the same fallback lastPlayed already had.
    /// Returning 0 claimed "never played" for a game with
    /// sessions in the record list. The fallback only
    /// fires when the aggregate is absent, so it can
    /// never double-count against it. Round-32: the same
    /// rule runs per alias form and the forms sum, so
    /// playtime stored before the host gained a UUID (or
    /// under an old UUID-less spelling) counts toward the
    /// current key until the deferred migration merges it.
    func seconds(forAppKey key: String) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        let registered = registeredAliasKeys(forCurrentKey: key)
        scheduleAliasMigration(currentKey: key,
                               aliasKeys: registered.aliasKeys,
                               appName: registered.appName)
        var total: TimeInterval = 0
        var recordFallbackKeys = Set<String>()
        for storedKey in [Self.storedKey(forLookupKey: key)]
            + registered.aliasKeys {
            if let aggregated = lifetimePerGame[storedKey]?.seconds {
                total += aggregated
            } else {
                recordFallbackKeys.insert(storedKey)
            }
        }
        if !recordFallbackKeys.isEmpty {
            for record in records
            where recordFallbackKeys.contains(record.appKey) {
                total += record.duration
            }
        }
        return Self.clampAggregateSeconds(total)
    }

    /// Host-aware form: building the key from the host
    /// registers its alias forms, so the lookup claims
    /// playtime stored under any of them.
    func seconds(host: TemporaryHost, app: TemporaryApp) -> TimeInterval {
        return seconds(forAppKey: GPCatalog.appKey(host: host, app: app))
    }

    func lastPlayed(forAppKey key: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        let registered = registeredAliasKeys(forCurrentKey: key)
        scheduleAliasMigration(currentKey: key,
                               aliasKeys: registered.aliasKeys,
                               appName: registered.appName)
        var latest: Date?
        var recordFallbackKeys = Set<String>()
        for storedKey in [Self.storedKey(forLookupKey: key)]
            + registered.aliasKeys {
            // C-21: read the pruning-proof lifetime
            // aggregate first, per alias form.
            if let candidate = lifetimePerGame[storedKey]?.lastPlayed {
                latest = latest.map { max($0, candidate) } ?? candidate
            } else {
                recordFallbackKeys.insert(storedKey)
            }
        }
        if !recordFallbackKeys.isEmpty {
            for record in records
            where recordFallbackKeys.contains(record.appKey) {
                // A-45: when the session ended, not started.
                let candidate = record.start
                    .addingTimeInterval(record.duration)
                latest = latest.map { max($0, candidate) } ?? candidate
            }
        }
        return latest
    }

    /// Host-aware form, as seconds(host:app:).
    func lastPlayed(host: TemporaryHost, app: TemporaryApp) -> Date? {
        return lastPlayed(forAppKey: GPCatalog.appKey(host: host,
                                                      app: app))
    }

    /// (appKey, appName, seconds) sorted by playtime, longest first.
    /// A-46: sourced from the lifetime per-game aggregates so the
    /// list survives record pruning like the headline tiles.
    func mostPlayed(limit: Int = 4) -> [(key: String, name: String, seconds: TimeInterval)] {
        lock.lock(); defer { lock.unlock() }
        // Round-32: the records fallback seconds()/
        // lastPlayed() already had — a game whose aggregate
        // was evicted (or predates aggregates) vanished
        // from Most played while its sessions were still
        // on disk. Aggregate entries win where present
        // (never double-counted); record-only games sum
        // their records. Alias forms fold onto their
        // registered current key, so a game stored under
        // both its UUID-less and UUID forms is one row
        // with the summed playtime, not two.
        var ownerByAlias: [String: String] = [:]
        var appNameByOwner: [String: String] = [:]
        for set in GPCatalog.registeredAppKeyAliasSets() {
            let owner = Self.storedKey(forLookupKey: set.currentKey)
            appNameByOwner[owner] = set.appName
            let aliasKeys = aliasStoredKeys(
                currentKey: set.currentKey,
                aliases: set.aliases,
                appName: set.appName)
            scheduleAliasMigration(currentKey: set.currentKey,
                                   aliasKeys: aliasKeys,
                                   appName: set.appName)
            for aliasKey in aliasKeys where ownerByAlias[aliasKey] == nil {
                ownerByAlias[aliasKey] = owner
            }
        }
        func ownerKey(_ key: String) -> String {
            return ownerByAlias[key] ?? key
        }
        var entries: [String: (name: String, seconds: TimeInterval)] = [:]
        for (key, value) in lifetimePerGame {
            let owner = ownerKey(key)
            var entry = entries[owner]
                ?? (name: Self.displayName(storedName: value.name,
                                           key: key),
                    seconds: 0)
            entry.seconds = Self.clampAggregateSeconds(
                entry.seconds + value.seconds)
            // The current app name wins over an alias
            // entry's stored name.
            if let appName = appNameByOwner[owner],
               !appName.trimmingCharacters(
                   in: .whitespacesAndNewlines).isEmpty {
                entry.name = Self.displayName(storedName: appName,
                                              key: owner)
            } else if key == owner {
                entry.name = Self.displayName(storedName: value.name,
                                              key: key)
            }
            entries[owner] = entry
        }
        var recordSums: [String: (name: String, seconds: TimeInterval,
                                  latest: Date)] = [:]
        for record in records where lifetimePerGame[record.appKey] == nil {
            let owner = ownerKey(record.appKey)
            var entry = recordSums[owner]
                ?? (name: record.appName, seconds: 0, latest: record.start)
            entry.seconds += record.duration
            if record.start >= entry.latest {
                entry.latest = record.start
                entry.name = record.appName
            }
            recordSums[owner] = entry
        }
        for (owner, value) in recordSums {
            var entry = entries[owner]
                ?? (name: Self.displayName(storedName: value.name,
                                           key: owner),
                    seconds: 0)
            entry.seconds = Self.clampAggregateSeconds(
                entry.seconds + value.seconds)
            if let appName = appNameByOwner[owner],
               !appName.trimmingCharacters(
                   in: .whitespacesAndNewlines).isEmpty {
                entry.name = Self.displayName(storedName: appName,
                                              key: owner)
            }
            entries[owner] = entry
        }
        typealias MostPlayedEntry = (key: String, name: String,
                                     seconds: TimeInterval)
        var ranked: [MostPlayedEntry] = entries.map {
            (key: $0.key, name: $0.value.name, seconds: $0.value.seconds)
        }
        ranked = ranked.filter { $0.seconds > 0 }
        ranked.sort { (a: MostPlayedEntry, b: MostPlayedEntry) -> Bool in
            if a.seconds != b.seconds { return a.seconds > b.seconds }
            return a.name.localizedCaseInsensitiveCompare(b.name)
                == .orderedAscending
        }
        return Array(ranked.prefix(max(limit, 0))) // Review-14 B-F15
    }

    /// Session counts for the current week, Monday first, plus the
    /// week's total — the Stats screen's "This week" chart.
    func thisWeek() -> (days: [Int], total: Int) {
        lock.lock(); defer { lock.unlock() }
        var calendar = Calendar.current
        calendar.firstWeekday = 2 // Monday
        guard let weekStart = calendar.dateInterval(of: .weekOfYear, for: Date())?.start else {
            return ([0, 0, 0, 0, 0, 0, 0], 0)
        }
        var days = [Int](repeating: 0, count: 7)
        var total = 0
        // Review-10 B-L4: sessions only, not bitrate segments.
        for record in records where record.countsAsSession {
            let dayIndex = calendar.dateComponents([.day], from: weekStart, to: record.start).day ?? -1
            if dayIndex >= 0 && dayIndex < 7 {
                days[dayIndex] += 1
                total += 1
            }
        }
        return (days, total)
    }

    // MARK: - Session history (v2.60)

    /// One entry per stream session for the Stats history
    /// list, newest first, capped. Bitrate-change segments
    /// merge back into the session they split from: duration
    /// and estimated data sum, RTT/FPS average weighted by
    /// segment duration. (The merged record's bitrate is the
    /// duration-weighted mean, so estimatedBytes stays exact.)
    /// Bounded by the record store itself (500 records /
    /// 180 days) — older sessions live on only in the
    /// lifetime aggregates.
    func sessionHistory(limit: Int = 100) -> [GPSessionRecord] {
        lock.lock(); defer { lock.unlock() }
        var merged: [GPSessionRecord] = []
        for record in records.sorted(by: { $0.start < $1.start }) {
            if record.countsAsSession || merged.isEmpty
                || merged[merged.count - 1].appKey != record.appKey {
                merged.append(record)
                continue
            }
            let entry = merged.removeLast()
            let totalDuration = entry.duration + record.duration
            // Audit R-22: weight by sample count when
            // both segments recorded one; duration is
            // only the fallback for older records (a
            // paused stretch inflates duration with no
            // samples behind it).
            func weighted(_ a: Double?, _ b: Double?,
                          _ aCount: Int, _ bCount: Int) -> Double? {
                switch (a, b) {
                case let (a?, b?):
                    if aCount > 0, bCount > 0 {
                        return (a * Double(aCount)
                            + b * Double(bCount))
                            / Double(aCount + bCount)
                    }
                    return (a * entry.duration + b * record.duration) / totalDuration
                case let (a?, nil): return a
                case let (nil, b?): return b
                case (nil, nil): return nil
                }
            }
            merged.append(GPSessionRecord(
                appKey: entry.appKey, appName: entry.appName,
                start: entry.start, duration: totalDuration,
                bitrateKbps: Int(((Double(entry.bitrateKbps) * entry.duration
                    + Double(record.bitrateKbps) * record.duration)
                    / totalDuration).rounded()),
                countsAsSession: true,
                hostName: entry.hostName ?? record.hostName,
                averageRttMs: weighted(
                    entry.averageRttMs, record.averageRttMs,
                    entry.rttSampleCount, record.rttSampleCount),
                averageFps: weighted(
                    entry.averageFps, record.averageFps,
                    entry.fpsSampleCount, record.fpsSampleCount),
                rttSampleCount: entry.rttSampleCount
                    + record.rttSampleCount,
                fpsSampleCount: entry.fpsSampleCount
                    + record.fpsSampleCount))
        }
        return Array(merged.suffix(max(limit, 0)).reversed())
    }

    /// Playtime per calendar day for the last `days` days
    /// (today last), for the Stats graph. Segments count
    /// toward the day they started.
    func playtimeByDay(lastDays days: Int) -> [(date: Date, seconds: TimeInterval)] {
        lock.lock(); defer { lock.unlock() }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let count = min(max(days, 1), 31)
        var result: [(date: Date, seconds: TimeInterval)] = (0..<count).map { offset in
            (date: calendar.date(byAdding: .day, value: offset - (count - 1), to: today) ?? today,
             seconds: 0)
        }
        guard let firstDay = result.first?.date else { return result }
        for record in records where record.start >= firstDay {
            let day = calendar.startOfDay(for: record.start)
            if let index = result.firstIndex(where: { $0.date == day }) {
                result[index].seconds += record.duration
            }
        }
        return result
    }

    // MARK: - Persistence

    private func loadAggregates() {
        // Audit D-05: decode per field, tolerantly. Only a
        // truly absent field is seeded from the records
        // (the A-46 first-run / older-record case); a
        // present-but-unparseable field is blocked — its
        // raw value stays in the store untouched and the
        // in-memory figure is derived from the records
        // for display only, never persisted over it. The
        // old code reseeded lifetime totals from the
        // pruned (<=500 / 180-day) record list and
        // overwrote the aggregates, shrinking them.
        guard let rawObject = UserDefaults.standard
            .object(forKey: aggregatesKey) else {
            // First run with aggregates: seed them from the
            // records on disk so existing history keeps
            // its totals.
            lifetimeSeconds = records.reduce(0) { $0 + $1.duration }
            lifetimeSessions = records.filter { $0.countsAsSession }.count
            seedStreamedBitsFromRecords()
            seedPerGameFromRecords()
            saveAggregates()
            return
        }
        guard let dict = rawObject as? [String: Any] else {
            // Wrong container type: quarantine the original
            // before seeding a fresh record over it.
            GPPersistedValue.quarantineIfMalformed(
                forKey: aggregatesKey, expectingDictionary: true)
            lifetimeSeconds = records.reduce(0) { $0 + $1.duration }
            lifetimeSessions = records.filter { $0.countsAsSession }.count
            seedStreamedBitsFromRecords()
            seedPerGameFromRecords()
            saveAggregates()
            return
        }

        var needsSave = false

        if let value = dict["totalSeconds"] {
            if let seconds = GPPersistedValue.number(value) {
                lifetimeSeconds = Self.clampAggregateSeconds(seconds)
            } else {
                blockedAggregateFields.insert("totalSeconds")
                lifetimeSeconds = records.reduce(0) { $0 + $1.duration }
            }
        } else {
            lifetimeSeconds = records.reduce(0) { $0 + $1.duration }
            needsSave = true
        }

        if let value = dict["totalSessions"] {
            if let sessions = GPPersistedValue.int(value) {
                lifetimeSessions = min(max(sessions, 0), 1_000_000)
            } else {
                blockedAggregateFields.insert("totalSessions")
                lifetimeSessions = records.filter {
                    $0.countsAsSession
                }.count
            }
        } else {
            lifetimeSessions = records.filter { $0.countsAsSession }.count
            needsSave = true
        }

        // A-46: streamed-bits / per-game aggregates added
        // later; when an older aggregates record lacks
        // them, seed them from the records still on disk
        // (best available — already-pruned history cannot
        // be recovered).
        if let value = dict["totalStreamedBits"] {
            if let bits = GPPersistedValue.number(value) {
                lifetimeStreamedBits = bits >= 0 ? min(bits, 1e18) : 0
            } else {
                blockedAggregateFields.insert("totalStreamedBits")
                seedStreamedBitsFromRecords()
            }
        } else {
            seedStreamedBitsFromRecords()
            needsSave = true
        }

        if let value = dict["perGame"] {
            if let perGame = value as? [Any] {
                var seededLastPlayed = false
                var migratedKeys = false
                // Round-32: sort by seconds BEFORE capping —
                // stored order is arbitrary, so a plain
                // prefix kept a random 500. The entry bound
                // is generous (duplicates merge below, then
                // the merged map caps at 500) so a corrupt
                // store cannot make load walk unboundedly.
                // D-05: entries that do not parse are
                // preserved verbatim, not dropped.
                let sortedPerGame = perGame.sorted {
                    (GPPersistedValue.number(
                        ($0 as? [String: Any])?["seconds"]) ?? 0)
                        > (GPPersistedValue.number(
                            ($1 as? [String: Any])?["seconds"]) ?? 0)
                }
                for rawEntry in sortedPerGame.prefix(5000) {
                    guard let entry = rawEntry as? [String: Any],
                          let storedKey = entry["key"] as? String,
                          storedKey.count <= 1024,
                          let name = entry["name"] as? String,
                          name.count <= 1024,
                          let gameSeconds = GPPersistedValue.number(
                            entry["seconds"]) else {
                        if preservedPerGameEntries.count < 500 {
                            preservedPerGameEntries.append(rawEntry)
                        }
                        continue
                    }
                    // Migrate the per-game key to the
                    // name-bearing format using the name
                    // stored with it; records were migrated
                    // the same way in load(), so the
                    // last-played seeding below matches on
                    // the migrated key.
                    let key = String(Self.migratedAppKey(storedKey,
                                                         appName: name).prefix(256))
                    if key != storedKey {
                        migratedKeys = true
                    }
                    var lastPlayed: Date?
                    if let lastPlayedTs = GPPersistedValue.number(
                        entry["lastPlayed"]) {
                        lastPlayed = Date(
                            timeIntervalSince1970: lastPlayedTs)
                    } else if entry["lastPlayed"] == nil,
                              let latestEnd = records.filter({
                                  $0.appKey == key
                              }).map({
                                  $0.start.addingTimeInterval($0.duration)
                              }).max() {
                        // D-27: latest session end, as in
                        // appendRecord — not latest start.
                        // (Only when the field is absent: a
                        // present-but-unparseable date is
                        // preserved via the raw merge only
                        // until this entry is next written,
                        // so it is not silently replaced by a
                        // seeded one here.)
                        lastPlayed = latestEnd
                        seededLastPlayed = true
                    }
                    if let ts = lastPlayed?.timeIntervalSince1970,
                       Self.clampTimestamp(ts) == nil {
                        lastPlayed = nil
                    }
                    // A legacy entry and an already-v2 entry
                    // for the same game migrate to the same
                    // key: merge, never let the later one
                    // overwrite the earlier one's seconds or
                    // last-played date.
                    let display = Self.displayName(
                        storedName: name, key: key)
                    var gameEntry = lifetimePerGame[key]
                        ?? (name: String(display.prefix(256)),
                            seconds: 0, lastPlayed: nil)
                    if !name.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty
                        || gameEntry.name.isEmpty {
                        gameEntry.name = String(display.prefix(256))
                    }
                    gameEntry.seconds = Self.clampAggregateSeconds(
                        gameEntry.seconds
                            + Self.clampAggregateSeconds(gameSeconds))
                    if let lastPlayed = lastPlayed {
                        gameEntry.lastPlayed = gameEntry.lastPlayed.map {
                            max($0, lastPlayed)
                        } ?? lastPlayed
                    }
                    lifetimePerGame[key] = gameEntry
                }
                if perGame.count > 5000 {
                    // Beyond the bounded load: preserve the
                    // tail verbatim rather than dropping it.
                    for rawEntry in sortedPerGame.dropFirst(5000)
                    where preservedPerGameEntries.count < 500 {
                        preservedPerGameEntries.append(rawEntry)
                    }
                }
                if lifetimePerGame.count > 500 {
                    // Round-32: cap AFTER merging, keeping
                    // the most-played — not an arbitrary
                    // dictionary-order prefix.
                    let keep = lifetimePerGame
                        .sorted { $0.value.seconds > $1.value.seconds }
                        .prefix(500)
                    lifetimePerGame = Dictionary(
                        uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
                    migratedKeys = true
                }
                if seededLastPlayed || migratedKeys {
                    needsSave = true
                }
            } else {
                blockedAggregateFields.insert("perGame")
                seedPerGameFromRecords()
            }
        } else {
            seedPerGameFromRecords()
            needsSave = true
        }

        if needsSave {
            saveAggregates()
        }
    }

    private func seedStreamedBitsFromRecords() {
        lifetimeStreamedBits = records.reduce(0.0) { $0 + $1.duration * Double($1.bitrateKbps) * 1000.0 }
    }

    private func seedPerGameFromRecords() {
        lifetimePerGame = [:]
        for record in records {
            var entry = lifetimePerGame[record.appKey] ?? (name: record.appName, seconds: 0, lastPlayed: nil)
            entry.seconds += record.duration
            entry.name = record.appName
            // C-21: seed the last-played date the same way — the
            // end of the game's most recent record on disk.
            let sessionEnd = record.start.addingTimeInterval(record.duration)
            if let existing = entry.lastPlayed {
                entry.lastPlayed = max(existing, sessionEnd)
            } else {
                entry.lastPlayed = sessionEnd
            }
            lifetimePerGame[record.appKey] = entry
        }
    }

    private func saveAggregates(synchronize: Bool = true) {
        let perGame: [[String: Any]] = lifetimePerGame.map { entry in
            var dict: [String: Any] = ["key": entry.key, "name": entry.value.name, "seconds": entry.value.seconds]
            // C-21: persist the last-played date with the other
            // per-game aggregates (omitted only when unknown).
            if let lastPlayed = entry.value.lastPlayed {
                dict["lastPlayed"] = lastPlayed.timeIntervalSince1970
            }
            return dict
        }
        // Audit D-05: merge into the raw record. Blocked
        // (present-but-unparseable) fields and unknown
        // fields keep their stored values verbatim; only
        // parseable/absent fields are written.
        GPPersistedValue.quarantineIfMalformed(
            forKey: aggregatesKey, expectingDictionary: true)
        var raw = GPPersistedValue.rawDictionary(forKey: aggregatesKey)
        if !blockedAggregateFields.contains("totalSeconds") {
            raw["totalSeconds"] = lifetimeSeconds
        }
        if !blockedAggregateFields.contains("totalSessions") {
            raw["totalSessions"] = lifetimeSessions
        }
        if !blockedAggregateFields.contains("totalStreamedBits") {
            raw["totalStreamedBits"] = lifetimeStreamedBits
        }
        if !blockedAggregateFields.contains("perGame") {
            raw["perGame"] = perGame as [Any] + preservedPerGameEntries
        }
        UserDefaults.standard.set(raw, forKey: aggregatesKey)
        _ = synchronize // D-26: no explicit flush
    }

    /// Audit D-05: per-entry tolerant decode. The old
    /// all-or-nothing cast returned [] when the store was
    /// not exactly [[String: Any]], and the next append
    /// overwrote the whole history. Entries that do not
    /// parse are returned as `preserved` and written back
    /// verbatim on every save; a wrong top-level container
    /// is quarantined before anything overwrites it.
    private static func loadFromDisk()
        -> (records: [GPSessionRecord], preserved: [Any]) {
        guard let rawObject = UserDefaults.standard
            .object(forKey: "GPSessionsV2") else {
            return ([], [])
        }
        guard let raw = rawObject as? [Any] else {
            GPPersistedValue.quarantineIfMalformed(
                forKey: "GPSessionsV2", expectingDictionary: false)
            return ([], [])
        }

        var preserved: [Any] = []
        var parsed: [(record: GPSessionRecord, raw: [String: Any])] = []
        var migrated = false
        for rawEntry in raw {
            guard let dict = rawEntry as? [String: Any],
                  let key = dict["key"] as? String, !key.isEmpty,
                  key.count <= 1024,
                  let name = dict["name"] as? String, name.count <= 1024,
                  let start = GPPersistedValue.number(dict["start"]),
                  let validStart = clampTimestamp(start),
                  let duration = GPPersistedValue.number(dict["duration"]),
                  let bitrate = GPPersistedValue.int(dict["bitrate"])
            else {
                if preserved.count < 500 {
                    preserved.append(rawEntry)
                }
                continue
            }
            let validDuration = clampDuration(duration)
            guard validDuration > 0 else {
                if preserved.count < 500 {
                    preserved.append(rawEntry)
                }
                continue
            }
            // Migrate legacy (nameless) app keys using each
            // record's stored app name; the rewrite below
            // persists the v2 format (unknown fields of the
            // raw entry ride along untouched).
            let migratedKey = migratedAppKey(key, appName: name)
            var rawDict = dict
            if migratedKey != key {
                rawDict["key"] = migratedKey
                migrated = true
            }
            parsed.append((
                record: GPSessionRecord(
                    appKey: String(migratedKey.prefix(256)),
                    appName: String(displayName(
                        storedName: name, key: key).prefix(256)),
                    start: Date(timeIntervalSince1970: validStart),
                    duration: validDuration,
                    bitrateKbps: clampBitrate(bitrate),
                    // Legacy records predate the marker: each
                    // is a session.
                    countsAsSession: GPPersistedValue.bool(
                        dict["session"]) ?? true,
                    // v2.60 history fields; absent on every
                    // older record.
                    hostName: (dict["host"] as? String).flatMap {
                        $0.count <= 1024 ? String($0.prefix(256)) : nil
                    },
                    averageRttMs: clampSample(
                        GPPersistedValue.number(dict["rtt"]), max: 10_000),
                    averageFps: clampSample(
                        GPPersistedValue.number(dict["fps"]), max: 480),
                    rttSampleCount: min(max(
                        GPPersistedValue.int(dict["rttSamples"]) ?? 0,
                        0), 1_000_000),
                    fpsSampleCount: min(max(
                        GPPersistedValue.int(dict["fpsSamples"]) ?? 0,
                        0), 1_000_000)),
                raw: rawDict))
        }

        // Bounded load: keep the most recent 500 parseable
        // records, matching appendRecord's pruning, and
        // persist the shrink so the store itself is
        // bounded again. Preserved entries are not shrunk.
        parsed.sort { $0.record.start < $1.record.start }
        var bounded = false
        if parsed.count > 500 {
            parsed = Array(parsed.suffix(500))
            bounded = true
        }
        if migrated || bounded {
            UserDefaults.standard.set(
                parsed.map { $0.raw } as [Any] + preserved,
                forKey: "GPSessionsV2")
        }

        // Dedupe exact repeats already on disk (see
        // appendRecord): first wins, order preserved.
        // Without this a duplicated record double-counts
        // in thisWeek and in aggregate seeding. (Lifetime
        // aggregates already persisted inflated by a past
        // duplicate cannot be un-counted here.)
        struct DedupeKey: Hashable {
            let appKey: String
            let start: Double
            let duration: Double
            let bitrateKbps: Int
            let countsAsSession: Bool
        }
        var seen = Set<DedupeKey>()
        let records = parsed.map { $0.record }.filter {
            seen.insert(DedupeKey(appKey: $0.appKey,
                                  start: $0.start.timeIntervalSince1970,
                                  duration: $0.duration,
                                  bitrateKbps: $0.bitrateKbps,
                                  countsAsSession: $0.countsAsSession)).inserted
        }
        return (records, preserved)
    }

    private func save(synchronize: Bool = true) {
        let raw: [[String: Any]] = records.map { record in
            var dict: [String: Any] = ["key": record.appKey, "name": record.appName,
                                       "start": record.start.timeIntervalSince1970,
                                       "duration": record.duration,
                                       "bitrate": record.bitrateKbps,
                                       "session": record.countsAsSession]
            if let hostName = record.hostName { dict["host"] = hostName }
            if let rtt = record.averageRttMs { dict["rtt"] = rtt }
            if let fps = record.averageFps { dict["fps"] = fps }
            if record.rttSampleCount > 0 {
                dict["rttSamples"] = record.rttSampleCount
            }
            if record.fpsSampleCount > 0 {
                dict["fpsSamples"] = record.fpsSampleCount
            }
            return dict
        }
        // D-05: unparseable entries ride along verbatim.
        GPPersistedValue.quarantineIfMalformed(
            forKey: storageKey, expectingDictionary: false)
        UserDefaults.standard.set(
            raw as [Any] + preservedRawRecords, forKey: storageKey)
        _ = synchronize // D-26: no explicit flush
    }
}

// MARK: - Formatting

/// "12.4 h" / "45 min" / "45 s" / "—" only for zero. (A-75: sub-minute
/// sessions are real playtime and must not render as "no data"; minutes
/// are rounded, not truncated.)
func gpFormatPlaytime(_ rawSeconds: TimeInterval) -> String {
    let seconds = GPStats.clampAggregateSeconds(rawSeconds) // Review-14 B-F15
    if seconds <= 0 {
        return "—"
    }
    if seconds < 60 {
        return "\(Int(seconds)) s"
    }
    let minutes = Int((seconds / 60).rounded())
    if minutes < 60 {
        return "\(minutes) min"
    }
    return String(format: "%.1f h", seconds / 3600.0)
}

/// "Yesterday" / "2 days ago" / "12 Nov" style relative dates.
func gpFormatLastPlayed(_ date: Date?) -> String {
    guard let date = date else { return "Never" }
    let calendar = Calendar.current
    if calendar.isDateInToday(date) {
        return "Today"
    }
    if calendar.isDateInYesterday(date) {
        return "Yesterday"
    }
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                       to: calendar.startOfDay(for: Date())).day ?? 0
    if days > 1 && days < 30 {
        return "\(days) days ago"
    }
    let formatter = DateFormatter()
    formatter.locale = .current // UI-27
    formatter.setLocalizedDateFormatFromTemplate("dMMMyyyy")
    return formatter.string(from: date)
}
