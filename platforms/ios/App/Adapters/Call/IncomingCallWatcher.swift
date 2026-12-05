import CallKit
import Foundation

/// Watches the system telephony state and reports the three edges the round
/// display cares about. iOS deliberately hides the remote party from apps that
/// are not the call provider, so `caller` is always empty here: the panel shows
/// "来电" without a name. WeChat/QQ VoIP calls never surface as CallKit calls
/// and therefore cannot be mirrored.
///
/// `CXCallObserver` delivers on the queue given to `setDelegate`; we pass the
/// main queue so the two `@Published`-adjacent callbacks in AppModel stay on
/// the same thread as the rest of the UI state.
final class IncomingCallWatcher: NSObject, CXCallObserverDelegate {
    /// state: 0 ringing, 1 ended. `callID` is only an echo token.
    var onCall: ((_ state: UInt8, _ callID: UInt8, _ caller: String) -> Void)?

    private let observer = CXCallObserver()
    private var callIDs: [UUID: UInt8] = [:]
    private var nextCallID: UInt8 = 1

    func start() {
        observer.setDelegate(self, queue: .main)
    }

    func stop() {
        observer.setDelegate(nil, queue: .main)
    }

    func callObserver(_ observer: CXCallObserver, callChanged call: CXCall) {
        // Outgoing calls are already visible on the phone screen and would
        // only distract the rider.
        guard !call.isOutgoing else { return }
        let key = call.uuid
        if call.hasEnded {
            guard let id = callIDs.removeValue(forKey: key) else { return }
            onCall?(1, id, "")
            return
        }
        guard callIDs[key] == nil else { return }
        let id = nextCallID
        nextCallID = nextCallID == 255 ? 1 : nextCallID + 1
        callIDs[key] = id
        onCall?(0, id, "")
    }
}
