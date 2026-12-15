//
//  GPCatalog.swift
//  GameParks
//
//  Everything GameParks knows about a game beyond what the host
//  reports: which bundled cover it gets, whether it belongs to
//  "Your classics" (her own setup installs) or the big Steam shelf,
//  the source tag and detail line the design shows, and favourites.
//
//  Matching is deliberately conservative and specific-before-broad:
//  a title only earns a cover or a "Your setup" tag when it matches
//  one of Glenda's known games exactly enough that a prefix can't
//  misfire (the v1.2 register recorded "Grand Theft Auto: Vice City"
//  being swallowed by GTA V's prefix — the token rules below exist
//  because of that).
//

import ImageIO
import UIKit

struct GPGameInfo {
    let coverImageName: String?
    let isClassic: Bool
    let sourceTag: String?
    let detailLine: String?
}

enum GPCatalog {

    // MARK: - App identity

    /// The identity favourites and playtime are keyed by.
    /// The app NAME is part of the key, not just host +
    /// app id (the same rule the box-art key already
    /// followed): if Sunshine renumbers its app ids or
    /// reuses an id for a different game, the new game
    /// must not inherit the old one's favourite flag or
    /// playtime. The "v2|" prefix marks the name-bearing
    /// format so stored legacy keys (host|id, no name)
    /// are recognisable for migration — see the
    /// favourites section below and GPStats, whose
    /// records carry the app name alongside the key and
    /// migrate exactly. A legacy key is migrated by
    /// appending "|"+name, which is exactly this format
    /// in every case (id present: v2|host|id|name; id
    /// absent: the legacy key already ended in the name,
    /// so v2|host|name|name).
    static func appKey(host: TemporaryHost, app: TemporaryApp) -> String {
        return "v2|" + legacyAppKey(host: host, app: app) + "|" + (app.name ?? "")
    }

    /// The pre-name key format, kept only so stored
    /// favourites can be recognised and migrated.
    private static func legacyAppKey(host: TemporaryHost, app: TemporaryApp) -> String {
        // Review-4 B-L1: a nil/empty host UUID must not make
        // every such host share one key (favourites/playtime
        // bleeding across PCs) — fall back to the host's
        // name + MAC/address identity.
        let uuid = host.uuid ?? ""
        let hostKey: String
        if !uuid.isEmpty {
            hostKey = uuid
        } else {
            // Review-31: the all-zero MAC is a placeholder
            // with no identity (the same rule the connecting
            // screen and MainFrame already apply) — keying
            // on it merged every such host into one. Treat
            // it as absent and fall back to the address.
            let rawMac = (host.mac ?? "")
                .trimmingCharacters(in: .whitespaces)
            let mac = ["00:00:00:00:00:00", "00-00-00-00-00-00",
                       "000000000000"].contains(rawMac.lowercased())
                ? "" : rawMac
            let address = host.activeAddress ?? host.address ?? host.localAddress ?? ""
            let identity = (host.name ?? "") + "|" + (mac.isEmpty ? address : mac)
            // Review-12 B-L3: with no UUID, name, MAC or address
            // there is nothing stable to key on — key per object
            // rather than merging every such host into one.
            hostKey = identity == "|"
                ? "nouuid:object:\(ObjectIdentifier(host))"
                : "nouuid:" + identity
        }
        let appID = app.id ?? ""
        let appName = app.name ?? ""
        let appKey = !appID.isEmpty ? appID
            : (!appName.isEmpty ? appName : "object:\(ObjectIdentifier(app))")
        return hostKey + "|" + appKey
    }

    /// The host's visible apps, name-sorted — the one list every
    /// screen renders from.
    static func sortedApps(for host: TemporaryHost) -> [TemporaryApp] {
        let apps = host.appList.compactMap { $0 as? TemporaryApp }.filter { !$0.hidden }
        return apps.sorted {
            ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending
        }
    }

    static func isDesktop(_ app: TemporaryApp) -> Bool {
        return normalized(app.name ?? "") == "desktop"
    }

    // MARK: - Classification

    static func info(for app: TemporaryApp) -> GPGameInfo {
        let name = app.name ?? ""
        let norm = normalized(name)
        let tokens = norm.split(separator: " ").map(String.init)

        func hasPhrase(_ phrase: String) -> Bool {
            return (" " + norm + " ").contains(" " + phrase + " ")
        }

        // Desktop is Sunshine's built-in entry, not a game.
        if norm == "desktop" {
            return GPGameInfo(coverImageName: nil, isClassic: false,
                              sourceTag: "Sunshine", detailLine: "Your PC's desktop")
        }

        // --- Your classics (her own setup installs) ---

        // GP v2.6 (B-22): Vice City Stories is a different game —
        // it must not fall into the Vice City rule below; it falls
        // through to the generic GTA branch (no bundled cover).
        if hasPhrase("vice city") && !hasPhrase("vice city stories") {
            return GPGameInfo(coverImageName: "cover_vicecity", isClassic: true,
                              sourceTag: "Your setup", detailLine: "Open world · Rockstar Games")
        }
        // GP v2.6 (A-08/B-23): cover_tombraider is the true 1996
        // cover, so it is restricted to name forms that can only be
        // the 1996 game. Every other classic Tomb Raider keeps its
        // classic flag, tag and developer credit but gets NO bundled
        // cover — the 1996 art on Legend/Anniversary/Underworld was
        // the exact defect A-08 cited. The plain name "Tomb Raider"
        // is ambiguous (the 2013 game carries it too), so it also
        // gets no bundled cover and no developer credit: host art
        // (priority 1) decides what it looks like.
        if norm == "tomb raider 1" || norm == "tomb raider i" || norm == "tomb raider 1996" {
            return GPGameInfo(coverImageName: "cover_tombraider", isClassic: true,
                              sourceTag: "Your setup", detailLine: "Adventure · Core Design")
        }
        if hasPhrase("tomb raider i iii remastered") || hasPhrase("tomb raider iv vi remastered") {
            return GPGameInfo(coverImageName: nil, isClassic: true,
                              sourceTag: "Your setup", detailLine: "Adventure · Core Design")
        }
        // Core Design era classics other than the 1996 original.
        if hasPhrase("tomb raider ii") || hasPhrase("tomb raider iii")
            || hasPhrase("tomb raider the last revelation") || hasPhrase("tomb raider chronicles")
            || hasPhrase("tomb raider the angel of darkness") {
            return GPGameInfo(coverImageName: nil, isClassic: true,
                              sourceTag: "Your setup", detailLine: "Adventure · Core Design")
        }
        // Crystal Dynamics era classics.
        if hasPhrase("tomb raider legend") || hasPhrase("tomb raider anniversary")
            || hasPhrase("tomb raider underworld") {
            return GPGameInfo(coverImageName: nil, isClassic: true,
                              sourceTag: "Your setup", detailLine: "Adventure · Crystal Dynamics")
        }
        if norm == "tomb raider" {
            return GPGameInfo(coverImageName: nil, isClassic: true,
                              sourceTag: "Your setup", detailLine: "Adventure")
        }
        // United Offensive is CoD 1's expansion (Gray Matter), so it
        // shares the first game's cover; CoD 2 does not — it has its
        // own coverless classic branch below.
        if hasPhrase("call of duty united offensive") {
            return GPGameInfo(coverImageName: "cover_cod", isClassic: true,
                              sourceTag: "Your setup", detailLine: "WWII shooter · Gray Matter")
        }
        if norm == "call of duty" || norm == "call of duty 1" || hasPhrase("call of duty 2003") {
            return GPGameInfo(coverImageName: "cover_cod", isClassic: true,
                              sourceTag: "Your setup", detailLine: "WWII shooter · Infinity Ward")
        }
        // GP v2.6 (B-22): CoD 2 is one of her own setup installs, so
        // it shelves with the classics — but it has no bundled cover
        // (A-69: it must not take CoD 1's art).
        if hasPhrase("call of duty 2") || hasPhrase("call of duty ii") {
            return GPGameInfo(coverImageName: nil, isClassic: true,
                              sourceTag: "Your setup", detailLine: "WWII shooter · Infinity Ward")
        }
        // GP v2.6 (B-22): Cricket 07 — her own setup install, with
        // its bundled cover (prepared 600x900 art, cover_cricket07).
        if hasPhrase("cricket 07") || hasPhrase("cricket 2007") {
            return GPGameInfo(coverImageName: "cover_cricket07", isClassic: true,
                              sourceTag: "Your setup", detailLine: "Cricket · EA Sports")
        }
        if hasPhrase("most wanted") && (hasPhrase("need for speed") || hasPhrase("nfs")) {
            // The 2005 cover is earned only by a 2005-era marker in
            // the name ("2005", "Black Edition"): a bare "Most
            // Wanted" is just as likely the 2012 game, so it keeps
            // the classic treatment but gets no bundled cover rather
            // than the wrong game's art.
            if hasPhrase("2005") || hasPhrase("black edition") {
                return GPGameInfo(coverImageName: "cover_nfsmw", isClassic: true,
                                  sourceTag: "Your setup", detailLine: "Racing · Electronic Arts")
            }
            return GPGameInfo(coverImageName: nil, isClassic: true,
                              sourceTag: "Your setup", detailLine: "Racing · Electronic Arts")
        }

        // --- Big games (Steam shelf) ---

        // Exclusions ahead of the GTA V prefix rules: San Andreas
        // and IV must never be read as V (Vice City is already
        // handled by the classics rule above).
        if hasPhrase("san andreas") || tokens == ["grand", "theft", "auto", "iv"]
            || tokens == ["gta", "iv"] || norm == "grand theft auto 4" || norm == "gta4" {
            return GPGameInfo(coverImageName: nil, isClassic: false,
                              sourceTag: "Steam", detailLine: "Open world · Rockstar Games")
        }
        if tokens.starts(with: ["grand", "theft", "auto", "v"]) || tokens.starts(with: ["gta", "v"])
            || norm == "grand theft auto 5" || norm == "gta5" || norm == "gtav"
            || tokens == ["gta", "5"] {
            // GP v2.6 (B-22): tokens == ["gta", "5"] is the spaced
            // "GTA 5" form; it sits after the GTA IV exclusion above,
            // so it cannot swallow IV.
            return GPGameInfo(coverImageName: "cover_gta5", isClassic: false,
                              sourceTag: "Steam", detailLine: "Open world · Rockstar Games")
        }
        if hasPhrase("red dead redemption 2") || hasPhrase("red dead redemption ii") || norm == "rdr2" {
            return GPGameInfo(coverImageName: "cover_rdr2", isClassic: false,
                              sourceTag: "Steam", detailLine: "Western · Rockstar Games")
        }
        if hasPhrase("the last of us part i") || hasPhrase("the last of us part 1") {
            return GPGameInfo(coverImageName: "cover_tlou", isClassic: false,
                              sourceTag: "Steam", detailLine: "Story-driven · Naughty Dog")
        }
        if hasPhrase("mafia") {
            // GP v2.6 (B-36): there is no bundled Mafia cover any
            // more. The shipped cover_mafia was a centre-crop of
            // square Old Country key art that cut the game's own
            // title in half ("MAFI... / ...E OLD COUNT..."), and no
            // sound 600x900 source exists in the prepared set — so
            // per the standing principle the title tile beats
            // mutilated art, for Old Country and every other Mafia
            // title alike (A-07's restriction is preserved: no Mafia
            // title shows another Mafia game's art).
            if hasPhrase("old country") {
                return GPGameInfo(coverImageName: nil, isClassic: false,
                                  sourceTag: "Steam", detailLine: "Crime saga · Hangar 13")
            }
            if hasPhrase("mafia ii") || hasPhrase("mafia 2") {
                return GPGameInfo(coverImageName: nil, isClassic: false,
                                  sourceTag: "Steam", detailLine: "Crime saga · 2K Czech")
            }
            if norm == "mafia" || hasPhrase("city of lost heaven") {
                return GPGameInfo(coverImageName: nil, isClassic: false,
                                  sourceTag: "Steam", detailLine: "Crime saga · Illusion Softworks")
            }
            return GPGameInfo(coverImageName: nil, isClassic: false,
                              sourceTag: "Steam", detailLine: "Crime saga · Hangar 13")
        }
        if hasPhrase("rise of the tomb raider") || hasPhrase("shadow of the tomb raider") {
            return GPGameInfo(coverImageName: nil, isClassic: false,
                              sourceTag: "Steam", detailLine: "Adventure · Crystal Dynamics")
        }
        if hasPhrase("the last of us part ii") || hasPhrase("the last of us part 2") {
            return GPGameInfo(coverImageName: nil, isClassic: false,
                              sourceTag: "Steam", detailLine: "Story-driven · Naughty Dog")
        }
        // Plain / Remastered Last of Us — the same game Part I
        // remakes, so it shares that cover. Ordered after Part II.
        if norm == "the last of us" || hasPhrase("the last of us remastered") {
            return GPGameInfo(coverImageName: "cover_tlou", isClassic: false,
                              sourceTag: "Steam", detailLine: "Story-driven · Naughty Dog")
        }
        if hasPhrase("red dead redemption") {
            return GPGameInfo(coverImageName: nil, isClassic: false,
                              sourceTag: "Steam", detailLine: "Western · Rockstar Games")
        }
        if hasPhrase("grand theft auto") || tokens.first == "gta" {
            return GPGameInfo(coverImageName: nil, isClassic: false,
                              sourceTag: "Steam", detailLine: "Open world · Rockstar Games")
        }
        if hasPhrase("call of duty") {
            return GPGameInfo(coverImageName: nil, isClassic: false,
                              sourceTag: "Steam", detailLine: "Shooter · Activision")
        }
        if hasPhrase("need for speed") || tokens.first == "nfs" {
            return GPGameInfo(coverImageName: nil, isClassic: false,
                              sourceTag: "Steam", detailLine: "Racing · Electronic Arts")
        }

        // Unknown title: a big game with no claims we can't back up.
        return GPGameInfo(coverImageName: nil, isClassic: false,
                          sourceTag: nil, detailLine: nil)
    }

    /// The art a game tile shows, in priority order:
    /// 1. the box art the host itself serves (Sunshine supplies an
    ///    image per application), fetched and disk-cached by
    ///    upstream's AppAssetManager;
    /// 2. a bundled cover matched by the game's name;
    /// 3. nil — the views render their title tile instead.
    /// While host art is still arriving, the bundled cover (or the
    /// tile) is the placeholder.
    /// Review-30: `requestIfMissing: false` is the
    /// visibility-friendly form — offscreen tiles and
    /// screens covered by the stream render the bundled
    /// cover/title tile without queueing a decode, so a
    /// rebuild nobody can see cannot start (or restart)
    /// the decode -> notify -> rebuild cycle. Visible
    /// screens keep the default.
    static func coverImage(for app: TemporaryApp, host: TemporaryHost,
                           requestIfMissing: Bool = true) -> UIImage? {
        if let art = hostBoxArt(for: app, host: host,
                                requestIfMissing: requestIfMissing) {
            return art
        }
        guard let name = info(for: app).coverImageName else { return nil }
        return UIImage(named: name)
    }

    // MARK: - Host box art

    /// Aggregate decoded-art budget. NSCache's
    /// totalCostLimit is advisory — eviction timing and
    /// victim choice are the system's, and the cache may
    /// sit over the limit — so the aggregate is also
    /// enforced explicitly below (boxArtCosts/boxArtOrder):
    /// inserting past the budget evicts least-recently-used
    /// entries, with their date bookkeeping, until the
    /// tracked total is back under it. The NSCache limits
    /// stay as a backstop for memory pressure.
    // Review-30: covers display at ~110 pt (<=330 px at
    // 3x); decoding up to ~10 MP for that made one cover
    // cost up to ~40 MB, so the 48 MB/256 cache evicted
    // constantly and every eviction re-queued a decode on
    // the next rebuild — a self-sustaining cycle. Decode
    // is now capped at 512 px on the long side (~0.7 MB
    // for a 2:3 cover) and the budget holds a large
    // library's worth without squatting on memory the
    // stream needs.
    private static let boxArtMaxPixelSize = 512
    private static let boxArtCacheCostLimit = 24 * 1024 * 1024
    private static let boxArtCacheCountLimit = 96
    private static let boxArtCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = boxArtCacheCostLimit
        cache.countLimit = boxArtCacheCountLimit
        return cache
    }()
    /// Per-entry decoded cost and LRU order (oldest first),
    /// main-thread confined like boxArtRequested. Their sum
    /// is the aggregate the cap is enforced against; an
    /// entry NSCache evicted on its own stays tracked until
    /// a prune drops it — insertBoxArt prunes such dead
    /// entries before evicting anything live, so a stale
    /// tracked total never costs a live cover its place.
    private static var boxArtCosts: [NSString: Int] = [:]
    private static var boxArtOrder: [NSString] = []
    private static var boxArtTotalCost = 0
    /// Bounded decode concurrency: a whole library's
    /// tiles rebuilding at once used to queue one decode
    /// per app on an unbounded concurrent queue, each
    /// holding a downsampled copy (now <=512 px) —
    /// transient memory scaled with the
    /// library size. Four at a time (the same bound the
    /// host-art retrievers run under) caps it; the rest
    /// wait in the queue, still de-duplicated by
    /// boxArtRequested.
    private static let boxArtDecodeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.gameparks.boxart"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        return queue
    }()
    /// Keys whose decode is currently in flight, mapped to
    /// the cache generation that queued them (main-thread
    /// confined: coverImage is only ever called from screen
    /// rebuilds). A key is inserted when its decode starts
    /// and removed when that decode completes, success or
    /// failure. Review-30: the generation lets a memory-
    /// warning clear discard in-flight completions without
    /// their cleanup removing a newer decode's entry.
    private static var boxArtRequested: [NSString: Int] = [:]
    /// Bumped when the cache is cleared (memory warning);
    /// completions from an older generation are dropped
    /// instead of repopulating a cache the system just
    /// asked us to shed.
    private static var boxArtGeneration = 0
    /// Review-30 eviction tombstones: key -> (when evicted,
    /// file date at eviction). An evicted cover is not
    /// re-decoded for a cooldown, however many rebuilds
    /// ask — that re-request was the loop's fuel (decode
    /// -> notify -> every screen rebuilds -> evicted
    /// covers re-request -> decode ...). A changed file
    /// date (host replaced the art) bypasses the cooldown.
    private static var boxArtEvictedAt: [NSString: (Date, Date?)] = [:]
    private static let boxArtEvictionCooldown: TimeInterval = 30
    /// Review-30: decode completions coalesce into one
    /// app-list notification per window instead of one per
    /// cover — a library arriving used to rebuild every
    /// screen once per decoded tile.
    private static var boxArtPendingHosts: [ObjectIdentifier: TemporaryHost] = [:]
    private static var boxArtPendingKeys = Set<String>()
    private static var boxArtNotifyScheduled = false

    /// Lifecycle hooks, registered once on first use:
    /// memory warning sheds the whole decoded cache (the
    /// on-disk art remains; visible covers re-decode at
    /// 512 px on the next rebuild), resign-active suspends
    /// the decode queue so covers never compete with the
    /// stream/background for CPU and memory.
    private static let boxArtLifecycleObservers: [NSObjectProtocol] = {
        let center = NotificationCenter.default
        return [
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                               object: nil, queue: .main) { _ in
                clearBoxArtCache()
            },
            center.addObserver(forName: UIApplication.willResignActiveNotification,
                               object: nil, queue: .main) { _ in
                boxArtDecodeQueue.isSuspended = true
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                               object: nil, queue: .main) { _ in
                boxArtDecodeQueue.isSuspended = false
            },
        ]
    }()

    private static func clearBoxArtCache() {
        boxArtGeneration += 1
        boxArtDecodeQueue.cancelAllOperations()
        boxArtCache.removeAllObjects()
        boxArtCosts.removeAll()
        boxArtOrder.removeAll()
        boxArtTotalCost = 0
        boxArtFileDates.removeAll()
        // Review-31: in-flight keys go too. A decode still
        // QUEUED when cancelAllOperations ran never executes
        // its block, so the main-queue cleanup inside it
        // never fires and its key stranded in
        // boxArtRequested for the life of the process —
        // that cover could never decode again. Clearing is
        // safe: the generation bump above means a stale
        // completion (executing decode, or a cancelled
        // operation's completionBlock) only ever removes an
        // entry stamped with its own generation, never a
        // newer decode's. At worst a cover still decoding
        // is queued once more at 512 px.
        boxArtRequested.removeAll()
        // Tombstones go: after a shed, visible covers may
        // re-decode immediately rather than sitting on
        // placeholders for the cooldown.
        boxArtEvictedAt.removeAll()
        boxArtPendingHosts.removeAll()
        boxArtPendingKeys.removeAll()
    }

    /// Posts one coalesced GPAppListChanged per affected
    /// host after a short window, carrying the decoded
    /// keys in userInfo ("GPBoxArtKeys") so screens can
    /// skip rebuilds that don't touch what they show.
    private static func scheduleBoxArtNotification(host: TemporaryHost, key: NSString) {
        boxArtPendingHosts[ObjectIdentifier(host)] = host
        boxArtPendingKeys.insert(key as String)
        guard !boxArtNotifyScheduled else { return }
        boxArtNotifyScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            boxArtNotifyScheduled = false
            let hosts = Array(boxArtPendingHosts.values)
            let keys = boxArtPendingKeys
            boxArtPendingHosts.removeAll()
            boxArtPendingKeys.removeAll()
            for pendingHost in hosts {
                NotificationCenter.default.post(
                    name: .GPAppListChanged, object: pendingHost,
                    userInfo: ["GPBoxArtKeys": keys])
            }
        }
    }
    /// The on-disk modification date each decoded entry was read
    /// from (main-thread confined, like boxArtRequested). If the
    /// file's date no longer matches, the entry is stale — the
    /// host-side cover was replaced — and is dropped for a re-decode.
    private static var boxArtFileDates: [NSString: Date] = [:]

    /// Prunes the date bookkeeping to entries whose image
    /// is still cached. Dates otherwise outlived every
    /// NSCache eviction, removed host and renamed app,
    /// growing for the life of the process. Called from
    /// decode completions — the only place entries are
    /// added — and only once the dictionary is past a
    /// generous cap, so the common path pays nothing;
    /// entries for live cache images are kept (they are
    /// the bookkeeping, not a leak) and become prunable
    /// when the cache evicts them.
    private static func pruneBoxArtFileDates() {
        guard boxArtFileDates.count > 128
                || boxArtCosts.count > 128 else { return }
        pruneDeadBoxArtEntries()
    }

    /// Drops every piece of bookkeeping (date, cost, LRU
    /// order) for entries NSCache no longer holds, and
    /// recomputes the tracked total from the survivors.
    /// Unconditional — the >128 gate lives in
    /// pruneBoxArtFileDates; insertBoxArt calls this
    /// directly whenever an insert takes the tracked
    /// total/count over budget, before evicting live
    /// entries (see there).
    private static func pruneDeadBoxArtEntries() {
        // Review-31: capture the dates BEFORE filtering —
        // the tombstones below read boxArtFileDates[key]
        // for exactly the entries the filter just removed,
        // so they always recorded a nil file date and the
        // cooldown check (tombstone.1 == fileDate) never
        // matched a real file, defeating the tombstone.
        let datesBeforePrune = boxArtFileDates
        boxArtFileDates = boxArtFileDates.filter {
            boxArtCache.object(forKey: $0.key) != nil
        }
        // Same for the cost/LRU bookkeeping: entries
        // NSCache evicted under memory pressure must not
        // inflate the tracked aggregate (or grow the
        // order list) for the life of the process.
        // Review-30: entries NSCache evicted on its own get
        // tombstones too, or the next rebuild re-decodes
        // them straight back into the same pressure.
        for key in boxArtCosts.keys
        where boxArtCache.object(forKey: key) == nil {
            boxArtEvictedAt[key] = (Date(), datesBeforePrune[key])
        }
        boxArtCosts = boxArtCosts.filter {
            boxArtCache.object(forKey: $0.key) != nil
        }
        boxArtOrder = boxArtOrder.filter { boxArtCosts[$0] != nil }
        boxArtTotalCost = boxArtCosts.values.reduce(0, +)
    }

    /// Drops one entry from the cache and every piece of
    /// bookkeeping bound to it (date, cost, LRU order).
    private static func removeBoxArtEntry(forKey key: NSString) {
        boxArtCache.removeObject(forKey: key)
        boxArtFileDates.removeValue(forKey: key)
        if let cost = boxArtCosts.removeValue(forKey: key) {
            boxArtTotalCost -= cost
        }
        boxArtOrder.removeAll { $0 == key }
    }

    /// Marks a tracked entry most-recently-used. Untracked
    /// entries (cost unknown) are left alone.
    private static func touchBoxArtEntry(forKey key: NSString) {
        guard boxArtCosts[key] != nil else { return }
        boxArtOrder.removeAll { $0 == key }
        boxArtOrder.append(key)
    }

    /// Inserts a decoded image and enforces the aggregate
    /// cap: dead entries (already evicted by NSCache on
    /// its own, still tracked here) are pruned first, and
    /// only if the tracked total is still over budget are
    /// least-recently-used live entries evicted until the
    /// tracked total cost and count are within budget.
    /// Without the prune, a dead entry newer than the
    /// oldest live ones inflated the tracked total and
    /// the eviction loop threw live covers out — forcing
    /// re-decodes — while the dead bookkeeping stayed.
    /// The just-inserted entry is never the victim (it is
    /// newest, and its own cost is decode-capped below the
    /// budget), so a cover cannot evict itself and loop
    /// re-decoding on every rebuild.
    private static func insertBoxArt(_ image: UIImage,
                                     forKey key: NSString,
                                     cost: Int) {
        if let oldCost = boxArtCosts.removeValue(forKey: key) {
            boxArtTotalCost -= oldCost
            boxArtOrder.removeAll { $0 == key }
        }
        boxArtCache.setObject(image, forKey: key, cost: cost)
        boxArtCosts[key] = cost
        boxArtOrder.append(key)
        boxArtTotalCost += cost
        if boxArtTotalCost > boxArtCacheCostLimit
            || boxArtOrder.count > boxArtCacheCountLimit {
            // Prune dead before evicting live: NSCache may
            // already have dropped entries (memory
            // pressure, its own limits — possibly including
            // ones this very insert displaced, or the new
            // entry itself) whose tracked cost/count still
            // counts against the budget above.
            pruneDeadBoxArtEntries()
        }
        while (boxArtTotalCost > boxArtCacheCostLimit
                || boxArtOrder.count > boxArtCacheCountLimit),
              boxArtOrder.count > 1,
              let oldest = boxArtOrder.first, oldest != key {
            // Review-30: tombstone the victim (see
            // boxArtEvictedAt) before dropping its date.
            boxArtEvictedAt[oldest] = (Date(), boxArtFileDates[oldest])
            removeBoxArtEntry(forKey: oldest)
        }
        if boxArtEvictedAt.count > 256 {
            let cutoff = Date().addingTimeInterval(-boxArtEvictionCooldown)
            boxArtEvictedAt = boxArtEvictedAt.filter { $0.value.0 > cutoff }
        }
    }

    /// Pixel size of box art's first image, read from its
    /// header properties — no raster is decoded to learn
    /// it. EXIF orientations 5-8 transpose the image, so
    /// width/height swap to match what the thumbnail
    /// (created with transform) will produce. Falls back
    /// to UIImage's header-derived size for formats whose
    /// properties carry no dimensions; nil when neither
    /// yields a positive size.
    private static func boxArtSourceSize(source: CGImageSource, data: Data) -> CGSize? {
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) {
            let dict = properties as NSDictionary
            if let width = (dict.object(forKey: kCGImagePropertyPixelWidth) as? NSNumber)?.doubleValue,
               let height = (dict.object(forKey: kCGImagePropertyPixelHeight) as? NSNumber)?.doubleValue,
               width > 0, height > 0 {
                let orientation = (dict.object(forKey: kCGImagePropertyOrientation) as? NSNumber)?.intValue ?? 1
                return (5...8).contains(orientation)
                    ? CGSize(width: height, height: width)
                    : CGSize(width: width, height: height)
            }
        }
        guard let image = UIImage(data: data),
              image.size.width > 0, image.size.height > 0 else { return nil }
        return image.size
    }

    /// The decoded host box art for an app, or nil if it isn't
    /// decoded yet. The PNG itself is fetched from the host by
    /// AppAssetManager (driven by GPSessionController after each
    /// app-list load) into the on-disk cache; here it is only read
    /// and decoded — off the main thread, force-decoded, so a
    /// scrolling list never pays the decode cost. When a decode
    /// lands, the normal app-list notification re-renders the
    /// screens and they pick the image up from the memory cache.
    static func hostBoxArt(for app: TemporaryApp, host: TemporaryHost,
                           requestIfMissing: Bool = true) -> UIImage? {
        _ = boxArtLifecycleObservers // register once, lazily
        // GP v2.7 (B-21): the host is explicit, exactly as on the
        // write side — the path and the key's UUID derive from the
        // host the caller is rendering, never from app.host, which
        // may be nil or point at a divergent instance while the
        // missing-art check (which already used the explicit host)
        // sees the file present and never re-triggers.
        // Review-10 B-L2: uuid is nullable in the bridging now.
        // Review-30: no identity, no art — the write side
        // already skips UUID-less hosts (AppAssetManager
        // C-10), but the read key fell back to "" and every
        // UUID-less host collided on the same covers.
        let uuid = host.uuid ?? ""
        guard !uuid.isEmpty, let appID = app.id, !appID.isEmpty
        else { return nil }
        // The app name is part of the key (not just host UUID + app
        // id): if Sunshine renumbers its app ids, a renamed app must
        // not inherit the previous game's decoded cover.
        let key = "\(uuid)/\(appID)/\(app.name ?? "")" as NSString
        let path = AppAssetManager.boxArtPath(for: app, host: host)
        let fileDate = path.flatMap { p in
            (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date
        }
        if let cached = boxArtCache.object(forKey: key) {
            if let recorded = boxArtFileDates[key], let current = fileDate {
                if recorded == current {
                    touchBoxArtEntry(forKey: key)
                    return cached
                }
                // The file changed under the cached image: drop the
                // stale entry and re-decode below.
                removeBoxArtEntry(forKey: key)
            } else if path.map({ FileManager.default.fileExists(atPath: $0) }) ?? false {
                // GP v2.6 (B-11): the entry is cached but has no
                // recorded date, or the file's date cannot be read
                // right now. Dropping it here looped forever (drop ->
                // re-decode -> cached dateless -> drop, posting
                // GPAppListChanged every cycle). Trust it for this
                // generation; a real mtime change is still caught
                // above whenever both dates are readable.
                touchBoxArtEntry(forKey: key)
                return cached
            } else {
                // GP v2.7 (C-06): the trust branch above still
                // requires the file to exist. An unreadable date
                // because the file is GONE (e.g. a B-03 signature-
                // change deletion whose refetch found no art) must
                // not serve the cached image for the rest of the
                // session: drop the entry and its recorded date and
                // return nil — the existence guard below agrees.
                removeBoxArtEntry(forKey: key)
                return nil
            }
        }
        // Review-30: offscreen callers and recently-evicted
        // covers (tombstone, unless the file changed) do
        // not queue a decode.
        if let tombstone = boxArtEvictedAt[key],
           Date().timeIntervalSince(tombstone.0) < boxArtEvictionCooldown,
           tombstone.1 == fileDate {
            return nil
        }
        guard requestIfMissing,
              let path = path,
              FileManager.default.fileExists(atPath: path),
              boxArtRequested[key] == nil else { return nil }
        let generation = boxArtGeneration
        boxArtRequested[key] = generation
        let decodedDate = fileDate
        // Review-31: an explicit operation, so a decode
        // cancelled while still queued (memory-warning
        // clear) gets a completionBlock — its execution
        // block never runs, and without this its
        // boxArtRequested key stranded forever. The
        // completion only clears a key still stamped with
        // this decode's generation, so it can never remove
        // a newer decode's entry; clearBoxArtCache also
        // drops the whole map, making this belt-and-braces
        // for any future cancel path.
        let decodeOperation = BlockOperation {
            var decoded: UIImage?
            var cost = 0
            var decodeFailed = false
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty {
                // Downsample in the decoder, before any
                // full-size raster exists. The old path drew a
                // UIImage(data:) into a B-11-capped context,
                // but drawing first forces ImageIO to decode
                // the source at its natural size — host art
                // dimensions are host-controlled, so a huge
                // cover (or a crafted one) allocated its whole
                // raster, four decodes at a time, before the
                // cap ever applied. A thumbnail capped by
                // max-pixel-size is scaled down as it decodes
                // and never materialises the full raster.
                // ShouldCacheImmediately forces that decode
                // here (GP v2.7 C-04: a header-valid but
                // truncated file must not cache as a lazy,
                // never-decoded image), and a fully
                // transparent cover still succeeds — success
                // is a thumbnail produced, never a non-zero
                // raster scan (GP v2.8 D-04). No thumbnail is
                // a genuine decode failure, handled below.
                if let source = CGImageSourceCreateWithData(data as CFData, nil),
                   CGImageSourceGetCount(source) > 0,
                   let sourceSize = Self.boxArtSourceSize(source: source, data: data) {
                    // Review-30: display-size cap. Covers
                    // render at ~110 pt; the old ~10 MP cap
                    // (with its extreme-aspect clamp, F-02)
                    // let one cover cost ~40 MB and drove
                    // the evict/re-decode cycle. A 512 px
                    // long-side thumbnail preserves aspect
                    // at any source ratio, so the pixel
                    // count is bounded by 512x512 outright.
                    // The retriever still writes original
                    // bytes, so oversize art arrives here
                    // to be capped.
                    let maxPixelSize = min(
                        Self.boxArtMaxPixelSize,
                        max(1, Int(max(sourceSize.width,
                                       sourceSize.height).rounded())))
                    let thumbnailOptions: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        // Apply EXIF orientation in the decoder,
                        // matching the swapped sourceSize the
                        // header reader reports for orientations
                        // 5-8; the result is upright (.up below).
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                        kCGImageSourceShouldCacheImmediately: true,
                    ]
                    if let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                        source, 0, thumbnailOptions as CFDictionary) {
                        decoded = UIImage(cgImage: thumbnail, scale: 1, orientation: .up)
                        cost = thumbnail.width * thumbnail.height * 4
                    } else {
                        decodeFailed = true
                    }
                } else {
                    decodeFailed = true
                }
            } else {
                // GP v2.7 (C-03): the file existed when this decode
                // was queued (the guard above checked), so a failed
                // read or an empty file is a decode failure too —
                // otherwise a 0-byte or unreadable file is never
                // deleted, never re-fetched, and re-decoded on
                // every rebuild as a permanent stuck tile.
                decodeFailed = true
            }
            if decodeFailed {
                // GP v2.6 (B-02): bytes on disk that do not decode
                // as an image are not a cover — delete the file so
                // the next retrieve trigger re-fetches it, instead of
                // every existence check treating it as valid art
                // forever.
                // GP v2.7 (C-07): re-stat before deleting — a
                // refetch may have atomically replaced the file
                // while this decode was queued/running, and deleting
                // then would remove the new good file. Delete only
                // when the file's current date still equals the
                // date captured before the decode.
                let currentDate = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
                if currentDate == decodedDate {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
            DispatchQueue.main.async {
                // The decode is no longer in flight, whatever its
                // outcome: the key leaves the map so a failure can
                // be retried on a rebuild (evictions retry after
                // their tombstone cooldown). Only our own
                // generation's entry is removed.
                if boxArtRequested[key] == generation {
                    boxArtRequested.removeValue(forKey: key)
                }
                // Review-30: a memory-warning clear bumped the
                // generation while this decode ran — drop the
                // result instead of repopulating the shed cache
                // (and don't notify: nothing changed on screen).
                guard generation == boxArtGeneration else { return }
                guard let decoded = decoded else {
                    // No image is cached for this key, so no
                    // date may stay bound to it — a leftover
                    // date from an earlier generation would
                    // be compared against whatever file
                    // lands next.
                    boxArtFileDates.removeValue(forKey: key)
                    if boxArtCache.object(forKey: key) == nil {
                        // No live entry either: its cost/LRU
                        // bookkeeping must not linger in the
                        // tracked aggregate.
                        removeBoxArtEntry(forKey: key)
                    }
                    return
                }
                // GP v2.7 (C-11): record ONLY the date captured
                // before the decode. The v2.6 re-stat fallback bound
                // a newer file's date to these older pixels when
                // decodedDate was nil (file replaced mid-decode),
                // masking the real change from every later rebuild.
                // With no recorded date, the B-11 trust branch
                // serves this entry for the generation and a later
                // readable mtime comparison still re-checks it.
                // A dateless success also drops any date an
                // earlier generation left for this key, for
                // the same C-11 reason.
                if let decodedDate = decodedDate {
                    boxArtFileDates[key] = decodedDate
                } else {
                    boxArtFileDates.removeValue(forKey: key)
                }
                // Insert after recording the date: if the
                // insert's dead-prune finds NSCache did not
                // retain this image, it drops the date with
                // the rest of the entry's bookkeeping instead
                // of leaving a date bound to no image.
                insertBoxArt(decoded, forKey: key, cost: cost)
                pruneBoxArtFileDates()
                // Review-30: coalesced, not one post per cover.
                scheduleBoxArtNotification(host: host, key: key)
            }
        }
        weak var weakDecodeOperation = decodeOperation
        decodeOperation.completionBlock = {
            guard weakDecodeOperation?.isCancelled == true else { return }
            DispatchQueue.main.async {
                if boxArtRequested[key] == generation {
                    boxArtRequested.removeValue(forKey: key)
                }
            }
        }
        boxArtDecodeQueue.addOperation(decodeOperation)
        return nil
    }

    /// Lowercase, punctuation-stripped, whitespace-collapsed name
    /// used by every rule above.
    static func normalized(_ name: String) -> String {
        let lowered = name.lowercased()
        let scalars = lowered.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) {
                return Character(scalar)
            }
            return " "
        }
        return String(scalars).split(separator: " ").joined(separator: " ")
    }

    // MARK: - Favourites

    // Same defaults key and same stored format as before
    // (an array of app-key strings), so existing
    // favourites carry over untouched. What changed is
    // the bookkeeping around it: the stored array is
    // decoded ONCE into a cached set instead of on every
    // check (isFavourite runs per tile per render), the
    // set is capped, and legacy-key migration no longer
    // writes UserDefaults from inside a render — checks
    // are pure lookups against the cache, and migration
    // is batched into one deferred write after the
    // current run-loop turn.
    private static let favouritesKey = "GPFavouriteAppKeys"
    /// Hard bound on stored favourites. Enforced on
    /// every write (toggle or migration flush), never
    /// by evicting the key that write just set or
    /// migrated — see trimFavouriteKeysLocked.
    private static let favouritesCap = 500

    /// Guards every piece of favourites state below.
    /// Checks normally run on the main thread during
    /// render, but the old UserDefaults-backed version
    /// was safe from any thread and this one stays so.
    private static let favouritesLock = NSLock()
    /// Serialises the actual UserDefaults writes (see
    /// persistFavouriteKeys). Never held while taking
    /// favouritesLock in the opposite order: writes are
    /// issued after favouritesLock is released.
    private static let favouritePersistLock = NSLock()
    private static var favouriteKeysLoaded = false
    /// The cached favourites. Loaded once, then kept
    /// current by setFavourite and the migration flush;
    /// nothing else writes the defaults key.
    private static var favouriteKeyCache: Set<String> = []
    /// The same keys oldest-first, mirroring the cache.
    /// Stored order is this order, so the cap evicts
    /// the longest-untouched favourites first; a key
    /// that is set or migrated moves to the newest end.
    /// (Arrays written by the old code were Array(Set)
    /// in arbitrary order — that order is taken as-is
    /// on first load and becomes meaningful from the
    /// first write under this code.)
    private static var favouriteKeyOrder: [String] = []
    /// Legacy keys seen by isFavourite and awaiting
    /// migration, legacy -> name-bearing key, in
    /// first-seen order. Bounded by the cache itself:
    /// only keys already in the cache can be queued.
    private static var pendingFavouriteMigrations: [String: String] = [:]
    private static var pendingFavouriteMigrationOrder: [String] = []
    /// The stored array needs a deferred rewrite even
    /// without a migration: it held duplicates, or more
    /// keys than the cap (accumulated under the old
    /// unbounded code). Set on load, cleared by the
    /// first write that trims/persists the cache.
    private static var pendingFavouriteTrim = false
    /// Favourite keys actually hit by isFavourite while
    /// a trim is pending. The deferred trim preserves
    /// them, so bounding an over-cap store cannot drop
    /// a favourite the current screens are showing just
    /// because it sat at the old end of the stored
    /// array; untouched stale keys go first.
    private static var touchedFavouriteKeys: Set<String> = []
    private static var favouriteFlushScheduled = false
    /// Bumped on every cache mutation that a write must
    /// cover; persistedFavouriteKeysVersion is the
    /// newest version known written. Together they stop
    /// a deferred flush whose snapshot was overtaken by
    /// a toggle from writing its older state back over
    /// the toggle's.
    private static var favouriteKeysVersion = 0
    private static var persistedFavouriteKeysVersion = 0

    static func isFavourite(host: TemporaryHost, app: TemporaryApp) -> Bool {
        let key = appKey(host: host, app: app)
        let legacyKey = legacyAppKey(host: host, app: app)
        favouritesLock.lock()
        loadFavouriteCacheLocked()
        let isKeyFavourite = favouriteKeyCache.contains(key)
        var isLegacyFavourite = favouriteKeyCache.contains(legacyKey)
        if isLegacyFavourite,
           let claimedKey = pendingFavouriteMigrations[legacyKey],
           claimedKey != key {
            // Another app sharing this legacy id already
            // claimed the migration earlier in this batch
            // (first claim wins, as it did when migration
            // was immediate): this app does not inherit
            // the favourite, even though the legacy key
            // is still in the cache until the flush.
            isLegacyFavourite = false
        } else if isLegacyFavourite {
            // Migration is queued, not performed: a
            // stored legacy key (host|id, no app name)
            // for this app will be rewritten to the
            // name-bearing key by the deferred flush, so
            // an existing favourite survives the format
            // change and a later id reuse cannot inherit
            // it. The legacy key carries no name, so the
            // app currently holding that id is the one
            // that claims it — no worse than the bleed
            // the old format already had, and bounded to
            // this one rewrite. Until the flush runs the
            // legacy key itself answers the check, and if
            // the app dies first the legacy key is still
            // stored and simply migrates next launch.
            // A legacy key sitting alongside its migrated
            // key is queued too, so the flush retires it
            // instead of leaving it to claim a later app.
            if pendingFavouriteMigrations[legacyKey] == nil {
                pendingFavouriteMigrationOrder.append(legacyKey)
            }
            pendingFavouriteMigrations[legacyKey] = key
        }
        if pendingFavouriteTrim && (isKeyFavourite || isLegacyFavourite) {
            touchedFavouriteKeys.insert(key)
        }
        let shouldSchedule = claimFavouriteFlushLocked()
        favouritesLock.unlock()
        if shouldSchedule {
            // After the current turn: every legacy key
            // this render pass turns up lands in the same
            // batch and the same single defaults write.
            DispatchQueue.main.async {
                flushPendingFavouriteMigrations()
            }
        }
        return isKeyFavourite || isLegacyFavourite
    }

    static func setFavourite(_ favourite: Bool, host: TemporaryHost, app: TemporaryApp) {
        let key = appKey(host: host, app: app)
        let legacyKey = legacyAppKey(host: host, app: app)
        favouritesLock.lock()
        loadFavouriteCacheLocked()
        // A queued migration for this app is superseded
        // by the toggle either way: favouriting writes
        // the name-bearing key directly, and
        // unfavouriting must not be undone by the flush
        // migrating the legacy key straight back.
        if pendingFavouriteMigrations.removeValue(forKey: legacyKey) != nil {
            pendingFavouriteMigrationOrder.removeAll { $0 == legacyKey }
        }
        let supersededLegacies = pendingFavouriteMigrations
            .filter { $0.value == key }.map { $0.key }
        if !supersededLegacies.isEmpty {
            for legacy in supersededLegacies {
                pendingFavouriteMigrations.removeValue(forKey: legacy)
            }
            let superseded = Set(supersededLegacies)
            pendingFavouriteMigrationOrder.removeAll { superseded.contains($0) }
        }
        // Both formats go, for the same reason as above.
        removeFavouriteKeyLocked(key)
        removeFavouriteKeyLocked(legacyKey)
        if favourite {
            insertFavouriteKeyLocked(key)
        }
        var preserved = touchedFavouriteKeys
        if favourite {
            preserved.insert(key)
        }
        trimFavouriteKeysLocked(preserving: preserved)
        // This write covers any pending trim/dedup too.
        pendingFavouriteTrim = false
        touchedFavouriteKeys.removeAll()
        favouriteKeysVersion += 1
        let snapshot = favouriteKeyOrder
        let version = favouriteKeysVersion
        favouritesLock.unlock()
        // Synchronous, as before: a toggle is durable
        // in defaults before this returns. Only the
        // render-path migration is deferred.
        persistFavouriteKeys(snapshot, version: version)
    }

    /// One-time decode of the stored array into the
    /// cache. Duplicates collapse; an over-cap store is
    /// NOT trimmed here — trimming blind at load could
    /// drop a legacy key before its app is ever checked
    /// and migrated, or a favourite the first screen is
    /// about to show. Instead the trim is deferred to
    /// the flush (or the next toggle), preserving the
    /// keys those paths touch.
    /// Caller must hold favouritesLock.
    private static func loadFavouriteCacheLocked() {
        guard !favouriteKeysLoaded else { return }
        favouriteKeysLoaded = true
        let stored = UserDefaults.standard.stringArray(forKey: favouritesKey) ?? []
        var seen = Set<String>()
        seen.reserveCapacity(min(stored.count, 1024))
        var order: [String] = []
        order.reserveCapacity(min(stored.count, favouritesCap))
        for key in stored where seen.insert(key).inserted {
            order.append(key)
        }
        favouriteKeyOrder = order
        favouriteKeyCache = seen
        if stored.count != order.count || order.count > favouritesCap {
            pendingFavouriteTrim = true
        }
    }

    /// Caller must hold favouritesLock.
    private static func removeFavouriteKeyLocked(_ key: String) {
        guard favouriteKeyCache.remove(key) != nil else { return }
        if let index = favouriteKeyOrder.firstIndex(of: key) {
            favouriteKeyOrder.remove(at: index)
        }
    }

    /// Inserts (or moves) a key to the newest end, so
    /// cap eviction reaches it last.
    /// Caller must hold favouritesLock.
    private static func insertFavouriteKeyLocked(_ key: String) {
        removeFavouriteKeyLocked(key)
        favouriteKeyCache.insert(key)
        favouriteKeyOrder.append(key)
    }

    /// Enforces the cap, evicting oldest-first but
    /// never a preserved key while any unpreserved key
    /// remains — the just-set/migrated key (and any
    /// favourite hit while a trim was pending) survives
    /// its own write. Only if preserved keys alone
    /// exceed the cap are the oldest of those evicted;
    /// just-set/migrated keys sit at the newest end, so
    /// they are the last preserved keys that can go.
    /// Caller must hold favouritesLock.
    private static func trimFavouriteKeysLocked(preserving preserved: Set<String>) {
        guard favouriteKeyOrder.count > favouritesCap else { return }
        var excess = favouriteKeyOrder.count - favouritesCap
        var victims = Set<String>()
        for key in favouriteKeyOrder where excess > 0 && !preserved.contains(key) {
            victims.insert(key)
            excess -= 1
        }
        if excess > 0 {
            for key in favouriteKeyOrder where excess > 0 && preserved.contains(key) {
                victims.insert(key)
                excess -= 1
            }
        }
        favouriteKeyOrder.removeAll { victims.contains($0) }
        favouriteKeyCache.subtract(victims)
    }

    /// Claims the one deferred flush, if there is work
    /// for it and none is already queued. Caller must
    /// hold favouritesLock, and dispatch the flush
    /// after releasing it when this returns true.
    private static func claimFavouriteFlushLocked() -> Bool {
        guard !favouriteFlushScheduled,
              !pendingFavouriteMigrations.isEmpty || pendingFavouriteTrim
        else { return false }
        favouriteFlushScheduled = true
        return true
    }

    /// Applies every queued migration (and any pending
    /// trim/dedup) to the cache and persists the result
    /// in one write. Runs on the main queue, after the
    /// render pass that queued it.
    private static func flushPendingFavouriteMigrations() {
        favouritesLock.lock()
        favouriteFlushScheduled = false
        loadFavouriteCacheLocked()
        let migrationOrder = pendingFavouriteMigrationOrder
        let migrations = pendingFavouriteMigrations
        pendingFavouriteMigrationOrder.removeAll()
        pendingFavouriteMigrations.removeAll()
        var migratedKeys: [String] = []
        for legacyKey in migrationOrder {
            // Skip a legacy key no longer in the cache
            // (a toggle already retired it): migrating
            // it now would resurrect a favourite the
            // user just removed.
            guard let migratedKey = migrations[legacyKey],
                  favouriteKeyCache.contains(legacyKey) else { continue }
            removeFavouriteKeyLocked(legacyKey)
            insertFavouriteKeyLocked(migratedKey)
            migratedKeys.append(migratedKey)
        }
        let shouldPersist = !migratedKeys.isEmpty || pendingFavouriteTrim
        var snapshot: [String] = []
        var version = 0
        if shouldPersist {
            trimFavouriteKeysLocked(
                preserving: Set(migratedKeys).union(touchedFavouriteKeys))
            pendingFavouriteTrim = false
            touchedFavouriteKeys.removeAll()
            favouriteKeysVersion += 1
            snapshot = favouriteKeyOrder
            version = favouriteKeysVersion
        }
        favouritesLock.unlock()
        if shouldPersist {
            persistFavouriteKeys(snapshot, version: version)
        }
    }

    /// Writes one snapshot to defaults, unless a newer
    /// snapshot has already been written (a toggle that
    /// overtook a deferred flush): the newer write
    /// already contains this state, and writing the
    /// older snapshot over it would resurrect whatever
    /// the toggle removed. The persist lock makes the
    /// check-and-write atomic against other writers;
    /// favouritesLock is only taken briefly inside it,
    /// never the other way round.
    private static func persistFavouriteKeys(_ order: [String], version: Int) {
        favouritePersistLock.lock()
        defer { favouritePersistLock.unlock() }
        favouritesLock.lock()
        let superseded = version <= persistedFavouriteKeysVersion
        favouritesLock.unlock()
        guard !superseded else { return }
        UserDefaults.standard.set(order, forKey: favouritesKey)
        favouritesLock.lock()
        persistedFavouriteKeysVersion = max(persistedFavouriteKeysVersion, version)
        favouritesLock.unlock()
    }
}
