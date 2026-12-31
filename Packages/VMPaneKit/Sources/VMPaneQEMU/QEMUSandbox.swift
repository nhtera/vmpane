import Darwin
import Foundation

/// QEMU and swtpm run under deny-by-default sandbox profiles (`Sandbox/*.sb`, resources of this module),
/// applied with `sandbox-exec`: a guest that takes over QEMU reaches only its own bundle and run directory
/// (Gate 00 S4, Red Team #6).
public enum QEMUSandbox {
    public enum Program: String, Sendable, CaseIterable {
        case qemu, swtpm
    }

    public static let sandboxExec = URL(fileURLWithPath: "/usr/bin/sandbox-exec")

    public static func profile(_ program: Program) throws -> URL {
        guard let url = Bundle.module.url(forResource: program.rawValue, withExtension: "sb", subdirectory: "Sandbox") else {
            throw QEMUConfigError.missingFile("Sandbox/\(program.rawValue).sb")
        }
        return url
    }

    /// The `sandbox-exec` arguments that run `executable arguments…` under `program`'s profile. Sandbox rules
    /// match resolved paths, so every parameter is a real path (`/tmp` is a symlink to `/private/tmp`).
    public static func arguments(_ program: Program, executable: URL, arguments: [String], layout: QEMULayout) throws -> [String] {
        [
            "-f", try profile(program).path,
            "-D", "BUNDLE=\(try realPath(layout.bundleDirectory))",
            "-D", "RUNDIR=\(try realPath(layout.runDirectory))",
            "-D", "RUNTIME=\(try realPath(layout.installation.root))",
            executable.path,
        ] + arguments
    }

    /// The `sandbox-exec` arguments that run `qemu-img arguments…` for an import: reading only `source`'s folder,
    /// writing only `target`'s (`Sandbox/qemu-img-import.sb`).
    public static func importArguments(qemuImg: URL, source: URL, target: URL, arguments: [String]) throws -> [String] {
        guard let profile = Bundle.module.url(forResource: "qemu-img-import", withExtension: "sb", subdirectory: "Sandbox") else {
            throw QEMUConfigError.missingFile("Sandbox/qemu-img-import.sb")
        }
        return [
            "-f", profile.path,
            "-D", "SOURCE=\(try realPath(source.deletingLastPathComponent()))",
            "-D", "TARGET=\(try realPath(target.deletingLastPathComponent()))",
            "-D", "RUNTIME=\(try realPath(qemuImg.deletingLastPathComponent().deletingLastPathComponent()))",
            // Resolved as well: the profile lets nothing read a link on the way to it (an app opened through `/var` or `/tmp`).
            try realPath(qemuImg),
        ] + arguments
    }

    public static func realPath(_ url: URL) throws -> String {
        guard let resolved = realpath(url.path, nil) else { throw POSIXError.current() }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
