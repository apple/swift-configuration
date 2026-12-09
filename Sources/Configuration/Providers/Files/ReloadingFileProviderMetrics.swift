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
import Metrics

/// Metrics for reloading file providers.
///
/// This type provides standardized metrics for file-based providers that support hot reloading.
internal struct ReloadingFileProviderMetrics {

    /// Counter for poll tick operations.
    ///
    /// This counter increments each time the provider checks the file's timestamp
    /// during its polling cycle, regardless of whether a reload was needed.
    let pollTickCounter: Counter

    /// Counter for SIGHUP-triggered checks.
    ///
    /// This counter increments each time the provider checks the file in response
    /// to SIGHUP, regardless of whether a reload was needed.
    let sighupCounter: Counter

    /// Counter for checks triggered by file system events.
    ///
    /// This counter increments each time the provider checks the file in response
    /// to a file system event, regardless of whether a reload was needed.
    let fileEventCounter: Counter

    /// Counter for poll tick errors.
    ///
    /// This counter increments when timestamp checking fails due to file system
    /// errors, permission issues, or other problems during polling.
    let pollTickErrorCounter: Counter

    /// Counter for successful reload operations.
    ///
    /// This counter increments each time the provider successfully reloads and
    /// parses the configuration file after detecting changes.
    let reloadCounter: Counter

    /// Counter for reload operation errors.
    ///
    /// This counter increments when file reloading fails due to parsing errors,
    /// file system issues, or other problems during the reload process.
    let reloadErrorCounter: Counter

    /// Gauge for current file size in bytes.
    ///
    /// This gauge tracks the size of the configuration file and is updated
    /// after each successful reload operation.
    let fileSize: Gauge

    /// Gauge for active watcher count.
    ///
    /// This gauge tracks the total number of active value and snapshot watchers
    /// currently registered with the provider.
    let watcherCount: Gauge

    /// Creates metrics for a reloading file provider.
    ///
    /// The metrics are created with standardized labels that start with the provider
    /// name to distinguish between different provider types (JSON, YAML, and so on.)
    ///
    /// - Parameters:
    ///   - factory: The metrics factory to use for creating metric instances.
    ///   - providerName: The name of the provider. For example: "ReloadingFileProvider<JSONSnapshot>".
    init(factory: any MetricsFactory, providerName: String) {
        let prefix = Self.labelPrefix(providerName: providerName)
        self.pollTickCounter = Counter(label: "\(prefix)_poll_ticks_total", factory: factory)
        self.sighupCounter = Counter(label: "\(prefix)_sighups_total", factory: factory)
        self.fileEventCounter = Counter(label: "\(prefix)_file_events_total", factory: factory)
        self.pollTickErrorCounter = Counter(label: "\(prefix)_poll_errors_total", factory: factory)
        self.reloadCounter = Counter(label: "\(prefix)_reloads_total", factory: factory)
        self.reloadErrorCounter = Counter(label: "\(prefix)_reload_errors_total", factory: factory)
        self.fileSize = Gauge(label: "\(prefix)_file_size_bytes", factory: factory)
        self.watcherCount = Gauge(label: "\(prefix)_watchers_active", factory: factory)
    }

    /// Returns the start of every metric label for a provider with the given name.
    ///
    /// The name is lowercased, and each run of characters other than ASCII letters and digits,
    /// such as the angle brackets around the snapshot type, collapses into a single underscore, as
    /// neither OpenTelemetry instrument names nor classic Prometheus metric names allow them.
    /// Such runs at the start and end of the name are removed.
    /// For example, `ReloadingFileProvider<JSONSnapshot>` becomes `reloadingfileprovider_jsonsnapshot`.
    ///
    /// - Parameter providerName: The name of the provider.
    /// - Returns: The prefix for the provider's metric labels.
    static func labelPrefix(providerName: String) -> String {
        var prefix = ""
        var needsSeparator = false
        for character in providerName.lowercased() {
            guard character.isASCII, character.isLetter || character.isNumber else {
                needsSeparator = !prefix.isEmpty
                continue
            }
            if needsSeparator {
                prefix.append("_")
                needsSeparator = false
            }
            prefix.append(character)
        }
        return prefix
    }
}

#endif
