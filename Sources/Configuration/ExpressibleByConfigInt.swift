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
public import FoundationEssentials
#else
public import Foundation
#endif

/// A protocol for types that can be initialized from configuration integer values.
///
/// Conform your custom types to this protocol to enable automatic conversion when using
/// the `as:` parameter with configuration reader methods such as ``ConfigReader/int(forKey:as:isSecret:fileID:line:)-11fn2``.
///
/// > Tip: If your type is an integer-based enum, you don't need to explicitly conform it to
/// > ``ExpressibleByConfigInt``, as the same conversions work for types
/// > that conform to `RawRepresentable` with a `BinaryInteger` raw value automatically.
/// > Conversion is exact, so configuration values outside the raw type's range aren't accepted.
/// > Because providers return integer values as `Int`, raw values must also be representable as an `Int`.
///
/// If a type conforms to both ``ExpressibleByConfigInt`` and `RawRepresentable` with a `BinaryInteger` raw value,
/// reader methods convert it using ``init(configInt:)`` and ``configInt`` instead of its raw value.
///
/// ## Custom types
///
/// For other custom types, conform to the protocol ``ExpressibleByConfigInt`` by providing a failable initializer
/// and the `configInt` property:
///
/// ```swift
/// struct MyDuration: ExpressibleByConfigInt {
///     let duration: Duration
///
///     var configInt: Int {
///         duration.components.0
///     }
///
///     init?(configInt: Int) {
///         self.duration = .seconds(configInt)
///     }
/// }
///
/// // Now you can use it with automatic conversion
/// let config = ConfigReader(provider: EnvironmentVariablesProvider())
/// let dbTimeout = config.int(forKey: "database.timeout", as: MyDuration.self)
/// ```
///
/// ## Built-in conformances
///
/// The following types already conform to ``ExpressibleByConfigInt``:
/// - `Swift.Duration` - Converts from an integer value to a duration measured in seconds.
/// - `Foundation.Date` - Converts from a Unix timestamp, the number of seconds since 00:00:00 UTC on 1 January 1970.
@available(Configuration 1.0, *)
public protocol ExpressibleByConfigInt: CustomStringConvertible {

    /// Creates an instance from a configuration integer value.
    ///
    /// - Parameter configInt: The integer value from the configuration provider.
    init?(configInt: Int)

    /// The underlying raw integer value.
    var configInt: Int { get }
}

@available(Configuration 1.0, *)
extension ExpressibleByConfigInt {
    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public var description: String {
        "\(configInt)"
    }
}

@available(Configuration 1.0, *)
extension Duration: ExpressibleByConfigInt {
    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public var configInt: Int {
        .init(components.seconds)
    }

    // swift-format-ignore: AllPublicDeclarationsHaveDocumentation
    public init?(configInt: Int) {
        self = .seconds(configInt)
    }
}

@available(Configuration 1.0, *)
extension Date: ExpressibleByConfigInt {
    /// The date as a Unix timestamp, in whole seconds since 00:00:00 UTC on 1 January 1970.
    ///
    /// Fractional seconds are rounded down, and dates outside the range of `Int`
    /// are clamped to `Int.min` or `Int.max`.
    public var configInt: Int {
        let seconds = timeIntervalSince1970.rounded(.down)
        if let configInt = Int(exactly: seconds) {
            return configInt
        }
        return seconds < 0 ? .min : .max
    }

    /// Creates a date from a Unix timestamp, in seconds since 00:00:00 UTC on 1 January 1970.
    ///
    /// - Parameter configInt: The number of seconds since 00:00:00 UTC on 1 January 1970.
    ///   Negative values represent dates before 1970.
    public init?(configInt: Int) {
        self.init(timeIntervalSince1970: TimeInterval(configInt))
    }
}
