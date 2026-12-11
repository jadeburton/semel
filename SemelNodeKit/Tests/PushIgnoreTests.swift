//
//  PushIgnoreTests.swift
//  SemelNodeKitTests
//
//  A `.semelignore` line, read strictly: each piece of syntax it accepts, what it matches
//  relative to the file's folder, and every line it refuses by name.
//

@testable import SemelNodeKit
import XCTest

final class PushIgnoreTests: XCTestCase {

    private func pattern(_ text: String) throws -> PushIgnorePattern {
        try PushIgnorePattern(text, line: 1)
    }

    /// Whether `text` leaves out `path`, relative to the file's folder.
    private func leavesOut(_ text: String, _ path: String, isFolder: Bool = false) throws -> Bool {
        try pattern(text).matches(Path(path).segments, isFolder: isFolder)
    }

    // MARK: - Names

    /// A pattern with no `/` is a name, matched at any depth below the file's folder.
    func test_aNameMatchesAtAnyDepth() throws {
        XCTAssertTrue(try leavesOut("mapping.txt", "mapping.txt"))
        XCTAssertTrue(try leavesOut("mapping.txt", "android/mappings/41/mapping.txt"))
        XCTAssertFalse(try leavesOut("mapping.txt", "android/mapping.txt.bak"))
        XCTAssertTrue(try leavesOut("mappings", "android/mappings", isFolder: true), "a name is a file or a folder")
    }

    /// `*` is any run of characters within one name, a dot-name's leading dot included, and
    /// never a `/`.
    func test_aStarMatchesWithinOneName() throws {
        XCTAssertTrue(try leavesOut("*.txt", "a/b/mapping.txt"))
        XCTAssertTrue(try leavesOut("*.txt", ".txt"))
        XCTAssertTrue(try leavesOut("map*", "mapping.txt"))
        XCTAssertFalse(try leavesOut("a/*.txt", "a/b/c.txt"), "* does not cross a folder")
        XCTAssertTrue(try leavesOut("a/*.txt", "a/c.txt"))
    }

    // MARK: - Anchoring

    /// A leading `/` anchors the pattern to the file's folder.
    func test_aLeadingSlashAnchorsToTheFilesFolder() throws {
        XCTAssertTrue(try leavesOut("/build", "build", isFolder: true))
        XCTAssertFalse(try leavesOut("/build", "app/build", isFolder: true))
    }

    /// A `/` in the middle anchors it as well, as `.gitignore` reads it.
    func test_aSlashInTheMiddleAnchorsToTheFilesFolder() throws {
        XCTAssertTrue(try leavesOut("android/mappings", "android/mappings", isFolder: true))
        XCTAssertFalse(try leavesOut("android/mappings", "app/android/mappings", isFolder: true))
    }

    // MARK: - Any number of folders

    /// `**/` in front is any depth, none included.
    func test_aLeadingDoubleStarIsAnyDepth() throws {
        XCTAssertTrue(try leavesOut("**/mappings", "mappings", isFolder: true))
        XCTAssertTrue(try leavesOut("**/mappings", "android/app/mappings", isFolder: true))
    }

    /// `/**/` between two names is any number of folders, none included.
    func test_aDoubleStarBetweenNamesIsAnyNumberOfFolders() throws {
        XCTAssertTrue(try leavesOut("android/**/mapping.txt", "android/mapping.txt"))
        XCTAssertTrue(try leavesOut("android/**/mapping.txt", "android/mappings/41/mapping.txt"))
        XCTAssertFalse(try leavesOut("android/**/mapping.txt", "ios/mappings/mapping.txt"))
    }

    /// A trailing `/**` is everything below the folder, and not the folder: a file of that
    /// name is not left out by it.
    func test_aTrailingDoubleStarIsWhatIsBelowAndNotTheFolder() throws {
        XCTAssertTrue(try leavesOut("android/mappings/**", "android/mappings/41/mapping.txt"))
        XCTAssertTrue(try leavesOut("android/mappings/**", "android/mappings/41", isFolder: true))
        XCTAssertFalse(try leavesOut("android/mappings/**", "android/mappings"))
        XCTAssertFalse(try leavesOut("android/mappings/**", "android/mappings", isFolder: true))
    }

    // MARK: - Folders only

    /// A trailing `/` matches a folder and never a file of that name.
    func test_aTrailingSlashMatchesFoldersOnly() throws {
        XCTAssertTrue(try leavesOut("mappings/", "android/mappings", isFolder: true))
        XCTAssertFalse(try leavesOut("mappings/", "android/mappings"))
        XCTAssertTrue(try leavesOut("/android/mappings/", "android/mappings", isFolder: true))
    }

    // MARK: - White space and comments

    func test_whiteSpaceAroundALineIsNotPartOfIt() throws {
        let trimmed = try pattern("  *.log \t")
        XCTAssertEqual(trimmed.text, "*.log")
        XCTAssertTrue(trimmed.matches(["a.log"], isFolder: false))
    }

    func test_blankAndCommentLinesAreNotPatterns() throws {
        let file = try PushIgnoreFile(text: "# symbol maps\n\n   \nmappings/\r\n  # indented comment\n*.log\n", folder: Path("android"))
        XCTAssertEqual(file.patterns.map(\.text), ["mappings/", "*.log"])
        XCTAssertEqual(file.patterns.map(\.line), [4, 6], "a line is numbered as an editor numbers it")
        XCTAssertEqual(file.path, Path("android/.semelignore"))
    }

    // MARK: - Refused

    /// Every line outside the subset is an error naming its file, its line and why — never
    /// a line read some other way.
    func test_aLineOutsideTheSubsetIsAnErrorNamingIt() {
        let refused: [(String, PushIgnoreProblem)] = [
            ("!keep.txt", .negation),
            ("a\\ b", .escape),
            ("file?.txt", .unsupportedWildcard("?")),
            ("[ab].txt", .unsupportedWildcard("[")),
            ("/", .nothingToMatch),
            ("//", .nothingToMatch),
            ("a//b", .emptySegment),
            ("../outside", .relativeSegment("..")),
            ("./here", .relativeSegment(".")),
            ("a**b", .anyFoldersInName("a**b")),
        ]
        for (text, problem) in refused {
            XCTAssertThrowsError(try PushIgnoreFile(text: "ok.txt\n\(text)\n", folder: Path("app"))) { error in
                XCTAssertEqual(error as? PushIgnoreError,
                               .malformedLine(file: "app/.semelignore", line: 2, text: text, problem: problem), text)
            }
        }
    }

    func test_anErrorSaysWhereAndWhy() {
        let error = PushIgnoreError.malformedLine(file: "android/.semelignore", line: 3, text: "!keep.txt", problem: .negation)
        XCTAssertEqual(error.description, "android/.semelignore: line 3: '!keep.txt' starts with '!', and a .semelignore "
                                          + "leaves paths out only: no line brings one back")
    }

    // MARK: - The rules over a folder

    /// Each file's patterns are relative to its own folder, and a path is matched only by
    /// the files in folders above it.
    func test_eachFilesPatternsAreRelativeToItsFolder() throws {
        let rules = PushIgnoreRules.none
            .adding(try PushIgnoreFile(text: "/build/\n", folder: .empty))
            .adding(try PushIgnoreFile(text: "/mappings/\n", folder: Path("android")))

        XCTAssertEqual(rules.match(Path("build"), isFolder: true)?.file, Path(".semelignore"))
        XCTAssertNil(rules.match(Path("android/build"), isFolder: true), "anchored to the top folder")
        XCTAssertEqual(rules.match(Path("android/mappings"), isFolder: true)?.file, Path("android/.semelignore"))
        XCTAssertNil(rules.match(Path("mappings"), isFolder: true), "the inner file says nothing above its folder")
        XCTAssertNil(rules.match(Path("android"), isFolder: true), "a file never matches its own folder")
    }

    /// A `.semelignore` is never left out, whatever a pattern says: it is what says what is.
    func test_aSemelignoreIsNeverLeftOut() throws {
        let rules = PushIgnoreRules.none.adding(try PushIgnoreFile(text: "*\n", folder: .empty))
        XCTAssertNil(rules.match(Path("app/.semelignore"), isFolder: false))
        XCTAssertNotNil(rules.match(Path("app/other"), isFolder: false))
    }
}
