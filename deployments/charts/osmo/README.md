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
uses operator-managed PostgreSQL and object storage and can use either an
embedded Valkey dependency or an external Valkey endpoint. Compute-plane
workloads, the other embedded dependencies, Gateway API exposure, and Ingress
exposure are rejected until implemented.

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

Run `helm dependency build deployments/charts/osmo` before installing from a
source checkout. The chart pins the official `valkey/valkey` chart at `0.11.0`
(Valkey `9.1.1`). A packaged OSMO chart already contains the dependency.

## Embedded Valkey

Embedded Valkey is disabled by default. Enabling it automatically points all
OSMO services, the OAuth2 session store, and gateway rate limiting at the
dependency's primary Service on port 6379 and database 0. The production
defaults enable ACL authentication, append-only persistence with `everysec`
fsync, an 8 GiB retained `ReadWriteOnce` PVC, readiness/startup/liveness
probes, resource requests and limits, a same-namespace ingress NetworkPolicy,
and hardened non-root security contexts.

For a retained chart-generated password, add these values after the control
profile and environment values:

```yaml
embeddedDependencies:
  valkey:
    enabled: true

externalDependencies:
  valkey:
    host: ''
    tls:
      enabled: false

secrets:
  valkey:
    generate: true
    existingSecret: ''
    keys:
      password: redis-password
```

The generated Secret is named `<release>-valkey-credentials`. Helm reuses its
live password during upgrades, and the `helm.sh/resource-policy: keep`
annotation retains it during uninstall. Back up the Secret through an approved
secret-management process; losing it makes the retained Valkey data
inaccessible to OSMO until the credential is restored.

For an operator-managed password, configure the same Secret once with a YAML
anchor so OSMO and the upstream chart cannot drift:

```yaml
embeddedDependencies:
  valkey:
    enabled: true

externalDependencies:
  valkey:
    host: ''
    tls:
      enabled: false

secrets:
  valkey:
    generate: false
    existingSecret: &embeddedValkeySecret osmo-embedded-valkey
    keys:
      password: redis-password

valkey:
  auth:
    usersExistingSecret: *embeddedValkeySecret
```

Create that Secret in the release namespace before installation. It must
contain the configured password key. Inline ACL passwords and raw ACL
configuration are rejected so credentials are not stored in values or release
manifests. Embedded TLS is not supported by this integration; use an external
TLS endpoint when transport encryption is required.

### Persistence, recovery, and upgrades

The default standalone topology has one writable primary. Kubernetes recreates
the pod after a container or pod failure and mounts the same PVC before the
Service becomes Ready again. During that interval OSMO's Valkey-dependent
operations are unavailable. Long-running clients reconnect; processes that
exit on connection loss, such as the delayed-job monitor, are restarted by
Kubernetes and resume after Valkey is Ready. A node failure additionally waits
for the storage provider to detach and reattach the `ReadWriteOnce` volume.
This is restart-based recovery, not automatic failover.

The PVC is retained on uninstall. Take storage snapshots or filesystem-level
backups according to the storage provider's consistency guidance before chart,
storage, or major Valkey upgrades. A lost or corrupted PVC cannot be rebuilt by
Helm. Restore it from a snapshot or backup, then reinstall with the original
credential Secret. Review upstream release notes before changing the pinned
chart or Valkey image version.

Use ordinary Helm upgrades; the standalone Deployment uses `Recreate` so two
pods never contend for the same `ReadWriteOnce` volume:

```bash
helm dependency build deployments/charts/osmo
helm upgrade --install osmo deployments/charts/osmo \
  --namespace osmo \
  -f deployments/charts/osmo/profiles/split-plane-control.yaml \
  -f <environment-values.yaml> \
  --wait \
  --timeout 25m
```

Set `valkey.dataStorage.requestedSize` and
`valkey.dataStorage.className` to select standalone capacity and storage class.
For replication mode, use `valkey.replica.persistence.size` and
`valkey.replica.persistence.storageClass`. Treat PVC size changes according to
the selected CSI driver's expansion support. An upgrade using generated
credentials fails if the retained Secret or configured password key is missing;
restore the original credential rather than allowing an implicit rotation.

Standalone mode does not scale horizontally. The upstream dependency can be
configured before initial deployment with `valkey.replica.enabled=true`; the
OSMO defaults then create one fixed primary plus two replicas, one retained PVC
per pod, a disruption budget, and a minimum-one-healthy-replica write-safety
threshold. Replicas provide data redundancy and a separate read Service, but
OSMO continues using the fixed primary Service. The chart does not include
Sentinel and does not promote a replica when the primary fails. Changing an
existing installation between standalone and replication modes changes the
workload and PVC model and requires a planned data migration.

Use an externally operated Valkey service when the required availability model
includes automatic primary promotion, multi-zone failover, managed backups, or
embedded transport encryption.

## Existing Secret contract

The same Kubernetes Secret may satisfy several logical blocks, or each block
may reference a separate Secret. The defaults expect these keys:

| Values block | Default key | Consumer |
| --- | --- | --- |
| `secrets.postgresql` | `db-password` | PostgreSQL clients |
| `secrets.valkey` | `redis-password` | Valkey clients |
| `secrets.objectStorage` | `object-storage.yaml` | Workflow data, logs, and apps |
| `secrets.masterEncryptionKey` | `mek.yaml` | OSMO encryption-key configuration |

Except for explicitly generated embedded Valkey credentials, the chart only
reads operator-owned Secrets and does not create, mutate, or delete them. When
external PostgreSQL or Valkey uses a private CA, enable TLS in the matching
`externalDependencies` block and reference the CA Secret there. The Valkey
`caKey` must hold a complete PEM trust bundle, including the public or system
roots used by other HTTPS endpoints; OSMO's Python services consume that bundle
through `SSL_CERT_FILE`. The default Valkey key is `ca-bundle.crt`.

## External Valkey

Keep `embeddedDependencies.valkey.enabled=false` and configure
`externalDependencies.valkey` plus `secrets.valkey.existingSecret` as shown in
the control-plane example. In this mode the OSMO release renders no Valkey
Deployment, StatefulSet, Service, ServiceAccount, NetworkPolicy, Secret, or
PVC. External TLS remains supported through
`externalDependencies.valkey.tls`; generated credentials are intentionally
limited to embedded mode because this chart cannot provision users on an
external service.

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
