// Prints the visible on-screen windows of processes $1 [$2 …], one per line: "<width>x<height> <title>" (points).
// Windows at alpha 0 (seamless mode's crop windows while each app's own process shows its windows) are left out.
// Another process's window titles need Screen Recording permission for whoever runs this; without it the titles
// are empty and only the sizes show.
import CoreGraphics
import Foundation

let pids = Set(CommandLine.arguments.dropFirst().compactMap { Int($0) })
guard !pids.isEmpty else {
    FileHandle.standardError.write(Data("usage: windows_of.swift <pid> [<pid> …]\n".utf8))
    exit(64)
}
let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
for window in list where pids.contains(window[kCGWindowOwnerPID as String] as? Int ?? -1) {
    if let alpha = window[kCGWindowAlpha as String] as? Double, alpha == 0 { continue }
    let bounds = window[kCGWindowBounds as String] as? [String: Double] ?? [:]
    let name = window[kCGWindowName as String] as? String ?? ""
    print("\(Int(bounds["Width"] ?? 0))x\(Int(bounds["Height"] ?? 0)) \(name)")
}
