// Only used on a disposable CI desktop. Never capture the desktop or other Finder windows.
import AppKit
import CoreGraphics

guard CommandLine.arguments.count == 3, ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
else { exit(1) }
let disk = URL(fileURLWithPath: CommandLine.arguments[1])
guard disk.deletingLastPathComponent().path == "/Volumes",
      disk.lastPathComponent.hasPrefix("LifeOS") else { exit(2) }

func windows() -> [[String: Any]] {
    CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
}
func number(_ row: [String: Any]) -> UInt32? {
    (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value
}
let before = Set(windows().compactMap(number))
let open = Process()
open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
open.arguments = ["-a", "Finder", disk.path]
try open.run()
open.waitUntilExit()
for _ in 0..<30 {
    Thread.sleep(forTimeInterval: 0.4)
    for row in windows() {
        guard let id = number(row), !before.contains(id),
              let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder",
              (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let bounds = row[kCGWindowBounds as String] as? [String: NSNumber],
              let width = bounds["Width"]?.doubleValue, abs(width - 656) < 12,
              let height = bounds["Height"]?.doubleValue, abs(height - 388) < 85 else { continue }
        if let title = row[kCGWindowName as String] as? String,
           !title.isEmpty && !title.hasPrefix("LifeOS") { continue }
        Thread.sleep(forTimeInterval: 2)
        print("Mounted LifeOS Finder window", width, height)
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(id), CommandLine.arguments[2]]
        try capture.run()
        capture.waitUntilExit()
        exit(capture.terminationStatus)
    }
}
print("Could not identify the new LifeOS Finder window")
exit(3)
