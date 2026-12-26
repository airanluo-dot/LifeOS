// A process probe for the disposable CI desktop. Never capture the full screen or any other app.
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 3, let pid = Int32(CommandLine.arguments[1]),
      let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "dev.airanluo.LifeOS",
      app.isFinishedLaunching, !app.isTerminated else { exit(1) }

let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
    as? [[String: Any]] ?? []
guard let row = rows.first(where: { info in
    (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid &&
        (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
}), let number = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value else {
    print("No visible LifeOS window for the running application")
    exit(2)
}
print("LifeOS window", number, row[kCGWindowBounds as String] ?? "")
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
task.arguments = ["-x", "-o", "-l", String(number), CommandLine.arguments[2]]
try task.run()
task.waitUntilExit()
print("Application window snapshot exit status", task.terminationStatus)
