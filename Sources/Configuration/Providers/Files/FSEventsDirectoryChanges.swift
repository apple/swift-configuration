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

#if Reloading && os(macOS)

import CoreServices
import Dispatch
import Foundation
import Synchronization
import SystemPackage

/// The queue that receives directory change events.
private let directoryChangesQueue = DispatchQueue(label: "com.apple.swift-configuration.directory-changes")

/// Starts watching a directory with FSEvents.
///
/// The sequence emits an element whenever something in the directory, or in one of its subdirectories, changes.
/// - Parameter directoryPath: The path of the directory to watch.
/// - Returns: The changes, or nil if the directory can't be watched.
@available(Configuration 1.0, *)
internal func fsEventsDirectoryChanges(atPath directoryPath: FilePath) -> DirectoryChanges? {
    let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let context = FSEventsContext(continuation: continuation)
    // The event stream keeps the context alive until the stream is released.
    var streamContext = FSEventStreamContext(
        version: 0,
        info: Unmanaged.passUnretained(context).toOpaque(),
        retain: { info in
            guard let info else {
                return nil
            }
            return UnsafeRawPointer(Unmanaged<FSEventsContext>.fromOpaque(info).retain().toOpaque())
        },
        release: { info in
            guard let info else {
                return
            }
            Unmanaged<FSEventsContext>.fromOpaque(info).release()
        },
        copyDescription: nil
    )
    // Deliver the first event right away, and group the events that follow it for 0.1 seconds.
    let latency: CFTimeInterval = 0.1
    let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)
    guard
        let eventStream = FSEventStreamCreate(
            nil,
            { _, info, _, _, _, _ in
                // Any event means the file might have changed.
                guard let info else {
                    return
                }
                Unmanaged<FSEventsContext>.fromOpaque(info).takeUnretainedValue().continuation.yield()
            },
            &streamContext,
            [directoryPath.string] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        )
    else {
        return nil
    }
    FSEventStreamSetDispatchQueue(eventStream, directoryChangesQueue)
    guard FSEventStreamStart(eventStream) else {
        FSEventStreamInvalidate(eventStream)
        FSEventStreamRelease(eventStream)
        return nil
    }
    let handle = EventStreamHandle(eventStream: eventStream)
    return DirectoryChanges(events: events) {
        continuation.finish()
        // Stop on the queue that delivers the events, so the stream is never released during a callback.
        directoryChangesQueue.async {
            handle.stop()
        }
    }
}

/// The context that passes the continuation to the FSEvents callback.
@available(Configuration 1.0, *)
private final class FSEventsContext: Sendable {

    /// The continuation of the sequence that the callback emits to.
    let continuation: AsyncStream<Void>.Continuation

    /// Creates a context with the specified continuation.
    /// - Parameter continuation: The continuation of the sequence that the callback emits to.
    init(continuation: AsyncStream<Void>.Continuation) {
        self.continuation = continuation
    }
}

/// A started FSEvents stream.
@available(Configuration 1.0, *)
private final class EventStreamHandle: Sendable {

    /// The FSEvents stream, until it's stopped.
    private let eventStream: Mutex<FSEventStreamRef?>

    /// Creates a handle for the specified started stream.
    /// - Parameter eventStream: The FSEvents stream.
    init(eventStream: sending FSEventStreamRef) {
        self.eventStream = Mutex(eventStream)
    }

    /// Stops and releases the FSEvents stream, which also releases its context.
    func stop() {
        eventStream.withLock { eventStream in
            guard let stream = eventStream else {
                return
            }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            eventStream = nil
        }
    }
}

#endif
