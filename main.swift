// VolumeKnob — make keyboard volume keys / knobs control an external monitor's
// speakers over DDC/CI on Apple Silicon Macs.
//
// macOS can't change the volume of HDMI/DisplayPort audio, so this intercepts
// the volume up/down/mute keys while the sound output is a DisplayPort/HDMI
// monitor and sends the volume to the monitor itself (VCP code 0x62).
//
// It only listens to key events while that monitor is the sound output;
// otherwise the event tap is off and the process sleeps (no timers, no polling).
//
// Usage:
//   VolumeKnob                run as a menu bar app (needs Accessibility)
//   VolumeKnob get            print current monitor volume
//   VolumeKnob set <0-100>    set monitor volume

import AppKit
import CoreAudio
import IOKit
import os

let log = Logger(subsystem: "local.volumeknob", category: "ddc")
let defaults = UserDefaults.standard

// MARK: - Private Apple Silicon DDC API (same calls MonitorControl / m1ddc use)

@_silgen_name("IOAVServiceCreateWithService")
func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?

@_silgen_name("IOAVServiceCopyEDID")
func IOAVServiceCopyEDID(_ service: CFTypeRef, _ edid: UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn

@_silgen_name("IOAVServiceReadI2C")
func IOAVServiceReadI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ offset: UInt32,
                        _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> IOReturn

@_silgen_name("IOAVServiceWriteI2C")
func IOAVServiceWriteI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ dataAddress: UInt32,
                         _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> IOReturn

final class DDC {
    static let chipAddress: UInt32 = 0x37
    static let dataAddress: UInt32 = 0x51
    static let vcpVolume: UInt8 = 0x62

    let service: CFTypeRef
    let name: String

    private init(service: CFTypeRef, name: String) {
        self.service = service
        self.name = name
    }

    /// All external displays reachable over DDC, named from their EDID.
    /// Call on the main thread.
    static func all() -> [DDC] {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var found: [DDC] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            guard location == "External", let svc = IOAVServiceCreateWithService(kCFAllocatorDefault, entry) else { continue }
            let service = svc.takeRetainedValue()
            found.append(DDC(service: service, name: edidName(service) ?? "External Display"))
        }
        return found
    }

    /// The display whose name matches the sound output (CoreAudio names DisplayPort/HDMI
    /// devices after the EDID), or the first external display.
    static func forAudioDevice(named audioName: String?) -> DDC? {
        let displays = all()
        return displays.first { $0.name == audioName } ?? displays.first
    }

    private static func edidName(_ service: CFTypeRef) -> String? {
        var edid: Unmanaged<CFData>?
        guard IOAVServiceCopyEDID(service, &edid) == kIOReturnSuccess,
              let data = edid?.takeRetainedValue() as Data?, data.count >= 128 else { return nil }
        let b = [UInt8](data)
        // Detailed descriptors at 54/72/90/108; tag 0xFC = monitor name.
        for off in stride(from: 54, through: 108, by: 18) where b[off] == 0 && b[off + 1] == 0 && b[off + 3] == 0xFC {
            return String(bytes: b[(off + 5)..<(off + 18)], encoding: .ascii)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    @discardableResult
    func write(vcp: UInt8, value: UInt16) -> Bool {
        var packet: [UInt8] = [0x84, 0x03, vcp, UInt8(value >> 8), UInt8(value & 0xFF), 0]
        packet[5] = packet[0..<5].reduce(UInt8(0x6E ^ 0x51), ^)
        var codes: [IOReturn] = []
        // Monitors often drop single writes; send twice like MonitorControl does.
        for _ in 0..<2 {
            usleep(10_000)
            codes.append(IOAVServiceWriteI2C(service, DDC.chipAddress, DDC.dataAddress, &packet, UInt32(packet.count)))
        }
        log.info("write vcp=\(vcp, format: .hex) value=\(value) rc=\(codes.map { String(format: "0x%x", $0) }.joined(separator: ","), privacy: .public)")
        return codes.contains(kIOReturnSuccess)
    }

    func read(vcp: UInt8) -> (current: UInt16, max: UInt16)? {
        for _ in 0..<2 {
            var request: [UInt8] = [0x82, 0x01, vcp, 0]
            request[3] = request[0..<3].reduce(UInt8(0x6E ^ 0x51), ^)
            usleep(10_000)
            guard IOAVServiceWriteI2C(service, DDC.chipAddress, DDC.dataAddress, &request, UInt32(request.count)) == kIOReturnSuccess else {
                continue
            }
            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 12)
            guard IOAVServiceReadI2C(service, DDC.chipAddress, 0, &reply, UInt32(reply.count)) == kIOReturnSuccess else {
                continue
            }
            // reply: [src, len, 0x02, result, vcp, type, maxH, maxL, curH, curL, chk]
            guard reply[2] == 0x02, reply[3] == 0x00, reply[4] == vcp else { continue }
            let maxV = UInt16(reply[6]) << 8 | UInt16(reply[7])
            let cur = UInt16(reply[8]) << 8 | UInt16(reply[9])
            return (cur, maxV == 0 ? 100 : maxV)
        }
        return nil
    }
}

// MARK: - Sound output

var defaultOutputAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                      mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)

/// The default output device, and whether it's a DisplayPort/HDMI monitor.
func soundOutput() -> (isMonitor: Bool, name: String?) {
    var deviceID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress, 0, nil, &size, &deviceID) == noErr else {
        return (false, nil)
    }
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var transport = UInt32(0)
    size = UInt32(MemoryLayout<UInt32>.size)
    AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport)

    addr.mSelector = kAudioObjectPropertyName
    var name: Unmanaged<CFString>?
    size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &name)

    let isMonitor = transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI
    return (isMonitor, name?.takeRetainedValue() as String?)
}

// MARK: - Native macOS volume overlay (private OSD.framework, same one the system uses)

final class NativeOSD {
    private typealias ShowFn = @convention(c) (NSObject, Selector, Int64, UInt32, UInt32, UInt32, UInt32, UInt32, Bool) -> Void
    private let manager: NSObject
    private let selector = NSSelectorFromString("showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:")
    private let show: ShowFn

    init?() {
        guard dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_NOW) != nil,
              let cls = NSClassFromString("OSDManager") as? NSObject.Type,
              let mgr = cls.perform(NSSelectorFromString("sharedManager"))?.takeUnretainedValue() as? NSObject,
              mgr.responds(to: selector) else { return nil }
        manager = mgr
        show = unsafeBitCast(mgr.method(for: selector), to: ShowFn.self)
    }

    func show(volume: Int, max: Int, muted: Bool) {
        let image: Int64 = muted || volume == 0 ? 4 : 3 // 3 = speaker, 4 = speaker muted
        show(manager, selector, image, NativeOSD.activeDisplay(), 0x1F4, 1000, UInt32(muted ? 0 : volume), UInt32(max), false)
    }

    // The display the pointer is on, like the built-in volume keys.
    static func activeDisplay() -> CGDirectDisplayID {
        let p = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) }),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return CGMainDisplayID()
        }
        return id.uint32Value
    }
}

// MARK: - Volume controller (all DDC I/O happens on one serial queue)

final class VolumeController {
    enum Op { case delta(Int), toggleMute, set(Int) }
    struct State { var volume: Int; var max: Int; var muted: Bool }

    private let queue = DispatchQueue(label: "volumeknob.ddc", qos: .userInteractive)
    private let lock = NSLock()
    private var ops: [Op] = []
    private var drainScheduled = false

    // Only touched on `queue`.
    private var ddc: DDC?
    private var volume = defaults.object(forKey: "volume") as? Int ?? 20 // last value we set
    private var maxVolume = 100
    private var mutedFrom: Int?
    private var lastSync = Date.distantPast
    // Some monitors (LG included) intermittently stop answering DDC reads while
    // still accepting writes. After one failed read we stop asking until replug/wake.
    private var readsWork = true

    /// Main thread: latest state, for the menu.
    private(set) var state = State(volume: defaults.object(forKey: "volume") as? Int ?? 20, max: 100, muted: false)
    var onChange: ((State, _ showOSD: Bool) -> Void)?
    var onMonitorChange: ((String?) -> Void)?

    /// Re-find the monitor's DDC service (after plug/unplug/wake/output change).
    func rediscover() {
        let display = DDC.forAudioDevice(named: soundOutput().name) // IOKit lookup on the main thread
        log.info("rediscover: \(display?.name ?? "no monitor", privacy: .public)")
        queue.async {
            self.ddc = display
            self.lastSync = .distantPast
            self.readsWork = true
        }
        onMonitorChange?(display?.name)
    }

    func submit(_ op: Op) {
        lock.lock()
        ops.append(op)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { self.drain() } }
    }

    private func drain() {
        lock.lock()
        let todo = ops
        ops.removeAll()
        drainScheduled = false
        lock.unlock()
        guard let ddc else { log.error("key press but no monitor service"); return }

        // No polling: re-read the real volume only on the first press after a pause,
        // so changes made with the monitor's own buttons are picked up.
        if readsWork, Date().timeIntervalSince(lastSync) > 10 {
            if let v = ddc.read(vcp: DDC.vcpVolume) {
                volume = Int(v.current)
                maxVolume = Int(v.max)
                if volume > 0 { mutedFrom = nil }
            } else {
                readsWork = false
            }
        }
        var fromKeys = false
        for op in todo {
            switch op {
            case .delta(let d):
                fromKeys = true
                if let m = mutedFrom { volume = m; mutedFrom = nil }
                volume = min(max(volume + d, 0), maxVolume)
            case .toggleMute:
                fromKeys = true
                if let m = mutedFrom { volume = m; mutedFrom = nil } else { mutedFrom = volume; volume = 0 }
            case .set(let v):
                mutedFrom = nil
                volume = min(max(v, 0), maxVolume)
            }
        }
        let s = State(volume: volume, max: maxVolume, muted: mutedFrom != nil)
        DispatchQueue.main.async {
            self.state = s
            self.onChange?(s, fromKeys)
        }

        // Ops that arrive during this write are coalesced into the next drain.
        var written = ddc.write(vcp: DDC.vcpVolume, value: UInt16(s.volume))
        if !written, let fresh = DispatchQueue.main.sync(execute: { DDC.forAudioDevice(named: soundOutput().name) }) {
            // Stale service (e.g. monitor replugged): retry once on a fresh one.
            self.ddc = fresh
            written = fresh.write(vcp: DDC.vcpVolume, value: UInt16(s.volume))
        }
        if written {
            lastSync = Date()
            defaults.set(mutedFrom ?? s.volume, forKey: "volume")
        } else {
            log.error("write failed; will look for the monitor again")
            DispatchQueue.main.async { self.rediscover() }
        }
    }
}

// MARK: - Media-key event tap

let NX_KEYTYPE_SOUND_UP = 0
let NX_KEYTYPE_SOUND_DOWN = 1
let NX_KEYTYPE_MUTE = 7

let controller = VolumeController()
var eventTap: CFMachPort?
var monitorName: String?
var tapWanted = false

var step: Int {
    get { defaults.object(forKey: "step") as? Int ?? 2 }
    set { defaults.set(newValue, forKey: "step") }
}

func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = eventTap, tapWanted { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    guard type.rawValue == 14, // NSEventTypeSystemDefined (media keys)
          let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else {
        return Unmanaged.passUnretained(event)
    }
    let keyCode = (ns.data1 & 0xFFFF0000) >> 16
    guard [NX_KEYTYPE_SOUND_UP, NX_KEYTYPE_SOUND_DOWN, NX_KEYTYPE_MUTE].contains(keyCode) else {
        return Unmanaged.passUnretained(event)
    }
    let keyDown = ((ns.data1 & 0xFF00) >> 8) == 0x0A
    if keyDown {
        // Shift+Option = fine steps, like macOS.
        let s = ns.modifierFlags.contains([.shift, .option]) ? 1 : step
        switch keyCode {
        case NX_KEYTYPE_SOUND_UP: controller.submit(.delta(s))
        case NX_KEYTYPE_SOUND_DOWN: controller.submit(.delta(-s))
        default: controller.submit(.toggleMute)
        }
    }
    return nil // swallow so macOS doesn't show its "can't change volume" overlay
}

/// The tap is only on while a DDC monitor is connected and is the sound output.
func updateTap() {
    tapWanted = monitorName != nil && soundOutput().isMonitor
    if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: tapWanted) }
    statusBar?.refresh()
}

/// Creating an active tap needs Accessibility. Unlike AXIsProcessTrusted() (cached per
/// process, never flips after a grant), this is checked live, so we just retry it.
func startTap() -> Bool {
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: CGEventMask(1 << 14), callback: tapCallback, userInfo: nil) else {
        return false
    }
    eventTap = tap
    CGEvent.tapEnable(tap: tap, enable: false)
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
    log.info("event tap ready")
    updateTap()
    return true
}

// MARK: - Menu bar

final class StatusBar: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let steps: [(String, Int)] = [("Fine (1)", 1), ("Normal (2)", 2), ("Coarse (4)", 4), ("Large (6)", 6)]

    override init() {
        super.init()
        item.button?.image = StatusBar.glyph()
        item.button?.toolTip = "VolumeKnob"
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        slider.target = self
        slider.action = #selector(sliderMoved)
        slider.isContinuous = true
    }

    func refresh() {
        item.button?.appearsDisabled = !tapWanted
    }

    /// Keep the slider in sync while the menu is open (knob turns, mute).
    func show(_ s: VolumeController.State) {
        slider.maxValue = Double(s.max)
        slider.doubleValue = Double(s.muted ? 0 : s.volume)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status: String
        if eventTap == nil { status = "Needs Accessibility permission" }
        else if monitorName == nil { status = "No DDC monitor connected" }
        else if !soundOutput().isMonitor { status = "Sound isn't playing on a monitor" }
        else { status = monitorName! }
        let header = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if eventTap == nil {
            menu.addItem(withTitle: "Open Accessibility Settings…", action: #selector(openAccessibility), keyEquivalent: "")
                .target = self
        } else if tapWanted {
            let s = controller.state
            slider.maxValue = Double(s.max)
            slider.doubleValue = Double(s.muted ? 0 : s.volume)
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 30))
            let icon = NSImageView(image: NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil)!)
            icon.frame = NSRect(x: 16, y: 7, width: 18, height: 16)
            icon.contentTintColor = .secondaryLabelColor
            slider.frame = NSRect(x: 40, y: 5, width: 184, height: 20)
            container.addSubview(icon)
            container.addSubview(slider)
            let sliderItem = NSMenuItem()
            sliderItem.view = container
            menu.addItem(sliderItem)
        }

        menu.addItem(.separator())
        let stepItem = NSMenuItem(title: "Knob Step", action: nil, keyEquivalent: "")
        let stepMenu = NSMenu()
        for (title, value) in steps {
            let i = NSMenuItem(title: title, action: #selector(pickStep(_:)), keyEquivalent: "")
            i.target = self
            i.tag = value
            i.state = value == step ? .on : .off
            stepMenu.addItem(i)
        }
        stepItem.submenu = stepMenu
        menu.addItem(stepItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit VolumeKnob", action: #selector(quit), keyEquivalent: "q").target = self
    }

    @objc private func sliderMoved() { controller.submit(.set(Int(slider.doubleValue.rounded()))) }
    @objc private func pickStep(_ sender: NSMenuItem) { step = sender.tag }
    @objc private func quit() { exit(0) } // clean exit: the login agent won't relaunch it
    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// Menu bar glyph: a knob outline with its pointer dot, as a template image.
    static func glyph() -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            let ring = NSBezierPath(ovalIn: NSRect(x: 2.25, y: 2.25, width: 13.5, height: 13.5))
            ring.lineWidth = 1.5
            NSColor.black.setStroke()
            ring.stroke()
            let a = CGFloat(60) * .pi / 180
            let c = NSPoint(x: 9 + 3.6 * cos(a), y: 9 + 3.6 * sin(a))
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - 1.6, y: c.y - 1.6, width: 3.2, height: 3.2)).fill()
            return true
        }
        img.isTemplate = true
        return img
    }
}

var statusBar: StatusBar?

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())

if args.first == "get" || args.first == "set" {
    guard let ddc = DDC.forAudioDevice(named: soundOutput().name) else { print("No external display with DDC found."); exit(1) }
    if args.first == "get" {
        if let v = ddc.read(vcp: DDC.vcpVolume) { print("\(ddc.name): volume \(v.current) / \(v.max)") }
        else { print("\(ddc.name) did not answer the DDC volume read."); exit(2) }
    } else if args.count > 1, let n = UInt16(args[1]) {
        print(ddc.write(vcp: DDC.vcpVolume, value: n) ? "\(ddc.name): set volume \(n)" : "write failed")
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
statusBar = StatusBar()

let osd = NativeOSD()
controller.onChange = { s, fromKeys in
    // Changes from the slider itself don't move it back (avoids jitter while dragging).
    guard fromKeys else { return }
    osd?.show(volume: s.volume, max: s.max, muted: s.muted)
    statusBar?.show(s)
}
controller.onMonitorChange = { name in
    monitorName = name
    updateTap()
}

// React to monitor plug/unplug and sleep/wake (debounced — reconfiguration fires several callbacks).
var rediscoverWork: DispatchWorkItem?
func scheduleRediscover() {
    rediscoverWork?.cancel()
    let work = DispatchWorkItem { controller.rediscover() }
    rediscoverWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
}
CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
    if !flags.contains(.beginConfigurationFlag) { DispatchQueue.main.async { scheduleRediscover() } }
}, nil)
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
    scheduleRediscover()
}
// React to the sound output changing (AirPods → tap off; another monitor → retarget).
AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress, DispatchQueue.main) { _, _ in
    updateTap()
    scheduleRediscover()
}

controller.rediscover()
if !startTap() {
    log.info("waiting for Accessibility permission")
    // Shows the "VolumeKnob would like to control this computer" prompt.
    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
    Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { timer in
        if startTap() { timer.invalidate() }
    }
}
app.run()
