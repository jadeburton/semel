//
//  PushIgnoreOnDiskTests.swift
//  SemelNodeKitTests
//
//  `.semelignore` on disk: a walk of the tree leaves out what it names as though it were
//  not there, lists the file itself, and agrees with the fold `prepare` records — inside a
//  locked folder, through links, and when a file does not read.
//

@testable import SemelNodeKit
import XCTest

final class PushIgnoreOnDiskTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-push-ignore-tests/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func write(_ relativePath: String, _ content: String) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o644)
    }

    private func delete(_ relativePath: String) throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent(relativePath))
    }

    private func link(_ relativePath: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(relativePath).path,
                                                   withDestinationPath: target)
    }

    private func pushed(_ folder: String) -> [String] {
        FolderOnDisk.read(Path(folder), under: root.path).entriesToPush.map(\.path.string)
    }

    /// An app whose release builds keep their symbol maps beside the sources.
    private func appWithMappings() throws {
        try write("app/android/src/Main.kt", "fun main() {}")
        try write("app/android/mappings/41/mapping.txt", "a large symbol map")
        try write("app/android/mappings/42/mapping.txt", "another large symbol map")
    }

    // MARK: - The walk

    /// What a `.semelignore` names is not walked, the file itself is, and the walk says
    /// what it left out, a folder by its own path.
    func test_theWalkLeavesOutWhatTheFileNamesAndPushesTheFile() throws {
        try appWithMappings()
        try write("app/android/.semelignore", "# release symbol maps\n/mappings/\n")

        let onDisk = FolderOnDisk.read(Path("app"), under: root.path)

        XCTAssertEqual(onDisk.entriesToPush.map(\.path.string), ["app/android/.semelignore", "app/android/src/Main.kt"])
        XCTAssertEqual(onDisk.leftOut, [Path("app/android/mappings")])
        XCTAssertNil(onDisk.ignoreFileProblem)
    }

    /// The root of a tree with paths left out is the root of the same tree without them
    /// and with the file: what the engine folds once a push has sent what the walk found.
    func test_theRootIsTheTreesAsThoughWhatIsLeftOutWereNotThere() throws {
        try appWithMappings()
        try write("app/android/.semelignore", "mapping.txt\n")
        let ignoring = FolderOnDisk.read(Path("app"), under: root.path).contentRoot

        try delete("app/android/mappings")
        let without = FolderOnDisk.read(Path("app"), under: root.path).contentRoot

        XCTAssertNotNil(ignoring)
        XCTAssertEqual(ignoring, without, "a folder holding only what is left out is not pushed either")
    }

    /// A folder that is left out is never entered: a `.semelignore` below it is not read,
    /// so one that would not read is no error.
    func test_aFolderLeftOutIsNotEntered() throws {
        try appWithMappings()
        try write("app/android/.semelignore", "mappings/\n")
        try write("app/android/mappings/.semelignore", "!not read\n")

        let onDisk = FolderOnDisk.read(Path("app"), under: root.path)

        XCTAssertNil(onDisk.ignoreFileProblem)
        XCTAssertNotNil(onDisk.contentRoot)
    }

    /// The files above the folder a push is asked for count, as they do for a push of the
    /// whole tree: the rules are the tree's, whatever part of it is pushed.
    func test_aFileAboveTheFolderPushedCounts() throws {
        try appWithMappings()
        try write(".semelignore", "app/android/mappings/\n")

        XCTAssertEqual(pushed("app/android"), ["app/android/src/Main.kt"])
        XCTAssertEqual(pushed("app"), ["app/android/src/Main.kt"])
    }

    /// A wildcard's match over the disk leaves out the same paths, and finds the file.
    func test_aWildcardMatchesWhatTheWalkWalks() throws {
        try appWithMappings()
        try write("app/android/.semelignore", "mappings/\n")
        let matcher = FileWildcardMatcher(input: ExternalFileSystemLister(rootDirectoryPath: root.path))

        let matched = try matcher.findAllMatching(pathOrWildcard: "app/**/*").filter { $0.kind == .file }.map(\.path.string)

        XCTAssertEqual(matched, pushed("app"))
        XCTAssertTrue(try matcher.findAllMatching(pathOrWildcard: "app/android/mappings/41/mapping.txt").isEmpty,
                      "a path below a folder left out is not there")
    }

    /// The lister says which pattern leaves a path out, below a folder that is left out too.
    func test_theListerSaysWhichLineLeavesAPathOut() throws {
        try appWithMappings()
        try write("app/android/.semelignore", "# maps\nmappings/\n")
        let lister = ExternalFileSystemLister(rootDirectoryPath: root.path)

        let match = try XCTUnwrap(try lister.leftOut(Path("app/android/mappings/41/mapping.txt"), isFolder: false))

        XCTAssertEqual(match.file, Path("app/android/.semelignore"))
        XCTAssertEqual(match.pattern.line, 2)
        XCTAssertEqual(match.description, "app/android/.semelignore line 2: mappings/")
        XCTAssertNil(try lister.leftOut(Path("app/android/src/Main.kt"), isFolder: false))
    }

    /// A dot-named file the server holds is walked when the disk has it, unless a pattern
    /// names it: then it is left out, and said to be, as any path is.
    func test_aDotNamedFileTheServerHoldsIsLeftOutWhenNamed() throws {
        try write("app/.env", "SECRET=1")
        try write("app/main.c", "int main;")
        try write("app/.semelignore", ".env\n")

        let onDisk = FolderOnDisk.read(Path("app"), under: root.path, hiddenFiles: ["app": [".env", ".semelignore"]])

        XCTAssertEqual(onDisk.entriesToPush.map(\.path.string), ["app/.semelignore", "app/main.c"],
                       "the file is walked once, though the server holds it")
        XCTAssertEqual(onDisk.leftOut, [Path("app/.env")])
    }

    // MARK: - A file that does not read

    /// A line outside the syntax stops the walk from saying what a push would send: no
    /// root, and the problem named, for the push to refuse with. The fold `prepare` takes
    /// throws it.
    func test_aMalformedFileIsReportedAndNothingIsFolded() throws {
        try appWithMappings()
        try write("app/android/.semelignore", "mappings/\n!mappings/42/\n")

        let onDisk = FolderOnDisk.read(Path("app"), under: root.path)

        XCTAssertEqual(onDisk.ignoreFileProblem,
                       .malformedLine(file: "app/android/.semelignore", line: 2, text: "!mappings/42/", problem: .negation))
        XCTAssertNil(onDisk.contentRoot)
        XCTAssertThrowsError(try FolderContentRoot.root(ofFolderAt: root.appendingPathComponent("app")))
        let matcher = FileWildcardMatcher(input: ExternalFileSystemLister(rootDirectoryPath: root.path))
        XCTAssertThrowsError(try matcher.findAllMatching(pathOrWildcard: "app/**/*"))
    }

    // MARK: - Locked folders

    /// A locked folder starts afresh: a pattern above it does not reach inside, so a push
    /// of the project folds it as `prepare` folded the copy alone. A `.semelignore` inside
    /// it counts in both.
    func test_aLockedFolderIsFoldedAsItsLockWasWhateverTheFilesAboveSay() throws {
        try write("app/.semelignore", "*.txt\n")
        try write("app/notes.txt", "left out")
        try write("app/Dependencies/Pkg/Sources/Kit.swift", "kit")
        try write("app/Dependencies/Pkg/LICENSE.txt", "kept: the lock covers it")
        try write("app/Dependencies/Pkg/Tests/.semelignore", "fixtures/\n")
        try write("app/Dependencies/Pkg/Tests/fixtures/big.bin", "left out inside")
        try write("app/Dependencies/Pkg/Tests/KitTests.swift", "tests")
        let package = root.appendingPathComponent("app/Dependencies/Pkg")
        let lock = DependencyLock(contentRoot: try FolderContentRoot.root(ofFolderAt: package), fold: FolderContentRoot.formatTag)
        try write("app/Dependencies/Pkg.semel-lock", lock.text)

        let onDisk = FolderOnDisk.read(Path("app"), under: root.path)

        let entries = onDisk.entriesToPush.map(\.path.string)
        XCTAssertFalse(entries.contains("app/notes.txt"))
        XCTAssertTrue(entries.contains("app/Dependencies/Pkg/LICENSE.txt"), "\(entries)")
        XCTAssertFalse(entries.contains("app/Dependencies/Pkg/Tests/fixtures/big.bin"), "\(entries)")
        XCTAssertTrue(entries.contains("app/Dependencies/Pkg/Tests/.semelignore"), "\(entries)")
        let dependencies = try XCTUnwrap(subfolder(named: "Dependencies", of: onDisk))
        let walkedPackage = try XCTUnwrap(subfolder(named: "Pkg", of: dependencies))
        XCTAssertEqual(walkedPackage.contentRoot, lock.contentRoot)
    }

    /// Without its lock the same folder is an ordinary one, and the pattern above reaches it.
    func test_anUnlockedFolderHasThePatternsAboveIt() throws {
        try write("app/.semelignore", "*.txt\n")
        try write("app/Dependencies/Pkg/LICENSE.txt", "left out")
        try write("app/Dependencies/Pkg/Sources/Kit.swift", "kit")

        XCTAssertFalse(pushed("app").contains("app/Dependencies/Pkg/LICENSE.txt"))
    }

    /// A pattern above a locked folder can name the folder itself, which leaves it out
    /// whole, as it would any folder.
    func test_aPatternAboveCanLeaveOutALockedFolderWhole() throws {
        try write("app/.semelignore", "/Dependencies/Pkg/\n")
        try write("app/Dependencies/Pkg/Sources/Kit.swift", "kit")
        try write("app/Dependencies/Pkg.semel-lock", "content sha256:00\nfold x\n")

        XCTAssertFalse(pushed("app").contains { $0.hasPrefix("app/Dependencies/Pkg/") })
    }

    // MARK: - Links

    /// A pattern matches the path a push names, never what a link points at: a link whose
    /// own path is named is left out, and one that is not is walked as always, whatever its
    /// target's path matches.
    func test_aPatternMatchesTheLinksOwnPathNotItsTarget() throws {
        try write("tree/Fw/Versions/A/Tiny", "binary")
        try link("tree/Fw/Versions/Current", to: "A")
        try write("tree/shared/data.bin", "data")
        try link("tree/data-link.bin", to: "shared/data.bin")
        try write("tree/.semelignore", "/Fw/Versions/A/\n/shared/\n")

        let entries = pushed("tree")

        XCTAssertEqual(entries, ["tree/.semelignore", "tree/data-link.bin", "tree/Fw/Versions/Current",
                                 "tree/Fw/Versions/Current/Tiny"])

        try write("tree/.semelignore", "Current\ndata-link.bin\n")
        XCTAssertEqual(pushed("tree"), ["tree/.semelignore", "tree/Fw/Versions/A/Tiny", "tree/shared/data.bin"])
    }

    /// A `.semelignore` that is a link is read through it.
    func test_aSemelignoreThatIsALinkIsReadThroughIt() throws {
        try appWithMappings()
        try write("app/shared-ignore", "mappings/\n")
        try link("app/android/.semelignore", to: "../shared-ignore")

        XCTAssertFalse(pushed("app").contains { $0.contains("mappings") })
    }

    private func subfolder(named name: String, of folder: FolderOnDisk) -> FolderOnDisk? {
        for case .folder(let subfolder) in folder.children where subfolder.path.lastComponent == name {
            return subfolder
        }
        return nil
    }
}
