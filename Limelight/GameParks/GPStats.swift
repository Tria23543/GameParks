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
        return key.hasPrefix("v2|") ? key : "v2|" + key + "|" + appName
    }

    /// Keys are stored truncated to 256 characters (a long
    /// app name pushes the full v2 key past that), so a
    /// lookup must truncate the same way — looking up the
    /// full key missed every such game and reported
    /// 0 / "Never" for playtime that was recorded.
    static func storedKey(forLookupKey key: String) -> String {
        return String(key.prefix(256))
    }

    @objc static let shared = GPStats()

    private let storageKey = "GPSessionsV2"
    private let activeSessionKey = "GPActiveSessionV1"
    private let aggregatesKey = "GPLifetimeAggregatesV1"
    private var records: [GPSessionRecord] = []

    private var activeKey: String?
    private var activeName: String?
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

    private override init() {
        records = Self.load()
        super.init()
        loadAggregates()
        reconcilePersistedActiveSession()
        NotificationCenter.default.addObserver(self, selector: #selector(appWillResignActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    // MARK: - Recording

    func beginSession(appKey: String, appName: String, bitrateKbps: Int) {
        discardPendingSession()
        // A-42: never silently overwrite a session in progress.
        if hasActiveSession {
            endSession()
        }
        activeKey = appKey
        activeName = appName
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

    @objc var hasActiveSession: Bool { activeStart != nil }

    /// Round-30: stage a session at launch. Nothing counts
    /// until confirmPendingSession() — the stream screen
    /// calls it from connectionStarted (first video is on
    /// its way), so negotiation/failure time never counts.
    @objc func beginPendingSession(appKey: String, appName: String, bitrateKbps: Int) {
        if hasActiveSession {
            endSession()
        }
        pendingKey = appKey
        pendingName = appName
        pendingBitrateKbps = Self.clampBitrate(bitrateKbps)
    }

    @objc var hasPendingSession: Bool { pendingKey != nil }

    /// The stream connected: the pending session becomes a
    /// real one, starting now. Idempotent — a restart swap
    /// reconnecting must not reset a running session.
    @objc func confirmPendingSession() {
        guard !hasActiveSession,
              let key = pendingKey, let name = pendingName else { return }
        let bitrate = pendingBitrateKbps
        pendingKey = nil
        pendingName = nil
        beginSession(appKey: key, appName: name, bitrateKbps: bitrate)
    }

    /// The stream never connected (or ended before it did):
    /// drop the pending session with no record at all.
    /// Safe to call when a confirmed session is running —
    /// it only ever clears the pending slot.
    @objc func discardPendingSession() {
        pendingKey = nil
        pendingName = nil
    }

    /// Review-7: a stream-panel Apply & restart can change the
    /// bitrate mid-session; the session previously kept the
    /// launch bitrate for its whole duration, so the data
    /// estimate was wrong after any bitrate change. Close the
    /// elapsed stretch as a segment at the old bitrate (not a
    /// new session) and continue at the new one.
    @objc func updateActiveBitrate(_ bitrateKbps: Int) {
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
                                         countsAsSession: !activeSessionRecorded))
            activeSessionRecorded = true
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
        // Round-30: ending with only a pending session means
        // it never connected — discard, record nothing.
        discardPendingSession()
        guard let key = activeKey, let name = activeName, let start = activeStart else {
            return
        }
        let duration = currentAccumulatedDuration()
        let bitrate = activeBitrateKbps
        let countsAsSession = !activeSessionRecorded
        activeSessionRecorded = false
        activeKey = nil
        activeName = nil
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
                                     countsAsSession: countsAsSession),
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
        let record = GPSessionRecord(
            // Stored keys are always the name-bearing v2
            // format, whatever format the caller (or a
            // reconciled persisted session) handed in.
            appKey: String(Self.migratedAppKey(rawRecord.appKey,
                                               appName: rawRecord.appName).prefix(256)),
            appName: String(rawRecord.appName.prefix(256)),
            start: rawRecord.start,
            duration: Self.clampDuration(rawRecord.duration),
            bitrateKbps: Self.clampBitrate(rawRecord.bitrateKbps),
            countsAsSession: rawRecord.countsAsSession)
        guard record.duration > 0, !record.appKey.isEmpty else {
            if clearingActiveSession {
                UserDefaults.standard.removeObject(forKey: activeSessionKey)
            }
            return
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
                UserDefaults.standard.synchronize()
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
        UserDefaults.standard.synchronize()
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
    private func persistActiveSession() {
        guard let key = activeKey, let name = activeName, let start = activeStart else { return }
        let dict: [String: Any] = ["key": key, "name": name,
                                   "start": start.timeIntervalSince1970,
                                   "heartbeat": Date().timeIntervalSince1970,
                                   "accumulated": currentAccumulatedDuration(),
                                   "recorded": activeSessionRecorded,
                                   "bitrate": activeBitrateKbps]
        UserDefaults.standard.set(dict, forKey: activeSessionKey)
        UserDefaults.standard.synchronize()
    }

    private func startHeartbeat() {
        stopHeartbeat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self = self, self.hasActiveSession else { return }
            self.persistActiveSession()
        }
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
        appendRecord(GPSessionRecord(appKey: key, appName: name,
                                     start: Date(timeIntervalSince1970: startTs),
                                     duration: duration, bitrateKbps: bitrate,
                                     countsAsSession: !(dict["recorded"] as? Bool ?? false)),
                     clearingActiveSession: true)
    }

    // MARK: - Aggregates

    /// Lifetime playtime (A-46): never reduced by pruning.
    var totalSeconds: TimeInterval {
        lifetimeSeconds
    }

    /// Lifetime session count (A-46): never reduced by pruning.
    var sessionCount: Int {
        lifetimeSessions
    }

    /// Estimated from each session's duration × its bitrate,
    /// accumulated into the lifetime aggregates (A-46) so pruning
    /// the record list never shrinks it.
    var totalStreamedGB: Double {
        return lifetimeStreamedBits / 8.0 / 1_000_000_000.0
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
    /// never double-count against it.
    func seconds(forAppKey key: String) -> TimeInterval {
        let storedKey = Self.storedKey(forLookupKey: key)
        if let aggregated = lifetimePerGame[storedKey]?.seconds {
            return aggregated
        }
        return Self.clampAggregateSeconds(
            records.filter { $0.appKey == storedKey }
                .reduce(0) { $0 + $1.duration })
    }

    func lastPlayed(forAppKey key: String) -> Date? {
        let storedKey = Self.storedKey(forLookupKey: key)
        // C-21: read the pruning-proof lifetime aggregate first.
        if let aggregated = lifetimePerGame[storedKey]?.lastPlayed {
            return aggregated
        }
        // Fall back to the records only for data the aggregates
        // predate (an aggregate entry with no last-played date).
        // A-45: when the most recent session *ended*, not started.
        // D-27: fold max over session ends directly, matching
        // appendRecord's convention.
        return records.filter({ $0.appKey == storedKey })
            .map { $0.start.addingTimeInterval($0.duration) }.max()
    }

    /// (appKey, appName, seconds) sorted by playtime, longest first.
    /// A-46: sourced from the lifetime per-game aggregates so the
    /// list survives record pruning like the headline tiles.
    func mostPlayed(limit: Int = 4) -> [(key: String, name: String, seconds: TimeInterval)] {
        return lifetimePerGame
            .map { (key: $0.key, name: $0.value.name, seconds: $0.value.seconds) }
            .sorted { $0.seconds > $1.seconds }
            .prefix(max(limit, 0)) // Review-14 B-F15
            .map { $0 }
    }

    /// Session counts for the current week, Monday first, plus the
    /// week's total — the Stats screen's "This week" chart.
    func thisWeek() -> (days: [Int], total: Int) {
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

    // MARK: - Persistence

    private func loadAggregates() {
        if let dict = UserDefaults.standard.dictionary(forKey: aggregatesKey),
           let seconds = dict["totalSeconds"] as? Double,
           let sessions = dict["totalSessions"] as? Int {
            lifetimeSeconds = Self.clampAggregateSeconds(seconds)
            lifetimeSessions = min(max(sessions, 0), 1_000_000)
            // A-46: streamed-bits / per-game aggregates added later;
            // when an older aggregates record lacks them, seed them
            // from the records still on disk (best available —
            // already-pruned history cannot be recovered).
            if let bits = dict["totalStreamedBits"] as? Double,
               let perGame = dict["perGame"] as? [[String: Any]] {
                lifetimeStreamedBits = (bits.isFinite && bits >= 0)
                    ? min(bits, 1e18) : 0
                lifetimePerGame = [:]
                // C-21: an aggregates record written before the
                // last-played date existed has no "lastPlayed" in
                // its per-game entries — seed those from the
                // records still on disk (assignment into the fresh
                // dictionary, like the other seeds: no double-count
                // on repeated init) and persist them.
                var seededLastPlayed = false
                var migratedKeys = false
                for entry in perGame.prefix(500) { // Review-14 B-F15
                    // Bounded load: a stored key/name far
                    // past any real one (uuid + id + a
                    // 256-capped name) is corrupt — skip it
                    // instead of concatenating/truncating
                    // an unbounded string.
                    if let storedKey = entry["key"] as? String, storedKey.count <= 1024,
                       let name = entry["name"] as? String, name.count <= 1024,
                       let gameSeconds = entry["seconds"] as? Double {
                        // Migrate the per-game key to the
                        // name-bearing format using the name
                        // stored with it; records were
                        // migrated the same way in load(), so
                        // the last-played seeding below
                        // matches on the migrated key.
                        let key = String(Self.migratedAppKey(storedKey,
                                                             appName: name).prefix(256))
                        if key != storedKey {
                            migratedKeys = true
                        }
                        var lastPlayed: Date?
                        if let lastPlayedTs = entry["lastPlayed"] as? Double {
                            lastPlayed = Date(timeIntervalSince1970: lastPlayedTs)
                        } else if let latestEnd = records.filter({ $0.appKey == key })
                            .map({ $0.start.addingTimeInterval($0.duration) }).max() {
                            // D-27: latest session end, as in
                            // appendRecord — not latest start.
                            lastPlayed = latestEnd
                            seededLastPlayed = true
                        }
                        if let ts = lastPlayed?.timeIntervalSince1970,
                           Self.clampTimestamp(ts) == nil {
                            lastPlayed = nil
                        }
                        // A legacy entry and an already-v2
                        // entry for the same game migrate to
                        // the same key: merge, never let the
                        // later one overwrite the earlier
                        // one's seconds or last-played date.
                        var gameEntry = lifetimePerGame[key]
                            ?? (name: String(name.prefix(256)), seconds: 0, lastPlayed: nil)
                        gameEntry.name = String(name.prefix(256))
                        gameEntry.seconds = Self.clampAggregateSeconds(
                            gameEntry.seconds + Self.clampAggregateSeconds(gameSeconds))
                        if let lastPlayed = lastPlayed {
                            gameEntry.lastPlayed = gameEntry.lastPlayed.map {
                                max($0, lastPlayed)
                            } ?? lastPlayed
                        }
                        lifetimePerGame[key] = gameEntry
                    }
                }
                if seededLastPlayed || migratedKeys {
                    saveAggregates()
                }
            } else {
                seedStreamedAndPerGameFromRecords()
                saveAggregates()
            }
        } else {
            // First run with aggregates: seed them from the records
            // on disk so existing history keeps its totals.
            lifetimeSeconds = records.reduce(0) { $0 + $1.duration }
            lifetimeSessions = records.filter { $0.countsAsSession }.count // Review-10 B-L4
            seedStreamedAndPerGameFromRecords()
            saveAggregates()
        }
    }

    private func seedStreamedAndPerGameFromRecords() {
        lifetimeStreamedBits = records.reduce(0.0) { $0 + $1.duration * Double($1.bitrateKbps) * 1000.0 }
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
        UserDefaults.standard.set(["totalSeconds": lifetimeSeconds,
                                   "totalSessions": lifetimeSessions,
                                   "totalStreamedBits": lifetimeStreamedBits,
                                   "perGame": perGame], forKey: aggregatesKey)
        if synchronize {
            UserDefaults.standard.synchronize()
        }
    }

    private static func load() -> [GPSessionRecord] {
        guard var raw = UserDefaults.standard.array(forKey: "GPSessionsV2") as? [[String: Any]] else {
            return []
        }
        // Bounded load: cap the stored list BEFORE the
        // migration pass — it previously walked (and, on
        // any legacy key, rewrote and re-persisted) the
        // whole unbounded array, then kept the OLDEST
        // 500. Keep the most recent 500, matching
        // appendRecord's pruning, and persist the
        // shrink so the store itself is bounded again.
        var bounded = false
        if raw.count > 500 {
            raw = Array(raw.suffix(500))
            bounded = true
        }
        // Migrate legacy (nameless) app keys in place,
        // using each record's stored app name, and persist
        // the rewrite so the stored records themselves
        // carry the v2 format from here on. Entries too
        // malformed to parse are left exactly as found.
        var migrated = false
        for index in raw.indices {
            if let key = raw[index]["key"] as? String, !key.isEmpty, key.count <= 1024,
               let name = raw[index]["name"] as? String, name.count <= 1024 {
                let migratedKey = migratedAppKey(key, appName: name)
                if migratedKey != key {
                    raw[index]["key"] = migratedKey
                    migrated = true
                }
            }
        }
        if migrated || bounded {
            UserDefaults.standard.set(raw, forKey: "GPSessionsV2")
            UserDefaults.standard.synchronize()
        }
        let parsed: [GPSessionRecord] = raw.compactMap { dict in
            guard let key = dict["key"] as? String, key.count <= 1024,
                  let name = dict["name"] as? String, name.count <= 1024,
                  let start = dict["start"] as? Double,
                  let duration = dict["duration"] as? Double,
                  let bitrate = dict["bitrate"] as? Int else {
                return nil
            }
            guard let validStart = clampTimestamp(start), !key.isEmpty else { return nil }
            let validDuration = clampDuration(duration)
            guard validDuration > 0 else { return nil }
            return GPSessionRecord(appKey: String(migratedAppKey(key, appName: name).prefix(256)),
                                   appName: String(name.prefix(256)),
                                   start: Date(timeIntervalSince1970: validStart),
                                   duration: validDuration,
                                   bitrateKbps: clampBitrate(bitrate),
                                   // Legacy records predate the marker: each is a session.
                                   countsAsSession: dict["session"] as? Bool ?? true)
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
        return parsed.filter {
            seen.insert(DedupeKey(appKey: $0.appKey,
                                  start: $0.start.timeIntervalSince1970,
                                  duration: $0.duration,
                                  bitrateKbps: $0.bitrateKbps,
                                  countsAsSession: $0.countsAsSession)).inserted
        }
    }

    private func save(synchronize: Bool = true) {
        let raw: [[String: Any]] = records.map {
            ["key": $0.appKey, "name": $0.appName,
             "start": $0.start.timeIntervalSince1970,
             "duration": $0.duration, "bitrate": $0.bitrateKbps,
             "session": $0.countsAsSession]
        }
        UserDefaults.standard.set(raw, forKey: storageKey)
        if synchronize {
            UserDefaults.standard.synchronize()
        }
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
    formatter.dateFormat = "d MMM yyyy"
    return formatter.string(from: date)
}
