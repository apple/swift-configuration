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

import Testing
import ConfigurationTestingInternal
@testable import Configuration
import Foundation
import ConfigurationTesting
import Logging
import Metrics
import MetricsTestKit
import ServiceLifecycle
import Synchronization
import SystemPackage

@available(Configuration 1.0, *)
private func withTestProvider<R>(
    allowMissing: Bool = false,
    pollInterval: Duration = .seconds(1),
    body: (
        ReloadingFileProvider<TestSnapshot>,
        InMemoryFileSystem,
        FilePath,
        Date
    ) async throws -> R
) async throws -> R {
    try await withTestFileSystem { fileSystem, filePath, originalTimestamp in
        let provider = try await ReloadingFileProvider<TestSnapshot>(
            parsingOptions: .default,
            filePath: filePath,
            allowMissing: allowMissing,
            pollInterval: pollInterval,
            fileSystem: fileSystem,
            logger: .noop,
            metrics: NOOPMetricsHandler.instance
        )
        return try await body(provider, fileSystem, filePath, originalTimestamp)
    }
}

struct ReloadingFileProviderTests {

    @available(Configuration 1.0, *)
    @Test func config() async throws {
        // Test initialization using config reader
        let envProvider = InMemoryProvider(values: [
            "filePath": ConfigValue("/test/config.txt", isSecret: false),
            "pollIntervalSeconds": 30,
        ])
        let config = ConfigReader(provider: envProvider)

        try await withTestFileSystem { fileSystem, filePath, _ in
            let reloadingProvider = try await ReloadingFileProvider<TestSnapshot>(
                parsingOptions: .default,
                config: config,
                fileSystem: fileSystem,
                logger: .noop,
                metrics: NOOPMetricsHandler.instance
            )
            #expect(reloadingProvider.providerName == "ReloadingFileProvider<TestSnapshot>")
            #expect(reloadingProvider.description.contains("TestSnapshot"))
        }
    }

    @available(Configuration 1.0, *)
    @Test func metricLabels() async throws {
        let metrics = TestMetrics()
        try await withTestFileSystem { fileSystem, filePath, _ in
            _ = try await ReloadingFileProvider<TestSnapshot>(
                parsingOptions: .default,
                filePath: filePath,
                allowMissing: false,
                pollInterval: .seconds(1),
                fileSystem: fileSystem,
                logger: .noop,
                metrics: metrics
            )
        }
        let labels = Set(metrics.counters.map(\.label) + metrics.recorders.map(\.label))
        #expect(
            labels == [
                "reloadingfileprovider_testsnapshot_poll_ticks_total",
                "reloadingfileprovider_testsnapshot_sighups_total",
                "reloadingfileprovider_testsnapshot_file_events_total",
                "reloadingfileprovider_testsnapshot_poll_errors_total",
                "reloadingfileprovider_testsnapshot_reloads_total",
                "reloadingfileprovider_testsnapshot_reload_errors_total",
                "reloadingfileprovider_testsnapshot_file_size_bytes",
                "reloadingfileprovider_testsnapshot_watchers_active",
            ]
        )
    }

    @available(Configuration 1.0, *)
    @Test(arguments: [
        ("ReloadingFileProvider<JSONSnapshot>", "reloadingfileprovider_jsonsnapshot"),
        ("ReloadingFileProvider<🏴‍☠️Snapshot>", "reloadingfileprovider_snapshot"),
        ("ReloadingFileProvider<CaféSnapshot>", "reloadingfileprovider_caf_snapshot"),
        ("ReloadingFileProvider<My__Snapshot>", "reloadingfileprovider_my_snapshot"),
        ("ReloadingFileProvider<Outer.Snapshot>", "reloadingfileprovider_outer_snapshot"),
        ("ReloadingFileProvider<Wrapper<Snapshot2>>", "reloadingfileprovider_wrapper_snapshot2"),
        ("<<ReloadingFileProvider>>", "reloadingfileprovider"),
    ])
    func metricLabelPrefix(providerName: String, expectedPrefix: String) {
        #expect(ReloadingFileProviderMetrics.labelPrefix(providerName: providerName) == expectedPrefix)
    }

    @available(Configuration 1.0, *)
    @Test func testBasicManualReload() async throws {
        try await withTestProvider { provider, fileSystem, filePath, originalTimestamp in
            // Check initial values
            let result1 = try provider.value(forKey: ["key1"], type: .string)
            #expect(try result1.value?.content.asString == "value1")

            // Update file content
            fileSystem.update(
                filePath: filePath,
                timestamp: originalTimestamp.addingTimeInterval(1.0),
                contents: .file(
                    contents: """
                        key1=newValue1
                        key2=value2
                        """
                )
            )

            // Trigger reload
            try await provider.reloadIfNeeded(logger: .noop)

            // Check updated value
            let result2 = try provider.value(forKey: ["key1"], type: .string)
            #expect(try result2.value?.content.asString == "newValue1")
        }
    }

    @available(Configuration 1.0, *)
    @Test func signalTriggerReloadsFile() async throws {
        try await withTestProvider(pollInterval: .seconds(3_600)) { provider, fileSystem, filePath, timestamp in
            let (triggers, continuation) = AsyncStream<ReloadingFileProvider<TestSnapshot>.ReloadTrigger>.makeStream()

            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await provider.run(triggers: triggers) }
                defer { continuation.finish() }
                fileSystem.update(
                    filePath: filePath,
                    timestamp: timestamp.addingTimeInterval(1),
                    contents: .file(contents: "key1=updated")
                )
                continuation.yield(.sighup)

                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: .seconds(5))
                while clock.now < deadline {
                    let updated = try provider.value(forKey: ["key1"], type: .string)
                    if try updated.value?.content.asString == "updated" {
                        return
                    }
                    try await Task.sleep(for: .milliseconds(1))
                }
                Issue.record("Timed out waiting for the SIGHUP reload")
            }
        }
    }

    @available(Configuration 1.0, *)
    @Test func fileChangeReloadsFile() async throws {
        try await withTestProvider(pollInterval: .seconds(3_600)) { provider, fileSystem, filePath, timestamp in
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await provider.run() }
                defer { group.cancelAll() }

                // The provider might not be watching the file yet.
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: .seconds(5))
                var secondsLater = 1.0
                while clock.now < deadline {
                    fileSystem.update(
                        filePath: filePath,
                        timestamp: timestamp.addingTimeInterval(secondsLater),
                        contents: .file(contents: "key1=updated")
                    )
                    secondsLater += 1
                    try await Task.sleep(for: .milliseconds(10))
                    let updated = try provider.value(forKey: ["key1"], type: .string)
                    if try updated.value?.content.asString == "updated" {
                        return
                    }
                }
                Issue.record("Timed out waiting for the file change reload")
            }
        }
    }

    @available(Configuration 1.0, *)
    @Test(arguments: [
        (ReloadingFileProvider<TestSnapshot>.ReloadTrigger.tick, nil),
        (.sighup, nil),
        (.fileEvent, "value1"),
    ])
    func onlyFileEventsKeepValuesWhileFileIsMissing(
        trigger: ReloadingFileProvider<TestSnapshot>.ReloadTrigger,
        expectedValue: String?
    ) async throws {
        try await withTestProvider(allowMissing: true) { provider, fileSystem, filePath, _ in
            fileSystem.remove(filePath: filePath)
            let (triggers, continuation) = AsyncStream<ReloadingFileProvider<TestSnapshot>.ReloadTrigger>.makeStream()
            continuation.yield(trigger)
            continuation.finish()
            try await provider.run(triggers: triggers)

            let result = try provider.value(forKey: ["key1"], type: .string)
            #expect(try result.value?.content.asString == expectedValue)
        }
    }

    @available(Configuration 1.0, *)
    @Test func testBasicManualReloadMissingFile() async throws {
        try await withTestProvider { provider, fileSystem, filePath, originalTimestamp in
            // Check initial values
            let result1 = try provider.value(forKey: ["key1"], type: .string)
            #expect(try result1.value?.content.asString == "value1")

            // Remove file
            fileSystem.remove(filePath: filePath)

            // Trigger reload - should throw an error but keep the old contents
            let error = await #expect(throws: FileSystemError.self) {
                try await provider.reloadIfNeeded(logger: .noop)
            }
            guard case .fileNotFound(path: let errorFilePath) = error else {
                Issue.record("Unexpected error thrown: \(error)")
                return
            }
            #expect(errorFilePath == "/test/config.txt")

            // Check original value
            let result2 = try provider.value(forKey: ["key1"], type: .string)
            #expect(try result2.value?.content.asString == "value1")

            // Update to a new valid file
            fileSystem.update(
                filePath: filePath,
                timestamp: originalTimestamp.addingTimeInterval(1.0),
                contents: .file(
                    contents: """
                        key1=newValue1
                        key2=value2
                        """
                )
            )

            // Reload, no error thrown
            try await provider.reloadIfNeeded(logger: .noop)

            // Check new value
            let result3 = try provider.value(forKey: ["key1"], type: .string)
            #expect(try result3.value?.content.asString == "newValue1")
        }
    }

    @available(Configuration 1.0, *)
    @Test func testBasicManualReloadAllowMissing() async throws {
        try await withTestProvider(allowMissing: true) { provider, fileSystem, filePath, originalTimestamp in
            // Check initial values
            let result1 = try provider.value(forKey: ["key1"], type: .string)
            #expect(try result1.value?.content.asString == "value1")

            // Remove the file
            fileSystem.remove(filePath: filePath)

            // Trigger reload, no file found but allowMissing is enabled, so
            // leads to an empty provider
            try await provider.reloadIfNeeded(logger: .noop)

            // Check empty value
            let result2 = try provider.value(forKey: ["key1"], type: .string)
            #expect(result2.value == nil)

            // Update to a new valid file
            fileSystem.update(
                filePath: filePath,
                timestamp: originalTimestamp.addingTimeInterval(1.0),
                contents: .file(
                    contents: """
                        key1=newValue1
                        key2=value2
                        """
                )
            )

            // Reload
            try await provider.reloadIfNeeded(logger: .noop)

            // Check new value
            let result3 = try provider.value(forKey: ["key1"], type: .string)
            #expect(try result3.value?.content.asString == "newValue1")
        }
    }

    @available(Configuration 1.0, *)
    @Test func testBasicTimedReload() async throws {
        let filePath = FilePath("/test/config.txt")
        let originalTimestamp = Date(timeIntervalSince1970: 1_750_688_537)
        let fileSystem = InMemoryFileSystem(
            files: [
                filePath: .file(
                    timestamp: originalTimestamp,
                    contents: """
                        key1=value1
                        key2=value2
                        """
                )
            ]
        )
        let provider = try await ReloadingFileProvider<TestSnapshot>(
            parsingOptions: .default,
            filePath: filePath,
            allowMissing: false,
            pollInterval: .milliseconds(1),
            fileSystem: fileSystem,
            logger: .noop,
            metrics: NOOPMetricsHandler.instance
        )

        // Check initial values
        let result1 = try provider.value(forKey: ["key1"], type: .string)
        #expect(try result1.value?.content.asString == "value1")

        // Update file content
        fileSystem.update(
            filePath: filePath,
            timestamp: originalTimestamp.addingTimeInterval(1.0),
            contents: .file(
                contents: """
                    key1=newValue1
                    key2=value2
                    """
            )
        )

        // Run the service and actively poll until we see the change
        try await withThrowingTaskGroup { group in
            group.addTask {
                try await provider.run()
            }
            for _ in 1..<1000 {
                let result2 = try provider.value(forKey: ["key1"], type: .string)
                guard try result2.value?.content.asString == "newValue1" else {
                    try await Task.sleep(for: .milliseconds(1))
                    continue
                }
                // Got the new value, cancel the group and return
                group.cancelAll()
                return
            }
            Issue.record("Timed out waiting for the update")
        }
    }

    @available(Configuration 1.0, *)
    @Test func testSymlink_targetPathChanged() async throws {
        try await withTestProvider { provider, fileSystem, filePath, originalTimestamp in
            let targetPath1 = FilePath("/test/config1.txt")
            let targetPath2 = FilePath("/test/config2.txt")

            // Create two target files with the same timestamp
            let timestamp = Date(timeIntervalSince1970: 1000)
            fileSystem.update(
                filePath: targetPath1,
                timestamp: timestamp,
                contents: .file(
                    contents: """
                        key=target1
                        """
                )
            )
            fileSystem.update(
                filePath: targetPath2,
                timestamp: timestamp,
                contents: .file(
                    contents: """
                        key=target2
                        """
                )
            )

            // Create symlink pointing to first target
            fileSystem.update(
                filePath: filePath,
                timestamp: originalTimestamp,
                contents: .symlink(targetPath1)
            )
            try await provider.reloadIfNeeded(logger: .noop)

            // Check initial value (from target1)
            let result1 = try provider.value(forKey: ["key"], type: .string)
            #expect(try result1.value?.content.asString == "target1")

            // Change symlink to point to second target (with same timestamp)
            fileSystem.update(
                filePath: filePath,
                timestamp: originalTimestamp,
                contents: .symlink(targetPath2)
            )

            // Trigger reload - should detect the change even though timestamp is the same
            try await provider.reloadIfNeeded(logger: .noop)

            // Check updated value (from target2)
            let result2 = try provider.value(forKey: ["key"], type: .string)
            #expect(try result2.value?.content.asString == "target2")
        }
    }

    @available(Configuration 1.0, *)
    @Test func testSymlink_timestampChanged() async throws {
        try await withTestProvider { provider, fileSystem, filePath, originalTimestamp in
            let targetPath = FilePath("/test/config1.txt")

            // Create two target files with the same timestamp
            let timestamp = Date(timeIntervalSince1970: 1000)
            fileSystem.update(
                filePath: targetPath,
                timestamp: timestamp,
                contents: .file(
                    contents: """
                        key=target1
                        """
                )
            )

            // Create symlink pointing to first target
            fileSystem.update(
                filePath: filePath,
                timestamp: originalTimestamp,
                contents: .symlink(targetPath)
            )
            try await provider.reloadIfNeeded(logger: .noop)

            // Check initial value (from target1)
            let result1 = try provider.value(forKey: ["key"], type: .string)
            #expect(try result1.value?.content.asString == "target1")

            // Change symlink to point to second target (with same timestamp)
            fileSystem.update(
                filePath: targetPath,
                timestamp: timestamp.addingTimeInterval(1),
                contents: .file(
                    contents: """
                        key=target2
                        """
                )
            )

            // Trigger reload
            try await provider.reloadIfNeeded(logger: .noop)

            // Check updated value (from target2)
            let result2 = try provider.value(forKey: ["key"], type: .string)
            #expect(try result2.value?.content.asString == "target2")
        }
    }

    @available(Configuration 1.0, *)
    @Test func testWatchValue() async throws {
        try await withTestProvider { provider, fileSystem, filePath, originalTimestamp in
            let firstValueConsumed = TestFuture<Void>(name: "First value consumed")
            let updateReceived = TestFuture<String?>(name: "Update")

            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await provider.watchValue(forKey: ["key1"], type: .string) { updates in
                        var iterator = updates.makeAsyncIterator()

                        // First value (initial)
                        let first = try await iterator.next()
                        let firstValue = try first?.get().value?.content.asString
                        #expect(firstValue == "value1")
                        firstValueConsumed.fulfill(())

                        // Second value (after update)
                        let second = try await iterator.next()
                        updateReceived.fulfill(try second?.get().value?.content.asString)
                    }
                }

                _ = await firstValueConsumed.value

                // Update file
                fileSystem.update(
                    filePath: filePath,
                    timestamp: originalTimestamp.addingTimeInterval(1),
                    contents: .file(
                        contents: """
                            key1=value2
                            """
                    )
                )

                // Trigger reload
                try await provider.reloadIfNeeded(logger: .noop)

                // Wait for update
                let receivedValue = await updateReceived.value
                #expect(receivedValue == "value2")

                group.cancelAll()
            }
        }
    }
}

#endif
