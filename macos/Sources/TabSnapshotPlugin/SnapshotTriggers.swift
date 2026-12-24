import AppKit
import Carbon
import IOKit.hidsystem
import TabCore

/// Whether the active trigger can fire from any app.
public enum SnapshotTriggerStatus: Equatable, Sendable {
    case starting
    case ready
    /// macOS pauses keyboard listeners while a password field has Secure Keyboard Entry.
    case secureInput
    /// Tab lacks Input Monitoring, which both Command keys need.
    case inputMonitoringDenied
    case unavailable(String)

    public var title: String {
        switch self {
        case .starting: return "Starting…"
        case .ready: return "Ready"
        case .secureInput: return "Paused by Secure Keyboard Entry"
        case .inputMonitoringDenied: return "Needs Input Monitoring"
        case .unavailable(let reason): return reason
        }
    }

    /// Whether the trigger can't fire until the user acts.
    public var needsAttention: Bool { self != .ready && self != .starting }
}

/// Fires once when both Command keys are held. Release both to re-arm.
struct CommandChordDetector {
    private var blocked = false

    mutating func cancel() { blocked = true }

    /// Never treats keys held across a listener interruption as a fresh press.
    mutating func resynchronize(leftDown: Bool, rightDown: Bool) {
        blocked = leftDown || rightDown
    }

    mutating func update(leftDown: Bool, rightDown: Bool, otherModifierDown: Bool) -> Bool {
        if !leftDown && !rightDown {
            blocked = false
            return false
        }
        if otherModifierDown { blocked = true }
        guard leftDown && rightDown && !blocked else { return false }
        blocked = true
        return true
    }
}

// MARK: - Both Command keys

/// Listens for Left ⌘ + Right ⌘ from any app through a listen-only event tap
/// on its own thread, so a busy main thread never delays or drops the press.
@MainActor
final class CommandKeysMonitor {
    private var worker: CommandKeysWorker?

    func start(onPress: @escaping @MainActor () -> Void, onStatus: @escaping @MainActor (SnapshotTriggerStatus) -> Void) {
        guard worker == nil else { return }
        let worker = CommandKeysWorker(
            onPress: { Task { @MainActor in onPress() } },
            onStatus: { status in Task { @MainActor in onStatus(status) } }
        )
        self.worker = worker
        worker.start()
    }

    /// Reconnects after a permission grant, wake or a disabled tap.
    func refresh(reset: Bool) { worker?.refresh(reset: reset) }

    func stop() {
        worker?.stop()
        worker = nil
    }
}

/// The tap and detector are confined to the worker's thread. Only the run
/// loop handle and shutdown cross threads, under `controlLock`.
private final class CommandKeysWorker: @unchecked Sendable {
    private static let leftCommandKey: CGKeyCode = 55
    private static let rightCommandKey: CGKeyCode = 54

    private let onPress: @Sendable () -> Void
    private let onStatus: @Sendable (SnapshotTriggerStatus) -> Void
    private let controlLock = NSLock()
    private var loop: CFRunLoop?
    private var stopped = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var detector = CommandChordDetector()
    private var lastStatus: SnapshotTriggerStatus?

    init(onPress: @escaping @Sendable () -> Void, onStatus: @escaping @Sendable (SnapshotTriggerStatus) -> Void) {
        self.onPress = onPress
        self.onStatus = onStatus
    }

    func start() {
        let thread = Thread { [self] in
            autoreleasepool {
                let current = CFRunLoopGetCurrent()
                controlLock.lock()
                if stopped {
                    controlLock.unlock()
                    return
                }
                loop = current
                controlLock.unlock()
                // Keeps the run loop alive for refresh and stop blocks even
                // while macOS refuses the tap. It never fires on its own.
                var context = CFRunLoopSourceContext(
                    version: 0, info: nil, retain: nil, release: nil, copyDescription: nil,
                    equal: nil, hash: nil, schedule: nil, cancel: nil, perform: { _ in }
                )
                let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
                CFRunLoopAddSource(current, keepAlive, .commonModes)
                connect()
                CFRunLoopRun()
                disconnect()
                CFRunLoopRemoveSource(current, keepAlive, .commonModes)
                controlLock.lock()
                loop = nil
                controlLock.unlock()
            }
        }
        thread.name = "Snapshot keyboard monitor"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func refresh(reset: Bool) {
        controlLock.lock()
        defer { controlLock.unlock() }
        guard !stopped, let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
            if reset { synchronizeKeys() }
            connect()
        }
        CFRunLoopWakeUp(loop)
    }

    func stop() {
        controlLock.lock()
        defer { controlLock.unlock() }
        stopped = true
        guard let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
        CFRunLoopWakeUp(loop)
    }

    private func synchronizeKeys() {
        detector.resynchronize(
            leftDown: CGEventSource.keyState(.combinedSessionState, key: Self.leftCommandKey),
            rightDown: CGEventSource.keyState(.combinedSessionState, key: Self.rightCommandKey)
        )
    }

    private func disconnect() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
    }

    private func connect() {
        // An enabled tap without the grant only sees Tab's own key presses.
        guard CGPreflightListenEventAccess() else {
            disconnect()
            report(.inputMonitoringDenied)
            return
        }
        if let tap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) {
                synchronizeKeys()
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            if CGEvent.tapIsEnabled(tap: tap) {
                reportReady()
                return
            }
        }
        disconnect()
        synchronizeKeys()
        let mask = CGEventMask((1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue))
        let created = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                if let context {
                    Unmanaged<CommandKeysWorker>.fromOpaque(context).takeUnretainedValue().receive(type, event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
        guard let created else {
            report(CGPreflightListenEventAccess() ? .unavailable("Keyboard monitor unavailable") : .inputMonitoringDenied)
            return
        }
        guard let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0) else {
            CFMachPortInvalidate(created)
            report(.unavailable("Couldn't attach the keyboard monitor"))
            return
        }
        tap = created
        source = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: created, enable: true)
        if CGEvent.tapIsEnabled(tap: created) {
            reportReady()
        } else {
            report(.unavailable("Keyboard monitor unavailable"))
        }
    }

    private func reportReady() {
        report(IsSecureEventInputEnabled() ? .secureInput : .ready)
    }

    private func report(_ status: SnapshotTriggerStatus) {
        if lastStatus == .secureInput && status == .ready { synchronizeKeys() }
        guard lastStatus != status else { return }
        lastStatus = status
        onStatus(status)
    }

    /// The key path: no image work, AppKit or main-thread waits.
    private func receive(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            synchronizeKeys()
            connect()
            return
        }
        if type == .keyDown {
            if event.flags.contains(.maskCommand) { detector.cancel() }
            return
        }
        guard type == .flagsChanged else { return }
        let others: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
        let fired = detector.update(
            leftDown: event.flags.rawValue & UInt64(NX_DEVICELCMDKEYMASK) != 0,
            rightDown: event.flags.rawValue & UInt64(NX_DEVICERCMDKEYMASK) != 0,
            otherModifierDown: !event.flags.intersection(others).isEmpty
        )
        if fired { onPress() }
    }
}

// MARK: - Recorded shortcut
