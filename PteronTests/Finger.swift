import UIKit

/// A finger on the screen, for what UIKit itself does with one: a scroll view tracks it, drags and
/// decelerates as for a real touch. Made as KIF makes its touches, with UIKit's own private calls
/// and a HID event under each, in tests only. Ask the scroll view for `isTracking` after `init`: on
/// an iOS that takes no such touch the test must say so, not pass.
@MainActor
final class Finger {
    private let touch = UITouch()
    private var at: CGPoint

    init(at p: CGPoint, in window: UIWindow) {
        at = p
        let view = window.hitTest(p, with: nil)
        call(touch, "setWindow:", window)
        call(touch, "setView:", view)
        call(touch, "setGestureView:", view)
        typealias SetCount = @convention(c) (NSObject, Selector, Int) -> Void
        method(touch, "setTapCount:", SetCount.self)(touch, Selector(("setTapCount:")), 1)
        typealias SetFlag = @convention(c) (NSObject, Selector, Bool) -> Void
        method(touch, "_setIsFirstTouchForView:", SetFlag.self)(touch, Selector(("_setIsFirstTouchForView:")), true)
        place(first: true)
        send(.began)
    }

    /// The views under it, from the one it hit up, for a test that says why it was no touch.
    var path: String {
        sequence(first: touch.view) { $0?.superview }.prefix { $0 != nil }.map { String(describing: type(of: $0!)) }.joined(separator: " in ")
    }

    /// Moves by `dy` points, up if negative.
    func move(_ dy: CGFloat) {
        at.y += dy
        place(first: false)
        send(.moved)
    }

    func lift() { send(.ended) }

    private func place(first: Bool) {
        typealias SetLocation = @convention(c) (NSObject, Selector, CGPoint, Bool) -> Void
        let name = "_setLocationInWindow:resetPrevious:"
        method(touch, name, SetLocation.self)(touch, Selector((name)), at, first)
    }

    private func send(_ phase: UITouch.Phase) {
        typealias SetPhase = @convention(c) (NSObject, Selector, Int) -> Void
        method(touch, "setPhase:", SetPhase.self)(touch, Selector(("setPhase:")), phase.rawValue)
        typealias SetTime = @convention(c) (NSObject, Selector, TimeInterval) -> Void
        method(touch, "setTimestamp:", SetTime.self)(touch, Selector(("setTimestamp:")), ProcessInfo.processInfo.systemUptime)
        let hid = HID.touch(at: at, phase: phase)
        call(touch, "_setHidEvent:", hid)
        let app = UIApplication.shared
        let event = app.perform(Selector(("_touchesEvent"))).takeUnretainedValue() as! UIEvent
        _ = event.perform(Selector(("_clearTouches")))
        call(event, "_setHIDEvent:", hid)
        typealias AddTouch = @convention(c) (NSObject, Selector, UITouch, Bool) -> Void
        let add = "_addTouch:forDelayedDelivery:"
        method(event, add, AddTouch.self)(event, Selector((add)), touch, false)
        app.sendEvent(event)
    }

    private func call(_ o: NSObject, _ name: String, _ value: AnyObject?) {
        let s = Selector((name))
        if o.responds(to: s) { _ = o.perform(s, with: value) }
    }

    private func method<T>(_ o: NSObject, _ name: String, _ type: T.Type) -> T {
        unsafeBitCast(o.method(for: Selector((name))), to: type)
    }
}

/// The event of the digitizer that UIKit's gesture recognizers read under a touch.
private enum HID {
    private typealias MakeHand = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, UInt32, UInt32, Double, Double, Double,
                                                 Double, Double, Bool, Bool, UInt32) -> Unmanaged<AnyObject>
    private typealias MakeFinger = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, Double, Double, Double,
                                                   Double, Double, Bool, Bool, UInt32) -> Unmanaged<AnyObject>
    private typealias Append = @convention(c) (AnyObject, AnyObject, UInt32) -> Void
    private typealias SetInteger = @convention(c) (AnyObject, UInt32, Int32) -> Void

    private static func function<T>(_ name: String, _ type: T.Type) -> T {
        unsafeBitCast(dlsym(dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW), name), to: type)
    }

    static func touch(at p: CGPoint, phase: UITouch.Phase) -> AnyObject {
        let now = mach_absolute_time(), down = phase != .ended
        // kIOHIDDigitizerTransducerTypeHand; the events say range and touch, or position.
        let hand = function("IOHIDEventCreateDigitizerEvent", MakeHand.self)(nil, now, 3, 0, 0, 2, 0, 0, 0, 0, 0, 0, false, down, 0)
            .takeRetainedValue()
        let finger = function("IOHIDEventCreateDigitizerFingerEvent", MakeFinger.self)(
            nil, now, 1, 2, phase == .moved ? 4 : 3, p.x, p.y, 0, 0, 0, down, down, 0).takeRetainedValue()
        // kIOHIDEventFieldDigitizerIsDisplayIntegrated.
        for e in [hand, finger] { function("IOHIDEventSetIntegerValue", SetInteger.self)(e, 0xb0019, 1) }
        function("IOHIDEventAppendEvent", Append.self)(hand, finger, 0)
        return hand
    }
}
