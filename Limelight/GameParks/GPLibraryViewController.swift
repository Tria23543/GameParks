//
//  GPLibraryViewController.swift
//  GameParks
//
//  The design's Library: the selected PC's full Sunshine app list
//  — Steam games and her own installs side by side — searchable,
//  with the All / Big games / Classics / Favourites chips. Every
//  state (no PC, unpaired, load failed, no matches) is explained
//  with a way forward.
//

import UIKit

final class GPLibraryViewController: GPBaseViewController, UITextFieldDelegate {
    private var session: GPSessionController { GPSessionController.shared() }

    private enum Filter {
        case all, big, classics, favourites
    }

    private let subtitleLabel = gpLabel(nil, font: GPFont.body(14), color: GPColor.textSecondary, lines: 2)
    private let searchField = UITextField()
    private var filter: Filter = .all
    private var selectedCategory: String?
    /// Audit R-11: the host the category selection was
    /// made on; switching PC clears it instead of
    /// filtering the new library by the old PC's choice.
    private var selectedCategoryHostKey: String?
    private var chips: [Filter: GPChipButton] = [:]
    private let dynamicStack = UIStackView()
    /// A-74: the host the visible rows were rendered for.
    private var renderingHost: TemporaryHost?
    /// A-73: pending debounced search rebuild.
    private var searchWorkItem: DispatchWorkItem?
    /// Round-32: the Hidden section's header, so the
    /// hidden-apps route can scroll to it.
    private weak var hiddenSectionHeader: UIView?
    /// UI-17: rendered-row cap (Show-all raises it); reset
    /// whenever the filter/search/host changes.
    private var visibleRowLimit = 100
    /// UI-36: host the last render belonged to.
    private var lastHostKey: String?
    /// UI-36: switch-computer chip in the header.
    private let hostChip = GPGuardedButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        // Review-3 B9: dragging the list dismisses the search keyboard.
        scrollView.keyboardDismissMode = .onDrag

        let header = UIStackView()
        header.axis = .vertical
        header.spacing = 4
        let libraryTitle = gpLabel("Library", font: GPFont.display(28, weight: .extrabold), color: GPColor.textPrimary, lines: 1)
        libraryTitle.accessibilityTraits.insert(.header) // UI-10
        header.addArrangedSubview(libraryTitle)
        header.addArrangedSubview(subtitleLabel)
        // UI-36: switch computer without leaving Library.
        hostChip.setTitleColor(GPColor.textPrimary, for: .normal)
        hostChip.titleLabel?.font = GPFont.body(13, weight: .semibold)
        hostChip.backgroundColor = GPColor.panelRaised
        hostChip.layer.cornerRadius = 18
        hostChip.gpCapsuleCornerRadius = true
        hostChip.contentEdgeInsets = UIEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        hostChip.accessibilityHint = "Double tap to switch computer"
        hostChip.addTarget(self, action: #selector(hostChipTapped), for: .touchUpInside)
        let chipSpacer = UIView()
        chipSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let hostChipRow = UIStackView(arrangedSubviews: [hostChip, chipSpacer])
        hostChipRow.axis = .horizontal
        hostChipRow.alignment = .center
        header.addArrangedSubview(hostChipRow)
        contentStack.addArrangedSubview(header)

        // Search
        let searchContainer = UIView()
        searchContainer.backgroundColor = GPColor.panel
        searchContainer.layer.cornerRadius = 14
        searchField.attributedPlaceholder = NSAttributedString(
            string: "Search your games",
            attributes: [.foregroundColor: GPColor.textFaint,
                         .font: GPFont.body(15)])
        searchField.textColor = GPColor.textPrimary
        searchField.font = GPFont.body(15)
        // UI-01: search text scales with Dynamic Type; the
        // container is inset-pinned to the field, so it grows.
        searchField.adjustsFontForContentSizeCategory = true
        searchField.autocorrectionType = .no
        searchField.autocapitalizationType = .none
        searchField.returnKeyType = .search
        // UI-11: clear button, spoken label, Return works.
        searchField.clearButtonMode = .whileEditing
        searchField.accessibilityLabel = "Search your games"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.addTarget(self, action: #selector(searchChanged), for: .editingChanged)
        searchContainer.addSubview(searchField)
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: searchContainer.topAnchor, constant: 12),
            searchField.bottomAnchor.constraint(equalTo: searchContainer.bottomAnchor, constant: -12),
            searchField.leadingAnchor.constraint(equalTo: searchContainer.leadingAnchor, constant: 14),
            searchField.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor, constant: -14),
        ])
        contentStack.addArrangedSubview(searchContainer)

        // Filter chips
        let chipRow = UIStackView()
        chipRow.axis = .horizontal
        chipRow.spacing = 8
        for (value, title) in [(Filter.all, "All"), (Filter.big, "Big games"), (Filter.classics, "Classics"), (Filter.favourites, "Favourites")] {
            let chip = GPChipButton(title: title)
            chip.tag = filterTag(value)
            chip.addTarget(self, action: #selector(chipTapped(_:)), for: .touchUpInside)
            chips[value] = chip
            chipRow.addArrangedSubview(chip)
        }
        // UI-11: chips scroll horizontally instead of
        // compressing/truncating at AX sizes or small widths.
        let chipScroll = UIScrollView()
        chipScroll.showsHorizontalScrollIndicator = false
        chipRow.translatesAutoresizingMaskIntoConstraints = false
        chipScroll.addSubview(chipRow)
        NSLayoutConstraint.activate([
            chipRow.topAnchor.constraint(equalTo: chipScroll.topAnchor),
            chipRow.bottomAnchor.constraint(equalTo: chipScroll.bottomAnchor),
            chipRow.leadingAnchor.constraint(equalTo: chipScroll.leadingAnchor),
            chipRow.trailingAnchor.constraint(equalTo: chipScroll.trailingAnchor),
            chipRow.heightAnchor.constraint(equalTo: chipScroll.heightAnchor),
        ])
        contentStack.addArrangedSubview(chipScroll)
        // UI-29: what the shelves mean, and where Desktop lives.
        contentStack.addArrangedSubview(gpLabel(
            "Big games are full-size titles; Classics are older games. Desktop appears in All and Favourites.",
            font: GPFont.body(12), color: GPColor.textSecondary, lines: 0))

        dynamicStack.axis = .vertical
        dynamicStack.spacing = 10
        contentStack.addArrangedSubview(dynamicStack)

        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .GPHostsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .GPAppListChanged, object: nil)
        // UI-26: restore the last filter/search across
        // relaunch instead of always starting at All/empty.
        switch UserDefaults.standard.string(forKey: "GPLibraryFilter") {
        case "big": filter = .big
        case "classics": filter = .classics
        case "favourites": filter = .favourites
        default: filter = .all
        }
        searchField.text = UserDefaults.standard.string(forKey: "GPLibrarySearch") ?? ""
        refreshChips()
        // A-73: chips take the scroll-safe path too.
        requestContentRebuild()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // A-31: appearance goes through the scroll-safe path.
        requestContentRebuild()
    }

    /// UI-01: the placeholder's baked-in font does not rescale
    /// with the field's own font, so refresh both on a text-
    /// size change (super rebuilds the dynamic list).
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.preferredContentSizeCategory
                != traitCollection.preferredContentSizeCategory else { return }
        searchField.font = GPFont.body(15)
        searchField.attributedPlaceholder = NSAttributedString(
            string: "Search your games",
            attributes: [.foregroundColor: GPColor.textFaint,
                         .font: GPFont.body(15)])
    }

    @objc private func stateChanged() {
        requestContentRebuild()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder() // UI-11
        return true
    }

    @objc private func hostChipTapped() {
        gpPresentHostSwitcher(from: self) { [weak self] in
            // UI-36: a new PC starts with a clean search.
            self?.searchField.text = ""
            self?.selectedCategory = nil
            self?.visibleRowLimit = 100
            self?.performContentRebuild()
        }
    }

    @objc private func searchChanged() {
        visibleRowLimit = 100 // UI-17
        UserDefaults.standard.set(searchField.text ?? "",
                                  forKey: "GPLibrarySearch") // UI-26
        // A-73: debounce keystrokes, then take the scroll-safe path.
        searchWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.requestContentRebuild() }
        searchWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// A-23: folded substring match, plus normalised matching so
    /// "pokemon" finds Pokémon, "spiderman" finds Spider-Man and
    /// "gta" finds Grand Theft Auto titles. The v2.5 mechanisms
    /// failed those last two headline cases, so v2.6 adds:
    /// (a) a spaces-removed comparison — "spiderman" is contained
    ///     in "spiderman" once "Spider-Man" is normalised and its
    ///     spaces removed;
    /// (b) initialism matching — the query, spaces removed, is a
    ///     prefix of the name's token initials ("gta" → "gtav"
    ///     from Grand Theft Auto V), or every query token is a
    ///     prefix of a name token.
    private func appMatches(_ app: TemporaryApp, query rawQuery: String) -> Bool {
        let name = app.name ?? ""
        let foldedName = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        let foldedQuery = rawQuery.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        if foldedName.contains(foldedQuery) { return true }
        let normalizedName = GPCatalog.normalized(name)
        let normalizedQuery = GPCatalog.normalized(rawQuery)
        if !normalizedQuery.isEmpty && normalizedName.contains(normalizedQuery) { return true }
        let nameTokens = normalizedName.split(separator: " ").map(String.init)
        let queryTokens = normalizedQuery.split(separator: " ").map(String.init)
        if !queryTokens.isEmpty && queryTokens.allSatisfy({ nameTokens.contains($0) }) { return true }
        // (a) spaces-removed comparison, both directions of containment
        // on the name side: the spaceless query inside the spaceless name.
        let spacelessName = nameTokens.joined()
        let spacelessQuery = queryTokens.joined()
        if !spacelessQuery.isEmpty && spacelessName.contains(spacelessQuery) { return true }
        // (b) initialism: "gta" prefixes the initials of
        // "grand theft auto v" ("gtav").
        // C-19: the name's initialism and the query's spaceless
        // form are both built with their trailing numeral
        // normalised roman ↔ arabic (V=5, II=2, …), so the
        // compound abbreviation+number queries A-23 still missed
        // — "gta 5" / "gta5" against "Grand Theft Auto V",
        // "cod 2" against "Call of Duty 2" — match too. The
        // discipline is unchanged: ≥2 characters, prefix-only,
        // no other path can match.
        // D-24/D-25/D-26: each form is a (letters, numeral) pair
        // with the numeral a normalised Int?, not a concatenated
        // string — when both sides carry a numeral the numerals
        // must match exactly, so "gta 5" no longer prefix-matches
        // Grand Theft Auto VI and "cod 2" no longer matches
        // Call of Duty 25; a numeral-less query keeps the prefix
        // behaviour against the name's full form ("gta" still
        // finds Grand Theft Auto V).
        if spacelessQuery.count >= 2 {
            let nameForms = Self.initialismForms(nameTokens: nameTokens,
                                                 rawNameTokens: Self.rawTokens(of: name))
            let queryForms = Self.spacelessQueryForms(queryTokens: queryTokens,
                                                      rawQueryTokens: Self.rawTokens(of: rawQuery),
                                                      spacelessQuery: spacelessQuery)
            if Self.initialismMatches(nameForms: nameForms, queryForms: queryForms) { return true }
        }
        // (b′) every query token prefixes some name token.
        return !queryTokens.isEmpty && queryTokens.allSatisfy { queryToken in
            nameTokens.contains { $0.hasPrefix(queryToken) }
        }
    }

    // MARK: - C-19 numeral normalisation for initialism matching

    /// Roman ↔ arabic for the trailing numerals of game titles
    /// (sequels rarely go past XX in this library).
    private static let romanToArabic: [String: String] = [
        "i": "1", "ii": "2", "iii": "3", "iv": "4", "v": "5",
        "vi": "6", "vii": "7", "viii": "8", "ix": "9", "x": "10",
        "xi": "11", "xii": "12", "xiii": "13", "xiv": "14", "xv": "15",
        "xvi": "16", "xvii": "17", "xviii": "18", "xix": "19", "xx": "20",
    ]
    private static let arabicToRoman: [String: String] = [
        "1": "i", "2": "ii", "3": "iii", "4": "iv", "5": "v",
        "6": "vi", "7": "vii", "8": "viii", "9": "ix", "10": "x",
        "11": "xi", "12": "xii", "13": "xiii", "14": "xiv", "15": "xv",
        "16": "xvi", "17": "xvii", "18": "xviii", "19": "xix", "20": "xx",
    ]

    /// The arabic form of a token that is wholly a numeral
    /// ("v" → "5", "2" → "2"), else nil.
    private static func arabicForm(of token: String) -> String? {
        if let roman = romanToArabic[token] { return roman }
        if !token.isEmpty, token.allSatisfy({ $0.isNumber }), let value = Int(token) {
            return String(value)
        }
        return nil
    }

    /// The roman form of a token that is wholly a numeral
    /// ("5" → "v", "ii" → "ii"), else nil.
    private static func romanForm(of token: String) -> String? {
        if romanToArabic[token] != nil { return token }
        if !token.isEmpty, token.allSatisfy({ $0.isNumber }), let value = Int(token) {
            return arabicToRoman[String(value)]
        }
        return nil
    }

    /// D-24: one initialism form — a letters part plus the
    /// trailing numeral as a normalised value (roman and arabic
    /// spellings of the same number are the same Int), or nil
    /// when the form carries no numeral.
    private struct InitialismForm {
        let letters: String
        let numeral: Int?
        /// GP v2.9 (E-10): set on query forms whose numeral was
        /// parsed out of a spaceless roman suffix — that parse
        /// also fires on ordinary word endings ("taxi", "max",
        /// "six"), so such a form may only match a name form
        /// whose letters EQUAL it, never one it merely prefixes.
        /// Forms from the token-aware and digit parses (a numeral
        /// the user actually typed, or a token of its own) keep
        /// the prefix behaviour.
        var requiresExactLetters: Bool = false
    }

    /// The normalised numeral value of a token that is wholly a
    /// numeral ("v" → 5, "07" → 7, "25" → 25), else nil. Built
    /// on arabicForm, so its leading-zero normalisation and the
    /// I–XX tables carry over; arabic values of any size parse.
    private static func numeralValue(of token: String) -> Int? {
        guard let arabic = arabicForm(of: token) else { return nil }
        return Int(arabic)
    }

    /// The tokens of a string in its original case, split the
    /// same way GPCatalog.normalized splits them, so index i
    /// here is token i of the normalised form. Used only to spot
    /// tokens that were abbreviations in the original spelling
    /// (D-25(i)).
    private static func rawTokens(of string: String) -> [String] {
        string.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// D-25(i): a token that is itself an abbreviation in the
    /// original spelling — at least two characters, all letters,
    /// and already fully uppercased ("GTA" in "GTA V").
    private static func isAbbreviation(_ rawToken: String) -> Bool {
        rawToken.count >= 2 && rawToken.allSatisfy({ $0.isLetter }) && rawToken == rawToken.uppercased()
    }

    /// The letters parts a token list can contribute to an
    /// initialism form: the joined tokens, the token initials,
    /// and — for each non-trailing token that is itself an
    /// abbreviation (D-25(i)) — the initials with that whole
    /// token kept ("GTA V" yields "gta" as well as "g").
    /// `includeSingleInitial` keeps the one-letter initial of a
    /// lone body token (the name side's A-23 form, "g" for
    /// "GTA V"); the query side omits it, so a query's letters
    /// are never shorter than one of its own tokens.
    private static func lettersVariants(bodyTokens: [String], rawBodyTokens: [String],
                                        includeSingleInitial: Bool,
                                        includeTrailingAbbreviation: Bool = false) -> [String] {
        var variants: [String] = []
        func add(_ letters: String) {
            if !letters.isEmpty && !variants.contains(letters) { variants.append(letters) }
        }
        add(bodyTokens.joined())
        let initials = bodyTokens.compactMap { $0.first }.map(String.init)
        if bodyTokens.count >= 2 || includeSingleInitial {
            add(initials.joined())
        }
        // Abbreviation alternates: a non-trailing token may stand
        // whole in place of its initial. In a numeral form the
        // trailing token is the numeral, already dropped, so the
        // caller passes includeTrailingAbbreviation and every
        // body token is eligible there.
        if rawBodyTokens.count == bodyTokens.count {
            let eligible = includeTrailingAbbreviation ? bodyTokens.indices : bodyTokens.indices.dropLast()
            for index in eligible where isAbbreviation(rawBodyTokens[index]) {
                add(bodyTokens.enumerated().map { $0.offset == index ? $0.element : String($0.element.first ?? Character(" ")) }.joined())
            }
        }
        return variants
    }

    /// D-24 matching: when the query form carries a numeral, the
    /// name form must carry the same numeral exactly and its
    /// letters must prefix-match; when it carries none, the
    /// query letters prefix the name's full form (letters plus
    /// its numeral in either system), preserving A-23's "gta"
    /// → Grand Theft Auto V.
    private static func initialismMatches(nameForms: [InitialismForm], queryForms: [InitialismForm]) -> Bool {
        for nameForm in nameForms {
            for queryForm in queryForms {
                if let queryNumeral = queryForm.numeral {
                    let lettersMatch = queryForm.requiresExactLetters
                        ? nameForm.letters == queryForm.letters
                        : nameForm.letters.hasPrefix(queryForm.letters)
                    if nameForm.numeral == queryNumeral && lettersMatch {
                        return true
                    }
                } else {
                    var fullForms = [nameForm.letters]
                    if let numeral = nameForm.numeral {
                        fullForms = [nameForm.letters + String(numeral)]
                        if let roman = arabicToRoman[String(numeral)] {
                            fullForms.append(nameForm.letters + roman)
                        }
                    }
                    if fullForms.contains(where: { $0.hasPrefix(queryForm.letters) }) { return true }
                }
            }
        }
        return false
    }

    /// The name's initialism forms: "grand theft auto v" →
    /// [("gta", 5), ("grandtheftauto", 5)], "call of duty 2" →
    /// [("cod", 2), ("callofduty", 2)]. A name with no trailing
    /// numeral keeps numeral-less forms ("grand theft auto" →
    /// [("gta", nil), …]), exactly the A-23 shape. D-26: a
    /// trailing numeral with no roman form (over 20, or 0)
    /// still yields its (letters, fullArabicValue) form — the
    /// plain first-character initialism is never emitted for a
    /// trailing-numeral name, so "Call of Duty 25" cannot
    /// collapse to "cod2". GP v2.9 (E-09): a numeral in a
    /// non-trailing position (an edition/subtitle suffix follows
    /// it) also yields its numeral forms — see below.
    private static func initialismForms(nameTokens: [String], rawNameTokens: [String]) -> [InitialismForm] {
        if nameTokens.count >= 2, let last = nameTokens.last, let numeral = numeralValue(of: last) {
            let body = Array(nameTokens.dropLast())
            let rawBody = rawNameTokens.count == nameTokens.count ? Array(rawNameTokens.dropLast()) : []
            return lettersVariants(bodyTokens: body, rawBodyTokens: rawBody,
                                   includeSingleInitial: true, includeTrailingAbbreviation: true)
                .map { InitialismForm(letters: $0, numeral: numeral) }
        }
        var forms = lettersVariants(bodyTokens: nameTokens, rawBodyTokens: rawNameTokens,
                                    includeSingleInitial: true)
            .map { InitialismForm(letters: $0, numeral: nil) }
        // GP v2.9 (E-09): the trailing branch above keys the
        // numeral forms off the LAST token only, so a title whose
        // numeral is followed by an edition or subtitle —
        // "Grand Theft Auto V (GOTY)", "The Witcher 3: Wild
        // Hunt", "Halo 5: Guardians" — lost them entirely and
        // "gta 5" / "tw3" / "h5" stopped matching (they matched
        // in v2.7). For each numeral token in a non-trailing
        // position, emit the (letters of the tokens before it,
        // that numeral) forms alongside the numeral-less forms.
        // The numeral still has to match exactly (D-24), so no
        // cross-sequel match opens: "gta 5" against
        // "Grand Theft Auto VI (GOTY)" still fails on 5 ≠ 6.
        for index in nameTokens.indices where index >= 1 && index < nameTokens.count - 1 {
            guard let numeral = numeralValue(of: nameTokens[index]) else { continue }
            let body = Array(nameTokens[..<index])
            let rawBody = rawNameTokens.count == nameTokens.count ? Array(rawNameTokens[..<index]) : []
            for letters in lettersVariants(bodyTokens: body, rawBodyTokens: rawBody,
                                           includeSingleInitial: true, includeTrailingAbbreviation: true) {
                if !forms.contains(where: { $0.letters == letters && $0.numeral == numeral }) {
                    forms.append(InitialismForm(letters: letters, numeral: numeral))
                }
            }
        }
        return forms
    }

    /// The query's initialism forms, built like the name's:
    /// "gta 5" (tokens) and "gta5" / "gtav" (one token) all
    /// yield ("gta", 5); "gta" yields ("gta", nil). D-25(ii):
    /// a multi-token query also yields its initials-based form,
    /// so "grand theft auto 5" and "call of duty ii" reach the
    /// same (letters, numeral) forms as their abbreviations.
    private static func spacelessQueryForms(queryTokens: [String], rawQueryTokens: [String],
                                            spacelessQuery: String) -> [InitialismForm] {
        var forms: [InitialismForm] = []
        func add(letters: String, numeral: Int?, exact: Bool = false) {
            guard !letters.isEmpty else { return }
            if let existing = forms.firstIndex(where: { $0.letters == letters && $0.numeral == numeral }) {
                // GP v2.9 (E-10): a non-exact twin — from the
                // token-aware or digit parse, which run before the
                // roman-suffix parse — is the wider form and wins;
                // an exact form never widens an exact twin.
                if forms[existing].requiresExactLetters && !exact {
                    forms[existing].requiresExactLetters = false
                }
                return
            }
            forms.append(InitialismForm(letters: letters, numeral: numeral, requiresExactLetters: exact))
        }
        var spacelessCarriesNumeral = false
        // Token-aware: "gta 5" / "gta v" — the numeral is its own
        // query token.
        if queryTokens.count >= 2, let last = queryTokens.last, let numeral = numeralValue(of: last) {
            let body = Array(queryTokens.dropLast())
            let rawBody = rawQueryTokens.count == queryTokens.count ? Array(rawQueryTokens.dropLast()) : []
            for letters in lettersVariants(bodyTokens: body, rawBodyTokens: rawBody,
                                           includeSingleInitial: false, includeTrailingAbbreviation: true) {
                add(letters: letters, numeral: numeral)
            }
            spacelessCarriesNumeral = true
        } else if queryTokens.count >= 2 {
            // Numeral-less multi-token query: the initials form
            // alongside the joined spaceless form below.
            for letters in lettersVariants(bodyTokens: queryTokens, rawBodyTokens: rawQueryTokens,
                                           includeSingleInitial: false) where letters != spacelessQuery {
                add(letters: letters, numeral: nil)
            }
        }
        // Spaceless trailing arabic digits: "gta5", "cod2".
        let digitCount = spacelessQuery.reversed().prefix(while: { $0.isNumber }).count
        if digitCount > 0 && digitCount < spacelessQuery.count {
            if let numeral = numeralValue(of: String(spacelessQuery.suffix(digitCount))) {
                add(letters: String(spacelessQuery.dropLast(digitCount)), numeral: numeral)
                spacelessCarriesNumeral = true
            }
        } else if digitCount == 0 {
            // Spaceless trailing roman numeral: "gtav", "codii" —
            // the longest roman suffix that is a whole numeral.
            let maxSuffix = min(5, spacelessQuery.count - 1)
            if maxSuffix >= 1 {
                for length in stride(from: maxSuffix, through: 1, by: -1) {
                    let suffix = String(spacelessQuery.suffix(length))
                    if let numeral = numeralValue(of: suffix) {
                        // GP v2.9 (E-10): this parse invents a
                        // numeral from any word ending that spells
                        // one ("taxi" → 11, "max" → 10, "six" → 9),
                        // so two guards apply to the form it adds:
                        // it is exact-letters (it may only match a
                        // name form whose letters EQUAL the
                        // leftover, never a longer form it merely
                        // prefixes — "ta" ✗ "Tap Titans"), and the
                        // leftover must be at least two letters
                        // (a one-letter leftover like "six" → "s"
                        // would still equal a name's single-initial
                        // form). A suffix failing the length guard
                        // is skipped, not accepted.
                        let leftover = String(spacelessQuery.dropLast(length))
                        if leftover.count < 2 { continue }
                        add(letters: leftover, numeral: numeral, exact: true)
                        spacelessCarriesNumeral = true
                        break
                    }
                }
            }
        }
        // The plain spaceless form stands only when no numeral
        // was parsed out of it — as a numeral-less form it would
        // prefix-match across numerals (D-24's "gtav" ⊂ "gtavi").
        if !spacelessCarriesNumeral {
            add(letters: spacelessQuery, numeral: nil)
        }
        return forms
    }

    /// B-13: entry point for Home's "See all" posters — each rail
    /// selects its matching filter here instead of landing on
    /// whatever filter Library was last left on.
    func showFilter(named name: String) {
        switch name {
        case "big": filter = .big
        case "classics": filter = .classics
        case "favourites": filter = .favourites
        default: filter = .all
        }
        // D-18: this is the external landing route (the Host
        // page's "View in Library" and Home's rails share it), so
        // clear any retained search too — the rebuild applies the
        // search field's text after the filter, and a stale query
        // would land the user on a subset of the filter's games,
        // or on "No games match". (Library's own chip taps do not
        // come through here and keep the search untouched.)
        searchWorkItem?.cancel()
        searchWorkItem = nil
        searchField.text = ""
        visibleRowLimit = 100 // UI-17
        persistFilter() // UI-26
        UserDefaults.standard.set("", forKey: "GPLibrarySearch")
        refreshChips()
        requestContentRebuild()
    }

    private func persistFilter() {
        let name: String
        switch filter {
        case .big: name = "big"
        case .classics: name = "classics"
        case .favourites: name = "favourites"
        case .all: name = "all"
        }
        UserDefaults.standard.set(name, forKey: "GPLibraryFilter")
    }

    private func filterTag(_ value: Filter) -> Int {
        switch value {
        case .all: return 0
        case .big: return 1
        case .classics: return 2
        case .favourites: return 3
        }
    }

    @objc private func chipTapped(_ sender: GPChipButton) {
        switch sender.tag {
        case 1: filter = .big
        case 2: filter = .classics
        case 3: filter = .favourites
        default: filter = .all
        }
        visibleRowLimit = 100 // UI-17
        persistFilter() // UI-26
        refreshChips()
        // A-73: chips take the scroll-safe path too.
        requestContentRebuild()
    }

    private func refreshChips() {
        for (value, chip) in chips {
            chip.chipSelected = (value == filter)
        }
    }

    // MARK: - Rendering

    override func rebuildContent() {
        dynamicStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let session = GPSessionController.shared()

        guard let host = gpCurrentHost() else { // Review-14 membership
            renderingHost = nil
            hostChip.isHidden = true
            subtitleLabel.text = "No PC yet"
            let message = GPMessageView()
            message.configure(title: "No PC found yet",
                              message: "Your games live on your PC. Once GameParks finds it on your network, they all appear here.",
                              actionTitle: "Go to Home")
            message.actionButton.addTarget(self, action: #selector(goHome), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
            return
        }

        renderingHost = host
        hostChip.isHidden = false
        hostChip.setTitle("\(host.gpDisplayName(fallback: "Your PC")) · Switch computer  ⌄",
                          for: .normal)
        hostChip.accessibilityLabel =
            "Current computer: \(host.gpDisplayName(fallback: "your PC"))"
        // Audit R-11 + UI-36: category/search selection is
        // per-PC; switching clears retained search/category.
        let hostKey = gpHostProfileKey(host)
        if selectedCategoryHostKey != hostKey {
            if selectedCategoryHostKey != nil {
                searchField.text = ""
                visibleRowLimit = 100
                UserDefaults.standard.set("", forKey: "GPLibrarySearch")
            }
            selectedCategoryHostKey = hostKey
            selectedCategory = nil
        }
        lastHostKey = hostKey
        let allApps = GPAppPrefs.visibleApps(for: host) // Round-30
        let hiddenApps = GPAppPrefs.hiddenApps(for: host)

        if host.pairState != .paired {
            // A-72: this branch returns before the count assignment
            // below, so set the subtitle here — never leave a stale
            // count from a previous render over this state.
            subtitleLabel.text = nil
            let message = GPMessageView()
            message.configure(title: "Pair with your PC to see its games",
                              message: "Your library is read from Sunshine on the PC, and that needs the one-time pairing.",
                              actionTitle: "Open PC page")
            message.actionButton.addTarget(self, action: #selector(openHostPage), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
            // Round-31: hidden apps were trapped behind the
            // pairing gate — no section, no hint, even though
            // the list is already known and the show/hide
            // choice is device-local. Show the section here
            // too; it takes effect once paired.
            if !hiddenApps.isEmpty {
                dynamicStack.addArrangedSubview(gpLabel(
                    "These apps are hidden by Sunshine. You can choose which ones GameParks shows once you're paired.",
                    font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
                addHiddenSection(host: host, hiddenApps: hiddenApps)
            }
            return
        }

        if allApps.isEmpty {
            // A-72: same early return — the empty list's true count.
            subtitleLabel.text = "0 games"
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
            // Round-30: hidden apps are not trapped even when
            // nothing visible remains.
            addHiddenSection(host: host, hiddenApps: hiddenApps)
            return
        }

        // A-72/A-106: subtitle is set only once the list will
        // actually render, counts games only (not Desktop), drops
        // the unchecked provenance clause, and pluralises.
        let gameCount = allApps.filter { !GPCatalog.isDesktop($0) }.count
        // Round-30: the All list includes Desktop, so the
        // count says so instead of mismatching the rows; the
        // host name says whose library this is (multi-host).
        let countText = gameCount == 1 ? "1 game" : "\(gameCount) games"
        let desktopText = allApps.contains(where: { GPCatalog.isDesktop($0) })
            ? " + Desktop" : ""
        subtitleLabel.text = "\(host.gpDisplayName(fallback: "Your PC")) · \(countText)\(desktopText)"

        // Round-32: failure with a cached list must be
        // visible, not silently stale (see Home).
        if let error = session.appListError(for: host) {
            let message = GPMessageView()
            message.configure(
                title: "Couldn't refresh your games",
                message: "\(error) Showing the last list GameParks loaded.",
                actionTitle: "Try again")
            message.actionButton.addTarget(self, action: #selector(retryAppList), for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
        }

        addCategoryRow(host: host)
        var apps = allApps
        if let selectedCategory = selectedCategory {
            if GPGameCategories.names().contains(where: {
                $0.caseInsensitiveCompare(selectedCategory) == .orderedSame }) {
                apps = apps.filter {
                    GPGameCategories.isIn(selectedCategory, host: host, app: $0) }
            } else {
                self.selectedCategory = nil
            }
        }
        switch filter {
        case .all:
            break
        case .big:
            apps = apps.filter { !GPAppPrefs.isClassic(host: host, app: $0) && !GPCatalog.isDesktop($0) }
        case .classics:
            apps = apps.filter { GPAppPrefs.isClassic(host: host, app: $0) }
        case .favourites:
            apps = apps.filter { GPCatalog.isFavourite(host: host, app: $0) }
        }
        let query = (searchField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            apps = apps.filter { appMatches($0, query: query) }
        }

        if apps.isEmpty {
            // A-103: blame the search only when there is one.
            let emptyText: String
            if !query.isEmpty && filter != .all {
                // UI-29: blame search AND filter when both apply.
                emptyText = "No games match your search in this filter — try another search, or switch to All."
            } else if !query.isEmpty {
                emptyText = "No games match — try another search."
            } else if filter == .big {
                emptyText = "No big games here — full-size titles appear on this shelf; older games are under Classics."
            } else if filter == .classics {
                emptyText = "No classics yet — older games appear here, and any game's page can add it to this shelf."
            } else if filter == .favourites {
                emptyText = "No favourites yet — long-press a game to pin it on Home, or turn on Favourite on its game page."
            } else {
                emptyText = "Nothing here yet."
            }
            dynamicStack.addArrangedSubview(gpLabel(emptyText,
                                                    font: GPFont.body(14), color: GPColor.textSecondary, lines: 0))
            if filter == .all && query.isEmpty {
                addHiddenSection(host: host, hiddenApps: hiddenApps)
            } else {
                // Round-31: a search/filter that matches
                // nothing must not trap the hidden section.
                addHiddenHint(hiddenApps: hiddenApps)
            }
            return
        }

        // UI-17: render at most visibleRowLimit rows; the
        // rest are one tap away instead of hundreds of
        // views rebuilt per keystroke/notification.
        for app in apps.prefix(visibleRowLimit) {
            let row = GPAppRow()
            let info = GPCatalog.info(for: app)
            // v2.60: a pinned favourite says so in the list;
            // long-press pins/unpins it on Home.
            let isFavourite = GPCatalog.isFavourite(host: host, app: app)
            // v2.60 group C: per-game settings badge.
            let perGame = GPPerGameSettings.override(host: host, app: app)
            let gameCategories = GPGameCategories.categories(
                host: host, app: app)
            let subtitleParts = [
                isFavourite ? "★ Pinned on Home" : nil,
                perGame.map { "Per-game: \($0.summary)" },
                gameCategories.isEmpty
                    ? nil : gameCategories.joined(separator: ", "),
                info.sourceTag,
            ].compactMap { $0 }
            let subtitle = subtitleParts.isEmpty
                ? nil : subtitleParts.joined(separator: " · ")
            row.configure(name: app.gpDisplayName(),
                          subtitle: subtitle,
                          cover: GPCatalog.coverImage(for: app, host: host))
            row.accessibilityIdentifier = GPCatalog.appKey(host: host, app: app)
            row.appKey = GPCatalog.appKey(host: host, app: app)
            row.accessibilityHint = "Double tap to open. Long press, or use the actions rotor, to pin or unpin on Home, or set per-game settings."
            // UI-05: long-press menu mirrored as VO actions.
            let rowKey = GPCatalog.appKey(host: host, app: app)
            row.accessibilityCustomActions = [
                UIAccessibilityCustomAction(
                    name: isFavourite ? "Unpin from Home" : "Pin on Home") { [weak self] _ in
                    self?.toggleFavourite(appKey: rowKey); return true
                },
                UIAccessibilityCustomAction(name: "Per-game settings") { [weak self] _ in
                    self?.openPerGameSettings(appKey: rowKey); return true
                },
            ]
            row.addInteraction(UIContextMenuInteraction(delegate: self))
            row.addTarget(self, action: #selector(appRowTapped(_:)), for: .touchUpInside)
            dynamicStack.addArrangedSubview(row)
        }
        if apps.count > visibleRowLimit {
            let showAll = gpSecondaryButton(
                "Show all \(apps.count) games")
            showAll.addAction(UIAction { [weak self] _ in
                self?.visibleRowLimit = Int.max
                self?.performContentRebuild()
            }, for: .touchUpInside)
            dynamicStack.addArrangedSubview(showAll)
        }
        if filter == .all && query.isEmpty {
            addHiddenSection(host: host, hiddenApps: hiddenApps)
        } else {
            addHiddenHint(hiddenApps: hiddenApps)
        }
    }


    // MARK: - Custom categories (v2.63)
    private func addCategoryRow(host: TemporaryHost) {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: scroll.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            row.heightAnchor.constraint(equalTo: scroll.heightAnchor),
        ])
        let allChip = GPChipButton(title: "All categories")
        allChip.chipSelected = selectedCategory == nil
        allChip.addAction(UIAction { [weak self] _ in
            self?.selectedCategory = nil
            self?.performContentRebuild()
        }, for: .touchUpInside)
        row.addArrangedSubview(allChip)
        for name in GPGameCategories.names() {
            let chip = GPChipButton(title: name)
            chip.chipSelected = selectedCategory?.caseInsensitiveCompare(name) == .orderedSame
            chip.accessibilityHint = "Long press to rename or delete this category."
            chip.addAction(UIAction { [weak self] _ in
                self?.selectedCategory = name
                self?.performContentRebuild()
            }, for: .touchUpInside)
            chip.addInteraction(UIContextMenuInteraction(delegate: self))
            chip.accessibilityIdentifier = "category:" + name
            row.addArrangedSubview(chip)
        }
        let newChip = GPChipButton(title: "+ New category")
        newChip.addAction(UIAction { [weak self] _ in
            self?.promptCategoryName(title: "New category", initial: "") { name in
                if let created = GPGameCategories.create(name) {
                    self?.selectedCategory = created
                } else if !name.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty {
                    // Audit R-20: say why (50-category cap
                    // or over-long name) instead of silence.
                    self?.presentAlert(
                        title: "Couldn't create category",
                        message: "Categories are limited to 50, with names up to 40 characters.")
                }
                self?.performContentRebuild()
            }
        }, for: .touchUpInside)
        row.addArrangedSubview(newChip)
        dynamicStack.addArrangedSubview(scroll)
    }

    fileprivate func promptCategoryName(title: String, initial: String,
                                        done: @escaping (String) -> Void) {
        let alert = UIAlertController(title: title, message: nil,
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.text = initial
            field.placeholder = "Category name"
            field.autocapitalizationType = .words
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { _ in
            done(alert.textFields?.first?.text ?? "")
        })
        gpPresentOnce(alert)
    }

    fileprivate func categoryMenu(appKey key: String) -> UIMenu {
        var children: [UIMenuElement] = GPGameCategories.names().map { name in
            let included = categoryIncluded(appKey: key, category: name)
            return UIAction(title: name,
                            image: UIImage(systemName: included ? "checkmark.circle.fill" : "circle"),
                            state: included ? .on : .off) { [weak self] _ in
                self?.toggleCategory(appKey: key, category: name)
            }
        }
        children.append(UIAction(title: "New category…",
                                 image: UIImage(systemName: "plus")) { [weak self] _ in
            self?.promptCategoryName(title: "New category", initial: "") { name in
                if let created = GPGameCategories.create(name) {
                    self?.toggleCategory(appKey: key, category: created, force: true)
                }
            }
        })
        return UIMenu(title: "Categories", image: UIImage(systemName: "folder"),
                      children: children)
    }

    private func resolveApp(appKey key: String) -> (TemporaryHost, TemporaryApp)? {
        guard let host = currentActionHost(),
              let app = GPAppPrefs.visibleApps(for: host).first(where: {
                  GPCatalog.appKey(host: host, app: $0) == key })
        else { return nil }
        return (host, app)
    }

    private func categoryIncluded(appKey key: String, category: String) -> Bool {
        guard let (host, app) = resolveApp(appKey: key) else { return false }
        return GPGameCategories.isIn(category, host: host, app: app)
    }

    fileprivate func toggleCategory(appKey key: String, category: String,
                                    force: Bool = false) {
        guard let (host, app) = resolveApp(appKey: key) else { return }
        let included = force || !GPGameCategories.isIn(category, host: host, app: app)
        GPGameCategories.set(category, included: included, host: host, app: app)
        performContentRebuild()
    }

    /// Round-31: when a search or filter is active the
    /// hidden section itself is not rendered (it is not
    /// part of the filtered list) — but it must not be
    /// trapped there with no hint it exists. This route
    /// clears the search/filter and lands on the section.
    private func addHiddenHint(hiddenApps: [TemporaryApp]) {
        guard !hiddenApps.isEmpty else { return }
        let count = hiddenApps.count
        // Round-32: honest copy — the route goes to the
        // Hidden section; it does not unhide the apps.
        let button = gpSecondaryButton(
            count == 1 ? "1 app hidden by Sunshine — go to the Hidden section"
                : "\(count) apps hidden by Sunshine — go to the Hidden section")
        button.addTarget(self, action: #selector(showHiddenTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(button)
    }

    @objc private func showHiddenTapped() {
        searchWorkItem?.cancel()
        searchWorkItem = nil
        searchField.text = ""
        filter = .all
        refreshChips()
        performContentRebuild()
        // Round-32: land ON the Hidden section — clearing
        // the search/filter rebuilt the full list with the
        // section far below the fold and no scroll to it.
        // Deferred one run-loop turn: performContentRebuild's
        // own deferred offset re-clamp would otherwise snap
        // the scroll straight back to the old offset.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.view.layoutIfNeeded()
            if let header = self.hiddenSectionHeader {
                let frame = header.convert(header.bounds,
                                           to: self.scrollView)
                self.scrollView.scrollRectToVisible(frame,
                                                    animated: true)
                if UIAccessibility.isVoiceOverRunning {
                    UIAccessibility.post(
                        notification: .layoutChanged,
                        argument: header)
                }
            }
        }
    }

    /// Round-30: Sunshine-hidden apps get an unhide route —
    /// show them in GameParks without touching Sunshine.
    private func addHiddenSection(host: TemporaryHost, hiddenApps: [TemporaryApp]) {
        guard !hiddenApps.isEmpty else { return }
        let header = gpSectionHeader(
            "Hidden by Sunshine",
            subtitle: "Turn one on to show it in GameParks")
        header.isAccessibilityElement = true
        header.accessibilityTraits = [.header]
        header.accessibilityLabel = "Hidden by Sunshine"
        hiddenSectionHeader = header
        dynamicStack.addArrangedSubview(header)
        for app in hiddenApps {
            let row = GPSwitchRow()
            row.titleLabel.text = app.gpDisplayName()
            row.subtitle = GPAppPrefs.isShownDespiteHidden(host: host, app: app)
                ? "Shown in GameParks" : "Hidden"
            row.isOn = GPAppPrefs.isShownDespiteHidden(host: host, app: app)
            row.onToggle = { [weak self] isOn in
                guard let self = self, let current = self.currentActionHost() else { return }
                // Re-resolve the app on the live host by key.
                let key = GPCatalog.appKey(host: host, app: app)
                if let live = GPAppPrefs.hiddenApps(for: current).first(where: {
                    GPCatalog.appKey(host: current, app: $0) == key }) {
                    GPAppPrefs.setShownDespiteHidden(isOn, host: current, app: live)
                }
                self.performContentRebuild()
            }
            dynamicStack.addArrangedSubview(row)
        }
    }

    // MARK: - Actions — navigation first

    /// Review-12 B-L4: the rendering host may have been removed
    /// since the rows were built; acting on it resurrects a
    /// deleted PC. Resolve to a host still in the session
    /// (identity, or non-empty UUID), else the current selection.
    private func currentActionHost() -> TemporaryHost? {
        let session = GPSessionController.shared()
        if let rendering = renderingHost {
            if let current = session.hosts.first(where: { $0 === rendering }) {
                return current
            }
            if let uuid = rendering.uuid, !uuid.isEmpty,
               let current = session.hosts.first(where: { $0.uuid == uuid }) {
                return current
            }
            return nil
        }
        return gpCurrentHost() // Review-14 membership
    }

    @objc private func appRowTapped(_ sender: GPAppRow) {
        // A-74: resolve against the rendering host, via the row's
        // dedicated appKey (A-27).
        guard let host = currentActionHost(),
              let key = sender.appKey,
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return }
        gpPushOnce(GPGameViewController(host: host, app: app)) // Review-13 B-L10
    }

    @objc private func goHome() {
        if let tabBar = navigationController?.viewControllers.first as? GPTabBarController {
            tabBar.selectedIndex = 0
        }
    }

    @objc private func openHostPage() {
        // B-16: resolve against the rendering host (A-74), not the
        // session's possibly since-changed selection.
        guard let host = currentActionHost() else { return }
        gpPushOnce(GPHostViewController(host: host)) // Review-13 B-L10
    }

    @objc private func retryAppList() {
        // B-16: rendering host first, as in openHostPage.
        guard let host = currentActionHost() else { return }
        GPSessionController.shared().fetchAppList(for: host)
    }

    /// v2.60: pin/unpin a favourite on Home, resolved
    /// against the live rendering host like every other
    /// row action (A-74).
    fileprivate func toggleFavourite(appKey key: String) {
        guard let host = currentActionHost(),
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return }
        GPCatalog.setFavourite(!GPCatalog.isFavourite(host: host, app: app),
                               host: host, app: app)
        performContentRebuild()
    }

    fileprivate func isFavourite(appKey key: String) -> Bool {
        guard let host = currentActionHost(),
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return false }
        return GPCatalog.isFavourite(host: host, app: app)
    }

    /// v2.60 group C: per-game settings from the long-press
    /// menu, resolved against the live rendering host.
    fileprivate func openPerGameSettings(appKey key: String) {
        guard let host = currentActionHost(),
              let app = GPAppPrefs.visibleApps(for: host).first(where: { GPCatalog.appKey(host: host, app: $0) == key })
        else { return }
        let sheet = GPPerGameSettingsViewController(host: host, app: app)
        sheet.onChange = { [weak self] in
            self?.performContentRebuild()
        }
        // UI-14: discoverable sheet — grabber + detents.
        sheet.modalPresentationStyle = .pageSheet
        if let sheetController = sheet.sheetPresentationController {
            sheetController.detents = [.medium(), .large()]
            sheetController.prefersGrabberVisible = true
        }
        gpPresentOnce(sheet)
    }
}

// MARK: - Pin/unpin long-press (v2.60)

extension GPLibraryViewController: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint)
        -> UIContextMenuConfiguration? {
        if let chip = interaction.view as? GPChipButton,
           let identifier = chip.accessibilityIdentifier,
           identifier.hasPrefix("category:") {
            let name = String(identifier.dropFirst("category:".count))
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                let rename = UIAction(title: "Rename category",
                                      image: UIImage(systemName: "pencil")) { _ in
                    self?.promptCategoryName(title: "Rename category", initial: name) { newName in
                        // Audit R-20: renaming onto an
                        // existing category merges them —
                        // confirm instead of doing it silently.
                        let merges = GPGameCategories.names().contains {
                            $0.caseInsensitiveCompare(newName) == .orderedSame
                                && $0.caseInsensitiveCompare(name) != .orderedSame
                        }
                        let applyRename = {
                            GPGameCategories.rename(name, to: newName)
                            if self?.selectedCategory?.caseInsensitiveCompare(name) == .orderedSame {
                                self?.selectedCategory = GPGameCategories.names().first {
                                    $0.caseInsensitiveCompare(newName) == .orderedSame }
                            }
                            self?.performContentRebuild()
                        }
                        if merges {
                            let alert = UIAlertController(
                                title: "Merge categories?",
                                message: "\u{201C}\(name)\u{201D} will merge into \u{201C}\(newName)\u{201D}. Games in either stay in the merged category.",
                                preferredStyle: .alert)
                            alert.addAction(UIAlertAction(
                                title: "Cancel", style: .cancel))
                            alert.addAction(UIAlertAction(
                                title: "Merge", style: .default) { _ in
                                applyRename()
                            })
                            self?.gpPresentOnce(alert)
                        } else {
                            applyRename()
                        }
                    }
                }
                let delete = UIAction(title: "Delete category",
                                      image: UIImage(systemName: "trash"),
                                      attributes: .destructive) { _ in
                    GPGameCategories.delete(name)
                    if self?.selectedCategory?.caseInsensitiveCompare(name) == .orderedSame {
                        self?.selectedCategory = nil
                    }
                    self?.performContentRebuild()
                }
                return UIMenu(children: [rename, delete])
            }
        }
        guard let row = interaction.view as? GPAppRow,
              let key = row.appKey else { return nil }
        let pinned = isFavourite(appKey: key)
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            let toggle = UIAction(
                title: pinned ? "Unpin from Home" : "Pin on Home",
                image: UIImage(systemName: pinned ? "pin.slash" : "pin")) { _ in
                self?.toggleFavourite(appKey: key)
            }
            let perGame = UIAction(
                title: "Per-game settings…",
                image: UIImage(systemName: "slider.horizontal.3")) { _ in
                self?.openPerGameSettings(appKey: key)
            }
            return UIMenu(children: [toggle, perGame, self?.categoryMenu(appKey: key) ?? UIMenu(children: [])])
        }
    }
}
