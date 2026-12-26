# Kubernetes Secrets Example

> [!IMPORTANT]
> This example is not production-ready. The values under `secrets/` and in `deploy/secret.yaml` are placeholders for demonstration only; never commit real secrets to source control.

## Overview

Kubernetes can mount a `Secret` as a volume, where each key in the secret becomes an individual file in a directory. For example, a secret with the keys `database-username`, `database-password`, and `api-token` mounted at `/var/run/secrets/app` produces three files with those names.

`DirectoryFilesProvider` reads such a directory: each file name becomes a configuration key, with dashes mapped to dots, so `database-username` is read as `database.username` and `api-token` as `api.token`. The provider follows symlinks, which matters because Kubernetes updates mounted secrets by atomically swapping symlinked files. Marking values as secret with `isSecret: true` keeps them redacted in the provider's debug description and other diagnostics.

## What it does

The executable reads three required secrets — `database.username`, `database.password`, and `api.token` — and prints only the character count of each value, never the value itself. It also prints the provider's debug description, in which the secret values are redacted.

## Running locally

From this directory, run:

```sh
swift run KubernetesSecrets
```

This reads the placeholder files in the bundled `secrets/` directory. Expected output:

```text
database.username: 12 characters (redacted)
database.password: 20 characters (redacted)
api.token: 18 characters (redacted)
```

followed by the provider's debug description with the values redacted.

To read secrets from a different directory, pass its path as an argument:

```sh
swift run KubernetesSecrets /var/run/secrets/app
```

## Deploying to Kubernetes

`deploy/secret.yaml` contains an example `Secret` named `app-secrets` with placeholder values, plus a commented pod spec fragment. Apply the secret with:

```sh
kubectl apply -f deploy/secret.yaml
```

Then mount it into your pod as a volume and pass the mount path to the executable:

```yaml
volumes:
  - name: app-secrets
    secret:
      secretName: app-secrets
containers:
  - name: app
    volumeMounts:
      - name: app-secrets
        mountPath: /var/run/secrets/app
        readOnly: true
```

Replace the placeholder values with real secrets managed outside source control before using this in any real deployment.
