<!--
SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
-->

# OSMO Helm Chart

The `osmo` chart is the unified OSMO deployment entry point. This initial
version directly owns the control-plane service and gateway templates. It does
not depend on the legacy `service` chart.

The supported `split-plane-control` profile installs the API, UI, router,
worker, logger, agent, delayed-job monitor, and standalone OSMO gateway. It
uses operator-managed PostgreSQL, Valkey, object storage, and Kubernetes
Secrets. Compute-plane workloads, embedded dependencies, generated Secrets,
Gateway API exposure, and Ingress exposure are rejected until implemented.

## Values layout

- `planes` selects the OSMO plane.
- `embeddedDependencies` selects chart-owned supporting systems.
- `externalDependencies` contains typed connection information.
- `services` configures OSMO application services.
- `gateway` configures Envoy and gateway-adjacent services.
- `exposure` describes the public URL and edge ownership.
- `secrets` contains typed references to operator-owned Kubernetes Secrets.
- `configuration` contains shared OSMO domain configuration.
- `image`, `imagePullSecrets`, `commonLabels`, `commonAnnotations`, and
  `podDefaults` provide shared workload defaults.

Service images inherit the top-level registry, repository prefix, tag, and
pull policy. A component can override these beneath its own `image` block.
Maps merge with shared defaults and component lists replace inherited lists.

## Control-plane installation

Create an environment values file containing the external endpoints and
Secret references:

```yaml
exposure:
  mode: external
  baseUrl: https://osmo.example.com

externalDependencies:
  postgresql:
    host: postgresql.example.com
    port: 5432
    database: osmo
    username: osmo
  valkey:
    host: valkey.example.com
    port: 6379
    database: 0
  objectStorage:
    endpoint: https://s3.example.com
    region: us-east-1
    buckets:
      workflows: osmo-workflows
      logs: osmo-logs
      apps: osmo-apps

secrets:
  postgresql:
    existingSecret: osmo-postgresql
  valkey:
    existingSecret: osmo-valkey
  objectStorage:
    existingSecret: osmo-object-storage
  masterEncryptionKey:
    existingSecret: osmo-master-encryption-key
  oauthClientSecret:
    existingSecret: osmo-oauth-client
  oauthCookieSecret:
    existingSecret: osmo-oauth-cookie
```

Install the chart by layering the environment values after the profile:

```bash
helm upgrade --install osmo deployments/charts/osmo \
  --namespace osmo \
  --create-namespace \
  -f deployments/charts/osmo/profiles/split-plane-control.yaml \
  -f <environment-values.yaml> \
  --wait \
  --timeout 25m
```

## Existing Secret contract

The same Kubernetes Secret may satisfy several logical blocks, or each block
may reference a separate Secret. The defaults expect these keys:

| Values block | Default key | Consumer |
| --- | --- | --- |
| `secrets.postgresql` | `db-password` | PostgreSQL clients |
| `secrets.valkey` | `redis-password` | Valkey clients |
| `secrets.objectStorage` | `object-storage.yaml` | Workflow data, logs, and apps |
| `secrets.masterEncryptionKey` | `mek.yaml` | OSMO encryption-key configuration |
| `secrets.defaultAdmin` | `password` | Optional administrator bootstrap |
| `secrets.oauthClientSecret` | `client_secret` | OAuth2 proxy client authentication |
| `secrets.oauthCookieSecret` | `cookie_secret` | OAuth2 proxy session-cookie encryption |

Each logical credential has its own Secret name and key, so operators can
co-locate credentials or manage and rotate them independently. The chart only
reads operator-owned Secrets in `existingSecret` mode. The only chart-created
credentials are an explicitly enabled development backend token and the target
of the one-time MEK migration described below. Neither path renders credential values.
Set the matching `rolloutNonce` to a new non-secret value after an external
Secret is rotated so the consuming pods restart and read the new value.

When PostgreSQL or Valkey uses a private CA, enable TLS in the matching
`externalDependencies` block and reference the CA Secret there. The Valkey
`caKey` must hold a complete PEM trust bundle, including the public or system
roots used by other HTTPS endpoints; OSMO's Python services consume that bundle
through `SSL_CERT_FILE`. The default Valkey key is `ca-bundle.crt`.

## Migrating a legacy MEK ConfigMap

The MEK is identity-critical: replacing it without retaining the old key makes
existing encrypted values unreadable. Before upgrading, save the legacy MEK in
a restricted directory and take a database backup:

```bash
backup_directory=$(mktemp -d)
chmod 700 "$backup_directory"
kubectl --namespace osmo get configmap mek-config \
  -o 'jsonpath={.data.mek\.yaml}' > "$backup_directory/mek.yaml"
chmod 600 "$backup_directory/mek.yaml"
pg_dump --format=custom --file="$backup_directory/osmo.pgdump" osmo
```

Protect both files as production secrets. Then configure the target Secret and
enable migration for one upgrade:

```yaml
secrets:
  masterEncryptionKey:
    existingSecret: osmo-master-encryption-key
    migration:
      enabled: true
      sourceConfigMap:
        name: mek-config
        key: mek.yaml
```

The pre-upgrade hook copies the ConfigMap value byte-for-byte into the target
Secret. It refuses to overwrite a different target, never generates a
replacement MEK, and retains the ConfigMap for rollback. Verify the rollout
and run a representative workflow that consumes an existing database-backed
credential before disabling `migration.enabled`. Keep both backups through the
rollback window. If both source and target are lost, restore and retry without
generating a new MEK:

```bash
kubectl --namespace osmo create configmap mek-config \
  --from-file=mek.yaml="$backup_directory/mek.yaml" \
  --dry-run=client -o yaml | kubectl apply -f -
helm upgrade osmo ./deployments/charts/osmo --namespace osmo \
  --reuse-values --set secrets.masterEncryptionKey.migration.enabled=true
```

Restore the matching database backup first if the database also changed or was
lost. MEK rotation is separate: add the new key, retain every key still
referenced by encrypted data, update `currentMek`, and change `rolloutNonce`.

## Backend API tokens

PR #1275's backend authentication mounts one directory per credential into the
API service. Production environments must reference an operator-owned Secret:

```yaml
services:
  backendApiTokens:
    enabled: true
    credentials:
    - name: default
      existingSecret:
        name: osmo-backend-token-default
```

Each Secret must contain a 43- or 64-character URL-safe token under `token`.
During rotation it may also retain the prior value under `previous-token`.
After an external rotation, change `rolloutNonce` to restart the API service.

For single-cluster development only, `managedSecret` runs a Kubernetes hook
that creates the token directly in the cluster. The token is not rendered into
Helm output or stored in release state. Installs generate a missing token;
upgrades fail if it is missing instead of silently replacing the credential.
Use `existingSecret` for production and externally managed lifecycles.

## Exposure

`exposure.mode: external` renders the internal OSMO gateway and no public edge
resource. The control profile keeps that Service at `ClusterIP`; an
operator-managed, authenticating proxy is responsible for forwarding HTTP and
WebSocket traffic to it. Do not expose the profile's gateway directly without
adding the intended authentication layer. For local verification:

```bash
kubectl --namespace osmo port-forward service/osmo-gateway 8080:80
curl http://127.0.0.1:8080/api/version
```
