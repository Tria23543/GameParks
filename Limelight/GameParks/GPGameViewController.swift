//
//  GPGameViewController.swift
//  GameParks
//
//  The design's game page: big art, your playtime, one full-width
//  Play button. Play mirrors upstream's app-tap behaviour — if
//  another game is already running on the PC, the choice (resume
//  it, or quit it and start this one) is offered before anything
//  launches, exactly as upstream's app menu does.
//

import UIKit

final class GPGameViewController: GPBaseViewController {
    private var session: GPSessionController { GPSessionController.shared() }

    private let hostUUID: String
    private let appID: String
    /// B-08: not a `let` — a successful id match refreshes the
    /// stored name, so the name fallback below compares against
    /// the game's CURRENT name, not the one it had when this page
    /// was opened.
    private var appName: String
    private let hostName: String
    /// D-17: the secondary identity captured at init, used to
    /// tie-break duplicate-name re-resolution.
    private let hostMAC: String?
    private let hostAddresses: Set<String>
    private var host: TemporaryHost
    private var app: TemporaryApp
    private let dynamicStack = UIStackView()
    /// A-76: header labels, refreshed in rebuildContent.
    private var headerTitleLabel: UILabel?
    private var headerSubtitleLabel: UILabel?
    /// A-24: set once re-resolution has failed.
    private var appUnavailable = false
    /// Review-4 B-M3: a quit-and-start is in flight — Play is
    /// disabled and the completion may only act while this page
    /// is still topmost.
    private var quitInFlight = false
    private var connectingInFlight = false // Review-12 B-M2
    private weak var playButton: UIButton?

    init(host: TemporaryHost, app: TemporaryApp) {
        self.host = host
        self.app = app
        self.hostUUID = host.uuid ?? ""
        self.appID = app.id ?? ""
        self.appName = app.name ?? ""
        self.hostName = (host.name as String?) ?? ""
        self.hostMAC = host.mac
        self.hostAddresses = gpKnownAddresses(of: host)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let info = GPCatalog.info(for: app)
        let header = makeHeader(title: app.gpDisplayName(),
                                subtitle: info.detailLine ?? info.sourceTag,
                                showsBack: true)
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
        rebuildContent()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Review-12 B-M2: back on this page — Play may fire again.
        connectingInFlight = false
        // Round-30: activate on appear (like the Host page) —
        // an unknown-state PC was called "offline" here and
        // nothing ever refreshed it from this page.
        let hosts = GPSessionController.shared().hosts
        if let current = gpResolveHost(in: hosts, uuid: hostUUID, name: hostName,
                                       mac: hostMAC, addresses: hostAddresses, original: host) {
            host = current
            GPSessionController.shared().activateHost(
                current, userInitiated: false, skipFastPath: false, mayPair: false)
        }
        // A-31: appearance goes through the scroll-safe path.
        requestContentRebuild()
    }

    /// A-77: an id match counts only when BOTH ids are non-empty.
    private func idMatches(_ candidate: TemporaryApp) -> Bool {
        guard let candidateID = candidate.id, !candidateID.isEmpty, !appID.isEmpty else { return false }
        return candidateID == appID
    }

    private func isThisApp(_ candidate: TemporaryApp?) -> Bool {
        guard let candidate = candidate else { return false }
        return idMatches(candidate)
    }

    /// B-08: the name fallback compares normalised forms — case-
    /// and diacritic-folded, whitespace-collapsed — so a cosmetic
    /// rename in Sunshine doesn't defeat it the way exact equality
    /// against the originally stored name did.
    private static func normalisedName(_ name: String?) -> String {
        let folded = (name ?? "").folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func nameMatches(_ candidate: TemporaryApp) -> Bool {
        let stored = Self.normalisedName(appName)
        guard !stored.isEmpty else { return false }
        return Self.normalisedName(candidate.name) == stored
    }

    @objc private func stateChanged() {
        let hosts = GPSessionController.shared().hosts
        // A-77: nil/empty UUID falls back to a name match.
        // C-23: the name fallback now engages whenever the UUID
        // match fails, not only when the captured UUID is empty —
        // a server-side UUID rewrite otherwise froze this page on
        // the stale host object. UUID match still comes first.
        // D-17: the shared helper tie-breaks duplicate names by
        // the secondary identity captured at init; an ambiguous
        // result is no substitution, i.e. exactly the no-match
        // path below (the B-09 latch is not cleared for it).
        guard let currentHost = gpResolveHost(in: hosts, uuid: hostUUID, name: hostName,
                                              mac: hostMAC, addresses: hostAddresses, original: host) else {
            markUnavailable()
            return
        }
        host = currentHost
        let apps = currentHost.appList.compactMap { $0 as? TemporaryApp } // Round-30: hidden too
        if apps.isEmpty {
            // The list hasn't loaded for this host yet — absence
            // here is not proof the game is gone.
            requestContentRebuild()
            return
        }
        if let currentApp = apps.first(where: { idMatches($0) }) {
            app = currentApp
            // B-08: keep the stored name current, so the fallback
            // below doesn't decay as the game is renamed over time.
            if let freshName = currentApp.name, !freshName.isEmpty {
                appName = freshName
            }
        } else if !appID.isEmpty {
            // A-77: id matching failed — fall back to the name-based
            // identity the appKey uses (host UUID + name). B-08:
            // the comparison is normalised, not exact.
            if let byName = apps.first(where: { nameMatches($0) }) {
                app = byName
            } else {
                markUnavailable()
                return
            }
        } else if let byName = apps.first(where: { nameMatches($0) }) {
            app = byName
        } else {
            markUnavailable()
            return
        }
        // B-09: a successful re-resolution clears the unavailable
        // latch — the game came back, so the page must not keep
        // showing "no longer available" for the rest of its life.
        appUnavailable = false
        requestContentRebuild()
    }

    /// A-24: the game (or its host) is gone — show the
    /// not-available state. B-08: in ALL cases, topmost included —
    /// the page never pops silently; the message view explains
    /// what happened and carries the Back affordance.
    private func markUnavailable() {
        if appUnavailable { requestContentRebuild(); return }
        appUnavailable = true
        requestContentRebuild()
    }

    // MARK: - Rendering

    override func rebuildContent() {
        dynamicStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let session = GPSessionController.shared()
        let info = GPCatalog.info(for: app)
        let key = GPCatalog.appKey(host: host, app: app)

        // A-76: header follows the freshest app/host objects.
        headerTitleLabel?.text = app.gpDisplayName()
        headerSubtitleLabel?.text = info.detailLine ?? info.sourceTag

        if appUnavailable {
            let message = GPMessageView()
            message.configure(title: "This game is no longer available",
                              message: "It was removed from Sunshine or its PC is no longer known to GameParks.",
                              actionTitle: "Back")
            message.actionButton.addTarget(self, action: #selector(gpGoBack), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
            return
        }

        // Cover banner
        let banner = UIView()
        banner.backgroundColor = GPColor.panelRaised
        banner.layer.cornerRadius = 20
        banner.clipsToBounds = true
        banner.translatesAutoresizingMaskIntoConstraints = false
        // UI-06: aspect-aware height (phone ratio kept,
        // capped) instead of fixed 190pt cropping on iPad.
        // UI-30: the no-cover tile repeats the header title;
        // hide the banner from VoiceOver either way.
        banner.accessibilityElementsHidden = true
        let bannerAspect = banner.heightAnchor.constraint(
            equalTo: banner.widthAnchor, multiplier: 0.54)
        bannerAspect.priority = .defaultHigh
        bannerAspect.isActive = true
        banner.heightAnchor.constraint(
            greaterThanOrEqualToConstant: 150).isActive = true
        banner.heightAnchor.constraint(
            lessThanOrEqualToConstant: 320).isActive = true
        if let cover = GPCatalog.coverImage(for: app, host: host) {
            let imageView = UIImageView(image: cover)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.translatesAutoresizingMaskIntoConstraints = false
            banner.addSubview(imageView)
            NSLayoutConstraint.activate([
                imageView.topAnchor.constraint(equalTo: banner.topAnchor),
                imageView.bottomAnchor.constraint(equalTo: banner.bottomAnchor),
                imageView.leadingAnchor.constraint(equalTo: banner.leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: banner.trailingAnchor),
            ])
        } else {
            let tile = gpLabel(app.gpDisplayName(), font: GPFont.display(24, weight: .extrabold), color: GPColor.textPrimary, lines: 3)
            tile.textAlignment = .center
            tile.translatesAutoresizingMaskIntoConstraints = false
            banner.addSubview(tile)
            NSLayoutConstraint.activate([
                tile.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
                tile.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 20),
                tile.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -20),
            ])
        }
        dynamicStack.addArrangedSubview(banner)

        // State-specific primary area. Round-30: unknown is
        // "checking", not offline and not unpaired.
        if host.state == .unknown {
            let message = GPMessageView()
            message.configure(title: "Checking this PC…",
                              message: "GameParks is checking whether \(host.gpDisplayName(fallback: "your PC")) is online. This page updates by itself.",
                              actionTitle: "Check again")
            message.actionButton.addTarget(self, action: #selector(checkAgainTapped), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
        } else if host.state == .offline {
            let message = GPMessageView()
            message.configure(title: "This PC is offline",
                              message: "Wake it from its page, or check that it's on and Sunshine is running.",
                              actionTitle: "Go to the PC page")
            message.actionButton.addTarget(self, action: #selector(openHostPage), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
        } else if host.pairState != .paired {
            let message = GPMessageView()
            message.configure(title: "Pair with your PC first",
                              message: "This game lives on \(host.gpDisplayName(fallback: "your PC")), and this phone isn't paired with it yet. Pair once — one PIN — and you can play.",
                              actionTitle: "Go to the PC page")
            message.actionButton.addTarget(self, action: #selector(openHostPage), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
        } else {
            let running = session.runningApp(for: host)
            let playButton = gpPrimaryButton(isThisApp(running) ? "Resume on \(host.gpDisplayName(fallback: "your PC"))" : "Play on \(host.gpDisplayName(fallback: "your PC"))")
            playButton.isEnabled = !quitInFlight && !connectingInFlight // Review-4 B-M3, Review-12 B-M2
            playButton.alpha = (quitInFlight || connectingInFlight) ? 0.5 : 1.0
            self.playButton = playButton
            playButton.addTarget(self, action: #selector(playTapped(_:)), for: .touchUpInside)
            dynamicStack.addArrangedSubview(playButton)
            if let running = running, !isThisApp(running) {
                dynamicStack.addArrangedSubview(gpLabel("\(running.gpDisplayName(fallback: "Another game")) is currently running on this PC — you'll get the choice to resume it or switch.",
                                                         font: GPFont.body(12), color: GPColor.textFaint, lines: 0))
            }
        }

        // Stats row. B-41: the height goes through the same label
        // mapping Stream settings uses — 2160 is "4K", not "2160p".
        // v2.60 group C: the tile shows what THIS game will
        // actually stream at (per-game override over global).
        let currentSettings = DataManager().getSettings()
        let perGameOverride = GPPerGameSettings.override(host: host, app: app)
        let settingsHeight = perGameOverride?.height
            ?? currentSettings?.height?.intValue ?? 1080
        let settingsFps = GPSettingsStore.effectiveFps(
            stored: perGameOverride?.fps
                ?? currentSettings?.framerate?.intValue ?? 60) // Round-30: display clamp
        let streamSummary = "\(settingsHeight == 2160 ? "4K" : "\(settingsHeight)p")\(settingsFps)"
        let statsRow = UIStackView(arrangedSubviews: [
            statTile(title: "Played", value: gpFormatPlaytime(GPStats.shared.seconds(forAppKey: key))),
            statTile(title: "Last played", value: gpFormatLastPlayed(GPStats.shared.lastPlayed(forAppKey: key))),
            statTile(title: "Stream", value: streamSummary),
        ])
        // UI-30: tiles stack at accessibility text sizes
        // instead of truncating "Last played".
        if traitCollection.preferredContentSizeCategory.isAccessibilityCategory {
            statsRow.axis = .vertical
            statsRow.distribution = .fill
        } else {
            statsRow.axis = .horizontal
            statsRow.distribution = .fillEqually
        }
        statsRow.spacing = 10
        dynamicStack.addArrangedSubview(statsRow)

        // This game
        dynamicStack.addArrangedSubview(gpSectionHeader("This game"))
        let favouriteRow = GPSwitchRow()
        favouriteRow.titleLabel.text = "Favourite"
        favouriteRow.subtitle = "Pin it on Home and under the Favourites filter in Library"
        favouriteRow.isOn = GPCatalog.isFavourite(host: host, app: app)
        favouriteRow.onToggle = { [weak self] isOn in
            guard let self = self else { return }
            GPCatalog.setFavourite(isOn, host: self.host, app: self.app)
        }
        dynamicStack.addArrangedSubview(favouriteRow)

        // Round-30: per-game classic shelf override — the
        // catalog's hard-coded list misses some own installs.
        if !GPCatalog.isDesktop(app) {
            let classicRow = GPSwitchRow()
            classicRow.titleLabel.text = "Your classics"
            classicRow.subtitle = "Show this game on the classics shelf"
            classicRow.isOn = GPAppPrefs.isClassic(host: host, app: app)
            classicRow.onToggle = { [weak self] isOn in
                guard let self = self else { return }
                GPAppPrefs.setClassicOverride(isOn, host: self.host, app: self.app)
            }
            dynamicStack.addArrangedSubview(classicRow)
        }

        // Round-30: unhide route for Sunshine-hidden apps.
        if app.hidden {
            let showRow = GPSwitchRow()
            showRow.titleLabel.text = "Show in GameParks"
            showRow.subtitle = "Sunshine hides this app; show it here anyway"
            showRow.isOn = GPAppPrefs.isShownDespiteHidden(host: host, app: app)
            showRow.onToggle = { [weak self] isOn in
                guard let self = self else { return }
                GPAppPrefs.setShownDespiteHidden(isOn, host: self.host, app: self.app)
            }
            dynamicStack.addArrangedSubview(showRow)
        }

        // v2.60 group C: real per-game settings, with the
        // active badge in the row itself.
        let perGameRow = GPRow()
        perGameRow.titleLabel.text = "Per-game settings"
        if let perGameOverride = perGameOverride {
            perGameRow.subtitle = "Active for this game · \(perGameOverride.summary)"
            perGameRow.valueLabel.text = "On"
            perGameRow.valueLabel.textColor = GPColor.accent
        } else {
            perGameRow.subtitle = "Bitrate, resolution, frame rate, layout and touch controls for this game only"
            perGameRow.valueLabel.text = "Off"
        }
        perGameRow.addTarget(self, action: #selector(perGameSettingsTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(perGameRow)

        let categoryRow = GPRow()
        let gameCategories = GPGameCategories.categories(host: host, app: app)
        categoryRow.titleLabel.text = "Categories"
        categoryRow.subtitle = gameCategories.isEmpty
            ? "Put this game in your own Library categories"
            : gameCategories.joined(separator: ", ")
        categoryRow.valueLabel.text = gameCategories.isEmpty ? "None" : "\(gameCategories.count)"
        categoryRow.addTarget(self, action: #selector(categoriesTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(categoryRow)

        let launchRow = GPRow() // UI-21: tappable rows carry a chevron
        launchRow.titleLabel.text = "Launch options"
        launchRow.subtitle = "Games start from Sunshine as-is"
        launchRow.valueLabel.text = "Info"
        launchRow.addTarget(self, action: #selector(launchOptionsTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(launchRow)

        _ = info
    }

    private func statTile(title: String, value: String) -> UIView {
        let tile = UIView()
        tile.backgroundColor = GPColor.panel
        tile.layer.cornerRadius = 16
        let valueLabel = gpLabel(value, font: GPFont.display(16, weight: .bold), color: GPColor.textPrimary, lines: 2)
        valueLabel.adjustsFontSizeToFitWidth = true
        valueLabel.minimumScaleFactor = 0.7
        valueLabel.textAlignment = .center
        let titleLabel = gpLabel(title, font: GPFont.body(11), color: GPColor.textSecondary, lines: 2)
        titleLabel.textAlignment = .center
        let stack = UIStackView(arrangedSubviews: [valueLabel, titleLabel])
        stack.axis = .vertical
        stack.spacing = 2
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: tile.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -6),
        ])
        return tile
    }

    // MARK: - Actions

    // Review-13 B-L11: this page's host/app must still be in
    // the session's list / the host's app list at action time.
    private func membershipIsCurrent() -> Bool {
        let hosts = GPSessionController.shared().hosts
        guard let current = hosts.first(where: { $0 === host
            || (!(host.uuid?.isEmpty ?? true) && $0.uuid == host.uuid) }) else {
            return false
        }
        host = current
        return !(app.id?.isEmpty ?? true)
            && current.appList.compactMap { $0 as? TemporaryApp }
                .contains(where: { $0.id == app.id })
    }

    @objc private func categoriesTapped() {
        guard membershipIsCurrent() else { markUnavailable(); return }
        let sheet = UIAlertController(
            title: "Categories",
            message: "Tap a category to add or remove this game.",
            preferredStyle: .actionSheet)
        for name in GPGameCategories.names() {
            let included = GPGameCategories.isIn(name, host: host, app: app)
            sheet.addAction(UIAlertAction(
                title: (included ? "✓ " : "") + name, style: .default) { [weak self] _ in
                guard let self = self else { return }
                GPGameCategories.set(name, included: !included,
                                     host: self.host, app: self.app)
                self.requestContentRebuild()
            })
        }
        sheet.addAction(UIAlertAction(title: "New category…", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let alert = UIAlertController(title: "New category", message: nil,
                                          preferredStyle: .alert)
            alert.addTextField { $0.placeholder = "Category name" }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Save", style: .default) { _ in
                if let created = GPGameCategories.create(
                    alert.textFields?.first?.text ?? "") {
                    GPGameCategories.set(created, included: true,
                                         host: self.host, app: self.app)
                }
                self.requestContentRebuild()
            })
            self.gpPresentOnce(alert)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY,
                                        width: 1, height: 1)
        }
        gpPresentOnce(sheet)
    }

    @objc private func playTapped(_ sender: UIButton) {
        guard !quitInFlight else { return } // Review-4 B-M3
        guard membershipIsCurrent() else { markUnavailable(); return }
        let session = GPSessionController.shared()
        guard let running = session.runningApp(for: host) else {
            pushConnecting(app: app)
            return
        }
        if isThisApp(running) {
            pushConnecting(app: app)
            return
        }
        // Another game is running — upstream's menu, as a sheet.
        let sheet = UIAlertController(title: running.gpDisplayName(),
                                      message: "\(running.gpDisplayName(fallback: "Another game")) is currently running",
                                      preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Resume \(running.gpDisplayName(fallback: "running game"))", style: .default) { [weak self] _ in
            self?.pushConnecting(app: running)
        })
        sheet.addAction(UIAlertAction(title: "Quit and start \(app.gpDisplayName(fallback: "this game"))", style: .destructive) { [weak self] _ in
            guard let self = self, !self.quitInFlight else { return }
            // Review-4 B-M3: one quit at a time, Play disabled
            // while it runs, and the completion acts only if
            // this page is still topmost (the user may have
            // navigated away during the quit).
            self.quitInFlight = true
            self.playButton?.isEnabled = false
            self.playButton?.alpha = 0.5
            GPSessionController.shared().quitApp(running, on: self.host) { [weak self] success in
                guard let self = self else { return }
                self.quitInFlight = false
                guard self.navigationController?.topViewController === self else {
                    self.requestContentRebuild()
                    return
                }
                if success {
                    self.pushConnecting(app: self.app)
                } else {
                    self.requestContentRebuild()
                    self.presentAlert(title: "Quitting failed",
                                      message: "Failed to quit the running game. If it was started by another device, you'll need to quit it from that device.")
                }
            }
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        // B-04: on iPad an action sheet MUST have a popover anchor
        // — presenting one without it raises and terminates the
        // app. Anchor it to the Play button that summoned it.
        sheet.popoverPresentationController?.sourceView = sender
        sheet.popoverPresentationController?.sourceRect = sender.bounds
        gpPresentOnce(sheet) // Review-14 B-F5
    }

    private func pushConnecting(app target: TemporaryApp) {
        // Review-12 B-M2: one Connecting screen per Play, Play
        // disabled while it is being pushed.
        guard !connectingInFlight else { return }
        connectingInFlight = true
        playButton?.isEnabled = false
        playButton?.alpha = 0.5
        attemptPushConnecting(app: target, remainingAttempts: 12)
    }

    /// Round-30: Resume/Quit-and-start are tapped inside the
    /// running-game sheet — the push must wait for that sheet
    /// to finish dismissing instead of landing under it (or
    /// being refused and losing the tap). Bounded retry.
    private func attemptPushConnecting(app target: TemporaryApp, remainingAttempts: Int) {
        if gpPushOnce(GPConnectingViewController(host: host, app: target), feedback: false) { // UI-16: retry loop, no buzz
            return
        }
        let blockedByModal = presentedViewController != nil || isBeingDismissed
            || navigationController?.transitionCoordinator != nil
        if blockedByModal, remainingAttempts > 0,
           navigationController?.topViewController === self {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.attemptPushConnecting(app: target,
                                            remainingAttempts: remainingAttempts - 1)
            }
            return
        }
        connectingInFlight = false
        playButton?.isEnabled = !quitInFlight
        playButton?.alpha = quitInFlight ? 0.5 : 1.0
    }

    @objc private func checkAgainTapped() {
        let hosts = GPSessionController.shared().hosts
        guard let current = gpResolveHost(in: hosts, uuid: hostUUID, name: hostName,
                                          mac: hostMAC, addresses: hostAddresses, original: host) else {
            markUnavailable()
            return
        }
        host = current
        GPSessionController.shared().activateHost(
            current, userInitiated: true, skipFastPath: true, mayPair: false)
        requestContentRebuild()
    }

    @objc private func openHostPage() {
        // Review-13 B-L11: a removed host's page must not open.
        let hosts = GPSessionController.shared().hosts
        guard let current = hosts.first(where: { $0 === host
            || (!(host.uuid?.isEmpty ?? true) && $0.uuid == host.uuid) }) else {
            markUnavailable()
            return
        }
        host = current
        // A-25: the PC page (and any Library route from it) must be
        // about THIS host.
        GPSessionController.shared().selectHost(host)
        gpPushOnce(GPHostViewController(host: host)) // Review-13 B-L10
    }

    @objc private func perGameSettingsTapped() {
        let sheet = GPPerGameSettingsViewController(host: host, app: app)
        sheet.onChange = { [weak self] in
            self?.requestContentRebuild()
        }
        // UI-14: discoverable sheet — grabber + detents.
        sheet.modalPresentationStyle = .pageSheet
        if let sheetController = sheet.sheetPresentationController {
            sheetController.detents = [.medium(), .large()]
            sheetController.prefersGrabberVisible = true
        }
        gpPresentOnce(sheet)
    }

    @objc private func launchOptionsTapped() {
        presentAlert(title: "Launch options",
                     message: "\(app.gpDisplayName(fallback: "This game")) starts exactly the way Sunshine launches it on the PC. Launch options live in Sunshine's app settings on the PC itself.")
    }
}
