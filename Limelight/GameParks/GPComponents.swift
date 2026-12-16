//
//  GPComponents.swift
//  GameParks
//
//  Shared building blocks for the GameParks screens. Deliberately
//  plain UIKit: every tappable element is a UIControl or UIButton
//  (their touch handling is the most reliable iOS offers), every
//  screen scrolls a single vertical stack, and every pushed screen
//  carries its own visible back control in its header.
//

import UIKit
import Darwin // Review-14 B-F8 inet_pton
import CryptoKit // Audit-net V2/V8 cert fingerprints

// MARK: - Tolerant persisted-value decoding (audit D-04/D-05)

/// UserDefaults is not a trusted store: an older build, a
/// defaults restore or manual editing can leave one entry
/// of a store mistyped. The stores below therefore decode
/// per entry/per field (NSNumber and numeric-string forms
/// both count) instead of one all-or-nothing cast that
/// read the whole store as empty and let the next save
/// overwrite every good entry. Writers merge into the raw
/// stored container so entries they cannot parse survive
/// verbatim; a top-level value of the wrong container type
/// is quarantined to a backup key before any overwrite.
enum GPPersistedValue {
    static func isBool(_ value: Any?) -> Bool {
        // A Bool in a plist/defaults store is an NSNumber
        // with objCType "c"; stored integers are wider
        // types, so this distinguishes true/false from 1/0.
        guard let number = value as? NSNumber else { return false }
        return String(cString: number.objCType) == "c"
    }

    /// A finite number from an NSNumber (never a Bool) or
    /// a numeric string; nil for anything else.
    static func number(_ value: Any?) -> Double? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard let parsed = Double(trimmed), parsed.isFinite
            else { return nil }
            return parsed
        }
        guard let number = value as? NSNumber, !isBool(value)
        else { return nil }
        let parsed = number.doubleValue
        return parsed.isFinite ? parsed : nil
    }

    /// An exact integer (60 and 60.0 count, 60.5 does not).
    static func int(_ value: Any?) -> Int? {
        guard let parsed = number(value),
              parsed.rounded() == parsed,
              parsed >= Double(Int.min), parsed <= Double(Int.max)
        else { return nil }
        return Int(parsed)
    }

    /// A Bool, or an NSNumber 0/1 (the form a Bool takes
    /// after a defaults round trip in some stores).
    static func bool(_ value: Any?) -> Bool? {
        if isBool(value), let number = value as? NSNumber {
            return number.boolValue
        }
        guard let parsed = int(value), parsed == 0 || parsed == 1
        else { return nil }
        return parsed == 1
    }

    /// The raw stored dictionary, or [:] when absent or
    /// not a dictionary (writers quarantine that case
    /// before overwriting — see quarantineIfMalformed).
    static func rawDictionary(forKey key: String) -> [String: Any] {
        UserDefaults.standard.dictionary(forKey: key) ?? [:]
    }

    /// Elements of a stored array that are not strings —
    /// preserved verbatim by writers of string-array
    /// stores instead of being dropped on the next save.
    static func preservedNonStrings(forKey key: String) -> [Any] {
        guard let raw = UserDefaults.standard.array(forKey: key)
        else { return [] }
        return raw.filter { !($0 is String) }
    }

    /// Before a writer overwrites a store whose top-level
    /// value is present but the wrong container type, copy
    /// it to "<key>.malformedBackup" (first free suffix)
    /// so the original bytes survive for recovery.
    static func quarantineIfMalformed(forKey key: String,
                                      expectingDictionary: Bool) {
        let defaults = UserDefaults.standard
        guard let existing = defaults.object(forKey: key) else { return }
        let wellFormed = expectingDictionary
            ? existing is [String: Any]
            : existing is [Any]
        guard !wellFormed else { return }
        var backupKey = key + ".malformedBackup"
        var suffix = 2
        while defaults.object(forKey: backupKey) != nil, suffix <= 10 {
            backupKey = key + ".malformedBackup.\(suffix)"
            suffix += 1
        }
        if defaults.object(forKey: backupKey) == nil {
            defaults.set(existing, forKey: backupKey)
            NSLog("GameParks: quarantined malformed defaults "
                + "value for %@ to %@", key, backupKey)
        }
    }
}

// MARK: - Display names (Round-31)

extension TemporaryHost {
    /// The host's name for display, or `fallback` when Sunshine
    /// reported an empty/whitespace-only name. `name` is
    /// non-optional in the bridging, so every `host.name ?? "…"`
    /// fallback was dead code for the empty-name case (and the
    /// `(host.name as String?) ?? "…"` sites only added a cast);
    /// this is the one empty-check every display site uses.
    func gpDisplayName(fallback: String = "PC") -> String {
        let trimmed = ((name as String?) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// Round-31: "Home" may only be claimed when the address
    /// actually in use is the host's local address (the A-48
    /// rule, shared by the ping labels).
    /// Audit-net V2/V8: SHA-256 fingerprint of the pinned
    /// server certificate, grouped for comparison, or nil
    /// when no cert is pinned.
    var gpCertFingerprint: String? {
        guard let cert = serverCert, !cert.isEmpty else { return nil }
        let hex: [String] = SHA256.hash(data: cert).map { (byte: UInt8) -> String in
            String(format: "%02X", byte)
        }
        var groups: [String] = []
        groups.reserveCapacity((hex.count + 1) / 2)
        var index: Int = 0
        while index < hex.count {
            var group: String = hex[index]
            if index + 1 < hex.count {
                group += hex[index + 1]
            }
            groups.append(group)
            index += 2
        }
        return groups.joined(separator: ":")
    }

    var gpIsLocalConnection: Bool {
        // Canonical comparison: the same local address
        // reported with a port, brackets or another IPv6
        // spelling is still the local connection.
        guard let active = gpCanonicalAddress(activeAddress),
              let local = gpCanonicalAddress(localAddress)
        else { return false }
        return active == local
    }
}

extension TemporaryApp {
    /// Same empty-check for app names shown to the user.
    func gpDisplayName(fallback: String = "Game") -> String {
        let trimmed = (name ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }
}

// MARK: - Host identity canonicalisation (Round-32)

/// The 12 lowercase hex digits of a MAC in a spelling a
/// stored key may carry, or nil when it does not parse as
/// one at all. This is the MIGRATION parse only: it also
/// accepts the single-digit groups, mixed separators and
/// short Cisco groups the pre-Review-32 catalog keyed by,
/// so old stored keys can be recognised and claimed. It
/// makes no identity judgement — gpCanonicalMAC is the
/// strict form new identity is built from.
func gpMACDigitsForMigration(_ mac: String?) -> String? {
    guard let raw = mac?
        .trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty, raw.allSatisfy({ $0.isASCII })
    else { return nil }
    if raw.contains(":") || raw.contains("-") {
        let groups = raw.split(omittingEmptySubsequences: false,
                               whereSeparator: { $0 == ":" || $0 == "-" })
        guard groups.count == 6,
              groups.allSatisfy({ (1...2).contains($0.count)
                  && $0.allSatisfy({ $0.isHexDigit }) })
        else { return nil }
        return groups.map {
            $0.count == 1 ? "0" + String($0) : String($0)
        }.joined().lowercased()
    }
    if raw.contains(".") {
        let groups = raw.split(separator: ".",
                               omittingEmptySubsequences: false)
        guard groups.count == 3,
              groups.allSatisfy({ (1...4).contains($0.count)
                  && $0.allSatisfy({ $0.isHexDigit }) })
        else { return nil }
        return groups.map {
            String(repeating: "0", count: 4 - $0.count) + String($0)
        }.joined().lowercased()
    }
    guard raw.count == 12,
          raw.allSatisfy({ $0.isHexDigit }) else { return nil }
    return raw.lowercased()
}

/// Whether 12 hex digits name one PC at all: all-zero,
/// broadcast and multicast (LSB of the first octet set)
/// addresses are placeholders/group addresses, never a
/// host identity.
func gpIsIdentityMACDigits(_ digits: String) -> Bool {
    guard digits.count == 12,
          digits.allSatisfy({ $0.isHexDigit }),
          digits != "000000000000",
          digits.lowercased() != "ffffffffffff",
          let firstByte = UInt8(digits.prefix(2), radix: 16)
    else { return false }
    return firstByte & 1 == 0
}

/// "aa:bb:cc:dd:ee:ff" from 12 hex digits.
func gpColonMAC(_ digits: String) -> String {
    var pairs: [String] = []
    var index = digits.startIndex
    while index < digits.endIndex {
        let next = digits.index(index, offsetBy: 2)
        pairs.append(String(digits[index..<next]))
        index = next
    }
    return pairs.joined(separator: ":")
}

/// A MAC address in canonical form (12 lowercase hex
/// digits), or nil when the spelling is not a usable
/// unicast MAC at all. Strict, and the one form every
/// identity path uses (GPCatalog delegates here): colon
/// or hyphen groups of exactly two hex digits with a
/// single separator kind, Cisco dotted groups of exactly
/// four, or bare hex — any case, nothing else. The
/// single-digit/mixed spellings the old catalog accepted
/// keyed the same PC differently per spelling and let
/// fragments through; they parse only for migration
/// (gpMACDigitsForMigration). All-zero, broadcast and
/// multicast addresses carry no host identity.
func gpCanonicalMAC(_ mac: String?) -> String? {
    guard let raw = mac?
        .trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty, raw.allSatisfy({ $0.isASCII })
    else { return nil }
    let digits: String
    if raw.contains(":") || raw.contains("-") {
        // One separator kind only: a mixed spelling splits
        // into groups still carrying the other separator,
        // which then fails the hex check.
        let separator: Character = raw.contains(":") ? ":" : "-"
        let groups = raw.split(separator: separator,
                               omittingEmptySubsequences: false)
        guard groups.count == 6,
              groups.allSatisfy({ $0.count == 2
                  && $0.allSatisfy({ $0.isHexDigit }) })
        else { return nil }
        digits = groups.joined().lowercased()
    } else if raw.contains(".") {
        let groups = raw.split(separator: ".",
                               omittingEmptySubsequences: false)
        guard groups.count == 3,
              groups.allSatisfy({ $0.count == 4
                  && $0.allSatisfy({ $0.isHexDigit }) })
        else { return nil }
        digits = groups.joined().lowercased()
    } else {
        guard raw.count == 12,
              raw.allSatisfy({ $0.isHexDigit }) else { return nil }
        digits = raw.lowercased()
    }
    return gpIsIdentityMACDigits(digits) ? digits : nil
}

/// An address in canonical form for identity comparison:
/// a valid port and IPv6 brackets stripped, hostnames
/// lowercased with one trailing root dot removed, IPv4
/// octets normalised (leading zeros), IPv6 rendered
/// canonically via inet_ntop (compression/case spellings
/// compare equal; an IPv4-mapped address renders as the
/// IPv4 address it maps), zone kept lowercased — a
/// link-local address on another interface is another
/// identity. Nil for junk: non-ASCII, a bad/out-of-range
/// port, bracketed non-IPv6, a bad zone, or a hostname
/// breaking the label rules of gpIsValidHostAddress.
/// With `forEvidence`, addresses that identify no
/// particular PC — loopback, unspecified, broadcast,
/// multicast/reserved, "localhost" and its subdomains —
/// are also nil: they must never count as identity or as
/// tie-break evidence that two sightings are one PC.
/// (Without it they still canonicalise, so a stored key
/// carrying one can be recognised as such — and left for
/// host-aware alias claiming — instead of being mistaken
/// for a name segment.)
func gpCanonicalAddress(_ address: String?,
                        forEvidence: Bool = false) -> String? {
    guard var raw = address?
        .trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty, raw.count <= 260,
          raw.allSatisfy({ $0.isASCII }) else { return nil }
    func validPort(_ port: Substring) -> Bool {
        guard !port.isEmpty, port.count <= 5,
              port.allSatisfy({ $0.isNumber }),
              let value = Int(port) else { return false }
        return (1...65535).contains(value)
    }
    // Strip a port: [v6]:port, host:port (single colon).
    if raw.hasPrefix("[") {
        guard let closing = raw.firstIndex(of: "]") else { return nil }
        let inside = raw[raw.index(after: raw.startIndex)..<closing]
        // Brackets are IPv6 syntax only; "[hostname]" and
        // "[1.2.3.4]" are junk, not spellings to accept.
        guard inside.contains(":"),
              !inside.contains("[") else { return nil }
        let rest = raw[raw.index(after: closing)...]
        if !rest.isEmpty {
            guard rest.hasPrefix(":"),
                  validPort(rest.dropFirst()) else { return nil }
        }
        raw = String(inside)
    } else {
        guard !raw.contains("["), !raw.contains("]")
        else { return nil }
        if raw.filter({ $0 == ":" }).count == 1,
           let colon = raw.lastIndex(of: ":") {
            guard validPort(raw[raw.index(after: colon)...])
            else { return nil }
            raw = String(raw[..<colon])
        }
    }
    // One trailing root dot is a valid FQDN spelling;
    // ".." stays junk via the empty label it leaves.
    if raw.hasSuffix(".") { raw = String(raw.dropLast()) }
    guard !raw.isEmpty,
          !raw.contains(where: { $0.isWhitespace || "/?#@\\".contains($0) })
    else { return nil }
    let lowered = raw.lowercased()
    if forEvidence,
       lowered == "localhost" || lowered.hasSuffix(".localhost") {
        return nil
    }
    // IPv6 literal (contains a colon after port stripping).
    if lowered.contains(":") {
        var literal = lowered
        var zone: String?
        if let percent = literal.firstIndex(of: "%") {
            let zoneName = literal[literal.index(after: percent)...]
            // Zone rules as in gpIsValidHostAddress: short
            // alphanumeric, and an all-digit zone is an
            // interface index in 1...UINT_MAX ("%0" names
            // no interface; an overflowing index must not
            // alias a real scope).
            guard !zoneName.isEmpty, zoneName.count <= 16,
                  zoneName.allSatisfy({ $0.isLetter || $0.isNumber })
            else { return nil }
            if zoneName.allSatisfy({ $0.isNumber }) {
                var scopeId: UInt64 = 0
                for digit in zoneName {
                    scopeId = scopeId * 10
                        + UInt64(digit.wholeNumberValue ?? 0)
                }
                guard scopeId >= 1,
                      scopeId <= UInt64(UInt32.max) else { return nil }
            }
            zone = String(zoneName)
            literal = String(literal[..<percent])
        }
        var addr = in6_addr()
        guard inet_pton(AF_INET6, literal, &addr) == 1 else { return nil }
        // Judge identity on the bytes, not the rendering:
        // a mapped loopback ("::ffff:127.0.0.1") renders
        // with neither "::1" nor an "ff" prefix.
        let bytes = withUnsafeBytes(of: &addr) { Array($0) }
        guard bytes.count == 16 else { return nil }
        let isUnspecified = bytes.allSatisfy({ $0 == 0 })
        let isLoopback = bytes.dropLast().allSatisfy({ $0 == 0 })
            && bytes.last == 1
        let isMulticast = bytes.first == 0xff
        // IPv4-mapped: 80 zero bits, 16 one bits, then the
        // IPv4 address — the same PC as that IPv4 form.
        let isMapped = bytes[..<10].allSatisfy({ $0 == 0 })
            && bytes[10] == 0xff && bytes[11] == 0xff
        if isMapped {
            let octets = Array(bytes[12...]).map(Int.init)
            if forEvidence,
               octets[0] == 127 || octets[0] == 0
                || octets[0] >= 224 {
                return nil
            }
            let canonical = octets.map(String.init)
                .joined(separator: ".")
            return zone.map { canonical + "%" + $0 } ?? canonical
        }
        if forEvidence, isUnspecified || isLoopback || isMulticast {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buffer,
                        socklen_t(INET6_ADDRSTRLEN)) != nil
        else { return nil }
        let canonical = String(cString: buffer)
        return zone.map { canonical + "%" + $0 } ?? canonical
    }
    // IPv4 literal: four decimal octets, normalised.
    let parts = lowered.split(separator: ".",
                              omittingEmptySubsequences: false)
    if parts.count == 4,
       parts.allSatisfy({ !$0.isEmpty && $0.count <= 3
           && $0.allSatisfy({ $0.isNumber }) }) {
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4,
              octets.allSatisfy({ (0...255).contains($0) })
        else { return nil }
        if forEvidence {
            // Loopback, "this network"/unspecified,
            // multicast, reserved and broadcast identify
            // no particular PC.
            if octets[0] == 127 || octets[0] == 0
                || octets[0] >= 224 {
                return nil
            }
        }
        return octets.map(String.init).joined(separator: ".")
    }
    if parts.allSatisfy({ $0.allSatisfy({ $0.isNumber }) }) {
        return nil // digits/dots that are not an IPv4 literal
    }
    // Hostname: label rules as in gpIsValidHostAddress.
    guard lowered.count <= 253 else { return nil }
    for label in lowered.split(separator: ".",
                               omittingEmptySubsequences: false) {
        if label.isEmpty || label.count > 63
            || label.hasPrefix("-") || label.hasSuffix("-")
            || label.hasPrefix("_") || label.hasSuffix("_")
            || !label.allSatisfy({ $0.isLetter || $0.isNumber
                || $0 == "-" || $0 == "_" }) {
            return nil
        }
    }
    return lowered
}

/// A host name normalised for identity comparison:
/// trimmed, whitespace-collapsed, lowercased.
func gpCanonicalHostName(_ name: String?) -> String {
    return (name ?? "").lowercased()
        .split(whereSeparator: { $0.isWhitespace })
        .joined(separator: " ")
}

// MARK: - Scroll view

/// The scroll view every GameParks screen uses. Scroll-safety for
/// the controls inside it is decided HERE, at touch-delivery level
/// — the way Apple's own list UIs do it — not inside the controls:
///
/// 1. `delaysContentTouches` is left at the iOS default (true):
///    the scroll view withholds a touch from the content while it
///    determines whether the gesture is a pan. A gesture that
///    becomes a pan is never delivered to a control at all.
/// 2. `touchesShouldCancel(in:)` returns true for EVERY content
///    view. UIKit's default returns false for UIControl instances,
///    which is why a scroll view normally lets a tracking control
///    keep its touch through a whole scroll and fire on touch-up.
///    With true, the moment the pan recogniser wins, the scroll
///    view cancels the touch inside the control: the control runs
///    its cancellation path, its tracking ends, and no
///    .touchUpInside can ever be dispatched for that touch.
///
/// Together: a scroll gesture either never reaches a control, or
/// is cancelled inside it before the finger lifts. A stationary
/// tap is delivered whole and fires exactly as it always did.
final class GPScrollView: UIScrollView {
    // A-28: the delay/cancel half of the scroll-safety guarantee is a
    // property of this class, set in its initialisers — call sites no
    // longer have to remember it.
    override init(frame: CGRect) {
        super.init(frame: frame)
        delaysContentTouches = true
        canCancelContentTouches = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delaysContentTouches = true
        canCancelContentTouches = true
    }

    override func touchesShouldCancel(in contentView: UIView) -> Bool {
        return true
    }
}

// MARK: - Base view controller

class GPBaseViewController: UIViewController, UIScrollViewDelegate {
    let scrollView = GPScrollView()
    let contentStack = UIStackView()

    /// UI-19: navigation/presentation animation honours
    /// Reduce Motion everywhere the base class drives it.
    var gpAnimated: Bool { !UIAccessibility.isReduceMotionEnabled }

    // UI-26 accepted: app UI stays portrait (approved
    // design; stream/panel/editor are landscape). Tab,
    // filter and search now restore across relaunch.
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .portrait }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = GPColor.background
        installScaffold()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // UI-25: deliver a deferred alert once, while it is
        // still recent enough to act on.
        if let deferred = gpDeferredAlert {
            gpDeferredAlert = nil
            if Date().timeIntervalSince(deferred.at) < 120 {
                presentAlert(title: deferred.title,
                             message: deferred.message,
                             buttonTitle: deferred.buttonTitle)
            }
        }
    }

    /// UI-01: a text-size change while the app is running
    /// rebuilds the dynamic content, so controls whose fonts
    /// are baked in at build time (segmented titles, the
    /// attributed computer chip, search placeholder) pick up
    /// the new category instead of staying stale until some
    /// unrelated refresh. Labels/buttons also scale live via
    /// adjustsFontForContentSizeCategory; this covers the rest.
    /// Goes through the scroll-safe path, like every other
    /// notification-driven rebuild.
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard isViewLoaded,
              previousTraitCollection?.preferredContentSizeCategory
                != traitCollection.preferredContentSizeCategory else { return }
        requestContentRebuild()
    }

    /// Pins the scroll view to the safe area and the stack inside it
    /// with the design's 20pt side padding.
    func installScaffold() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        // iOS default, deliberately: while the scroll view decides
        // whether a touch is a scroll or a tap, the touch is
        // withheld from the rows — a scroll therefore never reaches
        // a row as a press. See GPScrollView above.
        scrollView.delaysContentTouches = true
        scrollView.delegate = self
        scrollView.showsVerticalScrollIndicator = false
        view.addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.spacing = 16
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            // UI-06: cap the content column at a readable
            // 700pt, centred, instead of stretching the phone
            // layout across an iPad. On a phone the high-
            // priority width below wins and nothing changes.
            contentStack.centerXAnchor.constraint(equalTo: scrollView.frameLayoutGuide.centerXAnchor),
            contentStack.widthAnchor.constraint(lessThanOrEqualToConstant: 700),
            contentStack.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -20),
        ])
        let phoneWidth = contentStack.widthAnchor.constraint(
            equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -40)
        phoneWidth.priority = .defaultHigh
        phoneWidth.isActive = true
    }

    /// The design's screen header: big title, optional subtitle, and
    /// — on pushed screens — a visible Back button in the layout
    /// itself (the navigation bar is hidden in this app).
    func makeHeader(title: String, subtitle: String? = nil, showsBack: Bool = false,
                    backDestination: String? = nil) -> UIView {
        let container = UIStackView()
        container.axis = .vertical
        container.spacing = 4

        if showsBack {
            let back = GPGuardedButton(type: .system)
            // UI-27: the back chevron flips in RTL layouts.
            back.setTitle(traitCollection.layoutDirection == .rightToLeft
                          ? "›  Back" : "‹  Back", for: .normal)
            back.setTitleColor(GPColor.accent, for: .normal)
            back.titleLabel?.font = GPFont.body(16, weight: .semibold)
            back.contentHorizontalAlignment = .left
            // UI-33: name the destination when the caller
            // knows it ("Back to Settings"), not just "Back".
            back.accessibilityLabel = backDestination.map { "Back to \($0)" } ?? "Back"
            back.addTarget(self, action: #selector(gpGoBack), for: .touchUpInside)
            var backConstraints: [NSLayoutConstraint] = []
            back.translatesAutoresizingMaskIntoConstraints = false
            backConstraints.append(back.heightAnchor.constraint(greaterThanOrEqualToConstant: 44))
            container.addArrangedSubview(back)
            NSLayoutConstraint.activate(backConstraints)
        }

        let titleLabel = gpLabel(title, font: GPFont.display(28, weight: .extrabold), color: GPColor.textPrimary, lines: 2)
        titleLabel.accessibilityTraits.insert(.header) // UI-10
        container.addArrangedSubview(titleLabel)
        if let subtitle = subtitle {
            container.addArrangedSubview(gpLabel(subtitle, font: GPFont.body(14), color: GPColor.textSecondary, lines: 2))
        }
        return container
    }

    /// Review-12 B-M2: push only while this screen is topmost
    /// and no push/pop transition is already running — a double
    /// tap otherwise stacked two Connecting screens (and two
    /// streams fighting over the global Connection).
    /// Round-32: whether this screen is the visible one in
    /// its containment hierarchy. The tab roots live inside
    /// GPTabBarController, which is itself the navigation
    /// stack's root — so for Home/Library/Stats/Settings the
    /// navigation top is the TAB controller, never the tab
    /// root itself, and a top===self test blocked every push
    /// and presentation from those screens. The alert queue
    /// already judged visibility containment-aware
    /// (gpIsVisibleAlertContext); push/present now share it.
    var gpIsVisibleContext: Bool {
        guard view.window != nil, !isBeingDismissed else { return false }
        guard let navigation = navigationController else { return true }
        if navigation.topViewController === self { return true }
        if let tabBar = tabBarController,
           navigation.topViewController === tabBar,
           tabBar.selectedViewController === self {
            return true
        }
        return false
    }

    /// UI-16: a tap refused by the push/present guards used
    /// to vanish silently. Give a throttled haptic + spoken
    /// note instead; internal retry loops pass feedback:
    /// false so a sheet dismissal never buzzes repeatedly.
    private var gpLastGuardFeedback = Date.distantPast
    func gpGuardFeedback() {
        guard Date().timeIntervalSince(gpLastGuardFeedback) > 1.5 else { return }
        gpLastGuardFeedback = Date()
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement,
                                 argument: "Please wait — finish what's on screen first.")
        }
    }

    @discardableResult
    func gpPushOnce(_ viewController: UIViewController,
                    feedback: Bool = true) -> Bool {
        guard let navigation = navigationController,
              gpIsVisibleContext,
              navigation.transitionCoordinator == nil,
              transitionCoordinator == nil,
              // Round-30: never push under a presented (or
              // dismissing) modal — e.g. Resume tapped in the
              // running-game sheet pushed beneath that sheet.
              presentedViewController == nil,
              tabBarController?.presentedViewController == nil,
              navigation.presentedViewController == nil,
              !isBeingDismissed else {
            if feedback { gpGuardFeedback() } // UI-16
            return false
        }
        navigation.pushViewController(viewController, animated: gpAnimated)
        return true
    }

    /// Review-14 B-F5: pop only as the topmost screen with no
    /// transition running and no modal up — a double-tap (or a
    /// covered screen's stale button) popped twice / popped the
    /// screen above. Dismiss only when actually presented.
    /// Review-14: shared host-membership resolution (Home's
    /// rule) — the selected host only counts while it is still
    /// in the session's host list (identity or non-empty UUID);
    /// otherwise fall back to the first host. Library/Settings/
    /// Stats used the raw selection and kept rendering a
    /// removed PC.
    func gpCurrentHost() -> TemporaryHost? {
        let session = GPSessionController.shared()
        if let selected = session.selectedHost,
           let member = session.hosts.first(where: {
               $0 === selected
                   || (!(selected.uuid?.isEmpty ?? true) && $0.uuid == selected.uuid)
           }) {
            return member
        }
        return session.hosts.first
    }

    @objc func gpGoBack() {
        if let navigation = navigationController,
           navigation.viewControllers.count > 1 {
            guard navigation.topViewController === self,
                  navigation.transitionCoordinator == nil,
                  presentedViewController == nil,
                  !isBeingDismissed else { return }
            navigation.popViewController(animated: gpAnimated)
        } else if presentingViewController != nil, !isBeingDismissed,
                  transitionCoordinator == nil {
            dismiss(animated: gpAnimated)
        }
    }

    /// Review-14 B-F5: present once — not while already
    /// presenting, covered, or mid-transition.
    @discardableResult
    func gpPresentOnce(_ viewController: UIViewController,
                       feedback: Bool = true) -> Bool {
        // Round-32: containment-aware, like gpPushOnce — a
        // tab root presents while its tab bar is topmost.
        guard presentedViewController == nil,
              tabBarController?.presentedViewController == nil,
              navigationController?.presentedViewController == nil,
              !isBeingDismissed, !isBeingPresented,
              transitionCoordinator == nil,
              navigationController?.transitionCoordinator == nil,
              gpIsVisibleContext else {
            if feedback { gpGuardFeedback() } // UI-16
            return false
        }
        present(viewController, animated: gpAnimated)
        return true
    }

    // Round-30: one-at-a-time pending-alert queue. Alerts used
    // to be silently dropped when another alert/action sheet
    // was up or dismissing (quit-failure under the running-game
    // sheet, host-info error under an alert). They now wait
    // their turn and present once the presenter is free.
    // Round-31: the queue is bound to THIS screen (the context
    // that asked for the alert). It used to present from
    // whatever controller was topmost when the retry landed —
    // an unrelated screen the user had since opened, or the
    // stream itself — up to ~31 s later, and a burst evicted
    // the oldest (first, usually most relevant) alert. Now:
    // present only from this screen while it is the visible
    // one, never while a stream is on the stack, expire each
    // alert after 8 s, de-duplicate, and drop NEW alerts past
    // the bound instead of evicting queued ones.
    private struct GPPendingAlert {
        let title: String
        let message: String
        let buttonTitle: String
        var deadline: Date
    }
    private var gpPendingAlerts: [GPPendingAlert] = []
    private var gpAlertQueueDraining = false
    private var gpQueuedAlertUp = false
    /// Round-32: the queued alert currently on screen, so a
    /// repeat of it de-duplicates against the PRESENTED
    /// alert too — dedup used to see only the queue, so the
    /// same failure re-fired while its alert was up queued
    /// a second identical OK tap behind it.
    private var gpPresentedAlert: (title: String, message: String)?
    private static let gpAlertExpiry: TimeInterval = 8
    /// UI-25: an alert that would have been silently
    /// dropped (queue full, or its context was left past
    /// expiry) is kept here and shown once when this
    /// screen next appears, if still recent — errors are
    /// never just lost.
    private var gpDeferredAlert: (title: String, message: String,
                                  buttonTitle: String, at: Date)?

    /// Round-32: expiry is for a context the user has left,
    /// not for an alert merely blocked by a modal/transition
    /// on the still-visible screen — those alerts' deadlines
    /// extend while blocked instead of silently expiring
    /// under a sheet that stayed up past 8 s. Sweeping runs
    /// before de-duplication and the queue bound, so expired
    /// entries can neither dedup away nor crowd out a fresh
    /// alert.
    private func gpSweepPendingAlerts() {
        let now = Date()
        if gpIsVisibleAlertContext {
            // Visible but (possibly) blocked: extend, never
            // silently drop. When the presenter is free the
            // drain presents the head immediately anyway.
            for index in gpPendingAlerts.indices
            where gpPendingAlerts[index].deadline < now {
                gpPendingAlerts[index].deadline =
                    now.addingTimeInterval(Self.gpAlertExpiry)
            }
        } else {
            // UI-25: keep the first expiring alert for the
            // next appearance instead of dropping it.
            if gpDeferredAlert == nil,
               let expiring = gpPendingAlerts.first(where: { $0.deadline < now }) {
                gpDeferredAlert = (expiring.title, expiring.message,
                                   expiring.buttonTitle, now)
            }
            gpPendingAlerts.removeAll { $0.deadline < now }
        }
    }

    func presentAlert(title: String, message: String, buttonTitle: String = "OK") {
        gpSweepPendingAlerts()
        // De-duplicate against the queue, the queued alert
        // currently presented, and any directly-presented
        // alert with the same words (add-by-address, remove
        // confirmation…): the burst that produced it must
        // not stack identical OK taps.
        if gpPresentedAlert?.title == title,
           gpPresentedAlert?.message == message { return }
        for presenter in [self, tabBarController, navigationController] {
            if let current = presenter?.presentedViewController
                as? UIAlertController,
               current.title == title, current.message == message {
                return
            }
        }
        guard !gpPendingAlerts.contains(where: {
            $0.title == title && $0.message == message
        }) else { return }
        // Bound the queue by refusing new alerts, never by
        // evicting the oldest queued one. UI-25: the bound
        // is 6, and a refused alert is deferred to the
        // next appearance, not silently dropped.
        guard gpPendingAlerts.count < 6 else {
            if gpDeferredAlert == nil {
                gpDeferredAlert = (title, message, buttonTitle, Date())
            }
            return
        }
        gpPendingAlerts.append(GPPendingAlert(
            title: title, message: message,
            buttonTitle: buttonTitle,
            deadline: Date().addingTimeInterval(Self.gpAlertExpiry)))
        drainPendingAlerts()
    }

    private func drainPendingAlerts() {
        guard !gpAlertQueueDraining, !gpQueuedAlertUp,
              !gpPendingAlerts.isEmpty else { return }
        gpAlertQueueDraining = true
        attemptPendingAlert()
    }

    /// Whether this screen is the one the user is looking at:
    /// a pushed screen must be topmost; a tab root must be the
    /// selected tab with the tab bar topmost. A modal this
    /// screen presented (sheet/alert/pairing) does not change
    /// that — the presenter-free check below waits it out.
    private var gpIsVisibleAlertContext: Bool {
        return gpIsVisibleContext
    }

    /// A stream anywhere on this navigation stack: queued
    /// alerts are dropped outright rather than landing over
    /// the stream (or stale, right after it).
    private var gpStreamOnStack: Bool {
        return navigationController?.viewControllers.contains(where: {
            NSStringFromClass(type(of: $0)).contains("StreamFrame")
        }) ?? false
    }

    private func attemptPendingAlert() {
        // Round-32: sweep/extend first (see
        // gpSweepPendingAlerts) — blocked alerts on the
        // visible screen are extended, only alerts whose
        // context was left expire.
        gpSweepPendingAlerts()
        guard let next = gpPendingAlerts.first else {
            gpAlertQueueDraining = false
            return
        }
        if gpStreamOnStack {
            gpPendingAlerts.removeAll()
            gpAlertQueueDraining = false
            return
        }
        let presenterFree = gpIsVisibleAlertContext
            && presentedViewController == nil
            && tabBarController?.presentedViewController == nil
            && navigationController?.presentedViewController == nil
            && !isBeingPresented
            && transitionCoordinator == nil
            && navigationController?.transitionCoordinator == nil
        guard presenterFree else {
            // Sheet/alert up, dismissing, mid-transition, or
            // this screen is covered: wait briefly and retry.
            // While this screen stays visible the sweep above
            // extends the deadlines, so a long-lived sheet
            // cannot silently expire the alert; once the user
            // leaves this screen, the deadline runs out and
            // the sweep drops it instead of showing it late.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.attemptPendingAlert()
            }
            return
        }
        gpPendingAlerts.removeFirst()
        let alert = UIAlertController(title: next.title, message: next.message,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: next.buttonTitle, style: .default) { [weak self] _ in
            // The handler runs before dismissal completes;
            // clear our flag and let the drain retry loop
            // wait out the dismissal for any next alert.
            self?.gpQueuedAlertUp = false
            self?.gpPresentedAlert = nil
            self?.gpAlertQueueDraining = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.drainPendingAlerts()
            }
        })
        gpQueuedAlertUp = true
        gpPresentedAlert = (title: next.title, message: next.message)
        gpAlertQueueDraining = false
        present(alert, animated: true)
    }

    /// Review-12 B-L7: mirror of the engine's address parse —
    /// hostname/IPv4 with optional :port, bracketed or bare
    /// IPv6; no scheme, path, spaces or junk port.
    static func gpIsValidHostAddress(_ address: String) -> Bool {
        // Review-14 B-F8: mirror Utils exactly — ASCII only,
        // hostname label rules, digits/dots must parse as IPv4,
        // IPv6 must parse via inet_pton (zone strictly checked).
        // Longest valid form: 253-char host + root dot +
        // ":65535" (Review-26, trailing dot below).
        if address.isEmpty || address.count > 260 { return false }
        if !address.allSatisfy({ $0.isASCII }) { return false }
        if address.contains(where: { $0.isWhitespace || "/?#@\\".contains($0) }) {
            return false
        }
        func validPort(_ s: Substring) -> Bool {
            guard !s.isEmpty, s.count <= 5,
                  s.allSatisfy({ $0.isNumber && $0.isASCII }),
                  let port = Int(s) else { return false }
            return (1...65535).contains(port)
        }
        func validHost(_ s: Substring) -> Bool {
            // Review-26: mirror Utils — one trailing root dot
            // is a valid FQDN spelling ("mypc.example.com.",
            // "mypc.", "1.2.3.4."); validate the core, so
            // "..", a leading dot and an empty core stay
            // rejected and the 253 limit applies to the core.
            guard !s.isEmpty else { return false }
            let core = s.hasSuffix(".") ? s.dropLast() : s
            guard !core.isEmpty, core.count <= 253 else { return false }
            let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
            guard core.allSatisfy({ allowed.contains($0) }) else { return false }
            if core.allSatisfy({ $0.isNumber || $0 == "." }) {
                var addr = in_addr()
                return inet_pton(AF_INET, String(core), &addr) == 1
            }
            for label in core.split(separator: ".", omittingEmptySubsequences: false) {
                if label.isEmpty || label.count > 63
                    || label.hasPrefix("-") || label.hasSuffix("-")
                    || label.hasPrefix("_") || label.hasSuffix("_") {
                    return false
                }
            }
            return true
        }
        func validIPv6(_ s: Substring) -> Bool {
            var literal = String(s)
            if let zone = literal.firstIndex(of: "%") {
                let zoneName = literal[literal.index(after: zone)...]
                let zoneAllowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
                guard !zoneName.isEmpty, zoneName.count <= 16,
                      zoneName.allSatisfy({ zoneAllowed.contains($0) }) else { return false }
                // Align with Utils' GPIsValidZoneName: an
                // all-digit zone is a uint32 interface
                // index, 1...UINT_MAX — "%0" names no
                // interface and an overflowing numeric
                // zone ("%4294967297") must not alias
                // scope 1 downstream. (Address is already
                // ASCII-only, so isNumber means 0-9 here;
                // at most 16 digits fold into UInt64
                // without overflowing.)
                if zoneName.allSatisfy({ $0.isNumber }) {
                    var scopeId: UInt64 = 0
                    for digit in zoneName {
                        scopeId = scopeId * 10 + UInt64(digit.wholeNumberValue ?? 0)
                    }
                    guard scopeId >= 1, scopeId <= UInt64(UInt32.max) else { return false }
                }
                literal = String(literal[..<zone])
            }
            var addr = in6_addr()
            return inet_pton(AF_INET6, literal, &addr) == 1
        }
        if address.hasPrefix("[") {
            guard let closing = address.firstIndex(of: "]") else { return false }
            let inside = address[address.index(after: address.startIndex)..<closing]
            guard inside.contains(":"), validIPv6(inside) else { return false }
            let rest = address[address.index(after: closing)...]
            if rest.isEmpty { return true }
            guard rest.hasPrefix(":") else { return false }
            return validPort(rest.dropFirst())
        }
        if address.contains("[") || address.contains("]") { return false }
        let colons = address.filter { $0 == ":" }.count
        if colons == 0 { return validHost(Substring(address)) }
        if colons > 1 { return validIPv6(Substring(address)) }
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return validHost(parts[0]) && validPort(parts[1])
    }

    /// Manual host add, upstream's addHostClicked pattern with
    /// GameParks wording: an address field, then the engine's own
    /// discoverHost does the validation.
    func presentAddByAddress() {
        let alert = UIAlertController(
            title: "Add your PC by address",
            message: "If GameParks doesn't find your PC automatically, enter its IP address here. A cloud PC's public address or hostname works too.",
            preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "192.168.1.100"
            // URL keyboard: hostnames and address:port need letters,
            // hyphens and a colon, which the decimal pad cannot type.
            field.keyboardType = .URL
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Add", style: .default) { [weak self, weak alert] _ in
            guard let self = self else { return }
            let address = (alert?.textFields?.first?.text ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Review-12 B-L7: validate before discovery — a
            // scheme, path, space or junk port used to be
            // polled as a host forever. Bracketed IPv6
            // ([2001:db8::1]:47989) and host:port are accepted.
            guard !address.isEmpty,
                  Self.gpIsValidHostAddress(address) else {
                // Defer until this alert has finished dismissing:
                // presenting now (or on the next runloop turn)
                // finds the add alert still up/dismissing, and
                // presentAlert's no-stacking guard drops the
                // invalid-address alert silently.
                alert?.dismiss(animated: true) { [weak self] in
                    self?.presentAlert(title: "Invalid address", message: "Enter the PC's IP address, for example 192.168.1.100. A custom port looks like 192.168.1.100:47989.")
                }
                return
            }
            GPSessionController.shared().addHost(atAddress: address) { [weak self] success, error in
                guard let self = self else { return }
                if !success {
                    self.presentAlert(title: "PC not found",
                                      message: error ?? "No PC answered at that address. Check the address and that Sunshine is running.")
                }
            }
        })
        gpPresentOnce(alert) // Review-14 B-F5
    }

    // MARK: - Scroll-aware content rebuilds

    private var contentRebuildPending = false
    private var flushRecheckScheduled = false
    /// A-30: when the current deferral began; a rebuild deferred
    /// continuously for ~3 s flushes unconditionally.
    private var deferralBeganAt: Date?
    /// A-89: an offset restore is outstanding until the deferred
    /// re-clamp has run.
    private var restoreOutstanding = false
    /// B-32: generation of the latest rebuild; a deferred re-clamp
    /// may only act while its own rebuild is still the latest.
    private var rebuildGeneration = 0

    /// Screens override this to (re)build their dynamic content.
    /// Notification handlers must not call it directly — they go
    /// through requestContentRebuild() so a background refresh can
    /// never tear the screen down mid-scroll or mid-tap.
    func rebuildContent() {}

    /// Whether scrolling is in progress somewhere beyond the
    /// scaffold's own scroll view (Home's horizontal rails).
    var supplementaryScrollBusy: Bool { false }

    private var scrollBusy: Bool {
        return scrollView.isDragging || scrollView.isDecelerating || scrollView.isTracking
            || supplementaryScrollBusy
    }

    /// The notification-driven refresh entry point. While the user
    /// is dragging, coasting, or even just holding a finger on a
    /// row, the rebuild is held until the interaction fully ends:
    /// rebuilding mid-gesture destroys the view under the finger
    /// (killing or misfiring the tap) and stalls the scroll with a
    /// full teardown-and-layout pass.
    func requestContentRebuild() {
        if scrollBusy {
            if deferralBeganAt == nil { deferralBeganAt = Date() }
            contentRebuildPending = true
            scheduleFlushRecheck()
            return
        }
        performContentRebuild()
    }

    /// Rebuilds now, keeping the user's place: the scroll offset is
    /// restored afterwards (clamped to the new content size), so a
    /// background refresh never makes the page jump.
    /// The deliberate-action path: callers that are NOT responding to
    /// a background notification (an explicit user action, a deliberate
    /// refresh) may call this directly. Notification handlers and
    /// viewWillAppear go through requestContentRebuild() instead
    /// (A-31), so a pending deferred rebuild is never discarded and a
    /// rebuild never lands mid-gesture.
    func performContentRebuild() {
        contentRebuildPending = false
        deferralBeganAt = nil
        let offsetY = scrollView.contentOffset.y
        // Round-32: VoiceOver focus restoration. A rebuild
        // tears down the dynamic stack, destroying the
        // focused element; focus fell back to the top of
        // the screen on every background refresh, switch
        // toggle and notification rebuild. Capture the
        // focused element's identity before the teardown
        // and restore focus to its equivalent afterwards.
        let focusCapture = gpCaptureAccessibilityFocus()
        rebuildContent()
        view.layoutIfNeeded()
        gpRestoreAccessibilityFocus(focusCapture)
        // A-89: never fight a pull-to-refresh for the offset.
        if scrollView.refreshControl?.isRefreshing == true { return }
        clampScrollOffset(to: offsetY)
        // A-89: content height can settle after this first pass
        // (covers decoding into posters, labels re-wrapping), so
        // schedule one deferred re-clamp while this restore is
        // outstanding.
        restoreOutstanding = true
        rebuildGeneration += 1
        let generation = rebuildGeneration
        DispatchQueue.main.async { [weak self] in
            // B-32: if a newer rebuild has run since this one was
            // scheduled, its re-clamp supersedes this one — do not
            // clear its outstanding flag or clamp to this stale offset.
            guard let self = self, self.restoreOutstanding,
                  self.rebuildGeneration == generation else { return }
            self.restoreOutstanding = false
            self.view.layoutIfNeeded()
            self.clampScrollOffset(to: offsetY)
        }
    }

    // MARK: - VoiceOver focus restoration (Round-32)

    private struct GPFocusCapture {
        weak var element: UIView?
        let identifier: String?
        let identityKey: String?
        let label: String?
        let index: Int
        let sameLabelOrdinal: Int
    }

    private func gpAccessibilityElements(in root: UIView) -> [UIView] {
        var out: [UIView] = []
        func walk(_ view: UIView) {
            if view.isHidden || view.alpha <= 0.01 { return }
            if view.isAccessibilityElement { out.append(view) }
            for sub in view.subviews { walk(sub) }
        }
        walk(root)
        return out
    }

    /// The dedicated tap identity a rebuilt element can be
    /// re-matched by, where the element carries one.
    private func gpFocusIdentityKey(of element: UIView) -> String? {
        switch element {
        case let row as GPRow:
            if let key = row.appKey, !key.isEmpty { return "app:" + key }
            if let uuid = row.hostUUID, !uuid.isEmpty { return "host:" + uuid }
            if let host = row.host { return "hostObject:\(ObjectIdentifier(host))" }
            return nil
        case let card as GPCardButton:
            return card.appKey.map { "app:" + $0 }
        case let poster as GPPosterView:
            return poster.appKey.map { "app:" + $0 }
        case let appRow as GPAppRow:
            return appRow.appKey.map { "app:" + $0 }
        default:
            return nil
        }
    }

    private func gpCaptureAccessibilityFocus() -> GPFocusCapture? {
        guard UIAccessibility.isVoiceOverRunning,
              let focused = UIAccessibility.focusedElement(
                using: nil) as? UIView,
              focused.isDescendant(of: view) else { return nil }
        let elements = gpAccessibilityElements(in: view)
        guard let index = elements.firstIndex(where: { $0 === focused })
        else { return nil }
        let label = focused.accessibilityLabel
        let ordinal = elements[..<index]
            .filter { $0.accessibilityLabel == label }.count
        let identifier = focused.accessibilityIdentifier
        return GPFocusCapture(
            element: focused,
            identifier: (identifier?.isEmpty ?? true) ? nil : identifier,
            identityKey: gpFocusIdentityKey(of: focused),
            label: (label?.isEmpty ?? true) ? nil : label,
            index: index, sameLabelOrdinal: ordinal)
    }

    private func gpRestoreAccessibilityFocus(_ capture: GPFocusCapture?) {
        guard let capture = capture,
              UIAccessibility.isVoiceOverRunning else { return }
        // The focused element survived the rebuild (header,
        // search field, chips): focus was never lost, and
        // posting would only re-announce it.
        if let element = capture.element,
           element.isDescendant(of: view), element.window != nil {
            return
        }
        let elements = gpAccessibilityElements(in: view)
        guard !elements.isEmpty else { return }
        var target: UIView?
        // UI-18: a unique stable identifier wins (switch
        // rows/segmented/steppers/sliders carry one now);
        // the app/host identity key breaks identifier ties.
        if let identifier = capture.identifier {
            let matches = elements.filter {
                $0.accessibilityIdentifier == identifier
            }
            if matches.count == 1 { target = matches.first }
        }
        if target == nil, let identityKey = capture.identityKey {
            target = elements.first {
                gpFocusIdentityKey(of: $0) == identityKey
            }
        }
        if target == nil, let identifier = capture.identifier {
            target = elements.first {
                $0.accessibilityIdentifier == identifier
            }
        }
        if target == nil, let label = capture.label {
            let matches = elements.filter {
                $0.accessibilityLabel == label
            }
            if !matches.isEmpty {
                target = matches[min(capture.sameLabelOrdinal,
                                     matches.count - 1)]
            }
        }
        // The focused item itself is gone: land on whatever
        // now sits at its place in the order, not the top.
        let resolved = target
            ?? elements[min(capture.index, elements.count - 1)]
        // Keep the restored element on screen if the content
        // shifted under it.
        let frameInScroll = resolved.convert(resolved.bounds,
                                             to: scrollView)
        if !scrollView.bounds.intersects(frameInScroll) {
            scrollView.scrollRectToVisible(frameInScroll,
                                           animated: false)
        }
        UIAccessibility.post(notification: .layoutChanged,
                             argument: resolved)
    }

    private func clampScrollOffset(to offsetY: CGFloat) {
        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height
                       + scrollView.adjustedContentInset.bottom)
        scrollView.contentOffset.y = min(max(offsetY, minY), maxY)
    }

    private func flushPendingContentRebuild() {
        if contentRebuildPending && !scrollBusy {
            performContentRebuild()
        }
    }

    /// A deferred rebuild normally flushes from the scroll-end
    /// delegate callbacks below. A touch that never becomes a drag
    /// (a held finger) produces no such callback, so a deferred
    /// rebuild also re-checks shortly after being held — and keeps
    /// re-checking while the interaction genuinely continues.
    private func scheduleFlushRecheck() {
        guard !flushRecheckScheduled else { return }
        flushRecheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }
            self.flushRecheckScheduled = false
            // A-30: a deferral deadline — after ~3 s of continuous
            // deferral, flush unconditionally rather than polling
            // (and showing stale content) forever.
            let deadlinePassed = self.deferralBeganAt.map { Date().timeIntervalSince($0) >= 3.0 } ?? false
            if self.contentRebuildPending && self.scrollBusy && !deadlinePassed {
                self.scheduleFlushRecheck()
            } else if deadlinePassed {
                self.performContentRebuild()
            } else {
                self.flushPendingContentRebuild()
            }
        }
    }

    // A-88: deliberate coupling — these callbacks intentionally do
    // NOT check which scroll view ended. Home assigns its horizontal
    // rails' delegate to the same controller, and a rail ending is
    // exactly what must flush a rail-deferred rebuild. Safety does
    // not rest on the identity check: flushPendingContentRebuild()
    // re-checks scrollBusy (page + supplementary rails) before
    // rebuilding.
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            flushPendingContentRebuild()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        flushPendingContentRebuild()
    }
}

// MARK: - Control base classes

/// Plain UIKit controls. These classes carry no touch logic of
/// their own — scroll-safety is not, and cannot be, a control's
/// job: by the time a control sees a touch, UIKit has already
/// decided to deliver it. The guarantee that a scroll never fires
/// a control lives in GPScrollView (delaysContentTouches at the
/// iOS default + touches cancelled in content views when a pan
/// wins). The names are kept from the release that tried to guard
/// inside the controls, so every call site stays untouched.
class GPGuardedControl: UIControl {
    // Round-32: VoiceOver semantics for every custom
    // control. A disabled control must carry .notEnabled
    // (the reconnect row disabled itself visually while
    // VoiceOver still heard an ordinary button), and
    // double-tap activation must fire the same
    // .touchUpInside a finger tap fires.
    override var isEnabled: Bool {
        didSet { gpSyncNotEnabledTrait() }
    }

    func gpSyncNotEnabledTrait() {
        if isEnabled {
            accessibilityTraits.remove(.notEnabled)
        } else {
            accessibilityTraits.insert(.notEnabled)
        }
    }

    /// Set the base traits without losing the disabled
    /// trait a prior isEnabled=false applied.
    func gpSetBaseAccessibilityTraits(_ traits: UIAccessibilityTraits) {
        accessibilityTraits = traits
        gpSyncNotEnabledTrait()
    }

    override func accessibilityActivate() -> Bool {
        guard isEnabled, isUserInteractionEnabled,
              accessibilityTraits.contains(.button) else { return false }
        sendActions(for: .touchUpInside)
        return true
    }
}

/// A segmented control changes a setting, so it matters that it
/// is a plain control inside a GPScrollView: a scroll gesture is
/// withheld from it, or cancelled inside it, before it can act.
class GPGuardedSegmentedControl: UISegmentedControl {
    /// UI-01: segment titles cannot wrap, so their Dynamic
    /// Type growth is capped (more segments, lower cap)
    /// instead of truncating every title at AX sizes. The
    /// cap is set by gpSegmented from the item count; every
    /// other label on the screen scales without a cap.
    var gpMaxTitlePointSize: CGFloat = 20

    func gpApplyDynamicTypeTitles() {
        setTitleTextAttributes(
            [.foregroundColor: GPColor.textPrimary,
             .font: capped(GPFont.body(13, weight: .semibold))],
            for: .normal)
        setTitleTextAttributes(
            [.foregroundColor: GPColor.onAccent,
             .font: capped(GPFont.body(13, weight: .bold))],
            for: .selected)
        invalidateIntrinsicContentSize()
    }

    private func capped(_ font: UIFont) -> UIFont {
        font.pointSize > gpMaxTitlePointSize
            ? font.withSize(gpMaxTitlePointSize) : font
    }

    /// Segmented controls have no adjustsFontForContentSize-
    /// Category label to rescale, so re-apply the (capped)
    /// title fonts when the text size changes under us.
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory
            != traitCollection.preferredContentSizeCategory {
            gpApplyDynamicTypeTitles()
        }
    }
}

/// The same reasoning for steppers: their value changes are
/// dispatched while a touch is being tracked, so the only safe
/// place to stop a scroll from reaching one is before delivery —
/// which is what GPScrollView does.
class GPGuardedStepper: UIStepper {
    // A-29: non-continuous, so a value change is dispatched only on
    // touch-up — which a scroll-cancelled touch never reaches. This
    // closes the rest-then-scroll window GPScrollView alone leaves.
    override init(frame: CGRect) {
        super.init(frame: frame)
        isContinuous = false
        // UI-09: 44pt hit height (the visual stepper is
        // ~29pt); the frame grows, the glyphs do not.
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isContinuous = false
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    }
}

/// Buttons: plain UIButton inside a GPScrollView.
class GPGuardedButton: UIButton {
    // Round-32: same .notEnabled sync as GPGuardedControl
    // (chips and plain buttons disable too).
    override var isEnabled: Bool {
        didSet {
            if isEnabled {
                accessibilityTraits.remove(.notEnabled)
            } else {
                accessibilityTraits.insert(.notEnabled)
            }
        }
    }

    /// UI-01: capsule buttons (hero Play pill, computer chip,
    /// filter chips) keep fully rounded ends when Dynamic
    /// Type grows their height past the design height.
    var gpCapsuleCornerRadius = false

    private var gpLastLayoutWidth: CGFloat = 0

    /// UI-01: every GameParks button scales with Dynamic Type
    /// and wraps its title instead of clipping inside a fixed
    /// height. Configured on window entry so no call site can
    /// forget it (UIButton(type:) bypasses init(frame:)).
    override func didMoveToWindow() {
        super.didMoveToWindow()
        titleLabel?.adjustsFontForContentSizeCategory = true
        titleLabel?.numberOfLines = 0
        titleLabel?.lineBreakMode = .byWordWrapping
        invalidateIntrinsicContentSize()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory
            != traitCollection.preferredContentSizeCategory {
            invalidateIntrinsicContentSize()
        }
    }

    /// UIButton's intrinsic height only ever budgets one title
    /// line, so a title that wraps at AX sizes (or in a narrow
    /// row) clipped vertically. Budget the wrapped title at
    /// the width layout actually gave us, plus the insets.
    override var intrinsicContentSize: CGSize {
        var size = super.intrinsicContentSize
        guard let titleLabel = titleLabel, bounds.width > 0 else { return size }
        let available = bounds.width
            - contentEdgeInsets.left - contentEdgeInsets.right
        guard available > 0 else { return size }
        let fitted = titleLabel.sizeThatFits(
            CGSize(width: available, height: .greatestFiniteMagnitude))
        size.height = max(size.height, fitted.height
            + contentEdgeInsets.top + contentEdgeInsets.bottom)
        return size
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if gpCapsuleCornerRadius, bounds.height > 0 {
            layer.cornerRadius = bounds.height / 2
        }
        // A new width can change how many lines the title
        // wraps to; re-budget the height for it. Terminates:
        // the height change alone does not move the width.
        if bounds.width > 0, abs(bounds.width - gpLastLayoutWidth) > 0.5 {
            gpLastLayoutWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }
}

// MARK: - Buttons

func gpPrimaryButton(_ title: String) -> UIButton {
    let button = GPGuardedButton(type: .system)
    button.setTitle(title, for: .normal)
    button.setTitleColor(GPColor.onAccent, for: .normal)
    button.titleLabel?.font = GPFont.display(16, weight: .bold)
    button.backgroundColor = GPColor.accent
    button.layer.cornerRadius = 14
    // UI-01: 52 is the design height, not a ceiling — the
    // insets give the (wrapping, scaling) title room to grow
    // the button at large text sizes instead of clipping.
    button.contentEdgeInsets = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
    button.translatesAutoresizingMaskIntoConstraints = false
    button.heightAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
    return button
}

func gpSecondaryButton(_ title: String) -> UIButton {
    let button = GPGuardedButton(type: .system)
    button.setTitle(title, for: .normal)
    button.setTitleColor(GPColor.textPrimary, for: .normal)
    button.titleLabel?.font = GPFont.body(15, weight: .semibold)
    button.backgroundColor = GPColor.panelRaised
    button.layer.cornerRadius = 14
    // UI-01: as gpPrimaryButton — 48 minimum, grows with text.
    button.contentEdgeInsets = UIEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
    button.translatesAutoresizingMaskIntoConstraints = false
    button.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
    return button
}

// MARK: - Card button

/// A tappable panel card. Content goes into `stack`.
final class GPCardButton: GPGuardedControl {
    let stack = UIStackView()
    /// A-27: dedicated tap identity, so it no longer rides on
    /// accessibilityIdentifier.
    var appKey: String?
    /// Round-30: a card that only displays facts must not pose
    /// as a button (highlight + VoiceOver button trait with no
    /// action). Info cards are non-interactive static text.
    var isInfoOnly: Bool = false {
        didSet {
            isUserInteractionEnabled = !isInfoOnly
            gpSetBaseAccessibilityTraits(isInfoOnly ? [.staticText] : [.button])
        }
    }

    /// A-27: spoken label assembled from the card's visible labels.
    override var accessibilityLabel: String? {
        get {
            let texts = Self.labelTexts(in: stack)
            return texts.isEmpty ? nil : texts.joined(separator: ", ")
        }
        set { }
    }

    private static func labelTexts(in view: UIView) -> [String] {
        // Round-31: a real button inside the card (the hero
        // Play pill) is a separate action, exposed as a
        // VoiceOver custom action by the screen — its title
        // must not be folded into the card's own label, where
        // "…, Play" was spoken but double-tap opened the game
        // page instead of playing.
        if view is UIButton { return [] }
        var out: [String] = []
        if let label = view as? UILabel, let text = label.text, !text.isEmpty { out.append(text) }
        for sub in view.subviews { out += labelTexts(in: sub) }
        return out
    }

    init() {
        super.init(frame: .zero)
        backgroundColor = GPColor.panel
        layer.cornerRadius = 20
        isAccessibilityElement = true
        gpSetBaseAccessibilityTraits([.button])
        stack.axis = .vertical
        stack.spacing = 6
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Round-30: a real button inside the card (the hero
    /// Play pill) gets its taps; every other point in the
    /// card is the card's own tap, even where stack views
    /// or labels cover it.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
              self.point(inside: point, with: event) else {
            return nil
        }
        let hit = super.hitTest(point, with: event)
        if let button = hit as? UIButton, button !== self {
            return button
        }
        return self
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.75 : 1.0 }
    }
}

// MARK: - Rows

/// A tappable settings/list row: title, subtitle, optional value and
/// chevron.
final class GPRow: GPGuardedControl {
    let titleLabel = gpLabel(nil, font: GPFont.body(16, weight: .semibold), color: GPColor.textPrimary, lines: 2)
    let subtitleLabel = gpLabel(nil, font: GPFont.body(13), color: GPColor.textSecondary, lines: 2)
    // UI-13: the value wraps (2 lines) instead of
    // truncating long summaries against the title.
    let valueLabel = gpLabel(nil, font: GPFont.body(14, weight: .semibold), color: GPColor.textSecondary, lines: 2)
    private let chevronLabel = gpLabel("›", font: GPFont.display(20, weight: .bold), color: GPColor.textFaint, lines: 1)
    /// A-27: dedicated tap identity where a row represents an app.
    var appKey: String?
    /// A-27: dedicated tap identity where a row represents a host
    /// (Settings host rows) — identity never rides on
    /// accessibilityIdentifier.
    var hostUUID: String?
    /// Review-11 B-L2: the host object itself, carried on the
    /// row. A nil/empty UUID cannot identify a host (the tap
    /// lookup matched the first nil/empty-UUID host), so the
    /// row carries the object and only re-resolves by UUID
    /// when the UUID is usable.
    var host: TemporaryHost?
    /// Round-30: fact rows (server, connection, controller,
    /// most-played…) are not buttons — no highlight, no
    /// VoiceOver button trait, no tap target expected.
    var isInfoOnly: Bool = false {
        didSet {
            isUserInteractionEnabled = !isInfoOnly
            gpSetBaseAccessibilityTraits(isInfoOnly ? [.staticText] : [.button])
        }
    }

    /// A-27: spoken label/value from the visible title, subtitle
    /// and value.
    override var accessibilityLabel: String? {
        get { [titleLabel.text, subtitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ") }
        set { }
    }
    override var accessibilityValue: String? {
        get { valueLabel.text }
        set { }
    }

    init(showsChevron: Bool = true) {
        super.init(frame: .zero)
        backgroundColor = GPColor.panel
        layer.cornerRadius = 16

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.isUserInteractionEnabled = false

        let row = UIStackView(arrangedSubviews: [textStack, valueLabel])
        if showsChevron {
            row.addArrangedSubview(chevronLabel)
        }
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 56),
        ])
        subtitleLabel.isHidden = true
        // UI-13 (was A-82 required): neither side may crush
        // the other — title and value both wrap.
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        valueLabel.textAlignment = .right
        isAccessibilityElement = true
        gpSetBaseAccessibilityTraits([.button])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var subtitle: String? {
        didSet {
            subtitleLabel.text = subtitle
            subtitleLabel.isHidden = subtitle?.isEmpty ?? true
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // UI-18: stable identifier from the (stable) title,
        // unless the caller set an app/host identity.
        if (accessibilityIdentifier?.isEmpty ?? true),
           let title = titleLabel.text, !title.isEmpty {
            accessibilityIdentifier = "row:" + title
        }
        // UI-27: chevron points the reading direction.
        chevronLabel.text = effectiveUserInterfaceLayoutDirection == .rightToLeft
            ? "‹" : "›"
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.75 : 1.0 }
    }
}

/// A row with a switch. The whole row is the control; the switch is
/// display-only, so a tap anywhere flips it.
final class GPSwitchRow: GPGuardedControl {
    // UI-01: title wraps and the row grows at AX sizes
    // (height is already >= 56) instead of truncating.
    let titleLabel = gpLabel(nil, font: GPFont.body(16, weight: .semibold), color: GPColor.textPrimary, lines: 0)
    let subtitleLabel = gpLabel(nil, font: GPFont.body(13), color: GPColor.textSecondary, lines: 2)
    let toggle = UISwitch()
    var onToggle: ((Bool) -> Void)?

    /// A-27: the row itself is the accessibility element; the
    /// display-only switch's state is spoken as the row's value.
    override var accessibilityLabel: String? {
        get { [titleLabel.text, subtitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ") }
        set { }
    }
    override var accessibilityValue: String? {
        get { isOn ? "On" : "Off" }
        set { }
    }

    init() {
        super.init(frame: .zero)
        backgroundColor = GPColor.panel
        layer.cornerRadius = 16

        toggle.onTintColor = GPColor.accent
        toggle.isUserInteractionEnabled = false
        // Round-32: the row is the one VoiceOver element;
        // the display-only switch must not appear as a
        // second, unlabelled switch beside it.
        toggle.isAccessibilityElement = false

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.isUserInteractionEnabled = false

        let row = UIStackView(arrangedSubviews: [textStack, toggle])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 56),
        ])
        subtitleLabel.isHidden = true
        isAccessibilityElement = true
        gpSetBaseAccessibilityTraits([.button])
        // Round-32: switch semantics — the value speaks
        // On/Off (accessibilityValue above) and the hint
        // says double-tap toggles, like a real switch.
        accessibilityHint = "Double tap to toggle"
        addTarget(self, action: #selector(rowTapped), for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var subtitle: String? {
        didSet {
            subtitleLabel.text = subtitle
            subtitleLabel.isHidden = subtitle?.isEmpty ?? true
        }
    }

    var isOn: Bool {
        get { toggle.isOn }
        set { toggle.isOn = newValue }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // UI-18: stable identifier from the title — the
        // subtitle/value change on toggle, the title does not.
        if (accessibilityIdentifier?.isEmpty ?? true),
           let title = titleLabel.text, !title.isEmpty {
            accessibilityIdentifier = "switch:" + title
        }
    }

    @objc private func rowTapped() {
        toggle.isOn.toggle()
        onToggle?(toggle.isOn)
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.85 : 1.0 }
    }
}

// MARK: - Section header

func gpSectionHeader(_ title: String, subtitle: String? = nil) -> UIView {
    let stack = UIStackView()
    stack.axis = .vertical
    stack.spacing = 2
    // UI-01: headers wrap at AX sizes instead of truncating.
    let titleLabel = gpLabel(title, font: GPFont.display(19, weight: .bold), color: GPColor.textPrimary, lines: 0)
    titleLabel.accessibilityTraits.insert(.header) // UI-10: headings rotor
    stack.addArrangedSubview(titleLabel)
    if let subtitle = subtitle {
        stack.addArrangedSubview(gpLabel(subtitle, font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
    }
    return stack
}

// MARK: - Poster

/// A game poster: bundled cover art when we have it, otherwise a
/// title tile in the design's panel tone. Fixed 2:3-ish art area.
final class GPPosterView: GPGuardedControl {
    /// A-27: dedicated tap identity (accessibilityIdentifier is
    /// still set by callers for compatibility, but handlers read this).
    var appKey: String?
    private let artContainer = UIView()
    private let imageView = UIImageView()
    private let tileLabel = gpLabel(nil, font: GPFont.display(15, weight: .bold), color: GPColor.textPrimary, lines: 3)
    let nameLabel = gpLabel(nil, font: GPFont.body(13, weight: .semibold), color: GPColor.textPrimary, lines: 2)
    let subtitleLabel = gpLabel(nil, font: GPFont.body(11), color: GPColor.textSecondary, lines: 1)

    init() {
        super.init(frame: .zero)
        artContainer.backgroundColor = GPColor.panelRaised
        artContainer.layer.cornerRadius = 14
        artContainer.clipsToBounds = true
        artContainer.isUserInteractionEnabled = false

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        artContainer.addSubview(imageView)

        tileLabel.textAlignment = .center
        tileLabel.translatesAutoresizingMaskIntoConstraints = false
        artContainer.addSubview(tileLabel)

        let stack = UIStackView(arrangedSubviews: [artContainer, nameLabel, subtitleLabel])
        stack.axis = .vertical
        stack.spacing = 5
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            artContainer.heightAnchor.constraint(equalTo: artContainer.widthAnchor, multiplier: 1.42),
            imageView.topAnchor.constraint(equalTo: artContainer.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: artContainer.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: artContainer.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: artContainer.trailingAnchor),
            tileLabel.centerYAnchor.constraint(equalTo: artContainer.centerYAnchor),
            tileLabel.leadingAnchor.constraint(equalTo: artContainer.leadingAnchor, constant: 10),
            tileLabel.trailingAnchor.constraint(equalTo: artContainer.trailingAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(name: String, subtitle: String?, cover: UIImage?) {
        nameLabel.text = name
        subtitleLabel.text = subtitle
        subtitleLabel.isHidden = subtitle?.isEmpty ?? true
        accessibilityLabel = [name, subtitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        isAccessibilityElement = true
        gpSetBaseAccessibilityTraits([.button])
        if let cover = cover {
            imageView.image = cover
            imageView.isHidden = false
            tileLabel.isHidden = true
        } else {
            imageView.image = nil
            imageView.isHidden = true
            tileLabel.text = name
            tileLabel.isHidden = false
        }
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.75 : 1.0 }
    }
}

/// A horizontal app row for lists: small art, name, source line,
/// chevron.
final class GPAppRow: GPGuardedControl {
    /// A-27: dedicated tap identity (see GPPosterView).
    var appKey: String?
    private let imageView = UIImageView()
    private let tileLabel = gpLabel(nil, font: GPFont.display(11, weight: .bold), color: GPColor.textPrimary, lines: 2)
    let nameLabel = gpLabel(nil, font: GPFont.body(15, weight: .semibold), color: GPColor.textPrimary, lines: 2)
    // UI-13: pinned badge + per-game + source needs 2 lines.
    let subtitleLabel = gpLabel(nil, font: GPFont.body(12), color: GPColor.textSecondary, lines: 2)

    init() {
        super.init(frame: .zero)
        backgroundColor = GPColor.panel
        layer.cornerRadius = 16

        let art = UIView()
        art.layer.cornerRadius = 10
        art.clipsToBounds = true
        art.backgroundColor = GPColor.panelRaised
        art.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        art.addSubview(imageView)
        tileLabel.textAlignment = .center
        tileLabel.translatesAutoresizingMaskIntoConstraints = false
        art.addSubview(tileLabel)

        let textStack = UIStackView(arrangedSubviews: [nameLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2

        let chevron = gpLabel("›", font: GPFont.display(20, weight: .bold), color: GPColor.textFaint, lines: 1)

        let row = UIStackView(arrangedSubviews: [art, textStack, chevron])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            art.widthAnchor.constraint(equalToConstant: 46),
            art.heightAnchor.constraint(equalToConstant: 62),
            imageView.topAnchor.constraint(equalTo: art.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: art.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: art.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: art.trailingAnchor),
            tileLabel.centerYAnchor.constraint(equalTo: art.centerYAnchor),
            tileLabel.leadingAnchor.constraint(equalTo: art.leadingAnchor, constant: 3),
            tileLabel.trailingAnchor.constraint(equalTo: art.trailingAnchor, constant: -3),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(name: String, subtitle: String?, cover: UIImage?) {
        nameLabel.text = name
        subtitleLabel.text = subtitle
        subtitleLabel.isHidden = subtitle?.isEmpty ?? true
        accessibilityLabel = [name, subtitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        isAccessibilityElement = true
        gpSetBaseAccessibilityTraits([.button])
        if let cover = cover {
            imageView.image = cover
            imageView.isHidden = false
            tileLabel.isHidden = true
        } else {
            imageView.image = nil
            imageView.isHidden = true
            tileLabel.text = name
            tileLabel.isHidden = false
        }
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.75 : 1.0 }
    }
}

// MARK: - Chips

final class GPChipButton: GPGuardedButton {
    var chipSelected: Bool = false {
        didSet { refreshStyle() }
    }
    private let baseTitle: String

    init(title: String) {
        baseTitle = title
        super.init(frame: .zero)
        setTitle(title, for: .normal)
        accessibilityLabel = title
        titleLabel?.font = GPFont.body(13, weight: .semibold)
        layer.cornerRadius = 22
        gpCapsuleCornerRadius = true // UI-01: stays a capsule as it grows
        contentEdgeInsets = UIEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        refreshStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refreshStyle() {
        // A-27: selection is state, not just colour.
        isSelected = chipSelected
        if chipSelected {
            accessibilityTraits.insert(.selected)
        } else {
            accessibilityTraits.remove(.selected)
        }
        // UI-34: selection is not colour-only — a checkmark
        // (and the .selected trait above) marks it too.
        setTitle(chipSelected ? "✓ " + baseTitle : baseTitle, for: .normal)
        if chipSelected {
            backgroundColor = GPColor.accent
            setTitleColor(GPColor.onAccent, for: .normal)
        } else {
            backgroundColor = GPColor.panelRaised
            setTitleColor(GPColor.textPrimary, for: .normal)
        }
    }
}

// MARK: - Empty / message state

/// A panel that explains a state and offers the way forward — the
/// app never shows a silent blank screen.
final class GPMessageView: UIView {
    let titleLabel = gpLabel(nil, font: GPFont.display(17, weight: .bold), color: GPColor.textPrimary, lines: 0)
    let messageLabel = gpLabel(nil, font: GPFont.body(14), color: GPColor.textSecondary, lines: 0)
    // A-110: no default action title — a caller that wants a button
    // passes an explicit title to configure(...); with none, the
    // button stays hidden instead of offering a misleading "Retry".
    let actionButton = gpSecondaryButton("")

    init() {
        super.init(frame: .zero)
        backgroundColor = GPColor.panel
        layer.cornerRadius = 20
        actionButton.isHidden = true
        let stack = UIStackView(arrangedSubviews: [titleLabel, messageLabel, actionButton])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, message: String, actionTitle: String?) {
        titleLabel.text = title
        titleLabel.accessibilityTraits.insert(.header) // UI-33
        messageLabel.text = message
        if let actionTitle = actionTitle {
            actionButton.setTitle(actionTitle, for: .normal)
            // UI-33: the action speaks with its context, so
            // repeated "Try again"s are distinguishable.
            actionButton.accessibilityLabel = "\(actionTitle) — \(title)"
            actionButton.isHidden = false
        } else {
            actionButton.isHidden = true
        }
    }
}

/// UI-25: long instructions in a scrollable sheet with a
/// copyable body and a pinned Done — not an action-sheet
/// message that truncates at AX sizes and can't be copied.
final class GPTextSheetViewController: GPBaseViewController {
    private let sheetTitle: String
    private let body: String
    private let copyText: String?

    init(title: String, body: String, copyText: String? = nil) {
        sheetTitle = title
        self.body = body
        self.copyText = copyText
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        if let sheet = sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        contentStack.addArrangedSubview(makeHeader(title: sheetTitle))
        let textView = UITextView()
        textView.text = body
        textView.isEditable = false
        textView.isSelectable = true
        textView.backgroundColor = GPColor.panel
        textView.textColor = GPColor.textPrimary
        textView.font = GPFont.body(15)
        textView.adjustsFontForContentSizeCategory = true
        textView.layer.cornerRadius = 16
        textView.textContainerInset = UIEdgeInsets(
            top: 14, left: 12, bottom: 14, right: 12)
        textView.accessibilityLabel = body
        contentStack.addArrangedSubview(textView)
        textView.heightAnchor.constraint(
            greaterThanOrEqualToConstant: 220).isActive = true
        if copyText != nil {
            let copy = gpSecondaryButton("Copy instructions")
            copy.addTarget(self, action: #selector(copyTapped),
                           for: .touchUpInside)
            contentStack.addArrangedSubview(copy)
        }
        let done = gpPrimaryButton("Done")
        done.addTarget(self, action: #selector(doneTapped),
                       for: .touchUpInside)
        // Pinned below the scroll view, always reachable:
        // retire the scaffold's bottom pin first.
        for constraint in view.constraints
        where (constraint.firstItem as? UIView) === scrollView
            && constraint.firstAttribute == .bottom {
            constraint.isActive = false
        }
        done.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(done)
        NSLayoutConstraint.activate([
            done.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            done.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            done.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            scrollView.bottomAnchor.constraint(
                equalTo: done.topAnchor, constant: -12),
        ])
    }

    @objc private func copyTapped() {
        UIPasteboard.general.string = copyText ?? body
        UIAccessibility.post(notification: .announcement,
                             argument: "Instructions copied")
    }

    @objc private func doneTapped() { dismiss(animated: gpAnimated) }
}

// MARK: - Hidden apps & classic overrides (Round-30)

/// GPCatalog (not editable in this pass) filters Sunshine-
/// hidden apps out of every list and classifies classics from
/// a hard-coded title list that misses some of Glenda's own
/// installs (King of the Road, Midtown Madness, Stronghold…).
/// These device-local overrides sit on top of it: a hidden app
/// can be shown in GameParks again (Library's Hidden section /
/// the game page), and any game's classic shelf can be set
/// per game. Neither touches Sunshine or the host.
enum GPAppPrefs {
    /// Audit D-08: caches + read-modify-write setters are
    /// not thread-safe; every entry point takes this
    /// (recursive: setters call the cached readers).
    private static let lock = NSRecursiveLock()
    private static let shownHiddenKey = "GPShownHiddenAppKeysV1"
    private static let classicOverrideKey = "GPClassicOverrideV1"

    // Round-31: both stores are read per app on every screen
    // rebuild (visibleApps/isClassic filter the whole list),
    // so they are decoded once and cached; the setters below
    // are the only writers and keep cache and defaults in
    // step. (Favourites have the same shape but live in
    // GPCatalog — reported to that worker, not duplicated
    // here.)
    private static var shownHiddenCache: [String]?
    private static var classicOverrideCache: [String: Bool]?
    /// Stored keys in raw and canonical spelling, for
    /// alias matching without re-canonicalising the whole
    /// store per app per render. Rebuilt wherever the
    /// caches above are written (load and the setters,
    /// the only writers).
    private static var shownHiddenMatchCache: Set<String>?
    private static var classicCanonicalCache: [String: Bool]?
    /// Alias lists per current key, cached against the
    /// form list they were derived from.
    private static var keyAliasCache: [String: (
        forms: [String], aliases: [String])] = [:]

    private static func shownHiddenKeys() -> [String] {
        if let cached = shownHiddenCache { return cached }
        // D-04: per-element decode — stringArray(forKey:)
        // returns nil for the whole array when one element
        // is mistyped, and the next toggle then overwrote
        // every shown-hidden key.
        let keys = (UserDefaults.standard.array(forKey: shownHiddenKey)
            ?? []).compactMap { $0 as? String }
        shownHiddenCache = keys
        shownHiddenMatchCache = Set(keys + keys.map(canonicalAppKey))
        return keys
    }

    private static func classicOverrides() -> [String: Bool] {
        if let cached = classicOverrideCache { return cached }
        // D-04: per-entry decode; one mistyped entry must
        // not void (and then overwrite) every override.
        var overrides: [String: Bool] = [:]
        for (key, value) in GPPersistedValue.rawDictionary(
            forKey: classicOverrideKey) {
            if let parsed = GPPersistedValue.bool(value) {
                overrides[key] = parsed
            }
        }
        classicOverrideCache = overrides
        rebuildClassicCanonicalCache(overrides)
        return overrides
    }

    private static func rebuildClassicCanonicalCache(
        _ overrides: [String: Bool]) {
        var canonical: [String: Bool] = [:]
        // Legacy spellings first, exact canonical spellings
        // last, so a current-form override wins over a
        // legacy-spelled one canonicalising to the same key.
        for (storedKey, value) in overrides
        where canonicalAppKey(storedKey) != storedKey {
            canonical[canonicalAppKey(storedKey)] = value
        }
        for (storedKey, value) in overrides
        where canonicalAppKey(storedKey) == storedKey {
            canonical[storedKey] = value
        }
        classicCanonicalCache = canonical
    }

    // Round-32: UUID-less identity stability. The catalog
    // keys a UUID-less host by MAC, else address, else
    // name (nouuid:mac:/addr:/name:), but stored prefs —
    // and, via GPStats, playtime — may carry the older
    // nouuid:<name>|<raw MAC or address> form, a spelling
    // variant of the current form, or a UUID-less form
    // from before the host gained a UUID. canonicalAppKey
    // maps every recognisable stored form onto the
    // current identity form, so a key-only lookup matches;
    // keyAliases adds the catalog's host-aware enumeration
    // for the forms a key alone cannot resolve (a gained
    // UUID, a non-identity MAC/address tail). Setters
    // rewrite to the current key, migrating the entry.
    static func canonicalAppKey(_ key: String) -> String {
        let prefix = key.hasPrefix("v2|") ? "v2|" : ""
        let rest = prefix.isEmpty ? key : String(key.dropFirst(3))
        guard rest.hasPrefix("nouuid:") else { return key }
        // Segments after the host component: the app
        // component, plus the app name in the v2 format.
        // The identity segment must leave that many behind
        // it — otherwise an app id that happens to look
        // like a MAC/address is mistaken for the host.
        let tailCount = prefix.isEmpty ? 1 : 2
        let body = String(rest.dropFirst("nouuid:".count))

        // Current forms, re-canonicalised: a stored
        // spelling from the laxer first cut (single-digit
        // MAC groups, a port or expanded IPv6 in the
        // address, uncollapsed name whitespace) must land
        // on the form a lookup builds today. A segment
        // that is not a usable identity (multicast MAC,
        // loopback address) is left exactly as stored —
        // only the host-aware enumeration can claim it,
        // by the name the old key carried alongside.
        for form in ["mac:", "addr:"] where body.hasPrefix(form) {
            let afterForm = String(body.dropFirst(form.count))
            let segment = afterForm
                .split(separator: "|", maxSplits: 1,
                       omittingEmptySubsequences: false)
            guard segment.count == 2 else { return key }
            let identity = String(segment[0])
            let tail = "|" + String(segment[1])
            if form == "mac:" {
                guard let digits = gpMACDigitsForMigration(identity),
                      gpIsIdentityMACDigits(digits) else { return key }
                return prefix + "nouuid:mac:" + gpColonMAC(digits) + tail
            }
            guard let address = gpCanonicalAddress(identity,
                                                   forEvidence: true)
            else { return key }
            return prefix + "nouuid:addr:" + address + tail
        }
        if body.hasPrefix("name:") {
            let segments = String(body.dropFirst("name:".count))
                .components(separatedBy: "|")
            guard segments.count > tailCount else { return key }
            let name = gpCanonicalHostName(
                segments.dropLast(tailCount).joined(separator: "|"))
            guard !name.isEmpty else { return key }
            return prefix + "nouuid:name:" + name + "|"
                + segments.suffix(tailCount).joined(separator: "|")
        }
        if body.hasPrefix("object:") { return key }

        // Pre-Review-32 form:
        // nouuid:<name>|<mac-or-address>|<appID>|<appName>,
        // including the intermediate canonicalisation
        // nouuid:<canonical name>|<mac digits or canonical
        // address>|… a stored record may already carry.
        // The name itself may contain "|", so the identity
        // segment is the strongest candidate that leaves
        // the app tail behind it: MAC first (a name segment
        // can look like a hostname), then an IP literal,
        // then a hostname, then the empty tail of a host
        // with neither MAC nor address. A candidate that
        // parses but identifies no PC (multicast MAC,
        // loopback address) still wins its strength class
        // and leaves the key untouched, rather than a
        // weaker name segment rewriting it wrongly.
        let segments = body.components(separatedBy: "|")
        // strength, segment index, replacement host key
        // (nil = recognised but not an identity: keep key)
        var best: (strength: Int, index: Int, hostKey: String?)?
        let lastCandidate = segments.count - tailCount - 1
        guard lastCandidate >= 1 else { return key }
        for index in 1...lastCandidate {
            let segment = segments[index]
            let candidate: (strength: Int, hostKey: String?)?
            if let digits = gpMACDigitsForMigration(segment) {
                candidate = gpIsIdentityMACDigits(digits)
                    ? (0, "nouuid:mac:" + gpColonMAC(digits))
                    : (0, nil)
            } else if let address = gpCanonicalAddress(
                        segment, forEvidence: true) {
                let isIPLiteral = address.contains(":")
                    || address.allSatisfy({ $0.isNumber || $0 == "." })
                candidate = (isIPLiteral ? 1 : 2,
                             "nouuid:addr:" + address)
            } else if gpCanonicalAddress(segment) != nil {
                // Parses, but loopback/unspecified/
                // broadcast/multicast/localhost.
                let isIPLiteral = segment.contains(":")
                    || segment.allSatisfy({ $0.isNumber || $0 == "."
                        || $0 == "%" })
                candidate = (isIPLiteral ? 1 : 2, nil)
            } else if segment.isEmpty {
                let name = gpCanonicalHostName(
                    segments[..<index].joined(separator: "|"))
                candidate = name.isEmpty
                    ? nil : (3, "nouuid:name:" + name)
            } else {
                candidate = nil
            }
            guard let candidate = candidate else { continue }
            if let current = best,
               candidate.strength >= current.strength {
                continue
            }
            best = (candidate.strength, index, candidate.hostKey)
        }
        guard let best = best, let hostKey = best.hostKey
        else { return key }
        return prefix + hostKey + "|"
            + segments[(best.index + 1)...].joined(separator: "|")
    }

    /// Every key form this host/app may already be stored
    /// under, most specific first: the current catalog key
    /// plus its old-style enumeration (which now covers a
    /// host that has gained a UUID, by its MAC/address/
    /// name), each in raw and canonical form — a stored
    /// entry matches either spelling of the same form.
    /// Internal (not private) since v2.60 group C:
    /// GPPerGameSettings below claims stored entries
    /// through the same alias enumeration.
    static func keyAliases(host: TemporaryHost,
                           app: TemporaryApp) -> [String] {
        lock.lock(); defer { lock.unlock() }
        let current = GPCatalog.appKey(host: host, app: app)
        // appKey registered the enumeration (first claim
        // wins across current keys); fall back to a direct
        // enumeration if that registration was evicted.
        let forms = [current] + (GPCatalog
            .registeredAppKeyAliases(forCurrentKey: current)?.aliases
            ?? GPCatalog.oldStyleAppKeys(host: host, app: app))
        if let cached = keyAliasCache[current],
           cached.forms == forms {
            return cached.aliases
        }
        var aliases: [String] = []
        var seen = Set<String>()
        for form in forms {
            for alias in [form, canonicalAppKey(form)]
            where seen.insert(alias).inserted {
                aliases.append(alias)
            }
        }
        if keyAliasCache.count > 1000 {
            keyAliasCache.removeAll()
        }
        keyAliasCache[current] = (forms, aliases)
        return aliases
    }

    /// Whether a stored key is one of these aliases, in
    /// raw or canonical spelling.
    private static func matchesAlias(_ storedKey: String,
                                     aliases: Set<String>) -> Bool {
        return aliases.contains(storedKey)
            || aliases.contains(canonicalAppKey(storedKey))
    }

    static func isShownDespiteHidden(host: TemporaryHost, app: TemporaryApp) -> Bool {
        lock.lock(); defer { lock.unlock() }
        _ = shownHiddenKeys() // populate the match cache
        let aliases = Set(keyAliases(host: host, app: app))
        return !aliases.isDisjoint(with: shownHiddenMatchCache ?? [])
    }

    static func setShownDespiteHidden(_ shown: Bool, host: TemporaryHost, app: TemporaryApp) {
        lock.lock(); defer { lock.unlock() }
        var keys = shownHiddenKeys()
        let key = GPCatalog.appKey(host: host, app: app)
        // Round-32: drop every alias form, so toggling off
        // a legacy-spelled entry cannot leave it behind.
        let aliases = Set(keyAliases(host: host, app: app))
        keys.removeAll { Self.matchesAlias($0, aliases: aliases) }
        if shown { keys.append(key) }
        // Bounded, keeping the most recent — the just-set key
        // was appended last, so the cap cannot evict it.
        keys = Array(keys.suffix(500))
        shownHiddenCache = keys
        shownHiddenMatchCache = Set(keys + keys.map(canonicalAppKey))
        // D-04: preserve mistyped elements verbatim.
        GPPersistedValue.quarantineIfMalformed(
            forKey: shownHiddenKey, expectingDictionary: false)
        UserDefaults.standard.set(
            keys as [Any]
                + GPPersistedValue.preservedNonStrings(
                    forKey: shownHiddenKey),
            forKey: shownHiddenKey)
    }

    /// Every app the screens should render: Sunshine-visible
    /// apps plus hidden ones the user chose to show here.
    /// v2.62: power entries (Sleep/Shutdown/Restart PC) are
    /// NEVER games — excluded here, the one list Library,
    /// Home (favourites + Continue Playing), search, host
    /// page and per-game settings all render from, so they
    /// appear only in the Power menu (GPPowerApps reads the
    /// raw app list itself).
    static func visibleApps(for host: TemporaryHost) -> [TemporaryApp] {
        let apps = host.appList.compactMap { $0 as? TemporaryApp }
            .filter { GPPowerApps.kind(ofAppNamed: $0.name) == nil }
            .filter { !$0.hidden || isShownDespiteHidden(host: host, app: $0) }
        return apps.sorted {
            ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending
        }
    }

    /// Apps Sunshine hides, for the unhide route.
    static func hiddenApps(for host: TemporaryHost) -> [TemporaryApp] {
        return host.appList.compactMap { $0 as? TemporaryApp }
            .filter { $0.hidden && GPPowerApps.kind(ofAppNamed: $0.name) == nil } // v2.62
            .sorted {
                ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending
            }
    }

    /// Classic shelf: per-game override first, then the
    /// catalog, then the known own-install classics its list
    /// misses. Exact/phrase matches only, like the catalog.
    static func isClassic(host: TemporaryHost, app: TemporaryApp) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let overrides = classicOverrides()
        let canonical = classicCanonicalCache ?? [:]
        // Most specific alias first: a current-key override
        // beats a legacy-spelled one for the same game,
        // instead of dictionary order deciding.
        for alias in keyAliases(host: host, app: app) {
            if let value = overrides[alias] { return value }
            if let value = canonical[alias] { return value }
        }
        if GPCatalog.info(for: app).isClassic { return true }
        let norm = GPCatalog.normalized(app.name ?? "")
        let padded = " " + norm + " "
        for phrase in ["king of the road", "midtown madness",
                       "stronghold", "stronghold crusader"] {
            if padded.contains(" " + phrase + " ") { return true }
        }
        return false
    }

    static func setClassicOverride(_ classic: Bool, host: TemporaryHost, app: TemporaryApp) {
        lock.lock(); defer { lock.unlock() }
        var overrides = classicOverrides()
        let key = GPCatalog.appKey(host: host, app: app)
        // Round-32: migrate alias forms to the current key.
        let aliases = Set(keyAliases(host: host, app: app))
        overrides = overrides.filter {
            !Self.matchesAlias($0.key, aliases: aliases)
        }
        overrides[key] = classic
        // Audit D-21: recency order sidecar, so cap
        // eviction drops the least-recently-set override
        // instead of an arbitrary dictionary entry.
        var order = (UserDefaults.standard.array(
            forKey: "GPClassicOverrideOrderV1") ?? [])
            .compactMap { $0 as? String }
            .filter { overrides[$0] != nil && $0 != key }
        order.append(key)
        if overrides.count > 500 {
            let known = Set(order)
            // Unknown-age entries evict first (sorted,
            // deterministic), then oldest by recency.
            var evictable = overrides.keys
                .filter { $0 != key && !known.contains($0) }
                .sorted()
                + order.filter { $0 != key }
            while overrides.count > 500, !evictable.isEmpty {
                overrides.removeValue(forKey: evictable.removeFirst())
            }
            order = order.filter { overrides[$0] != nil }
        }
        UserDefaults.standard.set(
            Array(order.suffix(500)),
            forKey: "GPClassicOverrideOrderV1")
        classicOverrideCache = overrides
        rebuildClassicCanonicalCache(overrides)
        // D-04: merge into the raw store so mistyped
        // entries survive; only alias forms of this game
        // and cap-evicted decoded entries are removed.
        GPPersistedValue.quarantineIfMalformed(
            forKey: classicOverrideKey, expectingDictionary: true)
        var raw = GPPersistedValue.rawDictionary(
            forKey: classicOverrideKey)
        raw = raw.filter {
            !Self.matchesAlias($0.key, aliases: aliases)
                && (overrides[$0.key] != nil
                    || GPPersistedValue.bool($0.value) == nil)
        }
        for (otherKey, value) in overrides {
            raw[otherKey] = value
        }
        UserDefaults.standard.set(raw, forKey: classicOverrideKey)
    }

    /// Audit D-15/D-07: rename migration / removal
    /// cleanup for shown-hidden + classic overrides.
    /// Caches are dropped so the next read reloads.
    static func migrateAppKey(from oldKey: String, to newKey: String) {
        guard oldKey != newKey else { return }
        lock.lock(); defer { lock.unlock() }
        var shown = shownHiddenKeys()
        if shown.contains(oldKey) {
            shown.removeAll { $0 == oldKey }
            if !shown.contains(newKey) { shown.append(newKey) }
            shownHiddenCache = shown
            shownHiddenMatchCache = Set(shown + shown.map(canonicalAppKey))
            GPPersistedValue.quarantineIfMalformed(
                forKey: shownHiddenKey, expectingDictionary: false)
            UserDefaults.standard.set(
                shown as [Any]
                    + GPPersistedValue.preservedNonStrings(
                        forKey: shownHiddenKey),
                forKey: shownHiddenKey)
        }
        var overrides = classicOverrides()
        if let value = overrides[oldKey] {
            overrides.removeValue(forKey: oldKey)
            if overrides[newKey] == nil { overrides[newKey] = value }
            classicOverrideCache = overrides
            rebuildClassicCanonicalCache(overrides)
            var raw = GPPersistedValue.rawDictionary(
                forKey: classicOverrideKey)
            raw.removeValue(forKey: oldKey)
            for (key, entryValue) in overrides { raw[key] = entryValue }
            UserDefaults.standard.set(raw, forKey: classicOverrideKey)
        }
    }

    static func removeAppKeys(matchingPrefixes prefixes: [String],
                              exactKeys: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        func matches(_ key: String) -> Bool {
            exactKeys.contains(key)
                || prefixes.contains { key.hasPrefix($0) }
        }
        let shown = shownHiddenKeys().filter { !matches($0) }
        shownHiddenCache = shown
        shownHiddenMatchCache = Set(shown + shown.map(canonicalAppKey))
        GPPersistedValue.quarantineIfMalformed(
            forKey: shownHiddenKey, expectingDictionary: false)
        UserDefaults.standard.set(
            shown as [Any]
                + GPPersistedValue.preservedNonStrings(
                    forKey: shownHiddenKey),
            forKey: shownHiddenKey)
        var overrides = classicOverrides()
        overrides = overrides.filter { !matches($0.key) }
        classicOverrideCache = overrides
        rebuildClassicCanonicalCache(overrides)
        var raw = GPPersistedValue.rawDictionary(
            forKey: classicOverrideKey)
        raw = raw.filter { !matches($0.key) }
        for (key, value) in overrides { raw[key] = value }
        UserDefaults.standard.set(raw, forKey: classicOverrideKey)
        let order = (UserDefaults.standard.array(
            forKey: "GPClassicOverrideOrderV1") ?? [])
            .compactMap { $0 as? String }
            .filter { !matches($0) }
        UserDefaults.standard.set(
            order, forKey: "GPClassicOverrideOrderV1")
    }
}

// MARK: - Per-game stream settings (v2.60 group C)

/// One game's stream overrides. Every field is optional:
/// nil means "use the global setting", and a game with no
/// stored entry (or an entry with every field nil) streams
/// exactly as before this feature existed — the global
/// settings record is never written by per-game values.
/// GPSessionController applies these to the stream
/// configuration at launch (width/height/fps/bitrate) and
/// publishes the layout through the transient
/// GPActiveStreamLayout defaults key the stream view reads
/// ahead of the global GPControllerLayout, so a per-game
/// layout never rewrites the global choice either.
struct GPPerGameOverride: Equatable {
    var width: Int?
    var height: Int?
    var fps: Int?
    var bitrateKbps: Int?
    /// 0 = PS5, 1 = Xbox (GPSettingsStore.controllerLayout).
    var layout: Int?
    /// Safe-B: per-game touch controls. Percent fields are
    /// whole percents (the store below is [String: Int], so
    /// they ride it without a format change); nil follows
    /// the global opacity/size exactly as before.
    var opacityPercent: Int?
    var sizePercent: Int?
    /// Audit D-25/IN-23: per-game controls level (0-3),
    /// touch mode (0 relative / 1 absolute), swap ABXY,
    /// multi-controller — nil follows the global, as above.
    var oscLevel: Int?
    var touchAbsolute: Int?
    var swapABXY: Int?
    var multiController: Int?
    /// Moved-control positions for this game, bucket
    /// ("full.xbox" etc.) -> group -> [dx, dy] fractions,
    /// the position editor's own shape. Stored apart from
    /// the Int store (GPPerGameSettings.positionsStoreKey);
    /// nil/empty follows the global positions per bucket.
    var positions: [String: [String: [Double]]]?

    var hasPositions: Bool {
        positions?.values.contains { !$0.isEmpty } ?? false
    }

    var isEmpty: Bool {
        width == nil && height == nil && fps == nil
            && bitrateKbps == nil && layout == nil
            && opacityPercent == nil && sizePercent == nil
            && oscLevel == nil && touchAbsolute == nil
            && swapABXY == nil && multiController == nil
            && !hasPositions
    }

    /// Short badge text, e.g. "1080p60 · 10 Mb/s · Xbox".
    /// Only the fields actually overridden are named.
    var summary: String {
        var parts: [String] = []
        // UI-20: show the rate that will actually run
        // (display-clamped), not a stored 120 on a 60Hz phone.
        let effectiveFps = fps.map {
            min(max($0, 1), UIScreen.main.maximumFramesPerSecond)
        }
        if let height = height {
            // UI-04: a non-standard pair is labelled exactly
            // (2560×1080), never as a second "1080p".
            let standard: [(Int, Int)] = [(1280, 720), (1920, 1080),
                                          (2560, 1440), (3840, 2160)]
            var size: String
            if let width = width,
               !standard.contains(where: { $0.0 == width && $0.1 == height }) {
                size = "\(width)×\(height)"
            } else {
                size = height == 2160 ? "4K" : "\(height)p"
            }
            if let effectiveFps = effectiveFps { size += " · \(effectiveFps) fps" }
            parts.append(size)
        } else if let effectiveFps = effectiveFps {
            parts.append("\(effectiveFps) fps")
        }
        if let bitrateKbps = bitrateKbps {
            parts.append(gpFormatBitrate(bitrateKbps))
        }
        if let layout = layout {
            parts.append(layout == 1 ? "Xbox pad" : "PS5 pad")
        }
        if let opacityPercent = opacityPercent {
            parts.append("Opacity \(opacityPercent)%")
        }
        if let sizePercent = sizePercent {
            parts.append("Size \(sizePercent)%")
        }
        if let oscLevel = oscLevel {
            parts.append("Controls "
                + ["Off", "Auto", "Simple", "Full"][min(max(oscLevel, 0), 3)])
        }
        if let touchAbsolute = touchAbsolute {
            parts.append(touchAbsolute == 1 ? "Absolute touch" : "Relative touch")
        }
        if swapABXY == 1 { parts.append("Swap A/B") }
        if multiController == 1 { parts.append("Multi-controller") }
        if hasPositions {
            parts.append("Moved controls")
        }
        return parts.joined(separator: " · ")
    }
}

enum GPPerGameSettings {
    /// Audit D-08: read-modify-write store; recursive
    /// because clear() routes through save().
    private static let lock = NSRecursiveLock()
    private static let storeKey = "GPPerGameSettingsV1"
    /// Safe-B: per-game moved-control positions, app key ->
    /// bucket -> group -> [dx, dy]. A separate store: the
    /// Int store above cannot hold fraction pairs, and
    /// changing its type would risk every existing entry.
    /// OnScreenControls reads/writes the same key (its
    /// position editor is the writer in-stream).
    static let positionsStoreKey = "GPPerGameTouchPositionsV1"
    /// Transient launch keys (written by GPSessionController
    /// for every stream build, cleared when no override):
    /// the layout the stream view should start with, and
    /// the app key the in-stream panel's Apply/layout
    /// controls edit instead of the globals.
    static let activeLayoutKey = "GPActiveStreamLayout"
    static let activeAppKeyKey = "GPActiveStreamAppKey"
    /// Safe-B transient touch keys, same lifecycle as the
    /// layout key: the stream view / on-screen controls
    /// read these ahead of the globals for this stream
    /// only, so a per-game opacity/size/positions never
    /// rewrites the global choice.
    static let activeOpacityKey = "GPActiveStreamOpacity"
    static let activeSizeKey = "GPActiveStreamSize"
    static let activePositionsKey = "GPActiveStreamPositions"
    /// Audit D-25/IN-23 transient keys, same lifecycle.
    /// activeTouchKey and activeTouchAbsoluteKey are two
    /// names for the one stored key; both call-site
    /// spellings are kept.
    static let activeTouchKey = "GPActiveStreamTouchAbsolute"
    static let activeOscLevelKey = "GPActiveStreamOscLevel"
    static let activeTouchAbsoluteKey = "GPActiveStreamTouchAbsolute"

    /// The position editor's buckets and groups — the only
    /// names a stored/imported position may use.
    static let positionBuckets = ["full.ps5", "full.xbox",
                                  "simple.ps5", "simple.xbox"]
    static let positionGroups = ["abxy", "dpad", "ls", "rs",
                                 "lb", "lt", "rb", "rt",
                                 "back", "start", "l3", "r3"]

    /// D-04: per-entry/per-field decode. The old
    /// all-or-nothing cast read the whole store as empty
    /// when one entry held e.g. a Double or a string, and
    /// the next save overwrote every game's override.
    /// Writers merge into rawStore() so entries/fields
    /// that do not parse survive verbatim.
    private static func rawStore() -> [String: Any] {
        GPPersistedValue.rawDictionary(forKey: storeKey)
    }

    private static func store() -> [String: [String: Int]] {
        var decoded: [String: [String: Int]] = [:]
        for (key, value) in rawStore() {
            guard let fields = value as? [String: Any] else { continue }
            var entry: [String: Int] = [:]
            for (field, fieldValue) in fields {
                if let parsed = GPPersistedValue.int(fieldValue) {
                    entry[field] = parsed
                }
            }
            decoded[key] = entry
        }
        return decoded
    }

    private static func positionsStore() -> [String: Any] {
        UserDefaults.standard.dictionary(forKey: positionsStoreKey)
            ?? [:]
    }

    /// Validate one game's stored positions (bucket ->
    /// group -> [dx, dy]): known names only, finite
    /// numbers, clamped to the editor's own ±0.6 reach.
    /// Anything else is dropped, never trusted — the
    /// store is user defaults, not a trusted source.
    static func validatedPositions(
        _ raw: Any?) -> [String: [String: [Double]]]? {
        guard let buckets = raw as? [String: Any] else { return nil }
        var result: [String: [String: [Double]]] = [:]
        for (bucket, rawGroups) in buckets
        where positionBuckets.contains(bucket) {
            guard let groups = rawGroups as? [String: Any]
            else { continue }
            var cleaned: [String: [Double]] = [:]
            for (group, rawPair) in groups
            where positionGroups.contains(group) {
                guard let pair = rawPair as? [Any], pair.count == 2,
                      let dx = GPPersistedValue.number(pair[0]),
                      let dy = GPPersistedValue.number(pair[1])
                else { continue }
                // An explicit [0, 0] is meaningful in a
                // per-game bucket (audit R-02): it pins the
                // group to its shipped spot against a moved
                // global position, so it is kept, not dropped.
                cleaned[group] = [min(max(dx, -0.6), 0.6),
                                  min(max(dy, -0.6), 0.6)]
            }
            if !cleaned.isEmpty { result[bucket] = cleaned }
        }
        return result.isEmpty ? nil : result
    }

    private static func storedPositions(
        forKeys keys: [String]) -> [String: [String: [Double]]]? {
        let all = positionsStore()
        guard !all.isEmpty else { return nil }
        for key in keys {
            if let positions = validatedPositions(all[key]) {
                return positions
            }
            if let positions = validatedPositions(
                all[GPAppPrefs.canonicalAppKey(key)]) {
                return positions
            }
        }
        return nil
    }

    private static func validated(_ raw: [String: Int]) -> GPPerGameOverride {
        // Same ranges DataManager/GPSettingsStore clamp to,
        // so a corrupt entry can never build a stream
        // configuration the global path would refuse.
        func field(_ name: String, _ range: ClosedRange<Int>) -> Int? {
            guard let value = raw[name], range.contains(value)
            else { return nil }
            return value
        }
        var result = GPPerGameOverride()
        // Resolution is a pair: one half alone is not an
        // override (the panel and sheet only write pairs).
        if let width = field("width", 320...7680),
           let height = field("height", 240...4320) {
            result.width = width
            result.height = height
        }
        result.fps = field("fps", 1...240)
        result.bitrateKbps = field("bitrateKbps", 1000...200000)
        result.layout = field("layout", 0...1)
        // Safe-B: same ranges the global sliders offer.
        result.opacityPercent = field("opacityPercent", 20...100)
        result.sizePercent = field("sizePercent", 70...130)
        result.oscLevel = field("oscLevel", 0...3)
        result.touchAbsolute = field("touchAbsolute", 0...1)
        result.swapABXY = field("swapABXY", 0...1)
        result.multiController = field("multiController", 0...1)
        return result
    }

    /// The override for this host/app, claiming a stored
    /// entry under any alias spelling (the GPAppPrefs
    /// enumeration), most specific first. Nil when the
    /// game has no override — the common case.
    static func override(host: TemporaryHost,
                         app: TemporaryApp) -> GPPerGameOverride? {
        lock.lock(); defer { lock.unlock() }
        let aliases = GPAppPrefs.keyAliases(host: host, app: app)
        // Safe-B: positions live in their own store; a game
        // with only moved controls still has an override.
        let positions = storedPositions(forKeys: aliases)
        let all = store()
        var value = GPPerGameOverride()
        if !all.isEmpty {
            // An entry that validates empty (mistyped or
            // out-of-range fields, D-04) must not shadow a
            // valid entry under another alias form.
            for alias in aliases {
                if let raw = all[alias] {
                    let candidate = validated(raw)
                    if !candidate.isEmpty {
                        value = candidate
                        break
                    }
                }
                if let raw = all[GPAppPrefs.canonicalAppKey(alias)] {
                    let candidate = validated(raw)
                    if !candidate.isEmpty {
                        value = candidate
                        break
                    }
                }
            }
        }
        value.positions = positions
        return value.isEmpty ? nil : value
    }

    static func hasOverride(host: TemporaryHost, app: TemporaryApp) -> Bool {
        override(host: host, app: app) != nil
    }

    /// Save (or, for an empty override, clear) this game's
    /// entry under its current key, dropping alias forms so
    /// a legacy-spelled entry cannot resurface.
    static func save(_ override: GPPerGameOverride,
                     host: TemporaryHost, app: TemporaryApp) {
        lock.lock(); defer { lock.unlock() }
        var all = store()
        let key = GPCatalog.appKey(host: host, app: app)
        let aliases = Set(GPAppPrefs.keyAliases(host: host, app: app))
        all = all.filter { storedKey, _ in
            !aliases.contains(storedKey)
                && !aliases.contains(GPAppPrefs.canonicalAppKey(storedKey))
        }
        if !override.isEmpty {
            var raw: [String: Int] = [:]
            if let width = override.width, let height = override.height,
               (320...7680).contains(width),
               (240...4320).contains(height) {
                raw["width"] = width
                raw["height"] = height
            }
            // Audit D-10: writes are validated to the same
            // ranges reads enforce — an out-of-range field
            // is dropped, never stored to shadow aliases
            // or build an invalid stream config later.
            if let fps = override.fps, (1...240).contains(fps) {
                raw["fps"] = fps
            }
            if let bitrate = override.bitrateKbps,
               (1000...200000).contains(bitrate) {
                raw["bitrateKbps"] = bitrate
            }
            if let layout = override.layout,
               (0...1).contains(layout) {
                raw["layout"] = layout
            }
            if let touch = override.touchAbsolute,
               (0...1).contains(touch) {
                raw["touchAbsolute"] = touch
            }
            if let opacity = override.opacityPercent {
                raw["opacityPercent"] = min(max(opacity, 20), 100)
            }
            if let size = override.sizePercent {
                raw["sizePercent"] = min(max(size, 70), 130)
            }
            if let oscLevel = override.oscLevel {
                raw["oscLevel"] = min(max(oscLevel, 0), 3)
            }
            if let swapABXY = override.swapABXY {
                raw["swapABXY"] = swapABXY == 1 ? 1 : 0
            }
            if let multiController = override.multiController {
                raw["multiController"] = multiController == 1 ? 1 : 0
            }
            if !raw.isEmpty {
                // Audit D-10: recency stamp for cap eviction.
                raw["updatedAt"] = Int(Date().timeIntervalSince1970)
            }
            // A positions-only override writes no Int entry:
            // an empty raw dict would read back as "entry
            // found, nothing set" and shadow alias forms.
            if !raw.isEmpty { all[key] = raw }
        }
        // Safe-B: positions mirror the same alias dropping,
        // so Reset/clear removes them with everything else.
        var allPositions = positionsStore()
        allPositions = allPositions.filter { storedKey, _ in
            !aliases.contains(storedKey)
                && !aliases.contains(GPAppPrefs.canonicalAppKey(storedKey))
        }
        if let positions = validatedPositions(override.positions) {
            allPositions[key] = positions
            // Cap parseable entries only (D-04): a mistyped
            // entry is preserved, never cap-evicted.
            var parseable = allPositions.filter {
                validatedPositions($0.value) != nil
            }.count
            if parseable > 500 {
                for otherKey in Array(allPositions.keys)
                where otherKey != key && parseable > 500 {
                    if validatedPositions(allPositions[otherKey]) != nil {
                        allPositions.removeValue(forKey: otherKey)
                        parseable -= 1
                    }
                }
            }
        }
        GPPersistedValue.quarantineIfMalformed(
            forKey: positionsStoreKey, expectingDictionary: true)
        UserDefaults.standard.set(allPositions,
                                  forKey: positionsStoreKey)
        // Bounded like the other per-app stores, pinning
        // the entry just written.
        if all.count > 500 {
            // Audit D-10: evict least-recently-updated
            // (missing stamp = oldest), pinning the entry
            // just written — not dictionary order.
            let sorted = all.keys.sorted {
                (all[$0]?["updatedAt"] ?? 0)
                    < (all[$1]?["updatedAt"] ?? 0)
            }
            for otherKey in sorted where all.count > 500 {
                if otherKey != key {
                    all.removeValue(forKey: otherKey)
                }
            }
        }
        // D-04: merge into the raw store. Mistyped entries
        // and unknown fields of this game's entry survive;
        // alias forms, cap-evicted decoded entries and
        // known fields the user cleared do not.
        GPPersistedValue.quarantineIfMalformed(
            forKey: storeKey, expectingDictionary: true)
        var rawAll = rawStore()
        rawAll = rawAll.filter { storedKey, value in
            !aliases.contains(storedKey)
                && !aliases.contains(
                    GPAppPrefs.canonicalAppKey(storedKey))
                && (all[storedKey] != nil
                    || !(value is [String: Any]))
        }
        for (otherKey, entry) in all where otherKey != key {
            var merged = (rawAll[otherKey] as? [String: Any]) ?? [:]
            for (field, fieldValue) in entry {
                merged[field] = fieldValue
            }
            rawAll[otherKey] = merged
        }
        if let entry = all[key] {
            // This game's entry: known fields are replaced
            // wholesale (a cleared field stays cleared),
            // unknown fields are preserved.
            var merged: [String: Any] = [:]
            let knownFields: Set<String> = [
                "width", "height", "fps", "bitrateKbps",
                "layout", "opacityPercent", "sizePercent",
                "oscLevel", "touchAbsolute", "swapABXY",
                "multiController", "updatedAt"]
            for (field, fieldValue)
            in (rawStore()[key] as? [String: Any]) ?? [:]
            where !knownFields.contains(field) {
                merged[field] = fieldValue
            }
            for (field, fieldValue) in entry {
                merged[field] = fieldValue
            }
            rawAll[key] = merged
        }
        UserDefaults.standard.set(rawAll, forKey: storeKey)
    }

    static func clear(host: TemporaryHost, app: TemporaryApp) {
        save(GPPerGameOverride(), host: host, app: app)
    }

    /// Panel edits (Apply / layout) for the stream that is
    /// running now, addressed by the transient app key the
    /// launch published. Returns false when that key names
    /// no stored override, so the panel falls back to the
    /// global save it has always done.
    static func updateActiveStreamOverride(
        width: Int? = nil, height: Int? = nil,
        fps: Int? = nil,
        bitrateKbps: Int? = nil, layout: Int? = nil,
        opacityPercent: Int? = nil,
        sizePercent: Int? = nil,
        oscLevel: Int? = nil,
        touchAbsolute: Int? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let key = UserDefaults.standard
                .string(forKey: activeAppKeyKey), !key.isEmpty
        else { return false }
        let all = store()
        var value = all[key].map { validated($0) }
            ?? GPPerGameOverride()
        // Safe-B: a positions-only game is still a per-game
        // override, so panel edits belong to it too (the
        // layout precedent), creating the Int entry here.
        value.positions = storedPositions(forKeys: [key])
        guard !value.isEmpty else { return false }
        if let width = width, let height = height {
            value.width = width
            value.height = height
        }
        // safe-a: the stream menu's frame-rate staging
        // edits the override like resolution/bitrate do.
        // Only a plausible rate is absorbed; anything else
        // leaves the stored override's fps untouched.
        if let fps = fps, (1...240).contains(fps) {
            value.fps = fps
        }
        if let bitrateKbps = bitrateKbps,
           (1000...200000).contains(bitrateKbps) {
            value.bitrateKbps = bitrateKbps
        }
        if let layout = layout, (0...1).contains(layout) {
            value.layout = layout
        }
        if let touchAbsolute = touchAbsolute,
           (0...1).contains(touchAbsolute) {
            value.touchAbsolute = touchAbsolute
        }
        if let opacityPercent = opacityPercent {
            value.opacityPercent = min(max(opacityPercent, 20), 100)
        }
        if let sizePercent = sizePercent {
            value.sizePercent = min(max(sizePercent, 70), 130)
        }
        if let oscLevel = oscLevel {
            value.oscLevel = min(max(oscLevel, 0), 3)
        }
        if let touchAbsolute = touchAbsolute {
            value.touchAbsolute = touchAbsolute == 1 ? 1 : 0
        }
        var updated: [String: Int] = [:]
        if let w = value.width, let h = value.height {
            updated["width"] = w
            updated["height"] = h
        }
        if let fps = value.fps { updated["fps"] = fps }
        if let bitrate = value.bitrateKbps {
            updated["bitrateKbps"] = bitrate
        }
        if let layout = value.layout { updated["layout"] = layout }
        if let opacity = value.opacityPercent {
            updated["opacityPercent"] = opacity
        }
        if let size = value.sizePercent {
            updated["sizePercent"] = size
        }
        if let oscLevel = value.oscLevel {
            updated["oscLevel"] = oscLevel
        }
        if let swapABXY = value.swapABXY {
            updated["swapABXY"] = swapABXY
        }
        if let multiController = value.multiController {
            updated["multiController"] = multiController
        }
        if let touch = value.touchAbsolute {
            updated["touchAbsolute"] = touch
        }
        if !updated.isEmpty {
            updated["updatedAt"] = Int(Date().timeIntervalSince1970)
        }
        // D-04: merge into the raw store — other games'
        // entries (mistyped included) and this entry's
        // unknown/mistyped fields survive a panel edit.
        // An empty update (positions-only game, nothing
        // absorbed) writes nothing at all.
        guard !updated.isEmpty else { return true }
        GPPersistedValue.quarantineIfMalformed(
            forKey: storeKey, expectingDictionary: true)
        var rawAll = rawStore()
        var merged = (rawAll[key] as? [String: Any]) ?? [:]
        for (field, fieldValue) in updated {
            merged[field] = fieldValue
        }
        rawAll[key] = merged
        UserDefaults.standard.set(rawAll, forKey: storeKey)
        return true
    }

    /// Audit D-15/D-07: rename migration / removal
    /// cleanup for per-game settings + positions.
    static func migrateAppKey(from oldKey: String, to newKey: String) {
        guard oldKey != newKey else { return }
        lock.lock(); defer { lock.unlock() }
        for key in [storeKey, positionsStoreKey] {
            GPPersistedValue.quarantineIfMalformed(
                forKey: key, expectingDictionary: true)
            var raw = GPPersistedValue.rawDictionary(forKey: key)
            if let entry = raw[oldKey] {
                raw.removeValue(forKey: oldKey)
                if raw[newKey] == nil { raw[newKey] = entry }
                UserDefaults.standard.set(raw, forKey: key)
            }
        }
    }

    static func removeAppKeys(matchingPrefixes prefixes: [String],
                              exactKeys: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        func matches(_ key: String) -> Bool {
            exactKeys.contains(key)
                || prefixes.contains { key.hasPrefix($0) }
        }
        for key in [storeKey, positionsStoreKey] {
            GPPersistedValue.quarantineIfMalformed(
                forKey: key, expectingDictionary: true)
            var raw = GPPersistedValue.rawDictionary(forKey: key)
            let before = raw.count
            raw = raw.filter { !matches($0.key) }
            if raw.count != before {
                UserDefaults.standard.set(raw, forKey: key)
            }
        }
    }

    /// Whether the running stream has a per-game override
    /// (the panel stages/labels against it).
    static var activeStreamHasOverride: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let key = UserDefaults.standard
                .string(forKey: activeAppKeyKey), !key.isEmpty
        else { return false }
        if let raw = store()[key], !validated(raw).isEmpty {
            return true
        }
        return storedPositions(forKeys: [key]) != nil
    }
}

// MARK: - Host identity key for profiles (v2.60 group C)

/// The stable key a host's settings profile is stored
/// under: the UUID when the host has one, else the same
/// UUID-less identity precedence the catalog keys apps by
/// (canonical MAC, then a usable address, then the
/// canonical name). A host with none of those gets a
/// per-object key — its profile simply won't survive a
/// relaunch, rather than merging with another PC's.
func gpHostProfileKey(_ host: TemporaryHost) -> String {
    if let uuid = host.uuid, !uuid.isEmpty { return uuid }
    return gpHostProfileAliasKeys(host).first
        ?? "nouuid:object:\(ObjectIdentifier(host))"
}

/// Every UUID-less form this host may already have a
/// profile stored under (it gained a UUID since, or the
/// field the key was derived from changed), most stable
/// first — the profile lookup claims and migrates these.
func gpHostProfileAliasKeys(_ host: TemporaryHost) -> [String] {
    var keys: [String] = []
    if let digits = gpCanonicalMAC(host.mac) {
        keys.append("nouuid:mac:" + gpColonMAC(digits))
    }
    for field in [host.address, host.localAddress,
                  host.externalAddress, host.ipv6Address,
                  host.activeAddress] {
        if let address = gpCanonicalAddress(field, forEvidence: true) {
            let key = "nouuid:addr:" + address
            if !keys.contains(key) { keys.append(key) }
        }
    }
    let name = gpCanonicalHostName(host.name)
    if !name.isEmpty {
        keys.append("nouuid:name:" + name)
    }
    return keys
}

// MARK: - Power apps (v2.60 group C)

/// Stock Sunshine has no power API. The honest route is
/// the one Sunshine itself offers: a detached app entry
/// the user created on the PC (e.g. "Sleep PC" running a
/// sleep command). These helpers recognise such entries
/// by name in the host's app list — hidden entries
/// included, since a power entry is exactly the kind of
/// thing kept out of the library — so the Power menus
/// can offer them. Nothing is faked when none exist:
/// the menus explain the setup instead.
enum GPPowerApps {
    enum Kind: String {
        case sleep = "Sleep"
        case shutdown = "Shut down"
        case restart = "Restart"
    }

    /// Name forms that count, after folding to lowercase
    /// alphanumerics ("Shut Down PC!" -> "shutdownpc").
    /// A trailing qualifier the user added ("Sleep PC
    /// (detached)") still counts; a game that merely
    /// starts with the word ("Sleeping Dogs") does not —
    /// the remainder after the base word must be one of
    /// the qualifiers below, never more title text.
    private static let bases: [(Kind, [String])] = [
        (.sleep, ["sleep", "suspend", "hibernate"]),
        (.shutdown, ["shutdown", "poweroff", "turnoff"]),
        (.restart, ["restart", "reboot"]),
    ]
    private static let qualifiers: Set<String> = [
        "", "pc", "computer", "now", "detached",
        "pcdetached", "computerdetached",
    ]

    static func kind(ofAppNamed name: String?) -> Kind? {
        // Audit R-14: tokenise first (separators and
        // camelCase boundaries), so "Sleep-PC",
        // "PC Sleep" and "Shut Down!" match by whole
        // words while "Sleeping Dogs" (token "sleeping")
        // and "Restarted" never do. The folded-compound
        // check below remains for spellings with no
        // boundary at all ("shutdownpc").
        let raw = name ?? ""
        var tokens: [String] = []
        var current = ""
        var previousWasLower = false
        for character in raw {
            if character.isLetter || character.isNumber {
                if character.isUppercase, previousWasLower,
                   !current.isEmpty {
                    tokens.append(current.lowercased())
                    current = ""
                }
                current.append(character)
                previousWasLower = character.isLowercase
            } else {
                if !current.isEmpty {
                    tokens.append(current.lowercased())
                    current = ""
                }
                previousWasLower = false
            }
        }
        if !current.isEmpty { tokens.append(current.lowercased()) }
        let qualifierTokens: Set<String> = [
            "pc", "computer", "now", "detached", "the", "my",
        ]
        let core = tokens.filter { !qualifierTokens.contains($0) }
        switch core {
        case ["sleep"], ["suspend"], ["hibernate"]:
            return .sleep
        case ["shutdown"], ["shut", "down"],
             ["power", "off"], ["turn", "off"], ["poweroff"]:
            return .shutdown
        case ["restart"], ["reboot"]:
            return .restart
        default:
            break
        }
        let folded = raw.lowercased()
            .filter { $0.isLetter || $0.isNumber }
        guard !folded.isEmpty else { return nil }
        for (kind, words) in bases {
            for word in words {
                for candidate in [folded, folded.hasPrefix("pc")
                                  ? String(folded.dropFirst(2)) : folded]
                where candidate.hasPrefix(word) {
                    let remainder = String(candidate.dropFirst(word.count))
                    if qualifiers.contains(remainder) {
                        return kind
                    }
                }
            }
        }
        return nil
    }

    /// The host's power entries, sleep/shutdown/restart
    /// order, at most one per kind (the first by name).
    static func powerApps(for host: TemporaryHost)
        -> [(kind: Kind, app: TemporaryApp)] {
        let apps = host.appList.compactMap { $0 as? TemporaryApp }
            .sorted {
                ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "")
                    == .orderedAscending
            }
        var found: [(Kind, TemporaryApp)] = []
        for kind in [Kind.sleep, .shutdown, .restart] {
            if let app = apps.first(where: {
                self.kind(ofAppNamed: $0.name) == kind
                    && !($0.id ?? "").isEmpty
            }) {
                found.append((kind, app))
            }
        }
        return found
    }

    /// Whether an Apollo server-command name reads as a
    /// power action (for the confirm wording and for
    /// leaving the stream screen after sending it).
    static func isPowerCommandName(_ name: String) -> Bool {
        kind(ofAppNamed: name) != nil
    }
}
