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
    var gpIsLocalConnection: Bool {
        guard let active = activeAddress, let local = localAddress,
              !active.isEmpty else { return false }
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

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .portrait }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = GPColor.background
        installScaffold()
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
            contentStack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -20),
        ])
    }

    /// The design's screen header: big title, optional subtitle, and
    /// — on pushed screens — a visible Back button in the layout
    /// itself (the navigation bar is hidden in this app).
    func makeHeader(title: String, subtitle: String? = nil, showsBack: Bool = false) -> UIView {
        let container = UIStackView()
        container.axis = .vertical
        container.spacing = 4

        if showsBack {
            let back = GPGuardedButton(type: .system)
            back.setTitle("‹  Back", for: .normal)
            back.setTitleColor(GPColor.accent, for: .normal)
            back.titleLabel?.font = GPFont.body(16, weight: .semibold)
            back.contentHorizontalAlignment = .left
            back.addTarget(self, action: #selector(gpGoBack), for: .touchUpInside)
            var backConstraints: [NSLayoutConstraint] = []
            back.translatesAutoresizingMaskIntoConstraints = false
            backConstraints.append(back.heightAnchor.constraint(greaterThanOrEqualToConstant: 44))
            container.addArrangedSubview(back)
            NSLayoutConstraint.activate(backConstraints)
        }

        container.addArrangedSubview(gpLabel(title, font: GPFont.display(28, weight: .extrabold), color: GPColor.textPrimary, lines: 2))
        if let subtitle = subtitle {
            container.addArrangedSubview(gpLabel(subtitle, font: GPFont.body(14), color: GPColor.textSecondary, lines: 2))
        }
        return container
    }

    /// Review-12 B-M2: push only while this screen is topmost
    /// and no push/pop transition is already running — a double
    /// tap otherwise stacked two Connecting screens (and two
    /// streams fighting over the global Connection).
    @discardableResult
    func gpPushOnce(_ viewController: UIViewController) -> Bool {
        guard let navigation = navigationController,
              navigation.topViewController === self,
              navigation.transitionCoordinator == nil,
              // Round-30: never push under a presented (or
              // dismissing) modal — e.g. Resume tapped in the
              // running-game sheet pushed beneath that sheet.
              presentedViewController == nil,
              navigation.presentedViewController == nil,
              !isBeingDismissed else {
            return false
        }
        navigation.pushViewController(viewController, animated: true)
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
            navigation.popViewController(animated: true)
        } else if presentingViewController != nil, !isBeingDismissed,
                  transitionCoordinator == nil {
            dismiss(animated: true)
        }
    }

    /// Review-14 B-F5: present once — not while already
    /// presenting, covered, or mid-transition.
    @discardableResult
    func gpPresentOnce(_ viewController: UIViewController) -> Bool {
        guard presentedViewController == nil,
              !isBeingDismissed, !isBeingPresented,
              transitionCoordinator == nil,
              view.window != nil else { return false }
        if let navigation = navigationController,
           navigation.topViewController !== self { return false }
        present(viewController, animated: true)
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
        let enqueuedAt: Date
    }
    private var gpPendingAlerts: [GPPendingAlert] = []
    private var gpAlertQueueDraining = false
    private var gpQueuedAlertUp = false
    private static let gpAlertExpiry: TimeInterval = 8

    func presentAlert(title: String, message: String, buttonTitle: String = "OK") {
        // De-duplicate: the same alert already queued (or the
        // burst that produced it) must not stack OK taps.
        guard !gpPendingAlerts.contains(where: {
            $0.title == title && $0.message == message
        }) else { return }
        // Bound the queue by refusing new alerts, never by
        // evicting the oldest queued one.
        guard gpPendingAlerts.count < 3 else { return }
        gpPendingAlerts.append(GPPendingAlert(
            title: title, message: message,
            buttonTitle: buttonTitle, enqueuedAt: Date()))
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

    /// A stream anywhere on this navigation stack: queued
    /// alerts are dropped outright rather than landing over
    /// the stream (or stale, right after it).
    private var gpStreamOnStack: Bool {
        return navigationController?.viewControllers.contains(where: {
            NSStringFromClass(type(of: $0)).contains("StreamFrame")
        }) ?? false
    }

    private func attemptPendingAlert() {
        // Expire stale alerts first — an alert whose moment
        // has passed is dropped, never shown late.
        let now = Date()
        gpPendingAlerts.removeAll {
            now.timeIntervalSince($0.enqueuedAt) > Self.gpAlertExpiry
        }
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
            // this screen is covered: wait briefly and retry
            // until the head alert expires (checked above).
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
            self?.gpAlertQueueDraining = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.drainPendingAlerts()
            }
        })
        gpQueuedAlertUp = true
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
        rebuildContent()
        view.layoutIfNeeded()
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
}

/// A segmented control changes a setting, so it matters that it
/// is a plain control inside a GPScrollView: a scroll gesture is
/// withheld from it, or cancelled inside it, before it can act.
class GPGuardedSegmentedControl: UISegmentedControl {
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
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isContinuous = false
    }
}

/// Buttons: plain UIButton inside a GPScrollView.
class GPGuardedButton: UIButton {
}

// MARK: - Buttons

func gpPrimaryButton(_ title: String) -> UIButton {
    let button = GPGuardedButton(type: .system)
    button.setTitle(title, for: .normal)
    button.setTitleColor(GPColor.onAccent, for: .normal)
    button.titleLabel?.font = GPFont.display(16, weight: .bold)
    button.backgroundColor = GPColor.accent
    button.layer.cornerRadius = 14
    button.translatesAutoresizingMaskIntoConstraints = false
    button.heightAnchor.constraint(equalToConstant: 52).isActive = true
    return button
}

func gpSecondaryButton(_ title: String) -> UIButton {
    let button = GPGuardedButton(type: .system)
    button.setTitle(title, for: .normal)
    button.setTitleColor(GPColor.textPrimary, for: .normal)
    button.titleLabel?.font = GPFont.body(15, weight: .semibold)
    button.backgroundColor = GPColor.panelRaised
    button.layer.cornerRadius = 14
    button.translatesAutoresizingMaskIntoConstraints = false
    button.heightAnchor.constraint(equalToConstant: 48).isActive = true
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
            accessibilityTraits = isInfoOnly ? [.staticText] : [.button]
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
        accessibilityTraits = [.button]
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
    let valueLabel = gpLabel(nil, font: GPFont.body(14, weight: .semibold), color: GPColor.textSecondary, lines: 1)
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
            accessibilityTraits = isInfoOnly ? [.staticText] : [.button]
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
        // A-82: the value wins truncation fights against the title.
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        isAccessibilityElement = true
        accessibilityTraits = [.button]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var subtitle: String? {
        didSet {
            subtitleLabel.text = subtitle
            subtitleLabel.isHidden = subtitle?.isEmpty ?? true
        }
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.75 : 1.0 }
    }
}

/// A row with a switch. The whole row is the control; the switch is
/// display-only, so a tap anywhere flips it.
final class GPSwitchRow: GPGuardedControl {
    let titleLabel = gpLabel(nil, font: GPFont.body(16, weight: .semibold), color: GPColor.textPrimary, lines: 1)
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
        accessibilityTraits = [.button]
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
    stack.addArrangedSubview(gpLabel(title, font: GPFont.display(19, weight: .bold), color: GPColor.textPrimary, lines: 1))
    if let subtitle = subtitle {
        stack.addArrangedSubview(gpLabel(subtitle, font: GPFont.body(13), color: GPColor.textSecondary, lines: 1))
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
        accessibilityTraits = [.button]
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
    let subtitleLabel = gpLabel(nil, font: GPFont.body(12), color: GPColor.textSecondary, lines: 1)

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
        accessibilityTraits = [.button]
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

    init(title: String) {
        super.init(frame: .zero)
        setTitle(title, for: .normal)
        titleLabel?.font = GPFont.body(13, weight: .semibold)
        layer.cornerRadius = 22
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
        messageLabel.text = message
        if let actionTitle = actionTitle {
            actionButton.setTitle(actionTitle, for: .normal)
            actionButton.isHidden = false
        } else {
            actionButton.isHidden = true
        }
    }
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

    private static func shownHiddenKeys() -> [String] {
        if let cached = shownHiddenCache { return cached }
        let keys = UserDefaults.standard.stringArray(forKey: shownHiddenKey) ?? []
        shownHiddenCache = keys
        return keys
    }

    private static func classicOverrides() -> [String: Bool] {
        if let cached = classicOverrideCache { return cached }
        let overrides = UserDefaults.standard.dictionary(forKey: classicOverrideKey)
            as? [String: Bool] ?? [:]
        classicOverrideCache = overrides
        return overrides
    }

    static func isShownDespiteHidden(host: TemporaryHost, app: TemporaryApp) -> Bool {
        return shownHiddenKeys().contains(GPCatalog.appKey(host: host, app: app))
    }

    static func setShownDespiteHidden(_ shown: Bool, host: TemporaryHost, app: TemporaryApp) {
        var keys = shownHiddenKeys()
        let key = GPCatalog.appKey(host: host, app: app)
        keys.removeAll { $0 == key }
        if shown { keys.append(key) }
        // Bounded, keeping the most recent — the just-set key
        // was appended last, so the cap cannot evict it.
        keys = Array(keys.suffix(500))
        shownHiddenCache = keys
        UserDefaults.standard.set(keys, forKey: shownHiddenKey)
    }

    /// Every app the screens should render: Sunshine-visible
    /// apps plus hidden ones the user chose to show here.
    static func visibleApps(for host: TemporaryHost) -> [TemporaryApp] {
        let apps = host.appList.compactMap { $0 as? TemporaryApp }
            .filter { !$0.hidden || isShownDespiteHidden(host: host, app: $0) }
        return apps.sorted {
            ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending
        }
    }

    /// Apps Sunshine hides, for the unhide route.
    static func hiddenApps(for host: TemporaryHost) -> [TemporaryApp] {
        return host.appList.compactMap { $0 as? TemporaryApp }
            .filter { $0.hidden }
            .sorted {
                ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending
            }
    }

    /// Classic shelf: per-game override first, then the
    /// catalog, then the known own-install classics its list
    /// misses. Exact/phrase matches only, like the catalog.
    static func isClassic(host: TemporaryHost, app: TemporaryApp) -> Bool {
        if let override = classicOverrides()[GPCatalog.appKey(host: host, app: app)] {
            return override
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
        var overrides = classicOverrides()
        let key = GPCatalog.appKey(host: host, app: app)
        overrides[key] = classic
        if overrides.count > 500 {
            // Round-31: dictionary order is arbitrary, so
            // prefix(500) could evict the override just set.
            // Pin it and keep 499 others.
            var kept: [String: Bool] = [key: classic]
            for (otherKey, value) in overrides where otherKey != key {
                if kept.count >= 500 { break }
                kept[otherKey] = value
            }
            overrides = kept
        }
        classicOverrideCache = overrides
        UserDefaults.standard.set(overrides, forKey: classicOverrideKey)
    }
}
