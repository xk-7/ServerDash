// Only for the disposable GitHub-hosted ServerDash Mac QA job.
import AppKit
import CoreGraphics

#if !arch(arm64)
#error("Mac QA requires a native ARM64 runner")
#endif

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("Mac QA display: \(message)\n".utf8))
    exit(1)
}

let env = ProcessInfo.processInfo.environment
guard CommandLine.arguments.dropFirst() == ["--prepare"],
      env["GITHUB_ACTIONS"] == "true", env["GITHUB_REPOSITORY"] == "xk-7/ServerDash",
      env["SERVERDASH_RUNNER_ENVIRONMENT"] == "github-hosted",
      env["RUNNER_OS"] == "macOS", env["RUNNER_ARCH"] == "ARM64" else {
    fail("requires --prepare in the GitHub-hosted ServerDash macOS ARM64 job")
}

let display = CGMainDisplayID()
func singleDisplay() -> Bool {
    var count: UInt32 = 0
    return CGGetOnlineDisplayList(0, nil, &count) == .success && count == 1
        && CGMainDisplayID() == display && CGDisplayIsActive(display) != 0
}
func fits(_ mode: CGDisplayMode) -> Bool { mode.width >= 1920 && mode.height >= 1080 }
guard singleDisplay(), let current = CGDisplayCopyDisplayMode(display) else {
    fail("expected one active, online display with a readable mode")
}

print("Current mode \(current.width)x\(current.height) pt")
if !fits(current) {
    let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
    let modes = CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode] ?? []
    let candidates = modes.filter { $0.isUsableForDesktopGUI() && fits($0) }
    print("Desktop candidates (pt): \(candidates.map { "\($0.width)x\($0.height)" })")
    guard let mode = candidates.first(where: { $0.width == 2560 && $0.height == 1440 })
            ?? candidates.min(by: { $0.width * $0.height < $1.width * $1.height })
    else { fail("no desktop mode at least 1920x1080 pt") }

    var config: CGDisplayConfigRef?
    let begin = CGBeginDisplayConfiguration(&config)
    guard begin == .success, let config else { fail("begin failed (\(begin.rawValue))") }
    let set = CGConfigureDisplayWithDisplayMode(config, display, mode, nil)
    guard set == .success else {
        CGCancelDisplayConfiguration(config)
        fail("configure failed (\(set.rawValue))")
    }
    let commit = CGCompleteDisplayConfiguration(config, .forSession)
    guard commit == .success else { fail("session commit failed (\(commit.rawValue))") }
}

// Let Quartz settle before the first AppKit screen lookup.
var stable = 0
for _ in 0..<12 {
    Thread.sleep(forTimeInterval: 0.25)
    stable = CGDisplayCopyDisplayMode(display).map(fits) == true ? stable + 1 : 0
    if stable == 2 { break }
}
guard stable == 2, singleDisplay() else { fail("single 1920x1080 pt display did not settle") }
let screens = NSScreen.screens
guard screens.count == 1, let screen = screens.first else { fail("expected one AppKit screen") }
let frame = screen.frame
let visible = screen.visibleFrame
print("Screen \(frame) pt, visibleFrame \(visible) pt, scale \(screen.backingScaleFactor)")
guard frame.width >= 1920, frame.height >= 1080,
      visible.width >= 1440, visible.height >= 900 else {
    fail("need a 1920x1080 pt screen and 1440x900 pt usable area for regular windows")
}
