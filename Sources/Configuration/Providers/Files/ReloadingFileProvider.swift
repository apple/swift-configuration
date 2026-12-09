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

#if Reloading

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

public import SystemPackage
public import ServiceLifecycle
public import Logging
public import Metrics
import AsyncAlgorithms
import Synchronization
import UnixSignals

/// A configuration provider that reads configuration from a file on disk with automatic reloading capability.
///
/// `ReloadingFileProvider` is a generic file-based configuration provider that monitors
/// a configuration file for changes and automatically reloads the data when
/// the file is modified. This provider works with different file formats by using
/// different snapshot types that conform to ``FileConfigSnapshot``.
///
/// ## Usage
///
/// Create a reloading provider by specifying the snapshot type and file path:
///
/// ```swift
/// // Using with a JSON snapshot and a custom poll interval
/// let jsonProvider = try await ReloadingFileProvider<JSONSnapshot>(
///     filePath: "/etc/config.json",
///     pollInterval: .seconds(30)
/// )
///
/// // Using with a YAML snapshot
/// let yamlProvider = try await ReloadingFileProvider<YAMLSnapshot>(
///     filePath: "/etc/config.yaml"
/// )
/// ```
///
/// ## Service integration
///
/// This provider implements the `Service` protocol and must be run within a `ServiceGroup`
/// to enable automatic reloading:
///
/// ```swift
/// let provider = try await ReloadingFileProvider<JSONSnapshot>(filePath: "/etc/config.json")
/// let serviceGroup = ServiceGroup(services: [provider], logger: logger)
/// try await serviceGroup.run()
/// ```
///
/// The provider monitors the file by polling at the specified interval (default: 15 seconds)
/// and notifies any active watchers when it detects changes.
///
/// On platforms with Unix signals, a running provider also checks the file whenever the
/// process receives `SIGHUP`, so you don't have to wait for the next poll. Either way, the
/// file is only reloaded if its modification timestamp or resolved path changed.
///
/// On Linux, Android, and macOS, a running provider also checks the file whenever it's
/// written or replaced. This is best effort, so polling continues as usual.
///
/// ## Configuration from a reader
///
/// You can also initialize the provider using a configuration reader:
///
/// ```swift
/// let envConfig = ConfigReader(provider: EnvironmentVariablesProvider())
/// let provider = try await ReloadingFileProvider<JSONSnapshot>(config: envConfig)
/// ```
///
/// This expects configuration keys that specify the file path and optionally other format-specific values.
/// For a full list of configuration keys, see ``ReloadingFileProvider/init(snapshotType:parsingOptions:config:logger:metrics:)``.
///
/// ## File monitoring
///
/// The provider detects changes by monitoring both file timestamps and symlink target changes.
/// When it detects a change, it reloads the file and notifies all active watchers of the
/// updated configuration values.
@available(Configuration 1.0, *)
public final class ReloadingFileProvider<Snapshot: FileConfigSnapshot>: Sendable {

    fileprivate typealias AnySnapshot = any ConfigSnapshot & CustomStringConvertible & CustomDebugStringConvertible

    /// The internal storage structure for the provider state.
    fileprivate struct Storage {

        /// The current configuration snapshot.
        var snapshot: AnySnapshot

        /// The source of file contents.
        enum Source: Equatable {

            /// A file loaded at the timestamp located at the real path.
            case file(lastModifiedTimestamp: Date, realFilePath: FilePath)

            /// File not found.
            case missing
        }

        /// The source of file contents.
        var source: Source

        /// Active watchers for individual configuration values, keyed by encoded key.
        var valueWatchers: [AbsoluteConfigKey: [UUID: AsyncStream<Result<LookupResult, any Error>>.Continuation]]

        /// Active watchers for configuration snapshots.
        var snapshotWatchers: [UUID: AsyncStream<AnySnapshot>.Continuation]

        /// Returns the total number of active watchers.
        var totalWatcherCount: Int {
            let valueWatcherCount = valueWatchers.values.map(\.count).reduce(0, +)
            let snapshotWatcherCount = snapshotWatchers.count
            return valueWatcherCount + snapshotWatcherCount
        }
    }

    /// Internal provider storage.
    private let storage: Mutex<Storage>

    /// The options used for parsing the data.
    private let parsingOptions: Snapshot.ParsingOptions

    /// The file system interface for reading files and timestamps.
    private let fileSystem: any CommonProviderFileSystem

    /// The original unresolved file path provided by the user, may contain symlinks.
    private let filePath: FilePath

    /// A flag controlling how the provider handles a missing file.
    ///   - When `false` (the default), if the file is missing or malformed, throws an error.
    ///   - When `true`, if the file is missing, treats it as empty. Malformed files still throw an error.
    private let allowMissing: Bool

    /// The interval between polling checks.
    private let pollInterval: Duration

    /// The human-readable name of the provider.
    public let providerName: String

    /// The logger for this provider instance.
    private let logger: Logger

    /// The metrics collector for this provider instance.
    private let metrics: ReloadingFileProviderMetrics

    /// Creates a reloading file provider that monitors the specified file path.
    ///
    /// - Parameters:
    ///   - snapshotType: The type of snapshot to create from the file contents.
    ///   - parsingOptions: Options used by the snapshot to parse the file data.
    ///   - filePath: The path to the configuration file to monitor.
    ///   - allowMissing: A flag controlling how the provider handles a missing file.
    ///     - When `false` (the default), if the file is missing or malformed, throws an error.
    ///     - When `true`, if the file is missing, treats it as empty. Malformed files still throw an error.
    ///   - pollInterval: How often to check for file changes.
    ///   - fileSystem: The file system implementation to use for reading the file.
    ///   - logger: The logger instance to use for this provider.
    ///   - metrics: The metrics factory to use for monitoring provider performance.
    /// - Throws: If the file cannot be read or if snapshot creation fails.
    internal init(
        snapshotType: Snapshot.Type = Snapshot.self,
        parsingOptions: Snapshot.ParsingOptions,
        filePath: FilePath,
        allowMissing: Bool,
        pollInterval: Duration,
        fileSystem: any CommonProviderFileSystem,
        logger: Logger,
        metrics: any MetricsFactory
    ) async throws {
        self.parsingOptions = parsingOptions
        self.filePath = filePath
        self.allowMissing = allowMissing
        self.pollInterval = pollInterval
        self.providerName = "ReloadingFileProvider<\(Snapshot.self)>"
        self.fileSystem = fileSystem

        // Set up the logger with metadata
        var logger = logger
        logger[metadataKey: "\(providerName).filePath"] = .string(filePath.lastComponent?.string ?? "<nil>")
        logger[metadataKey: "\(providerName).allowMissing"] = "\(allowMissing)"
        logger[metadataKey: "\(providerName).pollInterval.seconds"] = .string(
            pollInterval.components.seconds.description
        )
        self.logger = logger

        // Set up metrics
        self.metrics = ReloadingFileProviderMetrics(
            factory: metrics,
            providerName: providerName
        )

        // Perform initial load
        logger.debug("Performing initial file load")
        let initialSnapshot: AnySnapshot
        let source: Storage.Source
        let dataSize: Int
        if let realPath = try await fileSystem.resolveSymlinks(atPath: filePath),
            let timestamp = try await fileSystem.lastModifiedTimestamp(atPath: realPath),
            let data = try await fileSystem.fileContents(atPath: realPath)
        {
            initialSnapshot = try Self.makeSnapshot(
                snapshotType: snapshotType,
                data: data,
                providerName: providerName,
                parsingOptions: parsingOptions
            )
            source = .file(
                lastModifiedTimestamp: timestamp,
                realFilePath: realPath
            )
            dataSize = data.count

            logger.debug(
                "Successfully initialized reloading file provider",
                metadata: [
                    "\(providerName).realFilePath": .string(realPath.string),
                    "\(providerName).initialTimestamp": .stringConvertible(timestamp.formatted(.iso8601)),
                    "\(providerName).fileSize": .stringConvertible(data.count),
                ]
            )
        } else if allowMissing {
            initialSnapshot = EmptyFileConfigSnapshot(providerName: providerName)
            source = .missing
            dataSize = 0

            logger.debug(
                "Successfully initialized reloading file provider from a missing file"
            )
        } else {
            throw FileSystemError.fileNotFound(path: filePath)
        }

        // Initialize storage
        self.storage = .init(
            .init(
                snapshot: initialSnapshot,
                source: source,
                valueWatchers: [:],
                snapshotWatchers: [:]
            )
        )

        // Update initial metrics
        self.metrics.fileSize.record(dataSize)
    }

    /// Creates a reloading file provider that monitors the specified file path.
    ///
    /// - Parameters:
    ///   - snapshotType: The type of snapshot to create from the file contents.
    ///   - parsingOptions: Options used by the snapshot to parse the file data.
    ///   - filePath: The path to the configuration file to monitor.
    ///   - allowMissing: A flag controlling how the provider handles a missing file.
    ///     - When `false` (the default), if the file is missing or malformed, throws an error.
    ///     - When `true`, if the file is missing, treats it as empty. Malformed files still throw an error.
    ///   - pollInterval: How often to check for file changes.
    ///   - logger: The logger instance to use for this provider.
    ///   - metrics: The metrics factory to use for monitoring provider performance.
    /// - Throws: If the file cannot be read or if snapshot creation fails.
    public convenience init(
        snapshotType: Snapshot.Type = Snapshot.self,
        parsingOptions: Snapshot.ParsingOptions = .default,
        filePath: FilePath,
        allowMissing: Bool = false,
        pollInterval: Duration = .seconds(15),
        logger: Logger = Logger(label: "ReloadingFileProvider"),
        metrics: any MetricsFactory = MetricsSystem.factory
    ) async throws {
        try await self.init(
            snapshotType: snapshotType,
            parsingOptions: parsingOptions,
            filePath: filePath,
            allowMissing: allowMissing,
            pollInterval: pollInterval,
            fileSystem: LocalCommonProviderFileSystem(),
            logger: logger,
            metrics: metrics
        )
    }

    /// Creates a reloading file provider using configuration from a reader.
    ///
    /// ## Configuration keys
    ///
    /// - `filePath` (string, required): The path to the configuration file to monitor.
    /// - `allowMissing` (bool, optional, default: false): A flag controlling how
    ///   the provider handles a missing file. When `false` (the default), if the file
    ///   is missing or malformed, throws an error. When `true`, if the file is missing,
    ///   treats it as empty. Malformed files still throw an error.
    /// - `pollIntervalSeconds` (int, optional, default: 15): How often, in seconds, to check for file
    ///   changes.
    ///
    /// - Parameters:
    ///   - snapshotType: The type of snapshot to create from the file contents.
    ///   - parsingOptions: Options used by the snapshot to parse the file data.
    ///   - config: A configuration reader that contains the required configuration keys.
    ///   - logger: The logger instance to use for this provider.
    ///   - metrics: The metrics factory to use for monitoring provider performance.
    /// - Throws: If required configuration keys are missing, if the file cannot be read, or if snapshot creation fails.
    public convenience init(
        snapshotType: Snapshot.Type = Snapshot.self,
        parsingOptions: Snapshot.ParsingOptions = .default,
        config: ConfigReader,
        logger: Logger = Logger(label: "ReloadingFileProvider"),
        metrics: any MetricsFactory = MetricsSystem.factory
    ) async throws {
        try await self.init(
            snapshotType: snapshotType,
            parsingOptions: parsingOptions,
            config: config,
            fileSystem: LocalCommonProviderFileSystem(),
            logger: logger,
            metrics: metrics
        )
    }

    /// Creates a reloading file provider using configuration from a reader.
    ///
    /// ## Configuration keys
    ///
    /// - `filePath` (string, required): The path to the configuration file to monitor.
    /// - `allowMissing` (bool, optional, default: false): A flag controlling how
    ///   the provider handles a missing file. When `false` (the default), if the file
    ///   is missing or malformed, throws an error. When `true`, if the file is missing,
    ///   treats it as empty. Malformed files still throw an error.
    /// - `pollIntervalSeconds` (int, optional, default: 15): How often to check for file
    ///   changes in seconds.
    ///
    /// - Parameters:
    ///   - snapshotType: The type of snapshot to create from the file contents.
    ///   - parsingOptions: Options used by the snapshot to parse the file data.
    ///   - config: A configuration reader that contains the required configuration keys.
    ///   - fileSystem: The file system implementation to use for reading the file.
    ///   - logger: The logger instance to use for this provider.
    ///   - metrics: The metrics factory to use for monitoring provider performance.
    /// - Throws: If required configuration keys are missing, if the file cannot be read, or if snapshot creation fails.
    internal convenience init(
        snapshotType: Snapshot.Type = Snapshot.self,
        parsingOptions: Snapshot.ParsingOptions,
        config: ConfigReader,
        fileSystem: some CommonProviderFileSystem,
        logger: Logger,
        metrics: any MetricsFactory
    ) async throws {
        try await self.init(
            snapshotType: snapshotType,
            parsingOptions: parsingOptions,
            filePath: config.requiredString(forKey: "filePath", as: FilePath.self),
            allowMissing: config.bool(forKey: "allowMissing", default: false),
            pollInterval: .seconds(config.int(forKey: "pollIntervalSeconds", default: 15)),
            fileSystem: fileSystem,
            logger: logger,
            metrics: metrics
        )
    }

    /// Creates a snapshot from the contents of a file.
    ///
    /// Swift 6.2 emits invalid SIL when `data.bytes` is passed to a throwing call directly
    /// in the initializer or in `reloadIfNeeded(logger:)`, which crashes compilers built with
    /// assertions, so the snapshot is created in this separate function instead.
    /// See https://github.com/swiftlang/swift/issues/85280.
    ///
    /// We can remove this when we stop supporting 6.2.
    ///
    /// - Parameters:
    ///   - snapshotType: The type of snapshot to create from the file contents.
    ///   - data: The file contents.
    ///   - providerName: The human-readable name of the provider.
    ///   - parsingOptions: Options used by the snapshot to parse the file data.
    /// - Returns: The parsed snapshot.
    /// - Throws: If snapshot creation fails.
    private static func makeSnapshot(
        snapshotType: Snapshot.Type,
        data: Data,
        providerName: String,
        parsingOptions: Snapshot.ParsingOptions
    ) throws -> AnySnapshot {
        try snapshotType.init(
            data: data.bytes,
            providerName: providerName,
            parsingOptions: parsingOptions
        )
    }

    /// Checks if the file has changed and reloads it if necessary.
    ///
    /// This method performs the core file monitoring logic by checking both the file's
    /// last modified timestamp and its resolved path (in case of symlinks). When it detects
    /// changes, it reloads the file contents, creates a new snapshot, and notifies
    /// any active watchers of the changes.
    ///
    /// - Parameters:
    ///   - logger: The logger to use during the reload operation.
    ///   - ignoringMissingFile: A flag that keeps the current state if the file is missing,
    ///     instead of treating the file as removed.
    /// - Throws: File system errors or snapshot creation errors.
    internal func reloadIfNeeded(logger: Logger, ignoringMissingFile: Bool = false) async throws {
        logger.debug("reloadIfNeeded started")
        defer {
            logger.debug("reloadIfNeeded finished")
        }

        let candidateSource: Storage.Source
        if let candidateRealPath = try await fileSystem.resolveSymlinks(atPath: filePath),
            let candidateTimestamp = try await fileSystem.lastModifiedTimestamp(atPath: candidateRealPath)
        {
            candidateSource = .file(lastModifiedTimestamp: candidateTimestamp, realFilePath: candidateRealPath)
        } else if ignoringMissingFile {
            logger.debug("File missing, not updating state")
            return
        } else {
            candidateSource = .missing
        }

        guard
            let originalSource =
                storage
                .withLock({ storage -> Storage.Source? in
                    let originalSource = storage.source

                    // Check if the source has changed
                    guard originalSource != candidateSource else {
                        logger.debug(
                            "File source unchanged, no reload needed",
                            metadata: originalSource.loggingMetadata(prefix: providerName)
                        )
                        return nil
                    }
                    return originalSource
                })
        else {
            // No changes detected.
            return
        }

        var summaryMetadata: Logger.Metadata = [:]
        summaryMetadata.merge(
            originalSource.loggingMetadata(prefix: "\(providerName).original"),
            uniquingKeysWith: { a, b in a }
        )
        summaryMetadata.merge(
            candidateSource.loggingMetadata(prefix: "\(providerName).candidate"),
            uniquingKeysWith: { a, b in a }
        )
        logger.debug(
            "File path or timestamp changed, reloading...",
            metadata: summaryMetadata
        )

        // Load new data outside the lock
        let newSnapshot: AnySnapshot
        let newFileSize: Int
        switch candidateSource {
        case .file(_, realFilePath: let realPath):
            guard let data = try await fileSystem.fileContents(atPath: realPath) else {
                // File was removed after checking metadata but before we loaded the data.
                // This is fine, we just exit this reload early and let the next reload
                // update internal state.
                logger.debug("File removed half-way through a reload, not updating state")
                return
            }
            newSnapshot = try Self.makeSnapshot(
                snapshotType: Snapshot.self,
                data: data,
                providerName: providerName,
                parsingOptions: parsingOptions
            )
            newFileSize = data.count
        case .missing:
            guard allowMissing else {
                // File was removed after initialization, but this provider doesn't allow
                // a missing file. Keep the old snapshot and throw an error.
                throw FileSystemError.fileNotFound(path: filePath)
            }
            newSnapshot = EmptyFileConfigSnapshot(providerName: providerName)
            newFileSize = 0
        }

        typealias ValueWatchers = [(
            AbsoluteConfigKey,
            Result<LookupResult, any Error>,
            [AsyncStream<Result<LookupResult, any Error>>.Continuation]
        )]
        typealias SnapshotWatchers = (AnySnapshot, [AsyncStream<AnySnapshot>.Continuation])
        guard
            let (valueWatchersToNotify, snapshotWatchersToNotify) =
                storage
                .withLock({ storage -> (ValueWatchers, SnapshotWatchers)? in

                    // Check if we lost the race with another caller
                    if storage.source != originalSource {
                        logger.debug("Lost race to reload file, not updating state")
                        return nil
                    }

                    // Update storage with new data
                    let oldSnapshot = storage.snapshot
                    storage.snapshot = newSnapshot
                    storage.source = candidateSource

                    var finalMetadata: Logger.Metadata = [
                        "\(providerName).fileSize": .stringConvertible(newFileSize)
                    ]
                    finalMetadata.merge(
                        candidateSource.loggingMetadata(prefix: providerName),
                        uniquingKeysWith: { a, b in a }
                    )
                    logger.debug(
                        "Successfully reloaded file",
                        metadata: finalMetadata
                    )

                    // Update metrics
                    metrics.reloadCounter.increment(by: 1)
                    metrics.fileSize.record(newFileSize)
                    metrics.watcherCount.record(storage.totalWatcherCount)

                    // Collect watchers to potentially notify
                    let valueWatchers = storage.valueWatchers.compactMap {
                        (key, watchers) -> (
                            AbsoluteConfigKey,
                            Result<LookupResult, any Error>,
                            [AsyncStream<Result<LookupResult, any Error>>.Continuation]
                        )? in
                        guard !watchers.isEmpty else { return nil }

                        // Get old and new values for this key
                        let oldValue = Result { try oldSnapshot.value(forKey: key, type: .string) }
                        let newValue = Result { try newSnapshot.value(forKey: key, type: .string) }

                        let didChange =
                            switch (oldValue, newValue) {
                            case (.success(let lhs), .success(let rhs)):
                                lhs != rhs
                            case (.failure, .failure):
                                false
                            default:
                                true
                            }

                        // Only notify if the value changed
                        guard didChange else {
                            return nil
                        }
                        return (key, newValue, Array(watchers.values))
                    }

                    let snapshotWatchers = (newSnapshot, Array(storage.snapshotWatchers.values))

                    // Notify watchers while holding the lock, so they receive changes in the order
                    // they were made
                    for (_, valueUpdate, watchers) in valueWatchers {
                        for watcher in watchers {
                            watcher.yield(valueUpdate)
                        }
                    }
                    for watcher in snapshotWatchers.1 {
                        watcher.yield(snapshotWatchers.0)
                    }
                    return (valueWatchers, snapshotWatchers)
                })
        else {
            logger.debug("Lost race with another caller, not modifying internal state")
            return
        }

        let totalWatchers = valueWatchersToNotify.map { $0.2.count }.reduce(0, +) + snapshotWatchersToNotify.1.count
        guard totalWatchers > 0 else {
            logger.debug("No watchers to notify")
            return
        }

        logger.debug(
            "Notified watchers of file changes",
            metadata: [
                "\(providerName).valueWatcherKeys": .array(valueWatchersToNotify.map { .string($0.0.description) }),
                "\(providerName).snapshotWatcherCount": .stringConvertible(snapshotWatchersToNotify.1.count),
                "\(providerName).totalWatcherCount": .stringConvertible(totalWatchers),
            ]
        )
    }
}

@available(Configuration 1.0, *)
extension ReloadingFileProvider.Storage.Source {
    /// Creates logging metadata for the source.
    /// - Parameter prefixString: A prefix to use in logging metadata keys.
    /// - Returns: A dictionary of metadata.
    fileprivate func loggingMetadata(prefix prefixString: String? = nil) -> Logger.Metadata {
        let renderedPrefix: String
        if let prefixString {
            renderedPrefix = "\(prefixString)."
        } else {
            renderedPrefix = ""
        }
        switch self {
        case .file(lastModifiedTimestamp: let timestamp, realFilePath: let realPath):
            return [
                "\(renderedPrefix)fileExists": "true",
                "\(renderedPrefix)timestamp": .stringConvertible(timestamp.formatted(.iso8601)),
                "\(renderedPrefix)realPath": .string(realPath.string),
            ]
        case .missing:
            return [
                "\(renderedPrefix)fileExists": "false"
            ]
        }
    }
}

@available(Configuration 1.0, *)
extension ReloadingFileProvider: CustomStringConvertible {
    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public var description: String {
        storage.withLock { $0.snapshot.description }
    }
}

@available(Configuration 1.0, *)
extension ReloadingFileProvider: CustomDebugStringConvertible {
    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public var debugDescription: String {
        storage.withLock { $0.snapshot.debugDescription }
    }
}

@available(Configuration 1.0, *)
extension ReloadingFileProvider: ConfigProvider {
    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public func value(forKey key: AbsoluteConfigKey, type: ConfigType) throws -> LookupResult {
        try storage.withLock { storage in
            try storage.snapshot.value(forKey: key, type: type)
        }
    }

    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public func fetchValue(
        forKey key: AbsoluteConfigKey,
        type: ConfigType
    ) async throws -> LookupResult {
        try await reloadIfNeeded(logger: logger)
        return try value(forKey: key, type: type)
    }

    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public func watchValue<Return: ~Copyable>(
        forKey key: AbsoluteConfigKey,
        type: ConfigType,
        updatesHandler: (_ updates: ConfigUpdatesAsyncSequence<Result<LookupResult, any Error>, Never>) async throws ->
            Return
    ) async throws -> Return {
        let (stream, continuation) = AsyncStream<Result<LookupResult, any Error>>
            .makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()

        // Add watcher and send initial value while holding the lock, so a reload can't send
        // a newer value first
        storage.withLock { storage in
            storage.valueWatchers[key, default: [:]][id] = continuation
            metrics.watcherCount.record(storage.totalWatcherCount)
            continuation.yield(
                Result {
                    try storage.snapshot.value(forKey: key, type: type)
                }
            )
        }
        defer {
            storage.withLock { storage in
                storage.valueWatchers[key]?[id] = nil
                // Drop the key once its last watcher is gone, so that the watchers don't keep
                // growing with every key ever watched
                if storage.valueWatchers[key]?.isEmpty == true {
                    storage.valueWatchers[key] = nil
                }
                metrics.watcherCount.record(storage.totalWatcherCount)
            }
        }

        return try await updatesHandler(.init(stream))
    }

    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public func snapshot() -> any ConfigSnapshot {
        storage.withLock { $0.snapshot }
    }

    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public func watchSnapshot<Return: ~Copyable>(
        updatesHandler: (_ updates: ConfigUpdatesAsyncSequence<any ConfigSnapshot, Never>) async throws -> Return
    ) async throws -> Return {
        let (stream, continuation) = AsyncStream<AnySnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()

        // Add watcher and send initial snapshot while holding the lock, so a reload can't send
        // a newer snapshot first
        storage.withLock { storage in
            storage.snapshotWatchers[id] = continuation
            metrics.watcherCount.record(storage.totalWatcherCount)
            continuation.yield(storage.snapshot)
        }
        defer {
            // Clean up watcher
            storage.withLock { storage in
                storage.snapshotWatchers[id] = nil
                metrics.watcherCount.record(storage.totalWatcherCount)
            }
        }

        return try await updatesHandler(.init(stream.map { $0 }))
    }
}

@available(Configuration 1.0, *)
extension ReloadingFileProvider: Service {

    /// An event that asks the provider to check the file for changes.
    internal enum ReloadTrigger: String, Sendable {
        // A periodic timer ticked.
        case tick

        // The process received the SIGHUP signal.
        case sighup

        // The file might have been written or replaced.
        case fileEvent
    }

    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public func run() async throws {
        guard !Task.isCancelled else { return }
        try await fileSystem.fileChanges(atPath: filePath) { fileEvents in
            try await run(fileEvents: fileEvents)
        }
    }

    /// Checks the file on every poll tick, SIGHUP, and file event.
    private func run(fileEvents: some AsyncSequence<Void, Never> & Sendable) async throws {
        let pollTicks = AsyncTimerSequence(interval: pollInterval, clock: .continuous).map { _ in ReloadTrigger.tick }
        let signals = await UnixSignalsSequence(trapping: .sighup)
        try await run(
            triggers: merge(
                pollTicks,
                signals.map { _ in ReloadTrigger.sighup },
                fileEvents.map { _ in ReloadTrigger.fileEvent }
            )
        )
    }

    /// Checks the file once per trigger until the sequence ends, the task is cancelled, or the service shuts down.
    internal func run<Triggers: AsyncSequence & Sendable>(triggers: Triggers) async throws
    where Triggers.Element == ReloadTrigger {
        logger.debug("File monitoring starting")
        defer {
            logger.debug("File monitoring stopping")
        }

        var counter = 1
        for try await trigger in triggers.cancelOnGracefulShutdown() {
            var checkLogger = logger
            checkLogger[metadataKey: "\(providerName).trigger"] = .string(trigger.rawValue)
            if case .tick = trigger {
                checkLogger[metadataKey: "\(providerName).poll.tick.number"] = .stringConvertible(counter)
            }
            checkLogger.debug("Reload check starting")
            defer {
                switch trigger {
                case .tick:
                    counter += 1
                    metrics.pollTickCounter.increment(by: 1)
                case .sighup:
                    metrics.sighupCounter.increment(by: 1)
                case .fileEvent:
                    metrics.fileEventCounter.increment(by: 1)
                }
                checkLogger.debug("Reload check stopping")
            }

            do {
                // A file event can arrive while the file is being replaced, so only polling and SIGHUP
                // treat a missing file as removed.
                try await reloadIfNeeded(logger: checkLogger, ignoringMissingFile: trigger == .fileEvent)
            } catch {
                checkLogger.debug(
                    "Reload check failed, will retry on next trigger",
                    metadata: [
                        "error": "\(error)"
                    ]
                )
                if case .tick = trigger {
                    metrics.pollTickErrorCounter.increment(by: 1)
                }
            }
        }
    }
}

#endif
