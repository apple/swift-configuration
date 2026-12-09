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

import Configuration
#if canImport(FoundationEssentials)
package import FoundationEssentials
#else
package import Foundation
#endif
package import SystemPackage
import Synchronization

/// A simple in-memory file system used for testing.
@available(Configuration 1.0, *)
package final class InMemoryFileSystem: Sendable {

    /// Represents the type of data stored in the in-memory file system.
    ///
    /// Used to model both regular files and symbolic links.
    package enum FileData: Sendable {
        /// Represents a symbolic link to another file in the file system.
        /// - Parameter FilePath: The target location that this symlink points to.
        case symlink(FilePath)

        /// Represents a regular file with actual content.
        /// - Parameter Data: The raw binary content of the file.
        case file(Data)
    }

    /// Represents metadata and content information for a file in the in-memory file system.
    ///
    /// This struct combines both the file's content data and relevant metadata like modification time.
    package struct FileInfo: Sendable {
        /// The timestamp when the file was last modified.
        package var lastModifiedTimestamp: Date

        /// The actual content data of the file, either as regular file content or as a symbolic link.
        package var data: FileData

        package init(lastModifiedTimestamp: Date, data: FileData) {
            self.lastModifiedTimestamp = lastModifiedTimestamp
            self.data = data
        }
    }

    /// The files in the file system, keyed by file name.
    private let files: Mutex<[FilePath: FileInfo]>

    /// The continuations of the active directory watchers, keyed by directory path.
    private let directoryWatchers: Mutex<[FilePath: [UUID: AsyncStream<Void>.Continuation]]>

    /// Creates a new in-memory file system with the given files.
    /// - Parameter files: The files in the file system, keyed by file path.
    package init(files: [FilePath: FileInfo]) {
        self.files = .init(files)
        self.directoryWatchers = .init([:])
    }

    /// A test error.
    enum TestError: Error {
        /// The requested file was not found.
        case fileNotFound(filePath: FilePath)
    }

    /// Updates or adds a file in the in-memory file system with the specified content and timestamp.
    ///
    /// This method allows you to modify existing files or create new files in the file system.
    /// If a file already exists at the specified path, it will be completely replaced with the new data.
    /// If no file exists at the path, a new file entry will be created.
    ///
    /// - Parameters:
    ///   - filePath: The file path where the file should be stored or updated in the file system.
    ///   - timestamp: The last modified timestamp to associate with the file.
    ///   - contents: The file data to store, which can be either regular file content or a symbolic link.
    package func update(filePath: FilePath, timestamp: Date, contents: FileData) {
        files.withLock { files in
            files[filePath] = .init(lastModifiedTimestamp: timestamp, data: contents)
        }
        notifyDirectoryWatchers(ofChangeAt: filePath)
    }

    /// Removes a file from the in-memory file system.
    ///
    /// This method deletes the file at the specified path from the file system.
    /// If the file does not exist, the operation completes silently without error.
    ///
    /// - Parameter filePath: The file path of the file to remove from the file system.
    package func remove(filePath: FilePath) {
        files.withLock { files in
            _ = files.removeValue(forKey: filePath)
        }
    }

    /// Notifies the watchers of the directory that contains a changed file.
    /// - Parameter filePath: The path of the file that changed.
    private func notifyDirectoryWatchers(ofChangeAt filePath: FilePath) {
        let continuations = directoryWatchers.withLock { watchers in
            Array(watchers[filePath.removingLastComponent(), default: [:]].values)
        }
        for continuation in continuations {
            continuation.yield()
        }
    }
}

@available(Configuration 1.0, *)
extension InMemoryFileSystem: CommonProviderFileSystem {
    func listFileNames(atPath directoryPath: FilePath) async throws -> [String]? {
        let prefixComponents = directoryPath.components
        return files.withLock { files -> [String]? in
            let directoryEntries = files.keys.filter { filePath in
                let components = filePath.components
                guard components.count == prefixComponents.count + 1 else {
                    return false
                }
                return Array(prefixComponents) == Array(components.dropLast())
            }
            if directoryEntries.isEmpty {
                return nil
            }
            // Like the local file system, skip hidden files, follow symlinks,
            // and skip anything that isn't a regular file.
            return directoryEntries.compactMap { filePath -> String? in
                guard let fileName = filePath.lastComponent?.string, !fileName.hasPrefix("."),
                    let resolvedPath = Self.resolvingSymlinks(in: filePath, files: files),
                    case .file = files[resolvedPath]?.data
                else {
                    return nil
                }
                return fileName
            }
        }
    }

    func lastModifiedTimestamp(atPath filePath: FilePath) async throws -> Date? {
        files.withLock { files in
            guard let data = files[filePath] else {
                return nil
            }
            return data.lastModifiedTimestamp
        }
    }

    func fileContents(atPath filePath: FilePath) async throws -> Data? {
        files.withLock { files in
            guard let resolvedPath = Self.resolvingSymlinks(in: filePath, files: files),
                case .file(let data) = files[resolvedPath]?.data
            else {
                return nil
            }
            return data
        }
    }

    func fileChanges<Return: ~Copyable, Failure: Error>(
        atPath filePath: FilePath,
        handle: (any AsyncSequence<Void, Never> & Sendable) async throws(Failure) -> Return
    ) async throws(Failure) -> Return {
        let directoryPath = filePath.removingLastComponent()
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        directoryWatchers.withLock { watchers in
            watchers[directoryPath, default: [:]][id] = continuation
        }
        defer {
            directoryWatchers.withLock { watchers in
                watchers[directoryPath]?[id] = nil
            }
            continuation.finish()
        }
        return try await handle(events)
    }

    func resolveSymlinks(atPath filePath: FilePath) async throws -> FilePath? {
        files.withLock { files in
            guard let resolvedPath = Self.resolvingSymlinks(in: filePath, files: files),
                files[resolvedPath] != nil
            else {
                return nil
            }
            return resolvedPath
        }
    }

    /// The maximum number of symlinks to follow when resolving a path.
    ///
    /// Uses the same value as Linux: https://github.com/torvalds/linux/blob/fe6ff8d5d675c01793b9f051d16055dd4aa75244/include/linux/namei.h#L14
    private static let maximumSymlinkCount = 40

    /// Resolves the symlinks in every component of a path, like a real file system does.
    ///
    /// For example, in a Kubernetes secret volume, each file is a symlink into the `..data`
    /// directory, which is itself a symlink. Symlink targets must be absolute paths.
    /// - Parameters:
    ///   - filePath: The path to resolve.
    ///   - files: The files in the file system.
    /// - Returns: The path without symlinks, or nil if resolving it follows too many symlinks,
    ///   for example because of a symlink loop.
    private static func resolvingSymlinks(in filePath: FilePath, files: [FilePath: FileInfo]) -> FilePath? {
        var resolvedPath = FilePath(root: filePath.root)
        var remainingComponents = Array(filePath.components)[...]
        var symlinkCount = 0
        while let component = remainingComponents.popFirst() {
            resolvedPath.append(component)
            guard case .symlink(let target) = files[resolvedPath]?.data else {
                continue
            }
            symlinkCount += 1
            guard symlinkCount <= maximumSymlinkCount else {
                return nil
            }
            resolvedPath = FilePath(root: target.root)
            // Resolve the target's components before the rest of the original path.
            remainingComponents.insert(contentsOf: target.components, at: remainingComponents.startIndex)
        }
        return resolvedPath
    }
}
