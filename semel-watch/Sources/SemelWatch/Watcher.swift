// Watcher.swift
// SemelWatch
//
// One watcher: one stream of changes, one interpreter, and the loop between them (B-126).
//
// The watcher runs the commands a person runs — `begin`, `rm`, `push`, `commit`, `errors`,
// `export` — through a `CommandInterpreter`, in process, rather than speaking the protocol
// itself. A change to what a push does reaches it for free, it reports exactly as `semel`
// reports, and a transcript of what it did reads like a session.

import Foundation
import SemelCLI
import SemelNodeKit
import SemelProtocol

/// A connection to the engine with an interpreter over it, the handshake done.
public struct WatchSession {
    public let interpreter: CommandInterpreter
    public let serverVersion: String
    public let databasePath: String
    /// Whether the connection can still carry a request. A socket's goes false when the
    /// engine stops; the watcher then opens another.
    public let isOpen: () -> Bool

    public init(interpreter: CommandInterpreter, serverVersion: String, databasePath: String,
                isOpen: @escaping () -> Bool) {
        self.interpreter   = interpreter
        self.serverVersion = serverVersion
        self.databasePath  = databasePath
        self.isOpen        = isOpen
    }
}

/// Opens a session: over a socket, starting `semelserv` when none answers, in
/// `semel-watch`; over an in-process server in a test.
public protocol WatchConnector {
    func connect() throws -> WatchSession
}

public final class Watcher {

    public let configuration: WatchConfiguration

    /// Where every line goes — the watcher's own and the interpreter's: standard output,
    /// unless a test wants to read them.
    public var output: (String) -> Void = { print($0) }

    /// An error of the watcher's own, marked as the prompt marks its errors (`ErrorMark`).
    private func outputError(_ message: String) {
        output(ErrorMark.marked(message))
    }

    /// How many batches have been issued, the initial one among them.
    public private(set) var batchesIssued = 0

    /// How many of them the lock barrier refused at `commit` (B-146).
    public private(set) var batchesRefused = 0

    private let events: any FileEvents
    private let clock: any WatchClock
    private let connector: any WatchConnector
    /// The disk a test gives; nil for the real one, which each plan lists afresh.
    private let injectedDisk: (any FileWildcardMatcherInput)?

    private var filter: WatchFilter
    private var coalescer: ChangeCoalescer
    private var session: WatchSession?

    /// Whether the filter's locked folders may no longer be what the graph holds: at
    /// launch, after a reconnection, and after a batch that pushed or removed a lock.
    private var locksAreStale = true

    /// The longest wait between two attempts to reach an engine that has gone.
    static let longestReconnectDelay = Duration.seconds(5)

    /// `disk` is the tree as a push lists it, `ExternalFileSystemLister` over the base
    /// unless a test gives another.
    public init(configuration: WatchConfiguration, events: any FileEvents, clock: any WatchClock,
                connector: any WatchConnector, disk: (any FileWildcardMatcherInput)? = nil) {
        self.configuration = configuration
        self.events        = events
        self.clock         = clock
        self.connector     = connector
        self.injectedDisk  = disk
        self.filter        = configuration.filter
        self.coalescer     = ChangeCoalescer(quietInterval: configuration.quietInterval)
    }

    // MARK: - The loop

    /// Connects, says what is watched, mirrors the tree once — removing what the graph
    /// holds and the disk lacks, then pushing every watched folder and what their formulas
    /// read beside them that the disk holds otherwise, in one batch — and then issues one
    /// batch per burst of changes until the stream ends. Throws only when the first
    /// connection fails: a watcher that never reached an engine has nothing to watch for.
    public func run() throws {
        let opened = try connector.connect()
        adopt(opened)
        output("Semel \(opened.serverVersion)")
        output("Graph: \(opened.databasePath)")

        if configuration.pushesInitially {
            issue(nil, announcing: true)
        } else {
            refreshLocksIfStale(in: opened)
            watch(sourcesReadOutside(in: opened))
            output(launchLine(mirrored: nil))
        }
        while true {
            let timeout = coalescer.dueAt.map { max(.zero, $0 - clock.now) }
            switch events.next(waitingAtMost: timeout) {
            case .events(let reported):
                coalescer.record(reported, at: clock.now)
            case .timedOut:
                break
            case .ended:
                return
            }
            if let batch = coalescer.takeBatch(at: clock.now) {
                issue(batch)
            }
        }
    }

    /// What is watched, what is excepted, and when a batch goes: the line that shows a
    /// filter excepting the file being edited, and names the base so that two watchers on
    /// one are seen to be. After it, from the initial batch's plan, how many paths the
    /// graph held that the disk no longer has are removed, and how many are kept because
    /// the filter excepts them — the one place a narrowing filter shows what it spared.
    func launchLine(mirrored plan: MirrorPlan?) -> String {
        let watched = filter.roots.map { $0.isEmpty ? "." : $0.string }.joined(separator: ", ")
        var parts = ["Watching \(watched) under \(configuration.base)"]
        if filter.only != [Path(WatchFilter.everything)] {
            parts.append("only \(filter.only.map(\.string).joined(separator: ", "))")
        }
        let excepted = filter.except.map(\.string) + filter.alwaysExcepted.map { "\($0.string)/" }
        parts.append("except \(excepted.joined(separator: ", "))")
        let locked = filter.lockedAndNotWatched
        if !locked.isEmpty {
            parts.append("not watching the locked \(locked.map(\.string).joined(separator: ", ")), "
                         + "which change only with their locks: `semel-swift prepare` vendors them again")
        }
        if let destination = configuration.exportDestination {
            parts.append("exporting into \(destination) after each settle without errors")
        }
        parts.append("a batch after \(Self.spoken(configuration.quietInterval)) of quiet")
        if let plan, plan.removedCount > 0 {
            parts.append("removing \(Self.counted(plan.removedCount, "path")) the disk no longer has")
        }
        if let plan, plan.exceptedCount > 0 {
            parts.append("keeping \(Self.counted(plan.exceptedCount, "path")) the disk no longer has, "
                         + "which the filter excepts")
        }
        return parts.joined(separator: "; ") + "."
    }

    /// `1 path`, `2 paths`.
    static func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    /// `2 s`, or `500 ms` for an interval that is not whole seconds.
    static func spoken(_ interval: Duration) -> String {
        let millisecondsPerSecond: Int64 = 1000
        let (seconds, attoseconds) = interval.components
        let attosecondsPerMillisecond: Int64 = 1_000_000_000_000_000
        let milliseconds = seconds * millisecondsPerSecond + attoseconds / attosecondsPerMillisecond
        guard milliseconds % millisecondsPerSecond == 0 else {
            return "\(milliseconds) ms"
        }
        return "\(milliseconds / millisecondsPerSecond) s"
    }

    // MARK: - One batch

    /// Plans `batch` — or, for nil, a mirror of everything watched — and issues it. A
    /// connection that drops before or while it is issued is reopened, and the batch
    /// issued again with a mirror of everything, since an engine that restarted may have
    /// missed what was pushed, or removed, while it was away. `announcing` is the launch:
    /// the launch line goes out once, with what the first plan removes, before the batch.
    private func issue(_ batch: ChangeBatch?, announcing: Bool = false) {
        var pushesEverything = batch == nil
        var announcing = announcing
        defer {
            if announcing {
                output(launchLine(mirrored: nil))
            }
        }
        while !events.isStopped {
            switch openSession() {
            case .stopped:
                return
            case .reopened:
                pushesEverything = true
                locksAreStale = true
            case .unchanged:
                break
            }
            guard let session else {
                return
            }
            refreshLocksIfStale(in: session)
            // Watched after the plan: at launch it would otherwise mirror them as watched
            // roots, pushed whether or not they changed and removed when the disk lacks
            // them. They are compared as `build` compares them, and a push only adds. Before
            // the launch line, which names them with the folders.
            let outside = pushesEverything ? sourcesReadOutside(in: session) : []
            let commands: [WatchCommand]
            do {
                let planned = try plan(batch ?? ChangeBatch(), mirroringEverything: pushesEverything, session: session)
                commands = planned.commands
                watch(outside)
                if announcing {
                    output(launchLine(mirrored: planned))
                    announcing = false
                }
            } catch {
                guard session.isOpen() else {
                    continue
                }
                outputError("semel-watch: the batch could not be planned: \(error)")
                return
            }
            guard !commands.isEmpty else {
                return
            }
            run(commands, comparing: outside, in: session)
            guard !session.isOpen() else {
                return
            }
        }
    }

    /// Asks the graph which folders below the watched ones are locked (B-146), when the
    /// answer may have moved. A graph that cannot be asked leaves the filter as it was,
    /// and says so: the barrier at `commit` still refuses what a lock forbids.
    private func refreshLocksIfStale(in session: WatchSession) {
        guard locksAreStale else {
            return
        }
        let holdings = InterpreterHoldings(interpreter: session.interpreter)
        do {
            var locked: [Path] = []
            for folder in configuration.folders {
                locked.append(contentsOf: try holdings.lockedFolders(below: folder))
            }
            filter.setLocked(locked)
            locksAreStale = false
        } catch {
            outputError("semel-watch: could not ask the engine which folders are locked: \(error)")
        }
    }

    /// Asks which sources outside the watched folders their formulas read (B-110), as
    /// `build` asks: one the graph held before this watcher started was never followed in,
    /// so nothing else would have it watched. What lies in a watched folder is the
    /// mirror's. What lies in a locked folder is left alone, as a locked folder below the
    /// watched ones is: pushed without its lock, it would have the whole batch refused. A
    /// graph that cannot be asked gives none, and says so.
    private func sourcesReadOutside(in session: WatchSession) -> [SourcesReadOutside] {
        let holdings = InterpreterHoldings(interpreter: session.interpreter)
        var read: [SourcesReadOutside] = []
        do {
            for folder in configuration.folders {
                let name = folder.isEmpty ? "." : folder.string
                let outside = try session.interpreter.sourcesRead(outside: name).filter { source in
                    let path = Path(source.path)
                    return !configuration.folders.contains { path.hasPrefix($0) }
                }
                let unlocked = try outside.filter { try !holdings.liesInLockedFolder($0) }
                if !unlocked.isEmpty {
                    read.append(SourcesReadOutside(folder: name, sources: unlocked))
                }
            }
        } catch {
            if session.isOpen() {
                outputError("semel-watch: could not ask the engine what the formulas read outside the watched folders: \(error)")
            }
        }
        return read
    }

    /// Watches each source in `read` from now on, as one the follow pushed is watched.
    private func watch(_ read: [SourcesReadOutside]) {
        for source in read.flatMap(\.sources) {
            filter.watch(Path(source.path))
        }
    }

    private func plan(_ batch: ChangeBatch, mirroringEverything: Bool, session: WatchSession) throws -> MirrorPlan {
        let planner  = BatchPlanner(filter: filter)
        let holdings = InterpreterHoldings(interpreter: session.interpreter)
        // A lister of its own per plan: it reads each `.semelignore` once, and an edit to
        // one between two batches has to be seen by the second.
        let disk     = injectedDisk ?? ExternalFileSystemLister(rootDirectoryPath: configuration.base)
        guard mirroringEverything else {
            return MirrorPlan(commands: try planner.plan(batch, disk: disk, holdings: holdings),
                              removedCount: 0, exceptedCount: 0)
        }
        return try planner.planMirroring(batch, folders: configuration.folders, disk: disk, holdings: holdings)
    }

    /// One `begin` … `commit` around the batch's removals and pushes, and the sources in
    /// `outside` the disk holds otherwise; the formula's inputs followed as `build` follows
    /// them, then the report and, with `--into`, the export.
    private func run(_ commands: [WatchCommand], comparing outside: [SourcesReadOutside], in session: WatchSession) {
        let interpreter = session.interpreter
        var removals: [String] = []
        var pushes:   [String] = []
        for command in commands {
            switch command {
            case .remove(let path): removals.append(path.string)
            case .push(let path):   pushes.append(path.string)
            }
        }

        // A batch that pushes or removes a lock changes which folders are locked.
        if (removals + pushes).contains(where: { LockedFolder.folder(lockedBy: Path($0)) != nil }) {
            locksAreStale = true
        }

        var followed: [String] = []
        var refused = false
        interpreter.holdingReports {
            interpreter.handleCommand(verb: "begin", arguments: [])
            guard session.isOpen() else {
                return
            }
            if !removals.isEmpty {
                interpreter.handleCommand(verb: "rm", arguments: removals)
            }
            if !pushes.isEmpty {
                interpreter.handleCommand(verb: "push", arguments: pushes)
            }
            // In the batch, as `build` pushes them before its first wait: a settle over a
            // stale machine file would be built once more after it.
            for read in outside {
                interpreter.pushSourcesChangedOnDisk(read.sources, readBy: read.folder)
            }
            let refusedBefore = interpreter.batchesRefused
            interpreter.handleCommand(verb: "commit", arguments: [])
            // The interpreter printed the refusal; the batch is gone whole, and the next
            // quiet interval plans against whatever the disk holds then (B-146).
            refused = interpreter.batchesRefused != refusedBefore
            guard session.isOpen(), !refused else {
                return
            }
            // A formula's input outside the watched folders — a machine file beside the
            // project — is pushed as `build` pushes it, and watched from then on.
            followed = interpreter.followSources(neededBy: followFolder)
        }
        batchesIssued += 1
        for path in followed {
            filter.watch(Path(path))
        }
        guard session.isOpen() else {
            return
        }
        guard !refused else {
            batchesRefused += 1
            outputError("semel-watch: the batch was not committed; nothing was built or exported from it.")
            return
        }
        reportAndExport(in: session)
    }

    /// The folder the follow names a formula from: the first watched one, `.` for the base.
    private var followFolder: String {
        configuration.folders.first.map { $0.isEmpty ? "." : $0.string } ?? "."
    }

    /// The error report when the graph holds errors — this watcher's to print unless the
    /// prompt that started it prints its own, when the summary line is what it says — and,
    /// with `--into`, the export: everything when the graph holds no errors, what has a
    /// value when it does, as `build --into` exports. Decided from the whole graph, as
    /// `build` decides: a failure standing from an earlier settle leaves its products as
    /// short of a value as a new one.
    private func reportAndExport(in session: WatchSession) {
        let interpreter = session.interpreter
        let records:  [ErrorRecord]
        let products: ProductTally?
        do {
            (records, products) = try interpreter.errorReport()
        } catch {
            outputError("semel-watch: could not ask the engine for its errors: \(error)")
            return
        }
        guard records.isEmpty else {
            let style = ErrorReportStyle(verbose: configuration.verbose, colour: interpreter.reportsInColour)
            var export: ExportOutcome?
            if let destination = configuration.exportDestination {
                let folders = configuration.folders.map { $0.isEmpty ? "." : $0.string }
                do {
                    export = try interpreter.exportBeside(records: records, folders: folders, destination: destination,
                                                          exportsWhatHasAValue: true)
                } catch {
                    outputError("semel-watch: the export into \(destination) failed: \(error)")
                }
            }
            // The prompt that started this watcher prints the report of every settle; the
            // summary line is this watcher's own, and says what it exported.
            guard configuration.printsReports || export != nil else {
                return
            }
            interpreter.reportErrors(records, products: products, style: style, export: export,
                                     printsBlocks: configuration.printsReports)
            return
        }
        guard let destination = configuration.exportDestination else {
            return
        }
        for folder in configuration.folders {
            interpreter.handleCommand(verb: "export", arguments: [folder.isEmpty ? "." : folder.string, "--into", destination])
        }
    }

    // MARK: - The connection

    private enum SessionState {
        case unchanged
        case reopened
        case stopped
    }

    /// The session, reopened with a growing pause between attempts when it has dropped —
    /// starting `semelserv` again, through the connector, when none answers.
    private func openSession() -> SessionState {
        if let session, session.isOpen() {
            return .unchanged
        }
        var delay = Duration.milliseconds(250)
        var saidSo = false
        while !events.isStopped {
            do {
                adopt(try connector.connect())
                output("Reconnected to the engine; mirroring everything watched again.")
                return .reopened
            } catch {
                if !saidSo {
                    output("The connection to the engine dropped (\(error)); reconnecting.")
                    saidSo = true
                }
                clock.sleep(for: delay)
                delay = min(delay * 2, Self.longestReconnectDelay)
            }
        }
        return .stopped
    }

    private func adopt(_ opened: WatchSession) {
        opened.interpreter.output = output
        for excepted in filter.alwaysExcepted {
            opened.interpreter.excludeFromPush(excepted.string)
        }
        session = opened
    }
}

/// What the graph holds, asked through the interpreter.
struct InterpreterHoldings: InputHoldings {
    let interpreter: CommandInterpreter

    func holds(_ path: Path) throws -> Bool {
        try interpreter.inputHolds(path.string)
    }

    func holdings(below folder: Path) throws -> [FileWildcardEntry] {
        try interpreter.inputHoldings(below: folder.string)
    }

    /// One listing of the locks below the folder, rather than everything held below it.
    func lockedFolders(below folder: Path) throws -> [Path] {
        try interpreter.inputLocks(below: folder.string).compactMap { LockedFolder.folder(lockedBy: Path($0)) }
    }

    /// Whether `source` is, or lies in, a folder with a lock held beside it: one question
    /// per folder on the way, where a listing of the locks below their common folder could
    /// be a listing of the whole graph. None for a file at the base, a machine file beside
    /// the project.
    func liesInLockedFolder(_ source: ReadSource) throws -> Bool {
        let path = Path(source.path)
        var folder = source.kind == .folder ? path : Path(segments: Array(path.segments.dropLast()))
        while !folder.isEmpty {
            if try holds(LockedFolder.lockPath(of: folder)) {
                return true
            }
            folder = Path(segments: Array(folder.segments.dropLast()))
        }
        return false
    }
}

/// What a watched folder's formulas read outside the watched folders: what a mirror
/// compares with the disk, beside the folders' own pushes (B-110).
struct SourcesReadOutside {
    /// The watched folder, as `build` names it: `.` for the base.
    let folder: String
    let sources: [ReadSource]
}
