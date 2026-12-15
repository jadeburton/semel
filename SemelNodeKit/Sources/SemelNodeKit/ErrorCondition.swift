// ErrorCondition.swift
// SemelNodeKit
//
// Every condition of the engine and its nodes that reaches an error report, as a value.
//
// A node that cannot produce says why with one of these, and the client renders the
// sentence; nothing that crosses a port is a sentence the engine composed. Each case
// carries the values its sentence needs and no more, so two runs of the same failing
// inputs publish the same document, and a client can act on a value — a path to push, a
// key to set — without taking text apart.
//
// A new condition is a new case. The client's renderer switches over every case without a
// `default`, so a case nobody renders does not compile.

import Foundation

/// An error that names its condition, so the engine publishes it as a typed document
/// rather than as its description.
///
/// The typed errors inside the engine and the toolchains — `NodeError`, the applier's,
/// the converters' — conform where they are declared; each maps to the condition a report
/// shows for it.
public protocol ErrorConditionConvertible: Error {
    var errorCondition: ErrorCondition { get }
}

public enum ErrorCondition: Codable, Hashable, Sendable, Error, ErrorConditionConvertible {

    // MARK: - Tools

    /// A tool that failed and printed nothing on either stream: the one case in which its
    /// exit status is information.
    case toolExitedSilently(tool: String, status: Int32)
    /// A tool that exited cleanly and did not write what it was asked for, by the paths
    /// relative to its sandbox.
    case toolWroteNothing(tool: String, status: Int32, paths: [String])
    /// A node's settings name a tool this machine does not have. `namespace` is the
    /// settings' — `clang.compiler`; `available` every tool of the name that is installed;
    /// `writer` what rewrites the machine file the setting most likely came from, written
    /// before the toolchain changed (B-109).
    case toolNotInstalled(requested: ToolIdentity, available: [ToolIdentity], namespace: String,
                          writer: MachineFileCommand?)
    /// A tool path in the settings with nothing there.
    case toolNotFound(path: String)
    /// A tool path in the settings with a file there that cannot be run.
    case toolNotExecutable(path: String)
    /// An input could not be laid in the tool's sandbox: the file, and what the file
    /// system said.
    case toolInputNotWritten(file: String, reason: String)
    /// An output the tool was expected to write could not be read back.
    case toolOutputNotRead(file: String)
    /// An output that names the sandbox the tool ran in where the node cannot name what is
    /// there instead: a value that would differ from one run to the next.
    case toolOutputNamesItsSandbox(tool: String, file: String)
    /// The tool's process could not be started: what the system said.
    case toolLaunchFailed(reason: String)
    /// A tool that wrote different outputs for one input on two runs, past what the node
    /// puts in canonical form: the file that differed (B-154). The input is what is
    /// ambiguous, and no build of it can be deterministic.
    case toolOutputVaries(tool: String, path: String)
    /// A file a tool node was handed that its tool does not take — a lexer generator handed
    /// something other than a lexer description — with the extensions it takes.
    case sourceNotTaken(path: String, tool: String, takes: [String])

    // MARK: - Settings

    /// Settings a node needs that its configuration does not hold, split by whose they
    /// are: the project's choices, and the machine's facts that a toolchain's own command
    /// writes (B-109). Keys fully qualified, sorted. `writer` is the command the namespace's
    /// toolchain registered for the machine file, when it registered one.
    case settingsMissing(project: [String], machine: [String], writer: MachineFileCommand?)
    /// A setting whose value is not one the node takes.
    case settingNotAccepted(key: String, value: String, accepted: [String])
    /// A setting that holds a list, as JSON, and whose value is not one.
    case settingNotAList(key: String, value: String)
    /// An SDK the settings name that this machine does not have; `key` names it.
    case sdkNotFound(sdk: String, key: String)
    /// An SDK version the settings declare that is not this machine's: `found` is what the
    /// machine has, nil when it has no such SDK at all. A declared version without a build
    /// number is never a match, since the build number is part of what is declared.
    case sdkVersionDiffers(sdk: String, declared: String, found: String?)
    /// A setting only one value of which is built with: `CodeSigner` signs ad hoc.
    case settingNotSupported(key: String, value: String, supported: String)

    // MARK: - Sources

    /// A source the formula names and nobody has pushed. `path` in the input file system,
    /// `input:/…`; a folder is the whole tree the formula asked for.
    case notPushed(path: String, isFolder: Bool)
    /// A source pushed and then removed, which something still reads.
    case removed(path: String?, isFolder: Bool)
    /// The machine's configuration, `semel.machine.config` in the input file system,
    /// pushed and then removed while something still reads it (B-109). Its own case rather
    /// than `removed`: the file is the machine's half of every formula's settings that read
    /// it, so the graph built from it has no value, and what brings it back is the command
    /// that writes it, which the document's remedy names, not a push of a file someone
    /// keeps.
    case machineFileRemoved(path: String)
    /// A node that carries an input's failure and whose cause is no longer in the graph,
    /// so it stands in for it.
    case inputInError
    /// An error port whose document cannot be read back from the object store.
    case documentUnreadable(hash: String)

    // MARK: - Types and the graph

    /// A node row of a kind this server does not link (B-130).
    case unlinkedKind(kind: UInt)
    /// A spec or a formula names a type no plugin registers.
    case unknownTypeName(name: String)
    /// A type's required input port with nothing wired to it.
    case requiredPortUnwired(type: String?, port: String)
    /// A port that takes one wire, with several wired to it, by name, sorted (B-141).
    case severalWiresOnOneWirePort(type: String?, port: String, wires: [String])
    /// A formula or a node reads a port its type does not declare.
    case portNotDeclared(type: String?, port: String)
    /// A node holding no row for an output port its type declares: a damaged graph.
    case outputPortMissing(nodeID: Int64, port: String)
    /// A node whose row lacks a property its type is always created with.
    case nodePropertyMissing(kind: UInt, nodeID: Int64?, property: String)
    /// A node given no value for a property it needs: `XcodeProjectConverter` without a
    /// `path`. `alternatives` names the other ways to give it what it needs, if any.
    case propertyMissing(type: String, property: String, alternatives: [String])
    /// A node given both or neither of two properties it takes exactly one of.
    case propertiesExclusive(type: String, properties: [String])
    /// A property whose value is not of the form the node reads.
    case propertyNotOfForm(type: String, property: String, form: ValueForm)
    /// A wire whose value is not of the form the port reads.
    case inputNotOfForm(port: String, wire: String, form: ValueForm)
    /// A wire whose value names nothing in the object store.
    case inputHasNoContent(port: String, wire: String)
    /// A source node asked to process, which nothing schedules in a working graph.
    case sourceCannotProcess(type: String)
    /// A node that cannot be processed at all.
    case processNotSupported(type: String?)
    /// A node type that takes no properties, given some.
    case cannotHaveProperties
    /// A node whose outputs are still wired, asked to be deleted.
    case cannotDeleteNodeWithOutputs
    /// No node where one was asked for.
    case nodeNotFound
    /// Two children of one folder under one name.
    case nameCollision(path: String, existingKind: UInt)
    /// A graph whose shape is not its spec's.
    case graphSpecBadIntegrity(found: String, expected: String, log: String)
    /// A spec whose source names no output port to take a value from.
    case wireWithoutOutputPort(wire: String?, type: String)
    /// A spec table that files a row under an identity its row does not give it.
    case identityMismatch(type: String, filedUnder: String, computed: String)
    /// A wire asked for under an empty name.
    case emptyWireName
    /// A spec table naming a node it holds no row for.
    case specTableMissingRow(identity: String)
    /// A spec table with a node among its own sources.
    case specTableCycle(identity: String)
    /// A demand naming the source of the demander's own wire (#276) where the demander has
    /// no such wire: its type, the static port and the wire the demand names.
    case ownWireNotWired(type: String, port: String, wire: String)
    /// A tree naming the source of a demander's own wire used outside a demand — applied
    /// on its own, hashed, or encoded — where there is no demander to say what that is.
    case ownWireSourceOutsideDemand
    /// A spec text that cannot be read back: what was met, and where.
    case specUnreadable(found: String?, context: String)
    /// A wire name an input port already holds, for a different source.
    case duplicateWireName(name: String)
    /// A wire that could not be disconnected.
    case wireNotDisconnected
    /// A wire that would make the graph circular.
    case circularWiring(fromNodeID: Int64, toNodeID: Int64)
    /// A static port wired after its node was made (B-115).
    case staticPortWiredAfterCreation(type: String, port: String)
    /// A node whose demands change what it reads and whose reading changes its demands
    /// back, stopped by the engine (B-133): its type, the wires it connected or let go of
    /// over inputs it had already answered that way, by name, sorted, and how many times
    /// it had by then.
    case demandsDoNotConverge(type: String, wires: [String], times: Int)
    /// A source with no identity, so nothing wired from it can compute its own.
    case sourceWithoutIdentity(nodeID: Int64)
    /// A node that has not been saved, asked for its id.
    case nodeNotPersisted(kind: UInt, name: String?)
    /// A node that has no name, asked for it.
    case nodeHasNoName(kind: UInt?, nodeID: Int64?)
    /// A path in the input or output file system with no folder at it.
    case noSuchFolder(path: String)
    /// A folder child of a kind no file system listing knows.
    case unexpectedNodeKind(kind: UInt)
    /// A folder that cannot be deleted because something below it must stay.
    case folderNotDeletable(path: String?)
    /// A decoded value whose type is not the one asked for.
    case unexpectedValueType
    /// A kind registered to something that is not serialisable, or not a node.
    case kindNotSerializable(kind: UInt)
    case kindNotANode(kind: UInt)
    /// Two types claiming one kind.
    case duplicateKind(kind: UInt, existing: String, duplicate: String)

    // MARK: - Values

    /// A stored object whose bytes are not the ones it is filed under; deleting the file
    /// makes it rebuild.
    case objectCorrupted(path: String, expected: String, found: String)
    /// A value on a port that is not of the form the reader takes: a folder manifest on a
    /// port that carries one, keyed by the wire.
    case valueUnreadable(form: ValueForm, port: String?, wire: String)
    /// A subtree manifest naming a subfolder's that cannot be read.
    case subtreeUnreadable(folder: String, hash: String)
    /// A folder on disk that cannot be read to fold its root.
    case folderUnreadable(path: String, reason: String)
    /// Two trees that hold different things at one path, by the wires they came from.
    case treeCollision(path: String, first: String, second: String)
    /// A tree holding no entry at a name a product reads from it.
    case treeHasNoEntry(name: String, entries: [String])

    // MARK: - Formulas and products

    /// A formula that cannot be read, where it is known: line and column, 1-based, with
    /// the line's text.
    case formulaInvalid(path: String?, problem: FormulaProblem, line: Int?, column: Int?, lineText: String?)
    /// Two products of one formula at one path.
    case twoProductsAtOnePath(path: String)
    /// A product path that names no file system, or nothing at all.
    case productPathInvalid(path: String, root: String?)
    /// A formula's `include` no plugin answers, two claim, or the one claiming it refuses.
    case includeUnanswered(name: String, installed: [String])
    case includeClaimedTwice(name: String, plugins: [String])
    case includeRefused(name: String, plugin: String, reason: IncludeRefusal)

    // MARK: - Inputs a node asked for

    /// Inputs a node demanded that have no value: the converter's packages, the folders a
    /// target may be in, the include files a preprocessor resolves. A node publishes this
    /// while its demands are on their way; it is a report's only when they never arrive.
    case inputsWithoutValue(kind: AwaitedInput, paths: [String])
    /// A compile with no source to compile.
    case noSources

    // MARK: - Swift packages

    /// A package's manifest whose JSON cannot be read: what the decoder said.
    case manifestUnreadable(path: String?, reason: String)
    /// A package a dependency graph names that is not in the input file system: where it
    /// was expected, and where it comes from, or nil for a local path dependency. Nothing is
    /// fetched: a dependency is pushed like any other source.
    case packageNotPresent(path: String, origin: PackageOrigin?)
    /// A target that declares no path and is in none of SwiftPM's predefined folders.
    case targetFolderMissing(package: String, packageFolder: String, target: String)
    /// A vendored package whose pushed tree is not the one its lock records.
    case lockMismatch(folder: String, lock: LockFacts, expected: String, found: String, leftOut: [LeftOutEntry])
    /// A lock taken under another fold than this Semel's, so its root cannot be compared.
    case lockFoldChanged(folder: String, lock: LockFacts, lockFold: String, currentFold: String)
    /// A lock whose text is not a lock.
    case lockUnreadable(folder: String, lockPath: String, problem: LockProblem)
    /// A batch that changes a locked folder without a lock it matches, refused at `commit`
    /// (B-146): the folder and its lock, relative to `input:`; what the lock records; the
    /// root the batch would leave, nil where it removes the folder; and the paths of the
    /// batch inside the folder, as many as the rejection carries, with the count of those it
    /// left out in `pathsNotListed`; and what the folder the batch would leave holds by
    /// name against the tree the lock records (B-164).
    case batchRejected(folder: String, lock: String, expected: LockExpectation, found: String?, paths: [String],
                       pathsNotListed: Int, listing: LockListing)
    /// A binary target a product reaches whose artifact is not an `.xcframework` that is
    /// there (B-77, B-133).
    case binaryTargetNotBuilt(target: UnbuiltBinaryTarget)
    /// A target whose only sources are what its build-tool plugins would make, and no
    /// plugin is run (B-77). `package` is nil for an Xcode project's target.
    case sourcesOnlyFromPlugins(package: String?, target: String, plugins: [String])
    /// A package macro a product reaches, in a build for a platform other than the Mac that
    /// builds it (B-80). The compiler runs a macro, so its executable and the swift-syntax
    /// it links are compiled for the host, beside the target's own build for the platform;
    /// that second build is not made. `platform` is SwiftPM's name for the platform being
    /// built, nil for an SDK it has no name for.
    case macroForAnotherPlatform(package: String, target: String, platform: String?)

    // MARK: - Xcode projects

    case notAProject
    case projectNotPushed(path: String)
    case projectHasNoContent(path: String)
    case noSuchTarget(name: String)
    case targetHasNoSources(name: String)
    case noSuchConfiguration(name: String, available: [String])
    /// Listed sources the converter does not compile: Objective-C, C, Metal.
    case unsupportedSources(target: String, files: [String])
    case noApplicationTarget
    case noApplicationForSDK(sdk: String, applications: [String])
    case severalApplicationsForSDK(sdk: String, applications: [String])
    case noSuchApplication(name: String, applications: [String])
    /// An application linking local package products, in a project that has no package
    /// where the converter looks: no package folder declared, and none directly in a
    /// synchronized folder.
    case localPackagesNotFound(application: String, products: [String], synchronizedFolders: [String])
    case xcconfigIncludeCycle(chain: [String])
    /// xcconfig files that are not there, and the settings they would define, which are
    /// undefined.
    case xcconfigMissing(paths: [String], undefined: [String])
    /// An Info.plist whose values name build settings nothing defines.
    case undefinedPlistVariables(names: [String])

    // MARK: - Apple resources

    /// A document `IBToolCompiler` does not compile, with the extensions it does.
    case notAnInterfaceBuilderDocument(path: String, compiles: [String])
    /// A bundle wire's key that is not one folder's name.
    case bundleWireKeyInvalid(key: String)
    /// An `.xcframework` with no slice for the build, or one that cannot be linked here.
    case xcframeworkUnusable(path: String, problem: XCFrameworkProblem)
    /// actool's `Assets.car` that cannot be put in canonical form, or whose canonical form
    /// does not read as the file actool wrote (B-89).
    case assetCatalogNotCanonical(problem: AssetCatalogProblem)
    /// Catalogs actool compiled differently each time, past canonical form, so that no
    /// rendition-by-rendition agreement of two compiles was reached in `compiles`
    /// (B-89): every catalog compiled together, by its full path, sorted, and the first
    /// thing that differed.
    case assetCatalogVaries(catalogs: [String], compiles: Int, variance: AssetCatalogVariance)
    /// A nib ibtool wrote that cannot be put in canonical form, or whose canonical form does
    /// not read as ibtool's did (B-154): the file, in the compiled document's tree.
    case nibNotCanonical(file: String, problem: NibProblem)

    // MARK: - Rust

    /// A file wired to a node that lays a folder out, from outside that folder: a crate's
    /// file keyed by a path not below the crate (B-172).
    case wireOutsideFolder(port: String, wire: String, folder: String)
    /// A build for an Apple target triple that no Rust target compiles for.
    case noRustTarget(appleTarget: String)

    // MARK: - Everything else

    /// An error of a type that names no condition: its type and its own description. The
    /// last resort, for an error from outside Semel — a Foundation error a node let through.
    case unclassified(type: String, description: String)

    public var errorCondition: ErrorCondition {
        self
    }

    /// The remedy the condition states by itself, when there is one to state as a fact:
    /// the command that re-locks, the type to register. A node that knows a better one
    /// passes it to the document.
    public var impliedRemedy: ErrorDocument.Remedy? {
        switch self {
        case .lockMismatch(let folder, _, _, _, _),
             .lockFoldChanged(let folder, _, _, _),
             .lockUnreadable(let folder, _, _),
             .batchRejected(let folder, _, _, _, _, _, _):
            return .relock(package: Path(folder).lastComponent ?? folder)
        case .unlinkedKind(let kind):
            return .register(kind: kind)
        case .unknownTypeName(let name):
            return .registerType(name: name)
        case .targetFolderMissing(_, _, let target):
            return .missingFolder(tried: Self.predefinedTargetFolders.map { "\($0)/\(target)" })
        case .packageNotPresent(_, let origin):
            return origin == nil ? nil : .vendor
        case .settingsMissing(let project, let machine, let writer):
            if !machine.isEmpty, let writer {
                return .writeMachineFile(commands: [writer])
            }
            return project.isEmpty ? nil : .setting(keys: project)
        case .toolNotInstalled(_, _, _, let writer?):
            return .writeMachineFile(commands: [writer])
        case .settingNotAccepted(let key, _, _),
             .settingNotAList(let key, _),
             .sdkNotFound(_, let key),
             .settingNotSupported(let key, _, _):
            return .setting(keys: [key])
        case .objectCorrupted(let path, _, _):
            return .delete(path: path)
        case .binaryTargetNotBuilt(let target):
            // What is downloaded or zipped is put in place by `prepare`; an artifact the
            // manifest names by path is the package's own, and nothing vendors it.
            guard case .missing = target.location else {
                return nil
            }
            switch target.artifact {
            case .remote, .zip: return .vendor
            case .local:        return nil
            }
        default:
            return nil
        }
    }

    /// SwiftPM's predefined source folders, in the order it tries them: what a missing
    /// target folder's remedy names.
    public static let predefinedTargetFolders = ["Sources", "Source", "src", "srcs"]
}

// MARK: - The values the conditions carry

/// A tool as a configuration names it, without the fingerprint a configuration cannot
/// state.
public struct ToolIdentity: Codable, Hashable, Sendable {
    public let name:         String
    public let version:      String
    public let platform:     String
    public let architecture: String

    public init(name: String, version: String, platform: String, architecture: String) {
        self.name         = name
        self.version      = version
        self.platform     = platform
        self.architecture = architecture
    }
}

/// The form a value was expected to have.
public enum ValueForm: String, Codable, Hashable, Sendable {
    case jsonDictionary
    case jsonStringDictionary
    case jsonStringList
    case propertyListDictionary
    case folderManifest
    case folderSubtreeManifest
    case treeManifest
    case lock
}

/// What a node is waiting for, by kind: the noun a report puts before the paths.
public enum AwaitedInput: String, Codable, Hashable, Sendable {
    /// A package folder and its manifest, for a converter named by `path`.
    case packageFolderAndManifest
    /// The folders a target that names no path may be in (B-143).
    case targetFolderCandidates
    case targetFolders
    case binaryArtifactFolders
    /// The settings whose `sdk` decides a platform condition.
    case platformSettings
    /// The settings whose `explicitModules` decides what an Objective-C compile is given
    /// (#276).
    case moduleSettings
    case locks
    case headerFolders
    case includeFiles
    /// The `Package@swift-<version>.swift` files beside a package's `Package.swift`, which
    /// its reader lays beside it (B-80).
    case versionSpecificManifests
    /// The scan of a source's clang modules, which the preprocessor asks for once its
    /// headers are in (#276).
    case moduleScan
    /// The precompiled modules a source imports, built from its scan (#276).
    case precompiledModules
}

/// Where a vendored package comes from.
public enum PackageOrigin: Codable, Hashable, Sendable {
    /// A git repository, by its URL, or by its name when the manifest gives none.
    case repository(location: String)
    /// A package registry's package, by its identity: `mona.LinkedList`.
    case registry(identity: String)
}

/// What a lock records about where its package came from, and where it is.
public struct LockFacts: Codable, Hashable, Sendable {
    public let lockPath: String
    public let version:  String?
    public let origin:   String?

    public init(lockPath: String, version: String?, origin: String?) {
        self.lockPath = lockPath
        self.version  = version
        self.origin   = origin
    }
}

/// Why a lock's text is not a lock, by the line that says so.
public enum LockProblem: Codable, Hashable, Sendable {
    case unknownKey(key: String, line: Int, keys: [String])
    case repeatedKey(key: String, line: Int)
    case emptyValue(key: String, line: Int)
    case missingKey(key: String)
    case unknownContentScheme(value: String, scheme: String)
    case malformedArtifact(item: String)
    /// A `hidden` path that is not a dot-named file in no dot-named folder, or is said twice.
    case malformedHiddenFile(path: String, line: Int)
}

/// What a lock in `input:` says about its folder, as far as the lock barrier could read it.
public enum LockExpectation: Codable, Hashable, Sendable {
    /// The lock records this content root, under this Semel's fold.
    case contentRoot(String)
    /// The lock was folded under another format, `fold`, so its root cannot be compared:
    /// the folder may hold exactly what was vendored.
    case otherFold(fold: String, contentRoot: String)
    /// The lock's text is not a lock.
    case unreadable(problem: LockProblem)
}

/// What a locked folder the barrier refused holds by name, against the tree its lock
/// records (B-164). Two roots say that a folder differs from its lock and not where; a push
/// that matched every file but one dot-less `LICENSE` left two hashes and no way to see the
/// one name missing.
public enum LockListing: Codable, Hashable, Sendable {
    /// The names on one side only, relative to `input:`, a folder with a trailing `/` and
    /// nothing below it listed: `notPushed` are in the lock's tree and not in the folder
    /// the batch would leave, `notInTheLock` the other way round. Each list is a sample, and
    /// its `NotListed` counts the names a bounded reply leaves out. A file whose bytes
    /// differ is on neither: the batch's `paths` name it.
    case compared(notPushed: [String], notPushedNotListed: Int, notInTheLock: [String], notInTheLockNotListed: Int)
    /// The engine holds no copy of the tree the lock records: the lock's root is a hash
    /// `prepare` took of the disk, and the documents under it are in the engine's store
    /// only once it has folded that tree itself, so a folder never pushed as its lock
    /// describes it cannot be compared name by name.
    case lockTreeNotHeld
    /// The lock records no root this Semel's fold can read: it is not a lock, or it was
    /// folded under another format. `expected` says which.
    case notComparable

    /// The same listing carrying at most `limit` names on each list, the rest counted.
    public func bounded(to limit: Int) -> LockListing {
        guard case .compared(let notPushed, let notPushedNotListed, let notInTheLock, let notInTheLockNotListed) = self else {
            return self
        }
        return .compared(notPushed:             Array(notPushed.prefix(limit)),
                         notPushedNotListed:    notPushedNotListed + max(notPushed.count - limit, 0),
                         notInTheLock:          Array(notInTheLock.prefix(limit)),
                         notInTheLockNotListed: notInTheLockNotListed + max(notInTheLock.count - limit, 0))
    }
}

/// A binary target that is not built, and why.
public struct UnbuiltBinaryTarget: Codable, Hashable, Sendable {
    public enum Artifact: Codable, Hashable, Sendable {
        case remote(url: String)
        case zip(path: String)
        case local(path: String)
    }

    public enum Location: Codable, Hashable, Sendable {
        /// Nothing is at the folder where the artifact should be.
        case missing(folder: String)
        /// Something is there and it is not an `.xcframework`: what the folder holds.
        case notAnXCFramework(path: String, contents: [String])
    }

    public let package:       String
    public let packageFolder: String
    public let target:        String
    public let artifact:      Artifact
    public let location:      Location
    /// The products of the converted package that reach it, sorted.
    public let products:      [String]

    public init(package: String, packageFolder: String, target: String, artifact: Artifact, location: Location,
                products: [String]) {
        self.package       = package
        self.packageFolder = packageFolder
        self.target        = target
        self.artifact      = artifact
        self.location      = location
        self.products      = products
    }
}

/// Why a formula cannot be read: the parser's cases, with what each names.
public enum FormulaProblem: Codable, Hashable, Sendable {
    case unexpectedToken(token: String, expected: String)
    case unexpectedCharacter(character: String, context: String)
    case unterminatedString(context: String)
    case unterminatedPath(context: String)
    case undefinedIdentifier(name: String)
    case typeMismatch(expected: String, found: String, context: String)
    case wrongArgumentCount(function: String, expected: Int, found: Int)
    case positionalArgument(type: String)
    case pathEscapesBase(path: String)
    case pathEscapesRoot(path: String)
    case forEachWithoutItems
    case forEachExceptLeavesNothing(variable: String, removed: [String])
    case duplicateDefinition(kind: String, name: String)
    case unboundParameter(function: String, parameter: String)
    case namespaceOutsidePrelude(namespace: String)
    case productInPrelude(namespace: String, product: String)
    case preludeNotIncluded(namespace: String, callee: String, scope: String?)
}

/// Why a plugin will not provide an include it claims.
public enum IncludeRefusal: Codable, Hashable, Sendable {
    /// The tool the prelude is for is not installed here.
    case toolNotInstalled(tool: String)
    /// The language version or feature the include names is not one the installed tool
    /// supports.
    case notSupported(feature: String)
}

/// Why an `.xcframework` gives a build nothing to link.
public enum XCFrameworkProblem: Codable, Hashable, Sendable {
    case infoPlistUnreadable
    case noSliceForSDK(sdk: String)
    case noSliceForPlatform(platform: String, available: [String])
    case noSliceForArchitecture(architecture: String, slice: String, architectures: [String])
    case unsupportedLibrary(path: String)
    case noFrameworkBinary(paths: [String])
    case frameworkBinaryUnrecognised(path: String, reason: BinaryProblem)
}

/// Why a framework's binary is neither a dynamic library nor an archive.
public enum BinaryProblem: Codable, Hashable, Sendable {
    case unreadable
    case unknownMagic(bytes: String)
    case machOFileType(fileType: UInt32)
    case mixedSlices
}

/// Why actool's `Assets.car` is not published (B-89).
/// Why a nib has no canonical form (B-154).
public enum NibProblem: Error, Codable, Hashable, Sendable {
    /// Not a NIBArchive, or shorter than its header.
    case notANibArchive
    /// A table runs past the end of the file, at this offset.
    case truncated(offset: Int)
    /// A value of a type the format does not have, at this offset.
    case unknownValueType(type: Int, offset: Int)
    /// An index into a table past its end.
    case indexOutOfRange
    /// The canonical archive read back does not say what ibtool's did, at this object of
    /// ibtool's (-1 for the archive as a whole).
    case readBackDiffers(object: Int)
    /// A storyboard's `Info.plist` that does not read as the index of its scenes.
    case storyboardIndexUnreadable
}

public enum AssetCatalogProblem: Codable, Hashable, Sendable {
    /// Which of the two catalogs `assetutil` was reading.
    public enum Copy: String, Codable, Hashable, Sendable {
        case actools
        case canonical
    }

    case unreadableByAssetutil(copy: Copy, output: String)
    case printedNoCatalog(copy: Copy, output: String)
    case entryCountDiffers(actools: Int, canonical: Int)
    case entriesDiffer(differences: [String])
    case notABOMStore(problem: BOMProblem)
    case missingVariable(name: String)
    case unknownIconFacetPart(facet: String, part: UInt16)
    case generatedNameRemains(offset: Int, text: String)
    case roundTripDiffers(variable: String)
}

/// What differed between compiles of one input that actool could not be brought to agree
/// on, the first thing first: a file beside `Assets.car`, the shape of the catalog, or one
/// rendition.
public enum AssetCatalogVariance: Codable, Hashable, Sendable {
    /// A file actool wrote other than `Assets.car` — an icon image, the partial Info.plist —
    /// by its path among actool's outputs.
    case file(path: String)
    /// Compiles that held different numbers of renditions: each number, sorted.
    case renditionCounts(counts: [Int])
    /// A part of `Assets.car` other than a rendition, by the name of its BOM variable.
    case variable(name: String)
    /// A rendition no two compiles drew alike, as `assetutil` reports it; the fields of its
    /// report that differed, sorted, each with the values the compiles gave it; and, for an
    /// atlas packed from several images, those of them actool drew from a vector, which is
    /// where the drawing varies.
    case rendition(rendition: AssetCatalogRendition, fields: [AssetCatalogFieldValues], packedFromVectors: [String])
}

/// A field of `assetutil`'s report on a rendition that compiles gave different values, and
/// those values: what a rendition that never repeats changes, so the next step can be
/// decided from the failure itself, on whichever Xcode it happened.
public struct AssetCatalogFieldValues: Codable, Hashable, Sendable {
    /// `RenditionName`, `SHA1Digest`, `SizeOnDisk`.
    public let field: String
    /// Each value the compiles gave the field, in the order they first gave it.
    public let givenValues: [AssetCatalogFieldValue]

    public init(field: String, givenValues: [AssetCatalogFieldValue]) {
        self.field       = field
        self.givenValues = givenValues
    }
}

/// One value of a field and how many compiles gave it.
public struct AssetCatalogFieldValue: Codable, Hashable, Sendable {
    /// As `assetutil` prints it, its whitespace run together; nil where a compile's report
    /// has no such field.
    public let value: String?
    public let compiles: Int

    public init(value: String?, compiles: Int) {
        self.value    = value
        self.compiles = compiles
    }
}

/// A rendition of a compiled catalog as `assetutil --info` names it.
public struct AssetCatalogRendition: Codable, Hashable, Sendable {
    /// The asset's name: `Name`.
    public let name: String
    /// The file the rendition was made from, or the packed atlas's own name: `RenditionName`.
    public let renditionName: String?
    /// `AssetType`: `Image`, `PackedImage`, `Vector`, `Color`.
    public let assetType: String?
    public let scale: Int?
    public let idiom: String?
    public let appearance: String?

    public init(name: String, renditionName: String?, assetType: String?, scale: Int?, idiom: String?, appearance: String?) {
        self.name           = name
        self.renditionName  = renditionName
        self.assetType      = assetType
        self.scale          = scale
        self.idiom          = idiom
        self.appearance     = appearance
    }
}

/// Why a file is not a BOM store an `Assets.car` is read as.
public enum BOMProblem: Codable, Hashable, Sendable {
    case notABOMStore
    case unsupportedVersion(version: UInt32)
    case truncated(what: String)
    case blockOutOfRange(index: UInt32)
    case emptyBlockReferenced(index: UInt32, referrer: String)
    case unreachableBlocks(indices: [UInt32])
    case treeCycle(variable: String, node: UInt32)
    case unknownKeyForm(variable: String, form: UInt8)
}
