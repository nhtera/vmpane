import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Seamless mode's Mac apps: one small app bundle per Windows app, in `~/Applications/VMPane Apps/<VM name>/`, so
/// the app is in Launchpad, Spotlight and the Dock like a Mac app. A stub does nothing but open
/// `vmpane://open?vm=<VM id>&app=<app id>`; VMPane starts or resumes the VM and launches the app. Stubs never talk to a
/// helper (its control socket admits signed VMPane code only), hold no privileges and run no guest-provided code:
/// the guest gives names and icons only, both checked here.
public struct AppStubWriter: Sendable {
    public let folder: URL
    public let vmID: UUID

    /// Info.plist key holding the Windows app's id (to tell stubs apart).
    static let appIDKey = "VMPaneGuestAppID"

    public init(folder: URL, vmID: UUID) {
        self.folder = folder
        self.vmID = vmID
    }

    /// The folder for a VM's stubs.
    public static func folder(home: URL, vmName: String) -> URL {
        home.appendingPathComponent("Applications/VMPane Apps", isDirectory: true)
            .appendingPathComponent(fileName(vmName, fallback: "Windows"), isDirectory: true)
    }

    /// A name made safe as one path component: no slashes, colons or control characters, no leading dot, at most 80
    /// characters.
    static func fileName(_ name: String, fallback: String) -> String {
        let cleaned = String(
            name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !"/:\\".unicodeScalars.contains($0) }
        )
        .trimmingCharacters(in: .whitespaces)
        .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let cut = String(cleaned.prefix(80))
        return cut.isEmpty ? fallback : cut
    }

    /// `vmpane://open?vm=…&app=…`.
    public func url(for appID: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "vmpane"
        parts.host = "open"
        parts.queryItems = [URLQueryItem(name: "vm", value: vmID.uuidString), URLQueryItem(name: "app", value: appID)]
        return parts.url
    }

    /// The stubs there now, by Windows app id.
    public func existing() -> [String: URL] {
        let apps = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var found: [String: URL] = [:]
        for app in apps where app.pathExtension == "app" {
            let plist = app.appendingPathComponent("Contents/Info.plist")
            if let info = NSDictionary(contentsOf: plist), let id = info[Self.appIDKey] as? String { found[id] = app }
        }
        return found
    }

    /// Writes (or rewrites) the stub of Windows app `id` named `name`, with `png` as its icon when it is a PNG.
    @discardableResult
    public func write(id: String, name: String, png: Data?) throws -> URL {
        guard let target = url(for: id) else { throw CocoaError(.fileWriteInvalidFileName) }
        let bundleName = Self.fileName(name, fallback: "Windows App")
        let app = folder.appendingPathComponent("\(bundleName).app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let files = FileManager.default
        try? files.removeItem(at: app)
        try files.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try files.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data((vmID.uuidString + id).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        var info: [String: Any] = [
            "CFBundleIdentifier": "app.vmpane.guestapp.\(digest)",
            "CFBundleName": String(bundleName.prefix(15)),
            "CFBundleDisplayName": bundleName,
            "CFBundleExecutable": "open",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "15.0",
            Self.appIDKey: id,
            "VMPaneVM": vmID.uuidString,
        ]
        if let png, Self.writeIcon(png, to: contents.appendingPathComponent("Resources/AppIcon.icns")) {
            info["CFBundleIconFile"] = "AppIcon"
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        // The URL is the only thing the script does; it is single-quoted, and the URL's own characters are encoded.
        let script = "#!/bin/sh\nexec /usr/bin/open '\(target.absoluteString.replacingOccurrences(of: "'", with: "%27"))'\n"
        let executable = contents.appendingPathComponent("MacOS/open")
        try Data(script.utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return app
    }

    /// Removes the stubs of apps the guest no longer has.
    public func removeAll(except ids: Set<String>) {
        for (id, app) in existing() where !ids.contains(id) { try? FileManager.default.removeItem(at: app) }
    }

    /// The PNG as an .icns (ImageIO writes the format); false when it is not a PNG it can read.
    static func writeIcon(_ png: Data, to url: URL) -> Bool {
        guard png.starts(with: [0x89, 0x50, 0x4E, 0x47]), let source = CGImageSourceCreateWithData(png as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width <= 1024, image.height <= 1024,
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.icns.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
}
