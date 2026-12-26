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

import Configuration
import SystemPackage

/// Reads secrets that Kubernetes mounts as individual files in a directory.
///
/// When a Kubernetes `Secret` is mounted as a volume, each key becomes a
/// file in the mount directory: for example, the key `database-password`
/// becomes a file named `database-password` whose contents are the secret
/// value. `DirectoryFilesProvider` reads every file in the directory and
/// maps dashes in file names to dots in configuration keys, so that file
/// is available as `database.password`. The provider follows symlinks,
/// which is how Kubernetes atomically updates mounted secrets.
///
/// This example reads three required secrets and prints only their
/// character counts, so the values themselves never appear in the output.
@main
struct KubernetesSecrets {
    static func main() async throws {
        let directoryPath = CommandLine.arguments.dropFirst().first ?? "secrets"

        let provider = try await DirectoryFilesProvider(
            directoryPath: FilePath(directoryPath),
            secretsSpecifier: .all
        )
        let config = ConfigReader(provider: provider)

        let username = try config.requiredString(forKey: "database.username", isSecret: true)
        let password = try config.requiredString(forKey: "database.password", isSecret: true)
        let token = try config.requiredString(forKey: "api.token", isSecret: true)

        print("database.username: \(username.count) characters (redacted)")
        print("database.password: \(password.count) characters (redacted)")
        print("api.token: \(token.count) characters (redacted)")
        print(provider.debugDescription)
    }
}
