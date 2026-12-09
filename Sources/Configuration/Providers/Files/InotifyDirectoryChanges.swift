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

#if Reloading && (os(Linux) || os(Android))

import Dispatch
import SystemPackage
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

/// The queue that reads directory change events.
private let directoryChangesQueue = DispatchQueue(label: "com.apple.swift-configuration.directory-changes")

/// Starts watching a directory with inotify.
///
/// The sequence emits an element whenever something in the directory is written or replaced, and stops emitting if
/// the directory is deleted.
/// - Parameter directoryPath: The path of the directory to watch.
/// - Returns: The changes, or nil if the directory can't be watched.
@available(Configuration 1.0, *)
internal func inotifyDirectoryChanges(atPath directoryPath: FilePath) -> DirectoryChanges? {
    let descriptor = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
    guard descriptor >= 0 else {
        return nil
    }
    // Exclude events that fire while a file is still being written or replaced, when it can be empty or missing.
    let mask = UInt32(IN_CLOSE_WRITE | IN_MOVED_TO)
    guard inotify_add_watch(descriptor, directoryPath.string, mask) >= 0 else {
        close(descriptor)
        return nil
    }
    let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: directoryChangesQueue)
    source.setEventHandler {
        // Any event means the file might have changed.
        var buffer = [UInt8](repeating: 0, count: 4096)
        while buffer.withUnsafeMutableBytes({ read(descriptor, $0.baseAddress, $0.count) }) > 0 {}
        continuation.yield()
    }
    source.setCancelHandler {
        close(descriptor)
    }
    source.resume()
    return DirectoryChanges(events: events) {
        source.cancel()
        continuation.finish()
    }
}

#endif
