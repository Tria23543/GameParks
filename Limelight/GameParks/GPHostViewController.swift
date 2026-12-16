//
//  GPHostViewController.swift
//  GameParks
//
//  The design's host screen: status at a glance, the facts rows,
//  and the actions — pair, wake, reconnect, add-a-game guidance,
//  remove. All loading for this screen happens here, after the
//  push that brought the user to it.
//

import UIKit
import GameController

@objc(GPHostViewController) final class GPHostViewController: GPBaseViewController { // Review-13 B-L20
    private var session: GPSessionController { GPSessionController.shared() }

    private let hostUUID: String
    /// Review-15 B10: lets the shortcut consumer tell whether
    /// this PC's page is already the open one.
    @objc var gpHostUuid: String { hostUUID }
    private let hostName: String
    /// D-17: the secondary identity captured at init, used to
    /// tie-break duplicate-name re-resolution.
    private let hostMAC: String?
    private let hostAddresses: Set<String>
    private var host: TemporaryHost
    private let dynamicStack = UIStackView()
    /// A-76: header labels, refreshed in rebuildContent.
    private var headerTitleLabel: UILabel?
    private var headerSubtitleLabel: UILabel?
    /// A-24: set once re-resolution has failed; the page then shows
    /// a not-available state instead of stale content.
    private var hostUnavailable = false
    /// A-79: Reconnect feedback, cleared on the next state change.
    private var reconnectInProgress = false
    /// Review-4 B-L3: some activation exits post nothing, so the
    /// reconnect feedback also clears on a timeout.
    private var reconnectTimeoutWorkItem: DispatchWorkItem?
    /// UI-17: rendered games cap (Show all raises it).
    private var visibleGamesLimit = 100

    @objc init(host: TemporaryHost) { // Review-13 B-L20
        self.host = host
        self.hostUUID = host.uuid ?? ""
        self.hostName = (host.name as String?) ?? ""
        self.hostMAC = host.mac
        self.hostAddresses = gpKnownAddresses(of: host)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let header = makeHeader(title: host.gpDisplayName(fallback: "Your PC"),
                                subtitle: "Your host", showsBack: true)
        let headerLabels = (header as? UIStackView)?.arrangedSubviews.compactMap { $0 as? UILabel } ?? []
        headerTitleLabel = headerLabels.first
        headerSubtitleLabel = headerLabels.dropFirst().first
        contentStack.addArrangedSubview(header)
        dynamicStack.axis = .vertical
        dynamicStack.spacing = 16
        contentStack.addArrangedSubview(dynamicStack)

        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .GPHostsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .GPAppListChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(hostInfoError(_:)),
                                               name: .GPHostInfoError, object: nil)
        // A-80: keep the controller row honest while on this page.
        NotificationCenter.default.addObserver(self, selector: #selector(controllerChanged),
                                               name: .GCControllerDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(controllerChanged),
                                               name: .GCControllerDidDisconnect, object: nil)
        rebuildContent()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func controllerChanged() {
        requestContentRebuild()
    }

    /// Review-16 M1: re-resolve this page's host against
    /// the session's current host list before acting on it.
    /// stateChanged only runs on a notification, so a host
    /// removed (or replaced) while this page was covered —
    /// or before it first appeared — left viewDidAppear and
    /// every action operating on the stale object: pairing,
    /// waking, reconnecting or removing a PC that is no
    /// longer known. Returns false (and shows the
    /// unavailable state / pops, like stateChanged) when
    /// the host is gone.
    @discardableResult
    private func resolveMembership() -> Bool {
        let hosts = GPSessionController.shared().hosts
        if let current = gpResolveHost(in: hosts, uuid: hostUUID, name: hostName,
                                       mac: hostMAC, addresses: hostAddresses, original: host) {
            host = current
            hostUnavailable = false
            return true
        }
        if !hostUnavailable {
            hostUnavailable = true
            if navigationController?.topViewController === self,
               presentedViewController == nil {
                navigationController?.popViewController(animated: true)
            } else {
                requestContentRebuild()
            }
        }
        return false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Review-16 M1: membership first — never activate a
        // host that left the session while this page was
        // covered.
        guard resolveMembership() else { return }
        // Entering the PC page is the natural refresh point — the
        // same work upstream does when a host is tapped, done here
        // on the destination screen instead of blocking the tap.
        GPSessionController.shared().activateHost(host, userInitiated: false, skipFastPath: false)
    }

    @objc private func stateChanged() {
        reconnectInProgress = false
        reconnectTimeoutWorkItem?.cancel()
        reconnectTimeoutWorkItem = nil
        // A-77: a nil/empty UUID is unmatchable by UUID — fall back
        // to the host's name rather than never matching.
        // C-23: the name fallback now engages whenever the UUID
        // match fails, not only when the captured UUID is empty —
        // a server-side UUID rewrite otherwise froze this page on
        // the stale host object. UUID match still comes first.
        // D-17: the shared helper tie-breaks duplicate names by
        // the secondary identity captured at init; an ambiguous
        // result is no substitution, i.e. exactly the no-match
        // path below (the B-09 latch is not cleared for it).
        let hosts = GPSessionController.shared().hosts
        if let current = gpResolveHost(in: hosts, uuid: hostUUID, name: hostName,
                                       mac: hostMAC, addresses: hostAddresses, original: host) {
            host = current
            // B-09: a successful re-resolution clears the
            // unavailable latch — if the PC came back, the page
            // must not keep showing "no longer available" for the
            // rest of its life.
            hostUnavailable = false
        } else if !hostUnavailable {
            // A-24: the host is gone. Pop if this page is topmost;
            // otherwise show a not-available state (rebuildContent).
            hostUnavailable = true
            if navigationController?.topViewController === self {
                navigationController?.popViewController(animated: true)
                return
            }
        }
        requestContentRebuild()
    }

    @objc private func hostInfoError(_ note: Notification) {
        // D-19: compare against the LIVE host, not the captured
        // hostUUID — after a C-23 re-resolution the page's host
        // carries the new UUID, and errors posted for it must
        // still reach this page's alert.
        guard navigationController?.topViewController === self,
              let errorHost = note.object as? TemporaryHost,
              errorHost === host || (!(host.uuid?.isEmpty ?? true) && errorHost.uuid == host.uuid),
              let message = note.userInfo?[GPHostInfoErrorMessageKey] as? String else {
            return
        }
        presentAlert(title: "Connection failed", message: message)
    }

    // MARK: - Rendering

    override func rebuildContent() {
        dynamicStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let session = GPSessionController.shared()

        // A-76: header follows the freshest host object.
        headerTitleLabel?.text = host.gpDisplayName(fallback: "Your PC")

        if hostUnavailable {
            let message = GPMessageView()
            message.configure(title: "This PC is no longer available",
                              message: "It was removed or is no longer known to GameParks.",
                              actionTitle: "Back")
            message.actionButton.addTarget(self, action: #selector(gpGoBack), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
            return
        }

        // Status card
        let statusCard = GPCardButton()
        statusCard.isInfoOnly = true // Round-30: fact card, not a button
        let statusLine: String
        let detailLine: String
        switch host.state {
        case .online:
            statusLine = "Online"
            detailLine = host.pairState == .paired
                ? "Sunshine running · ready to stream"
                : "Online · not paired yet"
        case .offline:
            statusLine = "Offline"
            detailLine = "Not answering right now"
        default:
            statusLine = "Connecting…"
            detailLine = "Checking this PC"
        }
        statusCard.stack.addArrangedSubview(gpLabel(statusLine, font: GPFont.display(20, weight: .extrabold), color: GPColor.textPrimary, lines: 2))
        statusCard.stack.addArrangedSubview(gpLabel(detailLine, font: GPFont.body(13), color: GPColor.textSecondary, lines: 2))
        // Round-31: age-gated in the session; Home only
        // for a local connection.
        if host.state == .online, session.lastPingMs(for: host) >= 0 {
            // Audit M9: this is a full server-info round
            // trip, not an ICMP ping — label it honestly.
            let pingLabel = host.gpIsLocalConnection ? "Home PC response" : "PC response"
            statusCard.stack.addArrangedSubview(gpLabel("\(pingLabel) \(session.lastPingMs(for: host)) ms", font: GPFont.body(12, weight: .semibold), color: GPColor.accent, lines: 1))
        }
        dynamicStack.addArrangedSubview(statusCard)

        // Primary action for the current state
        if host.state != .online && host.pairState != .paired {
            // UI-31: say where Pair will appear instead of
            // it silently existing only when online.
            dynamicStack.addArrangedSubview(gpLabel(
                "Pairing appears here once this PC is online.",
                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        }
        if host.state == .online && host.pairState != .paired {
            let pairButton = gpPrimaryButton("Pair with PIN")
            pairButton.addTarget(self, action: #selector(pairTapped), for: .touchUpInside)
            dynamicStack.addArrangedSubview(pairButton)
        }
        // A-79: Wake is offered only when the PC is actually offline
        // — not while it is mid-handshake ("Connecting…").
        if host.state == .offline {
            // Review-11 B-L5: offer Wake only for a usable MAC.
            if GPSessionController.shared().canWakeHost(host) {
                let wakeButton = gpPrimaryButton("Wake PC")
                wakeButton.addTarget(self, action: #selector(wakeTapped), for: .touchUpInside)
                dynamicStack.addArrangedSubview(wakeButton)
                dynamicStack.addArrangedSubview(gpLabel("It may take a few moments for the PC to wake.",
                                                         font: GPFont.body(12), color: GPColor.textFaint, lines: 0))
            } else {
                let note = GPMessageView()
                note.configure(title: "Wake isn't available",
                               message: "This PC hasn't reported a usable MAC address, so a wake-up packet can't be addressed to it. It will appear here by itself when it's on.",
                               actionTitle: nil)
                dynamicStack.addArrangedSubview(note)
            }
        }

        // Facts
        dynamicStack.addArrangedSubview(gpSectionHeader("This PC"))
        let serverRow = GPRow(showsChevron: false)
        serverRow.isInfoOnly = true // Round-30
        serverRow.titleLabel.text = "Server software"
        // Review-12 B-L16: unknown until the host has actually
        // answered — not defaulting to "Sunshine".
        serverRow.valueLabel.text = host.state == .unknown
            ? "Not checked yet"
            : (host.isNvidiaServerSoftware ? "GeForce Experience" : "Sunshine")
        dynamicStack.addArrangedSubview(serverRow)

        let connectionRow = GPRow(showsChevron: false)
        connectionRow.isInfoOnly = true // Round-30
        connectionRow.titleLabel.text = "Connection"
        // A-48: claim "same network" only when the address in use is
        // the host's local address; otherwise stay neutral. The
        // no-address fall-through is state-aware (v2.6, completing
        // A-48): it used to print "Online · Sunshine ready" even
        // for an offline host, directly under an Offline status
        // card.
        if let active = host.activeAddress, let local = host.localAddress, active == local {
            connectionRow.subtitle = "Home Wi-Fi · same network"
        } else if host.activeAddress != nil {
            connectionRow.subtitle = "Network connection" // Review-12 B-L16: may still be LAN
        } else if host.state == .online {
            connectionRow.subtitle = "Online · Sunshine ready"
        } else if host.state == .offline {
            connectionRow.subtitle = "Offline"
        } else {
            connectionRow.subtitle = "Checking this PC"
        }
        connectionRow.valueLabel.text = session.lastPingMs(for: host) >= 0
            ? "\(session.lastPingMs(for: host)) ms" : "—"
        dynamicStack.addArrangedSubview(connectionRow)

        let controllerRow = GPRow(showsChevron: false)
        controllerRow.isInfoOnly = true // Round-30
        controllerRow.titleLabel.text = "Controller"
        let controllers = GCController.controllers()
        if controllers.isEmpty {
            controllerRow.subtitle = "Connect a controller to play"
            controllerRow.valueLabel.text = "Not connected"
        } else {
            let names = controllers.compactMap { $0.vendorName }.filter { !$0.isEmpty }
            controllerRow.subtitle = names.isEmpty ? "Connected to this phone" : names.joined(separator: ", ")
            controllerRow.valueLabel.text = controllers.count == 1 ? "Connected" : "\(controllers.count) connected"
        }
        dynamicStack.addArrangedSubview(controllerRow)

        // Audit-net V8/V4: trust state is visible — pinned
        // cert fingerprint, or unverified sighting.
        let trustRow = GPRow(showsChevron: false)
        trustRow.isInfoOnly = true
        trustRow.titleLabel.text = "Pairing certificate"
        if let fingerprint = host.gpCertFingerprint {
            trustRow.subtitle = "Pinned at pairing · \(fingerprint)"
            trustRow.valueLabel.text = "Pinned"
        } else {
            trustRow.subtitle = "Not paired yet — details from discovery are unverified until you pair"
            trustRow.valueLabel.text = "Unverified"
        }
        dynamicStack.addArrangedSubview(trustRow)

        let apps = GPAppPrefs.visibleApps(for: host) // Round-30
        let gamesRow = GPRow()
        // B-40: this row links to the Library — retitle it so the
        // page doesn't carry two "Games on this host" headings
        // (the games section below keeps that title), and count
        // the way Library counts: games only, not Desktop.
        gamesRow.titleLabel.text = "View in Library"
        // Round-30: count matches Library (games + Desktop).
        let gameCount = apps.filter { !GPCatalog.isDesktop($0) }.count
        gamesRow.valueLabel.text = apps.contains(where: { GPCatalog.isDesktop($0) })
            ? "\(gameCount) + Desktop" : "\(gameCount)"
        gamesRow.addTarget(self, action: #selector(gamesRowTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(gamesRow)

        // Actions
        dynamicStack.addArrangedSubview(gpSectionHeader("Actions"))
        let reconnectRow = GPRow()
        reconnectRow.titleLabel.text = "Reconnect to Sunshine"
        reconnectRow.subtitle = "If a stream ever misbehaves"
        if reconnectInProgress {
            reconnectRow.valueLabel.text = "Reconnecting…"
            reconnectRow.isEnabled = false
        }
        reconnectRow.addTarget(self, action: #selector(reconnectTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(reconnectRow)

        // Connection diagnostics (safe-a): ping/jitter/
        // loss to this PC plus a suggested bitrate and
        // resolution, applied only by an explicit tap on
        // that screen.
        let diagnosticsRow = GPRow()
        diagnosticsRow.titleLabel.text = "Connection diagnostics"
        diagnosticsRow.subtitle =
            "PC response time, jitter and loss, with a suggested bitrate"
        diagnosticsRow.addTarget(
            self, action: #selector(diagnosticsTapped),
            for: .touchUpInside)
        dynamicStack.addArrangedSubview(diagnosticsRow)


        // v2.60 group C: Power — Wake, plus sleep/shutdown/
        // restart through the PC's own Sunshine power
        // entries when they exist (stock Sunshine has no
        // power API to fake it with).
        let powerRow = GPRow()
        powerRow.titleLabel.text = "Power"
        let powerApps = GPPowerApps.powerApps(for: host)
        if host.state == .offline {
            // UI-31: Wake lives on the Wake PC button above;
            // this row no longer duplicates that route.
            powerRow.subtitle = GPSessionController.shared().canWakeHost(host)
                ? "Use Wake PC above while this PC is offline"
                : "This PC is offline"
        } else if !powerApps.isEmpty {
            powerRow.subtitle = powerApps.map { $0.kind.rawValue }
                .joined(separator: " · ") + " via Sunshine entries"
        } else {
            powerRow.subtitle = "Sleep, shut down or restart — setup needed"
        }
        powerRow.addTarget(self, action: #selector(powerTapped(_:)), for: .touchUpInside)
        dynamicStack.addArrangedSubview(powerRow)

        let removeRow = GPRow()
        removeRow.titleLabel.text = "Remove this PC"
        removeRow.subtitle = "Forget this PC on this phone"
        removeRow.titleLabel.textColor = GPColor.danger
        removeRow.addTarget(self, action: #selector(removeTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(removeRow)

        // Games
        if host.pairState == .paired {
            if apps.isEmpty {
                let message = GPMessageView()
                if let error = session.appListError(for: host) {
                    message.configure(title: "Couldn't load your games", message: error, actionTitle: "Try again")
                } else {
                    message.configure(title: "No games found on this PC yet",
                                      message: "Games appear here once they're in Sunshine's app list on the PC.",
                                      actionTitle: "Check again")
                }
                message.actionButton.addTarget(self, action: #selector(retryAppList), for: .touchUpInside)
                dynamicStack.addArrangedSubview(message)
            } else {
                // Round-32: failure with a cached list must
                // be visible, not silently stale (see Home).
                if let error = session.appListError(for: host) {
                    let message = GPMessageView()
                    message.configure(
                        title: "Couldn't refresh your games",
                        message: "\(error) Showing the last list GameParks loaded.",
                        actionTitle: "Try again")
                    message.actionButton.addTarget(self, action: #selector(retryAppList), for: .touchUpInside)
                    dynamicStack.addArrangedSubview(message)
                }
                dynamicStack.addArrangedSubview(gpSectionHeader(
                    "Games on this host",
                    subtitle: "Search and filters live in Library"))
                // UI-17: cap rendered rows like Library.
                for app in apps.prefix(visibleGamesLimit) {
                    let row = GPAppRow()
                    row.configure(name: app.gpDisplayName(),
                                  subtitle: GPCatalog.info(for: app).sourceTag,
                                  cover: GPCatalog.coverImage(for: app, host: host))
                    row.accessibilityIdentifier = GPCatalog.appKey(host: host, app: app)
                    row.appKey = GPCatalog.appKey(host: host, app: app)
                    row.addTarget(self, action: #selector(appRowTapped(_:)), for: .touchUpInside)
                    dynamicStack.addArrangedSubview(row)
                }
                if apps.count > visibleGamesLimit {
                    let showAll = gpSecondaryButton(
                        "Show all \(apps.count) games")
                    showAll.addAction(UIAction { [weak self] _ in
                        self?.visibleGamesLimit = Int.max
                        self?.performContentRebuild()
                    }, for: .touchUpInside)
                    dynamicStack.addArrangedSubview(showAll)
                }
            }
        }
    }

    // MARK: - Actions

    @objc private func pairTapped() {
        guard resolveMembership() else { return } // Review-16 M1
        GPSessionController.shared().selectHost(host)
        gpPresentOnce(GPPairingViewController(host: host)) // Review-14 B-F5
    }

    @objc private func wakeTapped() {
        guard resolveMembership() else { return } // Review-16 M1
        // Audit-net V12: waking via an unpaired/unverified
        // record uses an unauthenticated MAC/address.
        if host.pairState != .paired || host.serverCert == nil || host.serverCert!.isEmpty {
            let alert = UIAlertController(
                title: "Wake an unpaired PC?",
                message: "This PC isn't paired, so its wake address came from unverified discovery and could point at a different device. Pair first if you can. Wake anyway?",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Wake anyway", style: .default) { [weak self] _ in
                self?.gpWakeNow()
            })
            gpPresentOnce(alert)
            return
        }
        gpWakeNow()
    }

    private func gpWakeNow() {
        guard resolveMembership() else { return }
        // Review-11 B-L5: success only when a packet was sent.
        if GPSessionController.shared().wakeHost(host) {
            presentAlert(title: "Wake-up sent",
                         message: "A wake-up packet was sent to \(host.gpDisplayName(fallback: "your PC")). Give it a few moments, then this page updates by itself when the PC answers.")
        } else {
            presentAlert(title: "Wake isn't available",
                         message: "This PC never reported a usable MAC address, so a wake-up packet can't be addressed to it.")
        }
    }

    @objc private func reconnectTapped() {
        guard resolveMembership() else { return } // Review-16 M1
        // A-79: visible in-progress feedback until the next
        // stateChanged rebuild clears it.
        reconnectInProgress = true
        requestContentRebuild()
        // Review-4 B-L3: activation abandon exits (coalesced,
        // superseded) post no hosts-changed, which left
        // "Reconnecting…" up forever — clear it on a timeout
        // past the activation wait either way.
        reconnectTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, self.reconnectInProgress else { return }
            self.reconnectInProgress = false
            self.requestContentRebuild()
        }
        reconnectTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: workItem)
        // Review-3 B3: surface errors, but never start an invisible
        // pairing — an unpaired PC gets the Pair button instead.
        GPSessionController.shared().activateHost(host, userInitiated: true, skipFastPath: true, mayPair: false)
    }

    @objc private func diagnosticsTapped() {
        guard resolveMembership() else { return } // Review-16 M1
        gpPushOnce(GPConnectionDiagnosticsViewController(host: host))
    }

    /// v2.60 group C: the Power menu. Wake when offline;
    /// sleep/shutdown/restart only through real Sunshine
    /// power entries on this PC, each behind a confirm
    /// that says the session ends. With no such entries
    /// the menu explains the setup — no fake button.
    @objc private func powerTapped(_ sender: GPRow) {
        guard resolveMembership() else { return } // Review-16 M1
        let session = GPSessionController.shared()
        let sheet = UIAlertController(
            title: "Power — \(host.gpDisplayName(fallback: "your PC"))",
            message: nil, preferredStyle: .actionSheet)
        if host.state == .offline {
            // UI-31: single Wake route — the Wake PC button
            // on this page; the menu just points to it.
            sheet.message = session.canWakeHost(host)
                ? "This PC is offline — use the Wake PC button on this page to wake it."
                : "This PC is offline and hasn't reported a usable MAC address, so it can't be woken from here."
        } else if host.pairState != .paired {
            sheet.message = "Pair with this PC first — power actions run through Sunshine on the PC."
        } else {
            let powerApps = GPPowerApps.powerApps(for: host)
            if powerApps.isEmpty {
                // Apollo server commands need a live stream
                // (control channel), so they live in the
                // stream menu, not here.
                let commands = (host.gpServerCommands ?? [])
                    .filter { !$0.isEmpty }
                // UI-25: long setup text goes to a scrollable,
                // copyable sheet, not an action-sheet message.
                let help = commands.isEmpty
                    ? "Sunshine has no built-in sleep, shutdown or restart button.\n\nTo add one:\n1. Open Sunshine's web UI on the PC.\n2. Add an application named e.g. “Sleep PC” (or “Shutdown PC” / “Restart PC”).\n3. Set it to run detached, with the PC's sleep/shutdown/restart command.\n\nIt then appears here by itself."
                    : "This Apollo PC advertises server commands (\(commands.joined(separator: ", "))) — those run from the Power menu inside a stream.\n\nSleep/shutdown/restart entries can also be added as detached applications in Sunshine's web UI on the PC, named e.g. “Sleep PC”, set to run detached with the PC's sleep/shutdown/restart command."
                sheet.addAction(UIAlertAction(
                    title: "How to set up power entries",
                    style: .default) { [weak self] _ in
                    self?.gpPresentOnce(GPTextSheetViewController(
                        title: "Power setup", body: help, copyText: help))
                })
            } else {
                for (kind, app) in powerApps {
                    sheet.addAction(UIAlertAction(
                        title: "\(kind.rawValue) PC",
                        style: kind == .shutdown ? .destructive : .default) { [weak self] _ in
                        self?.confirmPower(kind: kind, app: app)
                    })
                }
            }
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = sender
        sheet.popoverPresentationController?.sourceRect = sender.bounds
        gpPresentOnce(sheet)
    }

    private var powerLaunchInFlight = false

    private func confirmPower(kind: GPPowerApps.Kind, app: TemporaryApp) {
        guard resolveMembership(), !powerLaunchInFlight else { return }
        let hostName = host.gpDisplayName(fallback: "your PC")
        let running = GPSessionController.shared().runningApp(for: host)
        let runningNote = running != nil && running?.id != app.id
            ? " \(running!.gpDisplayName(fallback: "The running game")) will be quit first."
            : ""
        let alert = UIAlertController(
            title: "\(kind.rawValue) \(hostName)?",
            message: "This runs the “\(app.gpDisplayName())” entry in Sunshine on the PC and ends any stream session.\(runningNote) The PC will \(kind == .sleep ? "sleep" : kind == .shutdown ? "shut down" : "restart") — unsaved work on the PC may be lost.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(
            title: kind.rawValue,
            style: kind == .shutdown ? .destructive : .default) { [weak self] _ in
            guard let self = self, self.resolveMembership(),
                  !self.powerLaunchInFlight else { return }
            // Audit-net P3: re-resolve by identity, not kind
            // alone — the confirmed entry itself (same ID
            // and name) must still be the power entry.
            guard let live = GPPowerApps.powerApps(for: self.host)
                    .first(where: { $0.kind == kind
                        && $0.app.id == app.id
                        && $0.app.name == app.name })?.app else {
                self.presentAlert(title: "Power entry gone",
                                  message: "That power entry is no longer in Sunshine's app list on the PC.")
                return
            }
            self.powerLaunchInFlight = true
            let launch = { [weak self] in
                guard let self = self else { return }
                self.powerLaunchInFlight = false
                guard self.navigationController?.topViewController === self
                else { return }
                self.gpPushOnce(GPConnectingViewController(host: self.host, app: live))
            }
            if let running = GPSessionController.shared().runningApp(for: self.host),
               running.id != live.id {
                GPSessionController.shared().quitApp(running, on: self.host) { [weak self] success in
                    guard let self = self else { return }
                    if success {
                        launch()
                    } else {
                        self.powerLaunchInFlight = false
                        self.presentAlert(
                            title: "Couldn't end the session",
                            message: "The running game couldn't be quit, so the power action wasn't sent. End the stream first, then try again.")
                    }
                }
            } else {
                launch()
            }
        })
        gpPresentOnce(alert)
    }


    @objc private func removeTapped() {
        guard resolveMembership() else { return } // Review-16 M1
        let alert = UIAlertController(title: "Remove this PC?",
                                      message: "\(host.gpDisplayName(fallback: "This PC")) will be forgotten on this phone, including its pairing. GameParks will also try to unpair on the PC; if the PC is off or unreachable, remove this phone in Sunshine's paired devices too. You can add it again any time.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Remove", style: .destructive) { [weak self] _ in
            // Review-16 M1: re-resolve at confirm time too —
            // the host may have left (or been replaced) while
            // the alert was up.
            guard let self = self, self.resolveMembership() else { return }
            // D-20: no pop here — removeHost: posts hosts-changed
            // synchronously, and this page's stateChanged (the
            // A-24 path) already pops a topmost page. A second
            // pop landed one screen too far when this page was
            // pushed over a Game page. If the page is somehow not
            // topmost, stateChanged's B-08/B-09 unavailable state
            // with Back is the fallback.
            GPSessionController.shared().removeHost(self.host)
        })
        gpPresentOnce(alert) // Review-14 B-F5
    }

    @objc private func gamesRowTapped() {
        guard resolveMembership() else { return } // Review-16 M1
        // A-25: show THIS host's games — select it first.
        GPSessionController.shared().selectHost(host)
        // The tab bar is the navigation stack's root, not an
        // ancestor of this pushed screen — reach it through the stack.
        if let tabBar = navigationController?.viewControllers.first as? GPTabBarController {
            // C-20: mirror the Home rails' B-13 pattern — this row
            // counts ALL of the host's games, so select Library's
            // full-list filter (the rails' "all") before switching
            // tabs, instead of landing on a retained
            // Classics/Favourites filter showing a subset or none.
            if let controllers = tabBar.viewControllers, controllers.count > 1,
               let library = controllers[1] as? GPLibraryViewController {
                library.showFilter(named: "all")
            }
            navigationController?.popToRootViewController(animated: false)
            tabBar.selectedIndex = 1
        }
    }

    @objc private func appRowTapped(_ sender: GPAppRow) {
        guard resolveMembership() else { return } // Review-16 M1
        guard let key = sender.appKey,
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return }
        gpPushOnce(GPGameViewController(host: host, app: app)) // Review-13 B-L10
    }

    @objc private func retryAppList() {
        guard resolveMembership() else { return } // Review-16 M1
        GPSessionController.shared().fetchAppList(for: host)
    }
}
