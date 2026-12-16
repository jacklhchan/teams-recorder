import XCTest
@testable import RecorderApp

final class WebinarCaptureTests: XCTestCase {
    let target = WebinarWindow(identity: .init(processID: 812, windowID: 42),
                               title: "Session", name: "Safari", bundleIdentifier: "com.apple.Safari",
                               launchDate: Date(timeIntervalSince1970: 123))

    func testWebinarRequiresPinnedWindowProcessBundleAndLaunch() {
        func matches(_ window: UInt32 = 42, pid: pid_t = 812, bundle: String = "com.apple.Safari",
                     launch: Date? = Date(timeIntervalSince1970: 123)) -> Bool {
            target.matches(windowID: window, processID: pid, bundleIdentifier: bundle, launchDate: launch)
        }
        XCTAssertTrue(matches())
        XCTAssertFalse(matches(99))
        XCTAssertFalse(matches(pid: 813))
        XCTAssertFalse(matches(bundle: "com.google.Chrome"))
        XCTAssertFalse(matches(launch: nil))
        XCTAssertFalse(matches(launch: Date(timeIntervalSince1970: 124)))
    }

    func testWebinarSupportsBrowserOwnersOnly() {
        for bundle in ["com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac", "company.thebrowser.Browser",
                       "org.mozilla.firefox", "com.brave.Browser"] {
            XCTAssertTrue(WebinarWindow.supports(bundle))
        }
        for bundle in ["com.microsoft.teams2", "com.google.Chrome.helper", "fake.com.apple.Safari", ""] {
            XCTAssertFalse(WebinarWindow.supports(bundle))
        }
    }

    func testWebinarRequiresScreenPermissionOnly() {
        XCTAssertNil(CapturePermissionPreflight.error(screenCaptureAllowed: true,
                                                     microphoneAuthorization: .denied, requiresMicrophone: false))
        XCTAssertEqual(CapturePermissionPreflight.error(screenCaptureAllowed: false,
                                                       microphoneAuthorization: .denied, requiresMicrophone: false),
                       .screenRecordingPermissionDenied)
        XCTAssertEqual(CapturePermissionPreflight.error(screenCaptureAllowed: true, microphoneAuthorization: .denied),
                       .microphonePermissionDenied)
    }

    func testOnlyExplicitWebinarSelectionCapturesScreenWithoutMicrophone() throws {
        let selected = target.application
        let ordinary = CaptureApplication(processID: target.identity.processID, bundleIdentifier: target.bundleIdentifier, name: target.name)
        XCTAssertNotEqual(ordinary, selected)
        XCTAssertEqual(ScreenCaptureRoutingPlan(application: ordinary).outputs, [.audio, .microphone])
        XCTAssertEqual(ScreenCaptureRoutingPlan(application: selected).outputs, [.audio, .screen])
        XCTAssertFalse(SelectedTeamsScreenTargetPlan.accepts(target.identity, selected: selected))
        var state = SelectedApplicationSessionState(application: selected)
        _ = state.markDisconnected(for: try XCTUnwrap(state.livenessSnapshot))
        XCTAssertNil(state.beginReconnect(to: ordinary))
        XCTAssertNil(state.beginReconnect(to: selected))
    }
}
