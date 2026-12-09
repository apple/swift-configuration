//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftConfiguration open source project
//
// Copyright (c) 2025 Apple Inc. and the SwiftConfiguration project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftConfiguration project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

#if canImport(FoundationEssentials)
package import FoundationEssentials
#else
package import Foundation
#endif
package import SystemPackage

/// A file system abstraction used by some of the providers in Configuration.
@available(Configuration 1.0, *)
package protocol CommonProviderFileSystem: Sendable {
    /// Loads the file contents at the specified file path.
    /// - Parameter filePath: The path to the file.
    /// - Returns: The byte contents of the file. Nil if file is missing.
    /// - Throws: When the file cannot be read.
    func fileContents(atPath filePath: FilePath) async throws -> Data?

    /// Reads the last modified timestamp of the file, if it exists.
    /// - Parameter filePath: The file path to check.
    /// - Returns: The last modified timestamp. Nil if file is missing.
    /// - Throws: When any other attribute reading error occurs.
    func lastModifiedTimestamp(atPath filePath: FilePath) async throws -> Date?

    /// Lists all regular file names in the specified directory.
    /// - Parameter directoryPath: The path to the directory.
    /// - Returns: An array of file names in the directory. Nil if file is missing.
    /// - Throws: When the directory cannot be read or doesn't exist.
    func listFileNames(atPath directoryPath: FilePath) async throws -> [String]?

    /// Resolves symlinks and returns the real file path.
    ///
    /// If the provided path is not a symlink, returns the same unmodified path.
    /// - Parameter filePath: The file path that may contain symlinks.
    /// - Returns: The resolved file path with symlinks resolved. Nil if file is missing.
    /// - Throws: When the path cannot be resolved.
    func resolveSymlinks(atPath filePath: FilePath) async throws -> FilePath?

    /// Watches the specified file while a closure runs.
    ///
    /// The sequence provided to the closure emits an element whenever the file might have been written or
    /// replaced, and finishes without emitting if the file can't be watched. Changes that happen before the next
    /// element is read are delivered as one element.
    /// - Parameters:
    ///   - filePath: The path to the file.
    ///   - handle: The closure that processes the sequence of changes.
    /// - Throws: Errors thrown by the closure.
    /// - Returns: The value returned by the closure.
    func fileChanges<Return: ~Copyable, Failure: Error>(
        atPath filePath: FilePath,
        handle: (any AsyncSequence<Void, Never> & Sendable) async throws(Failure) -> Return
    ) async throws(Failure) -> Return
}

/// The error thrown by the file system.
package enum FileSystemError: Error, CustomStringConvertible {
    /// The directory was not found at the provided path.
    case directoryNotFound(path: FilePath)

    /// The file was not found at the provided path.
    case fileNotFound(path: FilePath)

    /// Failed to read a file in the directory.
    case fileReadError(filePath: FilePath, underlyingError: any Error)

    /// Failed to read a file in the directory.
    case missingLastModifiedTimestampAttribute(filePath: FilePath)

    /// The path exists but is not a directory.
    case notADirectory(path: FilePath)

    package var description: String {
        switch self {
        case .directoryNotFound(let path):
            return "Directory not found at path: \(path)."
        case .fileNotFound(let path):
            return "File not found at path: \(path)."
        case .fileReadError(let filePath, let error):
            return "Failed to read file '\(filePath)': \(error)."
        case .missingLastModifiedTimestampAttribute(let filePath):
            return "Missing last modified timestamp attribute for file '\(filePath)."
        case .notADirectory(let path):
            return "Path exists but is not a directory: \(path)."
        }
    }
}

/// A file system implementation that uses the local file system.
@available(Configuration 1.0, *)
package struct LocalCommonProviderFileSystem: Sendable {}

/// A utility function that wraps an async throwing operation and returns `nil` if the operation
/// fails with a file not found error, otherwise returns the result or rethrows other errors.
///
/// - Parameter body: A body closure that performs the file system operation.
/// - Returns: The result of the operation, or `nil` if the file was not found.
/// - Throws: Any error from the operation except file not found errors.
@available(Configuration 1.0, *)
private func returnNilIfMissing<Return>(
    _ body: () async throws -> Return
) async throws -> Return? {
    do {
        return try await body()
    } catch {
        if error.isFileNotFoundError {
            return nil
        }
        throw error
    }
}

@available(Configuration 1.0, *)
extension LocalCommonProviderFileSystem: CommonProviderFileSystem {

    package func fileContents(atPath filePath: FilePath) async throws -> Data? {
        do {
            return try await returnNilIfMissing {
                try Data(contentsOf: URL(filePath: filePath.string))
            }
        } catch {
            throw FileSystemError.fileReadError(
                filePath: filePath,
                underlyingError: error
            )
        }
    }

    package func lastModifiedTimestamp(atPath filePath: FilePath) async throws -> Date? {
        try await returnNilIfMissing {
            guard
                let timestamp = try FileManager().attributesOfItem(atPath: filePath.string)[.modificationDate]
                    as? Date
            else {
                throw FileSystemError.missingLastModifiedTimestampAttribute(filePath: filePath)
            }
            return timestamp
        }
    }

    package func listFileNames(atPath directoryPath: FilePath) async throws -> [String]? {
        let fileManager = FileManager.default
        #if canImport(Darwin)
        var isDirectoryWrapper: ObjCBool = false
        #else
        var isDirectoryWrapper: Bool = false
        #endif
        guard fileManager.fileExists(atPath: directoryPath.string, isDirectory: &isDirectoryWrapper) else {
            return nil
        }
        #if canImport(Darwin)
        let isDirectory = isDirectoryWrapper.boolValue
        #else
        let isDirectory = isDirectoryWrapper
        #endif
        guard isDirectory else {
            throw FileSystemError.notADirectory(path: directoryPath)
        }
        return
            try fileManager
            .contentsOfDirectory(atPath: directoryPath.string)
            .filter { !$0.hasPrefix(".") }
            .compactMap { (fileName) -> String? in
                // Follow symlinks, so that files in a Kubernetes secret volume are included,
                // then skip anything that isn't a regular file, such as a directory or a broken symlink.
                let resolvedPath = resolvingSymlinks(inPath: directoryPath.appending(fileName).string)
                let attributes = try fileManager.attributesOfItem(atPath: resolvedPath)
                guard let type = (attributes[.type] as? FileAttributeType), type == FileAttributeType.typeRegular else {
                    return nil
                }
                return fileName
            }
    }

    package func fileChanges<Return: ~Copyable, Failure: Error>(
        atPath filePath: FilePath,
        handle: (any AsyncSequence<Void, Never> & Sendable) async throws(Failure) -> Return
    ) async throws(Failure) -> Return {
        #if Reloading && (os(Linux) || os(Android) || os(macOS))
        // Watch the directory, because editors and Kubernetes replace the file.
        let directoryPath = filePath.removingLastComponent()
        let watchedDirectory: FilePath = directoryPath.isEmpty ? "." : directoryPath
        #if os(Linux) || os(Android)
        let changes = inotifyDirectoryChanges(atPath: watchedDirectory)
        #else
        let changes = fsEventsDirectoryChanges(atPath: watchedDirectory)
        #endif
        if let changes {
            defer {
                changes.stop()
            }
            return try await handle(changes.events)
        }
        #endif
        return try await handle(AsyncStream { $0.finish() })
    }

    package func resolveSymlinks(atPath filePath: FilePath) async throws -> FilePath? {
        try await returnNilIfMissing {
            FilePath(resolvingSymlinks(inPath: filePath.string))
        }
    }

    /// Resolves the symlinks in every component of a path.
    /// - Parameter path: The path to resolve.
    /// - Returns: The path without symlinks, or the unmodified path if it can't be resolved,
    ///   for example because it contains a broken symlink or a symlink loop.
    private func resolvingSymlinks(inPath path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false)
    }
}

#if Reloading && (os(Linux) || os(Android) || os(macOS))

/// The changes in a watched directory.
@available(Configuration 1.0, *)
internal struct DirectoryChanges {

    /// The sequence that emits an element whenever something in the directory might have changed.
    let events: AsyncStream<Void>

    /// Stops watching the directory, and finishes the sequence.
    let stop: () -> Void
}

#endif
