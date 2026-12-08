// Prints the on-screen windows of process $1, one per line: "<width>x<height> <title>" (points).
// Another process's window titles need Screen Recording permission for whoever runs this; without it the titles
// are empty and only the sizes show.
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 2, let pid = Int(CommandLine.arguments[1]) else {
    FileHandle.standardError.write(Data("usage: windows_of.swift <pid>\n".utf8))
    exit(64)
}
let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
for window in list where (window[kCGWindowOwnerPID as String] as? Int) == pid {
    let bounds = window[kCGWindowBounds as String] as? [String: Double] ?? [:]
    let name = window[kCGWindowName as String] as? String ?? ""
    print("\(Int(bounds["Width"] ?? 0))x\(Int(bounds["Height"] ?? 0)) \(name)")
}
