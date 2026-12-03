//
//  ToolSandbox.swift
//  SemelNodeKit
//
//  What a tool is allowed to know about the directory it runs in.
//

import Foundation

/// The contract every `ToolRunner` keeps with the nodes that call it.
///
/// A tool runs in a fresh directory of its own, with its inputs materialised below that
/// directory at their wire keys — an input-file-system path such as `input:/c/src/hello.c`
/// — and with that directory as its working directory. Every path a node puts on a
/// command line is relative to it. The directory's real name is therefore never on a
/// command line and never in an output, so a tool run at a different mount, or on a
/// different machine, writes the same bytes.
///
/// Where a tool insists on recording a directory name anyway — a compiler's debug
/// information records the compilation directory — the nodes tell it this name instead.
public enum ToolSandbox {

    /// The name a tool is told the sandbox root is called, so that a path it records
    /// names the build rather than the directory this run happened to get. Never a real
    /// directory: nothing resolves it, nothing creates it, and the tool never opens it.
    public static let canonicalRootName = "/semel"

    /// What an environment value a node hands a runner says in place of the sandbox's real
    /// path, which the runner puts there before the tool starts. For a tool that records
    /// absolute paths and can only be told to record them as `canonicalRootName` by naming
    /// the real folder: rustc, whose `--remap-path-prefix=<real>=/semel` is the only way to
    /// keep the folder out of the paths it writes into a library (B-172). The real path
    /// goes only to the tool, never into a key or an output.
    public static let realRootToken = "$(SEMEL_SANDBOX)"

    /// What an argument or an environment value says in place of a path that leads to this
    /// run's sandbox and is the same path on every run of the node: a link, named by the
    /// node's `stableAliasNameKey`, in the user's temporary folder, which the runner points
    /// at the sandbox for the run and takes away after (B-172). For a tool that records the
    /// absolute paths it read and reads them again on its next run: Swift's incremental
    /// driver, which records the modules a target imports by their paths, and finds none
    /// of them in a sandbox deleted since.
    public static let stableAliasToken = "$(SEMEL_STABLE_ALIAS)"

    /// The environment key naming the alias: unique to the node and the engine, so no two
    /// runs share one. The runner takes it out of the tool's environment.
    public static let stableAliasNameKey = "SEMEL_STABLE_ALIAS_NAME"

    /// The environment key a node sets to `true` to have its tool run confined: no network,
    /// and no write outside its sandbox but to the null device and a terminal. For a tool
    /// whose result is only a function of its inputs if it reaches nothing else — a test
    /// bundle's run, whose tests could otherwise talk to a server or leave a file for the
    /// next run (B-172). The runner takes it out of the tool's environment.
    public static let confinementKey = "SEMEL_CONFINED"

    /// What a confined tool runs under, in `sandbox-exec`'s profile language: reads are left
    /// alone, as a tool reads its toolchain and the system's frameworks, which the key names
    /// by their fingerprints; the network and writes are what reach beyond the run. The
    /// sandbox's real path is the profile's `SANDBOX` parameter.
    ///
    /// ISSUE: writes are also let into the user's temporary and cache folders
    /// (`USER_TEMP`, `USER_CACHE`): a confined process's Foundation puts its temporary
    /// files there whatever `TMPDIR` says, and AVFoundation's writers and every test that
    /// makes a scratch file go through it. A tool could leave a file there under a name it
    /// reads on its next run; running it twice and comparing is what finds that.
    ///
    /// No system service may be looked up but `allowedServices`: a daemon answers from
    /// state the run does not declare, and keeps what the run tells it. The preferences
    /// daemon is the plain case: it writes a `UserDefaults` suite into the user's own
    /// Library, outside every sandbox, and the next run reads it back. Denied, a suite lives
    /// in the process's memory and goes with it (the owner, 2026-12-03; design note
    /// 2026-12-03-semel-test-leaves-design.md).
    public static let confinementProfile = """
        (version 1)
        (allow default)
        (deny network*)
        (deny mach-lookup)
        (allow mach-lookup \(allowedServices.map { "(global-name \"\($0)\")" }.joined(separator: " ")))
        (deny file-write*)
        (allow file-write* (subpath (param "SANDBOX")) (subpath (param "USER_TEMP")) (subpath (param "USER_CACHE"))
                           (literal "/dev/null") (literal "/dev/tty") (regex #"^/dev/fd/"))
        """

    /// The services a confined tool may still look up: those whose answers depend only on
    /// the system and the hardware, which the machine is keyed by, and without which a
    /// package's own media and file code fails (one app's package, 2026-12-03: eight tests
    /// of 1,375). Each is checked to still work by SemelCLITests' ConfinedServicesTests. A
    /// direct trust evaluation (`SecTrust*`) reaches `trustd`, which reads the real clock,
    /// so the walk's shipped list counts it as reading the clock (the owner, 2026-12-03).
    public static let allowedServices = [
        "com.apple.audio.AudioComponentRegistrar",  // the audio codecs installed: AAC encoding
        // Excluding a file from backups: the endpoint differs between macOS releases (26
        // takes another than 27), so the daemon's own endpoints, but not its status ones,
        // which tell the machine's Time Machine state.
        "com.apple.backupd",
        "com.apple.backupd-helper",
        "com.apple.backupd.sandbox.xpc",
        "com.apple.backupd.session.xpc",
        "com.apple.backupd.xpc",
        "com.apple.bsd.dirhelper",                  // the user's temporary and cache folders
        "com.apple.coremedia.videodecoder",         // reading a video's frames
        "com.apple.coremedia.videoencoder",         // writing a video
        "com.apple.trustd.agent",                   // the code-signing checks media frameworks make
    ]

    /// The user's temporary and cache folders, by their real paths, as `confstr` names
    /// them: the two a confined tool may also write in. Real by `realpath`, which keeps
    /// `/private/var/…`, the name the profile matches against; Foundation's
    /// `resolvingSymlinksInPath` gives `/var/…`, which matches nothing.
    public static var userWritableFolders: (temporary: String, cache: String) {
        func folder(_ name: Int32) -> String {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard confstr(name, &buffer, buffer.count) > 0,
                  let real = realpath(buffer, nil) else {
                return NSTemporaryDirectory()
            }
            defer { free(real) }
            return String(cString: real)
        }
        return (folder(_CS_DARWIN_USER_TEMP_DIR), folder(_CS_DARWIN_USER_CACHE_DIR))
    }

    /// The program that confines a tool, with `sandbox-exec`'s arguments: Semel's own
    /// launcher, because `sandbox-exec` is protected and strips the `DYLD_*` variables a
    /// confined test run needs (`ShippedBinary.confiningLauncher`).
    public static func confiningProgram() throws -> String {
        try ShippedBinary.confiningLauncher.requirePath()
    }

    /// What a node whose tool runs confined adds to its key: the launcher's bytes, which
    /// are part of the run.
    public static var confinementCacheKeyMaterial: String {
        ShippedBinary.confiningLauncher.cacheKeyMaterial
    }

    /// Where the aliases are.
    public static var stableAliasFolder: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("semel-stable-aliases", isDirectory: true)
    }

    /// A folder below the root for state a tool derives from its inputs while it runs — a
    /// clang module cache — named relative to the root like every other path. It is never
    /// an input and never an output, and it goes with the sandbox, so what one run builds
    /// there cannot reach another run's result. A name no wire key takes: every input sits
    /// below a file-system name such as `input:`, and no node names an output this way.
    public static let derivedStateFolderName = ".semel-derived"

    /// Whether `bytes` name the folder a run had, `sandboxPath`, by either of the names
    /// macOS gives a temporary folder (`/private/var/…` and `/var/…`): what a node checks the
    /// output of a tool it publishes as written, since such an output would be a different
    /// value on every run. Searched as bytes: an output may hold any byte, and a path in a
    /// binary file is still a path.
    public static func names(sandboxPath: String, in bytes: [UInt8]) -> Bool {
        guard !sandboxPath.isEmpty else {
            return false
        }
        let unprivate = sandboxPath.hasPrefix("/private/") ? String(sandboxPath.dropFirst("/private".count)) : sandboxPath
        return [sandboxPath, unprivate].contains { contains(bytes, Array($0.utf8)) }
    }

    private static func contains(_ bytes: [UInt8], _ needle: [UInt8]) -> Bool {
        guard let first = needle.first, needle.count <= bytes.count else {
            return false
        }
        var index = 0
        let last = bytes.count - needle.count
        while index <= last {
            if bytes[index] == first, bytes[index..<(index + needle.count)].elementsEqual(needle) {
                return true
            }
            index += 1
        }
        return false
    }
}
