import XCTest

/// (Fifth slice, round 1, R9) every launch of the real app by a UI test:
/// files on the loopback seam (no file host at all) and the network guard
/// on, from the app's first instruction (`BRIGLIA_BLOB_GUARD=1` is read when
/// `BlobHTTP.networkGuard` is first used; `-labFiles loopback` sets it again
/// in `LiveLink.init`). No UI test launches the app in another way:
/// `tools/check-live-launches.py` refuses a live launch (`-link live`) that
/// does not pass through here.
enum LiveLaunch {
    static func guarded(_ app: XCUIApplication) {
        app.launchArguments += ["-labFiles", "loopback"]
        app.launchEnvironment["BRIGLIA_BLOB_GUARD"] = "1"
    }
}
