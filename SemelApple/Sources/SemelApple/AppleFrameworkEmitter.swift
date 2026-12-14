//
//  AppleFrameworkEmitter.swift
//  SemelApple
//
//  A dynamic framework another target of the build makes, which an application links and
//  embeds: Sequel Ace's `SPMySQL` and `QueryKit`, each the one framework target of a project
//  under `Frameworks/` (B-77 item 4). The framework is built the way an application's own
//  sources are — Swift by one compile, each C-family source by its preprocessor and
//  compiler, with the framework's header map — linked as a dynamic library, and laid out as
//  Xcode lays out a Mac framework: versioned, with `Versions/Current` and the links at its
//  top.

import Foundation
import SemelNodeKit

extension AppleTargetEmitter {

    /// The funcs that build `target`, a framework, the last of them
    /// `builtFramework_<Product>() = TreeBuilder(…)`, whose tree is the framework under its own
    /// name, links and all: what the application compiles and links against and embeds.
    ///
    /// ISSUE: no Swift interface (`BUILD_LIBRARY_FOR_DISTRIBUTION`), no `SWIFT_INCLUDE_PATHS`,
    /// and the framework's Swift is compiled without its own Objective-C as the underlying
    /// module (`-import-underlying-module`), which a framework whose Swift uses its
    /// Objective-C needs. SPMySQL's Swift imports Foundation and Darwin alone.
    func frameworkBlocks(for target: AppleTarget) throws -> [String] {
        let settings = target.settings
        let identity = try TargetIdentity(target: target, settings: settings, sdk: build.sdk)
        let product = (target.productFileName as NSString).deletingPathExtension
        let name = target.functionStem
        let executable = settings["EXECUTABLE_NAME"] ?? identity.productName
        let version = settings["FRAMEWORK_VERSION"].flatMap { $0.isEmpty ? nil : $0 } ?? "A"
        let root = "\(target.productFileName)/Versions/\(version)"
        var blocks: [String] = []
        var files: [(key: String, expression: String)] = []
        let objectiveC = target.objectiveC
        // The framework project's headers, by their paths in it: its sources' header map, and
        // what a Swift module map of the project names.
        let headerTree = objectiveC.headers
        if !headerTree.isEmpty {
            blocks.append(Self.treeBuilder(named: "headers_\(name)", files: headerTree))
        }

        // ── Swift ────────────────────────────────────────────────────────────
        var objectEntries: [String] = []
        // The Swift objects, a tree: one object, or one per file from a batch compile (B-172).
        var swiftObjects: String?
        let objectiveCHeaderName = settings["SWIFT_OBJC_INTERFACE_HEADER_NAME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(identity.moduleName)-Swift.h"
        let compilesSwift = !target.swiftSources.isEmpty
        if compilesSwift {
            var literals = ["moduleName": identity.moduleName, "target": identity.target, "objectiveCHeaderName": objectiveCHeaderName]
            if let languageMode = identity.languageMode {
                literals["languageMode"] = languageMode
            }
            literals.merge(try XcodeSwiftSettings(settings: settings, languageMode: identity.languageMode).literals()) { _, swift in swift }
            let sources = target.swiftSources.map(Self.sourceWire)
            // `SWIFT_INCLUDE_PATHS`: each folder of the project is placed where it is and is
            // an `-I`, with the project's headers laid where a module map there names them
            // relative to itself.
            let includeFolders = XcodeSearchPaths(settings: settings).swiftIncludePaths.map {
                $0.path.isEmpty ? target.projectFolder : "\(target.projectFolder)/\($0.path)"
            }.map { "            \(Self.quoted($0)): Folder(path: \(Self.quoted($0))).manifest" }
            let includeTrees = includeFolders.isEmpty || headerTree.isEmpty ? []
                : ["            \(Self.quoted(target.projectFolder)): headers_\(name)().files"]
            // A framework whose Swift sits beside Objective-C imports that Objective-C as its
            // underlying module, from the framework's headers and module map laid out as the
            // framework will hold them — the module is a framework module, found by `-F` —
            // before the framework exists, as Xcode does it from its build folder.
            var underlyingModule: [String] = []
            let moduleMap = settings["MODULEMAP_FILE"].map(Self.projectRelativePath).flatMap { $0.isEmpty ? nil : $0 }
            if !objectiveC.sources.isEmpty, let moduleMap {
                literals["importsUnderlyingModule"] = "true"
                let headerEntries = target.publicHeaders.map { (key: "\(target.productFileName)/Headers/\(($0 as NSString).lastPathComponent)",
                                                                path: "\(target.projectFolder)/\($0)") }
                    + target.privateHeaders.map { (key: "\(target.productFileName)/PrivateHeaders/\(($0 as NSString).lastPathComponent)",
                                                   path: "\(target.projectFolder)/\($0)") }
                    + [(key: "\(target.productFileName)/Modules/module.modulemap", path: "\(target.projectFolder)/\(moduleMap)")]
                blocks.append(Self.treeBuilder(named: "moduleHeaders_\(name)", files: headerEntries))
                underlyingModule.append("            \(Self.quoted(product)): moduleHeaders_\(name)().files")
            }
            blocks.append(
                "func compiler_\(name)() =\n" +
                "    SwiftCompiler(\n" +
                "        configuration: ['config': \(configuration(namespace: Self.swiftCompilerNamespace, literals: literals))]" +
                Self.wires("extraSourceFiles", sources) +
                Self.wires("inputModuleMapFolders", includeFolders) +
                Self.wires("includeTrees", includeTrees) +
                Self.wires("frameworkTrees", underlyingModule) +
                "\n    )")
            swiftObjects = "'\(identity.moduleName) objects': compiler_\(name)().objects"
            files.append((key: "\(root)/Modules/\(identity.moduleName).swiftmodule/\(Self.swiftModuleFileName(triple: identity.target)).swiftmodule",
                          expression: "compiler_\(name)().swiftmodule"))
            if settings["SWIFT_INSTALL_OBJC_HEADER"] != "NO" {
                files.append((key: "\(root)/Headers/\(objectiveCHeaderName)", expression: "compiler_\(name)().objectiveCHeader"))
            }
        }

        // ── Objective-C, C, C++ ──────────────────────────────────────────────
        if !objectiveC.sources.isEmpty {
            var headerWires = ""
            if !headerTree.isEmpty {
                headerWires += ",\n        quoteHeaderTrees: [\(Self.quoted(target.projectFolder)): headers_\(name)().files]"
            }
            if compilesSwift {
                headerWires += ",\n        headerTrees: [" + Self.generatedHeaders(objectiveCHeaderName, product: product,
                                                                               compiler: "compiler_\(name)") + "]"
            }
            if let prefixHeader = objectiveC.prefixHeader {
                headerWires += ",\n        prefixHeader: [\(Self.quoted(prefixHeader)): StaticFile(path: \(Self.quoted(prefixHeader))).output]"
            }
            func preprocessor(named function: String, literals: [String: String]) -> String {
                "func \(function)(path) =\n" +
                "    ClangPreprocessor(\n" +
                "        configuration: ['config': \(configuration(namespace: Self.clangPreprocessorNamespace, literals: literals))],\n" +
                "        input: [path: StaticFile(path: path)]" +
                headerWires +
                "\n    )"
            }
            blocks.append(preprocessor(named: "preprocess_\(name)", literals: objectiveC.preprocessorLiterals))
            let compilerConfiguration = configuration(namespace: Self.clangCompilerNamespace, literals: objectiveC.compilerLiterals)
            var flaggedIndex = 0
            for source in objectiveC.sources {
                var preprocessorFunction = "preprocess_\(name)"
                var sourceCompilerConfiguration = compilerConfiguration
                if let fileFlags = objectiveC.fileFlags[source] {
                    preprocessorFunction = "preprocess_\(name)_\(flaggedIndex)"
                    flaggedIndex += 1
                    blocks.append(preprocessor(named: preprocessorFunction, literals: objectiveC.preprocessorLiterals(adding: fileFlags)))
                    sourceCompilerConfiguration = configuration(namespace: Self.clangCompilerNamespace,
                                                                literals: objectiveC.compilerLiterals(adding: fileFlags))
                }
                let preprocessed = "\(preprocessorFunction)(path: \(Self.quoted(source)))"
                objectEntries.append("\(Self.quoted(source + ".o")): ClangCompiler(configuration: ['config': \(sourceCompilerConfiguration)], "
                                     + "input: [\(Self.quoted(source + ".p")): \(preprocessed)]"
                                     + "\(Self.precompiledModulesWire(preprocessed))).output")
            }
        }

        // ── the library ──────────────────────────────────────────────────────
        // A dynamic library whose install name is where the framework is loaded from:
        // `LD_DYLIB_INSTALL_NAME`, else `$(INSTALL_PATH)/<framework>/Versions/<version>/<executable>`
        // as Xcode composes it — SPMySQL's `@executable_path/../Frameworks/SPMySQL.framework/…`.
        let installName = settings["LD_DYLIB_INSTALL_NAME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(settings["DYLIB_INSTALL_NAME_BASE"] ?? settings["INSTALL_PATH"] ?? "@rpath")/\(root)/\(executable)"
        var linkerArguments = target.sdkFrameworks.sorted().flatMap { ["-framework", $0] }
        linkerArguments += target.sdkLibraries.map { "-l\($0)" }
        linkerArguments += ["-Xlinker", "-install_name", "-Xlinker", installName]
        if let compatibility = settings["DYLIB_COMPATIBILITY_VERSION"], !compatibility.isEmpty {
            linkerArguments += ["-Xlinker", "-compatibility_version", "-Xlinker", compatibility]
        }
        if let current = settings["DYLIB_CURRENT_VERSION"], !current.isEmpty {
            linkerArguments += ["-Xlinker", "-current_version", "-Xlinker", current]
        }
        for library in target.libraryFiles {
            objectEntries.append("\(Self.quoted(library)): StaticFile(path: \(Self.quoted("\(target.projectFolder)/\(library)"))).output")
        }
        var linkRequirements: [String] = []
        if objectiveC.compilesCxx {
            linkRequirements.append("        \(Self.quoted("\(target.name) C++")): SettingsLiteral(\(LinkRequirements.cxxRuntimeKey): 'true').output")
        }
        let linkerLiterals = ["linkage": "dynamicLibrary", "outputName": executable, "target": identity.target,
                              "arguments": linkerArguments.joined(separator: ",")]
        blocks.append(
            "func library_\(name)() =\n" +
            "    SwiftLinker(\n" +
            "        configuration: ['config': \(configuration(namespace: Self.swiftLinkerNamespace, literals: linkerLiterals))]" +
            Self.wires("input", objectEntries.map { "            \($0)" }) +
            Self.wires("objectTrees", swiftObjects.map { ["            \($0)"] } ?? []) +
            Self.wires("linkRequirements", linkRequirements) +
            "\n    )")
        files.append((key: "\(root)/\(executable)", expression: "library_\(name)().output"))

        // ── headers, module map, resources ───────────────────────────────────
        for header in target.publicHeaders {
            files.append((key: "\(root)/Headers/\((header as NSString).lastPathComponent)",
                          expression: "StaticFile(path: \(Self.quoted("\(target.projectFolder)/\(header)"))).output"))
        }
        for header in target.privateHeaders {
            files.append((key: "\(root)/PrivateHeaders/\((header as NSString).lastPathComponent)",
                          expression: "StaticFile(path: \(Self.quoted("\(target.projectFolder)/\(header)"))).output"))
        }
        switch (settings["MODULEMAP_FILE"].map(Self.projectRelativePath).flatMap { $0.isEmpty ? nil : $0 }, settings["DEFINES_MODULE"]) {
        case (let moduleMap?, _):
            files.append((key: "\(root)/Modules/module.modulemap",
                          expression: "StaticFile(path: \(Self.quoted("\(target.projectFolder)/\(moduleMap)"))).output"))
        case (nil, "YES"):
            blocks.append("// ISSUE: \(target.name) defines a module and names no module map; the one Xcode writes is not written (B-77 item 4).")
        default:
            break
        }
        let plistProperties = try Self.infoPlistProperties(identity: identity, settings: settings, targetName: target.name)
        var plist = "InfoPlistBuilder(keys: '\(plistProperties[InfoPlistBuilder.keysProperty] ?? "{}")', "
                  + "\(InfoPlistBuilder.buildSettingsProperty): '\(plistProperties[InfoPlistBuilder.buildSettingsProperty] ?? "{}")'"
        if let infoPlist = target.infoPlistFile {
            plist += ", base: ['base': StaticFile(path: \(Self.quoted(infoPlist))).output]"
        }
        blocks.append("func infoPlist_\(name)() =\n    \(plist), partials: [])")
        files.append((key: "\(root)/Resources/Info.plist", expression: "infoPlist_\(name)().\(InfoPlistBuilder.output)"))
        // ISSUE: a framework's resources are copied as they are; one a compiler takes — a
        // catalog, a xib, a string catalog — is not built.
        for resource in target.resources.copiedFiles {
            files.append((key: "\(root)/Resources/\(resource.key)", expression: "StaticFile(path: \(Self.quoted(resource.path))).output"))
        }
        // What a copy-files phase puts beside the executable: SPMySQL's MySQL client and
        // the OpenSSL it loads, each by `@loader_path`.
        for copied in target.executableCopies {
            files.append((key: "\(root)/\((copied as NSString).lastPathComponent)",
                          expression: "StaticFile(path: \(Self.quoted("\(target.projectFolder)/\(copied)"))).output"))
        }

        // ── the framework, laid out ──────────────────────────────────────────
        let bundleName = target.productFileName
        var links = ["\(bundleName)/Versions/Current": version]
        for top in ([executable] + ["Headers", "PrivateHeaders", "Modules", "Resources"]).sorted()
        where files.contains(where: { $0.key == "\(root)/\(top)" || $0.key.hasPrefix("\(root)/\(top)/") }) {
            links["\(bundleName)/\(top)"] = "Versions/Current/\(top)"
        }
        var seen = Set<String>()
        let entries = files.filter { seen.insert($0.key).inserted }.sorted { $0.key < $1.key }
        blocks.append(
            "func \(Self.frameworkFunction(for: bundleName))() =\n" +
            "    TreeBuilder(links: '\(try Self.json(links))', input: [\n" +
            entries.map { "        \(Self.quoted($0.key)): \($0.expression)" }.joined(separator: ",\n") +
            "\n    ]).files")
        return blocks
    }

    /// `builtFramework_SPMySQL` for `SPMySQL.framework`.
    static func frameworkFunction(for fileName: String) -> String {
        "builtFramework_\(FormulaIdentifier.sanitized((fileName as NSString).deletingPathExtension))"
    }

    /// `arm64-apple-macos` for `arm64-apple-macosx13.5`: the name a module takes inside a
    /// framework's `<Module>.swiftmodule` folder, the triple without its version.
    static func swiftModuleFileName(triple: String) -> String {
        let components = triple.split(separator: "-").map(String.init)
        guard components.count >= 3 else {
            return triple
        }
        var system = String(components[2].prefix { $0.isLetter })
        if system == "macosx" {
            system = "macos"
        }
        return ([components[0], components[1], system] + components.dropFirst(3)).joined(separator: "-")
    }
}
