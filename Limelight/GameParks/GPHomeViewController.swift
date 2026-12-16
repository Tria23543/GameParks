//
//  GPHomeViewController.swift
//  GameParks
//
//  The design's Home (v2.60): greeting, a small current-computer
//  chip (tap = host switcher sheet), pinned favourite games and
//  Continue Playing — no machine cards or full shelves here;
//  those live in Library and Settings. Everything renders from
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

        let header = makeHeader(title: Self.greeting(), subtitle: "Ready to play, Glenda?") // UI-32 accepted: approved design-verbatim greeting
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
        GPSessionController.shared().rescanLocalNetwork(completion: { [weak self] in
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

        // v2.60: the machine card and switcher rail are gone
        // from Home — one small chip says which computer is
        // current and opens the switcher sheet.
        dynamicStack.addArrangedSubview(computerChipRow(for: host))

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
                    message: "This PC is not paired yet. Open its page to pair — one PIN, entered once — and your games will appear here.",
                    actionTitle: "Open PC page")
                message.actionButton.addTarget(self, action: #selector(openSelectedHostPage), for: .touchUpInside)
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

        // v2.60: pinned favourites — the existing Favourite
        // flag (game page switch, Library long-press) pins a
        // game here. Tap streams and launches it directly.
        let favourites = apps.filter { GPCatalog.isFavourite(host: host, app: $0) }
        dynamicStack.addArrangedSubview(gpSectionHeader("Favourite games", subtitle: "Pinned by you"))
        if favourites.isEmpty {
            let message = GPMessageView()
            message.configure(
                title: "No favourites pinned yet",
                message: "Long-press a game in Library, or turn on Favourite on its game page, and it will be pinned here for one-tap play.",
                actionTitle: "Go to Library")
            message.actionButton.addTarget(self, action: #selector(goToLibrary), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
        } else {
            dynamicStack.addArrangedSubview(rail(for: host, apps: favourites, seeAllFilter: "favourites"))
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
    }

    /// v2.60: the small current-computer chip at the top of
    /// Home. It replaces the machine card: name + live status
    /// in one pill, tap opens the host switcher sheet (which
    /// also carries Manage/Add routes, so nothing the card
    /// offered is lost).
    private func computerChipRow(for host: TemporaryHost) -> UIView {
        let chip = GPGuardedButton(type: .system)
        let dotColor = host.state == .online ? GPColor.success
            : (host.state == .offline ? GPColor.danger : GPColor.warning)
        let title = NSMutableAttributedString(
            string: "●  ",
            attributes: [.foregroundColor: dotColor,
                         .font: GPFont.body(11, weight: .bold)])
        title.append(NSAttributedString(
            string: "\(host.gpDisplayName()) · \(gpHostStatusText(host))  ⌄",
            attributes: [.foregroundColor: GPColor.textPrimary,
                         .font: GPFont.body(13, weight: .semibold)]))
        chip.setAttributedTitle(title, for: .normal)
        chip.backgroundColor = GPColor.panelRaised
        chip.layer.cornerRadius = 18
        // UI-01: capsule ends + wrapping title; a long PC name
        // at AX sizes wraps inside the row (compression below)
        // and the chip grows taller instead of truncating.
        chip.gpCapsuleCornerRadius = true
        chip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chip.contentEdgeInsets = UIEdgeInsets(top: 12, left: 14, bottom: 12, right: 14) // UI-09: >=44pt hit height
        chip.accessibilityLabel = "Current computer: \(host.gpDisplayName()), \(gpHostStatusText(host))"
        chip.accessibilityHint = "Double tap to switch computer"
        chip.addTarget(self, action: #selector(computerChipTapped), for: .touchUpInside)
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [chip, spacer])
        row.axis = .horizontal
        row.alignment = .center
        return row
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
        // UI-01: 34 is the design height, not a ceiling — the
        // pill grows with its scaling title and stays a capsule.
        playPill.gpCapsuleCornerRadius = true
        playPill.contentEdgeInsets = UIEdgeInsets(top: 7, left: 0, bottom: 7, right: 0)
        // UI-09: 44pt minimum hit height (was the 34pt design pill).
        playPill.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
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
            // v2.60: tap plays; long-press offers the game
            // page and unpinning without leaving Home.
            poster.accessibilityHint = "Double tap to play. Long press, or use the actions rotor, for more options."
            // UI-05: the long-press menu mirrored as VoiceOver
            // custom actions (Switch/Voice Control too).
            poster.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "Open game page") { [weak self] _ in
                    self?.openGamePage(appKey: key); return true
                },
                UIAccessibilityCustomAction(name: "Unpin from Home") { [weak self] _ in
                    self?.unpinFavourite(appKey: key); return true
                },
            ]
            poster.addInteraction(UIContextMenuInteraction(delegate: self))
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
        // UI-12: art is fixed (118x1.42=168) but the name/
        // subtitle text grows with Dynamic Type — budget the
        // text portion scaled, so AX sizes never truncate.
        let textHeight = UIFontMetrics(forTextStyle: .body)
            .scaledValue(for: 50)
        scroll.heightAnchor.constraint(
            equalToConstant: 168 + textHeight).isActive = true
        return scroll
    }

    // MARK: - Actions — navigation is always the first thing

    @objc private func computerChipTapped() {
        gpPresentHostSwitcher(from: self) { [weak self] in
            self?.performContentRebuild()
        }
    }

    @objc private func goToLibrary() {
        // UI-22: land on Favourites with search cleared,
        // like See-all — never a stale filter/search subset.
        if let controllers = tabBarController?.viewControllers,
           controllers.count > 1,
           let library = controllers[1] as? GPLibraryViewController {
            library.showFilter(named: "favourites")
        }
        tabBarController?.selectedIndex = 1
    }

    @objc private func hostCardTapped() {
        // B-16: open the host Home displays (the rendering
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

    /// v2.60: a pinned favourite plays on tap — the same
    /// launch path (and running-game rule) as Continue
    /// Playing's Play pill: straight into the stream, unless
    /// a different game is running, where the game page owns
    /// the resume/quit choice.
    @objc private func posterTapped(_ sender: GPPosterView) {
        guard let host = currentHost(), let key = sender.appKey,
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return }
        let running = GPSessionController.shared().runningApp(for: host)
        let runningID = running?.id ?? ""
        let appID = app.id ?? ""
        if running == nil || (!runningID.isEmpty && runningID == appID) {
            gpPushOnce(GPConnectingViewController(host: host, app: app))
        } else {
            gpPushOnce(GPGameViewController(host: host, app: app))
        }
    }

    private func openGamePage(appKey key: String) {
        guard let host = currentHost(),
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return }
        gpPushOnce(GPGameViewController(host: host, app: app)) // Review-13 B-L10
    }

    private func unpinFavourite(appKey key: String) {
        guard let host = currentHost(),
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return }
        GPCatalog.setFavourite(false, host: host, app: app)
        performContentRebuild()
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

// MARK: - Favourite poster long-press (v2.60)

extension GPHomeViewController: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint)
        -> UIContextMenuConfiguration? {
        guard let poster = interaction.view as? GPPosterView,
              let key = poster.appKey else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            let openPage = UIAction(title: "Open game page",
                                    image: UIImage(systemName: "info.circle")) { _ in
                self?.openGamePage(appKey: key)
            }
            let unpin = UIAction(title: "Unpin from Home",
                                 image: UIImage(systemName: "pin.slash"),
                                 attributes: .destructive) { _ in
                self?.unpinFavourite(appKey: key)
            }
            return UIMenu(children: [openPage, unpin])
        }
    }
}

// MARK: - Host status + switcher sheet (v2.60)

/// One-line live status for a host, shared by the Home
/// computer chip and the switcher sheet rows. Claims "Home
/// Wi-Fi" only when the address in use is the local one
/// (the old host card's A-48 rule).
func gpHostStatusText(_ host: TemporaryHost) -> String {
    switch (host.state, host.pairState) {
    case (.online, .paired):
        if let active = host.activeAddress, let local = host.localAddress, active == local {
            return "Online · Home Wi-Fi"
        }
        return "Online"
    case (.online, _):
        return "Online · Not paired"
    case (.offline, _):
        return "Offline"
    default:
        return "Connecting…"
    }
}

/// Present the host switcher sheet from a tab root (Home's
/// computer chip, Settings' Switch computer row). Switching
/// goes through the session's existing selected-host
/// mechanism; `onSwitched` lets the presenter rebuild.
/// Manage/Add dismiss the sheet first, then run on the
/// presenter, so pushes/alerts never stack under the sheet.
func gpPresentHostSwitcher(from presenter: GPBaseViewController,
                           onSwitched: (() -> Void)? = nil) {
    let sheet = GPHostSwitcherViewController()
    sheet.onSwitched = onSwitched
    sheet.onManageHost = { [weak presenter] host in
        presenter?.gpPushOnce(GPHostViewController(host: host))
    }
    sheet.onAddByAddress = { [weak presenter] in
        presenter?.presentAddByAddress()
    }
    sheet.modalPresentationStyle = .pageSheet
    if let sheetController = sheet.sheetPresentationController {
        sheetController.detents = [.medium(), .large()]
        sheetController.prefersGrabberVisible = true
    }
    presenter.gpPresentOnce(sheet)
}

/// The switcher: every known computer with its live status,
/// the current one marked; tap another to make it current,
/// tap the current one (›) to manage it (pairing/Wake) —
/// merged into its row in v2.61 so the current computer
/// never appears twice. Add-by-address rides along so
/// Home needs no machine card to reach it.
final class GPHostSwitcherViewController: GPBaseViewController {
    var onSwitched: (() -> Void)?
    var onManageHost: ((TemporaryHost) -> Void)?
    var onAddByAddress: (() -> Void)?

    private let dynamicStack = UIStackView()

    override func viewDidLoad() {
        super.viewDidLoad()
        contentStack.addArrangedSubview(makeHeader(
            title: "Switch computer",
            subtitle: "Home and Library follow the computer you pick"))
        dynamicStack.axis = .vertical
        dynamicStack.spacing = 10
        contentStack.addArrangedSubview(dynamicStack)
        NotificationCenter.default.addObserver(
            self, selector: #selector(hostsChanged),
            name: .GPHostsChanged, object: nil)
        rebuildContent()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func hostsChanged() { requestContentRebuild() }

    override func rebuildContent() {
        dynamicStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let session = GPSessionController.shared()
        let current = gpCurrentHost()

        if session.hosts.isEmpty {
            let message = GPMessageView()
            message.configure(
                title: "No computer found yet",
                message: "GameParks searches your home network by itself. Make sure your PC is on, Sunshine is running, and this phone is on the same Wi-Fi as the PC.",
                actionTitle: nil)
            dynamicStack.addArrangedSubview(message)
        }

        for host in session.hosts {
            let isCurrent = current != nil
                && (host === current
                    || (!(host.uuid?.isEmpty ?? true) && host.uuid == current?.uuid))
            // v2.61: the current row carries the › manage
            // affordance itself; other rows switch.
            let row = GPRow(showsChevron: isCurrent)
            row.titleLabel.text = host.gpDisplayName()
            var subtitle = gpHostStatusText(host)
            // Age-/offline-gated in the session; local-only
            // "Home" claim, as the old card and Stats do.
            let ping = session.lastPingMs(for: host)
            if host.state == .online, ping >= 0 {
                subtitle += host.gpIsLocalConnection
                    ? " · Home ping \(ping) ms" : " · Ping \(ping) ms"
            }
            if isCurrent {
                subtitle += "\nPairing, Wake PC and more"
            }
            row.subtitle = subtitle
            row.valueLabel.text = isCurrent ? "Current" : "Switch"
            if isCurrent { row.valueLabel.textColor = GPColor.accent }
            row.hostUUID = host.uuid
            row.host = host // Review-11 B-L2: carry the object
            row.accessibilityHint = isCurrent
                ? "Current computer. Double tap to manage pairing and Wake PC"
                : "Double tap to switch to this computer"
            row.addTarget(self,
                          action: isCurrent
                            ? #selector(manageRowTapped(_:))
                            : #selector(hostRowTapped(_:)),
                          for: .touchUpInside)
            dynamicStack.addArrangedSubview(row)
        }

        let addRow = GPRow()
        addRow.titleLabel.text = "Add a PC by address"
        addRow.subtitle = "If yours doesn't appear by itself"
        addRow.addTarget(self, action: #selector(addRowTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(addRow)
    }

    /// Re-resolve a row's host against live membership —
    /// a PC removed since the sheet rendered must not be
    /// selected or opened (Review-12 B-L4 rule).
    private func liveHost(for row: GPRow) -> TemporaryHost? {
        let hosts = GPSessionController.shared().hosts
        if let uuid = row.hostUUID, !uuid.isEmpty {
            return hosts.first(where: { $0.uuid == uuid })
        }
        if let carried = row.host {
            return hosts.first(where: { $0 === carried })
        }
        return nil
    }

    @objc private func hostRowTapped(_ sender: GPRow) {
        guard let host = liveHost(for: sender) else {
            performContentRebuild()
            return
        }
        let session = GPSessionController.shared()
        let previous = session.selectedHost
        session.selectHost(host)
        // v2.60 group C: apply the newly selected host's
        // settings profile (seeding it from the current
        // globals on first switch) — this is the one
        // switch point both the Home chip and Settings
        // route through.
        GPHostProfiles.switchTo(host: host, previous: previous)
        // Same activation the old Home switcher chips used:
        // probe/fetch the newly selected PC, never pair
        // unprompted.
        session.activateHost(host, userInitiated: false,
                             skipFastPath: false, mayPair: false)
        let onSwitched = self.onSwitched
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { onSwitched?() }
    }

    @objc private func manageRowTapped(_ sender: GPRow) {
        guard let host = liveHost(for: sender) else {
            performContentRebuild()
            return
        }
        // Selecting is switching: the host's settings
        // profile follows, like the switch rows above.
        let previous = GPSessionController.shared().selectedHost
        GPSessionController.shared().selectHost(host)
        GPHostProfiles.switchTo(host: host, previous: previous)
        let onManageHost = self.onManageHost
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { onManageHost?(host) }
    }

    @objc private func addRowTapped() {
        let onAddByAddress = self.onAddByAddress
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { onAddByAddress?() }
    }
}
