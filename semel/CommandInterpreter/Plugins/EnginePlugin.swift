// EnginePlugin.swift
// semel
//
// Handles: d / debug, n / nudge, e / errors [<product>] [--verbose], check, collect, cache [limit [<size>]],
// explain / why, reset, t / tools, wait, watch, unwatch

import Foundation
import SemelCache
import SemelNodeKit
import SemelProtocol

final class EnginePlugin: CommandPlugin {

    /// `watch` has no one-letter alias: `w` is free, but it is as much `wait` as `watch`,
    /// and the one of the two that waits for a key is the wrong one to reach by accident.
    let verbs: Set<String> = ["d", "debug", "n", "nudge", "e", "errors", "check", "collect", "cache", "explain", "why",
                              "reset", "t", "tools", "wait", "watch", "unwatch"]

    func handle(verb: String, tokens: [String], context: any CommandContext) throws {
        switch verb {
        case "d", "debug":      try handleDebug(tokens: tokens, context: context)
        case "n", "nudge":      _ = try context.request(.nudge)
        case "e", "errors":     try handleErrors(tokens: tokens, context: context)
        case "check":           try handleCheck(context: context)
        case "collect":         try handleCollect(context: context)
        case "cache":           try handleCache(tokens: tokens, context: context)
        case "explain", "why":  try handleExplain(tokens: tokens, context: context)
        case "reset":           try handleReset(tokens: tokens, context: context)
        case "t", "tools":      try handleTools(tokens: tokens, context: context)
        case "wait":            try handleWait(context: context)
        case "watch":           try handleWatch(tokens: tokens, context: context)
        case "unwatch":         try handleUnwatch(tokens: tokens, context: context)
        default:                break
        }
    }

    // MARK: - debug

    /// `debug [<cache key>]`: the whole graph, or the key material of one cache entry —
    /// the text that entry's key is the hash of. Two machines that disagreed about a build
    /// compare two of those texts; a hash on its own says only that they disagreed.
    ///
    /// Either description arrives as the reply's body rather than inside its JSON: the
    /// graph's text runs to megabytes on a real project, and the JSON section is capped.
    private func handleDebug(tokens: [String], context: any CommandContext) throws {
        guard tokens.count <= 1 else {
            context.outputError("debug: takes at most one argument, the key of a cache entry")
            return
        }
        var cacheKey: CacheKey?
        if let token = tokens.first {
            guard let parsed = CacheKey(parsing: token) else {
                context.outputError("debug: '\(token)' is not a cache key, which is 64 hex digits")
                return
            }
            cacheKey = parsed
        }
        let (response, body) = try context.request(.debug(cacheKey: cacheKey))
        guard case .debug = response else {
            return
        }
        context.outputMessage(String(decoding: body ?? Data(), as: UTF8.self))
    }

    // MARK: - explain

    /// `explain <path>`: why the last settle did what it did to that node — which nodes
    /// upstream of it ran, which the cache answered, and which wires changed on the way,
    /// down to the sources a push changed (B-91). The server walks and answers records;
    /// the lines are drawn here.
    private func handleExplain(tokens: [String], context: any CommandContext) throws {
        let (flagged, remaining) = parseOptionalFileSystemFlag(tokens: tokens)
        guard let token = remaining.first else {
            throw CommandParserError.missingArgument(command: "explain", expected: "path")
        }
        guard remaining.count == 1 else {
            throw CommandParserError.tooManyArguments(command: "explain")
        }

        let (fileSystem, path) = Self.explainTarget(token, flagged: flagged, context: context)
        let response: DaemonResponse
        do {
            response = try context.request(.explain(fileSystem: fileSystem.kind, path: path.string)).0
        } catch let error as ServerError {
            context.outputError("explain: \(error.description)")
            return
        }
        guard case .explain(let explanation) = response else {
            return
        }
        guard let explanation else {
            context.outputMessage(ExplanationRenderer.noRecord)
            return
        }
        ExplanationRenderer.lines(for: explanation).forEach { context.outputMessage($0) }
    }

    /// Where `explain`'s argument points, named as `ls` and `cp` name things: with its file
    /// system — `output:/hello/hello`, or `-o` before a path from that root — or relative
    /// to the session's current directory in its current file system. Resolved here, so
    /// `..` never reaches the server.
    static func explainTarget(_ token: String, flagged: FileSystemForCommand?,
                              context: any CommandContext) -> (FileSystemForCommand, Path) {
        for fileSystem in [FileSystemForCommand.output, .input] where token.hasPrefix(fileSystem.rootName) {
            let rest = String(token.dropFirst(fileSystem.rootName.count))
            return (fileSystem, context.resolve(rest, relativeTo: .empty))
        }
        let fileSystem = flagged ?? context.currentFileSystem
        let base: Path = flagged != nil ? .empty : context.currentDirectoryPath
        return (fileSystem, context.resolve(token, relativeTo: base))
    }

    // MARK: - wait

    /// Blocks until the build has settled: every scheduled node processed and nothing
    /// asked for another pass. What a script needs between `push` and `errors`, and what
    /// the prompt otherwise never says — a command returns while the build runs behind it.
    private func handleWait(context: any CommandContext) throws {
        // A batch holds back the very signal the wait would wait on (B-61), so this would
        // block until the commit that nobody can type while it blocks.
        guard context.openBatchDepth == 0 else {
            context.outputError("wait: a batch is open; `commit` ends it and waits")
            return
        }
        try Self.waitForSettle(context: context)
    }

    /// The wait itself, for `wait` and for the `commit` that ends a batch.
    static func waitForSettle(context: any CommandContext) throws {
        // Before, not after: the settle-time event this unblocks (see the idle-time error
        // reporter) can fire and count *during* this request, ahead of `outputMessage`
        // below ever running.
        context.resetErrorRecordAccounting()
        // The progress line lives exactly as long as the request: ended before the result
        // prints, so the result does not have to step around it.
        context.settleWaitBegan()
        let waited = Result { try context.request(.wait) }
        context.settleWaitEnded()
        _ = try waited.get()
        context.outputMessage("Settled.")
    }

    // MARK: - watch

    /// The first line of a watch: nothing is echoed while it runs, so this is what says
    /// how to leave.
    static let watchBegins = "Watching; any key returns to the prompt."

    /// `watch`: the progress line until a key is pressed, for the person who pushed at the
    /// prompt and wants to look without committing to a wait (B-95). A key leaves the
    /// settle running and says where it stood; nothing running, and the key says that.
    ///
    /// A settle that finishes ends the watch too, as `wait` would end: its summary and the
    /// artifacts it changed print through the indicator as they do during a wait, and then
    /// there is nothing left to look at. Kept open, the watch would sit over a finished
    /// settle, and the person who then started typing their next command would lose its
    /// first letter to the key that ends it.
    private func handleWatch(tokens: [String], context: any CommandContext) throws {
        guard tokens.isEmpty else {
            try startWatcher(tokens: tokens, context: context)
            return
        }
        // A settle that ends the watch is followed by a wait for the reply's ordering,
        // below, and a batch holds back the signal that wait would wait on (B-61).
        guard context.openBatchDepth == 0 else {
            context.outputError("watch: a batch is open; `commit` ends it and waits")
            return
        }
        let keyReader = context.keyReader
        // A script's standard input is no keyboard: a watch there would never end.
        guard keyReader.isTerminal else {
            context.outputError("watch: standard input is not a terminal, so no key can end it; "
                              + "`wait` blocks until the settle ends")
            return
        }

        let settlesBefore = context.settlesFinished
        context.outputMessage(Self.watchBegins)
        // As `waitForSettle` does, so a settle's error report during the watch counts once.
        context.resetErrorRecordAccounting()
        context.settleWaitBegan()
        let watched = Result { () -> (KeyWait, ProgressRecord?) in
            let outcome = try keyReader.waitForKey(orUntil: { context.settlesFinished != settlesBefore })
            // Read before the line goes: what the key saw is what the line showed.
            let standing = context.settleInProgress
            if outcome == .stopped {
                // The `settled` event has arrived, and the artifact lines follow it on
                // the connection. A wait's reply is sent only after them, so asking for
                // one is what lands `Settled.` under them, as it lands under a `wait`.
                _ = try context.request(.wait)
            }
            return (outcome, standing)
        }
        context.settleWaitEnded()

        let (outcome, standing) = try watched.get()
        switch outcome {
        case .keyPressed: context.outputMessage(ProgressLineRenderer.standing(standing))
        case .stopped:    context.outputMessage("Settled.")
        }
    }

    // MARK: - watch <folder>, unwatch (B-126)

    /// The flags `watch <folder>` passes on to `semel-watch`: `build`'s `--into`, and the
    /// filter's two.
    private static let watcherFlags: Set<String> = ["--into", "--only", "--except"]

    /// `watch <folder> [--into <dir>] [--only <pattern>]... [--except <pattern>]... [--verbose]`: a
    /// `semel-watch` for the session's base and that folder, started beside this
    /// executable as a child of the prompt. One per session, so a second replaces the
    /// first. The same verb as the progress line because the subject is the same — what
    /// the engine is doing to this tree, now — and a folder argument cannot be mistaken.
    ///
    /// Started with `--no-reports`: the prompt is subscribed already, and prints every
    /// settle's summary, artifact diff and error report as they arrive; the watcher
    /// printing them too would print each twice into the one terminal. What the watcher
    /// says of its own — what it pushed and removed, what it exported — interleaves with
    /// those lines as the events already interleave with the prompt's.
    private func startWatcher(tokens: [String], context: any CommandContext) throws {
        var folderToken: String?
        var flags: [String] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            // The engine's facts under each block of the watcher's reports, as `errors
            // --verbose` draws them.
            if token == "--verbose" {
                flags.append(token)
                index += 1
                continue
            }
            guard !Self.watcherFlags.contains(token) else {
                guard index + 1 < tokens.count else {
                    throw CommandParserError.missingArgument(command: "watch", expected: "\(token) <value>")
                }
                let value = tokens[index + 1]
                // A destination is a path on disk, read as `export` reads one: from where
                // the prompt was started, `~` expanded.
                flags += [token, token == "--into" ? ExternalPathSanitizer.expandPartialPath(value) : value]
                index += 2
                continue
            }
            guard !token.hasPrefix("--") else {
                throw CommandParserError.unknownOption(command: "watch", option: token)
            }
            guard folderToken == nil else {
                throw CommandParserError.tooManyArguments(command: "watch")
            }
            folderToken = token
            index += 1
        }
        guard let folderToken else {
            throw CommandParserError.missingArgument(command: "watch", expected: "<folder>")
        }

        // Read as `push` reads its argument: a place on disk under the base, relative from
        // the session's current directory, absolute or from `~` as it is.
        guard let resolved = ExternalPathSanitizer.pathUnderBase(folderToken, baseDirectory: context.baseDirectory,
                                                                 currentDirectory: context.currentDirectoryPath) else {
            context.outputError("watch: \(folderToken): only folders under \(context.baseDirectory) can be watched")
            return
        }
        let folder = resolved.isEmpty ? "." : resolved.string
        var isDirectory: ObjCBool = false
        let onDisk = (context.baseDirectory as NSString).appendingPathComponent(resolved.string)
        guard FileManager.default.fileExists(atPath: onDisk, isDirectory: &isDirectory), isDirectory.boolValue else {
            context.outputError("watch: \(folderToken): no such folder under \(context.baseDirectory)")
            return
        }

        context.stopRunningWatcher()
        let launched = try context.watcherLauncher.launch(arguments: [context.baseDirectory, folder] + flags + ["--no-reports"])
        context.runningWatcher = RunningWatcher(folder: folder, process: launched)
        context.outputMessage("Watching \(folder) under \(context.baseDirectory): semel-watch is process "
                            + "\(launched.processIdentifier); `unwatch` stops it.")
    }

    /// `unwatch`: the watcher `watch <folder>` started is stopped; none running is not an
    /// error, since the state asked for is the state there is.
    private func handleUnwatch(tokens: [String], context: any CommandContext) throws {
        guard tokens.isEmpty else {
            throw CommandParserError.tooManyArguments(command: "unwatch")
        }
        guard context.runningWatcher != nil else {
            context.outputMessage("No watcher is running.")
            return
        }
        context.stopRunningWatcher()
    }

    // MARK: - tools

    /// With no argument, every namespace. With a prefix, only the namespaces whose name
    /// starts with it — `tools clang` gives the three `clang.*` blocks instead of all
    /// eight. Filtered on the client: the records already carry the namespace, so the
    /// server has nothing to add. A report of what this server's plugins found, and
    /// nothing more: the machine file is written outside Semel, by each toolchain's own
    /// tool (B-119).
    private func handleTools(tokens: [String], context: any CommandContext) throws {
        guard !tokens.contains("--write") else {
            context.outputError("tools: lists what is installed; semel.machine.config is written by each "
                              + "toolchain's own tool — semel-clang <folder>, semel-swift prepare <folder>")
            return
        }
        var tokens = tokens
        var platform = Platform.macos
        if let flag = tokens.firstIndex(of: "--platform") {
            guard flag + 1 < tokens.count, let named = Platform(rawValue: tokens[flag + 1]) else {
                let known = Platform.allCases.map { $0.rawValue }.joined(separator: ", ")
                context.outputError("tools: --platform takes one of \(known)")
                return
            }
            platform = named
            tokens.removeSubrange(flag...(flag + 1))
        }
        guard case .tools(let namespaces) = try context.request(.tools(platform: platform.rawValue)).0 else {
            return
        }
        guard !namespaces.isEmpty else {
            context.outputMessage("No toolchains are registered.")
            return
        }

        var matching = namespaces
        if let prefix = tokens.first {
            matching = namespaces.filter { $0.namespace.hasPrefix(prefix) }
            guard !matching.isEmpty else {
                let known = namespaces.map(\.namespace).sorted().joined(separator: ", ")
                context.outputMessage("No namespace starts with '\(prefix)'. Namespaces: \(known).")
                return
            }
        }

        context.outputMessage(ToolNamespaceRenderer.text(for: matching))
    }

    // MARK: - collect

    /// `collect`: every stored object nothing refers to is deleted, now (B-14). The engine
    /// does the same on its own as the store grows, so this is for the reader who wants
    /// the space back at once, or wants to see what the collector would do.
    private func handleCollect(context: any CommandContext) throws {
        guard case .collected(let removed, let removedBytes, let kept) = try context.request(.collect).0 else {
            return
        }
        let megabytes = String(format: "%.1f", Double(removedBytes) / 1_048_576)
        guard removed > 0 else {
            context.outputMessage("Nothing to collect; \(kept) object\(kept == 1 ? "" : "s") kept.")
            return
        }
        context.outputMessage("Collected \(removed) unreferenced object\(removed == 1 ? "" : "s") (\(megabytes) MB); \(kept) kept.")
    }

    // MARK: - cache (B-148)

    /// `cache`: every entry with what it alone holds, largest first, under a line with the
    /// total and the limit and the shared cache's figures; `cache limit` the limit; `cache
    /// limit <size>` sets it, and the engine trims to it at once; `cache server` and `cache
    /// identity` name the shared cache and what this engine calls itself to it (B-153).
    private func handleCache(tokens: [String], context: any CommandContext) throws {
        guard let subcommand = tokens.first else {
            try listCache(context: context)
            return
        }
        switch subcommand {
        case "limit":
            try handleCacheLimit(tokens: tokens, context: context)
        case "server":
            try handleCacheServer(tokens: tokens, context: context)
        case "identity":
            try handleCacheIdentity(tokens: tokens, context: context)
        default:
            context.outputError("cache: '\(subcommand)' is not something `cache` does; `cache limit [<size>]`, "
                              + "`cache server <host:port>|--none` and `cache identity <name>|--none` are")
        }
    }

    /// `cache server <host:port>` names the shared cache, `cache server --none` names none.
    private func handleCacheServer(tokens: [String], context: any CommandContext) throws {
        guard tokens.count <= 2 else {
            throw CommandParserError.tooManyArguments(command: "cache server")
        }
        guard let argument = tokens.dropFirst().first else {
            context.outputError("cache server: give the shared cache's address, as 192.168.1.20:7070, or --none")
            return
        }
        var address: CacheAddress?
        if argument != "--none" {
            guard let parsed = CacheAddress(parsing: argument) else {
                context.outputError("cache server: '\(argument)' is not an address; give a host and a port, as 192.168.1.20:7070, "
                                  + "or --none")
                return
            }
            address = parsed
        }
        guard case .sharedCache(let summary) = try context.request(.cacheServer(address: address)).0 else {
            return
        }
        Self.sharedCacheLines(summary).forEach(context.outputMessage)
    }

    /// `cache identity <name>` names this engine to the shared cache, `--none` unnames it.
    private func handleCacheIdentity(tokens: [String], context: any CommandContext) throws {
        guard tokens.count <= 2 else {
            throw CommandParserError.tooManyArguments(command: "cache identity")
        }
        guard let argument = tokens.dropFirst().first else {
            context.outputError("cache identity: give the name this engine says to the shared cache, or --none")
            return
        }
        let identity: String? = argument == "--none" ? nil : argument
        guard case .sharedCache(let summary) = try context.request(.cacheIdentity(identity: identity)).0 else {
            return
        }
        Self.sharedCacheLines(summary).forEach(context.outputMessage)
    }

    /// The shared cache as `cache` heads it: where it is and under what name, how the
    /// connection stands, and what it has done.
    static func sharedCacheLines(_ summary: SharedCacheSummary) -> [String] {
        let named = summary.identity.map { " as \($0)" } ?? ""
        guard let server = summary.server else {
            return ["No shared cache is set\(summary.identity.map { "; this engine is named \($0) to one" } ?? "")."]
        }
        var lines = ["Shared cache: \(server)\(named), \(connectionText(summary.connection))."]
        guard let figures = summary.figures else {
            return lines
        }
        let lookups = "\(figures.hits) hit\(figures.hits == 1 ? "" : "s"), \(figures.misses) miss\(figures.misses == 1 ? "" : "es"), "
                    + "\(figures.failures) failed, \(figures.declined) declined, \(figures.unavailable) while down; "
                    + "\(figures.bytesFetched) fetched"
        var link: [String] = []
        if let microseconds = figures.measuredMicrosecondsPerRequest {
            link.append(String(format: "%.1f ms a request", Double(microseconds) / 1_000))
        }
        if let rate = figures.measuredBytesPerSecond {
            link.append("\(ByteCount(bytes: rate))/s")
        }
        lines.append("  Lookups: \(lookups)\(link.isEmpty ? "" : " (" + link.joined(separator: ", ") + ")").")
        lines.append("  Writes: \(figures.entriesSent) entr\(figures.entriesSent == 1 ? "y" : "ies") sent (\(figures.bytesSent)), "
                   + "\(figures.queued) queued, \(figures.dropped) dropped, \(figures.writeFailures) failed.")
        if let failure = figures.lastFailure {
            lines.append("  Last failure: \(failure)")
        }
        return lines
    }

    private static func connectionText(_ connection: SharedCacheConnection?) -> String {
        switch connection {
        case .readWrite:
            return "connected, read and write"
        case .readOnly:
            return "connected, read only"
        case .down(let reason):
            return "not connected, retrying: \(reason)"
        case .rejected(let reason):
            return "refused: \(reason)"
        case .connecting, nil:
            return "connecting"
        }
    }

    /// `cache limit` the limit; `cache limit <size>` sets it, and the engine trims to it at
    /// once.
    private func handleCacheLimit(tokens: [String], context: any CommandContext) throws {
        guard tokens.count <= 2 else {
            throw CommandParserError.tooManyArguments(command: "cache limit")
        }
        var limit: ByteCount?
        if let sizeToken = tokens.dropFirst().first {
            guard let parsed = Self.size(parsing: sizeToken) else {
                context.outputError("cache limit: '\(sizeToken)' is not a size; give bytes, or a number with K, M or G "
                                  + "after it — 512M, 20G")
                return
            }
            limit = parsed
        }
        guard case .cacheLimit(let current, let isDefault, let trim) = try context.request(.cacheLimit(limit: limit)).0 else {
            return
        }
        context.outputMessage("The cache limit is \(current)\(isDefault ? " (the default)" : "").")
        if let trim {
            context.outputMessage(Self.trimLine(trim))
        }
    }

    private func listCache(context: any CommandContext) throws {
        let (response, body) = try context.request(.cache)
        guard case .cache(let summary) = response else {
            return
        }
        let entries = try body.map { try MessageCoder.decode([CacheEntryRecord].self, from: $0) } ?? []
        let count = summary.entries
        context.outputMessage("\(count) entr\(count == 1 ? "y holds" : "ies hold") \(summary.bytes) against a limit of "
                            + "\(summary.limit)\(summary.limitIsDefault ? " (the default)" : "").")
        if summary.shared.server != nil || summary.shared.identity != nil {
            Self.sharedCacheLines(summary.shared).forEach(context.outputMessage)
        }
        let typeWidth = entries.map(\.nodeType.count).max() ?? 0
        for entry in entries {
            context.outputMessage(Self.entryLine(entry, typeWidth: typeWidth))
        }
        if let trim = summary.lastTrim {
            context.outputMessage("The last trim: " + Self.trimLine(trim))
        }
    }

    /// One entry: its size, its cost, its type, its key and why it is kept, in columns.
    static func entryLine(_ entry: CacheEntryRecord, typeWidth: Int) -> String {
        var notes: [String] = []
        if entry.heldByNode {
            notes.append("held by the graph")
        }
        if entry.usedByLastSettle {
            notes.append("used by the last settle")
        }
        let size = entry.bytes.description
        let cost = "\(entry.cost) ms"
        let type = entry.nodeType.padding(toLength: typeWidth, withPad: " ", startingAt: 0)
        let columns = String(repeating: " ", count: max(0, 9 - size.count)) + size + "  "
                    + String(repeating: " ", count: max(0, 9 - cost.count)) + cost + "  "
                    + type + "  " + String(entry.key.hash.prefix(16))
        return notes.isEmpty ? columns : columns + "  " + notes.joined(separator: ", ")
    }

    /// What a trim evicted, by type, and where it left the cache.
    static func trimLine(_ trim: CacheTrimRecord) -> String {
        let types = trim.evictedByType.map { "\($0.nodeType) \($0.count)" }.joined(separator: ", ")
        var line = "evicted \(trim.evicted) entr\(trim.evicted == 1 ? "y" : "ies") (\(trim.freed)) — \(types); "
                 + "the cache holds \(trim.bytesAfter)."
        if trim.bytesAfter > trim.limit {
            line += " The rest is held by entries the graph's nodes hold values from, which are not evicted."
        }
        return line
    }

    /// A size as typed at the prompt: `ByteCount(parsing:)`, the one reader of the form,
    /// which `semel.engine.config` is read with too. What reaches the server is bytes.
    static func size(parsing text: String) -> ByteCount? {
        ByteCount(parsing: text)
    }

    // MARK: - check

    /// Every invariant of the graph that does not hold, one line each. Nothing is repaired:
    /// `reset` is the repair, and this is what says whether it is needed and what to file.
    ///
    /// The findings arrive as the reply's body rather than inside its JSON, for the reason
    /// `debug`'s text does: a badly broken graph has a finding per node, and the JSON
    /// section is capped.
    ///
    /// Each finding is reported through `outputError`, so a scripted run whose graph broke
    /// an invariant exits non-zero — which is what makes `check` a build step in the
    /// harness. Not through `countErrorRecords`: that one deduplicates a report against the
    /// settle event that already named the same failures, and no event ever carries these.
    private func handleCheck(context: any CommandContext) throws {
        let (response, body) = try context.request(.check)
        guard case .check(let scheduledNodes) = response else {
            return
        }
        // A reply with no body is a peer that sent none, not a graph with a finding this
        // end cannot read — so it reads as the empty list it is, rather than as a decode
        // failure standing in for a report.
        let findings = try body.map { try MessageCoder.decode([CheckFinding].self, from: $0) } ?? []

        // First, so it is read before the findings it qualifies. Said rather than acted
        // on: a graph with work in flight is exactly the graph that may be stuck, and a
        // command that waited or refused would have nothing to say about it.
        if let caveat = CheckFindingRenderer.inFlightCaveat(scheduledNodes: scheduledNodes) {
            context.outputMessage(caveat)
        }

        guard !findings.isEmpty else {
            context.outputMessage(CheckFindingRenderer.nothingFound)
            return
        }

        findings.forEach { context.outputError(CheckFindingRenderer.line(for: $0)) }
    }

    // MARK: - reset

    /// `reset [--cache]`: discard the derived graph and rebuild it from what was pushed.
    /// The cached builds are kept, so the rebuild is a pass of cache lookups; `--cache`
    /// discards those too, which is the answer to an entry believed wrong and costs a cold
    /// build of every project in this home.
    private func handleReset(tokens: [String], context: any CommandContext) throws {
        var clearCache = false
        for token in tokens {
            guard token == "--cache" else {
                throw CommandParserError.unknownOption(command: "reset", option: token)
            }
            clearCache = true
        }

        let response = try context.request(.reset(clearCache: clearCache)).0
        if case .reset(let archivedGraphPath) = response, let archivedGraphPath {
            // Said with what to do about it: nothing prunes these copies, and a file in
            // someone's home that nobody claims is a file nobody dares remove.
            context.outputMessage("Graph copied to \(archivedGraphPath) — yours to delete.")
        }
        context.outputMessage(clearCache ? "Cache discarded. Rebuild started." : "Rebuild started.")
        // A reset destroys the state that made it necessary, and `check` is the only thing
        // that can name what was wrong with it — so the offer belongs beside the repair,
        // where the next reader of this reply is standing.
        context.outputMessage("Run `check` before the next reset: it names the invariants a graph is "
                            + "breaking — the evidence a reset discards.")
    }

    // MARK: - errors

    /// `errors [<product>] [--verbose]`: what has no value in the graph and why — a heading
    /// per set of products with the same errors, each error under it (B-142); with a
    /// product, that product's heading and errors alone. The product is named as `ls`
    /// and `cp` name a path — with its file system, after `-o`, or relative to the
    /// session's current directory — and a tree product's folder stands for every entry
    /// below it. The server filters, so a wide cascade is not shipped only to be dropped.
    private func handleErrors(tokens: [String], context: any CommandContext) throws {
        let verbose = tokens.contains("--verbose")
        let (flagged, remaining) = parseOptionalFileSystemFlag(tokens: tokens.filter { $0 != "--verbose" })
        guard remaining.count <= 1 else {
            throw CommandParserError.tooManyArguments(command: "errors")
        }

        var asked: String?
        var product: String?
        if let token = remaining.first {
            let (fileSystem, path) = Self.explainTarget(token, flagged: flagged, context: context)
            let fullPath = path.isEmpty ? fileSystem.rootName : "\(fileSystem.rootName)/\(path.string)"
            // Products are published in the output file system and nowhere else, so a path
            // in the input one is no product, and saying so needs no request.
            guard fileSystem == .output, !path.isEmpty else {
                context.outputError("errors: \(ServerError(response: .notAProduct(path: fullPath)).description)")
                return
            }
            asked   = fullPath
            product = path.string
        }

        let records:  [ErrorRecord]
        let products: ProductTally
        do {
            guard case .errors(let answered, let tally) = try context.request(.errors(product: product)).0 else {
                return
            }
            records  = answered
            products = tally
        } catch let error as ServerError where error.isTheRequestsOwn {
            context.outputError("errors: \(error.description)")
            return
        }

        let style = ErrorReportStyle(verbose: verbose, colour: context.reportsInColour)
        if let asked {
            // Through countErrorRecords, not outputError: a scripted run's exit status rests
            // on the count of settle reports, and the idle-time event this often follows may
            // have already counted this exact one.
            context.countErrorRecords(records)
            ErrorReportRenderer.productView(records, product: asked, products: products, style: style)
                .forEach { context.outputMessage($0) }
            return
        }

        guard !records.isEmpty else {
            context.outputMessage(ErrorReportRenderer.summaryLine(products: products))
            return
        }
        context.countErrorRecords(records)
        ErrorReportRenderer.lines(for: records, products: products, style: style).forEach { context.outputMessage($0) }
    }
}
