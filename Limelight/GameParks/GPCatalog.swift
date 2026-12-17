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
    /// Review-32: the UUID-less host component changed
    /// shape (see uuidLessHostKey) — stored keys carrying
    /// the old component, in either format, are enumerated
    /// by oldStyleAppKeys and migrated by the favourites
    /// code below, GPAppPrefs and GPStats. That
    /// enumeration runs for UUID hosts too: a host that
    /// has gained a UUID since its keys were stored under
    /// a UUID-less form claims them by its MAC, address
    /// and name instead of orphaning them.
    static func appKey(host: TemporaryHost, app: TemporaryApp) -> String {
        let key = currentAppKey(host: host, app: app)
        registerAppKeyAliases(currentKey: key, host: host, app: app)
        return key
    }

    /// appKey without the alias registration — the pure
    /// form oldStyleAppKeys and the registration itself
    /// use, so neither recurses into the other.
    private static func currentAppKey(host: TemporaryHost,
                                      app: TemporaryApp) -> String {
        return "v2|" + legacyAppKey(host: host, app: app)
            + "|" + (app.name ?? "")
    }

    /// The pre-name key format, kept only so stored
    /// favourites can be recognised and migrated.
    private static func legacyAppKey(host: TemporaryHost, app: TemporaryApp) -> String {
        // Review-4 B-L1: a nil/empty host UUID must not make
        // every such host share one key (favourites/playtime
        // bleeding across PCs) — fall back to a UUID-less
        // identity derived from the host itself.
        let uuid = host.uuid ?? ""
        let hostKey = !uuid.isEmpty ? uuid : uuidLessHostKey(host: host)
        return hostKey + "|" + appKeyComponent(app: app)
    }

    private static func appKeyComponent(app: TemporaryApp) -> String {
        let appID = app.id ?? ""
        let appName = app.name ?? ""
        return !appID.isEmpty ? appID
            : (!appName.isEmpty ? appName : "object:\(ObjectIdentifier(app))")
    }

    // MARK: - Stored-key alias registry

    /// Which old stored forms belong to which current key,
    /// learned from appKey. Favourites and prefs are
    /// host-aware at their call sites and enumerate
    /// oldStyleAppKeys directly, but playtime lookups are
    /// key-only (seconds(forAppKey:)) — the host that could
    /// resolve a pre-UUID or pre-canonical record is gone
    /// by then. appKey is the one host-aware choke point
    /// every screen passes through immediately before such
    /// a lookup, so it records the alias set here for
    /// GPStats to claim against. Bounded, first claim
    /// wins: an alias two current keys both enumerate
    /// (same MAC/name on two sightings) migrates to the
    /// first that claimed it, never to both.
    private struct AppKeyAliasSet {
        var aliases: [String]
        var appName: String
        var fingerprint: String
    }
    private static let appKeyAliasLock = NSLock()
    private static var appKeyAliasSets: [String: AppKeyAliasSet] = [:]
    /// Current keys oldest-first, for the cap below.
    private static var appKeyAliasOrder: [String] = []
    /// Raw alias -> owning current key.
    private static var appKeyAliasOwners: [String: String] = [:]
    private static let appKeyAliasCap = 1000

    private static func registerAppKeyAliases(currentKey: String,
                                              host: TemporaryHost,
                                              app: TemporaryApp) {
        // Everything oldStyleAppKeys reads. Unchanged
        // host/app, unchanged aliases — appKey runs per
        // tile per render, so the common case is this
        // fingerprint check and nothing more.
        let fingerprint = [host.uuid, host.mac, host.address,
                           host.localAddress, host.externalAddress,
                           host.ipv6Address, host.activeAddress,
                           host.name, app.id, app.name]
            .map { $0 ?? "\u{0}" }
            .joined(separator: "\u{1}")
        appKeyAliasLock.lock()
        let unchanged = appKeyAliasSets[currentKey]?.fingerprint
            == fingerprint
        appKeyAliasLock.unlock()
        guard !unchanged else { return }
        let enumerated = oldStyleAppKeys(host: host, app: app)
        appKeyAliasLock.lock()
        defer { appKeyAliasLock.unlock() }
        var set = appKeyAliasSets[currentKey]
            ?? AppKeyAliasSet(aliases: [], appName: app.name ?? "",
                              fingerprint: fingerprint)
        set.appName = app.name ?? ""
        set.fingerprint = fingerprint
        // Union, never replace: a host whose MAC/address
        // changed since the last sighting keeps claiming
        // the forms the earlier sighting enumerated too.
        for alias in enumerated where !set.aliases.contains(alias) {
            if let owner = appKeyAliasOwners[alias],
               owner != currentKey {
                continue // first claim wins
            }
            appKeyAliasOwners[alias] = currentKey
            set.aliases.append(alias)
        }
        if appKeyAliasSets[currentKey] == nil {
            appKeyAliasOrder.append(currentKey)
        } else {
            appKeyAliasOrder.removeAll { $0 == currentKey }
            appKeyAliasOrder.append(currentKey)
        }
        appKeyAliasSets[currentKey] = set
        while appKeyAliasOrder.count > appKeyAliasCap {
            let evicted = appKeyAliasOrder.removeFirst()
            guard let evictedSet = appKeyAliasSets
                .removeValue(forKey: evicted) else { continue }
            for alias in evictedSet.aliases
            where appKeyAliasOwners[alias] == evicted {
                appKeyAliasOwners.removeValue(forKey: alias)
            }
        }
    }

    /// The alias set registered for a current key, if a
    /// screen has built that key from its host this run.
    static func registeredAppKeyAliases(
        forCurrentKey key: String
    ) -> (aliases: [String], appName: String)? {
        appKeyAliasLock.lock()
        defer { appKeyAliasLock.unlock() }
        guard let set = appKeyAliasSets[key] else { return nil }
        return (set.aliases, set.appName)
    }

    /// Every registered alias set, for folding stored
    /// records (most-played) onto their current keys.
    static func registeredAppKeyAliasSets(
    ) -> [(currentKey: String, aliases: [String], appName: String)] {
        appKeyAliasLock.lock()
        defer { appKeyAliasLock.unlock() }
        return appKeyAliasSets.map {
            (currentKey: $0.key, aliases: $0.value.aliases,
             appName: $0.value.appName)
        }
    }

    /// Review-32: UUID-less host identity, most stable
    /// signal first, each used ALONE so the signals that
    /// churn cannot re-key the host:
    /// 1. MAC (canonicalised — see normalizedMAC): stable
    ///    across host renames, address changes and
    ///    active-address route flips. The old key mixed
    ///    the name in and used the raw MAC spelling, so a
    ///    rename or a spelling change (case, separators)
    ///    orphaned every favourite/playtime record.
    /// 2. Address (no usable MAC): the stored address
    ///    fields in stability order, activeAddress LAST —
    ///    it is route-derived and flips between local /
    ///    external / IPv6 forms, and the old key preferred
    ///    it, so the same PC keyed differently per route.
    ///    The name is left out so a rename alone cannot
    ///    re-key; an address change still does (nothing
    ///    stabler exists without a MAC — keying on the
    ///    name alone would merge distinct same-named PCs).
    /// 3. Name alone (no MAC, no address), normalised for
    ///    case/whitespace.
    /// 4. Per-object, when there is nothing at all
    ///    (Review-12 B-L3: never merge such hosts).
    private static func uuidLessHostKey(host: TemporaryHost) -> String {
        if let mac = normalizedMAC(host.mac) {
            return "nouuid:mac:" + mac
        }
        for candidate in [host.address, host.localAddress,
                          host.externalAddress, host.ipv6Address,
                          host.activeAddress] {
            if let address = normalizedAddress(candidate) {
                return "nouuid:addr:" + address
            }
        }
        let name = gpCanonicalHostName(host.name)
        if !name.isEmpty {
            return "nouuid:name:" + name
        }
        return "nouuid:object:\(ObjectIdentifier(host))"
    }

    /// Canonical "aa:bb:cc:dd:ee:ff" form of a usable
    /// unicast MAC, or nil. Delegates to the one strict
    /// canonicalisation (gpCanonicalMAC): exactly two hex
    /// digits per colon/hyphen group with a single
    /// separator kind, exactly four per Cisco group, or
    /// bare hex — single-digit and mixed-separator
    /// spellings are rejected here and recognised only
    /// when claiming old stored keys. All-zero, broadcast
    /// and multicast addresses are not identities.
    private static func normalizedMAC(_ raw: String?) -> String? {
        guard let digits = gpCanonicalMAC(raw) else { return nil }
        return gpColonMAC(digits)
    }

    /// Address identity form, or nil when the value is
    /// absent, junk, or identifies no particular PC
    /// (loopback, unspecified, broadcast, multicast,
    /// localhost). Delegates to gpCanonicalAddress: a
    /// valid port is stripped, IPv6 is rendered
    /// canonically with its zone kept, hostnames are
    /// lowercased with one trailing root dot dropped —
    /// so the same address reported in different
    /// spellings keys once, and a placeholder address
    /// cannot merge every host reporting it.
    private static func normalizedAddress(_ raw: String?) -> String? {
        return gpCanonicalAddress(raw, forEvidence: true)
    }

    /// The address form the first Review-32 cut stored:
    /// trimmed, lowercased, brackets and zone stripped,
    /// trailing dots dropped, port and IPv6 spelling
    /// left as reported. Kept only so stored keys
    /// carrying it can be enumerated and claimed.
    private static func legacyNormalizedAddress(_ raw: String?) -> String? {
        var address = (raw ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if address.hasPrefix("["), address.hasSuffix("]") {
            address = String(address.dropFirst().dropLast())
        }
        if let zone = address.firstIndex(of: "%") {
            address = String(address[..<zone])
        }
        while address.hasSuffix(".") {
            address = String(address.dropLast())
        }
        return address.isEmpty ? nil : address
    }

    /// Every stored-key form this app may already have
    /// under an earlier identity, most specific first, for
    /// favourite/prefs/playtime migration. Runs for UUID
    /// hosts as well as UUID-less ones — a host that has
    /// gained a UUID claims its UUID-less stored forms by
    /// the MAC, address and name it still reports, instead
    /// of orphaning them. Enumerated, in both the pre-name
    /// and v2 formats:
    /// - the plain legacy key of the current identity;
    /// - the UUID-less mac:/addr:/name: forms (every
    ///   address field, canonical and first-cut spelling,
    ///   not just the field uuidLessHostKey picks today —
    ///   the field it picked when the key was stored may
    ///   since have been filled in or cleared);
    /// - the pre-Review-32 "nouuid:<name>|<tail>" form,
    ///   the current name against every MAC spelling and
    ///   every address field the old code could have
    ///   taken, verbatim and canonicalised, down to the
    ///   empty tail.
    /// A non-identity MAC/address (multicast, loopback…)
    /// is enumerated only in the name-bearing old form,
    /// where the name disambiguates it — never as a bare
    /// mac:/addr: form, which merged every such host.
    /// A host renamed (or re-addressed) since its keys
    /// were stored cannot be reconstructed exactly —
    /// those keys stay stored, unclaimed, rather than
    /// being guessed at.
    static func oldStyleAppKeys(host: TemporaryHost,
                                app: TemporaryApp) -> [String] {
        let current = currentAppKey(host: host, app: app)
        var candidates: [String] = []
        var seen = Set<String>()
        func add(_ hostKey: String) {
            let component = appKeyComponent(app: app)
            for key in [hostKey + "|" + component,
                        "v2|" + hostKey + "|" + component
                            + "|" + (app.name ?? "")] {
                if key != current, seen.insert(key).inserted {
                    candidates.append(key)
                }
            }
        }
        let uuid = host.uuid ?? ""
        if !uuid.isEmpty {
            add(uuid)
        }
        // The UUID-less forms, whether or not the host
        // has a UUID now. The current-format legacy key
        // first, in case one was stored without the v2
        // name suffix. The per-object form is the one
        // exception for a UUID host: with no MAC, address
        // or name there is no stable evidence tying a
        // stored object key to this host, and an object
        // identifier from a previous launch may now belong
        // to an unrelated object.
        let uuidLess = uuidLessHostKey(host: host)
        if uuid.isEmpty || !uuidLess.hasPrefix("nouuid:object:") {
            add(uuidLess)
        }
        if let mac = normalizedMAC(host.mac) {
            add("nouuid:mac:" + mac)
        }
        let addressFields = [host.address, host.localAddress,
                             host.externalAddress, host.ipv6Address,
                             host.activeAddress]
        for field in addressFields {
            // Only a usable identity address earns the
            // bare addr: form; its first-cut spelling
            // (zone stripped, port/IPv6 as reported) is
            // claimed alongside the canonical one.
            guard let address = normalizedAddress(field)
            else { continue }
            add("nouuid:addr:" + address)
            if let legacy = legacyNormalizedAddress(field) {
                add("nouuid:addr:" + legacy)
            }
        }
        let canonicalName = gpCanonicalHostName(host.name)
        if !canonicalName.isEmpty {
            add("nouuid:name:" + canonicalName)
            // The first-cut name form only trimmed and
            // lowercased, leaving inner whitespace as-is.
            let legacyName = (host.name ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if legacyName != canonicalName {
                add("nouuid:name:" + legacyName)
            }
        }
        // Pre-Review-32 form. The name was stored raw.
        let name = host.name ?? ""
        var identityTails: [String] = []
        var seenTails = Set<String>()
        func addTail(_ tail: String) {
            if seenTails.insert(tail).inserted {
                identityTails.append(tail)
            }
        }
        if let digits = gpMACDigitsForMigration(host.mac) {
            // Every spelling the old code could have
            // stored this MAC in, derived from its digits
            // so a spelling change since does not orphan
            // the key — including a non-identity MAC,
            // which the name in this form disambiguates.
            let colon = gpColonMAC(digits)
            let hyphen = colon.replacingOccurrences(of: ":",
                                                    with: "-")
            let cisco = [String(digits.prefix(4)),
                         String(digits.dropFirst(4).prefix(4)),
                         String(digits.suffix(4))]
                .joined(separator: ".")
            // Single-digit groups, as the old key accepted.
            let shortColon = colon.split(separator: ":")
                .map { $0.hasPrefix("0") ? String($0.dropFirst())
                                         : String($0) }
                .joined(separator: ":")
            let shortHyphen = shortColon
                .replacingOccurrences(of: ":", with: "-")
            for tail in [colon, colon.uppercased(),
                         hyphen, hyphen.uppercased(),
                         digits, digits.uppercased(),
                         cisco, cisco.uppercased(),
                         shortColon, shortColon.uppercased(),
                         shortHyphen, shortHyphen.uppercased()] {
                addTail(tail)
            }
        }
        // The raw spelling as currently reported (the old
        // code stored it verbatim, trimmed).
        let rawMac = (host.mac ?? "")
            .trimmingCharacters(in: .whitespaces)
        if !rawMac.isEmpty {
            addTail(rawMac)
        }
        // Old address choice was active ?? address ??
        // local, and an empty string counted as present;
        // the remaining fields are enumerated too, in
        // case a value has since moved between fields.
        // Verbatim, canonical and first-cut spellings.
        for field in [host.activeAddress, host.address,
                      host.localAddress, host.externalAddress,
                      host.ipv6Address] {
            guard let field = field else { continue }
            addTail(field)
            if let address = gpCanonicalAddress(field) {
                addTail(address)
                if address.contains(":") {
                    addTail("[" + address + "]")
                }
            }
            if let legacy = legacyNormalizedAddress(field) {
                addTail(legacy)
            }
        }
        addTail("")
        for tail in identityTails {
            add("nouuid:" + name + "|" + tail)
        }
        return candidates
    }

    /// The host's visible apps, name-sorted — the one list every
    /// screen renders from.
    static func sortedApps(for host: TemporaryHost) -> [TemporaryApp] {
        let apps = host.appList.compactMap { $0 as? TemporaryApp }.filter { !$0.hidden && GPPowerApps.kind(ofAppNamed: $0.name) == nil } // v2.62: power entries are not games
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
    /// Review-32: hard bound on tombstones. The old prune
    /// only dropped EXPIRED entries and only from
    /// insertBoxArt, so a burst of evictions inside one
    /// cooldown window grew the dictionary without limit
    /// (pruneDeadBoxArtEntries added more, unpruned) and
    /// every later insert re-filtered the whole growing
    /// dictionary — O(n^2) over a long session.
    private static let boxArtTombstoneCap = 256
    /// Review-32: corrupt-art refetch guard, key -> when
    /// a refetch was last triggered for it. A host that
    /// keeps serving undecodable bytes would otherwise
    /// loop delete -> refetch -> decode-fail -> delete
    /// for as long as its tiles are on screen; one
    /// trigger per key per cooldown bounds that to a
    /// retry an hour later (or next launch/foreground
    /// missing-art sweep). Bounded like the tombstones.
    private static var boxArtCorruptRefetchAt: [NSString: Date] = [:]
    private static let boxArtCorruptRefetchCooldown: TimeInterval = 60 * 60
    /// Hosts with a corrupt-art retrieval trigger waiting
    /// out its coalescing window (see
    /// handleCorruptBoxArt), keyed like boxArtPendingHosts.
    private static var boxArtCorruptPendingHosts: [ObjectIdentifier: TemporaryHost] = [:]
    private static var boxArtCorruptTriggerScheduled = false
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
                // Audit M8: not while a stream holds it down.
                if !boxArtStreamSuspended {
                    boxArtDecodeQueue.isSuspended = false
                }
            },
        ]
    }()

    /// Audit M8: stream-start stand-down. Decode suspends
    /// and the decoded cache sheds so box art never
    /// competes with the stream for CPU/memory.
    private static var boxArtStreamSuspended = false
    static func suspendBoxArtForStream() {
        DispatchQueue.main.async {
            boxArtStreamSuspended = true
            boxArtDecodeQueue.isSuspended = true
            clearBoxArtCache()
        }
    }
    static func resumeBoxArtAfterStream() {
        DispatchQueue.main.async {
            boxArtStreamSuspended = false
            if UIApplication.shared.applicationState == .active {
                boxArtDecodeQueue.isSuspended = false
            }
        }
    }
    static func shedBoxArtCache() {
        DispatchQueue.main.async { clearBoxArtCache() }
    }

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
        // Pending corrupt triggers go too (the scheduled
        // block then fires over an empty set); the refetch
        // cooldown map deliberately survives — shedding
        // decoded art must not re-arm the corrupt loop.
        boxArtCorruptPendingHosts.removeAll()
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

    /// Review-32: a cover file that did not decode has
    /// been deleted (or vanished) — announce it and get
    /// it refetched. Before, the failure completion
    /// returned silently: screens kept showing whatever
    /// placeholder the failed decode left, and nothing
    /// re-triggered retrieval until the next foreground /
    /// app-list sweep happened to notice the missing
    /// file, so a transiently corrupt cover (partial
    /// write, truncated download) stayed missing for the
    /// session. Announcing rebuilds the tiles onto the
    /// bundled cover/title tile; retrieval goes through
    /// the session controller's app-list fetch, whose
    /// cached-list and fresh-list paths both run the
    /// missing-art retrievers on the session's own asset
    /// manager (a second manager here would duplicate
    /// in-flight/no-art/signature state and escape the
    /// session's stopRetrieving lifecycle). Triggers
    /// coalesce over a short window per host — several
    /// corrupt covers deleted together cause one fetch,
    /// which queues every then-missing cover, instead of
    /// each fetch's stop+retrieve restarting the batch —
    /// and each key triggers at most once per cooldown
    /// (boxArtCorruptRefetchAt), so a host serving
    /// permanently corrupt bytes cannot loop. Offline
    /// hosts are not fetched (the fetch would only record
    /// an app-list error over a cover problem); the
    /// foreground missing-art sweep recovers them.
    /// Main-thread confined, like the rest of the box-art
    /// bookkeeping.
    private static func handleCorruptBoxArt(host: TemporaryHost,
                                            key: NSString,
                                            fileGone: Bool,
                                            announce: Bool) {
        if announce {
            scheduleBoxArtNotification(host: host, key: key)
        }
        // fetchAppList no-ops without a server cert —
        // don't burn the cooldown on a trigger that
        // cannot run.
        guard fileGone, host.state == .online,
              !(host.serverCert?.isEmpty ?? true) else { return }
        let now = Date()
        // v2.68: while box art is suspended for a stream,
        // the trigger below still queues — the session's
        // fetch gate defers it to stream end — but it must
        // not burn the refetch cooldown, or a deferred
        // trigger that somehow never drains would strand
        // the cover for the full hour.
        if !boxArtStreamSuspended {
            if let last = boxArtCorruptRefetchAt[key],
               now.timeIntervalSince(last)
                   < boxArtCorruptRefetchCooldown {
                return
            }
            boxArtCorruptRefetchAt[key] = now
        }
        pruneBoxArtTombstones()
        boxArtCorruptPendingHosts[ObjectIdentifier(host)] = host
        guard !boxArtCorruptTriggerScheduled else { return }
        boxArtCorruptTriggerScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            boxArtCorruptTriggerScheduled = false
            let hosts = Array(boxArtCorruptPendingHosts.values)
            boxArtCorruptPendingHosts.removeAll()
            for pendingHost in hosts where pendingHost.state == .online {
                GPSessionController.shared().fetchAppList(for: pendingHost)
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
        // Review-32: this path adds tombstones too — bound
        // them here, not only in insertBoxArt.
        pruneBoxArtTombstones()
    }

    /// Review-32: bound the tombstone and corrupt-refetch
    /// maps. Expired entries go first; if a burst inside
    /// one cooldown window still leaves a map over its
    /// cap, the oldest entries go until it is at half
    /// cap — the hysteresis means the sort runs at most
    /// once per cap/2 new entries, so pruning is
    /// amortised-cheap instead of a full filter per
    /// insert. Called after every site that adds
    /// tombstones, not just insertBoxArt.
    private static func pruneBoxArtTombstones() {
        let now = Date()
        if boxArtEvictedAt.count > boxArtTombstoneCap {
            boxArtEvictedAt = boxArtEvictedAt.filter {
                now.timeIntervalSince($0.value.0)
                    < boxArtEvictionCooldown
            }
            if boxArtEvictedAt.count > boxArtTombstoneCap {
                let newest = boxArtEvictedAt
                    .sorted { $0.value.0 > $1.value.0 }
                    .prefix(boxArtTombstoneCap / 2)
                boxArtEvictedAt = Dictionary(
                    uniqueKeysWithValues: newest.map {
                        ($0.key, $0.value)
                    })
            }
        }
        if boxArtCorruptRefetchAt.count > boxArtTombstoneCap {
            boxArtCorruptRefetchAt = boxArtCorruptRefetchAt.filter {
                now.timeIntervalSince($0.value)
                    < boxArtCorruptRefetchCooldown
            }
            if boxArtCorruptRefetchAt.count > boxArtTombstoneCap {
                let newest = boxArtCorruptRefetchAt
                    .sorted { $0.value > $1.value }
                    .prefix(boxArtTombstoneCap / 2)
                boxArtCorruptRefetchAt = Dictionary(
                    uniqueKeysWithValues: newest.map {
                        ($0.key, $0.value)
                    })
            }
        }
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
        pruneBoxArtTombstones() // Review-32: hard cap, see there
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
        if let tombstone = boxArtEvictedAt[key] {
            if Date().timeIntervalSince(tombstone.0)
                >= boxArtEvictionCooldown {
                // Review-32: expired tombstones leave on
                // read, so the map also shrinks between
                // prunes instead of only ever growing to
                // the cap.
                boxArtEvictedAt.removeValue(forKey: key)
            } else if tombstone.1 == fileDate {
                return nil
            }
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
            // Review-32: whether the corrupt file is
            // actually gone now (deleted above, or vanished
            // under the decode) — only then can a retrieval
            // trigger refetch it; if a replacement file is
            // already there, the announce alone lets the
            // next rebuild decode that instead.
            let corruptFileGone = decodeFailed
                && !FileManager.default.fileExists(atPath: path)
            DispatchQueue.main.async {
                // The decode is no longer in flight, whatever its
                // outcome: the key leaves the map so a failure can
                // be retried on a rebuild (evictions retry after
                // their tombstone cooldown). Only our own
                // generation's entry is removed.
                if boxArtRequested[key] == generation {
                    boxArtRequested.removeValue(forKey: key)
                }
                guard let decoded = decoded else {
                    if generation == boxArtGeneration {
                        // No image is cached for this key, so
                        // no date may stay bound to it — a
                        // leftover date from an earlier
                        // generation would be compared against
                        // whatever file lands next. (Current
                        // generation only: a stale completion
                        // must not strip bookkeeping a newer
                        // decode has since recorded.)
                        boxArtFileDates.removeValue(forKey: key)
                        if boxArtCache.object(forKey: key) == nil {
                            // No live entry either: its cost/LRU
                            // bookkeeping must not linger in the
                            // tracked aggregate.
                            removeBoxArtEntry(forKey: key)
                        }
                    }
                    // Review-32: announce + refetch instead
                    // of returning silently (see
                    // handleCorruptBoxArt). This runs even
                    // when a memory-warning clear bumped the
                    // generation mid-decode — the file was
                    // still deleted, and dropping the trigger
                    // with the result stranded it missing;
                    // only the announce is suppressed then,
                    // so the shed cache is not rebuilt under
                    // memory pressure (the retrieval's own
                    // arrival notification rebuilds later).
                    if decodeFailed {
                        handleCorruptBoxArt(
                            host: host, key: key,
                            fileGone: corruptFileGone,
                            announce: generation == boxArtGeneration)
                    }
                    return
                }
                // Review-30: a memory-warning clear bumped the
                // generation while this decode ran — drop the
                // result instead of repopulating the shed cache
                // (and don't notify: nothing changed on screen).
                guard generation == boxArtGeneration else { return }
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
    /// Audit D-16: the stored array as last loaded/
    /// written, so an external write (restore, another
    /// process) is detected and merged instead of the
    /// cache silently overwriting it on the next toggle.
    private static var favouriteStoredSnapshot: [String] = []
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
        // Review-32: every stored form this app may carry
        // from before the UUID-less identity change (and
        // the plain pre-name legacy key), most specific
        // first — see oldStyleAppKeys.
        let oldKeys = oldStyleAppKeys(host: host, app: app)
        favouritesLock.lock()
        loadFavouriteCacheLocked()
        let isKeyFavourite = favouriteKeyCache.contains(key)
        var isLegacyFavourite = false
        for legacyKey in oldKeys
        where favouriteKeyCache.contains(legacyKey) {
            if let claimedKey = pendingFavouriteMigrations[legacyKey],
               claimedKey != key {
                // Another app sharing this legacy id already
                // claimed the migration earlier in this batch
                // (first claim wins, as it did when migration
                // was immediate): this app does not inherit
                // the favourite through THIS key, even though
                // it is still in the cache until the flush.
                // Other old forms of this app may still claim.
                continue
            }
            // Migration is queued, not performed: a stored
            // old-format key for this app will be rewritten
            // to the current key by the deferred flush, so
            // an existing favourite survives the format
            // change and a later id reuse cannot inherit
            // it. The pre-name legacy key carries no name,
            // so the app currently holding that id is the
            // one that claims it — no worse than the bleed
            // the old format already had, and bounded to
            // this one rewrite. Until the flush runs the
            // old key itself answers the check, and if the
            // app dies first it is still stored and simply
            // migrates next launch. An old key sitting
            // alongside its migrated key is queued too, so
            // the flush retires it instead of leaving it to
            // claim a later app. Every matching old form is
            // queued, so duplicates under several spellings
            // collapse into the one current key.
            isLegacyFavourite = true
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
        // Review-32: all old stored forms, not just the
        // plain legacy key — an unfavourite must retire
        // every spelling or the flush migrates one
        // straight back.
        let oldKeys = oldStyleAppKeys(host: host, app: app)
        favouritesLock.lock()
        loadFavouriteCacheLocked()
        // A queued migration for this app is superseded
        // by the toggle either way: favouriting writes
        // the current key directly, and unfavouriting must
        // not be undone by the flush migrating an old key
        // straight back.
        let oldKeySet = Set(oldKeys)
        for legacyKey in oldKeys {
            pendingFavouriteMigrations.removeValue(forKey: legacyKey)
        }
        pendingFavouriteMigrationOrder.removeAll {
            oldKeySet.contains($0)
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
        // Every format goes, for the same reason as above.
        removeFavouriteKeyLocked(key)
        for legacyKey in oldKeys {
            removeFavouriteKeyLocked(legacyKey)
        }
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

    /// Audit D-15/D-07: rename migration and removal
    /// cleanup for favourites.
    static func migrateFavouriteKey(from oldKey: String,
                                    to newKey: String) {
        guard oldKey != newKey else { return }
        favouritesLock.lock()
        loadFavouriteCacheLocked()
        if favouriteKeyCache.contains(oldKey) {
            removeFavouriteKeyLocked(oldKey)
            insertFavouriteKeyLocked(newKey)
            favouriteKeysVersion += 1
            let snapshot = favouriteKeyOrder
            let version = favouriteKeysVersion
            favouritesLock.unlock()
            persistFavouriteKeys(snapshot, version: version)
        } else {
            favouritesLock.unlock()
        }
    }

    static func removeFavouriteKeys(matchingPrefixes prefixes: [String],
                                    exactKeys: Set<String>) {
        favouritesLock.lock()
        loadFavouriteCacheLocked()
        let victims = favouriteKeyOrder.filter { key in
            exactKeys.contains(key)
                || prefixes.contains { key.hasPrefix($0) }
        }
        guard !victims.isEmpty else {
            favouritesLock.unlock()
            return
        }
        for key in victims { removeFavouriteKeyLocked(key) }
        favouriteKeysVersion += 1
        let snapshot = favouriteKeyOrder
        let version = favouriteKeysVersion
        favouritesLock.unlock()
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
        if favouriteKeysLoaded {
            // Audit D-16: reload/merge when defaults
            // changed underneath the cache. Keys added
            // externally join the cache; keys removed
            // externally leave it — unless a migration/
            // trim is pending, whose flush owns the next
            // write and must not lose its queued work.
            let storedNow = (UserDefaults.standard.array(
                forKey: favouritesKey) ?? [])
                .compactMap { $0 as? String }
            guard storedNow != favouriteStoredSnapshot,
                  pendingFavouriteMigrations.isEmpty,
                  !pendingFavouriteTrim else { return }
            let external = Set(storedNow)
            let known = Set(favouriteStoredSnapshot)
            for key in external.subtracting(known)
            where !favouriteKeyCache.contains(key) {
                insertFavouriteKeyLocked(key)
            }
            for key in known.subtracting(external) {
                removeFavouriteKeyLocked(key)
            }
            favouriteStoredSnapshot = storedNow
            return
        }
        favouriteKeysLoaded = true
        // D-04: per-element decode — one mistyped element
        // made stringArray(forKey:) return nil for the
        // whole store, and the first toggle then persisted
        // only itself over every favourite.
        let stored = (UserDefaults.standard.array(forKey: favouritesKey)
            ?? []).compactMap { $0 as? String }
        var seen = Set<String>()
        seen.reserveCapacity(min(stored.count, 1024))
        var order: [String] = []
        order.reserveCapacity(min(stored.count, favouritesCap))
        for key in stored where seen.insert(key).inserted {
            order.append(key)
        }
        favouriteKeyOrder = order
        favouriteKeyCache = seen
        favouriteStoredSnapshot = stored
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
        // D-04: mistyped elements survive the rewrite.
        GPPersistedValue.quarantineIfMalformed(
            forKey: favouritesKey, expectingDictionary: false)
        UserDefaults.standard.set(
            order as [Any]
                + GPPersistedValue.preservedNonStrings(
                    forKey: favouritesKey),
            forKey: favouritesKey)
        favouritesLock.lock()
        persistedFavouriteKeysVersion = max(persistedFavouriteKeysVersion, version)
        favouriteStoredSnapshot = order
        favouritesLock.unlock()
    }
}

// MARK: - Custom library categories (v2.63 safe set)
/// User categories, persisted device-locally. Assignments are
/// keyed by the same host+app identity as favourites, so a
/// category follows the game on that PC only.
///
/// Audit R-01: the lock is a plain NSLock (non-recursive),
/// so every entry point takes it exactly once and calls
/// only the *Locked helpers below while holding it. The
/// previous shape called names() (which locks) from inside
/// the lock and deadlocked on first use.
enum GPGameCategories {
    private static let namesKey = "GPGameCategoryNamesV1"
    private static let assignKey = "GPGameCategoryAssignmentsV1"
    private static let lock = NSLock()

    /// Caller must hold lock. Per-element decode (D-04):
    /// one mistyped element must not void every category.
    private static func namesLocked() -> [String] {
        let raw = (UserDefaults.standard.array(forKey: namesKey)
            ?? []).compactMap { $0 as? String }
        var seen = Set<String>(); var out: [String] = []
        for name in raw {
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, clean.count <= 40, seen.insert(clean.lowercased()).inserted {
                out.append(clean)
            }
        }
        return Array(out.prefix(50))
    }

    static func names() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return namesLocked()
    }

    /// Caller must hold lock. D-04: mistyped elements of
    /// the stored array survive the rewrite verbatim.
    private static func writeNamesLocked(_ names: [String]) {
        GPPersistedValue.quarantineIfMalformed(
            forKey: namesKey, expectingDictionary: false)
        UserDefaults.standard.set(
            names as [Any]
                + GPPersistedValue.preservedNonStrings(forKey: namesKey),
            forKey: namesKey)
    }

    /// Decoded assignments (string elements only).
    /// Caller must hold lock.
    private static func assignmentsLocked() -> [String: [String]] {
        var decoded: [String: [String]] = [:]
        for (key, value) in GPPersistedValue.rawDictionary(
            forKey: assignKey) {
            if let values = value as? [Any] {
                decoded[key] = values.compactMap { $0 as? String }
            }
        }
        return decoded
    }

    /// Caller must hold lock. Merges the decoded map into
    /// the raw store: entries that do not parse, and
    /// mistyped elements inside parsed entries, survive
    /// verbatim (D-04). Keys the caller removed from the
    /// decoded map are removed only when their stored
    /// value was a parseable array.
    private static func writeAssignmentsLocked(
        _ assignments: [String: [String]]) {
        GPPersistedValue.quarantineIfMalformed(
            forKey: assignKey, expectingDictionary: true)
        var raw = GPPersistedValue.rawDictionary(forKey: assignKey)
        for (key, value) in raw where value is [Any] {
            if assignments[key] == nil {
                let preserved = ((value as? [Any]) ?? [])
                    .filter { !($0 is String) }
                if preserved.isEmpty {
                    raw.removeValue(forKey: key)
                } else {
                    raw[key] = preserved
                }
            }
        }
        for (key, values) in assignments {
            let preserved = ((raw[key] as? [Any]) ?? [])
                .filter { !($0 is String) }
            raw[key] = values as [Any] + preserved
        }
        UserDefaults.standard.set(raw, forKey: assignKey)
    }

    static func categories(host: TemporaryHost, app: TemporaryApp) -> [String] {
        let key = GPCatalog.appKey(host: host, app: app)
        // Audit R-11: claim assignments stored under any
        // alias spelling (host gained a UUID, identity
        // form changed), like favourites/prefs — keying
        // only the current form orphaned them.
        let aliases = GPAppPrefs.keyAliases(host: host, app: app)
        lock.lock(); defer { lock.unlock() }
        let valid = Set(namesLocked().map { $0.lowercased() })
        let map = assignmentsLocked()
        var seen = Set<String>()
        var result: [String] = []
        for alias in [key] + aliases {
            for value in map[alias] ?? []
            where valid.contains(value.lowercased())
                && seen.insert(value.lowercased()).inserted {
                result.append(value)
            }
            let canonical = GPAppPrefs.canonicalAppKey(alias)
            if canonical != alias {
                for value in map[canonical] ?? []
                where valid.contains(value.lowercased())
                    && seen.insert(value.lowercased()).inserted {
                    result.append(value)
                }
            }
        }
        return result
    }

    static func isIn(_ category: String, host: TemporaryHost, app: TemporaryApp) -> Bool {
        categories(host: host, app: app).contains {
            $0.caseInsensitiveCompare(category) == .orderedSame
        }
    }

    /// Caller must hold lock. Returns the stored spelling
    /// of an existing category, or creates it (cap 50).
    private static func createLocked(_ raw: String) -> String? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 40 else { return nil }
        var current = namesLocked()
        if let existing = current.first(where: {
            $0.caseInsensitiveCompare(clean) == .orderedSame }) {
            return existing
        }
        guard current.count < 50 else { return nil }
        current.append(clean)
        writeNamesLocked(current)
        return clean
    }

    @discardableResult
    static func create(_ raw: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return createLocked(raw)
    }

    static func rename(_ old: String, to raw: String) {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 40 else { return }
        lock.lock(); defer { lock.unlock() }
        var current = namesLocked()
        let hadOld = current.contains {
            $0.caseInsensitiveCompare(old) == .orderedSame
        }
        let existing = current.first {
            $0.caseInsensitiveCompare(clean) == .orderedSame
        }
        // Renaming onto an existing category merges them;
        // renaming to a new name keeps the count, so the
        // 50 cap only blocks adding a category that was
        // not there (old name absent, new name absent).
        guard hadOld || existing != nil || current.count < 50
        else { return }
        let stored = existing ?? clean
        current = current.filter {
            $0.caseInsensitiveCompare(old) != .orderedSame
        }
        if !current.contains(where: {
            $0.caseInsensitiveCompare(stored) == .orderedSame }) {
            current.append(stored)
        }
        writeNamesLocked(current)
        var map = assignmentsLocked()
        for (key, values) in map {
            var next = values.map {
                $0.caseInsensitiveCompare(old) == .orderedSame
                    ? stored : $0 }
            var seen = Set<String>()
            next = next.filter { seen.insert($0.lowercased()).inserted }
            map[key] = next
        }
        writeAssignmentsLocked(map)
    }

    static func delete(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        writeNamesLocked(namesLocked().filter {
            $0.caseInsensitiveCompare(name) != .orderedSame
        })
        var map = assignmentsLocked()
        for (key, values) in map {
            map[key] = values.filter {
                $0.caseInsensitiveCompare(name) != .orderedSame }
        }
        writeAssignmentsLocked(map)
    }

    static func set(_ category: String, included: Bool,
                    host: TemporaryHost, app: TemporaryApp) {
        let key = GPCatalog.appKey(host: host, app: app)
        let aliases = GPAppPrefs.keyAliases(host: host, app: app)
        lock.lock(); defer { lock.unlock() }
        guard let clean = createLocked(category) else { return }
        var map = assignmentsLocked()
        // Audit R-11: migrate every alias form onto the
        // current key (union), so toggling one category
        // cannot leave the rest orphaned under an old
        // spelling.
        var values: [String] = []
        var seen = Set<String>()
        for alias in [key] + aliases {
            for form in [alias, GPAppPrefs.canonicalAppKey(alias)] {
                for value in map[form] ?? []
                where seen.insert(value.lowercased()).inserted {
                    values.append(value)
                }
                if form != key { map.removeValue(forKey: form) }
            }
        }
        values = values.filter {
            $0.caseInsensitiveCompare(clean) != .orderedSame }
        if included { values.append(clean) }
        // Audit R-20: assignments stay bounded — only
        // categories that exist, at most one entry per
        // category, and the whole map capped (stale
        // entries for deleted categories pruned first).
        let valid = Set(namesLocked().map { $0.lowercased() })
        values = values.filter { valid.contains($0.lowercased()) }
        if values.isEmpty {
            map.removeValue(forKey: key)
        } else {
            map[key] = values
        }
        for (otherKey, otherValues) in map where otherKey != key {
            let kept = otherValues.filter {
                valid.contains($0.lowercased()) }
            if kept.isEmpty {
                map.removeValue(forKey: otherKey)
            } else if kept.count != otherValues.count {
                map[otherKey] = kept
            }
        }
        if map.count > 1000 {
            for otherKey in map.keys.sorted()
            where map.count > 1000 && otherKey != key {
                map.removeValue(forKey: otherKey)
            }
        }
        writeAssignmentsLocked(map)
    }

    /// Audit D-15/D-07: rename migration / removal cleanup.
    static func migrateAssignmentKey(from oldKey: String,
                                     to newKey: String) {
        guard oldKey != newKey else { return }
        lock.lock(); defer { lock.unlock() }
        var map = assignmentsLocked()
        guard let values = map[oldKey] else { return }
        map.removeValue(forKey: oldKey)
        var merged = map[newKey] ?? []
        for value in values
        where !merged.contains(where: {
            $0.caseInsensitiveCompare(value) == .orderedSame }) {
            merged.append(value)
        }
        map[newKey] = merged
        writeAssignmentsLocked(map)
    }

    static func removeAssignments(matchingPrefixes prefixes: [String],
                                  exactKeys: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        var map = assignmentsLocked()
        let before = map.count
        map = map.filter { key, _ in
            !exactKeys.contains(key)
                && !prefixes.contains { key.hasPrefix($0) }
        }
        if map.count != before {
            writeAssignmentsLocked(map)
        }
    }
}
