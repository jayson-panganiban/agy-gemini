@preconcurrency import ApplicationServices
import Foundation

/// Event-driven macOS AXObserver wrapper for Gemini.app window/title/UI changes.
/// All observer mutations are serialized onto the main thread/runloop to avoid
/// callback/deallocation races.
public final class GeminiAXObserver: @unchecked Sendable {
    private final class CallbackBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (() -> Void)?

        init(_ handler: @escaping () -> Void) {
            self.handler = handler
        }

        func invoke() {
            let cb = lock.withLock { handler }
            cb?()
        }

        func clear() {
            lock.withLock { handler = nil }
        }
    }

    private static let observedNotifications: [String] = [
        kAXTitleChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXLayoutChangedNotification,
    ]

    private let lock = NSLock()
    private var observer: AXObserver?
    private var watchedApp: AXUIElement?
    private var watchedPID: pid_t = 0
    private var callbackBox: CallbackBox?
    private var callbackRefcon: Unmanaged<CallbackBox>?
    private var generation: UInt64 = 0

    public init() {}

    deinit {
        stop()
    }

    public func start(pid: pid_t, onEvent: @escaping () -> Void) {
        let myGen: UInt64 = lock.withLock {
            generation &+= 1
            return generation
        }
        let box = CallbackBox(onEvent)
        let performStart: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.tearDownCurrentOnMain()
            guard self.lock.withLock({ self.generation == myGen }) else { return }
            guard AXIsProcessTrusted() else { return }

            let retained = Unmanaged.passRetained(box)
            let refconPtr = retained.toOpaque()
            var obs: AXObserver?
            let err = AXObserverCreate(pid, { _, _, _, refcon in
                guard let refcon else { return }
                let cbBox = Unmanaged<CallbackBox>.fromOpaque(refcon).takeUnretainedValue()
                cbBox.invoke()
            }, &obs)
            guard err == .success, let obs else {
                retained.release()
                return
            }

            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, GeminiAXSelectors.axMessagingTimeout)
            for notif in Self.observedNotifications {
                AXObserverAddNotification(obs, appEl, notif as CFString, refconPtr)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)

            let stillCurrent = self.lock.withLock { () -> Bool in
                guard self.generation == myGen else { return false }
                self.observer = obs
                self.watchedApp = appEl
                self.watchedPID = pid
                self.callbackBox = box
                self.callbackRefcon = retained
                return true
            }
            if !stillCurrent {
                box.clear()
                for notif in Self.observedNotifications {
                    AXObserverRemoveNotification(obs, appEl, notif as CFString)
                }
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
                retained.release()
            }
        }

        if Thread.isMainThread {
            performStart()
        } else {
            DispatchQueue.main.async(execute: performStart)
        }
    }

    public func stop() {
        let (obs, appEl, box, retained) = lock.withLock { () -> (AXObserver?, AXUIElement?, CallbackBox?, Unmanaged<CallbackBox>?) in
            generation &+= 1
            let state = (observer, watchedApp, callbackBox, callbackRefcon)
            observer = nil
            watchedApp = nil
            watchedPID = 0
            callbackBox = nil
            callbackRefcon = nil
            return state
        }
        box?.clear()
        guard obs != nil || retained != nil else { return }
        let tearDown: @Sendable () -> Void = {
            if let obs {
                if let appEl {
                    for notif in Self.observedNotifications {
                        AXObserverRemoveNotification(obs, appEl, notif as CFString)
                    }
                }
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            }
            retained?.release()
        }
        if Thread.isMainThread {
            tearDown()
        } else {
            DispatchQueue.main.async(execute: tearDown)
        }
    }

    private func tearDownCurrentOnMain() {
        let (obs, appEl, box, retained) = lock.withLock { () -> (AXObserver?, AXUIElement?, CallbackBox?, Unmanaged<CallbackBox>?) in
            let state = (observer, watchedApp, callbackBox, callbackRefcon)
            observer = nil
            watchedApp = nil
            watchedPID = 0
            callbackBox = nil
            callbackRefcon = nil
            return state
        }
        box?.clear()
        if let obs {
            if let appEl {
                for notif in Self.observedNotifications {
                    AXObserverRemoveNotification(obs, appEl, notif as CFString)
                }
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        retained?.release()
    }
}
