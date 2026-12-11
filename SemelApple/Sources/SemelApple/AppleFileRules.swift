//
//  AppleFileRules.swift
//  SemelApple
//
//  What Xcode's build rules make of a file of a target: compiled, and by which tool, copied
//  into the bundle as it is, or left out. Format-neutral: an Xcode project's synchronized
//  folder and resources phase and a Tuist manifest's resource globs both end in a project
//  Xcode builds by these rules, so both front ends place their files through them.

import Foundation

public enum AppleFileRules {

    static func isInsideCatalog(_ relativePath: String) -> Bool {
        relativePath.contains(".xcassets/") || relativePath.contains(".icon/")
    }

    // MARK: - Xcode's rule for what a synchronized folder puts in the bundle (B-77)
    //
    // Established on Xcode 26.6 by building a project of its own and NetNewsWire's, and
    // written out in FUTURE.md under B-77 item 2, which this follows. In short: every file
    // is a member; what a build rule compiles is compiled, the handful of types Xcode
    // neither compiles nor copies are left, and everything else — a plist, JSON, HTML, CSS,
    // JavaScript, an `.sdef`, a Markdown file, an xcconfig, a file of a type Xcode does not
    // know or with no extension — is copied into the bundle's resources under its own
    // name, whatever subfolder it sits in, except a file in a `.lproj`, which keeps its
    // language folder. A plain subfolder is a group and walked; a folder Xcode takes as one
    // item — a bundle, a folder the group names in `explicitFolders` — is copied whole.

    /// What becomes of a file of a target's resources in its bundle.
    public enum Resource: Equatable {
        /// Compiled by the string catalog compiler, whose tables are placed under their
        /// languages' folders: `Localizable.xcstrings` at the folder's root, or
        /// `mul.lproj/MainMenu.xcstrings`, the catalog localizing `Base.lproj/MainMenu.xib`.
        case stringCatalog
        /// Compiled by ibtool, the document at this path under the bundle's resources and
        /// what it compiles to beside it: `Base.lproj/MainMenu.xib`, placed as
        /// `Base.lproj/MainMenu.nib`.
        case interfaceBuilder(bundlePath: String)
        /// Copied as it is to this path under the bundle's resources.
        case copied(bundlePath: String)
        /// Not a resource: a source, a header, an entitlements file, a file inside a catalog.
        case ignored
    }

    /// Where a file of a target's resources goes, by its path relative to the folder that
    /// holds it. A localized one keeps its language folder — `MainMenu/Base.lproj/MainMenu.xib`
    /// lands at `Base.lproj/MainMenu.xib`, compiled — and anything else is flattened:
    /// `Shared/Resources/GlobalKeyboardShortcuts.plist` is `GlobalKeyboardShortcuts.plist`.
    ///
    /// A `.strings` or `.stringsdict` file is copied as the bytes it is, where Xcode writes
    /// it again as UTF-16 (`builtin-copyStrings --outputencoding UTF-16`): a property list
    /// in either encoding is one to `Bundle`. A `.plist` and a `.png` are the same bytes
    /// in Xcode's Mac build too (`CopyPlistFile`, `CopyPNGFile`).
    ///
    /// A file a resources phase lists is copied whatever its type, unless a compiler takes
    /// it: listing it there is what says it is a resource, where a synchronized folder's
    /// file is sorted by its type.
    public static func resource(at relativePath: String, listedInResourcesPhase: Bool = false) -> Resource {
        let name = (relativePath as NSString).lastPathComponent
        guard !neverCopiedNames.contains(name), !isInsideCatalog(relativePath) else {
            return .ignored
        }
        let pathExtension = (name as NSString).pathExtension.lowercased()
        if pathExtension == "xcstrings" {
            return .stringCatalog
        }
        let bundlePath = localizedBundlePath(relativePath) ?? name
        if IBToolCompiler.compiledExtensions[pathExtension] != nil {
            return .interfaceBuilder(bundlePath: bundlePath)
        }
        guard listedInResourcesPhase || isPlainResource(relativePath) else {
            return .ignored
        }
        return .copied(bundlePath: bundlePath)
    }

    /// What becomes of a folder inside a synchronized folder.
    public enum FolderRole: Equatable {
        /// A group: walked, each file placed by `resource(at:)`. A `.lproj` is one.
        case group
        /// An asset catalog or an icon, compiled whole by actool.
        case catalog
        /// One item, copied whole under this path in the bundle's resources with what it
        /// holds laid out as it is.
        case copiedWhole(bundlePath: String)
        /// A Core Data model, compiled whole by momc.
        case dataModel
        /// Built by a tool Semel does not run — a documentation catalog — and so neither
        /// walked nor copied.
        case notBuilt
    }

    /// Folders Xcode takes as one item and copies whole, by extension: a bundle, a rich
    /// text document with its attachments. Xcode asks the system whether a folder's type
    /// is a package, so a folder with an extension some installed app declares a package
    /// type for is one item too — NetNewsWire's `.nnwtheme` once NetNewsWire has been
    /// built on the machine, a group before — which a hermetic build cannot ask; this list
    /// is what holds on every machine.
    static let copiedWholeFolderExtensions: Set<String> = ["bundle", "rtfd"]
    /// Folders Xcode compiles with a tool Semel does not run.
    static let notBuiltFolderExtensions: Set<String> = ["docc"]
    /// Core Data models, unversioned and versioned, which momc compiles
    /// (`CoreDataModelCompiler.compiledExtensions`).
    static let dataModelExtensions: Set<String> = ["xcdatamodel", "xcdatamodeld"]

    /// A Core Data model, by its path.
    static func isDataModel(_ path: String) -> Bool {
        dataModelExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// A documentation catalog, which a sources phase may list (CodeEdit's
    /// `Documentation.docc`): `docc` runs only in a documentation build, so an app's
    /// bundle holds nothing of it, and a build that leaves it out builds what Xcode's does.
    static func isDocumentationOnly(_ path: String) -> Bool {
        (path as NSString).pathExtension.lowercased() == "docc"
    }

    /// The role of the folder at `relativePath` in a synchronized folder whose group names
    /// `explicitFolders`; placed, when copied whole, as a file there would be: under its
    /// own name, or its language folder's.
    public static func folderRole(at relativePath: String, explicitFolders: [String] = []) -> FolderRole {
        let name = (relativePath as NSString).lastPathComponent
        let pathExtension = (name as NSString).pathExtension.lowercased()
        if pathExtension == "xcassets" || pathExtension == "icon" {
            return .catalog
        }
        if dataModelExtensions.contains(pathExtension) {
            return .dataModel
        }
        if notBuiltFolderExtensions.contains(pathExtension) {
            return .notBuilt
        }
        if copiedWholeFolderExtensions.contains(pathExtension) || explicitFolders.contains(relativePath) {
            return .copiedWhole(bundlePath: localizedBundlePath(relativePath) ?? name)
        }
        return .group
    }

    /// Where a localized file lands in the bundle: `App/ar.lproj/Localizable.strings` is
    /// `ar.lproj/Localizable.strings`, the language folder kept and everything above it
    /// dropped, which is how a bundle finds its localizations. Nil for a file in no
    /// `.lproj`. A `.strings` file is copied as the text it is: a property list in either
    /// form is one to `Bundle`, and the text form is what the repository holds.
    static func localizedBundlePath(_ relativePath: String) -> String? {
        let components = relativePath.split(separator: "/").map(String.init)
        guard let languageIndex = components.dropLast().lastIndex(where: { $0.hasSuffix(".lproj") }) else {
            return nil
        }
        return components[languageIndex...].joined(separator: "/")
    }

    /// A file Xcode copies into the bundle as it is: every file of a synchronized folder
    /// but what `neverCopiedExtensions` names and what a compiler takes. A plist is
    /// copied — `Shared/Resources/GlobalKeyboardShortcuts.plist`, which NetNewsWire reads
    /// at launch — and so are a Markdown file, an xcconfig, a provisioning profile, a
    /// `.gyb` template and a file whose type Xcode does not know. The target's own
    /// Info.plist is left out by the caller, which knows which it is.
    static func isPlainResource(_ relativePath: String) -> Bool {
        let name = (relativePath as NSString).lastPathComponent
        guard !neverCopiedNames.contains(name), !isInsideCatalog(relativePath) else {
            return false
        }
        let pathExtension = (name as NSString).pathExtension.lowercased()
        let compiled = pathExtension == "xcstrings" || IBToolCompiler.compiledExtensions[pathExtension] != nil
        return !compiled && !neverCopiedExtensions.contains(pathExtension)
    }

    /// The files of a synchronized folder Xcode never copies, by extension, lowercased.
    /// Seen not copied in an application built by Xcode 26.6: Swift and C-family sources
    /// (compiled), headers and a prefix header, a module map, API notes, an entitlements
    /// file whether the settings name it or not, an exports list and a `.inc` (each "no
    /// rule to process file"). The rest are compiled by a rule Xcode has — lex, which a
    /// target's sources are run through (`LexGenerator`), and assembly, Metal, yacc, an
    /// intent definition, a Core Data mapping model, a Core ML model, which Semel does not
    /// run — named so they are not copied as though they were data.
    static let neverCopiedExtensions: Set<String> = cFamilySourceExtensions.union([
        "swift", "h", "hh", "hpp", "hxx", "h++", "pch", "modulemap", "apinotes", "entitlements", "exp", "inc",
        "s", "metal", "l", "lm", "lmm", "lpp", "lxx", "y", "ym", "ymm", "ypp", "yxx",
        "intentdefinition", "xcmappingmodel", "mlmodel",
    ])

    /// Names never copied: what Xcode's copy leaves out of everything it copies
    /// (`builtin-copy -exclude .DS_Store -exclude CVS -exclude .svn -exclude .git -exclude .hg`).
    /// Any other hidden file is copied by Xcode, `.gitkeep` among them; Semel's push takes
    /// no hidden file, so none reaches a listing.
    static let neverCopiedNames: Set<String> = [".DS_Store", "CVS", ".svn", ".git", ".hg"]

    // MARK: - C-family sources in an application target (B-77)

    /// What Xcode compiles through clang in a target, as a package's C target's sources
    /// are compiled; lowercased. Assembly is not among them yet.
    static let cFamilySourceExtensions: Set<String> = ["c", "m", "mm", "cpp", "cc", "cxx"]
    /// The ones that bring the C++ runtime at link.
    static let cxxSourceExtensions: Set<String> = ["mm", "cpp", "cc", "cxx"]
    /// What a header is, for the headers a bridging header is handed.
    static let headerExtensions: Set<String> = ["h", "hh", "hpp", "hxx", "inc", "def"]

    static func isCFamilySource(_ path: String) -> Bool {
        cFamilySourceExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// A lexer description and the scanner lex writes for it, by extension, as Xcode's lex
    /// rule names them and `LexGenerator.generatedExtensions` writes them.
    static let lexGeneratedExtensions = ["l": "yy.c", "lm": "yy.m", "lmm": "yy.mm", "lpp": "yy.cpp", "lxx": "yy.cxx"]

    static func isLexSource(_ path: String) -> Bool {
        lexGeneratedExtensions[(path as NSString).pathExtension] != nil
    }

    /// `Parsing/Tokens.l` -> `Parsing/Tokens.yy.c`, beside it.
    static func lexGeneratedPath(of path: String) -> String? {
        lexGeneratedExtensions[(path as NSString).pathExtension].map { "\((path as NSString).deletingPathExtension).\($0)" }
    }

    static func isHeader(_ path: String) -> Bool {
        headerExtensions.contains((path as NSString).pathExtension.lowercased())
    }
}
