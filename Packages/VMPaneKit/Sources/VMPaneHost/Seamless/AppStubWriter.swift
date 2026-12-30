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
    /// Info.plist keys of a stub made from the app host template: the link it opens, and that it is one.
    static let urlKey = "VMPaneGuestAppURL"
    static let kindKey = "VMPaneStubKind"

    /// The app host (`VMPaneAppHost.app` in VMPane.app), when this process knows where it is: stubs are then copies
    /// of it, which show their app's windows themselves (one Mac process per Windows app, its own Dock tile and
    /// ⌘-Tab entry); without it they are AppleScript applets that only open their app.
    nonisolated(unsafe) public static var hostTemplate: URL?
    /// The app host this writer copies (`hostTemplate` unless set).
    public var template: URL? = AppStubWriter.hostTemplate

    /// Whether the stub at `app` is a copy of the app host.
    public static func isHost(_ app: URL) -> Bool {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?[kindKey] as? String == "host"
    }

    public init(folder: URL, vmID: UUID) {
        self.folder = folder
        self.vmID = vmID
    }

    /// Info.plist key holding the VM's id (stubs of two VMs never mix).
    static let vmIDKey = "VMPaneVM"

    /// The folder for a VM's stubs: named after the VM, or after the VM and its short id when another VM of that
    /// name has the folder (two VMs named alike keep apart). Once a VM has the second kind, it keeps it.
    public static func folder(home: URL, vmName: String, vmID: UUID) -> URL {
        let parent = home.appendingPathComponent("Applications/VMPane Apps", isDirectory: true)
        let name = fileName(vmName, fallback: "Windows")
        let plain = parent.appendingPathComponent(name, isDirectory: true)
        let own = parent.appendingPathComponent("\(name) (\(vmID.uuidString.prefix(8).lowercased()))", isDirectory: true)
        if FileManager.default.fileExists(atPath: own.path) { return own }
        return owners(of: plain).contains { $0 != vmID.uuidString } ? own : plain
    }

    /// The VMs whose stubs `folder` holds.
    private static func owners(of folder: URL) -> Set<String> {
        let apps = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return Set(
            apps.filter { $0.pathExtension == "app" }.compactMap {
                NSDictionary(contentsOf: $0.appendingPathComponent("Contents/Info.plist"))?[vmIDKey] as? String
            })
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

    /// This VM's stubs there now, by Windows app id.
    public func existing() -> [String: URL] {
        let apps = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var found: [String: URL] = [:]
        for app in apps where app.pathExtension == "app" {
            let plist = app.appendingPathComponent("Contents/Info.plist")
            if let info = NSDictionary(contentsOf: plist), let id = info[Self.appIDKey] as? String,
                info[Self.vmIDKey] as? String == vmID.uuidString
            {
                found[id] = app
            }
        }
        return found
    }

    /// Where a stub leaves the files it was asked to open, one list per request, for VMPane to read: the
    /// `vmpane://` link names only the list (a link from a web page can name no file of the person's).
    public static func handoffFolder(home: URL) -> URL {
        home.appendingPathComponent("Library/Caches/VMPane/Open", isDirectory: true)
    }

    /// The stub's AppleScript: opened, it opens `url`; given files (Finder's Open With, a drop on its icon), it writes
    /// their paths to a new list in the handoff folder and opens `url` with `&files=<list>`.
    static func script(url: URL) -> String {
        // The URL is percent-encoded: it holds no quote or backslash, so it is a plain AppleScript string.
        let link = url.absoluteString
        return """
            on run
            	do shell script "/usr/bin/open " & quoted form of "\(link)"
            end run

            on open theFiles
            	set paths to ""
            	repeat with aFile in theFiles
            		set paths to paths & POSIX path of aFile & linefeed
            	end repeat
            	set handoff to (POSIX path of (path to home folder)) & "Library/Caches/VMPane/Open/"
            	set token to do shell script "/usr/bin/uuidgen"
            	set listFile to handoff & token
            	do shell script "/bin/mkdir -p " & quoted form of handoff
            	do shell script "/usr/bin/printf %s " & quoted form of paths & " > " & quoted form of listFile
            	do shell script "/usr/bin/open " & quoted form of ("\(link)&files=" & token)
            end open
            """
    }

    /// Writes (or rewrites) the stub of Windows app `id` named `name`, with `png` as its icon when it is a PNG: an
    /// AppleScript applet (`osacompile`), so Finder can hand it files, re-signed ad hoc after its Info.plist is ours.
    @discardableResult
    public func write(id: String, name: String, png: Data?) throws -> URL {
        guard let target = url(for: id), !target.absoluteString.contains("\""), !target.absoluteString.contains("\\") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let bundleName = Self.fileName(name, fallback: "Windows App")
        let app = folder.appendingPathComponent("\(bundleName).app", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try? files.removeItem(at: app)
        if let template, files.fileExists(atPath: template.path) {
            try files.copyItem(at: template, to: app)
        } else {
            let source = files.temporaryDirectory.appendingPathComponent("vmpane-stub-\(UUID().uuidString).applescript")
            try Data(Self.script(url: target).utf8).write(to: source)
            defer { try? files.removeItem(at: source) }
            try Self.run("/usr/bin/osacompile", ["-o", app.path, source.path])
        }
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let plistURL = contents.appendingPathComponent("Info.plist")
        var info = (NSDictionary(contentsOf: plistURL) as? [String: Any]) ?? [:]
        let digest = SHA256.hash(data: Data((vmID.uuidString + id).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        info["CFBundleIdentifier"] = "app.vmpane.guestapp.\(digest)"
        info["CFBundleName"] = String(bundleName.prefix(15))
        info["CFBundleDisplayName"] = bundleName
        info[Self.appIDKey] = id
        info[Self.vmIDKey] = vmID.uuidString
        if template != nil {
            info[Self.urlKey] = target.absoluteString
            info[Self.kindKey] = "host"
        }
        // Any file: Finder lists the app under Open With (never as the default).
        info["CFBundleDocumentTypes"] = [
            [
                "CFBundleTypeName": "Document", "CFBundleTypeRole": "Viewer", "LSHandlerRank": "Alternate",
                "LSItemContentTypes": ["public.item"],
            ]
        ]
        try files.createDirectory(at: contents.appendingPathComponent("Resources", isDirectory: true), withIntermediateDirectories: true)
        if let png, Self.writeIcon(png, to: contents.appendingPathComponent("Resources/applet.icns")) {
            info["CFBundleIconFile"] = "applet"
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: plistURL)
        try Self.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        return app
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "\(tool) failed"])
        }
    }

    /// A Mac app there: its Windows app's id, its name and its icon (none: the applet's own).
    public struct Stub: Sendable, Equatable {
        public let id: String
        public let name: String
        public let icon: URL?
        /// The app bundle.
        public var url: URL?
    }

    /// The Mac apps there, by name.
    public func stubs() -> [Stub] {
        existing().map { id, app in
            let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
            let name = info?["CFBundleDisplayName"] as? String ?? app.deletingPathExtension().lastPathComponent
            let icon = app.appendingPathComponent("Contents/Resources/applet.icns")
            let custom = info?["CFBundleIconFile"] as? String == "applet" && FileManager.default.fileExists(atPath: icon.path)
            return Stub(id: id, name: name, icon: custom ? icon : nil, url: app)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// A name for an app without a Mac app, from its id's last part: `Microsoft.WindowsCalculator_8wekyb3d8bbwe!App` → `Microsoft.WindowsCalculator`,
    /// `…\powershell.exe` → `powershell`.
    public static func displayName(ofAppID id: String) -> String {
        let last = id.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? id
        let name = last.split(separator: "!").first.map(String.init) ?? last
        let bare = name.split(separator: "_").first.map(String.init) ?? name
        return bare.lowercased().hasSuffix(".exe") ? String(bare.dropLast(4)) : bare
    }

    /// The Mac apps there, by name: (Windows app id, name), for menus.
    public func apps() -> [(id: String, name: String)] {
        stubs().map { ($0.id, $0.name) }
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
