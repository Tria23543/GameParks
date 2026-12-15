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
    private let titleLabel = gpLabel("Pairing", font: GPFont.display(20, weight: .bold), color: GPColor.textPrimary, lines: 1)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let pinLabel = gpLabel(nil, font: GPFont.display(40, weight: .extrabold), color: GPColor.accent, lines: 1)
    private let messageLabel = gpLabel(nil, font: GPFont.body(14), color: GPColor.textSecondary, lines: 0)
    private let cancelButton = gpSecondaryButton("Cancel")
    private let closeButton = gpPrimaryButton("Done")
    private let tryAgainButton = gpPrimaryButton("Try again")
    private var finished = false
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
    // Review-23 B3: neither does the contacting spinner.
    private var spinnerTimeoutWorkItem: DispatchWorkItem?

    init(host: TemporaryHost) {
        self.host = host
        self.hostUUID = host.uuid ?? ""
        self.hostName = host.name ?? ""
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
        view.addSubview(card)

        titleLabel.text = "Pairing with \(host.name ?? "your PC")"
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

        let stack = UIStackView(arrangedSubviews: [titleLabel, spinner, pinLabel, messageLabel, cancelButton, closeButton, tryAgainButton])
        stack.axis = .vertical
        stack.spacing = 14
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            card.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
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
    /// spun forever. 90 s outlasts the slowest legitimate
    /// path (coalesced activation + server-info round
    /// trips); showResult's failure path retires any
    /// still-pending coalesced retry.
    private func armSpinnerTimeout() {
        spinnerTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, !self.finished,
                  self.pinLabel.isHidden else { return }
            self.showResult(success: false,
                            message: "Couldn't reach this PC to start pairing. Check it is on and Sunshine is running, then try again.")
        }
        spinnerTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: workItem)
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
              errorHost === host || (!(host.uuid?.isEmpty ?? true) && errorHost.uuid == host.uuid),
              let message = note.userInfo?[GPHostInfoErrorMessageKey] as? String else {
            return
        }
        showResult(success: false, message: message)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Kick the flow off only once we're on screen, so the PIN
        // (delivered synchronously by the engine) has somewhere to go.
        guard !didStartPairing else { return }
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
        armSpinnerTimeout()
        GPSessionController.shared().selectHost(current)
        GPSessionController.shared().pairSelectedHost()
    }

    private func showPIN(_ pin: String) {
        guard !finished else { return }
        spinnerTimeoutWorkItem?.cancel() // Review-23 B3: PIN timeout takes over
        spinnerTimeoutWorkItem = nil
        spinner.stopAnimating()
        spinner.isHidden = true
        pinLabel.text = pin
        pinLabel.isHidden = false
        tryAgainButton.isHidden = true
        messageLabel.text = "On your PC, open Sunshine, go to its PIN page, and enter this PIN. Pairing finishes by itself once you do." // Review-13 B-L19
        // A-52: if nothing comes back, say so and offer a retry.
        pinTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, !self.finished, !self.pinLabel.isHidden else { return }
            self.pinLabel.isHidden = true
            self.messageLabel.text = "No response from the PC — check the PIN was accepted, then try again."
            self.tryAgainButton.isHidden = false
        }
        pinTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: workItem)
    }

    @objc private func tryAgainTapped() {
        // D-12: a blocked sheet must not cancel or re-pair the
        // owner's session-global attempt — it only dismisses.
        guard ownsPairingCallbacks else {
            cleanupAndDismiss()
            return
        }
        pinTimeoutWorkItem?.cancel()
        pinTimeoutWorkItem = nil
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

    private func showResult(success: Bool, message: String?) {
        guard !finished else { return }
        finished = true
        // Review-8: a failure shown while a coalesced pairing
        // retry is still pending (the in-flight activation failed
        // before pairing ever claimed) must retire that retry, or
        // it starts pairing behind this failure card. Cancelling
        // sets the flag the retry guard checks; Try again's fresh
        // request clears it. Only when no attempt is actually in
        // progress — a live attempt's own result already landed.
        if !success, ownsPairingCallbacks,
           !GPSessionController.shared().pairingInProgress {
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
        tryAgainButton.isHidden = true
        closeButton.isHidden = false
        if success {
            titleLabel.text = "Paired"
            messageLabel.text = "This phone is now paired with \(host.name ?? "your PC"). Your games are loading."
        } else {
            titleLabel.text = "Pairing failed"
            messageLabel.text = message ?? "Pairing did not complete. Check the PC is on and Sunshine is running, then try again."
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
