//
//  ProjectDescriptionSources.swift
//  SemelTuistDescription
//
//  Where the vendored ProjectDescription sources are at run time. They are Tuist's own,
//  unchanged, from one pinned release: the API a `Project.swift` is written against is
//  that module, so a compatible subset would be a second API to keep in step with the
//  first, and every manifest using what the subset left out would fail to compile.

import Foundation

public enum ProjectDescriptionSources {

    /// The Tuist release the sources are from, and its commit.
    public static let tuistVersion = "4.219.0"
    public static let tuistCommit  = "9188d2d83c79b1c6b64f66e5c1c048c6ffffa49b"

    /// The folder name the sources are copied under, in this bundle and in a project.
    public static let folderName = "ProjectDescription"

    /// The folder holding the sources and their licence, as this package's resource.
    public static var folder: URL? {
        Bundle.module.url(forResource: folderName, withExtension: nil)
    }
}
