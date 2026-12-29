// Target one exact development copy. Multiple windows or an installed LifeOS can coexist.
import AppKit
import Foundation

guard CommandLine.arguments.count == 3, ["verify", "quit"].contains(CommandLine.arguments[1]) else {
    exit(64)
}
let expected = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.resolvingSymlinksInPath()
    .appendingPathComponent("Contents/MacOS/LifeOS")

@MainActor
func running() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: "dev.airanluo.LifeOS").filter {
        !$0.isTerminated && $0.executableURL?.standardizedFileURL.resolvingSymlinksInPath().path == expected.path
    }
}

MainActor.assumeIsolated {
    let quitting = CommandLine.arguments[1] == "quit"
    if quitting {
        for app in running() { _ = app.terminate() }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 20
    repeat {
        let apps = running()
        if quitting {
            if apps.isEmpty { exit(0) }
        } else if let app = apps.first(where: { $0.isFinishedLaunching }) {
            print(app.processIdentifier)
            exit(0)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    } while ProcessInfo.processInfo.systemUptime < deadline
    FileHandle.standardError.write(Data("LifeOS did not finish \(quitting ? "quitting" : "launching") in time.\n".utf8))
    exit(1)
}
