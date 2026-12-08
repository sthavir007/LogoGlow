// LogoGlow — menu bar control for the glowing Apple logo on PROLED MacBook Pros.
//
// Two levers into corebrightnessd:
//   • live, no admin needed, via BrightnessSystemClient: `DisplayLogicalState` Blank (1) /
//     Unblank (2) makes the logo's control module ramp its brightness factor to 0 or back
//     to 1, over `LEPWMFactorFadeDuration` seconds, which is settable too. The screen and
//     Night Shift ignore it, but the keyboard backlight would blank too, so every Blank is
//     followed by a keyboard-only Unblank (setProperty:withKey:keyboardID:), which keeps
//     the keys lit. (`ClamshellUpdate` also fades the logo; avoid it, same keyboard issue.)
//   • brightness lock: the bundled `logoglow` CLI flattens CoreBrightness's logo curves
//     and restarts the daemon. It needs root, so a one-time setup installs it with a
//     sudoers rule that allows only that binary.

import SwiftUI
import AppKit
import CoreAudio
import AudioToolbox
import ServiceManagement
import Darwin

// MARK: - CoreBrightness bridge

final class Brightness {
    static let shared = Brightness()
    private let client: NSObject?
    private let queue = DispatchQueue(label: "logoglow.cb")
    private var lastLit: Bool?

    private init() {
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW)
        client = (NSClassFromString("BrightnessSystemClient") as? NSObject.Type)?.init()
    }

    private lazy var keyboardIDs: [UInt64] = {
        guard let kb = (NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type)?.init() else { return [] }
        let sel = NSSelectorFromString("copyKeyboardBacklightIDs")
        typealias Fn = @convention(c) (AnyObject, Selector) -> Unmanaged<NSArray>?
        let ids = unsafeBitCast(kb.method(for: sel), to: Fn.self)(kb, sel)?.takeRetainedValue() as? [NSNumber]
        return ids?.map { $0.uint64Value } ?? []
    }()

    /// Tell only the keyboard backlight the display is unblanked, so it never follows the logo down.
    /// Lid closed: tell the logo module the lid is open (so its factor isn't forced to 0),
    /// but tell the keyboard backlight it's closed (so the keys stay dark under the lid).
    func holdLidOpen() {
        queue.async {
            self.set(NSNumber(value: false), "ClamshellUpdate")
            self.toKeyboards(NSNumber(value: true), "ClamshellUpdate")
        }
    }

    /// Lid really open again: hand the keyboard its true state back.
    func releaseLid() {
        queue.async { self.toKeyboards(NSNumber(value: false), "ClamshellUpdate") }
    }

    private func toKeyboards(_ value: NSNumber, _ key: String) {
        guard let c = client else { return }
        let sel = NSSelectorFromString("setProperty:withKey:keyboardID:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, UInt64) -> Bool
        let fn = unsafeBitCast(c.method(for: sel), to: Fn.self)
        for id in keyboardIDs { _ = fn(c, sel, value, key as NSString, id) }
    }

    private func keepKeyboardLit() {
        guard let c = client else { return }
        let sel = NSSelectorFromString("setProperty:withKey:keyboardID:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, UInt64) -> Bool
        let fn = unsafeBitCast(c.method(for: sel), to: Fn.self)
        for id in keyboardIDs { _ = fn(c, sel, NSNumber(value: 2), "DisplayLogicalState" as NSString, id) }
    }

    private func set(_ value: NSNumber, _ key: String) {
        guard let c = client else { return }
        let sel = NSSelectorFromString("setProperty:forKey:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject, AnyObject) -> Bool
        let fn = unsafeBitCast(c.method(for: sel), to: Fn.self)
        _ = fn(c, sel, value, key as NSString)
    }

    func copy(_ key: String) -> Any? {
        guard let c = client else { return nil }
        let sel = NSSelectorFromString("copyPropertyForKey:")
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject) -> Unmanaged<AnyObject>?
        let fn = unsafeBitCast(c.method(for: sel), to: Fn.self)
        return fn(c, sel, key as NSString)?.takeRetainedValue()
    }

    private var lastFade: Double?

    private var swellGen = 0

    var factor: Double { (state?["Factor"] as? NSNumber)?.doubleValue ?? 0 }

    private func setFade(_ fade: Double) {
        if lastFade != fade { lastFade = fade; set(NSNumber(value: max(0.02, fade)), "LEPWMFactorFadeDuration") }
    }

    /// One pulse that tops out at `peak` (0…1 of the locked brightness): fade up, and the
    /// moment the logo's factor reaches `peak`, turn around and fade back down. The ramp
    /// eases out, so the up-fade is stretched to land on `peak` after about `rise` seconds.
    func swell(peak: Double, rise: Double, fall: Double) {
        queue.async {
            self.swellGen += 1
            let gen = self.swellGen
            let p = min(max(peak, 0.03), 1)
            let stretch = p >= 0.97 ? 1 : 1 - (1 - p).squareRoot()   // ease-out: time to reach p
            self.setFade(min(20, rise / stretch))
            self.lastLit = true
            self.set(NSNumber(value: 2), "DisplayLogicalState")
            let start = Date()
            func check() {
                guard gen == self.swellGen else { return }
                let elapsed = Date().timeIntervalSince(start)
                if self.factor >= p - 0.01 || elapsed > rise * 1.5 + 0.3 {
                    self.setFade(fall)
                    self.lastLit = false
                    self.set(NSNumber(value: 1), "DisplayLogicalState")
                    self.keepKeyboardLit()
                    self.queue.asyncAfter(deadline: .now() + 0.03) { self.keepKeyboardLit() }
                } else {
                    self.queue.asyncAfter(deadline: .now() + 0.012) { check() }
                }
            }
            check()
        }
    }

    /// Fade the logo in or out over `fade` seconds. Cheap; safe to call often (dedupes).
    func setLit(_ lit: Bool, fade: Double = 0.4, force: Bool = false) {
        queue.async {
            self.swellGen += 1  // cancel any pulse in flight
            if self.lastFade != fade || force {
                self.lastFade = fade
                self.set(NSNumber(value: max(0.02, fade)), "LEPWMFactorFadeDuration")
            }
            if !force, self.lastLit == lit { return }
            self.lastLit = lit
            self.set(NSNumber(value: lit ? 2 : 1), "DisplayLogicalState")
            if !lit {
                self.keepKeyboardLit()
                self.queue.asyncAfter(deadline: .now() + 0.03) { self.keepKeyboardLit() } // belt and braces
            }
        }
    }

    /// Hand control back to macOS: lit (or Apple's persistent "off"), default fade timing.
    func restore(off: Bool) {
        queue.sync {
            self.set(NSNumber(value: off ? 0 : 2), "LEBacklightMode")
            self.set(NSNumber(value: 2), "DisplayLogicalState")
            self.set(NSNumber(value: 0), "LEPWMFactorFadeDuration") // 0 = Apple's own curve
            self.lastLit = nil; self.lastFade = nil
        }
    }

    func ensureEnabled() { queue.async { self.set(NSNumber(value: 2), "LEBacklightMode") } }

    var state: [String: Any]? { copy("LEPWMState") as? [String: Any] }
    var supported: Bool { state != nil }
}

// MARK: - Privileged helper (the logoglow CLI)

enum Helper {
    static let path = "/usr/local/bin/logoglow"

    static let version = "2"
    /// Installed, but an older build than the one inside this app.
    static var outdated: Bool {
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: path); p.arguments = ["version"]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return true }
        p.waitUntilExit()
        let v = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return v != version
    }

    static var installed: Bool {
        FileManager.default.isExecutableFile(atPath: path) && run(["/usr/bin/sudo", "-n", "-l", path]) == 0
    }

    @discardableResult
    static func run(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    static func sudo(_ args: [String]) -> Bool { run(["/usr/bin/sudo", "-n", path] + args) == 0 }

    /// One admin prompt: copy the CLI to /usr/local/bin (root-owned) and allow
    /// this user to run exactly that binary with sudo, no password.
    static func install() -> Bool {
        guard let cli = Bundle.main.path(forResource: "logoglow", ofType: nil) else { return false }
        let user = NSUserName()
        let script = """
        set -e
        T=$(mktemp)
        printf '%s ALL=(root) NOPASSWD: \(path)\\n' '\(user)' > "$T"
        /usr/sbin/visudo -cf "$T" >/dev/null
        /usr/bin/install -d -m 755 /usr/local/bin
        /usr/bin/install -o root -g wheel -m 755 '\(cli)' \(path)
        /usr/bin/install -o root -g wheel -m 440 "$T" /etc/sudoers.d/logoglow
        rm -f "$T"
        """
        return admin(script)
    }

    static func uninstall() -> Bool {
        _ = sudo(["auto"])
        return admin("rm -f /etc/sudoers.d/logoglow \(path)")
    }

    private static func admin(_ sh: String) -> Bool {
        let escaped = sh.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var err: NSDictionary?
        NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?.executeAndReturnError(&err)
        return err == nil
    }
}

// MARK: - Log (~/Library/Logs/LogoGlow.log)

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/LogoGlow.log")
func log(_ msg: String) {
    let line = "\(Date().formatted(date: .omitted, time: .standard)) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
    else { try? Data(line.utf8).write(to: logURL) }
}

// MARK: - Music: tap system audio, find beats

final class BeatDetector {
    /// strength 0…1, band 0 = bass, 1 = mids, 2 = highs
    var onBeat: ((Float, Int) -> Void)?
    var onSilence: ((Bool) -> Void)?
    var sensitivity: Float = 0.5 // 0…1

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "logoglow.audio", qos: .userInteractive)

    // Three bands, each with its own running average: bass (kick), mids (snare, vocals, chords), highs (hats, claps).
    private var lpLow: Float = 0, lpMid: Float = 0
    private var history = [[Float]](repeating: [Float](repeating: 0, count: 48), count: 3)
    private var hi = 0
    private var listening = false
    private var buffers = 0, beatCount = 0
    private var armed = [true, true, true]
    private var lastReport = Date.distantPast
    private var lastBeat = Date.distantPast
    private var lastSound = Date.distantPast
    private var silent = true

    private(set) var running = false

    func start() -> String? {
        guard !running else { return nil }
        listenForOutputChanges()
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr else { return "Couldn't tap audio (\(err)). Allow LogoGlow under System Settings → Privacy → Audio Recording." }

        var agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LogoGlow Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        if let out = Self.defaultOutputUID() {
            agg[kAudioAggregateDeviceMainSubDeviceKey] = out
            agg[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: out]]
        }
        err = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggID)
        guard err == noErr else { stop(); return "Couldn't create audio device (\(err))." }

        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, queue) { [weak self] _, input, _, _, _ in
            self?.process(input)
        }
        guard err == noErr else { stop(); return "Couldn't read audio (\(err))." }
        err = AudioDeviceStart(aggID, procID)
        guard err == noErr else { stop(); return "Couldn't start audio (\(err))." }
        running = true
        log("audio tap started on \(Self.defaultOutputUID() ?? "?")")
        return nil
    }

    func stop() {
        if let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p) }
        procID = nil
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggID = AudioObjectID(kAudioObjectUnknown); tapID = AudioObjectID(kAudioObjectUnknown)
        running = false
    }

    /// Plugging in headphones (or switching to AirPods) changes the default output; the aggregate
    /// device was built around the old one and goes quiet, so rebuild it on the new device.
    private func listenForOutputChanges() {
        guard !listening else { return }
        listening = true
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
            guard let self, self.running else { return }
            log("output device changed, restarting tap")
            self.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in _ = self?.start() }
        }
    }

    private func process(_ input: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        var e: [Float] = [0, 0, 0]
        var n = 0
        for buf in abl {
            guard let data = buf.mData else { continue }
            let ch = max(Int(buf.mNumberChannels), 1)
            let frames = Int(buf.mDataByteSize) / MemoryLayout<Float>.size / ch
            let s = data.assumingMemoryBound(to: Float.self)
            for f in 0..<frames {
                var x: Float = 0
                for c in 0..<ch { x += s[f * ch + c] }
                x /= Float(ch)                       // mono mix
                lpLow += 0.0194 * (x - lpLow)        // < ~150 Hz
                lpMid += 0.279 * (x - lpMid)         // < ~2.5 kHz
                let bass = lpLow, mid = lpMid - lpLow, high = x - lpMid
                e[0] += bass * bass; e[1] += mid * mid; e[2] += high * high
            }
            n += frames
        }
        guard n > 0 else { return }
        for b in 0..<3 { e[b] /= Float(n) }
        buffers += 1
        if Date().timeIntervalSince(lastReport) > 10 {
            lastReport = Date()
            log(String(format: "audio %d buffers, %d beats, bass %.1e mid %.1e high %.1e", buffers, beatCount, e[0], e[1], e[2]))
            buffers = 0; beatCount = 0
        }

        let now = Date()
        if e[0] + e[1] + e[2] > 1e-6 { lastSound = now }
        let isSilent = now.timeIntervalSince(lastSound) > 1.5
        if isSilent != silent {
            silent = isSilent
            DispatchQueue.main.async { self.onSilence?(isSilent) }
        }

        let ratio = 1.9 - 0.8 * sensitivity                 // 1.1 (twitchy) … 1.9 (only big hits)
        let bandRatio: [Float] = [ratio, ratio * 1.25, ratio * 1.6]   // highs are spiky: ask more of them
        let floor: [Float] = [2e-5, 5e-6, 1.5e-6]
        var best: Float = 0, bestBand = -1
        for b in 0..<3 {
            let avg = history[b].reduce(0, +) / Float(history[b].count)
            if e[b] > floor[b], avg > 0 {
                let over = e[b] / (avg * bandRatio[b])
                // onset only: fire when a band jumps above its line, not on every buffer it stays there
                if over > 1, armed[b], over > best { best = over; bestBand = b }
                if over > 1 { armed[b] = false } else if over < 0.8 { armed[b] = true }
            } else { armed[b] = true }
            history[b][hi] = e[b]
        }
        hi = (hi + 1) % history[0].count

        if !isSilent, bestBand >= 0, now.timeIntervalSince(lastBeat) > 0.2 {
            lastBeat = now
            beatCount += 1
            let strength = min((best - 1) / 1.5, 1)
            let band = bestBand
            DispatchQueue.main.async { self.onBeat?(strength, band) }
        }
    }

    private static func defaultOutputUID() -> String? {
        var dev = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr else { return nil }
        addr.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &uid) == noErr, let u = uid else { return nil }
        return u.takeRetainedValue() as String
    }
}

// MARK: - Agents: Claude Code hooks → Darwin notifications

enum AgentEvent: String { case working, idle, attention }

final class AgentListener {
    static let prefix = "dev.logoglow.agent."
    var onEvent: ((AgentEvent) -> Void)?
    private var listening = false

    // notifyutil -p posts notify(3) names; the Darwin notify center delivers them here.
    func start() {
        guard !listening else { return }
        listening = true
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let me = Unmanaged.passUnretained(self).toOpaque()
        for e in [AgentEvent.working, .idle, .attention] {
            CFNotificationCenterAddObserver(center, me, { _, observer, name, _, _ in
                guard let observer, let raw = name?.rawValue as String?,
                      let e = AgentEvent(rawValue: String(raw.dropFirst(AgentListener.prefix.count))) else { return }
                let me = Unmanaged<AgentListener>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { me.onEvent?(e) }
            }, (Self.prefix + e.rawValue) as CFString, nil, .deliverImmediately)
        }
    }

    func stop() {
        guard listening else { return }
        listening = false
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
    }

    // ~/.claude/settings.json hooks
    static let settingsURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    static let hookEvents: [(String, AgentEvent)] = [
        ("UserPromptSubmit", .working), ("PreToolUse", .working),
        ("Notification", .attention), ("Stop", .idle),
    ]

    /// Sessions under ~/Agent (the always-on admin agent) don't drive the light.
    static func hookCommand(_ e: AgentEvent) -> String {
        "case \"${CLAUDE_PROJECT_DIR:-$PWD}\" in \"$HOME/Agent\"*) ;; *) /usr/bin/notifyutil -p \(prefix)\(e.rawValue) ;; esac"
    }

    static var hooksInstalled: Bool {
        (try? String(contentsOf: settingsURL, encoding: .utf8))?.contains(prefix) ?? false
    }

    static func setHooks(installed: Bool) -> String? {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL) {
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return "~/.claude/settings.json isn't valid JSON; left it alone."
            }
            root = obj
            try? data.write(to: settingsURL.appendingPathExtension("logoglow-backup"))
        }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for (event, agent) in hookEvents {
            var groups = (hooks[event] as? [[String: Any]] ?? []).filter { group in
                !((group["hooks"] as? [[String: Any]]) ?? []).contains { ($0["command"] as? String)?.contains(prefix) == true }
            }
            if installed {
                groups.append(["matcher": "", "hooks": [["type": "command",
                                                         "command": Self.hookCommand(agent)]]])
            }
            hooks[event] = groups.isEmpty ? nil : groups
        }
        root["hooks"] = hooks.isEmpty ? nil : hooks
        do {
            try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: settingsURL, options: .atomic)
        } catch { return "Couldn't write settings: \(error.localizedDescription)" }
        return nil
    }
}

// MARK: - Lid

enum Lid {
    static var closed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        let v = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
        return v ?? false
    }
}

// MARK: - Power: are we charging?

import IOKit.ps

final class PowerMonitor {
    struct State: Equatable { var onAC = false; var charging = false; var percent = 0 }
    var onChange: ((State, State) -> Void)?
    private(set) var state = State()
    private var source: CFRunLoopSource?

    func start() {
        state = Self.read()
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<PowerMonitor>.fromOpaque(ctx).takeUnretainedValue()
            let old = me.state, new = PowerMonitor.read()
            guard new != old else { return }
            me.state = new
            me.onChange?(old, new)
        }, ctx)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
    }

    static func read() -> State {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return State() }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0, max = d[kIOPSMaxCapacityKey] as? Int ?? 100
            return State(onAC: d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue,
                         charging: d[kIOPSIsChargingKey] as? Bool ?? false,
                         percent: max > 0 ? cur * 100 / max : 0)
        }
        return State()
    }
}

// MARK: - Model

enum Mode: String, CaseIterable, Identifiable {
    case steady, breathe, music, agents, off
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .steady: "sun.max.fill"
        case .breathe: "wind"
        case .music: "music.note"
        case .agents: "sparkles"
        case .off: "moon.fill"
        }
    }
}

@MainActor
final class Glow: ObservableObject {
    @AppStorage("mode") private var storedMode = Mode.steady.rawValue
    @AppStorage("breathePeriod") var breathePeriod = 3.0 { didSet { if active == .breathe { apply() } } }
    @AppStorage("musicSensitivity") var musicSensitivity = 0.5 { didSet { beats.sensitivity = Float(musicSensitivity) } }
    @AppStorage("lockOn") var lockOn = false
    @AppStorage("lockPercent") var lockPercent = 100.0
    @AppStorage("pulsePercent") var pulsePercent = 60.0
    @AppStorage("dimInDark") var dimInDark = true
    @AppStorage("darkPercent") var darkPercent = 15.0
    /// How bright pulses get right now: softer when the room is dark.
    var pulsePeak: Double {
        let base = pulsePercent / 100
        return dimInDark && isDark ? min(base, darkPercent / 100) : base
    }
    var isDark: Bool { lux < 15 || lidMode }   // under a closed lid it's always "dark"

    // Lid-closed charge light
    @AppStorage("lidLight") var lidLight = true { didSet { syncLidAwake() } }
    @Published var helperOutdated = Helper.outdated
    @Published var lidMode = false          // lid shut and we're pulsing under it
    private var lidAwake = false
    private var lastHeartbeat = Date.distantPast
    private var wasLidClosed = Lid.closed
    static let heartbeatURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LogoGlow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("lid-light-heartbeat")
    }()

    var lidLightWanted: Bool {
        lidLight && chargePulse && active == .steady && power.charging && helperInstalled && !helperOutdated
    }

    /// While charging (and wanted), keep the Mac from sleeping when the lid shuts, via the
    /// helper's watchdogged `lidawake`. A heartbeat file proves we're still alive.
    func syncLidAwake() {
        let want = lidLightWanted
        if want != lidAwake {
            lidAwake = want
            let args = want ? ["lidawake", "on", Self.heartbeatURL.path] : ["lidawake", "off"]
            if want { touchHeartbeat(force: true) } else { try? FileManager.default.removeItem(at: Self.heartbeatURL) }
            DispatchQueue.global().async { _ = Helper.sudo(args) }
        }
        if want { touchHeartbeat() }
    }

    private func touchHeartbeat(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastHeartbeat) > 10 else { return }
        lastHeartbeat = Date()
        FileManager.default.createFile(atPath: Self.heartbeatURL.path, contents: Data())
    }

    private func lidChanged(closed: Bool) {
        if closed {
            guard lidLightWanted else { return }
            lidMode = true
            chargeLoop()
        } else if lidMode {
            lidMode = false
            cb.releaseLid()
            apply()
        }
    }

    /// Charging finished (or unplugged) with the lid shut: fade out, let the Mac sleep.
    private func endLidLight() {
        chargeGen += 1
        lidMode = false
        cb.setLit(false, fade: 1.5, force: true)
        syncLidAwake()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            guard Lid.closed else { return }
            Helper.run(["/usr/bin/pmset", "sleepnow"])
        }
    }
    @AppStorage("chargePulse") var chargePulse = true { didSet { if active == .steady { apply() } } }
    @Published var power = PowerMonitor.State()

    @Published var mode: Mode = .steady { didSet { storedMode = mode.rawValue; updateAuto(); apply() } }
    /// Auto: Claude Code working → Agents light; Spotify playing → Music; otherwise the mode you picked.
    @AppStorage("autoSwitch") var autoSwitch = true { didSet { updateAuto(); apply() } }
    @Published private(set) var autoMode: Mode?
    var active: Mode { autoMode ?? mode }
    private var spotifyPlaying = false
    private var lastAgentEvent = Date.distantPast

    private func updateAuto() {
        var next: Mode?
        if autoSwitch {
            let age = Date().timeIntervalSince(lastAgentEvent)
            let claudeBusy = (agentEvent == .working && age < 600) || (agentEvent == .attention && age < 60)
            if claudeBusy { next = .agents }
            else if spotifyPlaying { next = .music }
        }
        if next == mode { next = nil }
        guard next != autoMode else { return }
        let before = active
        autoMode = next
        if active != before { apply() }
    }
    @Published var nits: Double = 0
    @Published var screenNits: Double = 0
    @Published var lux: Double = 0
    @Published var supported = true
    @Published var helperInstalled = Helper.installed
    @Published var hooksInstalled = AgentListener.hooksInstalled
    @Published var agentEvent: AgentEvent = .idle
    @Published var note: String?
    @Published var busy = false
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    nonisolated(unsafe) private let cb = Brightness.shared
    private let beats = BeatDetector()
    private let agents = AgentListener()
    private var timer: Timer?
    private var flashOff: DispatchWorkItem?
    private var attentionDeadline = Date.distantPast
    private var musicSilent = true
    private let powerMonitor = PowerMonitor()
    private var chargeGen = 0

    init() {
        if breathePeriod < 1.5 { breathePeriod = 3 }
        mode = Mode(rawValue: storedMode) ?? .steady
        beats.sensitivity = Float(musicSensitivity)
        beats.onBeat = { [weak self] strength, band in self?.flash(strength: strength, band: band) }
        beats.onSilence = { [weak self] s in self?.musicSilent = s; self?.cb.setLit(s, fade: s ? 0.8 : 0.4) }
        agents.onEvent = { [weak self] e in self?.agentChanged(e) }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main) { [weak self] n in
            let state = n.userInfo?["Player State"] as? String
            Task { @MainActor in
                guard let self else { return }
                self.spotifyPlaying = state == "Playing"
                log("spotify \(state ?? "?")")
                self.updateAuto()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == "com.spotify.client" else { return }
            Task { @MainActor in self?.spotifyPlaying = false; self?.updateAuto() }
        }
        // stale "working" (Claude killed mid-task, no Stop hook) expires after 10 min
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateAuto() }
        }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            try? FileManager.default.removeItem(at: Glow.heartbeatURL)
            _ = Helper.sudo(["lidawake", "off"])
            Brightness.shared.releaseLid()
            // never leave the logo stuck dark mid-fade
            Brightness.shared.restore(off: UserDefaults.standard.string(forKey: "mode") == Mode.off.rawValue)
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if Lid.closed, self.lidLightWanted {   // lid just shut while charging: keep going
                    self.wasLidClosed = true
                    if !self.lidMode { self.lidChanged(closed: true) }
                } else { self.pause() }
            }
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.lidMode, !Lid.closed { self.lidMode = false; self.cb.releaseLid() }
                if !self.lidMode { self.apply() }
            }
        }
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }
        powerMonitor.onChange = { [weak self] old, new in
            Task { @MainActor in self?.powerChanged(old, new) }
        }
        powerMonitor.start()
        power = powerMonitor.state
        refresh()
        apply()
    }
    private var signalSources: [DispatchSourceSignal] = []

    func refresh() {
        let closed = Lid.closed
        if closed != wasLidClosed { wasLidClosed = closed; lidChanged(closed: closed) }
        syncLidAwake()
        guard let s = cb.state else { supported = false; return }
        supported = true
        nits = (s["FinalNits"] as? NSNumber)?.doubleValue ?? 0
        screenNits = (s["DisplayNits"] as? NSNumber)?.doubleValue ?? 0
        lux = (s["Lux"] as? NSNumber)?.doubleValue ?? 0
    }

    // Run the current mode.
    func apply() {
        chargeGen += 1
        timer?.invalidate(); timer = nil
        flashOff?.cancel()
        if active != .music, beats.running { beats.stop() }
        if active != .agents, !autoSwitch { agents.stop() }
        note = nil
        cb.ensureEnabled()
        if autoSwitch { agents.start() }
        log("mode \(active.rawValue)\(autoMode != nil ? " (auto)" : "")")

        switch active {
        case .steady:
            if chargePulse, power.charging { chargeLoop() }
            else { cb.setLit(true, fade: 0.6, force: true) }
        case .off:
            cb.setLit(false, fade: 0.8, force: true)
        case .breathe:
            pulse(period: breathePeriod)
        case .music:
            musicSilent = true
            cb.setLit(true, fade: 0.5, force: true)
            if let err = beats.start() { note = err }
        case .agents:
            agents.start()
            agentChanged(agentEvent)
            if !hooksInstalled { note = "Connect Claude Code below so it can drive the logo." }
        }
    }

    /// Screen asleep: stop every effect so nothing lights the logo behind macOS's back.
    func pause() {
        chargeGen += 1
        timer?.invalidate(); timer = nil
        flashOff?.cancel()
        if beats.running { beats.stop() }
        agents.stop()
    }

    /// Charging: power swells in slowly, then drops away fast, like it's filling up.
    /// The lower the battery, the harder it works: a quicker swell.
    private func chargeLoop() {
        chargeGen += 1
        let gen = chargeGen
        func cycle() {
            guard gen == chargeGen else { return }
            let pct = Double(power.percent) / 100
            let rise = 0.9 + 1.3 * pct          // 0.9 s nearly empty … 2.2 s nearly full
            if lidMode { cb.holdLidOpen() }
            cb.swell(peak: pulsePeak, rise: rise, fall: 0.35)
            DispatchQueue.main.asyncAfter(deadline: .now() + rise + 0.35 + 0.5) { cycle() }
        }
        cb.setLit(false, fade: 0.3, force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { cycle() }
    }

    /// Plug in: two quick blips, then the charge pulse. Unplug or full: settle to steady.
    private func powerChanged(_ old: PowerMonitor.State, _ new: PowerMonitor.State) {
        power = new
        if lidMode, !new.charging { endLidLight(); return }
        syncLidAwake()
        guard active == .steady, chargePulse, old.charging != new.charging else { return }
        chargeGen += 1
        let gen = chargeGen
        if new.charging {
            cb.setLit(false, fade: 0.1, force: true)
            for at in [0.2, 0.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
                    guard let self, gen == self.chargeGen else { return }
                    self.cb.swell(peak: self.pulsePeak, rise: 0.07, fall: 0.12)
                }
            }
            let t = 1.0
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                guard let self, gen == self.chargeGen else { return }
                self.chargeLoop()
            }
        } else {
            cb.setLit(true, fade: 0.8, force: true)
        }
    }

    /// Continuous breathing: each half-period is one full fade, so it never sits still.
    private func pulse(period: Double, until deadline: Date? = nil) {
        timer?.invalidate()
        let half = period / 2
        cb.setLit(false, fade: 0.4, force: true)
        let beat = { [weak self] in
            guard let self else { return }
            if let d = deadline, Date() > d { self.agentChanged(.idle); return }
            self.cb.swell(peak: self.pulsePeak, rise: half, fall: half)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { beat() }
        timer = Timer.scheduledTimer(withTimeInterval: period, repeats: true) { _ in
            Task { @MainActor in beat() }
        }
    }

    /// Music: snap up on the beat, then glide back down.
    /// Louder hits glow brighter; bass rings out longest, hats are a quick blink.
    private func flash(strength: Float, band: Int) {
        guard active == .music, !musicSilent else { return }
        let peak = pulsePeak * (0.45 + 0.55 * Double(strength))
        let fall = [0.45, 0.3, 0.18][band]
        cb.swell(peak: peak, rise: 0.04, fall: fall)
    }

    private func agentChanged(_ e: AgentEvent) {
        agentEvent = e
        lastAgentEvent = Date()
        updateAuto()
        guard active == .agents else { return }
        timer?.invalidate(); timer = nil
        switch e {
        case .idle:      cb.setLit(true, fade: 0.8, force: true)
        case .working:   pulse(period: 2.4)                                        // slow breathing while it works
        case .attention: pulse(period: 0.6, until: Date().addingTimeInterval(60))  // quick throb until you answer
        }
    }

    // Brightness lock (admin helper).
    func applyLock() {
        guard helperInstalled else { return }
        let pct = lockPercent, on = lockOn
        busy = true
        DispatchQueue.global().async {
            let ok = on ? Helper.sudo(["set", String(format: "%.0f%%", pct)]) : Helper.sudo(["auto"])
            DispatchQueue.main.async {
                self.busy = false
                if !ok { self.note = "Brightness helper failed. Try Settings → Reinstall helper." }
                self.apply() // daemon restarted; put our mode back
            }
        }
    }

    func installHelper() {
        busy = true
        DispatchQueue.global().async {
            let ok = Helper.install()
            DispatchQueue.main.async {
                self.busy = false
                self.helperInstalled = Helper.installed
                self.helperOutdated = Helper.outdated
                if ok, self.helperInstalled { self.lockOn = true; self.applyLock() }
                else if !ok { self.note = "Setup cancelled." }
            }
        }
    }

    func uninstallHelper() {
        DispatchQueue.global().async {
            _ = Helper.uninstall()
            DispatchQueue.main.async { self.helperInstalled = Helper.installed; self.lockOn = false; self.apply() }
        }
    }

    func setHooks(_ on: Bool) {
        note = AgentListener.setHooks(installed: on)
        hooksInstalled = AgentListener.hooksInstalled
        if active == .agents, note == nil, !on { note = "Disconnected from Claude Code." }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { note = "Login item: \(error.localizedDescription)" }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func quit() {
        beats.stop()
        NSApp.terminate(nil) // willTerminate hands the logo back to macOS
    }
}

// MARK: - UI

struct GlowMeter: View {
    let nits: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.08))
                Capsule()
                    .fill(LinearGradient(colors: [.white.opacity(0.55), .white], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(6, g.size.width * min(1, nits / 1000)))
                    .shadow(color: .white.opacity(nits / 1000), radius: 8)
                    .animation(.easeOut(duration: 0.25), value: nits)
            }
        }
        .frame(height: 6)
    }
}

struct ModeButton: View {
    let mode: Mode
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: mode.symbol).font(.system(size: 15, weight: .medium))
                Text(mode.title).font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Color.white.opacity(0.16) : Color.white.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Color.white.opacity(0.35) : .clear, lineWidth: 1))
            .foregroundStyle(selected ? .white : .secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct Panel: View {
    @ObservedObject var g: Glow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if !g.supported {
                Text("No glowing logo on this Mac. LogoGlow needs a MacBook Pro with the PROLED XDR display.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                modes
                modeOptions
                if g.mode != .off { pulseLevel }
                Divider().opacity(0.4)
                lock
            }
            if let n = g.note {
                Text(n).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Divider().opacity(0.4)
            footer
        }
        .padding(16)
        .frame(width: 330)
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("LogoGlow").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("\(Int(g.nits.rounded())) nits").font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GlowMeter(nits: g.nits)
            Text("screen \(Int(g.screenNits)) nits · room \(Int(g.lux)) lux")
                .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
        }
    }

    var modes: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(Mode.allCases) { m in
                    ModeButton(mode: m, selected: g.active == m) { g.mode = m }
                }
            }
            Toggle(isOn: $g.autoSwitch) {
                Text(g.autoMode == .music ? "Auto · Spotify is playing → Music"
                     : g.autoMode == .agents ? "Auto · Claude is working → Agents"
                     : "Auto: Music when Spotify plays, Agents when Claude works")
                    .font(.caption)
            }
            .toggleStyle(.switch).controlSize(.mini)
        }
    }

    @ViewBuilder var modeOptions: some View {
        switch g.active {
        case .steady:
            VStack(alignment: .leading, spacing: 6) {
                caption(g.lockOn ? "Lit, locked at \(Int(g.lockPercent))%." : "Lit, following Apple's automatic brightness.")
                Toggle(isOn: $g.chargePulse) {
                    HStack(spacing: 5) {
                        Image(systemName: g.power.charging ? "bolt.fill" : "bolt")
                            .foregroundStyle(g.power.charging ? .green : .secondary)
                        Text("Pulse while charging").font(.caption)
                        if g.power.charging { Text("· \(g.power.percent)%").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                    }
                }
                .toggleStyle(.switch).controlSize(.mini)
                if g.chargePulse {
                    if g.helperInstalled && !g.helperOutdated {
                        Toggle(isOn: $g.lidLight) {
                            HStack(spacing: 5) {
                                Image(systemName: "laptopcomputer").foregroundStyle(g.lidMode ? .green : .secondary)
                                Text(g.lidMode ? "Lid closed: pulsing until charged" : "Keep pulsing with the lid closed").font(.caption)
                            }
                        }
                        .toggleStyle(.switch).controlSize(.mini)
                    } else {
                        Button(g.helperOutdated ? "Update helper to pulse with the lid closed…" : "Enable brightness lock to pulse with the lid closed")
                        { if g.helperOutdated { g.installHelper() } }
                        .controlSize(.small).disabled(!g.helperOutdated)
                    }
                }
            }
        case .off:
            caption("Logo off.")
        case .breathe:
            VStack(alignment: .leading, spacing: 4) {
                HStack { caption("Pulse every"); Spacer(); caption(String(format: "%.1f s", g.breathePeriod)) }
                Slider(value: $g.breathePeriod, in: 1.5...10, step: 0.5)
            }
        case .music:
            VStack(alignment: .leading, spacing: 4) {
                caption("Flashes on the beat of whatever's playing. Stays lit when it's quiet.")
                HStack { caption("Sensitivity"); Spacer(); caption("\(Int(g.musicSensitivity * 100))%") }
                Slider(value: $g.musicSensitivity, in: 0...1)
            }
        case .agents:
            VStack(alignment: .leading, spacing: 8) {
                caption("Pulses while Claude Code works, blinks fast when it needs you.")
                HStack {
                    Circle().fill(g.agentEvent == .attention ? .orange : g.agentEvent == .working ? .green : .gray)
                        .frame(width: 7, height: 7)
                    caption(g.agentEvent == .attention ? "needs you" : g.agentEvent == .working ? "working" : "idle")
                    Spacer()
                    Button(g.hooksInstalled ? "Disconnect" : "Connect Claude Code") { g.setHooks(!g.hooksInstalled) }
                        .controlSize(.small)
                }
            }
        }
    }

    var pulseLevel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                caption("Pulse brightness")
                Slider(value: $g.pulsePercent, in: 5...100, step: 5)
                Text("\(Int(g.pulsePercent))%").font(.caption.monospacedDigit()).frame(width: 34, alignment: .trailing)
            }
            Toggle(isOn: $g.dimInDark) {
                HStack(spacing: 5) {
                    Image(systemName: "moon.zzz.fill").foregroundStyle(g.dimInDark && g.isDark ? .indigo : .secondary)
                    Text(g.dimInDark && g.isDark ? "Dark room: pulses softened to \(Int(min(g.pulsePercent, g.darkPercent)))%"
                                                 : "Softer pulses in a dark room").font(.caption)
                }
            }
            .toggleStyle(.switch).controlSize(.mini)
            if g.dimInDark {
                HStack(spacing: 8) {
                    caption("Dark-room level")
                    Slider(value: $g.darkPercent, in: 3...60, step: 1)
                    Text("\(Int(g.darkPercent))%").font(.caption.monospacedDigit()).frame(width: 34, alignment: .trailing)
                }
            }
        }
    }

    var lock: some View {
        VStack(alignment: .leading, spacing: 8) {
            if g.helperInstalled {
                Toggle(isOn: Binding(get: { g.lockOn }, set: { g.lockOn = $0; g.applyLock() })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Lock brightness").font(.system(size: 13, weight: .medium))
                        Text("Ignore screen brightness and room light").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch).controlSize(.small).disabled(g.busy)
                if g.lockOn {
                    HStack(spacing: 8) {
                        Image(systemName: "sun.min").foregroundStyle(.secondary)
                        Slider(value: $g.lockPercent, in: 2...100, step: 1) { editing in
                            if !editing { g.applyLock() }
                        }
                        .disabled(g.busy)
                        Image(systemName: "sun.max.fill").foregroundStyle(.secondary)
                        Text("\(Int(g.lockPercent))%").font(.caption.monospacedDigit()).frame(width: 34, alignment: .trailing)
                    }
                    Button("Full send · 100%") { g.lockPercent = 100; g.applyLock() }
                        .controlSize(.small).disabled(g.busy || g.lockPercent == 100)
                }
            } else {
                Text("Brightness lock").font(.system(size: 13, weight: .medium))
                caption("macOS ties the logo to your screen and the room light. Locking it needs a one-time admin password.")
                Button("Enable brightness lock…") { g.installHelper() }.disabled(g.busy)
            }
        }
    }

    var footer: some View {
        HStack {
            Toggle("Open at login", isOn: Binding(get: { g.launchAtLogin }, set: { g.setLaunchAtLogin($0) }))
                .toggleStyle(.checkbox).font(.caption)
            Spacer()
            Menu {
                if g.helperInstalled {
                    Button("Reinstall helper") { g.installHelper() }
                    Button("Remove helper & restore Apple default") { g.uninstallHelper() }
                }
                Button("Quit LogoGlow") { g.quit() }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
    }

    func caption(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

@main
struct LogoGlowApp: App {
    @StateObject private var glow = Glow()
    var body: some Scene {
        MenuBarExtra {
            Panel(g: glow)
        } label: {
            Image(systemName: glow.mode == .off ? "light.min" : "light.max")
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)
    }
}
