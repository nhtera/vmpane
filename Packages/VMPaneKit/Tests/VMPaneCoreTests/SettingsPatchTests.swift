import Foundation
import Testing

@testable import VMPaneCore

@Test func mergePatchFollowsRFC7386() {
    let base: JSONValue = ["a": 1, "b": ["c": 2, "d": 3], "e": [1, 2]]
    let patch: JSONValue = ["b": ["c": 5, "d": nil], "e": [9], "f": "new"]
    #expect(SettingsPatch.merge(base, patch) == ["a": 1, "b": ["c": 5], "e": [9], "f": "new"])
}

@Test func changedPathsAreLeavesIndexedArraysAndWholeLists() {
    let old: JSONValue = [
        "cpu": ["count": 2], "network": [["mode": "nat", "macAddress": "x"]],
        "shares": [["name": "a"]], "name": "L",
    ]
    let new: JSONValue = [
        "cpu": ["count": 4], "network": [["mode": "none", "macAddress": "x"]],
        "shares": [["name": "a"], ["name": "b"]], "name": "L",
    ]
    #expect(SettingsPatch.changedPaths(old, new) == ["cpu.count", "network.0.mode", "shares"])
    // A NIC added or removed changes the list as a whole.
    let more: JSONValue = ["network": [["mode": "nat"], ["mode": "nat"]]]
    #expect(SettingsPatch.changedPaths(["network": [["mode": "nat"]]], more) == ["network"])
    #expect(SettingsPatch.changedPaths(old, old).isEmpty)
}

@Test func settingKindsFollowTheLiveMatrix() {
    #expect(SettingsPatch.kind(of: "id") == .immutable)
    #expect(SettingsPatch.kind(of: "disks") == .immutable)
    #expect(SettingsPatch.kind(of: "platform.machineIdentifier") == .immutable)
    #expect(SettingsPatch.kind(of: "name") == .host)
    #expect(SettingsPatch.kind(of: "mcp.policy") == .host)
    #expect(SettingsPatch.kind(of: "ui.closeAction") == .host)
    #expect(SettingsPatch.kind(of: "ui.mode") == .nextBoot)  // seamless mode: read when the VM starts
    #expect(SettingsPatch.kind(of: "ui.idleSuspendMinutes") == .nextBoot)
    #expect(SettingsPatch.kind(of: "ui.pcKeysApps") == .host)  // seamless mode follows it at once
    #expect(SettingsPatch.kind(of: "ui.windowsNotifications") == .nextBoot)  // asked of the agent as it connects
    #expect(SettingsPatch.kind(of: "clipboard.allowWithAgents") == .host)
    #expect(SettingsPatch.kind(of: "clipboard.mode") == .nextBoot)
    #expect(SettingsPatch.kind(of: "shares") == .live)
    #expect(SettingsPatch.kind(of: "display.widthPx") == .live)
    #expect(SettingsPatch.kind(of: "display.ppi") == .nextBoot)
    #expect(SettingsPatch.kind(of: "network.0.mode") == .live)
    #expect(SettingsPatch.kind(of: "network.0.macAddress") == .nextBoot)
    #expect(SettingsPatch.kind(of: "network") == .nextBoot)
    #expect(SettingsPatch.kind(of: "cpu.count") == .nextBoot)
    #expect(SettingsPatch.kind(of: "audio.output") == .nextBoot)
    #expect(SettingsPatch.kind(of: "bogus") == .unknown)
}

@Test func copyTakesOneSettingAcrossIncludingRemovals() {
    let source: JSONValue = ["cpu": ["count": 4], "network": [["mode": "none"]], "ui": ["closeAction": "stop"]]
    let target: JSONValue = ["cpu": ["count": 2], "network": [["mode": "nat"]], "ui": ["closeAction": "stop", "icon": "x"]]
    var result = SettingsPatch.copy("cpu.count", from: source, into: target)
    result = SettingsPatch.copy("network.0.mode", from: source, into: result)
    result = SettingsPatch.copy("ui.icon", from: source, into: result)  // absent in source: removed
    #expect(result == ["cpu": ["count": 4], "network": [["mode": "none"]], "ui": ["closeAction": "stop"]])
}

@Test func makePatchIsTheInverseOfMerge() {
    let old: JSONValue = ["name": "a", "cpu": ["count": 2], "shares": [["id": "s1"]], "gone": true, "same": ["x": 1]]
    let new: JSONValue = ["name": "b", "cpu": ["count": 4], "shares": [], "added": ["k": "v"], "same": ["x": 1]]
    let patch = SettingsPatch.makePatch(from: old, to: new)
    #expect(patch == ["name": "b", "cpu": ["count": 4], "shares": [], "gone": nil, "added": ["k": "v"]])
    #expect(SettingsPatch.merge(old, patch ?? [:]) == new)
    #expect(SettingsPatch.makePatch(from: old, to: old) == nil)
}

@Test func backupExclusionMarksTheDirectory() throws {
    let dir = URL(fileURLWithPath: "/tmp/vp-tm-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try SharedPreferences.excludeFromBackup(dir)
    #expect(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
}
