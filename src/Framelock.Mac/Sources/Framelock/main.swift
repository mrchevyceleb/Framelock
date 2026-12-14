import Foundation
import AppKit

/// Entry point handling headless CLI modes (`--selftest`, `--remixcheck`, `--version`, `--help`)
/// BEFORE initializing AppKit/NSApplication so headless runs never open windows, touch the Dock,
/// or interrupt an active desktop recording session.
let args = Array(CommandLine.arguments.dropFirst())

if args.contains("--version") || args.contains("-v") {
    print("Framelock macOS 1.0.0")
    exit(0)
}

if args.contains("--help") || args.contains("-h") {
    print("""
    Framelock for macOS — Frame-exact screen recorder

    Usage:
      Framelock                        Launch Framelock studio UI
      Framelock --tray                 Launch hidden in the macOS menu bar
      Framelock --selftest [options]   Run headless end-to-end verification
        seconds=4 fps=60 w=1920 h=1080 codec=hevc|h264 container=mp4|mov
        pause=1 crashsafe=1 separate=1 remix=1 webcam=1 live=0|1
      Framelock --remixcheck=<video>   Verify Fix Audio remix on an existing recording
      Framelock --version | -v         Print version and exit
    """)
    exit(0)
}

if args.contains("--selftest") {
    let sem = DispatchSemaphore(value: 0)
    var code: Int32 = 1
    Task.detached {
        code = await SelfTest.run(args: args)
        sem.signal()
    }
    sem.wait()
    exit(code)
}

if let remixArg = args.first(where: { $0.hasPrefix("--remixcheck=") }) {
    let path = String(remixArg.dropFirst("--remixcheck=".count))
    let sem = DispatchSemaphore(value: 0)
    var code: Int32 = 1
    Task.detached {
        code = await SelfTest.remixCheck(filePath: path)
        sem.signal()
    }
    sem.wait()
    exit(code)
}

// Normal GUI launch
let startHidden = args.contains("--tray") || args.contains("--menubar")
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { FramelockAppDelegate(startHidden: startHidden) }
app.delegate = delegate
app.run()
