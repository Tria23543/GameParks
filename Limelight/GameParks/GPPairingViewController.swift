//
//  GPPairingViewController.swift
//  GameParks
//
//  The pairing sheet the host page presents. Three states, all on
//  one card: working (spinner), PIN (the number to type into the
//  Sunshine web UI), and failed (the engine's message). Cancel is
//  always available; every terminal state offers a way out. The
//  pairing itself runs in GPSessionController on the engine's
//  queues — this screen only renders its callbacks.
//

import UIKit

final class GPPairingViewController: UIViewController {
    // Review-23 B3: mutable — re-resolved against the
    // session's live host list before acting (below).
    private var host: TemporaryHost
    private let hostUUID: String
    private let hostName: String
    private let hostMAC: String?
    private let hostAddresses: Set<String>
    private let card = UIView()
    // UI-02: a long PC name wraps (card scrolls) instead of truncating.
    private let titleLabel = gpLabel("Pairing", font: GPFont.display(20, weight: .bold), color: GPColor.textPrimary, lines: 0)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let pinLabel = gpLabel(nil, font: GPFont.display(40, weight: .extrabold), color: GPColor.accent, lines: 1)
    private let messageLabel = gpLabel(nil, font: GPFont.body(14), color: GPColor.textSecondary, lines: 0)
    private let cancelButton = gpSecondaryButton("Cancel")
    private let closeButton = gpPrimaryButton("Done")
    private let tryAgainButton = gpPrimaryButton("Try again")
    private var finished = false
    /// Round-30: a terminal failure card is up — Try again
    /// is offered on it (the copy always said "then try
    /// again" but the button was hidden and finished
    /// blocked the handler).
    private var terminalFailure = false
    // A-35: pairing is kicked off on the first appearance only.
    private var didStartPairing = false
    // A-51: whatever callbacks were installed before this sheet,
    // restored on dismissal instead of being nil-ed out.
    private var savedOnPairingPIN: ((String) -> Void)?
    private var savedOnPairingResult: ((Bool, String?) -> Void)?
    // B-14: the ownership token this sheet stamps on the session
    // when it installs its callbacks — dismissal restores the saved
    // callbacks only while the token is still this sheet's.
    private let callbackToken = NSObject()
    // D-12: whether this sheet acquired the callback slots at
    // load (the C-17 install step). A sheet that did not is inert
    // as well as callback-clean: it must not start pairing, and
    // its Cancel / Try again must not touch the session-global
    // attempt the owning sheet is running.
    private var ownsPairingCallbacks: Bool {
        GPSessionController.shared().pairingCallbackOwner === callbackToken
    }
    // A-52: the displayed PIN does not wait forever.
    private var pinTimeoutWorkItem: DispatchWorkItem?
    // Audit-net V2: explicit certificate-change confirmation
    // for a host that already has a pinned cert. Pairing
    // does not start until the user confirms on this sheet.
    private var certChangeConfirmed = false
    private let certChangeButton = gpPrimaryButton("I understand — pair again")
    // Review-23 B3: neither does the contacting spinner.
    private var spinnerTimeoutWorkItem: DispatchWorkItem?

    init(host: TemporaryHost) {
        self.host = host
        self.hostUUID = host.uuid ?? ""
        self.hostName = (host.name as String?) ?? ""
        self.hostMAC = host.mac
        self.hostAddresses = gpKnownAddresses(of: host)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        // Review-11 B-L6: a sheet that leaves while its attempt
        // is still live (terminal card shown from hostsChanged/
        // hostInfoError, presenter dismissal) must cancel it —
        // otherwise pairing continues behind the closed sheet.
        if GPSessionController.shared().pairingCallbackOwner === callbackToken,
           GPSessionController.shared().pairingInProgress {
            GPSessionController.shared().cancelPairing()
        }
        // Review-4 B-L4: if the sheet leaves without
        // cleanupAndDismiss (dismissed by a presenter, stack
        // reset), hand the callback slots back under the same
        // token check, or they keep pointing at this dead sheet.
        pinTimeoutWorkItem?.cancel()
        spinnerTimeoutWorkItem?.cancel() // Review-23 B3
        let session = GPSessionController.shared()
        if session.pairingCallbackOwner === callbackToken {
            session.onPairingPIN = savedOnPairingPIN
            session.onPairingResult = savedOnPairingResult
            session.pairingCallbackOwner = nil
        }
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.6)

        card.backgroundColor = GPColor.panel
        card.layer.cornerRadius = 24
        card.translatesAutoresizingMaskIntoConstraints = false
        // UI-02: the card lives in a scroll view pinned to the
        // safe area. At AX text sizes / on a small phone the
        // card is taller than the screen and Cancel/Done/Try
        // again were unreachable; now it scrolls, and its
        // width is capped so it no longer stretches across an
        // iPad. Short content stays centred exactly as before.
        let scrollView = GPScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = false
        view.addSubview(scrollView)
        scrollView.addSubview(card)

        // Round-32: VoiceOver stays inside the pairing
        // card (it could wander to the screen behind this
        // over-full-screen sheet), the spinner is not an
        // unlabelled element, and the buttons say what
        // they close/cancel/retry.
        view.accessibilityViewIsModal = true
        spinner.isAccessibilityElement = false
        cancelButton.accessibilityLabel = "Cancel pairing"
        closeButton.accessibilityLabel = "Close pairing"
        tryAgainButton.accessibilityLabel = "Try pairing again"
        titleLabel.text = "Pairing with \(host.gpDisplayName(fallback: "your PC"))"
        messageLabel.text = "Contacting your PC…"
        messageLabel.textAlignment = .center
        pinLabel.textAlignment = .center
        pinLabel.isHidden = true
        titleLabel.textAlignment = .center
        spinner.color = GPColor.accent
        spinner.startAnimating()
        closeButton.isHidden = true

        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        tryAgainButton.addTarget(self, action: #selector(tryAgainTapped), for: .touchUpInside)
        tryAgainButton.isHidden = true
        certChangeButton.addTarget(self, action: #selector(certChangeConfirmedTapped), for: .touchUpInside)
        certChangeButton.isHidden = true
        certChangeButton.accessibilityLabel = "I understand, pair again and replace the saved certificate"

        // UI-02: .fill (labels are centre-aligned) so title,
        // PIN and message wrap to the card width instead of
        // sizing to their unwrapped intrinsic width.
        pinLabel.adjustsFontSizeToFitWidth = true
        pinLabel.minimumScaleFactor = 0.5
        let stack = UIStackView(arrangedSubviews: [titleLabel, spinner, pinLabel, messageLabel, certChangeButton, cancelButton, closeButton, tryAgainButton])
        stack.axis = .vertical
        stack.spacing = 14
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let frame = scrollView.frameLayoutGuide
        let content = scrollView.contentLayoutGuide
        // As wide as the old 28pt margins allow, capped at
        // 480; centred vertically while it fits, top-anchored
        // and scrollable once it does not.
        let preferredWidth = card.widthAnchor.constraint(
            equalTo: frame.widthAnchor, constant: -56)
        preferredWidth.priority = UILayoutPriority(999)
        let centred = card.centerYAnchor.constraint(
            equalTo: frame.centerYAnchor)
        centred.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            content.widthAnchor.constraint(equalTo: frame.widthAnchor),
            content.heightAnchor.constraint(greaterThanOrEqualTo: frame.heightAnchor),
            card.centerXAnchor.constraint(equalTo: frame.centerXAnchor),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: frame.leadingAnchor, constant: 28),
            card.trailingAnchor.constraint(lessThanOrEqualTo: frame.trailingAnchor, constant: -28),
            card.topAnchor.constraint(greaterThanOrEqualTo: content.topAnchor, constant: 20),
            card.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
            preferredWidth,
            centred,
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
            certChangeButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
            cancelButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
            closeButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
            tryAgainButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        let session = GPSessionController.shared()
        // C-17: snapshot and install only while the slots are
        // free (no owner) or already this sheet's. If another
        // sheet owns them, its closures are not this sheet's to
        // snapshot: saving them here would make this sheet's
        // dismissal "restore" that sheet's dead [weak self]
        // closures instead of the callbacks that predated it.
        // Leaving the slots and the owner untouched also keeps
        // cleanupAndDismiss honest — its token check cannot
        // match this sheet, so it restores nothing on the way
        // out. If the slots are already this sheet's (a repeated
        // load), the originals saved on the first install are
        // kept — the closures below are this sheet's own, not
        // originals worth saving.
        if session.pairingCallbackOwner == nil {
            savedOnPairingPIN = session.onPairingPIN
            savedOnPairingResult = session.onPairingResult
            session.pairingCallbackOwner = callbackToken
        }
        if session.pairingCallbackOwner === callbackToken {
            session.onPairingPIN = { [weak self] pin in
                self?.showPIN(pin)
            }
            session.onPairingResult = { [weak self] success, message in
                self?.showResult(success: success, message: message)
            }
        }

        // Two outcomes arrive outside the pairing callbacks: the
        // server-info re-check inside activation can find the PC
        // already paired, or fail to reach it at all.
        NotificationCenter.default.addObserver(self, selector: #selector(hostsChanged),
                                               name: .GPHostsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(hostInfoError(_:)),
                                               name: .GPHostInfoError, object: nil)
    }

    /// Review-23 B3: re-resolve this sheet's host against
    /// the session's current host list (identity first,
    /// then the shared D-17 UUID/name+secondary rule).
    /// The sheet used to pair whatever object it was
    /// handed — or, at first appearance, whatever happened
    /// to be selected — even after that host was replaced
    /// or removed from the session while the sheet was up.
    /// Nil means the PC is no longer known: pairing it
    /// would act on a stale object.
    private func resolveMembership() -> TemporaryHost? {
        let hosts = GPSessionController.shared().hosts
        if let current = hosts.first(where: { $0 === host }) {
            return current
        }
        guard let current = gpResolveHost(in: hosts, uuid: hostUUID,
                                          name: hostName, mac: hostMAC,
                                          addresses: hostAddresses) else {
            return nil
        }
        host = current
        return current
    }

    /// Review-23 B3: the contacting spinner had no timeout
    /// — only the PIN did. An activation that ended
    /// without a PIN, an error or a paired host (unknown
    /// state, coalesced retry exhausted, host removed)
    /// spun forever. The bound must outlast the slowest
    /// legitimate path: a coalesced pairing activation
    /// retries for up to 120 s (240 x 0.5 s in the
    /// session) before it can even run, and that final
    /// activation then waits up to 15 s for the host
    /// state plus the HTTPS/HTTP server-info round trips
    /// (~10 s) before pairing claims and the PIN lands.
    /// The Try again path is slower still: its activation
    /// takes the same ~25 s to claim, and the claimed
    /// attempt can then queue behind the cancelled
    /// predecessor parked in its /pair request — the
    /// session watchdog defers its failure to claim
    /// + 210 s, so the PIN may legitimately arrive
    /// ~235 s after this timeout is armed. 240 s covers
    /// that whole chain with margin for main-queue
    /// scheduling slip in the retry chain.
    /// On timeout the live attempt (if pairing has
    /// claimed by then but no PIN arrived) is cancelled
    /// too — showResult's ordinary failure path only
    /// retires a still-pending coalesced retry, which
    /// would leave a claimed attempt running behind the
    /// failure card.
    private func armSpinnerTimeout() {
        spinnerTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, !self.finished,
                  self.pinLabel.isHidden else { return }
            self.showResult(success: false,
                            message: "Couldn't reach this PC to start pairing. Check it is on and Sunshine is running, then try again.",
                            cancelLiveAttempt: true)
        }
        spinnerTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 240, execute: workItem)
    }

    @objc private func hostsChanged() {
        guard !finished else { return }
        // Review-23 B3: a host that left the session while
        // the sheet was contacting it is a terminal
        // failure, not a spinner that never ends. (Only
        // once pairing was actually started — before
        // that, a transient list replacement must not
        // fail a sheet that has not acted yet.)
        guard let current = resolveMembership() else {
            // A live attempt reports through the pairing
            // callbacks; only a sheet still waiting for
            // pairing to claim fails on membership loss.
            if didStartPairing,
               !GPSessionController.shared().pairingInProgress {
                showResult(success: false,
                           message: "This PC is no longer in your list. Add it again, then pair.")
            }
            return
        }
        guard current.pairState == .paired else { return }
        showResult(success: true, message: nil)
    }

    @objc private func hostInfoError(_ note: Notification) {
        guard !finished,
              let errorHost = note.object as? TemporaryHost,
              let message = note.userInfo?[GPHostInfoErrorMessageKey] as? String,
              matchesSnapshot(errorHost) else {
            return
        }
        // Adopt the instance the error actually names, so
        // the result card (and any later re-resolution)
        // speaks about the session's current host object,
        // not the stale one this sheet was handed.
        host = errorHost
        showResult(success: false, message: message)
    }

    /// Whether an error's host is this sheet's PC, judged
    /// against the identity snapshot captured at init —
    /// not the live `host` object, whose UUID a
    /// server-side rewrite (or a list replacement that
    /// swapped the instance before this sheet
    /// re-resolved) may already have moved on from, so
    /// the old live-UUID comparison silently dropped
    /// genuine errors and the spinner ran to its
    /// timeout. Identity and a snapshot-UUID match are
    /// conclusive; otherwise the shared D-17 rule
    /// resolves the snapshot over the session's hosts
    /// plus the error's host, and only an unambiguous
    /// resolution to that very host counts (duplicate
    /// names still tie-break on MAC/address, never on
    /// first-in-list).
    private func matchesSnapshot(_ candidate: TemporaryHost) -> Bool {
        if candidate === host {
            return true
        }
        if !hostUUID.isEmpty, candidate.uuid == hostUUID {
            return true
        }
        var pool = GPSessionController.shared().hosts
        if !pool.contains(where: { $0 === candidate }) {
            pool.append(candidate)
        }
        return gpResolveHost(in: pool, uuid: hostUUID,
                             name: hostName, mac: hostMAC,
                             addresses: hostAddresses) === candidate
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Kick the flow off only once we're on screen, so the PIN
        // (delivered synchronously by the engine) has somewhere to go.
        // A terminal card can already be up by first appearance
        // (hostsChanged found the PC paired, or a host-info error
        // landed, while the sheet was being presented): a finished
        // sheet must not start pairing behind its own result.
        guard !didStartPairing, !finished else { return }
        didStartPairing = true
        // D-12: a blocked sheet (C-17) never acquired the callback
        // slots, so it must not start a pairing attempt either —
        // the attempt is session-global and belongs to the owner.
        guard ownsPairingCallbacks else { return }
        // Review-23 B3: pair THIS sheet's host, re-resolved
        // — pairSelectedHost alone paired whatever the
        // selection had moved to.
        guard let current = resolveMembership() else {
            showResult(success: false,
                       message: "This PC is no longer in your list. Add it again, then pair.")
            return
        }
        // Audit-net V2: a host with a pinned cert gets a
        // distinct certificate-change warning first. An
        // unauthenticated re-pair lure must not silently
        // replace the saved pin.
        if !certChangeConfirmed, let fingerprint = current.gpCertFingerprint {
            spinner.stopAnimating()
            spinner.isHidden = true
            titleLabel.text = "Certificate may have changed"
            messageLabel.text = "This PC was paired before (saved certificate \(fingerprint)). Pairing again can replace that saved certificate with a new one. Only continue if you reinstalled Sunshine/Apollo on this PC or removed this phone there — otherwise cancel, because another device may be pretending to be your PC."
            certChangeButton.isHidden = false
            return
        }
        armSpinnerTimeout()
        GPSessionController.shared().selectHost(current)
        GPSessionController.shared().pairSelectedHost()
    }

    @objc private func certChangeConfirmedTapped() {
        certChangeConfirmed = true
        certChangeButton.isHidden = true
        spinner.isHidden = false
        spinner.startAnimating()
        titleLabel.text = "Pairing with \(host.gpDisplayName(fallback: "your PC"))"
        messageLabel.text = "Contacting your PC…"
        guard ownsPairingCallbacks, let current = resolveMembership() else {
            showResult(success: false,
                       message: "This PC is no longer in your list. Add it again, then pair.")
            return
        }
        armSpinnerTimeout()
        GPSessionController.shared().selectHost(current)
        GPSessionController.shared().pairSelectedHost()
    }

    /// Sunshine PIN page URL for this host: strip any port
    /// from the active address, bracket bare IPv6, and use
    /// the web-UI port (httpsPort + 6, default 47990).
    private static func sunshinePinURL(for host: TemporaryHost) -> String {
        let raw = [host.activeAddress, host.localAddress, host.address]
            .compactMap { $0 }.first(where: { !$0.isEmpty }) ?? ""
        let webPort = host.httpsPort > 0 && host.httpsPort + 6 <= 65535
            ? Int(host.httpsPort) + 6 : 47990
        // Audit-net V17: only a plain IP/hostname may form
        // the PIN URL; anything else (stored junk, userinfo,
        // path tricks) falls back to localhost.
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_[]:%")
        guard !raw.isEmpty,
              raw.unicodeScalars.allSatisfy({ allowed.contains($0) })
        else { return "https://localhost:47990/pin" }
        let hostPart: String
        if raw.hasPrefix("[") {
            hostPart = String(raw.prefix(while: { $0 != "]" })) + "]"
        } else if raw.filter({ $0 == ":" }).count == 1,
                  let colon = raw.lastIndex(of: ":"),
                  raw[raw.index(after: colon)...].allSatisfy({ $0.isNumber }) {
            hostPart = String(raw[..<colon])
        } else if raw.contains(":") {
            hostPart = "[\(raw)]" // bare IPv6
        } else {
            hostPart = raw
        }
        return "https://\(hostPart):\(webPort)/pin"
    }

    private func showPIN(_ pin: String) {
        guard !finished else { return }
        spinnerTimeoutWorkItem?.cancel() // Review-23 B3: PIN timeout takes over
        spinnerTimeoutWorkItem = nil
        spinner.stopAnimating()
        spinner.isHidden = true
        pinLabel.text = pin
        // Round-32: speak the PIN digit by digit — as a
        // number VoiceOver read "1234" as one thousand
        // two hundred thirty-four.
        let spokenPIN = pin.map(String.init).joined(separator: " ")
        pinLabel.accessibilityLabel = "PIN \(spokenPIN)"
        pinLabel.isHidden = false
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(
                notification: .announcement,
                argument: "Pairing PIN \(spokenPIN). Enter it on your PC's Sunshine PIN page.")
        }
        tryAgainButton.isHidden = true
        // Round-30: name the actual Sunshine PIN address.
        // Web UI port is httpsPort + 6 (47984 -> 47990).
        let pinURL = Self.sunshinePinURL(for: host)
        // Audit-net V3/V17: localhost first, trusted-network
        // warning, and never teach accepting cert warnings.
        messageLabel.text = "On the PC itself, open https://localhost:47990/pin in a browser, enter this PIN and send. (From another device on your own trusted network: \(pinURL) — Sunshine uses a self-signed certificate there, so only use that address if it is really your PC.) Pair only on a network you trust. Pairing finishes by itself once you do."
        // A-52: if nothing comes back, say so and offer a retry.
        pinTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, !self.finished, !self.pinLabel.isHidden else { return }
            self.pinLabel.isHidden = true
            // Audit-net V17: the attempt ends with the PIN
            // window it displayed.
            GPSessionController.shared().cancelPairing()
            self.messageLabel.text = "That PIN has expired — tap Try again for a new PIN."
            self.tryAgainButton.isHidden = false
            if UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(
                    notification: .announcement,
                    argument: "No response from the PC. Check the PIN was accepted, then try again.")
            }
        }
        pinTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: workItem)
    }

    @objc private func tryAgainTapped() {
        // Round-30: Try again is valid from the PIN timeout
        // (not finished) and from a terminal failure card.
        // A success card never restarts pairing.
        guard !finished || terminalFailure else { return }
        // D-12: a blocked sheet must not cancel or re-pair the
        // owner's session-global attempt — it only dismisses.
        guard ownsPairingCallbacks else {
            cleanupAndDismiss()
            return
        }
        pinTimeoutWorkItem?.cancel()
        pinTimeoutWorkItem = nil
        // Round-30: reset the terminal card back to working.
        finished = false
        terminalFailure = false
        titleLabel.text = "Pairing with \(host.gpDisplayName(fallback: "your PC"))"
        cancelButton.isHidden = false
        closeButton.isHidden = true
        tryAgainButton.isHidden = true
        pinLabel.isHidden = true
        messageLabel.text = "Contacting your PC…"
        spinner.isHidden = false
        spinner.startAnimating()
        let session = GPSessionController.shared()
        // A-52: this button is revealed while a pairing may STILL
        // be in progress (the PIN timeout fires mid-attempt), and
        // the session's pairing claim is a no-op in that state —
        // so cancel the in-flight attempt first, or the retry
        // silently did nothing. The new attempt's PIN re-arms the
        // PIN timeout when it arrives (see showPIN).
        session.cancelPairing()
        // B-14: pair THIS sheet's host — re-select it first, in
        // case the selection moved while the sheet was up.
        // Review-23 B3: re-resolved against live membership,
        // not the stale object the sheet was handed.
        guard let current = resolveMembership() else {
            showResult(success: false,
                       message: "This PC is no longer in your list. Add it again, then pair.")
            return
        }
        armSpinnerTimeout()
        session.selectHost(current)
        session.pairSelectedHost()
    }

    private func showResult(success: Bool, message: String?,
                            cancelLiveAttempt: Bool = false) {
        guard !finished else { return }
        finished = true
        // Review-8: a failure shown while a coalesced pairing
        // retry is still pending (the in-flight activation failed
        // before pairing ever claimed) must retire that retry, or
        // it starts pairing behind this failure card. Cancelling
        // sets the flag the retry guard checks; Try again's fresh
        // request clears it. Ordinarily only when no attempt is
        // actually in progress — a live attempt's own result
        // already landed. The spinner timeout is the exception
        // (cancelLiveAttempt): it fires precisely when a claimed
        // attempt has produced no PIN, so that attempt is
        // cancelled as well instead of running on behind the
        // failure card until the session watchdog.
        if !success, ownsPairingCallbacks,
           cancelLiveAttempt || !GPSessionController.shared().pairingInProgress {
            GPSessionController.shared().cancelPairing()
        }
        pinTimeoutWorkItem?.cancel()
        pinTimeoutWorkItem = nil
        spinnerTimeoutWorkItem?.cancel() // Review-23 B3
        spinnerTimeoutWorkItem = nil
        spinner.stopAnimating()
        spinner.isHidden = true
        pinLabel.isHidden = true
        cancelButton.isHidden = true
        // Round-30: terminal failure offers Try again in
        // place, unless this sheet doesn't own pairing or
        // the PC is no longer in the list (retrying that
        // can only fail the same way; copy says add it again).
        terminalFailure = !success
        tryAgainButton.isHidden = success || !ownsPairingCallbacks
            || resolveMembership() == nil
        closeButton.isHidden = false
        if success {
            titleLabel.text = "Paired"
            messageLabel.text = "This phone is now paired with \(host.gpDisplayName(fallback: "your PC")). Your games are loading."
        } else {
            titleLabel.text = "Pairing failed"
            messageLabel.text = message ?? "Pairing did not complete. Check the PC is on and Sunshine is running, then try again."
        }
        // Round-32: the result replaces the card content
        // without a screen change — announce it.
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(
                notification: .announcement,
                argument: "\(titleLabel.text ?? ""). \(messageLabel.text ?? "")")
        }
    }

    @objc private func cancelTapped() {
        // D-12: only the sheet that owns the callback slots may
        // cancel the session-global attempt; a blocked sheet's
        // Cancel dismisses itself without touching it.
        if ownsPairingCallbacks {
            GPSessionController.shared().cancelPairing()
        }
        cleanupAndDismiss()
    }

    @objc private func closeTapped() {
        // Review-11 B-L6: Done on a terminal card can leave a
        // live attempt behind (the card can arrive via
        // hostsChanged/hostInfoError while pairing still runs).
        if ownsPairingCallbacks,
           GPSessionController.shared().pairingInProgress {
            GPSessionController.shared().cancelPairing()
        }
        cleanupAndDismiss()
    }

    private func cleanupAndDismiss() {
        // A-52: observers and the PIN timeout end with the sheet.
        NotificationCenter.default.removeObserver(self)
        pinTimeoutWorkItem?.cancel()
        pinTimeoutWorkItem = nil
        spinnerTimeoutWorkItem?.cancel() // Review-23 B3
        spinnerTimeoutWorkItem = nil
        // A-51: hand the callback slots back to whoever had them.
        // B-14: …but only if the slots are still THIS sheet's — if
        // a newer owner installed its own callbacks while this
        // sheet was up, restoring the saved ones would silently
        // replace them (the mirror image of A-51).
        let session = GPSessionController.shared()
        if session.pairingCallbackOwner === callbackToken {
            session.onPairingPIN = savedOnPairingPIN
            session.onPairingResult = savedOnPairingResult
            session.pairingCallbackOwner = nil
        }
        dismiss(animated: true)
    }
}
