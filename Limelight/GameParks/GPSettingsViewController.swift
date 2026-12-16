//
//  GPSettingsViewController.swift
//  GameParks
//
//  The design's Settings: stream presets, the stream knobs, the
//  controls, and the hosts list. Every value lives in the engine's
//  own settings store (DataManager), because that is what the
//  stream configuration is built from — GPSettingsStore writes
//  through it, preserving the fields GameParks doesn't manage.
//  Every control on these screens writes a real engine setting:
//  the old Video filters / Microphone / Anti-deadzone rows were
//  removed in v2.5 (A-01) because nothing in the engine ever read
//  their GameParks preference keys. Their stored values are left
//  untouched in UserDefaults, just no longer shown.
//

import UIKit
import GameController
import AVFoundation // Round-30: HDR display capability
import VideoToolbox // Round-30: AV1 hardware-decode capability
import UniformTypeIdentifiers // Safe-B: layout import picker

enum GPSettingsStore {
    /// Posted when a save finds no settings record (A-18), so the
    /// failure is never silent.
    static let saveFailedNotification = Notification.Name("GPSettingsSaveFailed")
    /// Review-14 B-F7: posted only after a confirmed save +
    /// read-back, so observers refresh on real persistence.
    static let savedNotification = Notification.Name("GPSettingsSaved")
    /// Audit D-09: save() is read-modify-write of the
    /// whole settings record; serialise it so two
    /// near-simultaneous saves (panel + Settings, host
    /// profile switch) cannot each preserve the other's
    /// stale fields.
    private static let saveLock = NSLock()

    static func current() -> TemporarySettings? {
        return DataManager().getSettings()
    }

    static func codecPref(of settings: TemporarySettings) -> UInt32 {
        // Review-4 B-L2: clamp an exotic stored value to Auto on
        // read, like the other settings clamps — an unknown pref
        // must not reach the stream config (no formats) or be
        // preserved forever by saves.
        let raw = (settings.value(forKey: "preferredCodec") as? NSNumber)?.uint32Value ?? 0
        return raw <= 3 ? raw : 0
    }

    static func codecName(_ pref: UInt32) -> String {
        switch pref {
        case 1: return "H.264"
        case 2: return "H.265"
        case 3: return "AV1"
        default: return "Auto"
        }
    }

    /// Round-30: AV1 is only offered when this device can
    /// hardware-decode it — the engine silently falls back
    /// to HEVC/H.264 otherwise, so an unconditional AV1
    /// segment promised a codec that never ran.
    static var av1Supported: Bool {
        if #available(iOS 17.0, *) {
            return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        }
        return false
    }

    /// Round-30: HDR10 needs a display that can show it; the
    /// engine drops the Main10 formats otherwise.
    static var hdrDisplaySupported: Bool {
        return AVPlayer.availableHDRModes.contains(.hdr10)
    }

    /// Round-32: H.265 is only offered when this device can
    /// hardware-decode it (the stream config checks the
    /// same) — copy that promised H.265 unconditionally
    /// overclaimed on devices without HEVC decode.
    static var hevcSupported: Bool {
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    }

    /// The video formats the stream config will actually
    /// offer for a codec preference, mirroring
    /// GPSessionController's format assembly exactly:
    /// AV1 pref offers AV1 (if decodable) + H.265 (if
    /// decodable) + H.264; Auto/H.265 offer H.265 (if
    /// decodable) + H.264 — Auto never offers AV1; H.264
    /// offers H.264 alone. HDR (or a >4K size) adds H.265
    /// when decodable; Main10 forms are added only when
    /// HDR is on AND the display can show HDR10. The PC
    /// then negotiates among the offered formats — no
    /// preference "forces" a codec except H.264 with HDR
    /// off at ordinary resolutions.
    static func offeredFormats(pref: UInt32, hdrEnabled: Bool,
                               width: Int = 0, height: Int = 0)
        -> (names: [String], hdr10Offered: Bool) {
        var names: [String] = []
        switch pref {
        case 3:
            if av1Supported { names.append("AV1") }
            if hevcSupported { names.append("H.265") }
            names.append("H.264")
        case 1:
            names.append("H.264")
        default: // Auto, H.265, exotic
            if hevcSupported { names.append("H.265") }
            names.append("H.264")
        }
        if (hdrEnabled || width > 4096 || height > 4096),
           hevcSupported, !names.contains("H.265") {
            names.insert("H.265", at: 0)
        }
        let hdr10Offered = hdrEnabled && hdrDisplaySupported
            && (hevcSupported || (pref == 3 && av1Supported))
        return (names, hdr10Offered)
    }

    /// Round-30: the fastest frame rate this display can
    /// actually show — the engine clamps to it at launch.
    static var displayMaxFps: Int {
        return max(UIScreen.main.maximumFramesPerSecond, 1)
    }

    static func effectiveFps(stored: Int) -> Int {
        return min(max(stored, 1), displayMaxFps)
    }

    /// "AV1 (unsupported here)" — never claim a codec the
    /// engine will silently replace with HEVC/H.264.
    /// Round-31: HDR is the other silent replacement — with
    /// HDR on, the stream config adds HEVC (and Main10)
    /// whatever codec was forced, so a forced H.264 does
    /// not stay H.264. Disclose that here instead of
    /// summarising the stored pref as if it were the
    /// negotiated codec.
    static func codecSummary(pref: UInt32, hdrEnabled: Bool = false,
                             width: Int = 0, height: Int = 0) -> String {
        // Round-32: negotiation-accurate. The old summary
        // named one codec as if it would run ("H.265
        // (HDR)", "AV1 (HDR)") — the config offers a set
        // and the PC picks, Main10 needs an HDR10 display
        // and a decodable path, and H.265 needs HEVC
        // decode. Name what is offered, and say when HDR
        // cannot actually be offered.
        let offered = offeredFormats(pref: pref,
                                     hdrEnabled: hdrEnabled,
                                     width: width, height: height)
        var summary = codecName(pref) + ": "
            + offered.names.joined(separator: "/")
        if offered.names.count > 1 {
            summary += " (PC picks)"
        }
        if pref == 3, !av1Supported {
            summary += " · AV1 unsupported"
        }
        if pref == 2, !hevcSupported {
            summary += " · H.265 unsupported"
        }
        if hdrEnabled {
            if offered.hdr10Offered {
                summary += " · HDR10 offered"
            } else if !hdrDisplaySupported {
                summary += " · HDR unavailable here"
            } else {
                summary += " · HDR unavailable here"
            }
        }
        return summary
    }

    /// "120 fps (60 on this display)" when clamped.
    static func fpsSummary(stored: Int) -> String {
        let effective = effectiveFps(stored: stored)
        return effective == stored ? "\(stored) fps"
            : "\(stored) fps (\(effective) on this display)"
    }

    /// Review-14 B-F6/F7: returns confirmed success. The old
    /// Void save posted failure only for a missing record and
    /// callers (panel Apply) restarted on unconfirmed writes.
    @discardableResult
    static func save(width: Int? = nil, height: Int? = nil, fps: Int? = nil,
                     bitrateKbps: Int? = nil, codec: UInt32? = nil,
                     audioChannels: Int? = nil, onscreenControls: Int? = nil,
                     statsOverlay: Bool? = nil, optimizeGames: Bool? = nil,
                     multiController: Bool? = nil, swapABXYButtons: Bool? = nil,
                     audioOnPC: Bool? = nil, useFramePacing: Bool? = nil,
                     enableHdr: Bool? = nil, btMouseSupport: Bool? = nil,
                     absoluteTouchMode: Bool? = nil) -> Bool {
        saveLock.lock()
        defer { saveLock.unlock() }
        guard let cur = current() else {
            NSLog("GPSettingsStore.save: no settings record; save dropped")
            NotificationCenter.default.post(name: saveFailedNotification, object: nil)
            return false
        }
        let wantWidth = width ?? cur.width?.intValue ?? 1920
        let wantHeight = height ?? cur.height?.intValue ?? 1080
        let wantFps = fps ?? cur.framerate?.intValue ?? 60
        let wantBitrate = bitrateKbps ?? cur.bitrate?.intValue ?? 20000
        let wantAudio = audioChannels ?? cur.audioConfig?.intValue ?? 2
        let wantOsc = onscreenControls ?? cur.onscreenControls?.intValue ?? 1
        let wantCodec = codec ?? codecPref(of: cur)
        let persisted = DataManager().saveSettings(
            withBitrate: wantBitrate,
            framerate: wantFps,
            height: wantHeight,
            width: wantWidth,
            audioConfig: wantAudio,
            onscreenControls: wantOsc,
            optimizeGames: optimizeGames ?? cur.optimizeGames,
            multiController: multiController ?? cur.multiController,
            swapABXYButtons: swapABXYButtons ?? cur.swapABXYButtons,
            audioOnPC: audioOnPC ?? cur.playAudioOnPC,
            preferredCodec: wantCodec,
            useFramePacing: useFramePacing ?? cur.useFramePacing,
            enableHdr: enableHdr ?? cur.enableHdr,
            btMouseSupport: btMouseSupport ?? cur.btMouseSupport,
            absoluteTouchMode: absoluteTouchMode ?? cur.absoluteTouchMode,
            statsOverlay: statsOverlay ?? cur.statsOverlay)
        // Read-back verify, allowing DataManager's documented
        // clamps (size pair, bitrate/fps ranges, audio steps).
        guard persisted, let after = current() else {
            NotificationCenter.default.post(name: saveFailedNotification, object: nil)
            return false
        }
        let sizeOk = (320...7680).contains(wantWidth) && (240...4320).contains(wantHeight)
        let expectWidth = sizeOk ? wantWidth : 1920
        let expectHeight = sizeOk ? wantHeight : 1080
        let expectBitrate = wantBitrate <= 0 ? 20000 : min(max(wantBitrate, 1000), 200000)
        let expectFps = wantFps <= 0 ? 60 : min(max(wantFps, 1), 240)
        // Round-31: codec and audio were written but never
        // verified — a save that dropped either still
        // reported success (and Apply restarted on it).
        // Expectations mirror DataManager's save clamps:
        // codec > 3 stores as Auto, audio steps to 8/6/2.
        let expectCodec: UInt32 = wantCodec > 3 ? 0 : wantCodec
        let expectAudio = wantAudio >= 8 ? 8 : (wantAudio >= 6 ? 6 : 2)
        let verified = after.width?.intValue == expectWidth
            && after.height?.intValue == expectHeight
            && after.bitrate?.intValue == expectBitrate
            && after.framerate?.intValue == expectFps
            && codecPref(of: after) == expectCodec
            && after.audioConfig?.intValue == expectAudio
            && (statsOverlay == nil || after.statsOverlay == statsOverlay)
            && (optimizeGames == nil || after.optimizeGames == optimizeGames)
            && (onscreenControls == nil
                || after.onscreenControls?.intValue == ((0...3).contains(wantOsc) ? wantOsc : 1))
            && (multiController == nil || after.multiController == multiController)
            && (swapABXYButtons == nil || after.swapABXYButtons == swapABXYButtons)
            && (audioOnPC == nil || after.playAudioOnPC == audioOnPC)
            && (useFramePacing == nil || after.useFramePacing == useFramePacing)
            && (enableHdr == nil || after.enableHdr == enableHdr)
            && (btMouseSupport == nil || after.btMouseSupport == btMouseSupport)
            && (absoluteTouchMode == nil || after.absoluteTouchMode == absoluteTouchMode)
        NotificationCenter.default.post(
            name: verified ? savedNotification : saveFailedNotification, object: nil)
        return verified
    }

    struct Preset {
        let title: String
        let detail: String
        let width: Int
        let height: Int
        let fps: Int
        let bitrateKbps: Int
        let codec: UInt32
    }

    static let presets: [Preset] = [
        Preset(title: "Home Wi-Fi", detail: "1080p HQ · 60 fps · 20 Mb/s · Auto codec",
               width: 1920, height: 1080, fps: 60, bitrateKbps: 20000, codec: 0),
        // B-38: every preset applies codec 0 (Auto), so every
        // detail string discloses it — not just Home Wi-Fi's.
        Preset(title: "Mobile data saver", detail: "720p · 30 fps · 8 Mb/s · Auto codec",
               width: 1280, height: 720, fps: 30, bitrateKbps: 8000, codec: 0),
        Preset(title: "Cloud — best quality", detail: "1080p HQ · 60 fps · 25 Mb/s · Auto codec",
               width: 1920, height: 1080, fps: 60, bitrateKbps: 25000, codec: 0),
    ]

    static func activePresetIndex() -> Int? {
        guard let cur = current() else { return nil }
        for (index, preset) in presets.enumerated() {
            if cur.width?.intValue == preset.width && cur.height?.intValue == preset.height
                && cur.framerate?.intValue == preset.fps && cur.bitrate?.intValue == preset.bitrateKbps
                && codecPref(of: cur) == preset.codec {
                return index
            }
        }
        return nil
    }

    static func applyPreset(_ index: Int) {
        let preset = presets[index]
        save(width: preset.width, height: preset.height, fps: preset.fps,
             bitrateKbps: preset.bitrateKbps, codec: preset.codec)
    }

    /// v2.11: the stream display aspect mode — GPDisplayMode raw
    /// values (Fit 0, Fill 1, Stretch 2, 16:9 3, 4:3 4, 21:9 5).
    /// There is no engine setting for this: it only steers the
    /// display layer's geometry math on this device, so it lives in
    /// UserDefaults alongside GPOscPreviousLevel, with this store as
    /// the one place that reads and writes it. The stream screen
    /// reads the same key ("GPDisplayAspectMode") when a stream
    /// connects, and the in-stream menu writes it here.
    static var displayAspectMode: Int {
        // Review-3 B8: clamp on read to the known mode range.
        get { min(max(UserDefaults.standard.integer(forKey: "GPDisplayAspectMode"), 0), 5) }
        set { UserDefaults.standard.set(min(max(newValue, 0), 5), forKey: "GPDisplayAspectMode") }
    }

    /// v2.18: the on-screen controller layout — 0 = PS5 (the
    /// arrangement GameParks has always shipped), 1 = Xbox (left
    /// stick high, D-pad below it). Device-only like the aspect
    /// mode: it only steers the on-screen controls on this device,
    /// so it lives in UserDefaults alongside GPDisplayAspectMode,
    /// with this store as the one place that reads and writes it.
    /// The stream view reads the same key ("GPControllerLayout")
    /// when a stream connects; the in-stream menu and Settings →
    /// Controls both write it here.
    static var controllerLayout: Int {
        get { min(max(UserDefaults.standard.integer(forKey: "GPControllerLayout"), 0), 1) }
        set { UserDefaults.standard.set(min(max(newValue, 0), 1), forKey: "GPControllerLayout") }
    }

    /// v2.59: on-screen controller opacity, percent 20-100.
    /// 70 is the look GameParks has always shipped (the frosted
    /// artwork is translucent by design, so layer opacity alone
    /// cannot strengthen it past 70 — above 70 the controls
    /// composite a second copy of the artwork underneath to
    /// genuinely strengthen it; below 70 they fade). Default 70
    /// so existing users see no change until they move it.
    static var controllerOpacityPercent: Double {
        get {
            guard UserDefaults.standard.object(forKey: "GPControllerOpacity") != nil else { return 70 }
            return min(max(UserDefaults.standard.double(forKey: "GPControllerOpacity"), 20), 100)
        }
        set { UserDefaults.standard.set(min(max(newValue, 20), 100), forKey: "GPControllerOpacity") }
    }

    /// v2.59: on-screen controller size, percent 70-130.
    /// 100 is the shipped layout exactly.
    static var controllerSizePercent: Double {
        get {
            guard UserDefaults.standard.object(forKey: "GPControllerSize") != nil else { return 100 }
            return min(max(UserDefaults.standard.double(forKey: "GPControllerSize"), 70), 130)
        }
        set { UserDefaults.standard.set(min(max(newValue, 70), 130), forKey: "GPControllerSize") }
    }

    /// Safe-B: stick dead zone, percent 0-30. 10 is the
    /// on-screen sticks' shipped per-axis dead zone, so
    /// the default changes nothing there. Physical pads
    /// shipped with no dead zone: they adopt this value
    /// only once the user actually moves the slider (the
    /// key's presence is the opt-in; ControllerSupport
    /// reads the same key), never by default.
    static var controllerDeadZonePercent: Double {
        get {
            guard UserDefaults.standard.object(
                forKey: "GPControllerDeadZone") != nil else { return 10 }
            return min(max(UserDefaults.standard.double(
                forKey: "GPControllerDeadZone"), 0), 30)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 0), 30),
                                      forKey: "GPControllerDeadZone")
        }
    }

    /// Safe-B: stick sensitivity, percent 50-150.
    /// 100 is the shipped response exactly, on-screen
    /// and physical alike.
    static var controllerSensitivityPercent: Double {
        get {
            guard UserDefaults.standard.object(
                forKey: "GPControllerSensitivity") != nil else { return 100 }
            return min(max(UserDefaults.standard.double(
                forKey: "GPControllerSensitivity"), 50), 150)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 50), 150),
                                      forKey: "GPControllerSensitivity")
        }
    }

    /// Safe-B: vibration intensity, percent 0-100.
    /// 100 is the shipped pad-rumble strength. The phone
    /// itself never vibrated for on-screen play, so phone
    /// rumble is opt-in the same way as the physical-pad
    /// dead zone: moving this slider turns it on at the
    /// chosen strength, 0 turns vibration off.
    static var vibrationIntensityPercent: Double {
        get {
            guard UserDefaults.standard.object(
                forKey: "GPVibrationIntensity") != nil else { return 100 }
            return min(max(UserDefaults.standard.double(
                forKey: "GPVibrationIntensity"), 0), 100)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 0), 100),
                                      forKey: "GPVibrationIntensity")
        }
    }

    /// Audit R-19: the opt-in sliders (dead zone,
    /// sensitivity, vibration) were one-way — once moved,
    /// the key's presence kept the feature on with no way
    /// back to shipped behaviour. Removing the keys is
    /// the opt-out; every reader treats absence as
    /// shipped exactly.
    static func resetStickAndVibrationToDefaults() {
        for key in ["GPControllerDeadZone",
                    "GPControllerSensitivity",
                    "GPVibrationIntensity"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static var stickOrVibrationCustomised: Bool {
        ["GPControllerDeadZone", "GPControllerSensitivity",
         "GPVibrationIntensity"].contains {
            UserDefaults.standard.object(forKey: $0) != nil
        }
    }

    /// v2.60: which keyboard opens over the stream —
    /// 0 = phone keyboard, 1 = full PC keyboard. The stream
    /// view reads the same key ("GPKeyboardMode") and the
    /// keyboard's own toolbar toggle writes it too.
    static var keyboardMode: Int {
        get { min(max(UserDefaults.standard.integer(forKey: "GPKeyboardMode"), 0), 1) }
        set { UserDefaults.standard.set(min(max(newValue, 0), 1), forKey: "GPKeyboardMode") }
    }

    /// v2.59: the top stream buttons (menu / keyboard / End
    /// Stream) hidden behind the arrow tab. Persisted so the
    /// choice survives streams; the arrow itself always shows.
    static var topButtonsHidden: Bool {
        get { UserDefaults.standard.bool(forKey: "GPTopButtonsHidden") }
        set { UserDefaults.standard.set(newValue, forKey: "GPTopButtonsHidden") }
    }

    /// A-18: the explicit row shown when there is no settings record.
    static func settingsUnavailableView() -> UIView {
        let view = GPMessageView()
        view.configure(title: "Settings unavailable — restart the app",
                       message: "Your stream settings couldn't be loaded, so changes can't be saved right now. Restarting the app should bring them back.",
                       actionTitle: nil)
        return view
    }
}

/// Per-host settings bundles (v2.60 group C): bitrate,
/// resolution, frame rate, controller layout, touch mode,
/// controller opacity/size and Optimize, remembered per
/// PC and applied when the user switches to it.
///
/// The bundle is applied INTO the one global settings
/// record (that is what the stream configuration is built
/// from), and the active host's key is remembered
/// alongside. Edits made while a host's profile is active
/// are captured by snapshotting the globals back into
/// that profile at the next switch — so every edit route
/// (Settings, the stream panel, presets) is captured
/// without hooking each writer. First switch to a host
/// seeds its profile from the current globals and
/// changes nothing; switching back restores its bundle.
///
/// Seeding/migrations are untouched: this only reads and
/// writes through GPSettingsStore.save and the device
/// preferences, exactly like the Settings screens.
/// Audit R-03/D-02: the switch hook is centralised in
/// GPSessionController's selection path (every route that
/// changes the effective host — explicit taps, fallback
/// activation, launch restore, removal replacement,
/// pairing, shortcut, add-by-address — goes through it),
/// so the active profile can no longer diverge from the
/// selected host.
enum GPHostProfiles {
    /// Audit D-08: profile read-modify-write + globals
    /// apply are one critical section.
    private static let lock = NSRecursiveLock()
    private static let storeKey = "GPHostProfilesV1"
    private static let activeKeyKey = "GPHostProfileActiveKeyV1"

    /// The host key whose bundle the globals currently
    /// hold, or nil before the first switch.
    static var activeProfileKey: String? {
        let key = UserDefaults.standard.string(forKey: activeKeyKey)
        return (key?.isEmpty ?? true) ? nil : key
    }

    /// D-04: per-entry/per-field decode, and writers
    /// merge into the raw store — one mistyped bundle or
    /// field must not void and then overwrite every PC's
    /// profile.
    private static func rawStore() -> [String: Any] {
        GPPersistedValue.rawDictionary(forKey: storeKey)
    }

    private static func decoded(
        _ raw: [String: Any]) -> [String: [String: Double]] {
        var result: [String: [String: Double]] = [:]
        for (key, value) in raw {
            guard let fields = value as? [String: Any] else { continue }
            var bundle: [String: Double] = [:]
            for (field, fieldValue) in fields {
                if let parsed = GPPersistedValue.number(fieldValue) {
                    bundle[field] = parsed
                }
            }
            result[key] = bundle
        }
        return result
    }

    private static func writeRawStore(_ raw: [String: Any]) {
        GPPersistedValue.quarantineIfMalformed(
            forKey: storeKey, expectingDictionary: true)
        UserDefaults.standard.set(raw, forKey: storeKey)
    }

    /// Merge a bundle into a raw entry, preserving any
    /// unknown/mistyped fields already stored there.
    private static func mergedRawEntry(
        _ existing: Any?, bundle: [String: Double]) -> [String: Any] {
        var entry = (existing as? [String: Any]) ?? [:]
        for (field, value) in bundle {
            entry[field] = value
        }
        return entry
    }

    /// The current globals as a bundle. Falls back to the
    /// shipped defaults for any field a missing settings
    /// record cannot supply (the A-18 state), so seeding
    /// still records a complete bundle.
    /// Audit D-25: the bundle covers the whole stream/
    /// control setup, not just size/bitrate/layout —
    /// codec, audio, controls level, aspect, keyboard,
    /// top-buttons and stick/vibration feel travel with
    /// the PC too. The opt-in sliders store -1 when
    /// unset so applying restores "never moved" exactly
    /// (key absence), never opts a PC in by switching.
    private static func currentBundle() -> [String: Double] {
        let cur = GPSettingsStore.current()
        let defaults = UserDefaults.standard
        func optIn(_ key: String) -> Double {
            defaults.object(forKey: key) == nil
                ? -1 : defaults.double(forKey: key)
        }
        return [
            "width": Double(cur?.width?.intValue ?? 1920),
            "height": Double(cur?.height?.intValue ?? 1080),
            "fps": Double(cur?.framerate?.intValue ?? 60),
            "bitrateKbps": Double(cur?.bitrate?.intValue ?? 20000),
            "layout": Double(GPSettingsStore.controllerLayout),
            "touchAbsolute": (cur?.absoluteTouchMode ?? false) ? 1 : 0,
            "opacity": GPSettingsStore.controllerOpacityPercent,
            "size": GPSettingsStore.controllerSizePercent,
            "optimize": (cur?.optimizeGames ?? true) ? 1 : 0,
            "codec": Double(cur.map {
                GPSettingsStore.codecPref(of: $0) } ?? 0),
            "audioChannels": Double(cur?.audioConfig?.intValue ?? 2),
            "oscLevel": Double(cur?.onscreenControls?.intValue ?? 1),
            // Audit IN-23: the rest of the controls bundle.
            // Positions stay global/per-game (they are not
            // per-PC), documented in the audit notes.
            "swapABXY": (cur?.swapABXYButtons ?? false) ? 1 : 0,
            "multiController": (cur?.multiController ?? false) ? 1 : 0,
            "aspect": Double(GPSettingsStore.displayAspectMode),
            "keyboard": Double(GPSettingsStore.keyboardMode),
            "keyboardMode": Double(GPSettingsStore.keyboardMode),
            "topButtonsHidden": GPSettingsStore.topButtonsHidden ? 1 : 0,
            "deadZone": optIn("GPControllerDeadZone"),
            "sensitivity": optIn("GPControllerSensitivity"),
            "vibration": optIn("GPVibrationIntensity"),
        ]
    }

    /// Audit D-25: global control positions are part of
    /// the profile too (nested raw field; the Double
    /// bundle cannot hold them).
    private static func currentPositions()
        -> [String: [String: [Double]]] {
        var rawPositions: [String: Any] = [:]
        for bucket in GPPerGameSettings.positionBuckets {
            if let stored = UserDefaults.standard.dictionary(
                forKey: "GPControllerPositions.v1." + bucket) {
                rawPositions[bucket] = stored
            }
        }
        return GPPerGameSettings.validatedPositions(rawPositions)
            ?? [:]
    }

    /// Merge a bundle AND the current positions into a
    /// raw entry (snapshot/seed paths).
    private static func mergedRawEntryWithPositions(
        _ existing: Any?, bundle: [String: Double]) -> [String: Any] {
        var entry = mergedRawEntry(existing, bundle: bundle)
        entry["positions"] = currentPositions()
        return entry
    }

    /// Apply a bundle to the globals, clamped to the same
    /// ranges the Settings controls offer. Returns false
    /// only when the settings record itself is missing —
    /// then nothing is applied, device preferences
    /// included, so the globals still wholly belong to
    /// the previously active profile and the next switch
    /// can retry without cross-contaminating either.
    @discardableResult
    private static func applyBundle(_ bundle: [String: Double]) -> Bool {
        func intField(_ name: String, _ fallback: Int,
                      _ range: ClosedRange<Int>) -> Int {
            guard let value = bundle[name], value.isFinite
            else { return fallback }
            // Clamp as Double first: Int(1e30) traps, and
            // the store is user defaults, not trusted.
            let clamped = min(max(value.rounded(),
                                  Double(range.lowerBound)),
                              Double(range.upperBound))
            return Int(clamped)
        }
        // Audit R-25/D-11: validate the whole bundle
        // before touching anything, and apply the
        // defaults-side fields only after the settings
        // record save confirms — a failed/partial apply
        // must not leave half of one PC's profile in the
        // globals to be snapshotted into another's.
        // Fields absent from an older bundle keep the
        // current global (partial bundles stay partial,
        // they do not reset the rest to defaults) —
        // including IN-23's swap/multi, passed as nil.
        let cur = GPSettingsStore.current()
        func optField(_ name: String, _ range: ClosedRange<Int>)
            -> Int? {
            guard bundle[name] != nil else { return nil }
            return intField(name, range.lowerBound, range)
        }
        let saved = GPSettingsStore.save(
            width: optField("width", 320...7680)
                ?? cur?.width?.intValue ?? 1920,
            height: optField("height", 240...4320)
                ?? cur?.height?.intValue ?? 1080,
            fps: optField("fps", 1...240)
                ?? cur?.framerate?.intValue ?? 60,
            bitrateKbps: optField("bitrateKbps", 1000...200000)
                ?? cur?.bitrate?.intValue ?? 20000,
            codec: optField("codec", 0...3).map { UInt32($0) },
            audioChannels: optField("audioChannels", 2...8),
            onscreenControls: optField("oscLevel", 0...3),
            optimizeGames: bundle["optimize"].map { $0 != 0 },
            multiController: bundle["multiController"].map { $0 != 0 },
            swapABXYButtons: bundle["swapABXY"].map { $0 != 0 },
            absoluteTouchMode: bundle["touchAbsolute"].map { $0 != 0 })
        guard saved else { return false }
        if bundle["layout"] != nil {
            GPSettingsStore.controllerLayout =
                intField("layout", GPSettingsStore.controllerLayout, 0...1)
        }
        if let opacity = bundle["opacity"], opacity.isFinite {
            GPSettingsStore.controllerOpacityPercent = opacity
        }
        if let size = bundle["size"], size.isFinite {
            GPSettingsStore.controllerSizePercent = size
        }
        if bundle["aspect"] != nil {
            GPSettingsStore.displayAspectMode =
                intField("aspect", GPSettingsStore.displayAspectMode, 0...5)
        }
        if bundle["keyboard"] != nil {
            GPSettingsStore.keyboardMode =
                intField("keyboard", GPSettingsStore.keyboardMode, 0...1)
        } else if bundle["keyboardMode"] != nil {
            // Audit IN-23 spelling, older IN bundles.
            GPSettingsStore.keyboardMode =
                intField("keyboardMode", GPSettingsStore.keyboardMode, 0...1)
        }
        if let hidden = bundle["topButtonsHidden"], hidden.isFinite {
            GPSettingsStore.topButtonsHidden = hidden != 0
        }
        // Opt-in sliders: -1 restores key absence.
        func applyOptIn(_ field: String, _ key: String,
                        _ range: ClosedRange<Double>) {
            guard let value = bundle[field], value.isFinite
            else { return }
            if value < 0 {
                UserDefaults.standard.removeObject(forKey: key)
            } else {
                UserDefaults.standard.set(
                    min(max(value, range.lowerBound), range.upperBound),
                    forKey: key)
            }
        }
        applyOptIn("deadZone", "GPControllerDeadZone", 0...30)
        applyOptIn("sensitivity", "GPControllerSensitivity", 50...150)
        applyOptIn("vibration", "GPVibrationIntensity", 0...100)
        return true
    }

    /// Audit D-25: apply a bundle's stored positions
    /// (only when the bundle carries the field; older
    /// bundles leave positions as they are).
    private static func applyPositions(fromRawEntry raw: Any?) {
        guard let entry = raw as? [String: Any],
              let stored = entry["positions"] else { return }
        let positions = GPPerGameSettings.validatedPositions(stored)
            ?? [:]
        for bucket in GPPerGameSettings.positionBuckets {
            let key = "GPControllerPositions.v1." + bucket
            if let groups = positions[bucket], !groups.isEmpty {
                UserDefaults.standard.set(groups, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// Audit D-11: bound the profile store. Entries
    /// beyond the cap that decode to usable bundles are
    /// dropped oldest-key-first (deterministic); the
    /// profile being switched to and the active one are
    /// never dropped, and mistyped entries are preserved
    /// (D-04) rather than evicted by the cap.
    private static func cappedRawStore(
        _ raw: [String: Any], keeping newKey: String)
        -> [String: Any] {
        let cap = 32
        guard raw.count > cap else { return raw }
        var result = raw
        let protected: Set<String> = [newKey, activeProfileKey ?? ""]
        for key in raw.keys.sorted() where result.count > cap {
            if protected.contains(key) { continue }
            if raw[key] is [String: Any] {
                result.removeValue(forKey: key)
            }
        }
        return result
    }

    /// The one switch hook, called from
    /// GPSessionController's selection path for every
    /// route that changes (or re-affirms) the effective
    /// host. `previous` is the host selected before the
    /// change, when known: on the first switch ever, the
    /// current globals are that host's settings and are
    /// snapshotted to it before the new host's bundle is
    /// applied or seeded. Re-affirming the same host
    /// reconciles a diverged active profile (launch
    /// restore after a pre-fix divergence) and otherwise
    /// changes nothing.
    static func switchTo(host: TemporaryHost, previous: TemporaryHost?) {
        lock.lock(); defer { lock.unlock() }
        // No settings record (the A-18 state): the globals
        // cannot be read or written, so snapshotting or
        // seeding now would overwrite a real bundle with
        // shipped defaults. Leave profiles untouched; the
        // next selection/activation retries.
        guard GPSettingsStore.current() != nil else { return }
        let newKey = gpHostProfileKey(host)
        var raw = rawStore()
        let all = decoded(raw)
        let active = activeProfileKey

        // Snapshot the globals into the profile they
        // currently belong to (the active one, else the
        // previously selected host on the first switch).
        let snapshotKey = active
            ?? previous.map { gpHostProfileKey($0) }
        if let snapshotKey = snapshotKey, snapshotKey != newKey {
            raw[snapshotKey] = mergedRawEntryWithPositions(
                raw[snapshotKey], bundle: currentBundle())
        }

        let knownFields: Set<String> = [
            "width", "height", "fps", "bitrateKbps", "layout",
            "touchAbsolute", "opacity", "size", "optimize",
            "codec", "audioChannels", "oscLevel", "aspect",
            "keyboard", "keyboardMode", "swapABXY",
            "multiController", "topButtonsHidden", "deadZone",
            "sensitivity", "vibration"]
        func usable(_ bundle: [String: Double]?) -> [String: Double]? {
            guard let bundle = bundle,
                  !knownFields.isDisjoint(with: bundle.keys)
            else { return nil }
            return bundle
        }

        if active == newKey, usable(all[newKey]) != nil {
            // Already on this host's profile; the snapshot
            // above (skipped for the same key) and the
            // globals already agree. No write: this runs
            // on every activation re-affirming the host.
            return
        }

        // Claim a profile stored under a UUID-less alias
        // form (the host gained a UUID since), migrating
        // the raw entry onto the current key.
        var bundle = usable(all[newKey])
        if bundle == nil {
            for alias in gpHostProfileAliasKeys(host) where alias != newKey {
                if let found = usable(all[alias]) {
                    bundle = found
                    raw[newKey] = raw[alias]
                    raw.removeValue(forKey: alias)
                    break
                }
            }
        }

        if let bundle = bundle {
            // Keep the stored entry (incl. positions)
            // exactly; only the snapshot above changed.
            writeRawStore(cappedRawStore(raw, keeping: newKey))
            // Only mark the profile active once its bundle
            // actually landed; a missing settings record
            // keeps the old active key so the next switch
            // retries instead of snapshotting globals that
            // were never this host's into its profile.
            if applyBundle(bundle) {
                applyPositions(fromRawEntry: raw[newKey])
                UserDefaults.standard.set(newKey, forKey: activeKeyKey)
            }
        } else {
            // First switch to this host: seed from the
            // current globals, change nothing.
            raw[newKey] = mergedRawEntryWithPositions(
                raw[newKey], bundle: currentBundle())
            writeRawStore(cappedRawStore(raw, keeping: newKey))
            UserDefaults.standard.set(newKey, forKey: activeKeyKey)
        }
    }

    /// Audit D-02: the active profile's host is being
    /// removed. Snapshot the globals into its bundle
    /// (they are its settings), then clear the active
    /// key so a later switch cannot snapshot another
    /// PC's globals into the removed PC's profile. The
    /// bundle itself is kept, like the other per-host
    /// state, so re-adding the PC restores it.
    static func snapshotAndClearActiveIfRemoved(
        host: TemporaryHost) {
        lock.lock(); defer { lock.unlock() }
        guard let active = activeProfileKey,
              active == gpHostProfileKey(host)
                || gpHostProfileAliasKeys(host).contains(active)
        else { return }
        if GPSettingsStore.current() != nil {
            var raw = rawStore()
            raw[active] = mergedRawEntryWithPositions(
                raw[active], bundle: currentBundle())
            writeRawStore(raw)
        }
        UserDefaults.standard.removeObject(forKey: activeKeyKey)
    }

    /// Audit R-08: merge fields into one host's stored
    /// bundle without touching the globals or the active
    /// profile (diagnostics Apply for a PC that is not
    /// the current one). Seeds the rest of the bundle
    /// from the current globals only when the host has
    /// no usable bundle yet, so a later switch does not
    /// apply a three-field bundle's defaults.
    static func updateBundle(host: TemporaryHost,
                             fields: [String: Double]) {
        lock.lock(); defer { lock.unlock() }
        let key = gpHostProfileKey(host)
        var raw = rawStore()
        let existing = decoded(raw)[key]
        let knownFields: Set<String> = [
            "width", "height", "fps", "bitrateKbps", "layout",
            "touchAbsolute", "opacity", "size", "optimize",
            "codec", "audioChannels", "oscLevel", "aspect",
            "keyboard", "keyboardMode", "swapABXY",
            "multiController", "topButtonsHidden", "deadZone",
            "sensitivity", "vibration"]
        var bundle = (existing != nil
            && !knownFields.isDisjoint(with: existing!.keys))
            ? existing! : currentBundle()
        for (field, value) in fields { bundle[field] = value }
        raw[key] = mergedRawEntry(raw[key], bundle: bundle)
        writeRawStore(raw)
    }

    /// Audit D-07: explicit PC removal forgets its
    /// profile bundle too (the removal copy promises
    /// the PC is forgotten on this phone).
    static func removeProfile(host: TemporaryHost) {
        lock.lock(); defer { lock.unlock() }
        var raw = rawStore()
        raw.removeValue(forKey: gpHostProfileKey(host))
        for alias in gpHostProfileAliasKeys(host) {
            raw.removeValue(forKey: alias)
        }
        writeRawStore(raw)
        if let active = activeProfileKey,
           active == gpHostProfileKey(host)
            || gpHostProfileAliasKeys(host).contains(active) {
            UserDefaults.standard.removeObject(forKey: activeKeyKey)
        }
    }

    /// Settings note: which PC's profile the globals hold.
    /// Nil before the first switch (no profile yet).
    static func activeProfileHostName(in hosts: [TemporaryHost]) -> String? {
        guard let active = activeProfileKey else { return nil }
        if let host = hosts.first(where: {
            gpHostProfileKey($0) == active
                || gpHostProfileAliasKeys($0).contains(active)
        }) {
            return host.gpDisplayName()
        }
        return "another PC"
    }
}

/// The Objective-C bridge for group C (GPSessionController
/// and StreamFrameViewController): per-game override
/// lookup at stream build, power-app detection, and the
/// Connecting screen for a power-app launch.
@objc(GPGroupCBridge)
final class GPGroupCBridge: NSObject {
    /// The per-game override as a dictionary of NSNumbers
    /// (width/height/fps/bitrateKbps/layout, only the
    /// fields set), or nil for no override. Also publishes
    /// the transient active-stream keys: the app key the
    /// panel edits, and the layout override (removed when
    /// the game has none, so the global layout rules).
    @objc static func perGameOverride(host: TemporaryHost,
                                      app: TemporaryApp) -> NSDictionary? {
        let defaults = UserDefaults.standard
        guard let override = GPPerGameSettings.override(host: host, app: app)
        else {
            defaults.removeObject(forKey: GPPerGameSettings.activeAppKeyKey)
            defaults.removeObject(forKey: GPPerGameSettings.activeLayoutKey)
            defaults.removeObject(forKey: GPPerGameSettings.activeOpacityKey)
            defaults.removeObject(forKey: GPPerGameSettings.activeSizeKey)
            defaults.removeObject(forKey: GPPerGameSettings.activePositionsKey)
            defaults.removeObject(forKey: GPPerGameSettings.activeOscLevelKey)
            defaults.removeObject(forKey: GPPerGameSettings.activeTouchAbsoluteKey)
            return nil
        }
        defaults.set(GPCatalog.appKey(host: host, app: app),
                     forKey: GPPerGameSettings.activeAppKeyKey)
        if let layout = override.layout {
            defaults.set(layout, forKey: GPPerGameSettings.activeLayoutKey)
        } else {
            defaults.removeObject(forKey: GPPerGameSettings.activeLayoutKey)
        }
        // Safe-B: per-game touch controls for this stream
        // only; absent fields clear their key so the
        // global opacity/size/positions rule (fallback).
        if let opacity = override.opacityPercent {
            defaults.set(opacity, forKey: GPPerGameSettings.activeOpacityKey)
        } else {
            defaults.removeObject(forKey: GPPerGameSettings.activeOpacityKey)
        }
        if let size = override.sizePercent {
            defaults.set(size, forKey: GPPerGameSettings.activeSizeKey)
        } else {
            defaults.removeObject(forKey: GPPerGameSettings.activeSizeKey)
        }
        if let touch = override.touchAbsolute {
            defaults.set(touch, forKey: GPPerGameSettings.activeTouchKey)
        } else {
            defaults.removeObject(forKey: GPPerGameSettings.activeTouchKey)
        }
        if let positions = override.positions, override.hasPositions {
            defaults.set(positions,
                         forKey: GPPerGameSettings.activePositionsKey)
        } else {
            defaults.removeObject(forKey: GPPerGameSettings.activePositionsKey)
        }
        // Audit IN-23: per-game level/touch for this stream.
        if let oscLevel = override.oscLevel {
            defaults.set(oscLevel, forKey: GPPerGameSettings.activeOscLevelKey)
        } else {
            defaults.removeObject(forKey: GPPerGameSettings.activeOscLevelKey)
        }
        if let touchAbsolute = override.touchAbsolute {
            defaults.set(touchAbsolute,
                         forKey: GPPerGameSettings.activeTouchAbsoluteKey)
        } else {
            defaults.removeObject(forKey: GPPerGameSettings.activeTouchAbsoluteKey)
        }
        var result: [String: NSNumber] = [:]
        if let width = override.width { result["width"] = NSNumber(value: width) }
        if let height = override.height { result["height"] = NSNumber(value: height) }
        if let fps = override.fps { result["fps"] = NSNumber(value: fps) }
        if let bitrate = override.bitrateKbps {
            result["bitrateKbps"] = NSNumber(value: bitrate)
        }
        if let layout = override.layout { result["layout"] = NSNumber(value: layout) }
        if let opacity = override.opacityPercent {
            result["opacityPercent"] = NSNumber(value: opacity)
        }
        if let size = override.sizePercent {
            result["sizePercent"] = NSNumber(value: size)
        }
        // Audit IN-23/IN-35: resolved per-game swap/multi
        // ride the same dictionary into streamConfig, so
        // the launch gamepad mask sees them too.
        if let swapABXY = override.swapABXY {
            result["swapABXY"] = NSNumber(value: swapABXY)
        }
        if let multiController = override.multiController {
            result["multiController"] = NSNumber(value: multiController)
        }
        if let touch = override.touchAbsolute {
            result["touchAbsolute"] = NSNumber(value: touch)
        }
        return result as NSDictionary
    }

    /// Power entries as parallel arrays for the stream
    /// panel's Power menu: kinds ("Sleep"/"Shut down"/
    /// "Restart") and the apps themselves.
    @objc static func powerAppKinds(host: TemporaryHost) -> [String] {
        GPPowerApps.powerApps(for: host).map { $0.kind.rawValue }
    }

    @objc static func powerApps(host: TemporaryHost) -> [TemporaryApp] {
        GPPowerApps.powerApps(for: host).map { $0.app }
    }

    /// Position-editor save: a per-game layout absorbs
    /// the choice (returns true), else the caller writes
    /// the global layout as before.
    @objc static func updateActivePerGameLayout(_ layout: Int) -> Bool {
        guard GPPerGameSettings.updateActiveStreamOverride(layout: layout)
        else { return false }
        UserDefaults.standard.set(
            layout, forKey: GPPerGameSettings.activeLayoutKey)
        return true
    }

    /// Audit R-03/D-02: the centralised host-profile
    /// switch, called by GPSessionController whenever the
    /// effective selected host changes or is re-affirmed
    /// (explicit selection, fallback activation, launch
    /// restore, removal replacement, add-by-address).
    /// Synchronous on the main queue: the bundle must be
    /// applied before any stream config is built from the
    /// globals, and GPSettingsStore posts UI notifications.
    @objc static func switchHostProfile(host: TemporaryHost,
                                        previous: TemporaryHost?) {
        if Thread.isMainThread {
            GPHostProfiles.switchTo(host: host, previous: previous)
        } else {
            DispatchQueue.main.sync {
                GPHostProfiles.switchTo(host: host, previous: previous)
            }
        }
    }

    /// Audit D-02: snapshot + clear the active profile
    /// when its host is removed (see GPHostProfiles).
    @objc static func hostProfileHostRemoved(host: TemporaryHost) {
        if Thread.isMainThread {
            GPHostProfiles.snapshotAndClearActiveIfRemoved(host: host)
        } else {
            DispatchQueue.main.sync {
                GPHostProfiles.snapshotAndClearActiveIfRemoved(host: host)
            }
        }
    }

    /// Audit D-07/D-15: per-app state lifecycle.
    /// Prefixes cover the host segment in both key
    /// formats; exact keys cover every alias spelling
    /// of the host's known apps.
    private static func statePrefixes(
        host: TemporaryHost) -> [String] {
        var segments: Set<String> = []
        if let uuid = host.uuid, !uuid.isEmpty {
            segments.insert(uuid)
        }
        for alias in gpHostProfileAliasKeys(host) {
            segments.insert(alias)
        }
        return segments.flatMap { ["v2|\($0)|", "\($0)|"] }
    }

    private static func exactStateKeys(
        host: TemporaryHost,
        apps: [TemporaryApp]) -> Set<String> {
        var keys: Set<String> = []
        for app in apps {
            keys.insert(GPCatalog.appKey(host: host, app: app))
            for alias in GPAppPrefs.keyAliases(host: host, app: app) {
                keys.insert(alias)
                keys.insert(GPAppPrefs.canonicalAppKey(alias))
            }
        }
        return keys
    }

    @objc static func cleanupRemovedHostState(host: TemporaryHost) {
        let apps = host.appList.compactMap { $0 as? TemporaryApp }
        let prefixes = statePrefixes(host: host)
        let exact = exactStateKeys(host: host, apps: apps)
        GPCatalog.removeFavouriteKeys(
            matchingPrefixes: prefixes, exactKeys: exact)
        GPGameCategories.removeAssignments(
            matchingPrefixes: prefixes, exactKeys: exact)
        GPPerGameSettings.removeAppKeys(
            matchingPrefixes: prefixes, exactKeys: exact)
        GPAppPrefs.removeAppKeys(
            matchingPrefixes: prefixes, exactKeys: exact)
        GPStats.shared.removeAppKeys(
            matchingPrefixes: prefixes, exactKeys: exact)
        GPHostProfiles.removeProfile(host: host)
    }

    @objc static func cleanupRemovedAppState(
        host: TemporaryHost, app: TemporaryApp) {
        // Departed app (complete list): its per-app
        // state goes with it. Stats history stays —
        // playtime is a record, not configuration.
        let exact = exactStateKeys(host: host, apps: [app])
        GPCatalog.removeFavouriteKeys(
            matchingPrefixes: [], exactKeys: exact)
        GPGameCategories.removeAssignments(
            matchingPrefixes: [], exactKeys: exact)
        GPPerGameSettings.removeAppKeys(
            matchingPrefixes: [], exactKeys: exact)
        GPAppPrefs.removeAppKeys(
            matchingPrefixes: [], exactKeys: exact)
    }

    @objc static func migrateRenamedAppState(
        host: TemporaryHost, app: TemporaryApp,
        oldName: String) {
        guard !oldName.isEmpty, oldName != (app.name ?? "")
        else { return }
        let newKey = GPCatalog.appKey(host: host, app: app)
        // Rebuild the old key: same host/id, old name.
        let oldApp = TemporaryApp()
        oldApp.id = app.id
        oldApp.name = oldName
        oldApp.host = host
        let oldKey = GPCatalog.appKey(host: host, app: oldApp)
        guard oldKey != newKey else { return }
        GPCatalog.migrateFavouriteKey(from: oldKey, to: newKey)
        GPGameCategories.migrateAssignmentKey(
            from: oldKey, to: newKey)
        GPPerGameSettings.migrateAppKey(from: oldKey, to: newKey)
        GPAppPrefs.migrateAppKey(from: oldKey, to: newKey)
        GPStats.shared.migrateAppKey(from: oldKey, to: newKey)
    }

    // Audit M8: box-art stand-down for streams.
    @objc static func suspendBoxArtForStream() {
        GPCatalog.suspendBoxArtForStream()
    }
    @objc static func resumeBoxArtAfterStream() {
        GPCatalog.resumeBoxArtAfterStream()
    }
    @objc static func shedBoxArtCache() {
        GPCatalog.shedBoxArtCache()
    }

    @objc static func isPowerCommandName(_ name: String) -> Bool {
        GPPowerApps.isPowerCommandName(name)
    }

    @objc static func connectingViewController(host: TemporaryHost,
                                               app: TemporaryApp) -> UIViewController {
        GPConnectingViewController(host: host, app: app)
    }
}

/// Safe-B: controller layout export/import. One JSON
/// snapshot of the global touch layout — positions
/// (every arrangement bucket), size, opacity, layout
/// and controls level. Export writes it to a file for
/// the share sheet; import validates the whole file
/// first and changes nothing until the user confirms
/// the summary, so a wrong or corrupt file can never
/// half-apply. Per-game touch controls are not part
/// of the snapshot (they belong to their games).
struct GPImportedControllerLayout {
    var layout: Int
    var level: Int
    var opacityPercent: Double
    var sizePercent: Double
    var positions: [String: [String: [Double]]]

    var summary: String {
        let layoutName = layout == 1 ? "Xbox" : "PS5"
        let levelName = ["Off", "Auto", "Simple", "Full"][level]
        let moved = positions.values.reduce(0) { $0 + $1.count }
        return "\(layoutName) layout · \(levelName) controls · "
            + "opacity \(Int(opacityPercent.rounded()))% · "
            + "size \(Int(sizePercent.rounded()))% · "
            + (moved == 0 ? "default positions"
               : "\(moved) moved control\(moved == 1 ? "" : "s")")
    }
}

struct GPLayoutImportFailure: Error {
    let message: String
}

enum GPControllerLayoutFile {
    static let formatName = "gameparks-controller-layout"
    static let formatVersion = 1
    private static let maxImportBytes = 256 * 1024

    static func exportData() -> Data? {
        var rawPositions: [String: Any] = [:]
        for bucket in GPPerGameSettings.positionBuckets {
            if let stored = UserDefaults.standard.dictionary(
                forKey: "GPControllerPositions.v1." + bucket) {
                rawPositions[bucket] = stored
            }
        }
        // Validated (and clamped to the editor's reach)
        // so an export always re-imports cleanly.
        let positions = GPPerGameSettings.validatedPositions(rawPositions)
            ?? [:]
        let level = GPSettingsStore.current()?.onscreenControls?.intValue
            ?? 3
        let snapshot: [String: Any] = [
            "format": formatName,
            "version": formatVersion,
            "layout": GPSettingsStore.controllerLayout,
            "level": min(max(level, 0), 3),
            "opacityPercent": GPSettingsStore.controllerOpacityPercent,
            "sizePercent": GPSettingsStore.controllerSizePercent,
            "positions": positions,
        ]
        return try? JSONSerialization.data(
            withJSONObject: snapshot,
            options: [.prettyPrinted, .sortedKeys])
    }

    static func parse(
        _ data: Data) -> Result<GPImportedControllerLayout,
                                 GPLayoutImportFailure> {
        func fail(_ message: String)
            -> Result<GPImportedControllerLayout, GPLayoutImportFailure> {
            .failure(GPLayoutImportFailure(message: message))
        }
        guard data.count <= maxImportBytes else {
            return fail("That file is too large to be a controller layout.")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            return fail("That file isn't a GameParks controller layout (not JSON).")
        }
        guard root["format"] as? String == formatName else {
            return fail("That file isn't a GameParks controller layout.")
        }
        // JSON booleans bridge to NSNumber; they are not
        // numbers for this format.
        func number(_ raw: Any?) -> Double? {
            guard let value = raw as? NSNumber,
                  CFGetTypeID(value) != CFBooleanGetTypeID()
            else { return nil }
            return value.doubleValue
        }
        guard let version = number(root["version"]),
              version == Double(formatVersion) else {
            return fail("That layout file is from a different GameParks version and can't be imported here.")
        }
        func intField(_ name: String, _ range: ClosedRange<Int>) -> Int? {
            guard let value = number(root[name]),
                  value.isFinite, value == value.rounded(),
                  value >= Double(range.lowerBound),
                  value <= Double(range.upperBound)
            else { return nil }
            return Int(value)
        }
        func percentField(_ name: String,
                          _ range: ClosedRange<Double>) -> Double? {
            guard let value = number(root[name]),
                  value.isFinite, range.contains(value)
            else { return nil }
            return value
        }
        guard let layout = intField("layout", 0...1) else {
            return fail("That layout file has an invalid controller layout.")
        }
        guard let level = intField("level", 0...3) else {
            return fail("That layout file has an invalid controls level.")
        }
        guard let opacity = percentField("opacityPercent", 20...100) else {
            return fail("That layout file has an invalid opacity (20-100%).")
        }
        guard let size = percentField("sizePercent", 70...130) else {
            return fail("That layout file has an invalid size (70-130%).")
        }
        var positions: [String: [String: [Double]]] = [:]
        if let rawPositions = root["positions"] {
            guard let buckets = rawPositions as? [String: Any] else {
                return fail("That layout file has invalid control positions.")
            }
            for (bucket, rawGroups) in buckets {
                guard GPPerGameSettings.positionBuckets.contains(bucket),
                      let groups = rawGroups as? [String: Any] else {
                    return fail("That layout file has invalid control positions.")
                }
                for (group, rawPair) in groups {
                    guard GPPerGameSettings.positionGroups.contains(group),
                          let pair = rawPair as? [Any], pair.count == 2,
                          let dx = number(pair[0]),
                          let dy = number(pair[1]),
                          dx.isFinite, dy.isFinite else {
                        return fail("That layout file has invalid control positions.")
                    }
                    // Audit R-23: out-of-reach offsets are
                    // rejected, not silently clamped into a
                    // different layout than the file describes.
                    guard abs(dx) <= 0.6, abs(dy) <= 0.6 else {
                        return fail("That layout file moves a control further than the editor allows.")
                    }
                }
            }
            positions = GPPerGameSettings.validatedPositions(buckets) ?? [:]
        }
        return .success(GPImportedControllerLayout(
            layout: layout, level: level,
            opacityPercent: opacity, sizePercent: size,
            positions: positions))
    }

    /// Apply a validated snapshot. The level goes through
    /// the settings record first; if that save cannot
    /// land, nothing else is applied either.
    static func apply(_ imported: GPImportedControllerLayout) -> Bool {
        guard GPSettingsStore.current() != nil,
              GPSettingsStore.save(onscreenControls: imported.level)
        else { return false }
        if imported.level > 0 {
            UserDefaults.standard.set(imported.level,
                                      forKey: "GPOscPreviousLevel")
        }
        GPSettingsStore.controllerLayout = imported.layout
        GPSettingsStore.controllerOpacityPercent = imported.opacityPercent
        GPSettingsStore.controllerSizePercent = imported.sizePercent
        for bucket in GPPerGameSettings.positionBuckets {
            let key = "GPControllerPositions.v1." + bucket
            if let groups = imported.positions[bucket], !groups.isEmpty {
                UserDefaults.standard.set(groups, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        return true
    }
}

extension GPBaseViewController {
    /// UI-21: a preset overwrites resolution/fps/bitrate/
    /// codec in one tap — confirm with its exact contents
    /// first, on both screens that offer presets.
    func gpConfirmPreset(index: Int, onApplied: @escaping () -> Void) {
        guard GPSettingsStore.presets.indices.contains(index) else { return }
        let preset = GPSettingsStore.presets[index]
        let alert = UIAlertController(
            title: "Apply \(preset.title)?",
            message: "This sets \(preset.detail). Your other settings stay as they are.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Apply", style: .default) { _ in
            GPSettingsStore.applyPreset(index)
            onApplied()
        })
        gpPresentOnce(alert)
    }
}

final class GPSettingsViewController: GPBaseViewController,
    UIDocumentPickerDelegate {
    private var session: GPSessionController { GPSessionController.shared() }

    private let dynamicStack = UIStackView()
    // A-53: the header is tracked by reference, not by position.
    private var headerView: UIView?

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        dynamicStack.axis = .vertical
        dynamicStack.spacing = 16
        contentStack.addArrangedSubview(dynamicStack)
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .GPHostsChanged, object: nil)
        // B-15: the A-18 save-failure signal finally gets an
        // observer — a failed save rebuilds immediately, and the
        // rebuild surfaces the "Settings unavailable" state at the
        // moment of the tap instead of staying silent.
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: GPSettingsStore.saveFailedNotification, object: nil)
        // Round-30: the controller row was stale — it only
        // refreshed on hosts/save notifications, never when a
        // controller actually connected or disconnected.
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .GCControllerDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .GCControllerDidDisconnect, object: nil)
        rebuildContent()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // B-17 (A-31 residual): appearance goes through the
        // scroll-safe path like the other tab roots.
        requestContentRebuild()
    }

    @objc private func stateChanged() {
        requestContentRebuild()
    }

    @objc private func oscLevelChanged(_ sender: UISegmentedControl) {
        guard (0...3).contains(sender.selectedSegmentIndex) else { return }
        // Audit D-22: stash the previous level only once
        // the save lands, so a failed save cannot make
        // the toggle restore a level never in effect.
        if GPSettingsStore.save(
            onscreenControls: sender.selectedSegmentIndex),
           sender.selectedSegmentIndex > 0 {
            UserDefaults.standard.set(sender.selectedSegmentIndex, forKey: "GPOscPreviousLevel")
        }
        performContentRebuild()
    }

    @objc private func touchModeChanged(_ sender: UISegmentedControl) {
        GPSettingsStore.save(absoluteTouchMode: sender.selectedSegmentIndex == 1)
        performContentRebuild()
    }

    @objc private func settingsLayoutChanged(_ sender: UISegmentedControl) {
        GPSettingsStore.controllerLayout = sender.selectedSegmentIndex
    }

    @objc private func resetStickTapped() {
        GPSettingsStore.resetStickAndVibrationToDefaults()
        performContentRebuild()
    }

    @objc private func settingsKeyboardChanged(_ sender: UISegmentedControl) {
        GPSettingsStore.keyboardMode = sender.selectedSegmentIndex
    }

    @objc private func stickCurveChanged(_ sender: UISegmentedControl) {
        UserDefaults.standard.set(sender.selectedSegmentIndex,
                                  forKey: "GPStickCurve")
    }

    @objc private func stickClickModeChanged(_ sender: UISegmentedControl) {
        UserDefaults.standard.set(sender.selectedSegmentIndex,
                                  forKey: "GPStickClickMode")
    }

    @objc private func palmRadiusChanged(_ sender: UISegmentedControl) {
        let values = [35.0, 45.0, 60.0]
        guard values.indices.contains(sender.selectedSegmentIndex) else { return }
        UserDefaults.standard.set(values[sender.selectedSegmentIndex],
                                  forKey: "GPPalmRadius")
    }

    @objc private func resetAllPositionsTapped() {
        let alert = UIAlertController(
            title: "Reset all control positions?",
            message: "PS5 and Xbox, Full and Simple arrangements all return to their default positions. Per-game positions are not changed.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Reset", style: .destructive) { _ in
            for bucket in GPPerGameSettings.positionBuckets {
                UserDefaults.standard.removeObject(
                    forKey: "GPControllerPositions.v1." + bucket)
            }
        })
        gpPresentOnce(alert)
    }

    @objc private func moveControlsTapped() {
        let editor = GPPositionEditorViewController()
        editor.standalonePreview = true
        editor.initialLayout = GPSettingsStore.controllerLayout
        let level = GPSettingsStore.current()?.onscreenControls?.intValue ?? 3
        editor.initialLevel = level == 2 ? 2 : 3
        editor.modalPresentationStyle = .fullScreen
        gpPresentOnce(editor)
    }

    // Safe-B: layout export — a JSON file through the
    // share sheet (Files, AirDrop, …). In LiveContainer
    // the sheet is the system's, so it works the same;
    // a write failure is reported, never silent.
    @objc private func exportLayoutTapped() {
        guard let data = GPControllerLayoutFile.exportData() else {
            presentAlert(title: "Couldn't export layout",
                         message: "The controller layout couldn't be prepared. Nothing was changed.")
            return
        }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("GameParks-Controller-Layout.json")
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            presentAlert(title: "Couldn't export layout",
                         message: "The layout file couldn't be written. Nothing was changed.")
            return
        }
        let share = UIActivityViewController(
            activityItems: [fileURL], applicationActivities: nil)
        // iPad (and wide iPhone) popover anchor.
        share.popoverPresentationController?.sourceView = view
        share.popoverPresentationController?.sourceRect = CGRect(
            x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        share.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: fileURL)
        }
        if !gpPresentOnce(share) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    // Safe-B: layout import — document picker, copied
    // into the app (asCopy, so no security-scoped access
    // to manage and LiveContainer containers behave),
    // validated whole, confirmed before anything changes.
    @objc private func importLayoutTapped() {
        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [.json], asCopy: true)
        } else {
            picker = UIDocumentPickerViewController(
                documentTypes: ["public.json"], in: .import)
        }
        picker.delegate = self
        picker.allowsMultipleSelection = false
        gpPresentOnce(picker)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            presentAlert(title: "Couldn't import layout",
                         message: "That file couldn't be read. Nothing was changed.")
            return
        }
        switch GPControllerLayoutFile.parse(data) {
        case .failure(let failure):
            presentAlert(title: "Couldn't import layout",
                         message: failure.message + " Nothing was changed.")
        case .success(let imported):
            let alert = UIAlertController(
                title: "Import controller layout?",
                message: imported.summary
                    + "\n\nThis replaces your current global positions, size, opacity, layout and controls level. Per-game touch controls are not changed.",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Import", style: .default) {
                [weak self] _ in
                guard let self = self else { return }
                if GPControllerLayoutFile.apply(imported) {
                    self.performContentRebuild()
                    self.presentAlert(
                        title: "Layout imported",
                        message: imported.summary)
                } else {
                    self.presentAlert(
                        title: "Couldn't import layout",
                        message: "Your settings couldn't be saved, so nothing was changed. Restart the app and try again.")
                }
            })
            gpPresentImportConfirm(alert, attempts: 3)
        }
    }

    /// The picker may still be dismissing when its
    /// delegate runs; retry the confirm briefly rather
    /// than dropping it (gpPresentOnce refuses mid-
    /// transition by design).
    private func gpPresentImportConfirm(_ alert: UIAlertController,
                                        attempts: Int) {
        if gpPresentOnce(alert, feedback: false) || attempts <= 0 { return } // UI-16 retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.gpPresentImportConfirm(alert, attempts: attempts - 1)
        }
    }

    override func rebuildContent() {
        // The header carries the pairing state, so rebuild it too.
        headerView?.removeFromSuperview()
        dynamicStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let session = GPSessionController.shared()
        let host = gpCurrentHost() // Review-14 membership
        let subtitle = host != nil && host!.pairState == .paired
            ? "GameParks · paired to \(host!.gpDisplayName(fallback: "your PC"))"
            : "GameParks"
        let header = makeHeader(title: "Settings", subtitle: subtitle)
        headerView = header
        contentStack.insertArrangedSubview(header, at: 0)

        // A-18: say so plainly when saves cannot land.
        if GPSettingsStore.current() == nil {
            dynamicStack.addArrangedSubview(GPSettingsStore.settingsUnavailableView())
        }

        // v2.60 group C: per-host profile note — these
        // settings belong to one PC and are remembered for
        // it when switching.
        if let profileHost = GPHostProfiles.activeProfileHostName(in: session.hosts) {
            dynamicStack.addArrangedSubview(gpLabel(
                "Settings profile active for \(profileHost) — bitrate, resolution, frame rate, layout, touch mode, opacity, size and Optimize are remembered for this PC and restored when you switch back to it.",
                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        } else if session.hosts.count > 1 {
            dynamicStack.addArrangedSubview(gpLabel(
                "Each PC keeps its own settings profile — switch computer and GameParks remembers bitrate, resolution, frame rate, layout, touch mode, opacity, size and Optimize per PC.",
                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        }

        // Stream presets
        dynamicStack.addArrangedSubview(gpSectionHeader("Stream presets"))
        let activePreset = GPSettingsStore.activePresetIndex()
        for (index, preset) in GPSettingsStore.presets.enumerated() {
            let row = GPRow(showsChevron: false)
            row.titleLabel.text = preset.title
            row.subtitle = preset.detail
            if index == activePreset {
                row.valueLabel.text = "Active"
                row.valueLabel.textColor = GPColor.accent
            }
            row.tag = index
            row.addTarget(self, action: #selector(presetTapped(_:)), for: .touchUpInside)
            dynamicStack.addArrangedSubview(row)
        }

        // Stream summary rows → the detail screen
        dynamicStack.addArrangedSubview(gpSectionHeader("Stream"))
        let cur = GPSettingsStore.current()
        let resolutionText = "\(cur?.width?.intValue ?? 1920)×\(cur?.height?.intValue ?? 1080)"
        let rows: [(String, String?, String)] = [
            ("Resolution", (cur?.width?.intValue == 1920 && cur?.height?.intValue == 1080) ? "1080p HQ — your settled pick" : nil,
             resolutionText),
            ("Bitrate", "Higher = sharper picture", gpFormatBitrate(cur?.bitrate?.intValue ?? 20000)),
            ("Codec", "Auto recommended",
             GPSettingsStore.codecSummary(pref: cur != nil ? GPSettingsStore.codecPref(of: cur!) : 0, hdrEnabled: cur?.enableHdr ?? false, width: cur?.width?.intValue ?? 0, height: cur?.height?.intValue ?? 0)),
            ("Frame rate", nil, GPSettingsStore.fpsSummary(stored: cur?.framerate?.intValue ?? 60)),
        ]
        for (title, subtitle, value) in rows {
            let row = GPRow()
            row.titleLabel.text = title
            row.subtitle = subtitle
            row.valueLabel.text = value
            row.addTarget(self, action: #selector(streamSettingsTapped(_:)), for: .touchUpInside)
            dynamicStack.addArrangedSubview(row)
        }

        // Connection diagnostics (safe-a): test the
        // current PC and get a suggested bitrate/resolution
        // — applied only if she taps Apply there.
        let diagnosticsRow = GPRow()
        diagnosticsRow.titleLabel.text = "Connection diagnostics"
        diagnosticsRow.subtitle = host != nil
            ? "Ping, jitter and loss to \(host!.gpDisplayName(fallback: "your PC")), with a suggested bitrate"
            : "Ping, jitter and loss to your PC, with a suggested bitrate"
        if let host = host, session.lastPingMs(for: host) >= 0 {
            diagnosticsRow.valueLabel.text =
                "\(session.lastPingMs(for: host)) ms"
        }
        diagnosticsRow.addTarget(
            self, action: #selector(diagnosticsTapped),
            for: .touchUpInside)
        dynamicStack.addArrangedSubview(diagnosticsRow)

        // Round-30: legacy engine switches that were effective
        // but unreachable — HDR (the stream failure alert says
        // "try disabling HDR" with nowhere to do it) and
        // audio-on-PC (which silences the phone) live here,
        // next to the stream summary they belong to.
        let hdrRow = GPSwitchRow()
        hdrRow.titleLabel.text = "HDR"
        // Round-31: disclose the codec override at the switch
        // itself, not only in the Codec summary above.
        // Round-32: negotiation-accurate — HDR offers
        // Main10 formats for the PC/game to pick; it does
        // not override the codec choice, and on a display
        // without HDR10 (or without an HDR codec path) no
        // HDR picture is offered at all.
        let hdrPref = cur != nil ? GPSettingsStore.codecPref(of: cur!) : 0
        if !GPSettingsStore.hdrDisplaySupported {
            hdrRow.subtitle = "This display can't show HDR10, so streams stay SDR"
                + (GPSettingsStore.hevcSupported
                    ? " — HDR on still offers H.265 alongside your codec choice"
                    : "")
        } else if GPSettingsStore.hevcSupported
                    || (hdrPref == 3 && GPSettingsStore.av1Supported) {
            hdrRow.subtitle = "Offers HDR10 when the game and PC support it — the PC negotiates the codec, so a forced H.264 can still be picked in SDR"
        } else {
            hdrRow.subtitle = "This phone has no HDR codec path (no H.265/AV1 decode), so streams stay SDR"
        }
        hdrRow.isOn = cur?.enableHdr ?? false
        hdrRow.onToggle = { [weak self] isOn in
            GPSettingsStore.save(enableHdr: isOn)
            // The Codec summary above changes with HDR.
            self?.performContentRebuild()
        }
        dynamicStack.addArrangedSubview(hdrRow)

        let audioOnPCRow = GPSwitchRow()
        audioOnPCRow.titleLabel.text = "Audio on PC"
        audioOnPCRow.subtitle = "Sound plays on the PC instead of this phone — the phone stays silent"
        audioOnPCRow.isOn = cur?.playAudioOnPC ?? false
        audioOnPCRow.onToggle = { isOn in GPSettingsStore.save(audioOnPC: isOn) }
        dynamicStack.addArrangedSubview(audioOnPCRow)

        // Controls
        dynamicStack.addArrangedSubview(gpSectionHeader("Controls"))
        // Round-30: not every controller is Bluetooth (a wired
        // pad is not "Bluetooth / Paired"), and this row is a
        // fact, not a button. Name what is actually connected.
        let controllerRow = GPRow(showsChevron: false)
        controllerRow.isInfoOnly = true
        controllerRow.titleLabel.text = "Controller"
        let controllers = GCController.controllers()
        if controllers.isEmpty {
            controllerRow.subtitle = "Connect one to play with a gamepad"
            controllerRow.valueLabel.text = "Not connected"
        } else if controllers.allSatisfy({ $0.extendedGamepad == nil }) {
            // Audit IN-16: a micro/non-extended pad connects
            // but cannot play — say so instead of silence.
            // (The AutoGCGamepad complement path stays for
            // pads iOS reports differently; full micro-pad
            // play is not supported, documented.)
            controllerRow.subtitle =
                "Connected, but this controller type isn't supported for play — it needs an extended gamepad profile"
            controllerRow.valueLabel.text = "Unsupported"
        } else {
            let names = controllers.compactMap { $0.vendorName }.filter { !$0.isEmpty }
            controllerRow.subtitle = names.isEmpty
                ? "Connected to this phone"
                : names.joined(separator: ", ")
            controllerRow.valueLabel.text = controllers.count == 1
                ? "Connected" : "\(controllers.count) connected"
        }
        dynamicStack.addArrangedSubview(controllerRow)

        // A-37: the toggle reflects the actual engine level and
        // turning it back on restores the level it had before.
        let oscLevel = cur?.onscreenControls?.intValue ?? 0
        let oscRow = GPSwitchRow()
        oscRow.titleLabel.text = "On-screen controls"
        oscRow.subtitle = Self.oscSubtitle(level: oscLevel)
        oscRow.isOn = oscLevel != 0
        oscRow.onToggle = { [weak self] isOn in
            if isOn {
                let stored = UserDefaults.standard.integer(forKey: "GPOscPreviousLevel")
                // Review-12 B-L14: clamp a corrupt/exotic stash.
                GPSettingsStore.save(onscreenControls: (1...3).contains(stored) ? stored : 1)
            } else {
                let current = GPSettingsStore.current()?.onscreenControls?.intValue ?? 0
                if (1...3).contains(current) {
                    UserDefaults.standard.set(current, forKey: "GPOscPreviousLevel")
                }
                GPSettingsStore.save(onscreenControls: 0)
            }
            // Round-31: the subtitle (Off/Auto/Simple/Full)
            // and the level segment below were built from
            // the pre-toggle level and stayed stale — the
            // segment handler rebuilt, this switch didn't.
            self?.performContentRebuild()
        }
        dynamicStack.addArrangedSubview(oscRow)

        // Round-30: the OSC level itself (Auto/Simple/Full)
        // was unreachable — only on/off existed, so a legacy
        // Simple/Full level could never be changed here.
        // Levels 4-6 are Auto-with-gamepad variants and show
        // as Auto; picking a segment writes that exact level.
        let oscLevelControl = gpSegmented(items: ["Off", "Auto", "Simple", "Full"])
        oscLevelControl.selectedSegmentIndex = (0...3).contains(oscLevel) ? oscLevel : 1
        oscLevelControl.addTarget(self, action: #selector(oscLevelChanged(_:)), for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(title: "On-screen controls level", control: oscLevelControl))

        // Round-30: touch mode was trapped too — absolute
        // touch forces the on-screen controls off in the
        // engine while this screen still showed them On.
        let touchControl = gpSegmented(items: ["Relative", "Absolute"])
        touchControl.selectedSegmentIndex = (cur?.absoluteTouchMode ?? false) ? 1 : 0
        touchControl.addTarget(self, action: #selector(touchModeChanged(_:)), for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(title: "Touch mode", control: touchControl))
        if cur?.absoluteTouchMode ?? false {
            dynamicStack.addArrangedSubview(gpLabel(
                "Absolute touch is on: touches go straight to the PC pointer and the on-screen controls stay hidden in the stream, whatever their level above. Switch to Relative to use them.",
                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
            oscRow.alpha = 0.55
            oscRow.isUserInteractionEnabled = false
            // Round-31: VoiceOver must hear these as disabled,
            // not as ordinary buttons that do nothing.
            oscRow.isEnabled = false
            oscRow.accessibilityTraits.insert(.notEnabled)
            oscLevelControl.isEnabled = false
            oscLevelControl.alpha = 0.55
            oscLevelControl.accessibilityTraits.insert(.notEnabled)
        }

        // Round-30: the remaining legacy control switches.
        let swapRow = GPSwitchRow()
        swapRow.titleLabel.text = "Swap A/B and X/Y"
        swapRow.subtitle = "Nintendo-style button positions"
        swapRow.isOn = cur?.swapABXYButtons ?? false
        swapRow.onToggle = { isOn in GPSettingsStore.save(swapABXYButtons: isOn) }
        dynamicStack.addArrangedSubview(swapRow)

        let multiRow = GPSwitchRow()
        multiRow.titleLabel.text = "Multiple controllers"
        multiRow.subtitle = "Each connected controller is its own player"
        multiRow.isOn = cur?.multiController ?? false
        multiRow.onToggle = { isOn in GPSettingsStore.save(multiController: isOn) }
        dynamicStack.addArrangedSubview(multiRow)

        // Audit IN-25: the emulated chords, documented where
        // users look. They stay always-on (hosts/games rely
        // on Select/Special existing); the combo is the
        // documented way out, not a hidden trap.
        dynamicStack.addArrangedSubview(gpLabel(
            "Controller shortcuts: holding Select/Back (or Share) and pressing a face button sends the Guide/Special button; holding it with Start/Options quits the stream. The guide button on the on-screen Xbox layout sends Special too.",
            font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))

        let btMouseRow = GPSwitchRow()
        btMouseRow.titleLabel.text = "Bluetooth mouse"
        btMouseRow.subtitle = "Use a connected Bluetooth mouse in the stream"
        btMouseRow.isOn = cur?.btMouseSupport ?? false
        btMouseRow.onToggle = { isOn in GPSettingsStore.save(btMouseSupport: isOn) }
        dynamicStack.addArrangedSubview(btMouseRow)

        // Controller layout (v2.18): the same choice the stream
        // menu offers — the PS5 or Xbox arrangement for the
        // on-screen controller. A device preference, applied when
        // a stream connects and live from the stream menu.
        let layoutControl = gpSegmented(items: ["PS5", "Xbox"])
        layoutControl.selectedSegmentIndex = min(max(GPSettingsStore.controllerLayout, 0), 1)
        layoutControl.addTarget(self, action: #selector(settingsLayoutChanged(_:)), for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(title: "Controller layout", control: layoutControl))

        // UI-35: keyboard type choosable before a stream,
        // not only inside the stream panel (same store).
        let keyboardControl = gpSegmented(items: ["Phone keyboard", "PC keyboard"])
        keyboardControl.selectedSegmentIndex = GPSettingsStore.keyboardMode
        keyboardControl.addTarget(self, action: #selector(settingsKeyboardChanged(_:)), for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(title: "Keyboard type", control: keyboardControl))

        // v2.59: controller opacity — same slider the stream
        // menu offers, writing the same store value.
        dynamicStack.addArrangedSubview(gpControllerOpacityCard { percent in
            GPSettingsStore.controllerOpacityPercent = percent
        })
        dynamicStack.addArrangedSubview(gpControllerSizeCard { percent in
            GPSettingsStore.controllerSizePercent = percent
        })

        // Safe-B: stick feel + vibration, same sliders
        // the stream menu offers, writing the same store.
        dynamicStack.addArrangedSubview(gpControllerDeadZoneCard { percent in
            GPSettingsStore.controllerDeadZonePercent = percent
        })
        dynamicStack.addArrangedSubview(gpControllerSensitivityCard { percent in
            GPSettingsStore.controllerSensitivityPercent = percent
        })
        dynamicStack.addArrangedSubview(gpVibrationIntensityCard { percent in
            GPSettingsStore.vibrationIntensityPercent = percent
        })
        // Audit R-19: a way back to shipped stick/vibration
        // behaviour (removes the opt-in keys).
        if GPSettingsStore.stickOrVibrationCustomised {
            let resetStickRow = GPRow()
            resetStickRow.titleLabel.text =
                "Reset stick & vibration to defaults"
            resetStickRow.subtitle =
                "Dead zone, sensitivity and vibration return to the original behaviour"
            resetStickRow.addTarget(
                self, action: #selector(resetStickTapped),
                for: .touchUpInside)
            dynamicStack.addArrangedSubview(resetStickRow)
        }

        // Audit IN-04/IN-07/IN-10/IN-14/IN-29/IN-33: feel
        // and pointer options, all defaulting to shipped.
        dynamicStack.addArrangedSubview(gpPercentSliderCard(
            title: "Pointer sensitivity",
            subtitle: "100% is the current speed — applies to relative touch, a Bluetooth mouse and the X1 mouse.",
            minimum: 25, maximum: 300,
            value: UserDefaults.standard.object(forKey: "GPPointerSensitivity") != nil
                ? UserDefaults.standard.double(forKey: "GPPointerSensitivity") : 100) { percent in
            UserDefaults.standard.set(percent, forKey: "GPPointerSensitivity")
        })
        let curveControl = gpSegmented(items: ["Linear", "Soft centre", "Aggressive"])
        curveControl.selectedSegmentIndex = min(max(
            UserDefaults.standard.integer(forKey: "GPStickCurve"), 0), 2)
        curveControl.addTarget(self, action: #selector(stickCurveChanged(_:)),
                               for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "Stick response curve", control: curveControl))
        let invertRow = GPSwitchRow()
        invertRow.titleLabel.text = "Invert stick Y"
        invertRow.subtitle = "Flight-style: push up to look down, for both sticks"
        invertRow.isOn = UserDefaults.standard.bool(forKey: "GPInvertStickY")
        invertRow.onToggle = { isOn in
            UserDefaults.standard.set(isOn, forKey: "GPInvertStickY")
        }
        dynamicStack.addArrangedSubview(invertRow)
        let stickClickControl = gpSegmented(items: ["Tap", "Hold"])
        stickClickControl.selectedSegmentIndex =
            UserDefaults.standard.integer(forKey: "GPStickClickMode") == 1 ? 1 : 0
        stickClickControl.addTarget(self, action: #selector(stickClickModeChanged(_:)),
                                    for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "Stick click (L3/R3)", control: stickClickControl))
        dynamicStack.addArrangedSubview(gpLabel(
            "Tap: quick centre tap pulses L3/R3 (PS5 layout latches). Hold: press and hold the stick centre (or L3/R3) to keep it held, like sprint in many games.",
            font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        let analogRow = GPSwitchRow()
        analogRow.titleLabel.text = "Analog on-screen triggers"
        analogRow.subtitle = "Slide up on LT/RT to press harder, down to ease off — off keeps them fully on/off"
        analogRow.isOn = UserDefaults.standard.bool(forKey: "GPAnalogTriggers")
        analogRow.onToggle = { isOn in
            UserDefaults.standard.set(isOn, forKey: "GPAnalogTriggers")
        }
        dynamicStack.addArrangedSubview(analogRow)
        let exactTextRow = GPSwitchRow()
        exactTextRow.titleLabel.text = "Paste exact text"
        exactTextRow.subtitle = "Send pasted text as-is instead of keystrokes — use when the PC keyboard layout isn't US. Some games and password fields ignore exact text."
        exactTextRow.isOn = UserDefaults.standard.bool(forKey: "GPPreferExactText")
        exactTextRow.onToggle = { isOn in
            UserDefaults.standard.set(isOn, forKey: "GPPreferExactText")
        }
        dynamicStack.addArrangedSubview(exactTextRow)
        let palmControl = gpSegmented(items: ["Sensitive", "Normal", "Strong"])
        let palmValue = UserDefaults.standard.object(forKey: "GPPalmRadius") != nil
            ? UserDefaults.standard.double(forKey: "GPPalmRadius") : 45
        palmControl.selectedSegmentIndex = palmValue <= 35 ? 0 : (palmValue >= 60 ? 2 : 1)
        palmControl.addTarget(self, action: #selector(palmRadiusChanged(_:)),
                              for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "Palm rejection", control: palmControl))

        // v2.60: drag-to-move position editor (standalone
        // preview; the stream menu opens the same editor over
        // the live stream).
        let moveRow = GPRow()
        moveRow.titleLabel.text = "Move controls"
        moveRow.subtitle = "Drag buttons, sticks and clusters to where you want them"
        moveRow.addTarget(self, action: #selector(moveControlsTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(moveRow)

        // Safe-B: controller layout export/import (JSON
        // file via the share sheet / document picker).
        let exportRow = GPRow()
        exportRow.titleLabel.text = "Export controller layout"
        exportRow.subtitle = "Save positions, size, opacity, layout and level as a JSON file"
        exportRow.addTarget(self, action: #selector(exportLayoutTapped),
                            for: .touchUpInside)
        dynamicStack.addArrangedSubview(exportRow)
        let importRow = GPRow()
        importRow.titleLabel.text = "Import controller layout"
        importRow.subtitle = "Load a layout JSON file — you confirm before anything changes"
        importRow.addTarget(self, action: #selector(importLayoutTapped),
                            for: .touchUpInside)
        dynamicStack.addArrangedSubview(importRow)

        // Audit IN-08/IN-22: reset every arrangement at once.
        let resetAllRow = GPRow()
        resetAllRow.titleLabel.text = "Reset all control positions"
        resetAllRow.subtitle = "Every layout and level back to default positions — per-game positions are kept"
        resetAllRow.addTarget(self, action: #selector(resetAllPositionsTapped),
                              for: .touchUpInside)
        dynamicStack.addArrangedSubview(resetAllRow)

        let statsRow = GPSwitchRow()
        statsRow.titleLabel.text = "Stats overlay"
        statsRow.subtitle = "RTT · fps · jitter · live bitrate in-game"
        statsRow.isOn = cur?.statsOverlay ?? true
        statsRow.onToggle = { isOn in GPSettingsStore.save(statsOverlay: isOn) }
        dynamicStack.addArrangedSubview(statsRow)

        // v2.27: Optimize game settings (sops) — when on, the host
        // matches its display/game settings to the stream on every
        // launch; when off, the host is left unchanged.
        let optimizeRow = GPSwitchRow()
        optimizeRow.titleLabel.text = "Optimize game settings"
        optimizeRow.subtitle = "Host matches stream resolution"
        optimizeRow.isOn = cur?.optimizeGames ?? true // v2.30: on by default (fresh-install seed)
        optimizeRow.onToggle = { isOn in GPSettingsStore.save(optimizeGames: isOn) }
        dynamicStack.addArrangedSubview(optimizeRow)

        // UI-35: app diagnostics — version, current PC,
        // last recorded error, and a copyable summary for
        // support. (Connection diagnostics lives above.)
        dynamicStack.addArrangedSubview(gpSectionHeader("Diagnostics"))
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let versionRow = GPRow(showsChevron: false)
        versionRow.isInfoOnly = true
        versionRow.titleLabel.text = "App version"
        versionRow.valueLabel.text = "\(version) (\(build))"
        dynamicStack.addArrangedSubview(versionRow)
        let diagHostRow = GPRow(showsChevron: false)
        diagHostRow.isInfoOnly = true
        diagHostRow.titleLabel.text = "Current PC"
        diagHostRow.valueLabel.text = host?.gpDisplayName(fallback: "None") ?? "None"
        dynamicStack.addArrangedSubview(diagHostRow)
        let lastError = host.flatMap { session.appListError(for: $0) }
        let errorRow = GPRow(showsChevron: false)
        errorRow.isInfoOnly = true
        errorRow.titleLabel.text = "Last error"
        errorRow.subtitle = lastError ?? "None recorded"
        dynamicStack.addArrangedSubview(errorRow)
        let copyDiagRow = GPRow()
        copyDiagRow.titleLabel.text = "Copy diagnostics"
        copyDiagRow.subtitle = "Version, PC and last error as text"
        copyDiagRow.addTarget(self, action: #selector(copyDiagnosticsTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(copyDiagRow)

        // Audit-net V10/P6: network discovery controls.
        dynamicStack.addArrangedSubview(gpSectionHeader("Network discovery"))
        let autoScanRow = GPSwitchRow()
        autoScanRow.titleLabel.text = "Automatic network scan"
        autoScanRow.subtitle = "Search this Wi-Fi for PCs when GameParks opens or returns. Off = only when you tap Search again"
        autoScanRow.isOn = UserDefaults.standard.object(forKey: "GPAutoScanEnabled") == nil
            || UserDefaults.standard.bool(forKey: "GPAutoScanEnabled")
        autoScanRow.onToggle = { isOn in
            UserDefaults.standard.set(isOn, forKey: "GPAutoScanEnabled")
        }
        dynamicStack.addArrangedSubview(autoScanRow)
        let stunRow = GPSwitchRow()
        stunRow.titleLabel.text = "Find public address (STUN)"
        stunRow.subtitle = "Ask a STUN server for this network's public address so a paired PC can be reached away from home. Off keeps that lookup from happening"
        stunRow.isOn = UserDefaults.standard.object(forKey: "GPStunEnabled") == nil
            || UserDefaults.standard.bool(forKey: "GPStunEnabled")
        stunRow.onToggle = { isOn in
            UserDefaults.standard.set(isOn, forKey: "GPStunEnabled")
        }
        dynamicStack.addArrangedSubview(stunRow)

        // Hosts
        dynamicStack.addArrangedSubview(gpSectionHeader("Hosts"))
        // v2.60: the same switcher sheet Home's computer
        // chip opens; switching there applies the PC's
        // settings profile (group C).
        let switchRow = GPRow()
        switchRow.titleLabel.text = "Switch computer"
        switchRow.subtitle = "Pick which PC Home and Library follow"
        switchRow.addTarget(self, action: #selector(switchComputerTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(switchRow)
        for knownHost in session.hosts {
            let row = GPRow()
            row.titleLabel.text = knownHost.gpDisplayName()
            let ping = session.lastPingMs(for: knownHost)
            switch (knownHost.state, knownHost.pairState) {
            case (.online, .paired):
                row.subtitle = "Paired · Sunshine" + (ping >= 0 ? " · \(ping) ms" : "")
            case (.online, _):
                row.subtitle = "Online · not paired"
            case (.offline, _):
                row.subtitle = "Offline"
            default:
                row.subtitle = "Connecting…"
            }
            // Round-30: show which host is the selected one.
            let isSelectedHost = session.selectedHost === knownHost
                || (!(knownHost.uuid?.isEmpty ?? true)
                    && session.selectedHost?.uuid == knownHost.uuid)
            // UI-23: same words as the behaviour — tapping
            // switches to this PC and opens its page.
            row.valueLabel.text = isSelectedHost
                ? "Selected · Manage" : "Switch & manage"
            if isSelectedHost { row.valueLabel.textColor = GPColor.accent }
            // A-27 completed: tap identity rides on the row's
            // dedicated hostUUID, never accessibilityIdentifier.
            row.hostUUID = knownHost.uuid
            row.host = knownHost // Review-11 B-L2: carry the object
            row.addTarget(self, action: #selector(hostRowTapped(_:)), for: .touchUpInside)
            dynamicStack.addArrangedSubview(row)
        }

        let addRow = GPRow()
        addRow.titleLabel.text = "Add a PC by address"
        addRow.subtitle = "If yours doesn't appear by itself"
        addRow.addTarget(self, action: #selector(addHostTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(addRow)

        let cloudRow = GPRow() // UI-21: tappable = chevron
        cloudRow.titleLabel.text = "Cloud PC"
        cloudRow.subtitle = "Not set up yet — joins as a second host when one is ready"
        cloudRow.addTarget(self, action: #selector(cloudTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(cloudRow)

        // B-17: licence notices travel in the bundle (Licenses/)
        // and are readable here.
        dynamicStack.addArrangedSubview(gpSectionHeader("About"))
        let licencesRow = GPRow()
        licencesRow.titleLabel.text = "Open-source licences"
        licencesRow.subtitle = "Moonlight engine and bundled libraries"
        licencesRow.addTarget(self, action: #selector(licencesTapped), for: .touchUpInside)
        dynamicStack.addArrangedSubview(licencesRow)
    }

    /// Engine level names (OnScreenControlsLevel): Off 0, Auto 1,
    /// Simple 2, Full 3, plus Auto-with-gamepad variants.
    static func oscSubtitle(level: Int) -> String {
        switch level {
        // A-37 completed: level 0 is Off and must say so — it
        // previously fell into the Auto default while the switch
        // was off. Levels 4–6 are the engine's Auto-with-gamepad
        // variants, for which the Auto wording is truthful.
        case 0: return "Off"
        case 2: return "Simple — basic buttons, always shown"
        case 3: return "Full — full controls, always shown"
        default: return "Auto — hides when a controller is connected"
        }
    }

    // MARK: - Actions

    @objc private func presetTapped(_ sender: GPRow) {
        gpConfirmPreset(index: sender.tag) { [weak self] in
            self?.performContentRebuild()
        }
    }

    @objc private func streamSettingsTapped(_ sender: GPRow) {
        // UI-21: land on the tapped control, not the top.
        gpPushOnce(GPStreamSettingsViewController(
            anchorTitle: sender.titleLabel.text))
    }

    @objc private func diagnosticsTapped() {
        guard let host = gpCurrentHost() else {
            presentAlert(
                title: "No PC yet",
                message: "Add or select a PC first — diagnostics test the connection to your current PC.")
            return
        }
        gpPushOnce(GPConnectionDiagnosticsViewController(host: host))
    }

    @objc private func hostRowTapped(_ sender: GPRow) {
        // Review-11 B-L2: re-resolve by UUID only when it is
        // non-empty (nil/empty matched the wrong host); the
        // carried object is the identity otherwise.
        // Review-12 B-L4: the row may be stale (host removed
        // since it was built) — only a host still in the
        // session may be selected/pushed, never the carried
        // object as a fallback.
        let sessionHosts = GPSessionController.shared().hosts
        let resolved: TemporaryHost?
        if let uuid = sender.hostUUID, !uuid.isEmpty {
            resolved = sessionHosts.first(where: { $0.uuid == uuid })
        } else if let carried = sender.host {
            resolved = sessionHosts.first(where: { $0 === carried })
        } else {
            resolved = nil
        }
        guard let host = resolved else {
            performContentRebuild()
            return
        }
        // Audit R-03: selectHost: switches the settings
        // profile centrally.
        GPSessionController.shared().selectHost(host)
        gpPushOnce(GPHostViewController(host: host)) // Review-13 B-L10
    }

    @objc private func addHostTapped() {
        presentAddByAddress()
    }

    @objc private func switchComputerTapped() {
        gpPresentHostSwitcher(from: self) { [weak self] in
            self?.performContentRebuild()
        }
    }

    @objc private func copyDiagnosticsTapped() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let host = gpCurrentHost()
        let lines = [
            "GameParks \(version) (\(build))",
            "Current PC: \(host?.gpDisplayName(fallback: "None") ?? "None")",
            "Last error: \(host.flatMap { GPSessionController.shared().appListError(for: $0) } ?? "None recorded")",
        ]
        UIPasteboard.general.string = lines.joined(separator: "\n")
        presentAlert(title: "Diagnostics copied",
                     message: "Version, current PC and last error are on the clipboard.")
    }

    @objc private func licencesTapped() {
        gpPushOnce(GPLicencesViewController())
    }

    @objc private func cloudTapped() {
        presentAlert(title: "Cloud PC",
                     message: "When a cloud PC is ready, it joins here as a second host — same app, same library, same settings. There's nothing to set up yet.")
    }
}

// MARK: - Stream settings detail

final class GPStreamSettingsViewController: GPBaseViewController {
    /// UI-21: control to scroll to on arrival.
    private let anchorTitle: String?
    private var didAnchorScroll = false

    init(anchorTitle: String? = nil) {
        self.anchorTitle = anchorTitle
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private let dynamicStack = UIStackView()
    // Segment tables built in rebuildContent (A-40): they include
    // an exotic stored value as its own segment when one exists.
    private var resolutionSizes: [(width: Int, height: Int)] = [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160)]
    private var frameRates: [Int] = [30, 60, 90, 120]
    /// B-18: surround channel counts are a table like the other
    /// knobs, so an out-of-list stored count gets its own segment.
    private var surroundCounts: [Int] = [2, 6, 8]
    private let codecPrefs: [UInt32] = [0, 2, 1, 3] // Auto, H.265 (HEVC), H.264, AV1

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        contentStack.addArrangedSubview(makeHeader(title: "Stream settings",
                                                   subtitle: "Picture & sound", showsBack: true,
                                                   backDestination: "Settings"))
        dynamicStack.axis = .vertical
        dynamicStack.spacing = 16
        contentStack.addArrangedSubview(dynamicStack)
        // B-15: observe the save-failure signal here too — this is
        // the screen whose controls save most often.
        NotificationCenter.default.addObserver(self, selector: #selector(saveFailed),
                                               name: GPSettingsStore.saveFailedNotification, object: nil)
        rebuildContent()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // UI-21: scroll the tapped control into view once.
        guard !didAnchorScroll, let anchorTitle = anchorTitle else { return }
        didAnchorScroll = true
        view.layoutIfNeeded()
        func find(_ view: UIView) -> UIView? {
            if view.accessibilityIdentifier == "control:" + anchorTitle {
                return view
            }
            for sub in view.subviews {
                if let found = find(sub) { return found }
            }
            return nil
        }
        if let target = find(view) {
            let frame = target.convert(target.bounds, to: scrollView)
            scrollView.scrollRectToVisible(
                frame.insetBy(dx: 0, dy: -12),
                animated: gpAnimated)
            if UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .layoutChanged,
                                     argument: target)
            }
        }
    }

    @objc private func saveFailed() {
        // The rebuild surfaces the "Settings unavailable" state.
        requestContentRebuild()
    }

    override func rebuildContent() {
        dynamicStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let cur = GPSettingsStore.current()

        // A-18: say so plainly when saves cannot land.
        if cur == nil {
            dynamicStack.addArrangedSubview(GPSettingsStore.settingsUnavailableView())
        }

        dynamicStack.addArrangedSubview(gpSectionHeader("Presets"))
        let activePreset = GPSettingsStore.activePresetIndex()
        for (index, preset) in GPSettingsStore.presets.enumerated() {
            let row = GPRow(showsChevron: false)
            row.titleLabel.text = preset.title
            row.subtitle = preset.detail
            if index == activePreset {
                row.valueLabel.text = "Active"
                row.valueLabel.textColor = GPColor.accent
            }
            row.tag = index
            row.addTarget(self, action: #selector(presetTapped(_:)), for: .touchUpInside)
            dynamicStack.addArrangedSubview(row)
        }

        dynamicStack.addArrangedSubview(gpSectionHeader("Fine tuning"))

        // A-40 completed: matching is by the exact (width, height)
        // pair, never height alone — v2.5 keyed on height only, so
        // a stored 2560×1080 displayed as "1080p" and the first tap
        // silently rewrote its width to 1920. A stored size outside
        // the list gets its own segment labelled with its exact
        // dimensions, and selecting it writes the same pair back:
        // the value round-trips honestly.
        resolutionSizes = [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160)]
        let storedWidth = cur?.width?.intValue ?? 1920
        let storedHeight = cur?.height?.intValue ?? 1080
        let standardSizes = resolutionSizes
        if !resolutionSizes.contains(where: { $0.width == storedWidth && $0.height == storedHeight }) {
            resolutionSizes.append((storedWidth, storedHeight))
        }
        let resolutionItems = resolutionSizes.map { size -> String in
            if standardSizes.contains(where: { $0.width == size.width && $0.height == size.height }) {
                switch size.height {
                case 2160: return "4K"
                default: return "\(size.height)p"
                }
            }
            return "\(size.width)×\(size.height)"
        }
        let resolution = gpSegmented(items: resolutionItems)
        resolution.selectedSegmentIndex = resolutionSizes.firstIndex(where: { $0.width == storedWidth && $0.height == storedHeight }) ?? 1
        resolution.addTarget(self, action: #selector(resolutionChanged(_:)), for: .valueChanged)
        dynamicStack.addArrangedSubview(controlCard(title: "Resolution", control: resolution))

        frameRates = [30, 60, 90, 120]
        let storedFps = cur?.framerate?.intValue ?? 60
        if !frameRates.contains(storedFps) {
            frameRates.append(storedFps)
        }
        let frameRate = gpSegmented(items: frameRates.map { "\($0)" })
        frameRate.selectedSegmentIndex = frameRates.firstIndex(of: storedFps) ?? 1
        // Round-30: rates above this display's maximum are
        // clamped by the engine at launch — disable them
        // instead of offering a silently ineffective choice.
        for (index, rate) in frameRates.enumerated()
        where rate > GPSettingsStore.displayMaxFps && rate != storedFps {
            frameRate.setEnabled(false, forSegmentAt: index)
        }
        frameRate.addTarget(self, action: #selector(frameRateChanged(_:)), for: .valueChanged)
        dynamicStack.addArrangedSubview(controlCard(title: "Frame rate", control: frameRate))
        if storedFps > GPSettingsStore.displayMaxFps {
            dynamicStack.addArrangedSubview(gpLabel(
                "This display shows at most \(GPSettingsStore.displayMaxFps) fps, so streams run at \(GPSettingsStore.displayMaxFps) fps even though \(storedFps) is selected.",
                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        }

        // A-36: AV1 is a real segment, mapped to pref 3 both ways.
        let codec = gpSegmented(items: ["Auto", "H.265", "H.264", "AV1"])
        let codecPref = cur != nil ? GPSettingsStore.codecPref(of: cur!) : 0
        codec.selectedSegmentIndex = codecPrefs.firstIndex(of: codecPref) ?? 0
        // Round-30: AV1 only when this device can decode it.
        if !GPSettingsStore.av1Supported {
            codec.setEnabled(false, forSegmentAt: 3)
        }
        codec.addTarget(self, action: #selector(codecChanged(_:)), for: .valueChanged)
        dynamicStack.addArrangedSubview(controlCard(title: "Codec", control: codec))
        if !GPSettingsStore.av1Supported {
            let offered = GPSettingsStore.offeredFormats(
                pref: codecPref, hdrEnabled: cur?.enableHdr ?? false,
                width: storedWidth, height: storedHeight)
            dynamicStack.addArrangedSubview(gpLabel(
                codecPref == 3
                    ? "AV1 isn't supported on this phone, so \(offered.names.joined(separator: "/")) is offered instead and the PC picks, even though AV1 was selected."
                    : "AV1 isn't supported on this phone.",
                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        }
        if codecPref == 2, !GPSettingsStore.hevcSupported {
            dynamicStack.addArrangedSubview(gpLabel(
                "H.265 isn't supported on this phone, so H.264 is offered instead, even though H.265 is selected.",
                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        }
        // Round-31: HDR adds H.265/Main10 to the stream
        // config whatever codec is forced here — say so at
        // the codec control, especially for forced H.264.
        if cur?.enableHdr ?? false {
            // Round-32: HDR offers Main10 alongside the
            // codec set; it neither forces H.265/AV1 nor
            // overrides H.264, and without an HDR10 display
            // or codec path nothing HDR is offered.
            let offered = GPSettingsStore.offeredFormats(
                pref: codecPref, hdrEnabled: true,
                width: storedWidth, height: storedHeight)
            let note: String
            if offered.hdr10Offered {
                note = codecPref == 1
                    ? "HDR is on (Settings → HDR), so HDR10 is offered alongside H.264 and the PC negotiates — H.264 in SDR can still be picked. Turn HDR off to offer H.264 alone."
                    : "HDR is on (Settings → HDR), so HDR10 is offered and the PC negotiates the codec with the game."
            } else if !GPSettingsStore.hdrDisplaySupported {
                note = "HDR is on (Settings → HDR), but this display can't show HDR10, so streams stay SDR"
                    + (GPSettingsStore.hevcSupported
                        ? " — H.265 is still offered alongside your codec choice."
                        : ".")
            } else {
                note = "HDR is on (Settings → HDR), but this phone has no HDR codec path, so streams stay SDR."
            }
            dynamicStack.addArrangedSubview(gpLabel(
                note, font: GPFont.body(13),
                color: GPColor.textSecondary, lines: 0))
        }

        // Bitrate stepper card
        let bitrateCard = UIView()
        bitrateCard.accessibilityIdentifier = "control:Bitrate" // UI-21 anchor
        bitrateCard.backgroundColor = GPColor.panel
        bitrateCard.layer.cornerRadius = 16
        let stepper = GPGuardedStepper()
        stepper.minimumValue = 1
        stepper.maximumValue = 200
        stepper.stepValue = 1
        // Review-12 B-L14: clamp coherently — stepper, label
        // and any save must agree on an out-of-range stored
        // value instead of the stepper silently clamping alone.
        let effectiveBitrateKbps = min(max(cur?.bitrate?.intValue ?? 20000, 1000), 200000)
        stepper.value = Double(effectiveBitrateKbps) / 1000.0
        // A-39: the label is built from the stepper's (clamped)
        // value, so the two can never disagree; an out-of-range
        // stored value is only written back clamped on first save.
        // Review-5: label the stored value exactly — a
        // non-whole-Mb/s stored bitrate (e.g. 10500) used to
        // display truncated while the stepper held 10.5.
        let bitrateValue = gpLabel(gpFormatBitrate(effectiveBitrateKbps),
                                   font: GPFont.body(15, weight: .semibold), color: GPColor.textPrimary, lines: 1)
        bitrateValue.tag = 77
        stepper.tintColor = GPColor.accent
        stepper.accessibilityLabel = "Bitrate" // UI-10
        stepper.accessibilityIdentifier = "control:Bitrate" // UI-18/21
        stepper.addTarget(self, action: #selector(bitrateChanged(_:)), for: .valueChanged)
        let bitrateText = UIStackView(arrangedSubviews: [
            gpLabel("Bitrate", font: GPFont.body(16, weight: .semibold), color: GPColor.textPrimary, lines: 1),
            gpLabel("Higher = sharper picture", font: GPFont.body(13), color: GPColor.textSecondary, lines: 1),
        ])
        bitrateText.axis = .vertical
        bitrateText.spacing = 2
        let bitrateRow = UIStackView(arrangedSubviews: [bitrateText, bitrateValue, stepper])
        bitrateRow.axis = .horizontal
        bitrateRow.alignment = .center
        bitrateRow.spacing = 10
        bitrateRow.translatesAutoresizingMaskIntoConstraints = false
        bitrateCard.addSubview(bitrateRow)
        NSLayoutConstraint.activate([
            bitrateRow.topAnchor.constraint(equalTo: bitrateCard.topAnchor, constant: 12),
            bitrateRow.bottomAnchor.constraint(equalTo: bitrateCard.bottomAnchor, constant: -12),
            bitrateRow.leadingAnchor.constraint(equalTo: bitrateCard.leadingAnchor, constant: 16),
            bitrateRow.trailingAnchor.constraint(equalTo: bitrateCard.trailingAnchor, constant: -16),
        ])
        dynamicStack.addArrangedSubview(bitrateCard)

        // B-18: exact-count matching, like resolution/fps — an
        // out-of-list stored count (e.g. 4 or 7) gets its own
        // segment instead of displaying as a listed value and being
        // silently rewritten on first touch.
        surroundCounts = [2, 6, 8]
        let storedChannels = cur?.audioConfig?.intValue ?? 2
        if !surroundCounts.contains(storedChannels) {
            surroundCounts.append(storedChannels)
        }
        let surroundItems = surroundCounts.map { count -> String in
            switch count {
            case 2: return "Stereo"
            case 6: return "5.1"
            case 8: return "7.1"
            default: return "\(count) ch"
            }
        }
        let surround = gpSegmented(items: surroundItems)
        surround.selectedSegmentIndex = surroundCounts.firstIndex(of: storedChannels) ?? 0
        surround.addTarget(self, action: #selector(surroundChanged(_:)), for: .valueChanged)
        dynamicStack.addArrangedSubview(controlCard(title: "Surround audio", control: surround))
        // A-41: the engine clamps to the phone's physical output.
        dynamicStack.addArrangedSubview(gpLabel("Limited by your phone's audio output.",
                                                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))

        // Round-30: frame pacing was effective but unreachable.
        let pacingRow = GPSwitchRow()
        pacingRow.titleLabel.text = "Frame pacing"
        pacingRow.subtitle = "Smooths frame timing; can add a little latency"
        pacingRow.isOn = cur?.useFramePacing ?? false
        pacingRow.onToggle = { isOn in GPSettingsStore.save(useFramePacing: isOn) }
        dynamicStack.addArrangedSubview(pacingRow)

        // Why Auto — why forcing a codec is a bad idea (A-92).
        let whyCard = UIView()
        whyCard.backgroundColor = GPColor.panel
        whyCard.layer.cornerRadius = 16
        let whyStack = UIStackView(arrangedSubviews: [
            gpLabel("Why Auto?", font: GPFont.body(16, weight: .semibold), color: GPColor.textPrimary, lines: 1),
            gpLabel("Forcing H.265 made streams hang. Auto offers H.265 (when this phone can decode it) and H.264, and the PC picks — it never offers AV1, so choose AV1 above if you want it offered.",
                    font: GPFont.body(13), color: GPColor.textSecondary, lines: 0),
        ])
        whyStack.axis = .vertical
        whyStack.spacing = 4
        whyStack.translatesAutoresizingMaskIntoConstraints = false
        whyCard.addSubview(whyStack)
        NSLayoutConstraint.activate([
            whyStack.topAnchor.constraint(equalTo: whyCard.topAnchor, constant: 14),
            whyStack.bottomAnchor.constraint(equalTo: whyCard.bottomAnchor, constant: -14),
            whyStack.leadingAnchor.constraint(equalTo: whyCard.leadingAnchor, constant: 16),
            whyStack.trailingAnchor.constraint(equalTo: whyCard.trailingAnchor, constant: -16),
        ])
        dynamicStack.addArrangedSubview(whyCard)
    }

    private func controlCard(title: String, control: UIView) -> UIView {
        // UI-10/18/21: the control speaks its card title,
        // carries a stable identifier, and is the anchor
        // target for Settings' stream rows.
        control.accessibilityLabel = title
        control.accessibilityIdentifier = "control:" + title
        let card = UIView()
        card.accessibilityIdentifier = "control:" + title
        card.backgroundColor = GPColor.panel
        card.layer.cornerRadius = 16
        let stack = UIStackView(arrangedSubviews: [
            gpLabel(title, font: GPFont.body(16, weight: .semibold), color: GPColor.textPrimary, lines: 1),
            control,
        ])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
        ])
        return card
    }

    // MARK: - Actions

    @objc private func presetTapped(_ sender: GPRow) {
        gpConfirmPreset(index: sender.tag) { [weak self] in
            self?.performContentRebuild()
        }
    }

    @objc private func resolutionChanged(_ sender: UISegmentedControl) {
        guard resolutionSizes.indices.contains(sender.selectedSegmentIndex) else { return }
        let size = resolutionSizes[sender.selectedSegmentIndex]
        GPSettingsStore.save(width: size.width, height: size.height)
    }

    @objc private func frameRateChanged(_ sender: UISegmentedControl) {
        guard frameRates.indices.contains(sender.selectedSegmentIndex) else { return }
        GPSettingsStore.save(fps: frameRates[sender.selectedSegmentIndex])
    }

    @objc private func codecChanged(_ sender: UISegmentedControl) {
        guard codecPrefs.indices.contains(sender.selectedSegmentIndex) else { return }
        GPSettingsStore.save(codec: codecPrefs[sender.selectedSegmentIndex])
        // Round-31: the AV1/HDR notes under the control
        // depend on the selected codec.
        performContentRebuild()
    }

    @objc private func bitrateChanged(_ sender: UIStepper) {
        // Review-5: save the stepper's exact value — stepping
        // from a non-whole stored bitrate (10.5 -> 11.5) used
        // to truncate the half Mb/s away.
        let kbps = Int((sender.value * 1000).rounded())
        GPSettingsStore.save(bitrateKbps: kbps)
        if let card = sender.superview, let value = card.viewWithTag(77) as? UILabel {
            value.text = gpFormatBitrate(kbps)
        }
    }

    @objc private func surroundChanged(_ sender: UISegmentedControl) {
        // B-18: bounds-guarded like its sibling handlers, and reads
        // the table (which may carry an exotic stored count).
        guard surroundCounts.indices.contains(sender.selectedSegmentIndex) else { return }
        GPSettingsStore.save(audioChannels: surroundCounts[sender.selectedSegmentIndex])
    }
}

/// "20 Mb/s" / "5.5 Mb/s" — whole numbers without a decimal.
func gpFormatBitrate(_ kbps: Int) -> String {
    let mbps = Double(kbps) / 1000.0
    if mbps == mbps.rounded() {
        return "\(Int(mbps)) Mb/s"
    }
    return String(format: "%.1f Mb/s", mbps)
}

func gpSegmented(items: [String]) -> UISegmentedControl {
    let segmented = GPGuardedSegmentedControl(items: items)
    segmented.selectedSegmentTintColor = GPColor.accent
    segmented.backgroundColor = GPColor.panelRaised
    // UI-01: titles scale with Dynamic Type up to a cap that
    // shrinks as segments multiply (they cannot wrap, so an
    // uncapped AX font would truncate every title). The
    // control re-applies this itself on a text-size change.
    switch items.count {
    case 6...: segmented.gpMaxTitlePointSize = 14
    case 5: segmented.gpMaxTitlePointSize = 16
    case 4: segmented.gpMaxTitlePointSize = 18
    default: segmented.gpMaxTitlePointSize = 20
    }
    segmented.gpApplyDynamicTypeTitles()
    // UI-09: 44pt hit height (was ~32pt).
    segmented.heightAnchor.constraint(
        greaterThanOrEqualToConstant: 44).isActive = true
    return segmented
}

// MARK: - In-stream menu (v2.11)

/// The live effects the in-stream menu asks its host — the stream
/// screen — to perform. Everything else (reading and saving
/// settings) the menu does itself through GPSettingsStore, so the
/// Settings screens and the menu can never disagree about a value.
@objc protocol GPStreamPanelDelegate: AnyObject {
    func streamPanelDidChangeAspectMode(_ mode: Int)
    func streamPanelDidChangeStatsOverlay(_ on: Bool)
    /// safe-a: the live stats row exactly as the strip
    /// shows it (nil until the first stats window), for
    /// the panel's Live stats card.
    func streamPanelCurrentStatsText() -> String?
    func streamPanelDidChangeOnScreenControls()
    /// Returns true only when the restart actually happened
    /// (Review-9 B-L4: stats bitrate follows the restart).
    func streamPanelRequestsStreamRestart() -> Bool
    func streamPanelDidChangeControllerLayout(_ layout: Int)
    func streamPanelDidChangeControllerOpacity(_ percent: Double)
    func streamPanelDidChangeControllerSize(_ percent: Double)
    /// Safe-B: vibration slider moved; re-apply any held
    /// rumble at the new intensity.
    func streamPanelDidChangeVibrationIntensity(_ percent: Double)
    func streamPanelRequestsKeyboard()
    func streamPanelRequestsPaste()
    /// v2.60 group C: copy the PC clipboard to this phone
    /// (Apollo only; the stream screen explains honestly
    /// when the host cannot do it).
    func streamPanelRequestsCopyFromPC()
    /// v2.60 group C: open the Power menu over the stream.
    func streamPanelRequestsPower()
    /// v2.60: touch mode already saved by the panel; apply
    /// it to the live stream (handler + controls + zoom).
    func streamPanelDidChangeTouchMode(_ absolute: Bool)
    /// v2.60: open the position editor over the live stream.
    func streamPanelRequestsPositionEditor()
}

/// The in-stream menu: the stream screen's hamburger button opens
/// this panel over the running stream, in the shape XStreaming and
/// Better xCloud use. Aspect ratio, the stats overlay and the
/// virtual gamepad apply live. Resolution and bitrate are staged
/// behind an Apply button, because the engine negotiates them when
/// a stream connects — applying restarts the stream into the same
/// game, which keeps running on the PC.
@objc(GPStreamPanelViewController)
final class GPStreamPanelViewController: UIViewController {
    @objc weak var delegate: GPStreamPanelDelegate?
    /// Review-13 B-L17: the RUNNING stream's values, set by
    /// StreamFrame before presenting. The panel used to base
    /// "saved" (and Apply's changed check) on the settings
    /// store — if settings changed after launch, Apply lit
    /// up on open / stayed dark for a real change, and the
    /// staged values described a stream that isn't running.
    @objc var runningWidth = 0
    @objc var runningHeight = 0
    @objc var runningBitrateKbps = 0
    @objc var runningFps = 0 // safe-a

    private let backdropView = UIView()
    private let panelView = UIView()
    private var bitrateValueLabel: UILabel?
    private var applyButton: UIButton?
    /// safe-a: Live stats card label + its 1 s refresh
    /// while the panel is on screen.
    private var liveStatsLabel: UILabel?
    private var liveStatsTimer: Timer?
    /// safe-a: frame-rate segment table (30/60/90/120,
    /// plus an exotic staged rate as its own segment).
    private var frameRates: [Int] = [30, 60, 90, 120]
    /// v2.60: kept so the touch-mode toggle can refresh the
    /// controls row it invalidates (absolute hides the pad).
    private var oscRowRef: GPSwitchRow?

    /// The resolution table, built in buildContent: the standard
    /// sizes, plus the stored pair as its own segment when it sits
    /// outside the list (the A-40 rule from Stream settings).
    private var resolutionSizes: [(width: Int, height: Int)] = []

    /// Staged stream values — written to the store only by Apply.
    /// Review-16 L2: staged starts at the STORE values, the
    /// baseline below is the RUNNING stream's. When the two
    /// differ (settings changed after launch, or an earlier
    /// Apply saved but its restart failed), Apply is lit on
    /// open and applying restarts into the staged/store
    /// values — staging from the running values instead
    /// left Apply dark with no way to apply the store.
    private var stagedWidth = 0
    private var stagedHeight = 0
    private var stagedFps = 0 // safe-a
    private var stagedBitrateKbps = 0 // Review-5: exact kbps, not whole Mb/s
    /// The running stream's values (Review-13 B-L17): the
    /// baseline Apply's changed check compares staged
    /// against.
    private var savedWidth = 0
    private var savedHeight = 0
    private var savedFps = 0 // safe-a
    private var savedBitrateKbps = 0

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    // UI-15: prefer the landscape side already in use, so
    // opening the panel never flips a landscape-left holder.
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        switch UIDevice.current.orientation {
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        default: return .landscapeRight
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        backdropView.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        backdropView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(dismissTapped)))
        view.addSubview(backdropView)

        panelView.backgroundColor = GPColor.panel
        panelView.layer.cornerRadius = 20
        // UI-27: rounded corners face the screen centre in
        // both layout directions (panel anchors trailing).
        panelView.layer.maskedCorners =
            traitCollection.layoutDirection == .rightToLeft
            ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        panelView.clipsToBounds = true
        panelView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panelView)

        let scroll = GPScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsVerticalScrollIndicator = false
        panelView.addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        let panelWidth = panelView.widthAnchor.constraint(equalToConstant: 360)
        panelWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            backdropView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // UI-15: keep the panel inside the safe area so
            // controls never underlap notch/Dynamic Island.
            panelView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            panelView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            panelView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            panelWidth,
            panelView.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -24),
            scroll.topAnchor.constraint(equalTo: panelView.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: panelView.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: panelView.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panelView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40),
        ])

        buildContent(into: stack)

        // Start off-screen on its own side (UI-27: trailing
        // is left in RTL); viewDidAppear slides it in.
        let slide: CGFloat = traitCollection.layoutDirection == .rightToLeft
            ? -380 : 380
        panelView.transform = UIAccessibility.isReduceMotionEnabled
            ? .identity // UI-19: no slide under Reduce Motion
            : CGAffineTransform(translationX: slide, y: 0)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25,
                       delay: 0, options: [.curveEaseOut]) {
            self.panelView.transform = .identity
        }
        // safe-a: refresh the Live stats card once a
        // second while the panel is up (the strip's own
        // cadence); stopped in viewWillDisappear so the
        // timer never retains a dismissed panel.
        refreshLiveStats()
        if liveStatsTimer == nil {
            liveStatsTimer = Timer.scheduledTimer(
                withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.refreshLiveStats()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        liveStatsTimer?.invalidate()
        liveStatsTimer = nil
    }

    private func refreshLiveStats() {
        guard let label = liveStatsLabel else { return }
        label.text = delegate?.streamPanelCurrentStatsText()
            ?? "Waiting for the first stats window…"
    }

    private func buildContent(into stack: UIStackView) {
        // Header: title + close.
        let header = UIStackView()
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = 10
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let closeButton = GPGuardedButton(type: .system)
        closeButton.setTitle("✕", for: .normal)
        closeButton.setTitleColor(GPColor.textPrimary, for: .normal)
        closeButton.titleLabel?.font = GPFont.body(17, weight: .semibold)
        // UI-09/10/15: 44pt target with a spoken label —
        // the VoiceOver equivalent of backdrop tap-dismiss.
        closeButton.accessibilityLabel = "Close stream menu"
        closeButton.contentEdgeInsets = UIEdgeInsets(
            top: 10, left: 14, bottom: 10, right: 14)
        closeButton.heightAnchor.constraint(
            greaterThanOrEqualToConstant: 44).isActive = true
        closeButton.widthAnchor.constraint(
            greaterThanOrEqualToConstant: 44).isActive = true
        closeButton.addTarget(self, action: #selector(dismissTapped), for: .touchUpInside)
        header.addArrangedSubview(gpLabel("Stream menu", font: GPFont.display(19, weight: .bold),
                                          color: GPColor.textPrimary, lines: 1))
        header.addArrangedSubview(spacer)
        header.addArrangedSubview(closeButton)
        stack.addArrangedSubview(header)

        // Display: aspect applies live, so it is not staged.
        stack.addArrangedSubview(gpSectionHeader("Display"))
        let aspect = gpSegmented(items: ["Fit", "Fill", "Stretch", "16:9", "4:3", "21:9"])
        aspect.selectedSegmentIndex = min(max(GPSettingsStore.displayAspectMode, 0), 5)
        aspect.addTarget(self, action: #selector(aspectChanged(_:)), for: .valueChanged)
        stack.addArrangedSubview(gpStreamPanelCard(title: "Aspect ratio", control: aspect))

        // Controller (v2.18): the layout choice applies live and,
        // like the aspect mode, is a device preference — so it
        // sits above the settings-record guard below and works
        // even when that record is missing.
        stack.addArrangedSubview(gpSectionHeader("Controller"))
        let layout = gpSegmented(items: ["PS5", "Xbox"])
        // v2.60 group C: a per-game layout override is what
        // this stream started with — show that, not the
        // global the override deliberately left alone.
        let activeLayout = UserDefaults.standard
            .object(forKey: GPPerGameSettings.activeLayoutKey) as? NSNumber
        layout.selectedSegmentIndex = min(max(
            activeLayout?.intValue ?? GPSettingsStore.controllerLayout, 0), 1)
        layout.addTarget(self, action: #selector(layoutChanged(_:)), for: .valueChanged)
        stack.addArrangedSubview(gpStreamPanelCard(title: "Controller layout", control: layout))

        // v2.59: controller opacity applies live while the
        // panel is open, so she can judge it against the game
        // behind the panel and after closing it.
        // Safe-B: with a per-game override running, opacity
        // and size belong to that game (the layout rule):
        // the sliders show the effective per-game value and
        // edits update the game, not the globals. Without
        // an override they write the globals as before.
        let activeOpacity = UserDefaults.standard
            .object(forKey: GPPerGameSettings.activeOpacityKey) as? NSNumber
        stack.addArrangedSubview(gpControllerOpacityCard(
            value: activeOpacity?.doubleValue) { [weak self] percent in
            if GPPerGameSettings.updateActiveStreamOverride(
                opacityPercent: Int(percent.rounded())) {
                UserDefaults.standard.set(
                    Int(percent.rounded()),
                    forKey: GPPerGameSettings.activeOpacityKey)
            } else {
                GPSettingsStore.controllerOpacityPercent = percent
            }
            self?.delegate?.streamPanelDidChangeControllerOpacity(percent)
        })
        let activeSize = UserDefaults.standard
            .object(forKey: GPPerGameSettings.activeSizeKey) as? NSNumber
        stack.addArrangedSubview(gpControllerSizeCard(
            value: activeSize?.doubleValue) { [weak self] percent in
            if GPPerGameSettings.updateActiveStreamOverride(
                sizePercent: Int(percent.rounded())) {
                UserDefaults.standard.set(
                    Int(percent.rounded()),
                    forKey: GPPerGameSettings.activeSizeKey)
            } else {
                GPSettingsStore.controllerSizePercent = percent
            }
            self?.delegate?.streamPanelDidChangeControllerSize(percent)
        })

        // Safe-B: stick feel + vibration apply live (the
        // input paths read the store on every event) and
        // stay global — per-game touch controls are
        // layout/opacity/size/positions only.
        stack.addArrangedSubview(gpControllerDeadZoneCard { percent in
            GPSettingsStore.controllerDeadZonePercent = percent
        })
        stack.addArrangedSubview(gpControllerSensitivityCard { percent in
            GPSettingsStore.controllerSensitivityPercent = percent
        })
        stack.addArrangedSubview(gpVibrationIntensityCard { [weak self] percent in
            GPSettingsStore.vibrationIntensityPercent = percent
            self?.delegate?.streamPanelDidChangeVibrationIntensity(percent)
        })

        // v2.60: position editor over the live stream.
        let moveButton = gpSecondaryButton("Move controls…")
        moveButton.addTarget(self, action: #selector(moveControlsTapped), for: .touchUpInside)
        stack.addArrangedSubview(moveButton)

        // Typing (v2.18): the iPhone keyboard over the stream —
        // what she types is sent to the PC.
        stack.addArrangedSubview(gpSectionHeader("Typing"))
        // v2.60: phone keyboard or the full PC keyboard
        // (Esc, F1-F12, arrows, Ctrl/Alt/Win). The keyboard's
        // own toolbar carries the same toggle.
        let keyboardType = gpSegmented(items: ["Phone keyboard", "PC keyboard"])
        keyboardType.selectedSegmentIndex = GPSettingsStore.keyboardMode
        keyboardType.addTarget(self, action: #selector(keyboardTypeChanged(_:)), for: .valueChanged)
        stack.addArrangedSubview(gpStreamPanelCard(title: "Keyboard type", control: keyboardType))
        let keyboardButton = gpPrimaryButton("Open keyboard")
        keyboardButton.addTarget(self, action: #selector(openKeyboardTapped), for: .touchUpInside)
        keyboardButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true // UI-01: minimum, grows with text
        stack.addArrangedSubview(keyboardButton)

        // Paste (v2.25): type the iPhone clipboard into the PC —
        // Moonlight has no clipboard sync, so this sends the text
        // as keystrokes instead.
        let pasteButton = gpPrimaryButton("Paste clipboard")
        pasteButton.addTarget(self, action: #selector(pasteClipboardTapped), for: .touchUpInside)
        pasteButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true // UI-01: minimum, grows with text
        stack.addArrangedSubview(pasteButton)

        // Copy from PC (v2.60 group C): the other direction.
        // Apollo hosts can serve their clipboard; stock
        // Sunshine cannot, and the stream screen says so
        // plainly instead of pretending.
        let copyButton = gpSecondaryButton("Copy from PC")
        copyButton.addTarget(self, action: #selector(copyFromPCTapped), for: .touchUpInside)
        copyButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true // UI-01: minimum, grows with text
        stack.addArrangedSubview(copyButton)
        stack.addArrangedSubview(gpLabel(
            "Paste types this phone's clipboard into the PC. Copy from PC brings the PC's clipboard here (Apollo hosts only).",
            font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))

        // Power (v2.60 group C): sleep/shutdown/restart via
        // the PC's own power entries or Apollo server
        // commands; the stream screen builds the menu and
        // confirms before anything is sent.
        stack.addArrangedSubview(gpSectionHeader("Power"))
        let powerButton = gpSecondaryButton("Power…")
        powerButton.addTarget(self, action: #selector(powerTapped), for: .touchUpInside)
        powerButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true // UI-01: minimum, grows with text
        stack.addArrangedSubview(powerButton)

        // Live stats (safe-a): the full stats row, live,
        // with the definitions the strip has no room for.
        // Above the settings-record guard — it is display
        // only and works without that record.
        stack.addArrangedSubview(gpSectionHeader("Live stats"))
        let statsCard = UIView()
        statsCard.backgroundColor = GPColor.panelRaised
        statsCard.layer.cornerRadius = 16
        let statsText = gpLabel("Waiting for the first stats window…",
                                font: GPFont.body(13, weight: .semibold),
                                color: GPColor.textPrimary, lines: 0)
        statsText.font = UIFont.monospacedDigitSystemFont(
            ofSize: 13, weight: .semibold)
        liveStatsLabel = statsText
        statsText.translatesAutoresizingMaskIntoConstraints = false
        statsCard.addSubview(statsText)
        NSLayoutConstraint.activate([
            statsText.topAnchor.constraint(
                equalTo: statsCard.topAnchor, constant: 14),
            statsText.bottomAnchor.constraint(
                equalTo: statsCard.bottomAnchor, constant: -14),
            statsText.leadingAnchor.constraint(
                equalTo: statsCard.leadingAnchor, constant: 16),
            statsText.trailingAnchor.constraint(
                equalTo: statsCard.trailingAnchor, constant: -16),
        ])
        stack.addArrangedSubview(statsCard)
        stack.addArrangedSubview(gpLabel(
            "RTT/Jitter are the engine's round-trip estimate and its variance. FD is frames dropped by the network; Loss stays — because the engine doesn't report packet-level loss. The Mb/s figure is the live received video bitrate, not the configured one. Dec is the time to hand each frame to the decoder and Ren the wait before it — the phone's display layer doesn't report its internal decode/display time, so those two are the parts GameParks can measure. Host is the PC's own processing time, — when the PC doesn't report it.",
            font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))

        // A-18, same as the Settings screens: no settings record,
        // no silent no-op saves — say so and offer only what works
        // without the record (the aspect mode above).
        guard let cur = GPSettingsStore.current() else {
            stack.addArrangedSubview(GPSettingsStore.settingsUnavailableView())
            return
        }

        // Review-13 B-L17: the baseline is the running
        // stream. Review-16 L2: staged starts at the store
        // values, so store != running lights Apply on open
        // (and the controls show what Apply will restart
        // into) instead of staging the running values and
        // leaving the store unapplyable.
        savedWidth = runningWidth > 0 ? runningWidth : (cur.width?.intValue ?? 1920)
        savedHeight = runningHeight > 0 ? runningHeight : (cur.height?.intValue ?? 1080)
        savedBitrateKbps = min(max(runningBitrateKbps > 0
            ? runningBitrateKbps : (cur.bitrate?.intValue ?? 20000), 1000), 200000)
        // safe-a: frame rate stages exactly like
        // resolution/bitrate — baseline is the running
        // stream, staged starts at the store (or the
        // running values under a per-game override).
        savedFps = min(max(runningFps > 0
            ? runningFps : (cur.framerate?.intValue ?? 60), 1), 240)
        // v2.60 group C: with a per-game override running,
        // the store holds the GLOBAL values this game
        // deliberately does not use — staging from the
        // store lit Apply on open and Apply would have
        // overwritten the override with the globals. Stage
        // from the running values instead; Apply then
        // edits the override (see applyTapped).
        let perGameActive = GPPerGameSettings.activeStreamHasOverride
        stagedWidth = perGameActive ? savedWidth
            : (cur.width?.intValue ?? savedWidth)
        stagedHeight = perGameActive ? savedHeight
            : (cur.height?.intValue ?? savedHeight)
        stagedFps = min(max(perGameActive ? savedFps
            : (cur.framerate?.intValue ?? savedFps), 1), 240)

        // Stream: resolution, frame rate + bitrate, staged
        // behind Apply.
        stack.addArrangedSubview(gpSectionHeader("Stream"))
        if perGameActive {
            stack.addArrangedSubview(gpLabel(
                "Per-game settings are active for this game — resolution, frame rate, bitrate, layout, opacity, size and moved controls here update this game's settings, not the global ones.",
                font: GPFont.body(13, weight: .semibold),
                color: GPColor.accent, lines: 0))
        }
        resolutionSizes = [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160)]
        let standardSizes = resolutionSizes
        // Review-16 L2: the staged (store) pair gets its own
        // segment when non-standard, so the selected segment
        // is the staged size Apply would use.
        if !resolutionSizes.contains(where: { $0.width == stagedWidth && $0.height == stagedHeight }) {
            resolutionSizes.append((stagedWidth, stagedHeight))
        }
        let resolutionItems = resolutionSizes.map { size -> String in
            if standardSizes.contains(where: { $0.width == size.width && $0.height == size.height }) {
                return size.height == 2160 ? "4K" : "\(size.height)p"
            }
            return "\(size.width)×\(size.height)"
        }
        let resolution = gpSegmented(items: resolutionItems)
        resolution.selectedSegmentIndex = resolutionSizes.firstIndex(where: { $0.width == stagedWidth && $0.height == stagedHeight }) ?? 1
        resolution.addTarget(self, action: #selector(resolutionChanged(_:)), for: .valueChanged)
        stack.addArrangedSubview(gpStreamPanelCard(title: "Resolution", control: resolution))

        // Frame rate (safe-a): 30/60/90/120, the same
        // table Settings and per-game settings offer, plus
        // an exotic staged rate as its own segment so it
        // round-trips instead of being silently rewritten.
        frameRates = [30, 60, 90, 120]
        if !frameRates.contains(stagedFps) {
            frameRates.append(stagedFps)
            frameRates.sort()
        }
        let frameRate = gpSegmented(items: frameRates.map { "\($0)" })
        frameRate.selectedSegmentIndex =
            frameRates.firstIndex(of: stagedFps) ?? 1
        // Same rule as Stream settings: rates above this
        // display's maximum are clamped by the engine at
        // launch — disable them (unless already staged)
        // instead of offering a silently ineffective choice.
        for (index, rate) in frameRates.enumerated()
        where rate > GPSettingsStore.displayMaxFps && rate != stagedFps {
            frameRate.setEnabled(false, forSegmentAt: index)
        }
        frameRate.addTarget(self, action: #selector(frameRateChanged(_:)),
                            for: .valueChanged)
        stack.addArrangedSubview(gpStreamPanelCard(
            title: "Frame rate", control: frameRate))
        if stagedFps > GPSettingsStore.displayMaxFps {
            stack.addArrangedSubview(gpLabel(
                "This display shows at most \(GPSettingsStore.displayMaxFps) fps, so streams run at \(GPSettingsStore.displayMaxFps) fps even though \(stagedFps) is selected.",
                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        }

        // Bitrate stepper card — the Stream settings screen's shape.
        let bitrateCard = UIView()
        bitrateCard.backgroundColor = GPColor.panelRaised
        bitrateCard.layer.cornerRadius = 16
        let stepper = GPGuardedStepper()
        stepper.minimumValue = 1
        stepper.maximumValue = 200
        stepper.stepValue = 1
        // Review-12 B-L14: staged value clamped to the stepper
        // range so stepper/label/staged/Apply all agree.
        // Review-16 L2: staged bitrate starts at the store
        // value, like the staged resolution above.
        let clampedStagedKbps = min(max(perGameActive
            ? savedBitrateKbps
            : (cur.bitrate?.intValue ?? savedBitrateKbps), 1000), 200000)
        stepper.value = Double(clampedStagedKbps) / 1000.0
        stepper.tintColor = GPColor.accent
        stepper.accessibilityLabel = "Bitrate" // UI-10
        stepper.accessibilityIdentifier = "control:Bitrate" // UI-18/21
        stepper.addTarget(self, action: #selector(bitrateChanged(_:)), for: .valueChanged)
        // Review-5: the staged value starts at the saved kbps
        // exactly. Staging whole Mb/s made Apply light up on
        // open (10500 staged as 10000) and truncated the
        // bitrate if tapped. The label shows the saved value.
        stagedBitrateKbps = clampedStagedKbps
        let bitrateValue = gpLabel(gpFormatBitrate(clampedStagedKbps),
                                   font: GPFont.body(15, weight: .semibold), color: GPColor.textPrimary, lines: 1)
        bitrateValueLabel = bitrateValue
        let bitrateText = UIStackView(arrangedSubviews: [
            gpLabel("Bitrate", font: GPFont.body(16, weight: .semibold), color: GPColor.textPrimary, lines: 1),
            gpLabel("Higher = sharper picture", font: GPFont.body(13), color: GPColor.textSecondary, lines: 1),
        ])
        bitrateText.axis = .vertical
        bitrateText.spacing = 2
        let bitrateRow = UIStackView(arrangedSubviews: [bitrateText, bitrateValue, stepper])
        bitrateRow.axis = .horizontal
        bitrateRow.alignment = .center
        bitrateRow.spacing = 10
        bitrateRow.translatesAutoresizingMaskIntoConstraints = false
        bitrateCard.addSubview(bitrateRow)
        NSLayoutConstraint.activate([
            bitrateRow.topAnchor.constraint(equalTo: bitrateCard.topAnchor, constant: 12),
            bitrateRow.bottomAnchor.constraint(equalTo: bitrateCard.bottomAnchor, constant: -12),
            bitrateRow.leadingAnchor.constraint(equalTo: bitrateCard.leadingAnchor, constant: 16),
            bitrateRow.trailingAnchor.constraint(equalTo: bitrateCard.trailingAnchor, constant: -16),
        ])
        stack.addArrangedSubview(bitrateCard)

        stack.addArrangedSubview(gpLabel("Resolution, frame rate and bitrate apply by restarting the stream — your game keeps running on the PC.",
                                         font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        let apply = gpPrimaryButton("Apply & restart stream")
        apply.addTarget(self, action: #selector(applyTapped), for: .touchUpInside)
        apply.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true // UI-01: minimum, grows with text
        applyButton = apply
        stack.addArrangedSubview(apply)
        refreshApply()

        // Overlay: both toggles apply live and persist.
        stack.addArrangedSubview(gpSectionHeader("Overlay"))
        let statsRow = GPSwitchRow()
        statsRow.backgroundColor = GPColor.panelRaised
        statsRow.titleLabel.text = "Stats overlay"
        statsRow.subtitle = "RTT · fps · jitter · live bitrate, live in the corner"
        statsRow.isOn = cur.statsOverlay
        statsRow.onToggle = { [weak self, weak statsRow] isOn in
            GPSettingsStore.save(statsOverlay: isOn)
            // Review-13 B-L17: row + strip follow what
            // actually persisted, not the tap, if save failed.
            let actual = GPSettingsStore.current()?.statsOverlay ?? isOn
            statsRow?.isOn = actual
            self?.delegate?.streamPanelDidChangeStatsOverlay(actual)
        }
        stack.addArrangedSubview(statsRow)

        let oscRow = GPSwitchRow()
        oscRow.backgroundColor = GPColor.panelRaised
        oscRow.titleLabel.text = "On-screen controls"
        let oscLevel = cur.onscreenControls?.intValue ?? 0
        // Round-30: absolute touch forces OSC off in the
        // engine — say so here instead of showing On.
        if cur.absoluteTouchMode {
            oscRow.subtitle = "Hidden — absolute touch is on (Settings → Touch mode)"
            oscRow.isOn = false
            oscRow.isUserInteractionEnabled = false
            // Round-31: disabled for VoiceOver too.
            oscRow.isEnabled = false
            oscRow.accessibilityTraits.insert(.notEnabled)
            oscRow.alpha = 0.55
        } else {
            oscRow.subtitle = GPSettingsViewController.oscSubtitle(level: oscLevel)
            oscRow.isOn = oscLevel != 0
        }
        oscRow.onToggle = { [weak self, weak oscRow] isOn in
            // The Settings screen's own logic, verbatim: turning
            // off stashes the level; turning on restores it (or
            // Auto when nothing was stashed).
            if isOn {
                let stored = UserDefaults.standard.integer(forKey: "GPOscPreviousLevel")
                // Review-12 B-L14: clamp a corrupt/exotic stash.
                GPSettingsStore.save(onscreenControls: (1...3).contains(stored) ? stored : 1)
            } else {
                let current = GPSettingsStore.current()?.onscreenControls?.intValue ?? 0
                if (1...3).contains(current) {
                    UserDefaults.standard.set(current, forKey: "GPOscPreviousLevel")
                }
                GPSettingsStore.save(onscreenControls: 0)
            }
            let newLevel = GPSettingsStore.current()?.onscreenControls?.intValue ?? 0
            oscRow?.isOn = newLevel != 0 // Review-13 B-L17
            oscRow?.subtitle = GPSettingsViewController.oscSubtitle(level: newLevel)
            self?.delegate?.streamPanelDidChangeOnScreenControls()
        }
        oscRowRef = oscRow
        stack.addArrangedSubview(oscRow)

        // Audit IN-24: level choice mid-stream, not just
        // on/off. With a per-game override running the
        // choice belongs to that game (IN-23).
        let oscLevelControl = gpSegmented(items: ["Off", "Auto", "Simple", "Full"])
        let gpActiveOsc = UserDefaults.standard.object(
            forKey: GPPerGameSettings.activeOscLevelKey) as? NSNumber
        let gpShownLevel = gpActiveOsc?.intValue ?? oscLevel
        oscLevelControl.selectedSegmentIndex =
            (0...3).contains(gpShownLevel) ? gpShownLevel : 1
        oscLevelControl.isEnabled = !cur.absoluteTouchMode
        oscLevelControl.alpha = cur.absoluteTouchMode ? 0.55 : 1
        oscLevelControl.addTarget(self, action: #selector(oscLevelChanged(_:)),
                                  for: .valueChanged)
        stack.addArrangedSubview(gpStreamPanelCard(
            title: "On-screen controls level", control: oscLevelControl))

        // v2.60: touch mode, live — the same setting as
        // Settings → Touch mode. Absolute sends touches
        // straight to the PC pointer (and hides the pad);
        // Relative is the trackpad-style drag.
        stack.addArrangedSubview(gpSectionHeader("Touch"))
        let touchMode = gpSegmented(items: ["Relative", "Absolute"])
        // Audit D-25: show this game's touch mode when it
        // has one (transient launch key), else global.
        let activeTouch = UserDefaults.standard
            .object(forKey: GPPerGameSettings.activeTouchKey) as? NSNumber
        touchMode.selectedSegmentIndex =
            activeTouch?.intValue ?? (cur.absoluteTouchMode ? 1 : 0)
        touchMode.addTarget(self, action: #selector(touchModeChanged(_:)), for: .valueChanged)
        stack.addArrangedSubview(gpStreamPanelCard(title: "Touchpad mode", control: touchMode))
        stack.addArrangedSubview(gpLabel(
            "Absolute: tap where the PC pointer should go; the on-screen controls hide. Relative: drag to move the pointer, like a trackpad.",
            font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
    }

    private func refreshApply() {
        let changed = stagedWidth != savedWidth || stagedHeight != savedHeight
            || stagedFps != savedFps
            || stagedBitrateKbps != savedBitrateKbps
        applyButton?.isEnabled = changed
        applyButton?.alpha = changed ? 1.0 : 0.45
    }

    // MARK: - Actions

    @objc private func dismissTapped() {
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled)
    }

    @objc private func aspectChanged(_ sender: UISegmentedControl) {
        GPSettingsStore.displayAspectMode = sender.selectedSegmentIndex
        delegate?.streamPanelDidChangeAspectMode(sender.selectedSegmentIndex)
    }

    @objc private func layoutChanged(_ sender: UISegmentedControl) {
        // v2.60 group C: with a per-game override running,
        // the layout choice belongs to that game (and the
        // transient key the next stream build reads), not
        // the global layout every other game uses.
        if GPPerGameSettings.updateActiveStreamOverride(
            layout: sender.selectedSegmentIndex) {
            UserDefaults.standard.set(
                sender.selectedSegmentIndex,
                forKey: GPPerGameSettings.activeLayoutKey)
        } else {
            GPSettingsStore.controllerLayout = sender.selectedSegmentIndex
        }
        delegate?.streamPanelDidChangeControllerLayout(sender.selectedSegmentIndex)
    }

    @objc private func copyFromPCTapped() {
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { [weak self] in
            self?.delegate?.streamPanelRequestsCopyFromPC()
        }
    }

    @objc private func powerTapped() {
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { [weak self] in
            self?.delegate?.streamPanelRequestsPower()
        }
    }

    @objc private func openKeyboardTapped() {
        // The panel leaves first so the keyboard comes up over
        // the stream itself, then asks on its way out — the same
        // pattern as Apply & restart stream.
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { [weak self] in
            self?.delegate?.streamPanelRequestsKeyboard()
        }
    }

    @objc private func moveControlsTapped() {
        // Same pattern as Open keyboard: panel leaves first,
        // editor opens over the stream itself.
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { [weak self] in
            self?.delegate?.streamPanelRequestsPositionEditor()
        }
    }

    @objc private func keyboardTypeChanged(_ sender: UISegmentedControl) {
        GPSettingsStore.keyboardMode = sender.selectedSegmentIndex
    }

    @objc private func oscLevelChanged(_ sender: UISegmentedControl) {
        guard (0...3).contains(sender.selectedSegmentIndex) else { return }
        let level = sender.selectedSegmentIndex
        if level > 0 {
            UserDefaults.standard.set(level, forKey: "GPOscPreviousLevel")
        }
        if GPPerGameSettings.updateActiveStreamOverride(oscLevel: level) {
            UserDefaults.standard.set(
                level, forKey: GPPerGameSettings.activeOscLevelKey)
        } else {
            GPSettingsStore.save(onscreenControls: level)
        }
        if let oscRow = oscRowRef {
            oscRow.isOn = level != 0
            oscRow.subtitle = GPSettingsViewController.oscSubtitle(level: level)
        }
        delegate?.streamPanelDidChangeOnScreenControls()
    }

    @objc private func touchModeChanged(_ sender: UISegmentedControl) {
        let absolute = sender.selectedSegmentIndex == 1
        // Audit D-25/IN-23: with a per-game override
        // running, touch mode belongs to that game.
        if GPPerGameSettings.updateActiveStreamOverride(
            touchAbsolute: absolute ? 1 : 0) {
            UserDefaults.standard.set(
                absolute ? 1 : 0,
                forKey: GPPerGameSettings.activeTouchAbsoluteKey)
            if let oscRow = oscRowRef {
                if absolute {
                    oscRow.subtitle = "Hidden — absolute touch is on (Settings → Touch mode)"
                    oscRow.isOn = false
                    oscRow.isUserInteractionEnabled = false
                    oscRow.isEnabled = false
                    oscRow.accessibilityTraits.insert(.notEnabled)
                    oscRow.alpha = 0.55
                } else {
                    let level = GPSettingsStore.current()?.onscreenControls?.intValue ?? 0
                    oscRow.subtitle = GPSettingsViewController.oscSubtitle(level: level)
                    oscRow.isOn = level != 0
                    oscRow.isUserInteractionEnabled = true
                    oscRow.isEnabled = true
                    oscRow.accessibilityTraits.remove(.notEnabled)
                    oscRow.alpha = 1
                }
            }
            delegate?.streamPanelDidChangeTouchMode(absolute)
            return
        }
        guard GPSettingsStore.save(absoluteTouchMode: absolute) else {
            // Save failed: snap back to what is persisted.
            sender.selectedSegmentIndex =
                (GPSettingsStore.current()?.absoluteTouchMode ?? false) ? 1 : 0
            return
        }
        // The controls row's truth changed with the mode.
        if let oscRow = oscRowRef {
            if absolute {
                oscRow.subtitle = "Hidden — absolute touch is on (Settings → Touch mode)"
                oscRow.isOn = false
                oscRow.isUserInteractionEnabled = false
                oscRow.isEnabled = false
                oscRow.accessibilityTraits.insert(.notEnabled)
                oscRow.alpha = 0.55
            } else {
                let level = GPSettingsStore.current()?.onscreenControls?.intValue ?? 0
                oscRow.subtitle = GPSettingsViewController.oscSubtitle(level: level)
                oscRow.isOn = level != 0
                oscRow.isUserInteractionEnabled = true
                oscRow.isEnabled = true
                oscRow.accessibilityTraits.remove(.notEnabled)
                oscRow.alpha = 1
            }
        }
        delegate?.streamPanelDidChangeTouchMode(absolute)
    }

    @objc private func pasteClipboardTapped() {
        // Same pattern: the panel leaves first so she sees the
        // text land in the stream, then the paste is typed in.
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { [weak self] in
            self?.delegate?.streamPanelRequestsPaste()
        }
    }

    @objc private func resolutionChanged(_ sender: UISegmentedControl) {
        guard resolutionSizes.indices.contains(sender.selectedSegmentIndex) else { return }
        let size = resolutionSizes[sender.selectedSegmentIndex]
        stagedWidth = size.width
        stagedHeight = size.height
        refreshApply()
    }

    @objc private func frameRateChanged(_ sender: UISegmentedControl) {
        guard frameRates.indices.contains(sender.selectedSegmentIndex)
        else { return }
        stagedFps = frameRates[sender.selectedSegmentIndex]
        refreshApply()
    }

    @objc private func bitrateChanged(_ sender: UIStepper) {
        stagedBitrateKbps = Int((sender.value * 1000).rounded())
        bitrateValueLabel?.text = gpFormatBitrate(stagedBitrateKbps)
        refreshApply()
    }

    private var applyInFlight = false // Review-14 B-F6

    @objc private func applyTapped() {
        // Review-14 B-F6: unchanged / double-tap guard, and the
        // restart happens only after a CONFIRMED save. A failed
        // save keeps the panel open with a plain error instead
        // of restarting into the old values as if applied.
        guard !applyInFlight,
              stagedWidth != savedWidth || stagedHeight != savedHeight
                || stagedFps != savedFps
                || stagedBitrateKbps != savedBitrateKbps else { return }
        applyInFlight = true
        applyButton?.isEnabled = false
        // Audit R-04: write only the fields that actually
        // changed against the running baseline. Passing
        // every staged value pinned the unchanged
        // resolution/FPS/bitrate (which may have come from
        // the globals) into a per-game override, cutting
        // the game off from later global changes.
        let resolutionChanged = stagedWidth != savedWidth
            || stagedHeight != savedHeight
        // v2.60 group C: a per-game override absorbs the
        // change; the globals are written only when this
        // game has no override, exactly as before.
        let saved = GPPerGameSettings.updateActiveStreamOverride(
                width: resolutionChanged ? stagedWidth : nil,
                height: resolutionChanged ? stagedHeight : nil,
                fps: stagedFps != savedFps ? stagedFps : nil,
                bitrateKbps: stagedBitrateKbps != savedBitrateKbps
                    ? stagedBitrateKbps : nil)
            // The global save still writes every staged
            // value: staged starts at the store, and Apply
            // is how a store/running difference is settled.
            || GPSettingsStore.save(width: stagedWidth, height: stagedHeight,
                                    fps: stagedFps,
                                    bitrateKbps: stagedBitrateKbps)
        guard saved else {
            applyInFlight = false
            refreshApply()
            let alert = UIAlertController(
                title: "Couldn't save",
                message: "Those stream settings couldn't be saved, so the stream wasn't restarted. Try again.",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            if presentedViewController == nil, !isBeingDismissed {
                present(alert, animated: true)
            }
            return
        }
        savedWidth = stagedWidth
        savedHeight = stagedHeight
        savedFps = stagedFps
        savedBitrateKbps = stagedBitrateKbps
        refreshApply()
        // The restart swaps the stream screen under this panel, so
        // the panel leaves first and asks on its way out.
        // Review-9 B-L4: the stats session's bitrate (Review-7
        // segment split) moves only once the restart is
        // confirmed — a failed restart keeps streaming at the
        // old bitrate, and stats must keep saying so.
        let bitrateKbps = stagedBitrateKbps
        let panelDelegate = delegate
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) {
            if panelDelegate?.streamPanelRequestsStreamRestart() == true {
                GPStats.shared.updateActiveBitrate(bitrateKbps)
            }
        }
    }
}

/// A titled control card for the stream panel — the Stream
/// settings screen's card shape, in the raised tone that sits on
/// the panel's own background.
func gpStreamPanelCard(title: String, control: UIView) -> UIView {
    // UI-10/18: control speaks its card title + stable id.
    if control.accessibilityLabel == nil {
        control.accessibilityLabel = title
    }
    if (control.accessibilityIdentifier?.isEmpty ?? true) {
        control.accessibilityIdentifier = "control:" + title
    }
    let card = UIView()
    card.backgroundColor = GPColor.panelRaised
    card.layer.cornerRadius = 16
    let stack = UIStackView(arrangedSubviews: [
        // UI-01: card title wraps at AX sizes, card grows.
        gpLabel(title, font: GPFont.body(16, weight: .semibold), color: GPColor.textPrimary, lines: 0),
        control,
    ])
    stack.axis = .vertical
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(stack)
    NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
        stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
        stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
    ])
    return card
}


/// v2.59: a titled percent-slider card, shared by Settings
/// and the stream menu so both show and write the same value.
func gpPercentSliderCard(title: String, subtitle: String,
                         minimum: Float, maximum: Float, value: Double,
                         onChange: @escaping (Double) -> Void) -> UIView {
    let card = UIView()
    card.backgroundColor = GPColor.panelRaised
    card.layer.cornerRadius = 16
    let valueLabel = gpLabel("\(Int(value.rounded()))%",
                             font: GPFont.body(15, weight: .semibold),
                             color: GPColor.textPrimary, lines: 1)
    let titleLabel = gpLabel(title, font: GPFont.body(16, weight: .semibold),
                             color: GPColor.textPrimary, lines: 0)
    // UI-01: title wraps/grows; the % value never truncates.
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    let titleRow = UIStackView(arrangedSubviews: [titleLabel, valueLabel])
    titleRow.axis = .horizontal
    titleRow.alignment = .center
    titleRow.spacing = 10
    let slider = GPOpacitySlider()
    slider.minimumValue = minimum
    slider.maximumValue = maximum
    slider.value = Float(value)
    slider.minimumTrackTintColor = GPColor.accent
    slider.accessibilityLabel = title
    slider.accessibilityIdentifier = "control:" + title // UI-18
    slider.onChange = { percent in
        valueLabel.text = "\(Int(percent.rounded()))%"
        onChange(percent)
    }
    let stack = UIStackView(arrangedSubviews: [
        titleRow,
        gpLabel(subtitle, font: GPFont.body(13),
                color: GPColor.textSecondary, lines: 0),
        slider,
    ])
    stack.axis = .vertical
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(stack)
    NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
        stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
        stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
        slider.heightAnchor.constraint(greaterThanOrEqualToConstant: 44), // UI-01: was fixed 36
    ])
    return card
}

/// Controller opacity: 70% is the shipped look; higher
/// strengthens the translucent artwork, lower fades it.
/// `value` lets the stream menu show a per-game opacity
/// instead of the global (Safe-B); nil is the global.
func gpControllerOpacityCard(value: Double? = nil,
                             onChange: @escaping (Double) -> Void) -> UIView {
    gpPercentSliderCard(
        title: "Controller opacity",
        subtitle: "70% is the current look — higher makes the controller stronger over the game, lower makes it fainter.",
        minimum: 20, maximum: 100,
        value: value ?? GPSettingsStore.controllerOpacityPercent,
        onChange: onChange)
}

/// Controller size: 100% is the shipped layout exactly.
func gpControllerSizeCard(value: Double? = nil,
                          onChange: @escaping (Double) -> Void) -> UIView {
    gpPercentSliderCard(
        title: "Controller size",
        subtitle: "100% is the current size — higher makes every button and stick bigger, lower makes them smaller. On narrow screens the top end is capped so every control stays reachable on screen.",
        minimum: 70, maximum: 130,
        value: value ?? GPSettingsStore.controllerSizePercent,
        onChange: onChange)
}

/// Safe-B: stick dead zone. 10% is the on-screen
/// sticks' shipped dead zone; a physical pad adopts
/// the value once this slider is moved (it shipped
/// with none, and the default must not change it).
func gpControllerDeadZoneCard(onChange: @escaping (Double) -> Void) -> UIView {
    gpPercentSliderCard(
        title: "Stick dead zone",
        subtitle: "10% is the current on-screen dead zone — higher ignores more small stick movement, lower reacts sooner. A connected controller uses this too once you move it.",
        minimum: 0, maximum: 30,
        value: GPSettingsStore.controllerDeadZonePercent,
        onChange: onChange)
}

/// Safe-B: stick sensitivity, 100% shipped exactly.
func gpControllerSensitivityCard(onChange: @escaping (Double) -> Void) -> UIView {
    gpPercentSliderCard(
        title: "Stick sensitivity",
        subtitle: "100% is the current response — higher reaches full stick sooner, lower is gentler. Applies to the on-screen sticks and a connected controller.",
        minimum: 50, maximum: 150,
        value: GPSettingsStore.controllerSensitivityPercent,
        onChange: onChange)
}

/// Safe-B: vibration intensity, 100% shipped pad
/// strength; moving it also turns on phone vibration
/// for on-screen play (the phone never vibrated
/// before), 0% turns vibration off.
func gpVibrationIntensityCard(onChange: @escaping (Double) -> Void) -> UIView {
    gpPercentSliderCard(
        title: "Vibration intensity",
        subtitle: "100% is the current controller vibration. Moving this also turns on phone vibration for on-screen play at this strength; 0% turns vibration off.",
        minimum: 0, maximum: 100,
        value: GPSettingsStore.vibrationIntensityPercent,
        onChange: onChange)
}

/// UISlider with a closure, so the shared card above needs
/// no target object of its own.
final class GPOpacitySlider: UISlider {
    var onChange: ((Double) -> Void)?
    /// UI-07: speak the real percent, not percent-of-range
    /// (opacity 70 in a 20-100 range spoke as "63%").
    override var accessibilityValue: String? {
        get { "\(Int(value.rounded()))%" }
        set { }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        addTarget(self, action: #selector(valueChanged), for: .valueChanged)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func valueChanged() { onChange?(Double(value)) }
}


// MARK: - Controller position editor (v2.60)

/// Drag-to-move editor for the on-screen controller. Two
/// homes, one screen: from Settings it previews the controls
/// standalone (a preview OnScreenControls with no host behind
/// it); from the stream menu it overlays the live stream and
/// the stream screen wires the gp* hooks to the real controls.
/// Either way the drags land in OnScreenControls' working
/// copy — Save persists, Cancel restores — and no game input
/// is sent while editing (the overlay takes every touch, the
/// stream's modal suspension zeroes held input, and the
/// controls' touch handlers refuse while editing).
/// The PS5/Xbox + Full/Simple segments choose WHICH saved
/// arrangement is being edited; positions persist per
/// arrangement. Saving also makes the shown layout the
/// current controller layout; the level segment never
/// rewrites the stream's controls-level setting.
@objc(GPPositionEditorViewController)
final class GPPositionEditorViewController: UIViewController,
    UIGestureRecognizerDelegate {
    @objc var standalonePreview = true
    @objc var initialLayout = 0 // 0 PS5, 1 Xbox
    @objc var initialLevel = 3 // engine level: 2 Simple, 3 Full
    /// Safe-B: per-game editor (from the per-game sheet).
    /// Positions read/write that game's entry, Save does
    /// not touch the global layout (the sheet records the
    /// shown layout as the game's own via gpFinished),
    /// and the preview shows the game's effective
    /// opacity/size when the sheet passes them (>= 0).
    @objc var gpPerGameAppKey: String?
    @objc var initialOpacityPercent = -1.0
    @objc var initialSizePercent = -1.0

    // In-stream hooks, set by the stream screen before
    // presenting. Standalone mode ignores them and drives
    // its own preview controls.
    @objc var gpBeginEditing: (() -> Void)?
    @objc var gpEndEditing: ((Bool) -> Void)?
    @objc var gpResetEditing: (() -> Void)?
    @objc var gpApplyLayoutLevel: ((Int, Int) -> Void)?
    @objc var gpHitGroup: ((CGPoint) -> String?)?
    @objc var gpMoveGroup: ((String, CGPoint) -> CGPoint)?
    @objc var gpGroupCenter: ((String) -> CGPoint)?
    /// Called after dismissal: (saved, layout segment shown).
    /// The presenter restores the stream's level (and, on
    /// cancel, its layout) from settings.
    @objc var gpFinished: ((Bool, Int) -> Void)?

    private var previewView: UIView?
    private var previewControls: OnScreenControls?
    private var lastPreviewSize = CGSize.zero
    private var layoutControl: UISegmentedControl?
    private var levelControl: UISegmentedControl?
    private let ringView = UIView()
    private var dragGroup: String?
    private var lastTranslation = CGPoint.zero
    private var finished = false
    // UI-03: non-drag editing. The selected cluster (tapped,
    // dragged, or cycled to with the Cluster button) can be
    // moved with the nudge arrows — VoiceOver, Switch Control
    // and Voice Control all reach plain buttons, none of them
    // can pan. Selection outlives the drag that made it.
    private var selectedGroup: String?
    private var barView: UIView?
    private var barStackView: UIStackView?
    private var barTopRow: UIStackView?
    private var barHintLabel: UILabel?
    private var barBottomRow: UIStackView?
    private var barActionRow: UIStackView?
    private var barActionSpacer: UIView?
    private var barActionButtons: [UIButton] = []
    private var nudgeBarView: UIView?
    private var clusterButton: UIButton?
    private var nudgeButtons: [UIButton] = []

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }

    private var shownLayout: Int {
        min(max(layoutControl?.selectedSegmentIndex ?? initialLayout, 0), 1)
    }
    private var shownLevel: Int {
        (levelControl?.selectedSegmentIndex ?? 0) == 1 ? 2 : 3
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = standalonePreview
            ? GPColor.background
            : UIColor.black.withAlphaComponent(0.35)

        if standalonePreview {
            let preview = UIView(frame: view.bounds)
            preview.backgroundColor = GPColor.background
            preview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(preview)
            previewView = preview
            let controls = OnScreenControls.gpPreviewControls(
                view: preview,
                swapABXY: GPSettingsStore.current()?.swapABXYButtons ?? false)
            previewControls = controls
            controls.gpSetPositionsAppKey(gpPerGameAppKey)
            controls.setControllerLayout(initialLayout)
            controls.setControlsOpacityPercent(CGFloat(
                initialOpacityPercent >= 0
                    ? initialOpacityPercent
                    : GPSettingsStore.controllerOpacityPercent))
            controls.setControlsSizePercent(CGFloat(
                initialSizePercent >= 0
                    ? initialSizePercent
                    : GPSettingsStore.controllerSizePercent))
            controls.gpSetLevelRaw(initialLevel == 2 ? 2 : 3)
            controls.show()
        }

        ringView.layer.borderColor = GPColor.accent.cgColor
        ringView.layer.borderWidth = 2
        ringView.layer.cornerRadius = 42
        ringView.backgroundColor = GPColor.accent.withAlphaComponent(0.12)
        ringView.isUserInteractionEnabled = false
        ringView.isHidden = true
        view.addSubview(ringView)

        // UI-03: two-row bar. The old single 54pt row (title +
        // two segmented controls + Reset/Cancel/Save) compressed
        // or truncated everything at small landscape widths and
        // AX text sizes, and the one-line hint clipped. Now the
        // bar grows with its content: row 1 picks the
        // arrangement, row 2 carries the wrapping hint and the
        // actions, whose titles never truncate.
        let bar = UIView()
        bar.backgroundColor = GPColor.panel.withAlphaComponent(0.94)
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        barView = bar

        let title = gpLabel("Move controls",
                            font: GPFont.display(16, weight: .bold),
                            color: GPColor.textPrimary, lines: 0)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let layout = gpSegmented(items: ["PS5", "Xbox"])
        layout.selectedSegmentIndex = min(max(initialLayout, 0), 1)
        layout.addTarget(self, action: #selector(segmentChanged), for: .valueChanged)
        layout.accessibilityLabel = "Controller layout"
        layout.setContentCompressionResistancePriority(.required, for: .horizontal)
        layoutControl = layout
        let level = gpSegmented(items: ["Full", "Simple"])
        level.selectedSegmentIndex = initialLevel == 2 ? 1 : 0
        level.addTarget(self, action: #selector(segmentChanged), for: .valueChanged)
        level.accessibilityLabel = "Controls level"
        level.setContentCompressionResistancePriority(.required, for: .horizontal)
        levelControl = level

        let reset = editorButton("Reset", primary: false)
        reset.addTarget(self, action: #selector(resetTapped), for: .touchUpInside)
        let cancel = editorButton("Cancel", primary: false)
        cancel.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        let save = editorButton("Save", primary: true)
        save.addTarget(self, action: #selector(saveTapped), for: .touchUpInside)
        for button in [reset, cancel, save] {
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let hint = gpLabel(
            gpPerGameAppKey != nil
                ? "Drag any button, stick or cluster — or tap one (or use Cluster below) and move it with the arrows. Positions save for this game only (layout + level shown); Reset returns this arrangement to the global positions."
                : "Drag any button, stick or cluster — or tap one (or use Cluster below) and move it with the arrows. Positions save for the layout + level shown.",
            font: GPFont.body(12), color: GPColor.textSecondary, lines: 0)
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let topRow = UIStackView(arrangedSubviews: [title, layout, level])
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 10
        // At accessibility text sizes the hint gets its own
        // full-width row (arrangeBarRows): squeezed beside the
        // action buttons it wrapped into a tall narrow column
        // that could push Save off the bottom of the screen.
        let bottomRow = UIStackView()
        bottomRow.axis = .horizontal
        bottomRow.alignment = .center
        bottomRow.spacing = 10
        let actionRow = UIStackView()
        actionRow.axis = .horizontal
        actionRow.alignment = .center
        actionRow.spacing = 10
        let actionSpacer = UIView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let barStack = UIStackView()
        barStack.axis = .vertical
        barStack.spacing = 8
        barStack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(barStack)
        barStackView = barStack
        barTopRow = topRow
        barHintLabel = hint
        barBottomRow = bottomRow
        barActionRow = actionRow
        barActionSpacer = actionSpacer
        barActionButtons = [reset, cancel, save]
        arrangeBarRows()

        // UI-03: cluster picker + nudge arrows, bottom centre.
        // Always present (disabled until a cluster is selected)
        // so the non-drag route is discoverable, not hidden
        // behind a gesture VoiceOver users cannot make.
        let nudgeBar = UIView()
        nudgeBar.backgroundColor = GPColor.panel.withAlphaComponent(0.94)
        nudgeBar.layer.cornerRadius = 16
        nudgeBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(nudgeBar)
        nudgeBarView = nudgeBar

        let cluster = editorButton("Select cluster ›", primary: false)
        cluster.addTarget(self, action: #selector(clusterTapped), for: .touchUpInside)
        cluster.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cluster.accessibilityHint = "Double tap for the next cluster"
        cluster.accessibilityCustomActions = [
            UIAccessibilityCustomAction(
                name: "Previous cluster",
                target: self,
                selector: #selector(previousClusterAction)),
        ]
        clusterButton = cluster

        let nudgeRow = UIStackView(arrangedSubviews: [cluster])
        nudgeRow.axis = .horizontal
        nudgeRow.alignment = .center
        nudgeRow.spacing = 8
        for (glyph, name, dx, dy) in [("←", "Nudge left", -8, 0),
                                      ("↑", "Nudge up", 0, -8),
                                      ("↓", "Nudge down", 0, 8),
                                      ("→", "Nudge right", 8, 0)] {
            let button = editorButton(glyph, primary: false)
            button.accessibilityLabel = name
            button.tag = (dx + 8) * 100 + (dy + 8)
            button.addTarget(self, action: #selector(nudgeTapped(_:)), for: .touchUpInside)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.isEnabled = false
            button.alpha = 0.45
            nudgeButtons.append(button)
            nudgeRow.addArrangedSubview(button)
        }
        nudgeRow.translatesAutoresizingMaskIntoConstraints = false
        nudgeBar.addSubview(nudgeRow)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.heightAnchor.constraint(greaterThanOrEqualToConstant: 54),
            barStack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 8),
            barStack.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),
            barStack.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 14),
            barStack.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -14),
            nudgeBar.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            nudgeBar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            nudgeBar.leadingAnchor.constraint(
                greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 14),
            nudgeBar.trailingAnchor.constraint(
                lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -14),
            nudgeRow.topAnchor.constraint(equalTo: nudgeBar.topAnchor, constant: 8),
            nudgeRow.bottomAnchor.constraint(equalTo: nudgeBar.bottomAnchor, constant: -8),
            nudgeRow.leadingAnchor.constraint(equalTo: nudgeBar.leadingAnchor, constant: 10),
            nudgeRow.trailingAnchor.constraint(equalTo: nudgeBar.trailingAnchor, constant: -10),
        ])

        let pan = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)

        // Apply the shown arrangement, then start the working
        // copy (in-stream this also clears held input).
        applyLayoutLevel()
        if standalonePreview {
            previewControls?.gpBeginPositionEditing()
        } else {
            gpBeginEditing?()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if standalonePreview, let preview = previewView {
            preview.frame = view.bounds
            if preview.bounds.size != lastPreviewSize {
                lastPreviewSize = preview.bounds.size
                // Rotation into landscape: refit the preview
                // controls (working offsets re-apply on rebuild).
                previewControls?.refreshLayout()
            }
        }
        // UI-03: keep the selection ring on its cluster across
        // rotation/resize (centres move with the control area).
        if let group = selectedGroup, !ringView.isHidden {
            ringView.center = groupCentre(group)
        }
    }

    /// UI-03: two rows normally; at accessibility text sizes
    /// the hint takes a full-width row and the actions their
    /// own row, so the bar grows wider-spread instead of
    /// taller than the landscape screen.
    private func arrangeBarRows() {
        guard let barStack = barStackView, let topRow = barTopRow,
              let hint = barHintLabel, let bottomRow = barBottomRow,
              let actionRow = barActionRow,
              let spacer = barActionSpacer else { return }
        for view in [topRow, hint, bottomRow, actionRow] {
            view.removeFromSuperview()
        }
        barStack.addArrangedSubview(topRow)
        if traitCollection.preferredContentSizeCategory.isAccessibilityCategory {
            actionRow.addArrangedSubview(spacer)
            for button in barActionButtons {
                actionRow.addArrangedSubview(button)
            }
            barStack.addArrangedSubview(hint)
            barStack.addArrangedSubview(actionRow)
        } else {
            bottomRow.addArrangedSubview(hint)
            for button in barActionButtons {
                bottomRow.addArrangedSubview(button)
            }
            barStack.addArrangedSubview(bottomRow)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory
            != traitCollection.preferredContentSizeCategory {
            arrangeBarRows()
        }
    }

    private func editorButton(_ title: String, primary: Bool) -> UIButton {
        let button = GPGuardedButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(primary ? GPColor.onAccent : GPColor.textPrimary,
                             for: .normal)
        button.titleLabel?.font = GPFont.body(14, weight: .bold)
        button.backgroundColor = primary ? GPColor.accent : GPColor.panelRaised
        button.layer.cornerRadius = 10
        button.contentEdgeInsets = UIEdgeInsets(top: 13, left: 14, bottom: 13, right: 14) // UI-09: >=44pt
        return button
    }

    private func applyLayoutLevel() {
        if standalonePreview {
            previewControls?.setControllerLayout(shownLayout)
            previewControls?.gpSetLevelRaw(shownLevel)
        } else {
            gpApplyLayoutLevel?(shownLayout, shownLevel)
        }
        dragGroup = nil
        selectGroup(nil)
    }

    @objc private func segmentChanged() {
        applyLayoutLevel()
    }

    @objc private func resetTapped() {
        if standalonePreview {
            previewControls?.gpResetPositionEditing()
        } else {
            gpResetEditing?()
        }
        selectGroup(nil)
    }

    // MARK: - UI-03 non-drag selection + nudge

    /// Clusters visible in the shown arrangement, in cycle
    /// order. Mirrors OnScreenControls' level drawing: Simple
    /// shows face buttons, D-pad and Back/Start only; Full
    /// Xbox has no separate L3/R3 buttons (stick-centre tap).
    private var candidateGroups: [String] {
        if shownLevel == 2 { return ["abxy", "dpad", "back", "start"] }
        var groups = ["dpad", "abxy", "ls", "rs", "lb", "lt",
                      "rb", "rt", "back", "start", "l3", "r3"]
        if shownLayout == 1 { groups.removeAll { $0 == "l3" || $0 == "r3" } }
        return groups
    }

    private func groupName(_ group: String) -> String {
        switch group {
        case "abxy": return "Face buttons"
        case "dpad": return "D-pad"
        case "ls": return "Left stick"
        case "rs": return "Right stick"
        case "lb": return "Left bumper"
        case "lt": return "Left trigger"
        case "rb": return "Right bumper"
        case "rt": return "Right trigger"
        case "back": return "Back button"
        case "start": return "Start button"
        case "l3": return "L3 button"
        case "r3": return "R3 button"
        default: return group
        }
    }

    private func groupCentre(_ group: String) -> CGPoint {
        standalonePreview
            ? (previewControls?.gpPositionGroupCenter(group) ?? .zero)
            : (gpGroupCenter?(group) ?? .zero)
    }

    /// Select (or clear) the cluster the nudge arrows move:
    /// ring, Cluster button title and arrow enablement follow.
    private func selectGroup(_ group: String?) {
        selectedGroup = group
        if let group = group {
            let centre = groupCentre(group)
            ringView.frame = CGRect(x: centre.x - 42, y: centre.y - 42,
                                    width: 84, height: 84)
            ringView.isHidden = false
            clusterButton?.setTitle("Cluster: \(groupName(group)) ›", for: .normal)
            clusterButton?.accessibilityLabel =
                "Selected cluster: \(groupName(group))"
        } else {
            ringView.isHidden = true
            clusterButton?.setTitle("Select cluster ›", for: .normal)
            clusterButton?.accessibilityLabel = "Select cluster"
        }
        for button in nudgeButtons {
            button.isEnabled = group != nil
            button.alpha = group != nil ? 1.0 : 0.45
        }
    }

    private func cycleCluster(by step: Int) {
        let groups = candidateGroups
        guard !groups.isEmpty else { return }
        let next: String
        if let current = selectedGroup,
           let index = groups.firstIndex(of: current) {
            next = groups[(index + step + groups.count) % groups.count]
        } else {
            next = step >= 0 ? groups[0] : groups[groups.count - 1]
        }
        selectGroup(next)
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(
                notification: .announcement,
                argument: "\(groupName(next)) selected. Use the nudge arrows to move it.")
        }
    }

    @objc private func clusterTapped() { cycleCluster(by: 1) }

    @objc private func previousClusterAction() -> Bool {
        cycleCluster(by: -1)
        return true
    }

    /// One arrow tap = one 8pt step through the same move
    /// path a drag uses, so clamping/offsets/save all match.
    @objc private func nudgeTapped(_ sender: UIButton) {
        guard let group = selectedGroup else { return }
        let delta = CGPoint(x: CGFloat(sender.tag / 100 - 8),
                            y: CGFloat(sender.tag % 100 - 8))
        let centre = standalonePreview
            ? (previewControls?.gpMovePositionGroup(group, byDelta: delta)
                ?? ringView.center)
            : (gpMoveGroup?(group, delta) ?? ringView.center)
        ringView.center = centre
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(
                notification: .announcement,
                argument: "\(groupName(group)) at \(Int(centre.x.rounded())), \(Int(centre.y.rounded()))")
        }
    }

    /// Presenter-forced cancel (stream failure alert needs
    /// the screen): same restore path as tapping Cancel.
    @objc func gpCancelFromPresenter() { finish(save: false) }

    @objc private func saveTapped() { finish(save: true) }
    @objc private func cancelTapped() { finish(save: false) }

    private func finish(save: Bool) {
        guard !finished else { return }
        finished = true
        let layout = shownLayout
        if standalonePreview {
            previewControls?.gpEndPositionEditing(save: save)
            if save && gpPerGameAppKey == nil {
                GPSettingsStore.controllerLayout = layout
            }
            // Safe-B per-game: the sheet's gpFinished
            // records the shown layout for that game;
            // the global layout stays untouched.
        } else {
            gpEndEditing?(save)
        }
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { [weak self] in
            self?.gpFinished?(save, layout)
        }
    }

    // Dragging: the pan takes every touch that is not on a
    // bar control or bar background, so controls under the
    // bars are not grabbed through them.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        if touch.view is UIControl { return false }
        let point = touch.location(in: view)
        if let bar = barView, bar.frame.contains(point) { return false }
        if let nudgeBar = nudgeBarView, nudgeBar.frame.contains(point) {
            return false
        }
        return true
    }

    @objc private func dragged(_ pan: UIPanGestureRecognizer) {
        let location = pan.location(in: view)
        switch pan.state {
        case .began:
            dragGroup = standalonePreview
                ? previewControls?.gpPositionGroup(at: location)
                : gpHitGroup?(location)
            lastTranslation = .zero
            // UI-03: a tap/drag selects the cluster for the
            // nudge arrows too; tapping empty space deselects.
            selectGroup(dragGroup)
        case .changed:
            guard let group = dragGroup else { return }
            let translation = pan.translation(in: view)
            let delta = CGPoint(x: translation.x - lastTranslation.x,
                                y: translation.y - lastTranslation.y)
            lastTranslation = translation
            let centre = standalonePreview
                ? (previewControls?.gpMovePositionGroup(group, byDelta: delta)
                    ?? ringView.center)
                : (gpMoveGroup?(group, delta) ?? ringView.center)
            ringView.center = centre
        case .ended, .cancelled, .failed:
            // UI-03: selection (and its ring) stays, so the
            // cluster just dragged can be fine-tuned by arrows.
            dragGroup = nil
        default:
            break
        }
    }
}

// MARK: - Per-game settings sheet (v2.60 group C)

/// One game's stream overrides, edited in place: every
/// control saves immediately (like Settings), "Global"
/// clears that field back to the global setting, and
/// Reset clears the whole override. The global settings
/// are never written here.
final class GPPerGameSettingsViewController: GPBaseViewController {
    // UI-14: re-resolved on every save (below), so these
    // are vars with captured identity, like the game page.
    private var host: TemporaryHost
    private var app: TemporaryApp
    private let hostUUID: String
    private let hostName: String
    private let hostMAC: String?
    private let hostAddresses: Set<String>
    private let appID: String
    private let appName: String
    private weak var summaryLabel: UILabel?
    private let dynamicStack = UIStackView()
    /// Called after every change so the presenting screen
    /// can refresh its per-game badge.
    var onChange: (() -> Void)?

    private let resolutionSizes: [(width: Int, height: Int)] = [
        (1280, 720), (1920, 1080), (2560, 1440), (3840, 2160),
    ]
    private let frameRates = [30, 60, 90, 120]

    init(host: TemporaryHost, app: TemporaryApp) {
        self.host = host
        self.app = app
        self.hostUUID = host.uuid ?? ""
        self.hostName = (host.name as String?) ?? ""
        self.hostMAC = host.mac
        self.hostAddresses = gpKnownAddresses(of: host)
        self.appID = app.id ?? ""
        self.appName = app.name ?? ""
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        contentStack.addArrangedSubview(makeHeader(
            title: "Per-game settings",
            subtitle: app.gpDisplayName(), showsBack: false))
        dynamicStack.axis = .vertical
        dynamicStack.spacing = 16
        contentStack.addArrangedSubview(dynamicStack)
        // UI-14: Done pinned below the scroll view, always
        // reachable without scrolling to the end. Retire the
        // scaffold's bottom pin first.
        for constraint in view.constraints
        where (constraint.firstItem as? UIView) === scrollView
            && constraint.firstAttribute == .bottom {
            constraint.isActive = false
        }
        let done = gpPrimaryButton("Done")
        done.addTarget(self, action: #selector(doneTapped), for: .touchUpInside)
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
        rebuildContent()
    }

    @objc private func doneTapped() {
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private var current: GPPerGameOverride {
        GPPerGameSettings.override(host: host, app: app)
            ?? GPPerGameOverride()
    }

    /// UI-14: never write an override for a host/game that
    /// has left the session since the sheet opened.
    @discardableResult
    private func resolveMembership() -> Bool {
        let hosts = GPSessionController.shared().hosts
        guard let currentHost = gpResolveHost(
            in: hosts, uuid: hostUUID, name: hostName,
            mac: hostMAC, addresses: hostAddresses,
            original: host) else { return false }
        let apps = currentHost.appList.compactMap { $0 as? TemporaryApp }
        let currentApp = apps.first(where: {
            !appID.isEmpty && $0.id == appID
        }) ?? apps.first(where: { ($0.name ?? "") == appName })
        guard let currentApp = currentApp else { return false }
        host = currentHost
        app = currentApp
        return true
    }

    private func save(_ override: GPPerGameOverride) {
        guard resolveMembership() else {
            presentAlert(title: "Game no longer available",
                         message: "This game or its PC is no longer known to GameParks, so nothing was saved.")
            return
        }
        GPPerGameSettings.save(override, host: host, app: app)
        onChange?()
        performContentRebuild()
    }

    /// UI-14: segmented/stepper edits update in place —
    /// no whole-sheet rebuild, so focus stays on the
    /// control being adjusted; only the summary refreshes.
    private func saveInPlace(_ override: GPPerGameOverride) {
        guard resolveMembership() else {
            presentAlert(title: "Game no longer available",
                         message: "This game or its PC is no longer known to GameParks, so nothing was saved.")
            performContentRebuild()
            return
        }
        GPPerGameSettings.save(override, host: host, app: app)
        onChange?()
        refreshSummary()
    }

    private func refreshSummary() {
        let override = current
        if override.isEmpty {
            summaryLabel?.text = "This game uses your global stream settings. Pick a value below to give it its own — it applies automatically every time this game launches, and the global settings stay untouched."
            summaryLabel?.textColor = GPColor.textSecondary
        } else {
            summaryLabel?.text = "Per-game settings active for this game: \(override.summary). Fields set to Global follow your global stream settings."
            summaryLabel?.textColor = GPColor.accent
        }
    }

    /// Safe-B: slider drags save without rebuilding —
    /// rebuilding would replace the slider mid-drag.
    /// The badge still refreshes via onChange.
    private func saveQuietly(_ override: GPPerGameOverride) {
        guard resolveMembership() else { return } // UI-14
        GPPerGameSettings.save(override, host: host, app: app)
        onChange?()
    }

    override func rebuildContent() {
        dynamicStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let override = current
        let global = GPSettingsStore.current()

        let summary = gpLabel(nil, font: GPFont.body(13, weight: .semibold),
                              color: GPColor.textSecondary, lines: 0)
        summaryLabel = summary
        dynamicStack.addArrangedSubview(summary)
        refreshSummary()

        // Resolution: Global + the standard sizes (plus the
        // stored pair when it sits outside the list).
        var sizes = resolutionSizes
        if let width = override.width, let height = override.height,
           !sizes.contains(where: { $0.width == width && $0.height == height }) {
            sizes.append((width, height))
        }
        // UI-04: non-standard pairs labelled exactly, as
        // Stream settings does — never a second "1080p".
        let resolutionItems = ["Global"] + sizes.map { size in
            if resolutionSizes.contains(where: {
                $0.width == size.width && $0.height == size.height }) {
                return size.height == 2160 ? "4K" : "\(size.height)p"
            }
            return "\(size.width)×\(size.height)"
        }
        let resolution = gpSegmented(items: resolutionItems)
        if let width = override.width, let height = override.height,
           let index = sizes.firstIndex(where: {
               $0.width == width && $0.height == height }) {
            resolution.selectedSegmentIndex = index + 1
        } else {
            resolution.selectedSegmentIndex = 0
        }
        resolution.tag = sizes.count
        resolution.addTarget(self, action: #selector(resolutionChanged(_:)),
                             for: .valueChanged)
        // The segment table travels with the control.
        objc_setAssociatedObject(resolution, &Self.sizesKey,
                                 sizes.map { [$0.width, $0.height] },
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "Resolution (global: \(global?.width?.intValue ?? 1920)×\(global?.height?.intValue ?? 1080))",
            control: resolution))

        // Frame rate.
        var rates = frameRates
        if let fps = override.fps, !rates.contains(fps) {
            rates.append(fps)
            rates.sort()
        }
        let fpsControl = gpSegmented(items: ["Global"] + rates.map { "\($0)" })
        fpsControl.selectedSegmentIndex = override.fps
            .flatMap { rates.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        // Audit R-17: same display cap as global stream
        // settings — rates this display cannot show are
        // disabled (an already-stored one stays selectable
        // so it round-trips), with the note below.
        // UI-20/R-17: rates above this display are disabled,
        // exactly like Stream settings (a stored rate stays
        // selectable so it can be seen and changed away).
        for (index, rate) in rates.enumerated()
        where rate > GPSettingsStore.displayMaxFps && rate != override.fps {
            fpsControl.setEnabled(false, forSegmentAt: index + 1)
        }
        objc_setAssociatedObject(fpsControl, &Self.ratesKey, rates,
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        fpsControl.addTarget(self, action: #selector(fpsChanged(_:)),
                             for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "Frame rate (global: \(GPSettingsStore.fpsSummary(stored: global?.framerate?.intValue ?? 60)))",
            control: fpsControl))
        if let fps = override.fps, fps > GPSettingsStore.displayMaxFps {
            dynamicStack.addArrangedSubview(gpLabel(
                "This display shows at most \(GPSettingsStore.displayMaxFps) fps, so this game runs at \(GPSettingsStore.displayMaxFps) fps even though \(fps) is selected.",
                font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        }

        // Bitrate: a Global switch plus the panel's stepper.
        let bitrateRow = GPSwitchRow()
        bitrateRow.titleLabel.text = "Use global bitrate"
        bitrateRow.subtitle = "Global is \(gpFormatBitrate(global?.bitrate?.intValue ?? 20000))"
        bitrateRow.isOn = override.bitrateKbps == nil
        bitrateRow.onToggle = { [weak self] useGlobal in
            guard let self = self else { return }
            var value = self.current
            value.bitrateKbps = useGlobal
                ? nil
                : (GPSettingsStore.current()?.bitrate?.intValue ?? 20000)
            self.save(value)
        }
        dynamicStack.addArrangedSubview(bitrateRow)
        if let bitrateKbps = override.bitrateKbps {
            let card = UIView()
            card.backgroundColor = GPColor.panelRaised
            card.layer.cornerRadius = 16
            let stepper = GPGuardedStepper()
            stepper.minimumValue = 1
            stepper.maximumValue = 200
            stepper.stepValue = 1
            stepper.value = Double(min(max(bitrateKbps, 1000), 200000)) / 1000.0
            stepper.tintColor = GPColor.accent
            stepper.accessibilityLabel = "Bitrate for this game" // UI-10
            stepper.accessibilityIdentifier = "control:Bitrate" // UI-18
            stepper.addTarget(self, action: #selector(bitrateChanged(_:)),
                              for: .valueChanged)
            let row = UIStackView(arrangedSubviews: [
                gpLabel("Bitrate for this game",
                        font: GPFont.body(16, weight: .semibold),
                        color: GPColor.textPrimary, lines: 1),
                gpLabel(gpFormatBitrate(bitrateKbps),
                        font: GPFont.body(15, weight: .semibold),
                        color: GPColor.textPrimary, lines: 1),
                stepper,
            ])
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 10
            row.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(row)
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
                row.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
                row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
                row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            ])
            dynamicStack.addArrangedSubview(card)
        }

        // Controller layout.
        let layout = gpSegmented(items: ["Global", "PS5", "Xbox"])
        layout.selectedSegmentIndex = override.layout.map { $0 + 1 } ?? 0
        layout.addTarget(self, action: #selector(layoutChanged(_:)),
                         for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "Controller layout (global: \(GPSettingsStore.controllerLayout == 1 ? "Xbox" : "PS5"))",
            control: layout))

        // Audit IN-23: per-game level / touch / swap / multi.
        let oscLevelControl = gpSegmented(
            items: ["Global", "Off", "Auto", "Simple", "Full"])
        oscLevelControl.selectedSegmentIndex =
            override.oscLevel.map { $0 + 1 } ?? 0
        oscLevelControl.addTarget(self, action: #selector(perGameOscLevelChanged(_:)),
                                  for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "On-screen controls (global: \(["Off", "Auto", "Simple", "Full"][min(max(global?.onscreenControls?.intValue ?? 1, 0), 3)]))",
            control: oscLevelControl))

        let touchControl = gpSegmented(items: ["Global", "Relative", "Absolute"])
        touchControl.selectedSegmentIndex =
            override.touchAbsolute.map { $0 + 1 } ?? 0
        touchControl.addTarget(self, action: #selector(perGameTouchChanged(_:)),
                               for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "Touch mode (global: \((global?.absoluteTouchMode ?? false) ? "Absolute" : "Relative"))",
            control: touchControl))

        let swapControl = gpSegmented(items: ["Global", "Off", "On"])
        swapControl.selectedSegmentIndex =
            override.swapABXY.map { $0 + 1 } ?? 0
        swapControl.addTarget(self, action: #selector(perGameSwapChanged(_:)),
                              for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "Swap A/B and X/Y (global: \((global?.swapABXYButtons ?? false) ? "On" : "Off"))",
            control: swapControl))

        let multiControl = gpSegmented(items: ["Global", "Off", "On"])
        multiControl.selectedSegmentIndex =
            override.multiController.map { $0 + 1 } ?? 0
        multiControl.addTarget(self, action: #selector(perGameMultiChanged(_:)),
                               for: .valueChanged)
        dynamicStack.addArrangedSubview(gpStreamPanelCard(
            title: "Multiple controllers (global: \((global?.multiController ?? false) ? "On" : "Off"))",
            control: multiControl))

        // Safe-B: per-game touch controls — opacity, size
        // and moved positions for this game only, each
        // falling back to the global value until set.
        dynamicStack.addArrangedSubview(
            gpSectionHeader("Touch controls for this game"))

        let opacityRow = GPSwitchRow()
        opacityRow.titleLabel.text = "Use global opacity"
        opacityRow.subtitle = "Global is \(Int(GPSettingsStore.controllerOpacityPercent.rounded()))%"
        opacityRow.isOn = override.opacityPercent == nil
        opacityRow.onToggle = { [weak self] useGlobal in
            guard let self = self else { return }
            var value = self.current
            value.opacityPercent = useGlobal
                ? nil
                : Int(GPSettingsStore.controllerOpacityPercent.rounded())
            self.save(value)
        }
        dynamicStack.addArrangedSubview(opacityRow)
        if let opacityPercent = override.opacityPercent {
            dynamicStack.addArrangedSubview(gpControllerOpacityCard(
                value: Double(opacityPercent)) { [weak self] percent in
                guard let self = self else { return }
                var value = self.current
                value.opacityPercent = Int(percent.rounded())
                self.saveQuietly(value)
            })
        }

        let sizeRow = GPSwitchRow()
        sizeRow.titleLabel.text = "Use global size"
        sizeRow.subtitle = "Global is \(Int(GPSettingsStore.controllerSizePercent.rounded()))%"
        sizeRow.isOn = override.sizePercent == nil
        sizeRow.onToggle = { [weak self] useGlobal in
            guard let self = self else { return }
            var value = self.current
            value.sizePercent = useGlobal
                ? nil
                : Int(GPSettingsStore.controllerSizePercent.rounded())
            self.save(value)
        }
        dynamicStack.addArrangedSubview(sizeRow)
        if let sizePercent = override.sizePercent {
            dynamicStack.addArrangedSubview(gpControllerSizeCard(
                value: Double(sizePercent)) { [weak self] percent in
                guard let self = self else { return }
                var value = self.current
                value.sizePercent = Int(percent.rounded())
                self.saveQuietly(value)
            })
        }

        let moveButton = gpSecondaryButton(
            override.hasPositions
                ? "Move controls for this game… (custom positions set)"
                : "Move controls for this game…")
        moveButton.addTarget(self, action: #selector(moveControlsTapped),
                             for: .touchUpInside)
        dynamicStack.addArrangedSubview(moveButton)
        dynamicStack.addArrangedSubview(gpLabel(
            override.hasPositions
                ? "This game has its own control positions; arrangements it never moved follow the global positions."
                : "Until you move them here, this game follows the global control positions.",
            font: GPFont.body(13), color: GPColor.textSecondary, lines: 0))
        if override.hasPositions {
            let resetPositions = gpSecondaryButton(
                "Reset this game's positions to global")
            resetPositions.addTarget(
                self, action: #selector(resetPositionsTapped),
                for: .touchUpInside)
            dynamicStack.addArrangedSubview(resetPositions)
        }

        if !override.isEmpty {
            let reset = gpSecondaryButton("Reset to global settings")
            reset.addTarget(self, action: #selector(resetTapped),
                            for: .touchUpInside)
            dynamicStack.addArrangedSubview(reset)
        }
    }

    private static var sizesKey: UInt8 = 0
    private static var ratesKey: UInt8 = 0

    @objc private func resolutionChanged(_ sender: UISegmentedControl) {
        var value = current
        if sender.selectedSegmentIndex <= 0 {
            value.width = nil
            value.height = nil
        } else if let sizes = objc_getAssociatedObject(
                    sender, &Self.sizesKey) as? [[Int]],
                  sizes.indices.contains(sender.selectedSegmentIndex - 1) {
            let size = sizes[sender.selectedSegmentIndex - 1]
            value.width = size[0]
            value.height = size[1]
        }
        saveInPlace(value) // UI-14
    }

    @objc private func fpsChanged(_ sender: UISegmentedControl) {
        var value = current
        if sender.selectedSegmentIndex <= 0 {
            value.fps = nil
        } else if let rates = objc_getAssociatedObject(
                    sender, &Self.ratesKey) as? [Int],
                  rates.indices.contains(sender.selectedSegmentIndex - 1) {
            value.fps = rates[sender.selectedSegmentIndex - 1]
        }
        saveInPlace(value) // UI-14
    }

    @objc private func bitrateChanged(_ sender: UIStepper) {
        var value = current
        value.bitrateKbps = Int((sender.value * 1000).rounded())
        saveInPlace(value) // UI-14
    }

    @objc private func layoutChanged(_ sender: UISegmentedControl) {
        var value = current
        value.layout = sender.selectedSegmentIndex <= 0
            ? nil : sender.selectedSegmentIndex - 1
        saveInPlace(value) // UI-14
    }

    @objc private func touchChanged(_ sender: UISegmentedControl) {
        var value = current
        value.touchAbsolute = sender.selectedSegmentIndex <= 0
            ? nil : sender.selectedSegmentIndex - 1
        save(value)
    }

    @objc private func perGameOscLevelChanged(_ sender: UISegmentedControl) {
        var value = current
        value.oscLevel = sender.selectedSegmentIndex <= 0
            ? nil : sender.selectedSegmentIndex - 1
        save(value)
    }

    @objc private func perGameTouchChanged(_ sender: UISegmentedControl) {
        var value = current
        value.touchAbsolute = sender.selectedSegmentIndex <= 0
            ? nil : sender.selectedSegmentIndex - 1
        save(value)
    }

    @objc private func perGameSwapChanged(_ sender: UISegmentedControl) {
        var value = current
        value.swapABXY = sender.selectedSegmentIndex <= 0
            ? nil : sender.selectedSegmentIndex - 1
        save(value)
    }

    @objc private func perGameMultiChanged(_ sender: UISegmentedControl) {
        var value = current
        value.multiController = sender.selectedSegmentIndex <= 0
            ? nil : sender.selectedSegmentIndex - 1
        save(value)
    }

    @objc private func resetTapped() {
        guard resolveMembership() else { return } // UI-14
        GPPerGameSettings.clear(host: host, app: app)
        onChange?()
        performContentRebuild()
    }

    /// Safe-B: the position editor, scoped to this game.
    /// It starts from the game's effective layout/opacity/
    /// size; Save records the shown layout as the game's
    /// own (positions are saved by the editor itself),
    /// Cancel changes nothing.
    @objc private func moveControlsTapped() {
        let override = current
        let editor = GPPositionEditorViewController()
        editor.standalonePreview = true
        editor.gpPerGameAppKey = GPCatalog.appKey(host: host, app: app)
        editor.initialLayout = override.layout
            ?? GPSettingsStore.controllerLayout
        let level = GPSettingsStore.current()?.onscreenControls?.intValue ?? 3
        editor.initialLevel = level == 2 ? 2 : 3
        editor.initialOpacityPercent = override.opacityPercent
            .map { Double($0) } ?? GPSettingsStore.controllerOpacityPercent
        editor.initialSizePercent = override.sizePercent
            .map { Double($0) } ?? GPSettingsStore.controllerSizePercent
        let effectiveLayout = editor.initialLayout
        editor.gpFinished = { [weak self] saved, layout in
            guard let self = self, saved else { return }
            var value = self.current
            // Only a layout the user actually changed in
            // the editor becomes this game's own; merely
            // moving positions must not pin the layout
            // and cut the game off from global changes.
            if layout != effectiveLayout {
                value.layout = layout
            }
            self.save(value)
        }
        editor.modalPresentationStyle = .fullScreen
        gpPresentOnce(editor)
    }

    @objc private func resetPositionsTapped() {
        var value = current
        value.positions = nil
        save(value)
    }
}

// MARK: - Connection diagnostics (safe-a)

/// Tests the connection to one PC — repeated server-info
/// round trips via GPSessionController, which owns the
/// HTTP/identity rules — and shows ping, jitter, failed
/// replies (loss estimate) and a rough reply-speed
/// estimate, plus a suggested bitrate/resolution. The
/// suggestion is tap-to-apply only: nothing is saved
/// until "Apply suggestion" is tapped, and an offline PC
/// gets a plain explanation instead of figures.
final class GPConnectionDiagnosticsViewController: GPBaseViewController {
    private var host: TemporaryHost
    private let hostUUID: String
    private let hostName: String
    private let hostMAC: String?
    private let hostAddresses: Set<String>
    private let dynamicStack = UIStackView()

    private var running = false
    private var hasRun = false
    private var results: [String: NSNumber]?
    private var errorMessage: String?
    private var appliedSuggestion = false

    init(host: TemporaryHost) {
        self.host = host
        self.hostUUID = host.uuid ?? ""
        self.hostName = (host.name as String?) ?? ""
        self.hostMAC = host.mac
        self.hostAddresses = gpKnownAddresses(of: host)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        contentStack.addArrangedSubview(makeHeader(
            title: "Connection diagnostics",
            subtitle: host.gpDisplayName(fallback: "Your PC"),
            showsBack: true))
        dynamicStack.axis = .vertical
        dynamicStack.spacing = 16
        contentStack.addArrangedSubview(dynamicStack)
        rebuildContent()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Opening this screen is the request to test.
        if !hasRun {
            runTest()
        }
    }

    /// Re-resolve against the session's live host list
    /// before probing (the host page's Review-16 M1 rule):
    /// never test a PC that has left the session.
    private func resolveMembership() -> Bool {
        let hosts = GPSessionController.shared().hosts
        if let current = gpResolveHost(
            in: hosts, uuid: hostUUID, name: hostName,
            mac: hostMAC, addresses: hostAddresses,
            original: host) {
            host = current
            return true
        }
        return false
    }

    @objc private func runTestTapped() {
        runTest()
    }

    private func runTest() {
        guard !running else { return }
        hasRun = true
        appliedSuggestion = false
        guard resolveMembership() else {
            results = nil
            errorMessage =
                "This PC is no longer available — it was removed or is no longer known to GameParks."
            performContentRebuild()
            return
        }
        running = true
        results = nil
        errorMessage = nil
        performContentRebuild()
        GPSessionController.shared()
            .runConnectionDiagnostics(for: host) { [weak self] results, error in
                guard let self = self else { return }
                self.running = false
                self.results = results
                self.errorMessage = error
                self.performContentRebuild()
            }
    }

    /// The suggestion: conservative tiers from ping,
    /// jitter and failed replies, capped by the speed
    /// estimate when one was measurable. Resolution is
    /// only ever 720p or 1080p — the sizes her presets
    /// use — and the bitrate stays inside the stepper's
    /// 1–200 Mb/s range by construction.
    private func suggestion()
        -> (width: Int, height: Int, bitrateKbps: Int, verdict: String)? {
        guard let results = results,
              let avg = results["avgMs"]?.doubleValue else {
            return nil
        }
        let jitter = results["jitterMs"]?.doubleValue ?? 0
        let loss = results["lossPercent"]?.doubleValue ?? 0
        var width = 1920, height = 1080, bitrateKbps = 20000
        var verdict = "Good connection"
        if loss >= 25 || avg >= 180 {
            width = 1280; height = 720; bitrateKbps = 8000
            verdict = "Poor connection — expect stutter"
        } else if loss >= 10 || avg >= 120 || jitter >= 30 {
            width = 1280; height = 720; bitrateKbps = 10000
            verdict = "Fair connection"
        } else if loss >= 3 || avg >= 80 || jitter >= 15 {
            bitrateKbps = 15000
            verdict = "Good connection, some distance"
        } else if avg < 40 && jitter < 10 && loss == 0 {
            bitrateKbps = 25000
            verdict = "Excellent connection"
        }
        // Cap by the measured reply-speed estimate (80%
        // of it, rounded down to whole Mb/s) when it
        // sits below the tier's bitrate.
        if let speed = results["speedMbpsEstimate"]?.doubleValue,
           speed > 0, speed * 1000 < Double(bitrateKbps) {
            // Audit R-07: floor is the stepper minimum
            // (1 Mb/s), not 3 — a measured ~1 Mb/s link
            // must not be "capped" up to 3 Mb/s.
            let capped = Int((speed * 0.8).rounded(.down)) * 1000
            bitrateKbps = min(max(capped, 1000), bitrateKbps)
            if bitrateKbps < 10000 {
                width = 1280; height = 720
            }
        }
        return (width, height, bitrateKbps, verdict)
    }

    @objc private func applySuggestionTapped() {
        guard let suggestion = suggestion() else { return }
        // Audit R-08: applying a suggestion measured on a
        // PC that is not current must not write the
        // globals (the current PC's profile). It lands in
        // the tested PC's own profile bundle instead.
        let currentHost = gpCurrentHost()
        let isCurrentHost = currentHost === host
            || (!(host.uuid?.isEmpty ?? true)
                && currentHost?.uuid == host.uuid)
        if !isCurrentHost {
            GPHostProfiles.updateBundle(host: host, fields: [
                "width": Double(suggestion.width),
                "height": Double(suggestion.height),
                "bitrateKbps": Double(suggestion.bitrateKbps),
            ])
            appliedSuggestion = true
            performContentRebuild()
            return
        }
        // Tap-to-apply only, and only a confirmed save
        // counts as applied (the panel Apply rule).
        if GPSettingsStore.save(width: suggestion.width,
                                height: suggestion.height,
                                bitrateKbps: suggestion.bitrateKbps) {
            appliedSuggestion = true
            performContentRebuild()
        } else {
            presentAlert(
                title: "Couldn't save",
                message: "The suggested settings couldn't be saved, so nothing was changed. Try again.")
        }
    }

    override func rebuildContent() {
        dynamicStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        if running {
            dynamicStack.addArrangedSubview(gpLabel(
                "Testing the connection to \(host.gpDisplayName(fallback: "your PC"))…",
                font: GPFont.body(15, weight: .semibold),
                color: GPColor.textPrimary, lines: 0))
            dynamicStack.addArrangedSubview(gpLabel(
                "GameParks sends a few small requests to Sunshine on the PC and times the replies. This takes a few seconds.",
                font: GPFont.body(13),
                color: GPColor.textSecondary, lines: 0))
        } else if let errorMessage = errorMessage {
            let message = GPMessageView()
            message.configure(
                title: "Couldn't test this PC",
                message: errorMessage,
                actionTitle: "Run test again")
            message.actionButton.addTarget(
                self, action: #selector(runTestTapped),
                for: .touchUpInside)
            dynamicStack.addArrangedSubview(message)
        } else if let results = results {
            let avg = results["avgMs"]?.doubleValue ?? 0
            let minMs = results["minMs"]?.doubleValue ?? avg
            let maxMs = results["maxMs"]?.doubleValue ?? avg
            let attempts = results["attempts"]?.intValue ?? 0
            let successes = results["successes"]?.intValue ?? 0
            let loss = results["lossPercent"]?.doubleValue ?? 0

            dynamicStack.addArrangedSubview(gpSectionHeader("Results"))
            dynamicStack.addArrangedSubview(resultRow(
                title: "Ping",
                subtitle: "\(successes) of \(attempts) replies · fastest \(Int(minMs.rounded())) ms · slowest \(Int(maxMs.rounded())) ms",
                value: "\(Int(avg.rounded())) ms"))
            dynamicStack.addArrangedSubview(resultRow(
                title: "Jitter",
                subtitle: "How much the reply time jumps around",
                value: results["jitterMs"].map {
                    String(format: "%.0f ms", $0.doubleValue)
                } ?? "—"))
            dynamicStack.addArrangedSubview(resultRow(
                title: "Failed replies (loss estimate)",
                subtitle: "Requests the PC didn't answer — an estimate, not stream packet loss",
                value: loss == loss.rounded()
                    ? "\(Int(loss))%"
                    : String(format: "%.1f%%", loss)))
            dynamicStack.addArrangedSubview(resultRow(
                title: "Reply speed (estimate)",
                subtitle: "Rough estimate from the PC's replies — not a full bandwidth test",
                value: results["speedMbpsEstimate"].map {
                    String(format: "≈ %.0f Mb/s", $0.doubleValue)
                } ?? "—"))

            if let suggestion = suggestion() {
                dynamicStack.addArrangedSubview(
                    gpSectionHeader("Suggestion"))
                let cur = GPSettingsStore.current()
                let currentText =
                    "\(cur?.width?.intValue ?? 1920)×\(cur?.height?.intValue ?? 1080) · \(gpFormatBitrate(cur?.bitrate?.intValue ?? 20000))"
                let suggestedText =
                    "\(suggestion.width)×\(suggestion.height) · \(gpFormatBitrate(suggestion.bitrateKbps))"
                dynamicStack.addArrangedSubview(resultRow(
                    title: suggestion.verdict,
                    subtitle: "Now: \(currentText)",
                    value: suggestedText))
                // Applying writes the current stream
                // settings (and the active PC's profile);
                // say so when the tested PC is not the
                // current one, so the suggestion is not
                // silently filed under another PC.
                let currentHost = gpCurrentHost()
                let isCurrentHost = currentHost === host
                    || (!(host.uuid?.isEmpty ?? true)
                        && currentHost?.uuid == host.uuid)
                if !isCurrentHost {
                    dynamicStack.addArrangedSubview(gpLabel(
                        "This isn't your current PC — Apply saves these settings to \(host.gpDisplayName(fallback: "this PC"))'s own profile, so they take effect when you switch to it. Your current PC's settings stay untouched.",
                        font: GPFont.body(13),
                        color: GPColor.textSecondary, lines: 0))
                }
                if appliedSuggestion {
                    dynamicStack.addArrangedSubview(gpLabel(
                        "Applied — \(suggestedText) is saved for \(host.gpDisplayName(fallback: "this PC")) and will be used from its next stream. Frame rate and codec were left as they are.",
                        font: GPFont.body(13, weight: .semibold),
                        color: GPColor.accent, lines: 0))
                } else {
                    let apply = gpPrimaryButton("Apply suggestion")
                    apply.addTarget(
                        self,
                        action: #selector(applySuggestionTapped),
                        for: .touchUpInside)
                    dynamicStack.addArrangedSubview(apply)
                    dynamicStack.addArrangedSubview(gpLabel(
                        "Nothing changes until you tap Apply. It saves resolution and bitrate only — frame rate and codec stay as they are.",
                        font: GPFont.body(13),
                        color: GPColor.textSecondary, lines: 0))
                }
            }

            let again = gpSecondaryButton("Run test again")
            again.addTarget(self, action: #selector(runTestTapped),
                            for: .touchUpInside)
            dynamicStack.addArrangedSubview(again)
        } else {
            dynamicStack.addArrangedSubview(gpLabel(
                "Tap Run test to measure ping, jitter and loss to \(host.gpDisplayName(fallback: "your PC")) and get a suggested bitrate and resolution.",
                font: GPFont.body(13),
                color: GPColor.textSecondary, lines: 0))
            let run = gpPrimaryButton("Run test")
            run.addTarget(self, action: #selector(runTestTapped),
                          for: .touchUpInside)
            dynamicStack.addArrangedSubview(run)
        }
    }

    private func resultRow(title: String, subtitle: String,
                           value: String) -> GPRow {
        let row = GPRow(showsChevron: false)
        row.isInfoOnly = true
        row.titleLabel.text = title
        row.subtitle = subtitle
        row.valueLabel.text = value
        return row
    }
}


// MARK: - Open-source licences (B-17)

/// Reads the bundled Licenses/ folder (copied into both targets'
/// Resources) so the notices that travel with the binary are also
/// readable in the app. Missing folder degrades to a plain note,
/// never a crash.
final class GPLicencesViewController: GPBaseViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        contentStack.addArrangedSubview(
            makeHeader(title: "Open-source licences",
                       subtitle: "Notices for the engine and bundled libraries",
                       showsBack: true))
        let textView = UITextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.textColor = GPColor.textSecondary
        textView.font = GPFont.body(13)
        textView.text = Self.bundledLicenceText()
        textView.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(textView)
        textView.heightAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.heightAnchor,
            multiplier: 0.72).isActive = true
    }

    private static func bundledLicenceText() -> String {
        guard let dir = Bundle.main.url(forResource: "Licenses",
                                        withExtension: nil),
              let files = try? FileManager.default
                .contentsOfDirectory(at: dir,
                                     includingPropertiesForKeys: nil)
        else {
            return "Licence notices are missing from this build."
        }
        let texts = files
            .filter { $0.pathExtension == "txt" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url -> String? in
                guard let body = try? String(contentsOf: url,
                                             encoding: .utf8)
                else { return nil }
                return "===== \(url.lastPathComponent) =====\n\n" + body
            }
        return texts.isEmpty
            ? "Licence notices are missing from this build."
            : texts.joined(separator: "\n\n")
    }
}
