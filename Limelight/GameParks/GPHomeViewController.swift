//
//  GPHomeViewController.swift
//  GameParks
//
//  The design's Home: greeting, the live PC card, Continue Playing,
//  "Jump back in" and "Your classics". Everything renders from
//  GPSessionController's state; every tap navigates first and lets
//  the destination screen load — nothing network-shaped ever sits
//  in front of a push.
//

import UIKit

final class GPHomeViewController: GPBaseViewController {
    private var session: GPSessionController { GPSessionController.shared() }

    private let dynamicStack = UIStackView()
    private let refreshControl = UIRefreshControl()
    /// A-74: the host the visible rows were rendered for; tap
    /// handlers resolve against it, not the session's (possibly
    /// since-changed) selection.
    private var renderingHost: TemporaryHost?
    /// A-20: the app key the hero card displays; resolved at tap
    /// time, never recomputed.
    private var heroAppKey: String?
    /// Round-32: generation of the current pull-to-refresh;
    /// the spinner ends only when THAT refresh's chain
    /// (scan + probe + app-list fetch) completes.
    private var refreshGeneration = 0
    private var railScrollViews: [UIScrollView] = []
    /// Round-30: hosts shown in the switcher, by chip tag.
    private var switcherHosts: [TemporaryHost] = []
    /// Review-6: the greeting label, refreshed on every rebuild —
    /// this tab root lives for the whole process, so a greeting
    /// computed once in viewDidLoad went stale across the day.
    private var greetingLabel: UILabel?

    /// The horizontal game rails scroll independently of the page;
    /// a rebuild must also wait for them (see GPBaseViewController).
    override var supplementaryScrollBusy: Bool {
        return railScrollViews.contains { $0.isDragging || $0.isDecelerating || $0.isTracking }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let header = makeHeader(title: Self.greeting(), subtitle: "Ready to play, Glenda?")
        greetingLabel = (header as? UIStackView)?.arrangedSubviews.compactMap { $0 as? UILabel }.first
        contentStack.addArrangedSubview(header)

        dynamicStack.axis = .vertical
        dynamicStack.spacing = 16
        contentStack.addArrangedSubview(dynamicStack)

        refreshControl.tintColor = GPColor.accent
        refreshControl.addTarget(self, action: #selector(pulledToRefresh), for: .valueChanged)
        scrollView.refreshControl = refreshControl

        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .GPHostsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .GPAppListChanged, object: nil)
        rebuildContent()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // A-31: appearance goes through the scroll-safe path.
        requestContentRebuild()
    }

    @objc private func stateChanged() {
        requestContentRebuild()
    }

    @objc private func pulledToRefresh() {
        // Round-32: the spinner is tied to this refresh —
        // it used to end on the first unrelated hosts/app-
        // list notification (a discovery poll, box art
        // landing) or a 2 s timer, while the forced probe/
        // fetch it started was still running. The session
        // now completes exactly once when the refresh chain
        // finishes; a newer pull supersedes this one.
        refreshGeneration += 1
        let generation = refreshGeneration
        GPSessionController.shared().rescanLocalNetwork(withCompletion: { [weak self] in
            guard let self = self,
                  self.refreshGeneration == generation else { return }
            self.refreshControl.endRefreshing()
            self.requestContentRebuild()
        })
    }

    // MARK: - Rendering

    private static func greeting() -> String {
        // Review-12 B-L16: midnight-5am is not "morning".
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<12: return "Good morning"
        case 12..<17: return "Good afternoon"
        case 17..<22: return "Good evening"
        default: return "Good night"
        }
    }

    override func rebuildContent() {
        greetingLabel?.text = Self.greeting()
        dynamicStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let session = GPSessionController.shared()

        // Review-13 B-L11: the selection must still be a known
        // host — a removed PC kept rendering (and opening) here.
        let selected = session.selectedHost.flatMap { sel in
            session.hosts.first(where: { $0 === sel || (!(sel.uuid?.isEmpty ?? true) && $0.uuid == sel.uuid) })
        }
        guard let host = selected ?? session.hosts.first else {
            renderingHost = nil
            dynamicStack.addArrangedSubview(searchingView())
            return
        }
        renderingHost = host

        dynamicStack.addArrangedSubview(hostCard(for: host))

        // Round-30: multi-host switcher — selection used to be
        // changeable only via Settings/Host pages and was
        // forgotten on relaunch (now persisted in the session).
        if session.hosts.count > 1 {
            dynamicStack.addArrangedSubview(hostSwitcher(current: host))
        }

        switch host.pairState {
        case .paired:
            rebuildPairedContent(for: host)
        default:
            if host.state == .offline {
                let message = GPMessageView()
                message.configure(
                    title: "Your PC looks offline",
                    message: "If it's asleep, open its page and tap Wake PC. If it's on, check Sunshine is running.",
                    actionTitle: "Open PC page")
                message.actionButton.addTarget(self, action: #selector(openSelectedHostPage), for: .touchUpInside)
                dynamicStack.addArrangedSubview(message)
            } else {
                let message = GPMessageView()
                message.configure(
                    title: "Not paired yet",
                    message: "This PC is not paired yet. Tap the card above to pair — one PIN, entered once — and your games will appear here.",
                    actionTitle: nil)
                dynamicStack.addArrangedSubview(message)
            }
        }
    }

    private func rebuildPairedContent(for host: TemporaryHost) {
        let session = GPSessionController.shared()
        let apps = GPAppPrefs.visibleApps(for: host) // Round-30: shown-hidden included

        // A-21: a paired PC that is offline says so up front, with
        // the same Wake route the unpaired branch offers.
        if host.state == .offline {
            let offlineMessage = GPMessageView()
            offlineMessage.configure(
                title: "Your PC looks offline",
                message: "If it's asleep, open its page and tap Wake PC. If it's on, check Sunshine is running.",
                actionTitle: "Open PC page")
            offlineMessage.actionButton.addTarget(self, action: #selector(openSelectedHostPage), for: .touchUpInside)
            dynamicStack.addArrangedSubview(offlineMessage)
        }

        if apps.isEmpty {
            let message = GPMessageView()
            if let error = session.appListError(for: host) {
                message.configure(
                    title: "Couldn't load your games",
                    message: error,
                    actionTitle: "Try again")
            } else {
                message.configure(
                    title: "No games found on this PC yet",
                    message: "Games appear here once they're in Sunshine's app list on the PC. Desktop and Steam games are added by Sunshine itself; your own installs can be added there too.",
                    actionTitle: "Check again")
            }
            message.actionButton.addTarget(self, action: #selector(retryAppList), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
            return
        }

        // Round-32: an app-list failure with a cached list
        // showed no error at all — the stale list rendered
        // as if fresh. Say so above it, with a retry.
        if let error = session.appListError(for: host) {
            let message = GPMessageView()
            message.configure(
                title: "Couldn't refresh your games",
                message: "\(error) Showing the last list GameParks loaded.",
                actionTitle: "Try again")
            message.actionButton.addTarget(self, action: #selector(retryAppList), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
        }

        // Continue playing: the most recently played game that's
        // still in the list.
        // Round-30: Desktop is not a game — it never belongs
        // in Continue Playing.
        let lastPlayed = apps
            .filter { !GPCatalog.isDesktop($0) }
            .map { (app: $0, date: GPStats.shared.lastPlayed(forAppKey: GPCatalog.appKey(host: host, app: $0))) }
            .filter { $0.date != nil }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            .first
        if let hero = lastPlayed {
            dynamicStack.addArrangedSubview(gpSectionHeader("Continue playing"))
            dynamicStack.addArrangedSubview(heroCard(host: host, app: hero.app))
        }

        let bigGames = apps.filter { !GPAppPrefs.isClassic(host: host, app: $0) && !GPCatalog.isDesktop($0) }
        if !bigGames.isEmpty {
            dynamicStack.addArrangedSubview(gpSectionHeader("Jump back in", subtitle: "Your big games"))
            dynamicStack.addArrangedSubview(rail(for: host, apps: bigGames, seeAllFilter: "big"))
        }

        let classics = apps.filter { GPAppPrefs.isClassic(host: host, app: $0) }
        if !classics.isEmpty {
            dynamicStack.addArrangedSubview(gpSectionHeader("Your classics", subtitle: "Your own copies"))
            dynamicStack.addArrangedSubview(rail(for: host, apps: classics, seeAllFilter: "classics"))
        }

        if let desktop = apps.first(where: { GPCatalog.isDesktop($0) }) {
            let card = GPCardButton()
            card.stack.addArrangedSubview(gpLabel("Stream Desktop", font: GPFont.display(17, weight: .bold), color: GPColor.textPrimary, lines: 1))
            card.stack.addArrangedSubview(gpLabel("Your PC's desktop, on this phone", font: GPFont.body(13), color: GPColor.textSecondary, lines: 1))
            card.addTarget(self, action: #selector(desktopCardTapped), for: .touchUpInside)
            dynamicStack.addArrangedSubview(card)
            _ = desktop
        }
    }

    private func hostSwitcher(current: TemporaryHost) -> UIView {
        switcherHosts = GPSessionController.shared().hosts
        let scroll = GPScrollView()
        scroll.showsHorizontalScrollIndicator = false
        railScrollViews.removeAll { $0.superview == nil }
        railScrollViews.append(scroll) // rebuild waits for it too
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)
        for (index, candidate) in switcherHosts.enumerated() {
            let chip = GPChipButton(title: candidate.gpDisplayName())
            chip.tag = index
            chip.chipSelected = candidate === current
                || (!(candidate.uuid?.isEmpty ?? true) && candidate.uuid == current.uuid)
            chip.addTarget(self, action: #selector(hostChipTapped(_:)), for: .touchUpInside)
            row.addArrangedSubview(chip)
        }
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            row.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 52).isActive = true
        return scroll
    }

    private func searchingView() -> UIView {
        let container = UIStackView()
        container.axis = .vertical
        container.spacing = 16

        let message = GPMessageView()
        message.configure(
            title: "No PC found yet",
            message: "GameParks searches your home network by itself. Make sure your PC is on, Sunshine is running, and this phone is on the same Wi-Fi as the PC.",
            actionTitle: "Search again")
        message.actionButton.addTarget(self, action: #selector(searchAgainTapped), for: .touchUpInside)
        container.addArrangedSubview(message)

        let addButton = gpSecondaryButton("Add your PC by address")
        addButton.addTarget(self, action: #selector(addByAddressTapped), for: .touchUpInside)
        container.addArrangedSubview(addButton)
        return container
    }

    private func hostCard(for host: TemporaryHost) -> UIView {
        let card = GPCardButton()

        let dot = UIView()
        dot.backgroundColor = host.state == .online ? GPColor.success
            : (host.state == .offline ? GPColor.danger : GPColor.warning)
        dot.layer.cornerRadius = 5
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
        ])

        let nameLabel = gpLabel(host.gpDisplayName(), font: GPFont.display(18, weight: .bold), color: GPColor.textPrimary, lines: 2)
        let titleRow = UIStackView(arrangedSubviews: [dot, nameLabel])
        titleRow.axis = .horizontal
        titleRow.alignment = .center
        titleRow.spacing = 10
        card.stack.addArrangedSubview(titleRow)

        let statusText: String
        switch (host.state, host.pairState) {
        case (.online, .paired):
            // A-48: claim "Home Wi-Fi" only when the address actually
            // in use is the host's local address; otherwise stay neutral.
            if let active = host.activeAddress, let local = host.localAddress, active == local {
                statusText = "Online · Home Wi-Fi · Sunshine ready"
            } else {
                statusText = "Online · Sunshine ready"
            }
        case (.online, _):
            statusText = "Online · Not paired — tap to pair"
        case (.offline, _):
            statusText = "Offline"
        default:
            statusText = "Connecting…"
        }
        card.stack.addArrangedSubview(gpLabel(statusText, font: GPFont.body(13), color: GPColor.textSecondary, lines: 2))

        let session = GPSessionController.shared()
        // Round-31: lastPingMs is age-gated in the session;
        // label it Home only for a local connection.
        if host.state == .online, session.lastPingMs(for: host) >= 0 {
            let pingLabel = host.gpIsLocalConnection ? "Home ping" : "Ping"
            card.stack.addArrangedSubview(gpLabel("\(pingLabel) \(session.lastPingMs(for: host)) ms", font: GPFont.body(12, weight: .semibold), color: GPColor.accent, lines: 1))
        }

        card.addTarget(self, action: #selector(hostCardTapped), for: .touchUpInside)
        return card
    }

    private func heroCard(host: TemporaryHost, app: TemporaryApp) -> UIView {
        let card = GPCardButton()
        let key = GPCatalog.appKey(host: host, app: app)
        // A-20: bind the displayed app's key to the card itself.
        card.appKey = key
        card.accessibilityIdentifier = key
        heroAppKey = key
        let nameLabel = gpLabel(app.gpDisplayName(), font: GPFont.display(20, weight: .extrabold), color: GPColor.textPrimary, lines: 2)
        let played = GPStats.shared.seconds(forAppKey: key)
        // B-39: lowercase only the relative forms ("today",
        // "yesterday", "2 days ago"); the absolute "12 Nov 2026"
        // form keeps its capitalised month.
        let lastPlayedRaw = gpFormatLastPlayed(GPStats.shared.lastPlayed(forAppKey: key))
        let lastPlayedDisplay = (lastPlayedRaw == "Today" || lastPlayedRaw == "Yesterday"
                                 || lastPlayedRaw.hasSuffix("days ago"))
            ? lastPlayedRaw.lowercased() : lastPlayedRaw
        let subtitle = played > 0
            ? "\(gpFormatPlaytime(played)) played · Last played \(lastPlayedDisplay)"
            : "Last played \(lastPlayedDisplay)"
        let subtitleLabel = gpLabel(subtitle, font: GPFont.body(13), color: GPColor.textSecondary, lines: 2)

        // v2.15: the pill is a real capsule button — fixed 34pt
        // height, fully rounded ends, honest padding — instead of a
        // label hugging its own text.
        // Round-30: the Play pill is a real button that
        // launches; tapping the rest of the card still opens
        // the game page. (It was a label — Play only opened
        // the page, a second tap from playing.)
        let playPill = GPGuardedButton(type: .system)
        playPill.setTitle("    ▶  Play    ", for: .normal)
        playPill.setTitleColor(GPColor.onAccent, for: .normal)
        playPill.titleLabel?.font = GPFont.display(14, weight: .bold)
        playPill.backgroundColor = GPColor.accent
        playPill.layer.cornerRadius = 17
        playPill.clipsToBounds = true
        playPill.heightAnchor.constraint(equalToConstant: 34).isActive = true
        playPill.addTarget(self, action: #selector(heroPlayTapped), for: .touchUpInside)
        // Round-31: the card is a single VoiceOver element,
        // which hid the Play pill entirely — its title was
        // folded into the card label ("…, Play") while
        // double-tap opened the game page. Play is now a
        // proper custom action on the card (the pill title
        // no longer pollutes the label — GPComponents), and
        // the hint says where it lives.
        playPill.isAccessibilityElement = false
        card.accessibilityCustomActions = [
            UIAccessibilityCustomAction(
                name: "Play \(app.gpDisplayName())",
                target: self,
                selector: #selector(heroPlayAccessibilityAction)),
        ]
        card.accessibilityHint = "Double tap to open the game page. Play is available in the actions rotor."
        card.stack.isUserInteractionEnabled = true
        let pillRow = UIStackView(arrangedSubviews: [playPill, UIView()])
        pillRow.axis = .horizontal
        // v2.14: the pill keeps its natural height even if the row
        // is ever given more height than the pill needs — centred,
        // never stretched into a slab.
        pillRow.alignment = .center

        // v2.13: with cover art, the hero gains the same cover the
        // rail posters show (GPCatalog.coverImage — same cache, same
        // fetch behaviour), as a plain poster at the card's leading
        // edge; the name/subtitle/Play stack moves beside it,
        // unchanged. Without art the card is built exactly as
        // before — no empty slot, no gap, no placeholder.
        if let cover = GPCatalog.coverImage(for: app, host: host) {
            let poster = UIImageView(image: cover)
            poster.contentMode = .scaleAspectFill
            poster.clipsToBounds = true
            poster.layer.cornerRadius = 14
            poster.isUserInteractionEnabled = false

            let textStack = UIStackView(arrangedSubviews: [nameLabel, subtitleLabel, pillRow])
            textStack.axis = .vertical
            textStack.spacing = 6

            let row = UIStackView(arrangedSubviews: [poster, textStack])
            row.axis = .horizontal
            row.spacing = 12
            // v2.15 (Design A, picked by Glenda from the mock): the
            // text block keeps its natural height and sits centred
            // against the poster — no slack anywhere in the card
            // for the pill to float in.
            row.alignment = .center
            card.stack.addArrangedSubview(row)

            NSLayoutConstraint.activate([
                // v2.15: the poster has one fixed size — 104pt
                // wide at GPPosterView's art proportion (height =
                // width x 1.42). It no longer negotiates the
                // card's height with the text block at all; that
                // negotiation caused the v2.13 slab and the
                // v2.14 float.
                poster.widthAnchor.constraint(equalToConstant: 104),
                poster.heightAnchor.constraint(equalTo: poster.widthAnchor, multiplier: 1.42),
            ])
        } else {
            card.stack.addArrangedSubview(nameLabel)
            card.stack.addArrangedSubview(subtitleLabel)
            card.stack.addArrangedSubview(pillRow)
        }

        card.addTarget(self, action: #selector(heroCardTapped(_:)), for: .touchUpInside)
        return card
    }

    private func rail(for host: TemporaryHost, apps: [TemporaryApp], seeAllFilter: String) -> UIView {
        let scroll = GPScrollView()
        scroll.showsHorizontalScrollIndicator = false
        // Same delivery policy as the page scaffold: a gesture
        // that becomes a scroll is never delivered to a poster,
        // or is cancelled inside it. See GPScrollView.
        scroll.delaysContentTouches = true
        scroll.delegate = self
        railScrollViews.removeAll { $0.superview == nil }
        railScrollViews.append(scroll)
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)

        for app in apps.prefix(10) {
            let key = GPCatalog.appKey(host: host, app: app)
            let played = GPStats.shared.seconds(forAppKey: key)
            let info = GPCatalog.info(for: app)
            let poster = GPPosterView()
            poster.configure(name: app.gpDisplayName(),
                             subtitle: played > 0 ? "\(gpFormatPlaytime(played)) played" : info.sourceTag,
                             cover: GPCatalog.coverImage(for: app, host: host))
            poster.translatesAutoresizingMaskIntoConstraints = false
            poster.widthAnchor.constraint(equalToConstant: 118).isActive = true
            poster.addTarget(self, action: #selector(posterTapped(_:)), for: .touchUpInside)
            poster.accessibilityIdentifier = key
            poster.appKey = key
            row.addArrangedSubview(poster)
        }

        // A-81: a rail holds 10; anything beyond gets a route out.
        // B-13: the poster carries its rail's filter name in its
        // appKey slot (it is not an app; the handler reads only this),
        // so "See all" opens Library on this rail's games.
        if apps.count > 10 {
            let seeAll = GPPosterView()
            seeAll.configure(name: "See all", subtitle: "In Library", cover: nil)
            seeAll.translatesAutoresizingMaskIntoConstraints = false
            seeAll.widthAnchor.constraint(equalToConstant: 118).isActive = true
            seeAll.appKey = seeAllFilter
            seeAll.addTarget(self, action: #selector(seeAllTapped(_:)), for: .touchUpInside)
            row.addArrangedSubview(seeAll)
        }

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            row.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 218).isActive = true
        return scroll
    }

    // MARK: - Actions — navigation is always the first thing

    @objc private func hostCardTapped() {
        // B-16: open the host the card displays (the rendering
        // host, A-74), not whatever is selected at tap time.
        // Review-13 B-L11: …provided it is still a known host.
        guard let host = currentHost() else { return }
        GPSessionController.shared().selectHost(host)
        gpPushOnce(GPHostViewController(host: host)) // Review-13 B-L10
    }

    @objc private func openSelectedHostPage() {
        hostCardTapped()
    }

    @objc private func heroCardTapped(_ sender: GPCardButton) {
        // A-20: resolve the key stored on the card; if it no longer
        // resolves, do nothing — never recompute most-recent here.
        guard let host = currentHost(),
              let key = sender.appKey ?? heroAppKey,
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return }
        gpPushOnce(GPGameViewController(host: host, app: app)) // Review-13 B-L10
    }

    @objc private func hostChipTapped(_ sender: GPChipButton) {
        guard switcherHosts.indices.contains(sender.tag) else { return }
        let candidate = switcherHosts[sender.tag]
        // Resolve against live membership before selecting.
        let hosts = GPSessionController.shared().hosts
        guard let host = hosts.first(where: { $0 === candidate
            || (!(candidate.uuid?.isEmpty ?? true) && $0.uuid == candidate.uuid) })
        else { requestContentRebuild(); return }
        GPSessionController.shared().selectHost(host)
        GPSessionController.shared().activateHost(host, userInitiated: false,
                                                  skipFastPath: false, mayPair: false)
        performContentRebuild()
    }

    /// Round-30: Play launches. If a different game is
    /// running, the game page owns the resume/quit choice,
    /// so Play opens it instead of silently switching.
    @objc private func heroPlayTapped() {
        _ = heroPlay()
    }

    /// Round-31: the hero card's VoiceOver Play action.
    @objc private func heroPlayAccessibilityAction() -> Bool {
        return heroPlay()
    }

    @discardableResult
    private func heroPlay() -> Bool {
        guard let host = currentHost(), let key = heroAppKey,
              let app = GPAppPrefs.visibleApps(for: host).first(where: {
                  GPCatalog.appKey(host: host, app: $0) == key })
        else { return false }
        let running = GPSessionController.shared().runningApp(for: host)
        let runningID = running?.id ?? ""
        let appID = app.id ?? ""
        if running == nil || (!runningID.isEmpty && runningID == appID) {
            return gpPushOnce(GPConnectingViewController(host: host, app: app))
        } else {
            return gpPushOnce(GPGameViewController(host: host, app: app))
        }
    }

    @objc private func desktopCardTapped() {
        guard let host = currentHost(),
              let desktop = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.isDesktop($0) }) else { return }
        // "Stream Desktop" streams; the resume/quit choice
        // for another running game still goes via its page.
        let running = GPSessionController.shared().runningApp(for: host)
        if running == nil || GPCatalog.isDesktop(running!) {
            gpPushOnce(GPConnectingViewController(host: host, app: desktop))
        } else {
            gpPushOnce(GPGameViewController(host: host, app: desktop))
        }
    }

    @objc private func posterTapped(_ sender: GPPosterView) {
        guard let host = currentHost(), let key = sender.appKey,
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return }
        gpPushOnce(GPGameViewController(host: host, app: app)) // Review-13 B-L10
    }

    @objc private func seeAllTapped(_ sender: GPPosterView) {
        // B-13: select the tapped rail's filter in Library first,
        // then switch tabs — Library no longer opens on whatever
        // filter was last selected there.
        if let controllers = tabBarController?.viewControllers, controllers.count > 1,
           let library = controllers[1] as? GPLibraryViewController {
            library.showFilter(named: sender.appKey ?? "all")
        }
        tabBarController?.selectedIndex = 1
    }

    @objc private func retryAppList() {
        guard let host = currentHost() else { return }
        GPSessionController.shared().fetchAppList(for: host)
    }

    @objc private func searchAgainTapped() {
        GPSessionController.shared().rescanLocalNetwork()
    }

    @objc private func addByAddressTapped() {
        presentAddByAddress()
    }

    // MARK: - Helpers

    private func currentHost() -> TemporaryHost? {
        // A-74: resolve taps against the rendering host.
        // Review-13 B-L11: re-resolve against the live list —
        // a host removed since rendering must not open, play
        // or fetch; the session's instance wins on a UUID match.
        let hosts = GPSessionController.shared().hosts
        if let renderingHost = renderingHost {
            return hosts.first(where: { $0 === renderingHost
                || (!(renderingHost.uuid?.isEmpty ?? true) && $0.uuid == renderingHost.uuid) })
        }
        let selected = GPSessionController.shared().selectedHost
        return hosts.first(where: { $0 === selected
            || (!((selected?.uuid)?.isEmpty ?? true) && $0.uuid == selected?.uuid) })
            ?? hosts.first
    }
}
