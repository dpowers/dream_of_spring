//
//  MeetingActivity.swift
//  Dream Of Spring
//
import Foundation

/// Capture is not a reliable meeting signal (phone audio, camera-off calls),
/// so a call is also recognised by the name of any active power assertion,
/// including those of browser helpers and conferencing daemons that are
/// intentionally absent from the user-facing blocker list.
///
/// A meeting app that is merely running is not a meeting: Zoom and Teams
/// idle in the background for days. To protect an app's own calls beyond
/// these signals, give it an always-allow policy, which applies only while
/// it holds an assertion.
nonisolated enum MeetingActivity {
    /// Zoom names the assertion it holds during a meeting after a placeholder
    /// in Apple's sample code, so the name counts only when Zoom uses it.
    static func reason(_ name: String, processName: @autoclosure () -> String?) -> String {
        name == "Describe Activity Type" && processName() == "zoom.us" ? "Zoom Meeting" : name
    }

    static func state(assertionReasons: [String]?) -> ActivityState {
        guard let assertionReasons else { return .unknown }
        let indicators = ["webrtc", "peerconnection", "peer connection", "screen sharing", "screensharing",
                          "screen capture", "screencapture", "video conferenc", "videoconferenc",
                          "avconferenc", "voip", "voice chat", "zoom meeting"]
        return assertionReasons.contains { reason in
            let text = reason.lowercased()
            if indicators.contains(where: { text.contains($0) }) { return true }
            // A substring search also matches “inactive call” and “active callback”.
            return text.contains("call") && text.range(of: #"\b(?:active calls?|in a call|calls? in progress)\b"#, options: .regularExpression) != nil
        } ? .active : .inactive
    }
}
