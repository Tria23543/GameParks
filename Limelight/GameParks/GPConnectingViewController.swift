//
//  GPConnectingViewController.swift
//  GameParks
//
//  The design's connecting screen: a short checklist that does
//  real work — wake the PC if needed, confirm it over server-info,
//  build the stream exactly as upstream does, note the controller
//  state — and then pushes upstream's own stream view controller
//  onto the navigation stack, the way upstream's push segue does.
//  Every failure lands on words plus a next action, never a void.
//
//  Steps advance on the host's actual state, not on timers
//  (A-12): after each activateHost the screen waits — via the
//  session's GPHostsChanged notifications plus a polling fallback,
//  against a host re-resolved fresh by UUID at every check — until
//  the host reports online, with an explicit timeout. Every async
//  block carries the run generation it was scheduled in (A-34), so
//  a retry or a disappearance retires the previous run outright.
//

import UIKit
import GameController

/// The host's addresses usable as a secondary identity (D-17):
/// every address field the host carries, canonicalised
/// (Round-32: port/brackets/case/trailing-dot/IPv6
/// compression spellings of one address compare equal, and
/// loopback/unspecified/broadcast/multicast/localhost —
/// addresses that identify no particular PC — never count
/// as evidence). Local/active were the only fields before,
/// so a host re-sighted under its external/IPv6/candidate
/// address produced no evidence and failed resolution.
func gpKnownAddresses(of host: TemporaryHost) -> Set<String> {
    var raw: [String?] = [host.localAddress, host.activeAddress,
                          host.address, host.externalAddress,
                          host.ipv6Address]
    raw += (host.gpLocalAddressCandidates ?? []).map { $0 as String? }
    return Set(raw.compactMap { gpCanonicalAddress($0, forEvidence: true) })
}

/// GP v2.9 (E-06/E-07): a MAC address reduced to its lowercase
/// hex digits, so the same address spelled with different case
/// or separators ("AA:BB:…", "aa-bb-…", "AABB…") compares equal.
/// Nil for an absent address and for an all-zero one: the
/// placeholder "00:00:00:00:00:00" carries no identity and must
/// never count as tie-break evidence (both stream screens
/// already treat it as "no usable MAC").
func gpNormalisedMAC(_ mac: String?) -> String? {
    // Round-32: strict validation (gpCanonicalMAC) — the
    // old filter-hex-digits reduction accepted fragments
    // and junk-suffixed spellings as identity evidence.
    return gpCanonicalMAC(mac)
}

/// D-17: the shared C-23 re-resolution used by the Connecting,
/// Game and Host screens. A UUID match comes first (unchanged);
/// otherwise the name matches are collected — exactly one is the
/// C-23 substitution (unchanged). With more than one same-named
/// host, the matches are filtered by secondary-field agreement
/// with the identity captured at init: MAC where both sides have
/// one, else overlap of the known (local/active) addresses.
/// Exactly one survivor substitutes; zero or several survivors
/// is no substitution at all (nil), never a first-in-list guess.
/// GP v2.9 (E-06/E-07): the MAC comparison runs on normalised
/// addresses (gpNormalisedMAC) — v2.8 compared the raw strings,
/// so a case or separator difference defeated a genuine match;
/// a placeholder/all-zero MAC now counts as no MAC on either
/// side and the candidate falls through to the address test.
func gpResolveHost(in hosts: [TemporaryHost], uuid: String, name: String,
                   mac: String?, addresses: Set<String>,
                   original: TemporaryHost? = nil) -> TemporaryHost? {
    // The very instance the screen was opened with, still
    // in the list, is conclusively the same PC — no name
    // or evidence test applies to it.
    if let original = original,
       hosts.contains(where: { $0 === original }) {
        return original
    }
    if !uuid.isEmpty, let byUUID = hosts.first(where: { $0.uuid == uuid }) {
        return byUUID
    }
    // Round-31: a name is not identity on its own, and an
    // EMPTY name is not even a name — the old fallback
    // matched the one other empty-named PC in the list and
    // substituted it (streaming/pairing the wrong PC), and
    // a single same-named PC substituted with no evidence
    // at all. Substitution now always requires secondary
    // evidence (normalised MAC where both sides have one,
    // else known-address overlap) and exactly one survivor:
    // - non-empty name: same-named hosts, filtered by
    //   evidence;
    // - empty/whitespace name: no name matching at all —
    //   evidence alone, unique survivor only.
    func hasEvidence(_ candidate: TemporaryHost) -> Bool {
        if let capturedMAC = gpNormalisedMAC(mac),
           let candidateMAC = gpNormalisedMAC(candidate.mac) {
            return candidateMAC == capturedMAC
        }
        return !addresses.isEmpty
            && !gpKnownAddresses(of: candidate).isDisjoint(with: addresses)
    }
    let trimmedName = gpCanonicalHostName(name)
    let pool = trimmedName.isEmpty
        ? hosts
        : hosts.filter {
            gpCanonicalHostName(($0.name as String?) ?? "") == trimmedName
        }
    let survivors = pool.filter(hasEvidence)
    return survivors.count == 1 ? survivors.first : nil
}

final class GPConnectingViewController: GPBaseViewController {
    private var session: GPSessionController { GPSessionController.shared() }

    private enum StepState {
        case pending, active, done, warning, failed
    }

    private enum Phase {
        case idle, waking, starting, finished
    }

    private let hostUUID: String
    private let hostName: String
    /// D-17: the secondary identity captured at init, used to
    /// tie-break duplicate-name re-resolution.
    private let hostMAC: String?
    private let hostAddresses: Set<String>
    /// D-17: set when re-resolution found several same-named
    /// hosts and no secondary-field survivor — the launch must
    /// fail rather than stream from the stale host object.
    private var hostAmbiguous = false
    /// Review-26: set when re-resolution finds no trace of
    /// the host at all (no UUID match, no same-named host):
    /// it was removed while connecting. The sequence fails
    /// at once instead of waiting out the online timeout
    /// against — or launching from — the stale host object.
    private var hostRemoved = false
    private var host: TemporaryHost
    private let app: TemporaryApp

    private var stepRows: [(card: UIView, icon: UILabel, label: UILabel, spinner: UIActivityIndicatorView)] = []
    /// Round-32: last step announcement spoken, so repeat
    /// setStep calls for one transition don't re-announce.
    private var lastAnnouncedStep: String?
    private var originalStepTitles: [String] = []
    private let footerStack = UIStackView()
    private weak var cancelButton: UIButton? // UI-28
    private var cancelled = false
    private var launched = false
    /// Terminal failure for the current run: once
    /// showFailure has fired, nothing in the run may
    /// advance, re-arm, or overwrite the failure — only
    /// Try again (retryTapped -> runSequence) or leaving
    /// the screen ends it. Reset by runSequence.
    private var failed = false
    /// Review-15 B3: the stream screen built and waiting for
    /// its delayed launch. Backgrounding inside that delay
    /// used to drop the launch entirely (phase .finished, so
    /// the foreground handler did nothing) and strand the
    /// user on a completed checklist.
    private var pendingLaunchVC: UIViewController?
    private var runGeneration = 0
    private var phase: Phase = .idle

    // The in-flight state wait (A-12): one at a time, driven by
    // host-change notifications and a polling fallback.
    private var waitDeadline: Date?
    private var waitOnOnline: (() -> Void)?
    private var waitOnTimeout: (() -> Void)?
    private var lastActivation: Date?
    // B-26: each wait gets its own token, bumped when the wait is
    // installed or cleared — a poll chain from a superseded wait
    // can no longer re-arm against its successor's closures.
    private var waitToken = 0

    init(host: TemporaryHost, app: TemporaryApp) {
        self.host = host
        self.app = app
        self.hostUUID = host.uuid ?? ""
        self.hostName = (host.name as String?) ?? "" // Review-9 B-L2: nil name trapped
        self.hostMAC = host.mac
        self.hostAddresses = gpKnownAddresses(of: host)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Review-3 B4: this launch cancels any delayed quit still
        // pending from the stream the user just left.
        GPSessionController.shared().noteLaunchBegan()
        contentStack.addArrangedSubview(makeHeader(
            title: "Connecting…",
            subtitle: "\(app.gpDisplayName()) · \(host.gpDisplayName(fallback: "your PC"))",
            showsBack: true))

        let settings = DataManager().getSettings()
        // B-41 (mirrored from GPGame): the height goes through the
        // same label mapping Stream settings uses — 2160 is "4K",
        // not "2160p".
        // v2.60 group C: per-game override over global, as
        // the stream build will apply it.
        let perGame = GPPerGameSettings.override(host: host, app: app)
        let settingsHeight = perGame?.height
            ?? settings?.height?.intValue ?? 1080
        let settingsFps = GPSettingsStore.effectiveFps(
            stored: perGame?.fps
                ?? settings?.framerate?.intValue ?? 60) // Round-30
        let streamSummary = "\(settingsHeight == 2160 ? "4K" : "\(settingsHeight)p")\(settingsFps)"
        // D-23: resume counts only when BOTH ids are non-empty
        // and equal (the A-77 discipline GPGame's isThisApp
        // uses) — an optional-to-optional comparison is true
        // when both ids are nil.
        let runningID = GPSessionController.shared().runningApp(for: host)?.id ?? ""
        let appID = app.id ?? ""
        let resuming = !runningID.isEmpty && !appID.isEmpty && runningID == appID
        let stepTitles = [
            "Waking \(host.gpDisplayName(fallback: "your PC"))",
            resuming ? "Resuming the game" : "Starting the game",
            "Negotiating stream · \(streamSummary)",
            "Controller", // UI-28: neutral until one actually connects
        ]
        originalStepTitles = stepTitles
        for title in stepTitles {
            contentStack.addArrangedSubview(makeStepRow(title: title))
        }

        // A-50: an explicit way out, wired to the same cancelled
        // flag as disappearing. UI-28: this Cancel is the one
        // exit while connecting; the header Back is hidden
        // (its button is the first arranged subview) so the
        // screen never shows two exits for one state. The
        // failure footer keeps its own Back and hides Cancel.
        if let header = contentStack.arrangedSubviews.first as? UIStackView,
           let back = header.arrangedSubviews.first as? UIButton {
            back.isHidden = true
        }
        let cancelButton = gpSecondaryButton("Cancel")
        cancelButton.accessibilityLabel = "Cancel connecting"
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        self.cancelButton = cancelButton
        contentStack.addArrangedSubview(cancelButton)

        footerStack.axis = .vertical
        footerStack.spacing = 12
        contentStack.addArrangedSubview(footerStack)

        NotificationCenter.default.addObserver(self, selector: #selector(hostsChanged),
                                               name: .GPHostsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground),
                                               name: UIApplication.didBecomeActiveNotification, object: nil) // Review-14 B-F16
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // A shown failure is terminal: reappearing (a modal
        // over this screen dismissed, say) must not restart
        // the sequence behind the failure footer.
        if !launched, !failed {
            runSequence()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !launched {
            cancelled = true
            pendingLaunchVC = nil // Review-15 B3
            runGeneration += 1
            clearWait()
        }
    }

    @objc private func cancelTapped() {
        cancelled = true
        pendingLaunchVC = nil // Review-15 B3
        runGeneration += 1
        clearWait()
        gpGoBack()
    }

    /// A-50: foregrounding re-validates the current step — if the
    /// wait's state has gone stale, restart the wait for that step.
    @objc private func appWillEnterForeground() {
        // Review-14 B-F16: only as the active, topmost, in-window
        // screen — foregrounding under a modal/covered screen
        // restarted steps and duplicated activation, and the
        // willEnterForeground timing ran before active.
        guard !launched, !cancelled, !failed,
              UIApplication.shared.applicationState == .active,
              view.window != nil,
              navigationController?.topViewController === self,
              presentedViewController == nil else { return }
        refreshHost()
        switch phase {
        case .waking, .starting:
            if waitOnOnline == nil {
                // The wait was cleared while backgrounded; restart
                // the current step's wait from scratch.
                if phase == .waking {
                    stepWake()
                } else {
                    stepStart()
                }
            } else {
                checkWait()
            }
        case .idle:
            break
        case .finished:
            // Review-15 B3: re-arm a launch the backgrounding
            // swallowed.
            if let pending = pendingLaunchVC {
                scheduleLaunch(streamVC: pending)
            }
        }
    }

    @objc private func hostsChanged() {
        // Terminal failure: later host changes (the PC
        // re-added, another removal notice) neither revive
        // the run nor overwrite the failure already shown.
        guard !failed else { return }
        // Review-26: a removal lands here first — fail now,
        // whatever step/wait is current, instead of at the
        // online deadline (or never, past the wait).
        if !launched, !cancelled {
            refreshHost()
            let step = phase == .waking ? 0 : (phase == .starting ? 1 : 2)
            if failIfHostRemoved(step: step) { return }
            if failIfHostAmbiguous(step: step) { return }
        }
        // A host-list change may be the state we've been waiting
        // for — re-check immediately instead of waiting for a poll.
        guard waitOnOnline != nil else { return }
        checkWait()
    }

    // MARK: - Checklist UI

    private func makeStepRow(title: String) -> UIView {
        let card = UIView()
        card.backgroundColor = GPColor.panel
        card.layer.cornerRadius = 16

        let icon = gpLabel("○", font: GPFont.display(16, weight: .bold), color: GPColor.textFaint, lines: 1)
        icon.textAlignment = .center
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = GPColor.accent
        spinner.isHidden = true
        let label = gpLabel(title, font: GPFont.body(15, weight: .semibold), color: GPColor.textSecondary, lines: 0)

        let iconBox = UIView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(icon)
        iconBox.addSubview(spinner)

        let row = UIStackView(arrangedSubviews: [iconBox, label])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(row)

        NSLayoutConstraint.activate([
            iconBox.widthAnchor.constraint(equalToConstant: 24),
            iconBox.heightAnchor.constraint(equalToConstant: 24),
            icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            row.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
        ])
        // Round-32: one VoiceOver element per step — the
        // glyph (○/✓/!/✕), spinner and label were separate
        // elements, so the step's state was never spoken.
        card.isAccessibilityElement = true
        card.accessibilityTraits = [.staticText]
        card.accessibilityLabel = title
        icon.isAccessibilityElement = false
        label.isAccessibilityElement = false
        spinner.isAccessibilityElement = false
        stepRows.append((card: card, icon: icon, label: label, spinner: spinner))
        return card
    }

    private func setStep(_ index: Int, state: StepState, text: String? = nil) {
        guard stepRows.indices.contains(index) else { return }
        let row = stepRows[index]
        if let text = text {
            row.label.text = text
        }
        switch state {
        case .pending:
            row.icon.text = "○"
            row.icon.textColor = GPColor.textFaint
            row.spinner.stopAnimating()
            row.spinner.isHidden = true
            row.icon.isHidden = false
            row.label.textColor = GPColor.textSecondary
        case .active:
            row.spinner.startAnimating()
            row.spinner.isHidden = false
            row.icon.isHidden = true
            row.label.textColor = GPColor.textPrimary
        case .done:
            row.icon.text = "✓"
            row.icon.textColor = GPColor.accent
            row.spinner.stopAnimating()
            row.spinner.isHidden = true
            row.icon.isHidden = false
            row.label.textColor = GPColor.textPrimary
        case .warning:
            row.icon.text = "!"
            row.icon.textColor = GPColor.warning
            row.spinner.stopAnimating()
            row.spinner.isHidden = true
            row.icon.isHidden = false
            row.label.textColor = GPColor.textPrimary
        case .failed:
            row.icon.text = "✕"
            row.icon.textColor = GPColor.danger
            row.spinner.stopAnimating()
            row.spinner.isHidden = true
            row.icon.isHidden = false
            row.label.textColor = GPColor.textPrimary
        }
        // Round-32: spoken step state + announcement on
        // transitions (failure itself is announced by
        // showFailure, so .failed does not double-speak).
        let stateText: String
        switch state {
        case .pending: stateText = "waiting"
        case .active: stateText = "in progress"
        case .done: stateText = "done"
        case .warning: stateText = "warning"
        case .failed: stateText = "failed"
        }
        let spoken = "Step \(index + 1) of \(stepRows.count): "
            + "\(row.label.text ?? ""), \(stateText)"
        row.card.accessibilityLabel = spoken
        if state != .pending, state != .failed,
           UIAccessibility.isVoiceOverRunning,
           lastAnnouncedStep != spoken {
            lastAnnouncedStep = spoken
            UIAccessibility.post(notification: .announcement,
                                 argument: spoken)
        }
    }

    /// Shows the failure footer — terminally and
    /// idempotently. The first call wins: it retires the
    /// run (wait cleared, pending launch dropped, run
    /// generation bumped so scheduled polls/launches from
    /// this run can never fire) and every later call in
    /// the same run is a no-op, so a second failure path
    /// (a removal notice after a timeout, repeated host
    /// notifications) cannot rebuild the footer or replace
    /// the message under the user's finger. A failure
    /// also never lands after a launch or a cancel.
    /// Round-30: cause-specific next actions instead of
    /// every failure dead-ending at Try again / Back.
    private enum FailureAction {
        case retryOnly
        case pair
        case openHostPage
        case addPC
    }

    private func showFailure(message: String, action: FailureAction = .retryOnly) {
        guard !failed, !launched, !cancelled else { return }
        failed = true
        phase = .finished
        clearWait()
        pendingLaunchVC = nil
        runGeneration += 1
        footerStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let note = GPMessageView()
        let primaryTitle: String
        let primarySelector: Selector
        switch action {
        case .pair:
            primaryTitle = "Pair now"
            primarySelector = #selector(pairNowTapped)
        case .openHostPage:
            primaryTitle = "Open PC page"
            primarySelector = #selector(openHostPageTapped)
        case .addPC:
            primaryTitle = "Add PC by address"
            primarySelector = #selector(addPCTapped)
        case .retryOnly:
            primaryTitle = "Try again"
            primarySelector = #selector(retryTapped)
        }
        note.configure(title: "Couldn't connect", message: message, actionTitle: primaryTitle)
        note.actionButton.addTarget(self, action: primarySelector, for: .touchUpInside)
        footerStack.addArrangedSubview(note)
        if action != .retryOnly {
            let retryButton = gpSecondaryButton("Try again")
            retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)
            footerStack.addArrangedSubview(retryButton)
        }
        let backButton = gpSecondaryButton("Back")
        backButton.addTarget(self, action: #selector(gpGoBack), for: .touchUpInside)
        footerStack.addArrangedSubview(backButton)
        // UI-28: failure state has one exit (this Back);
        // Cancel belongs to the connecting state only.
        cancelButton?.isHidden = true
        // Round-32: the failure footer appears without a
        // screen change — announce it, or VoiceOver users
        // are left on a checklist that silently stopped.
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(
                notification: .announcement,
                argument: "Couldn't connect. \(message)")
        }
    }

    @objc private func retryTapped() {
        // One retry per failure: a second tap delivered
        // after the footer (and this button) was torn down
        // must not start a second run over the first.
        guard failed else { return }
        footerStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        cancelButton?.isHidden = false // UI-28: connecting again
        // A-105: restore the original step titles as well as states.
        for index in stepRows.indices {
            let title = originalStepTitles.indices.contains(index) ? originalStepTitles[index] : nil
            setStep(index, state: .pending, text: title)
        }
        runSequence()
    }

    @objc private func pairNowTapped() {
        refreshHost()
        // Round-32: never act on the stale host object when
        // re-resolution is ambiguous (duplicate names).
        guard !hostRemoved, !hostAmbiguous else { return }
        GPSessionController.shared().selectHost(host)
        gpPresentOnce(GPPairingViewController(host: host))
    }

    @objc private func openHostPageTapped() {
        refreshHost()
        guard !hostRemoved, !hostAmbiguous else { return }
        GPSessionController.shared().selectHost(host)
        gpPushOnce(GPHostViewController(host: host))
    }

    @objc private func addPCTapped() {
        presentAddByAddress()
    }

    // MARK: - State waiting (A-12)

    private func clearWait() {
        waitDeadline = nil
        waitOnOnline = nil
        waitOnTimeout = nil
        // B-26: retire any poll chain still carrying this wait's
        // token, so it cannot re-arm against the next wait.
        waitToken += 1
    }

    /// Waits until the freshly re-resolved host reports .online.
    /// `activateHost` is (re-)issued at most every few seconds;
    /// progress is driven by GPHostsChanged plus a 0.5 s polling
    /// fallback, and the wait fails at the absolute deadline.
    private func waitForOnline(timeout: TimeInterval,
                               onOnline: @escaping () -> Void,
                               onTimeout: @escaping () -> Void) {
        guard !failed, !cancelled else { return }
        let generation = runGeneration
        waitToken += 1
        let token = waitToken
        waitDeadline = Date().addingTimeInterval(timeout)
        waitOnOnline = onOnline
        waitOnTimeout = onTimeout
        lastActivation = nil
        scheduleWaitPoll(generation: generation, token: token)
        checkWait()
    }

    private func scheduleWaitPoll(generation: Int, token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            // B-26: the token check is what retires this chain when
            // checkWait's synchronous online callback installs the
            // NEXT step's wait under the same run generation — the
            // old chain must not re-arm against the new wait.
            guard let self = self, !self.cancelled, generation == self.runGeneration,
                  token == self.waitToken, self.waitOnOnline != nil else { return }
            self.checkWait()
            if self.waitOnOnline != nil, token == self.waitToken {
                self.scheduleWaitPoll(generation: generation, token: token)
            }
        }
    }

    private func checkWait() {
        guard !cancelled, !failed, let onOnline = waitOnOnline, let onTimeout = waitOnTimeout,
              let deadline = waitDeadline else { return }
        // Review-14 B-F16: no activation/launch progress while
        // backgrounded or covered; the foreground handler
        // re-checks (deadline preserved, not reset).
        guard UIApplication.shared.applicationState == .active,
              view.window != nil,
              navigationController?.topViewController === self else { return }
        refreshHost()
        if failIfHostRemoved(step: phase == .waking ? 0 : 1) {
            return // Review-26
        }
        if failIfHostAmbiguous(step: phase == .waking ? 0 : 1) {
            return // Round-32
        }
        if host.state == .online {
            clearWait()
            onOnline()
            return
        }
        if Date() >= deadline {
            clearWait()
            onTimeout()
            return
        }
        // Keep the server-info round trips coming, spaced out.
        if lastActivation == nil || Date().timeIntervalSince(lastActivation!) >= 3 {
            lastActivation = Date()
            GPSessionController.shared().activateHost(host, userInitiated: false, skipFastPath: true)
        }
    }

    // MARK: - The sequence

    private func runSequence() {
        runGeneration += 1
        cancelled = false
        failed = false // a fresh run ends the last run's terminal failure
        pendingLaunchVC = nil // Review-15 B3: retry starts clean
        clearWait()
        stepWake()
    }

    private func stepWake() {
        guard !cancelled, !failed else { return }
        phase = .waking
        refreshHost()
        if failIfHostRemoved(step: 0) { return } // Review-26
        // Round-32: ambiguous duplicate-name resolution
        // must fail before waking/activating the stale
        // host object — it used to act on it through the
        // wake and start steps and only fail at negotiate.
        if failIfHostAmbiguous(step: 0) { return }
        if host.state == .online {
            setStep(0, state: .done)
            stepStart()
            return
        }
        setStep(0, state: .active)
        _ = GPSessionController.shared().wakeHost(host) // Review-11 B-L5
        // A-49: an absolute deadline, not a poll count; the failure
        // copy only blames Wake-on-LAN when a wake could be sent.
        let hostName = host.gpDisplayName(fallback: "Your PC")
        let hasUsableMAC = GPSessionController.shared().canWakeHost(host) // Review-11 B-L5
        waitForOnline(timeout: 30, onOnline: { [weak self] in
            self?.setStep(0, state: .done)
            self?.stepStart()
        }, onTimeout: { [weak self] in
            guard let self = self else { return }
            self.setStep(0, state: .failed)
            if hasUsableMAC {
                self.showFailure(message: "\(hostName) didn't answer. Check that it's on, Sunshine is running, and Wake-on-LAN is enabled on the PC.",
                                 action: .openHostPage)
            } else {
                self.showFailure(message: "\(hostName) didn't answer. Check that it's on and Sunshine is running.",
                                 action: .openHostPage)
            }
        })
    }

    private func stepStart() {
        guard !cancelled, !failed else { return }
        phase = .starting
        refreshHost()
        if failIfHostRemoved(step: 1) { return }
        if failIfHostAmbiguous(step: 1) { return }
        setStep(1, state: .active)
        // One fresh server-info round trip so the running-game
        // state is current before we launch (upstream fetches it
        // in its host-tap flow for the same reason) — and the step
        // advances on the host actually reporting online (A-12),
        // failing only at the explicit timeout. The wait issues
        // the activation itself (see checkWait).
        waitForOnline(timeout: 15, onOnline: { [weak self] in
            guard let self = self else { return }
            self.setStep(1, state: .done)
            self.stepNegotiate()
        }, onTimeout: { [weak self] in
            guard let self = self else { return }
            self.setStep(1, state: .failed)
            self.showFailure(message: "Lost contact with \(self.host.gpDisplayName(fallback: "your PC")) while starting. Check the PC and your Wi-Fi, then try again.")
        })
    }

    private func stepNegotiate() {
        guard !cancelled, !failed else { return }
        phase = .finished
        setStep(2, state: .active)
        // A-12: build the stream config from the host as the
        // session holds it *now* — address, cert and codec support
        // all come from app.host at build time.
        refreshHost()
        if failIfHostRemoved(step: 2) { return } // Review-26
        // D-17: an ambiguous duplicate-name re-resolution never
        // substituted, so `host` is still the stale object —
        // building a config from it could stream the wrong PC.
        // Fail through this step's existing failure path instead.
        if failIfHostAmbiguous(step: 2) { return }
        // Review-4 B-L7 (partial): validate what the stream
        // config needs before building it, with GameParks
        // wording instead of the engine's downstream alert.
        // Review-13 B-M1: paired without a pinned cert must re-pair.
        if host.pairState != .paired || (host.serverCert?.isEmpty ?? true) {
            setStep(2, state: .failed)
            showFailure(message: "This phone isn't paired with \(host.gpDisplayName(fallback: "your PC")) yet. Pair with your PC first, then try again.",
                        action: .pair)
            return
        }
        if (host.activeAddress ?? "").isEmpty {
            setStep(2, state: .failed)
            showFailure(message: "GameParks doesn't have an address for \(host.gpDisplayName(fallback: "your PC")) yet. Open the PC page and reconnect, then try again.",
                        action: .openHostPage)
            return
        }
        if (app.id ?? "").isEmpty {
            setStep(2, state: .failed)
            showFailure(message: "\(app.gpDisplayName(fallback: "This game")) has no launch ID from Sunshine, so it can't be started. Check it in Sunshine's app list on the PC.")
            return
        }
        app.host = host
        let session = GPSessionController.shared()
        guard let streamVC = session.streamViewController(for: app) else {
            setStep(2, state: .failed)
            showFailure(message: "The stream couldn't be set up for \(app.gpDisplayName(fallback: "this game")). Try again, or restart Sunshine on the PC.")
            return
        }
        setStep(2, state: .done)
        stepController(streamVC: streamVC)
    }

    private func stepController(streamVC: UIViewController) {
        guard !cancelled, !failed else { return }
        // Round-30: say what will actually be used — absolute
        // touch and OSC-off both mean no touch controls.
        let controllers = GCController.controllers()
        if !controllers.isEmpty {
            let name = controllers.first?.vendorName
            setStep(3, state: .done,
                    text: name?.isEmpty == false ? "Controller connected — \(name!)" : "Controller connected")
        } else {
            let settings = DataManager().getSettings()
            if settings?.absoluteTouchMode ?? false {
                setStep(3, state: .warning,
                        text: "No controller — absolute touch will be used; on-screen controls are off")
            } else {
                let level = settings?.onscreenControls?.intValue ?? 1
                if level == 0 {
                    setStep(3, state: .warning,
                            text: "No controller and on-screen controls are off — turn them on in Settings")
                } else {
                    setStep(3, state: .warning,
                            text: "No controller — on-screen controls will be used")
                }
            }
        }
        pendingLaunchVC = streamVC // Review-15 B3
        scheduleLaunch(streamVC: streamVC)
    }

    /// Review-15 B3: the delayed launch, re-armable. If the
    /// app is backgrounded (or this screen covered) when the
    /// delay fires, pendingLaunchVC stays set and the
    /// foreground handler schedules it again instead of the
    /// launch being lost.
    private func scheduleLaunch(streamVC: UIViewController) {
        let generation = runGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self, !self.cancelled, !self.launched, !self.failed,
                  generation == self.runGeneration,
                  self.pendingLaunchVC === streamVC else { return }
            guard UIApplication.shared.applicationState == .active,
                  self.view.window != nil,
                  self.navigationController?.topViewController === self,
                  self.presentedViewController == nil else {
                return // stays pending; foreground re-arms (B3)
            }
            // Review-26: removed inside the launch delay —
            // never push a stream for a removed PC.
            self.refreshHost()
            if self.failIfHostRemoved(step: 2) { return }
            if self.failIfHostAmbiguous(step: 2) { return }
            self.launch(streamVC: streamVC)
        }
    }

    private func launch(streamVC: UIViewController) {
        // Review-12 B-M2: never push a second stream screen.
        // Nor push one at all once the run has failed.
        guard !launched, !failed, !cancelled else { return }
        // Review-13 B-L4: push FIRST, side effects after. The
        // stats session and noteStreamStarted (discovery stop,
        // stream-active latch) used to run before gpPushOnce —
        // when the push was refused (transition running, not
        // topmost) a phantom session ran and discovery stayed
        // stopped with no stream on screen.
        guard gpPushOnce(streamVC) else {
            pendingLaunchVC = nil // Review-15 B3
            setStep(2, state: .failed)
            showFailure(message: "The stream couldn't be started just now. Try again.")
            return
        }
        launched = true
        pendingLaunchVC = nil // Review-15 B3
        let settings = DataManager().getSettings()
        // A-43: the stats session starts at the last responsible
        // moment — immediately before the stream is handed over —
        // so negotiation time is never counted as playtime.
        // Round-30: pending until the stream actually
        // connects (confirmPendingSession from the stream
        // screen's connectionStarted) — a failed connection
        // counts no playtime/session/last-played/data.
        // Audit R-10: a power entry is not a game —
        // launching Sleep/Shut down/Restart records no
        // playtime, session or last-played.
        if GPPowerApps.kind(ofAppNamed: app.name) == nil {
        GPStats.shared.beginPendingSession(appKey: GPCatalog.appKey(host: host, app: app),
                                    appName: app.gpDisplayName(),
                                    hostName: host.gpDisplayName(),
                                    // v2.60 group C: the bitrate this
                                    // game actually streams at, so
                                    // the data estimate follows a
                                    // per-game override.
                                    bitrateKbps: GPPerGameSettings.override(host: host, app: app)?.bitrateKbps
                                        ?? settings?.bitrate?.intValue ?? 20000)
        }
        GPSessionController.shared().noteStreamStarted()
    }

    private func refreshHost() {
        // B-35: the A-77 fallback GPGame/GPHost already have — a
        // non-empty UUID matches by UUID; an empty UUID falls back
        // to the name captured at init. UUID-only matching made
        // this a permanent no-op for an empty UUID (and froze it
        // the same way if the server ever rewrote the UUID), so
        // the whole launch ran on a stale host object.
        // C-23: the name fallback now engages whenever the UUID
        // match fails, not only when the captured UUID is empty —
        // a server-side UUID rewrite otherwise kept the freeze
        // B-35 described. UUID match still comes first.
        // D-17: the shared helper tie-breaks duplicate names by
        // the secondary identity captured at init and substitutes
        // nothing when the tie-break is itself ambiguous.
        let hosts = GPSessionController.shared().hosts
        if let current = gpResolveHost(in: hosts, uuid: hostUUID, name: hostName,
                                       mac: hostMAC, addresses: hostAddresses, original: host) {
            host = current
            hostAmbiguous = false
            hostRemoved = false
        } else {
            // No substitution. Round-31: with the evidence
            // rule, a single same-named (or empty-named)
            // host without MAC/address evidence is also no
            // substitution — it must fail terminally here,
            // never proceed on the stale host object. Only
            // several same-named hosts is the ambiguous
            // case stepNegotiate fails on; everything else
            // is treated as removed while connecting
            // (Review-26).
            let trimmedName = gpCanonicalHostName(hostName)
            let sameNamed = trimmedName.isEmpty ? 0 : hosts.filter {
                gpCanonicalHostName(($0.name as String?) ?? "")
                    == trimmedName
            }.count
            hostAmbiguous = sameNamed > 1
            hostRemoved = !hostAmbiguous
        }
    }

    /// Review-26: terminal failure for a host removed
    /// mid-connect. Returns true when it fired, so callers
    /// stop their step/wait instead of proceeding on the
    /// stale host object.
    @discardableResult
    private func failIfHostRemoved(step: Int) -> Bool {
        // Already failed: still "stop" for every caller,
        // but do not re-fire the failure (showFailure is
        // idempotent; the step/footer work here would not
        // be). Returning false would let a caller proceed
        // on the stale host behind the failure footer.
        if failed { return true }
        guard hostRemoved, !launched else { return false }
        clearWait()
        pendingLaunchVC = nil
        setStep(step, state: .failed)
        let displayName = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        showFailure(message: "\(displayName.isEmpty ? "This PC" : displayName) was removed, so the game can't start. Add the PC again, then try again.",
                    action: .addPC)
        return true
    }

    /// Round-32: terminal failure for an ambiguous
    /// duplicate-name re-resolution. `host` is still the
    /// stale object the screen was opened with; waking,
    /// activating, pairing or streaming it could act on
    /// the wrong PC, so every step fails here instead of
    /// only the negotiate step.
    @discardableResult
    private func failIfHostAmbiguous(step: Int) -> Bool {
        if failed { return true }
        guard hostAmbiguous, !launched else { return false }
        clearWait()
        pendingLaunchVC = nil
        setStep(step, state: .failed)
        let displayName = hostName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        showFailure(message: "More than one PC is named \(displayName.isEmpty ? "the same" : "\"\(displayName)\""), and GameParks can't tell which one this game belongs to. Rename one of them in Sunshine, or remove the duplicate, then try again.")
        return true
    }
}
