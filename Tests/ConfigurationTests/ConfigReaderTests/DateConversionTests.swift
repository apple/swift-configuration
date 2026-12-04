//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftConfiguration open source project
//
// Copyright (c) 2026 Apple Inc. and the SwiftConfiguration project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftConfiguration project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import ConfigurationTestingInternal
import Foundation
import SystemPackage
import Testing
@testable import Configuration

struct DateConversionTests {

    /// 2025-01-01T00:00:00Z.
    static let newYear2025 = Date(timeIntervalSince1970: 1_735_689_600)

    @available(Configuration 1.0, *)
    @Test func unixSecondsConversion() async throws {
        let config = ConfigReader(
            provider: InMemoryProvider(
                values: [
                    "epoch": ConfigValue(0, isSecret: false),
                    "newYear": ConfigValue(1_735_689_600, isSecret: false),
                    "beforeEpoch": ConfigValue(-86_400, isSecret: false),
                    "max": ConfigValue(Int.max, isSecret: false),
                    "min": ConfigValue(Int.min, isSecret: false),
                    "array": ConfigValue([0, 1_735_689_600, -86_400], isSecret: false),
                ]
            )
        )
        let expectedArray = [
            Date(timeIntervalSince1970: 0),
            Self.newYear2025,
            Date(timeIntervalSince1970: -86_400),
        ]

        #expect(config.int(forKey: "epoch", as: Date.self) == Date(timeIntervalSince1970: 0))
        #expect(config.int(forKey: "newYear", as: Date.self) == Self.newYear2025)
        #expect(config.int(forKey: "beforeEpoch", as: Date.self) == Date(timeIntervalSince1970: -86_400))
        #expect(config.int(forKey: "max", as: Date.self) == Date(timeIntervalSince1970: TimeInterval(Int.max)))
        #expect(config.int(forKey: "min", as: Date.self) == Date(timeIntervalSince1970: TimeInterval(Int.min)))
        #expect(config.int(forKey: "missing", as: Date.self) == nil)
        #expect(try config.requiredInt(forKey: "newYear", as: Date.self) == Self.newYear2025)
        #expect(config.intArray(forKey: "array", as: Date.self) == expectedArray)
        #expect(try config.requiredIntArray(forKey: "array", as: Date.self) == expectedArray)

        #expect(try await config.fetchInt(forKey: "newYear", as: Date.self) == Self.newYear2025)
        #expect(try await config.fetchRequiredInt(forKey: "newYear", as: Date.self) == Self.newYear2025)
        #expect(try await config.fetchIntArray(forKey: "array", as: Date.self) == expectedArray)
        #expect(
            try await config.watchInt(forKey: "newYear", as: Date.self, updatesHandler: awaitFirst)
                == Self.newYear2025
        )
        #expect(
            try await config.watchIntArray(forKey: "array", as: Date.self, updatesHandler: awaitFirst)
                == expectedArray
        )

        let snapshot = config.snapshot()
        #expect(snapshot.int(forKey: "newYear", as: Date.self) == Self.newYear2025)
        #expect(try snapshot.requiredInt(forKey: "beforeEpoch", as: Date.self) == Date(timeIntervalSince1970: -86_400))
        #expect(snapshot.intArray(forKey: "array", as: Date.self) == expectedArray)
    }

    @available(Configuration 1.0, *)
    @Test func unixSecondsFromEnvironmentVariables() throws {
        let config = ConfigReader(
            provider: EnvironmentVariablesProvider(
                environmentVariables: [
                    "TOKEN_EXPIRY": "1735689600",
                    "TOKEN_HISTORY": "0,1735689600",
                ]
            )
        )

        #expect(config.int(forKey: "token.expiry", as: Date.self) == Self.newYear2025)
        #expect(
            config.intArray(forKey: "token.history", as: Date.self) == [
                Date(timeIntervalSince1970: 0), Self.newYear2025,
            ]
        )
        // Reading the same value as a string still requires an ISO 8601 date.
        #expect(config.string(forKey: "token.expiry", as: Date.self) == nil)
    }

    #if JSON
    @available(Configuration 1.0, *)
    @Test func unixSecondsFromJSONNumbers() async throws {
        let fileSystem = InMemoryFileSystem(files: [
            "/etc/config.json": .file(
                timestamp: .now,
                contents: #"{ "token": { "expiry": 1735689600, "history": [0, 1735689600] } }"#
            )
        ])
        let config = ConfigReader(
            provider: try await FileProvider<JSONSnapshot>(
                parsingOptions: .default,
                filePath: "/etc/config.json",
                allowMissing: false,
                fileSystem: fileSystem
            )
        )

        #expect(config.int(forKey: "token.expiry", as: Date.self) == Self.newYear2025)
        #expect(
            config.intArray(forKey: "token.history", as: Date.self) == [
                Date(timeIntervalSince1970: 0), Self.newYear2025,
            ]
        )
    }
    #endif

    #if YAML
    @available(Configuration 1.0, *)
    @Test func unixSecondsFromYAMLNumbers() async throws {
        let fileSystem = InMemoryFileSystem(files: [
            "/etc/config.yaml": .file(
                timestamp: .now,
                contents: """
                    token:
                      expiry: 1735689600
                      history:
                        - 0
                        - 1735689600
                    """
            )
        ])
        let config = ConfigReader(
            provider: try await FileProvider<YAMLSnapshot>(
                parsingOptions: .default,
                filePath: "/etc/config.yaml",
                allowMissing: false,
                fileSystem: fileSystem
            )
        )

        #expect(config.int(forKey: "token.expiry", as: Date.self) == Self.newYear2025)
        #expect(
            config.intArray(forKey: "token.history", as: Date.self) == [
                Date(timeIntervalSince1970: 0), Self.newYear2025,
            ]
        )
    }
    #endif

    @available(Configuration 1.0, *)
    @Test func configIntFloorsAndClamps() {
        #expect(Self.newYear2025.configInt == 1_735_689_600)
        #expect(Date(timeIntervalSince1970: 1_735_689_600.75).configInt == 1_735_689_600)
        #expect(Date(timeIntervalSince1970: -0.5).configInt == -1)
        #expect(Date(timeIntervalSince1970: -86_400.25).configInt == -86_401)
        #expect(Date(timeIntervalSince1970: 1e300).configInt == Int.max)
        #expect(Date(timeIntervalSince1970: -1e300).configInt == Int.min)
        #expect(Date(timeIntervalSince1970: .infinity).configInt == Int.max)
        #expect(Date(timeIntervalSince1970: -.infinity).configInt == Int.min)
        #expect(Date.distantPast.configInt == Int(Date.distantPast.timeIntervalSince1970))
        #expect(Date.distantFuture.configInt == Int(Date.distantFuture.timeIntervalSince1970))
    }

    @available(Configuration 1.0, *)
    @Test func defaultsAreReportedAsUnixSeconds() async throws {
        let accessReporter = TestAccessReporter()
        let config = ConfigReader(
            provider: InMemoryProvider(values: [:]),
            accessReporter: accessReporter
        )
        let fractional = Date(timeIntervalSince1970: 1_735_689_600.75)
        let farFuture = Date(timeIntervalSince1970: 1e300)

        #expect(config.int(forKey: "a", as: Date.self, default: fractional) == fractional)
        #expect(config.int(forKey: "b", as: Date.self, default: farFuture) == farFuture)
        #expect(
            config.intArray(forKey: "c", as: Date.self, default: [fractional, farFuture]) == [fractional, farFuture]
        )
        #expect(try await config.fetchInt(forKey: "d", as: Date.self, default: farFuture) == farFuture)
        #expect(
            try await config.watchInt(forKey: "e", as: Date.self, default: fractional, updatesHandler: awaitFirst)
                == fractional
        )
        #expect(config.snapshot().int(forKey: "f", as: Date.self, default: farFuture) == farFuture)

        let events = accessReporter.events
        try #require(events.count == 6)
        let expectedContents: [ConfigContent] = [
            .int(1_735_689_600),
            .int(Int.max),
            .intArray([1_735_689_600, Int.max]),
            .int(Int.max),
            .int(1_735_689_600),
            .int(Int.max),
        ]
        for (event, expectedContent) in zip(events, expectedContents) {
            #expect(event.conversionError == nil)
            #expect(try event.result.get()?.content == expectedContent)
        }
    }

    @available(Configuration 1.0, *)
    @Test func iso8601StringsAreUnchanged() throws {
        let config = ConfigReader(
            provider: InMemoryProvider(
                values: [
                    "plain": "2025-01-01T00:00:00Z",
                    "milliseconds": "2025-01-01T00:00:00.123Z",
                    "microseconds": "2025-01-01T00:00:00.123456Z",
                    "offset": "2025-01-01T05:30:00+05:30",
                    "fractionalOffset": "2025-01-01T05:30:00.5+05:30",
                    "unixSeconds": "1735689600",
                    "dateOnly": "2025-01-01",
                ]
            )
        )

        #expect(config.string(forKey: "plain", as: Date.self) == Self.newYear2025)
        #expect(config.string(forKey: "offset", as: Date.self) == Self.newYear2025)

        let milliseconds = try #require(config.string(forKey: "milliseconds", as: Date.self))
        #expect(abs(milliseconds.timeIntervalSince(Self.newYear2025) - 0.123) < 0.000_001)
        let microseconds = try #require(config.string(forKey: "microseconds", as: Date.self))
        #expect(abs(microseconds.timeIntervalSince(Self.newYear2025) - 0.123_456) < 0.000_001)
        let fractionalOffset = try #require(config.string(forKey: "fractionalOffset", as: Date.self))
        #expect(abs(fractionalOffset.timeIntervalSince(Self.newYear2025) - 0.5) < 0.000_001)

        #expect(config.string(forKey: "unixSeconds", as: Date.self) == nil)
        #expect(config.string(forKey: "dateOnly", as: Date.self) == nil)
    }
}
