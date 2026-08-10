<!--
SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
-->

# OSMO Helm Chart

The `osmo` chart is the unified OSMO deployment entry point.

The chart currently deploys the OSMO control-plane services and gateway.
Object storage can use either an external S3-compatible service or the chart's
opt-in SeaweedFS dependency. Compute-plane workloads and other embedded
dependencies will be added in future work.

## Install the control plane

Create an environment values file containing the external endpoints and
Secret references:

```yaml
externalUrl: https://osmo.example.com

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

## Optional configuration

- Configure component images and registry credentials under `global`,
  `runtimeImage`, and each component's `image` block.
- Configure replicas, autoscaling, resources, disruption budgets, scheduling,
  security contexts, probes, volumes, and ServiceAccounts under `services`,
  `gateway`, and `podDefaults`.
- Enable Prometheus Operator PodMonitors with `monitoring.podMonitor.enabled`.
- Apply shared resource metadata with `commonLabels` and `commonAnnotations`.
- Supply OSMO application configuration under `configuration`.

See [`values.yaml`](values.yaml) for the complete configuration reference.

## Secrets

The same Kubernetes Secret may satisfy several logical blocks, or each block
may reference a separate Secret. The defaults expect these keys:

| Values block | Default key | Consumer |
| --- | --- | --- |
| `secrets.postgresql` | `db-password` | PostgreSQL clients |
| `secrets.valkey` | `redis-password` | Valkey clients |
| `secrets.objectStorage` | `object-storage.yaml` | Workflow data, logs, and apps |
| `secrets.masterEncryptionKey` | `mek.yaml` | OSMO encryption-key configuration |

The chart does not mutate or delete referenced existing Secrets. Generated
embedded object-storage credentials are the exception described below. When
PostgreSQL or Valkey uses a private CA, enable TLS in the matching
`externalDependencies` block and reference the CA Secret there. The Valkey
`caKey` must hold a complete PEM trust bundle, including the public or system
roots used by other HTTPS endpoints; OSMO's Python services consume that bundle
through `SSL_CERT_FILE`. The default Valkey key is `ca-bundle.crt`.

## Embedded S3-compatible storage

The chart pins SeaweedFS chart `4.41.0` (SeaweedFS `4.41`) and commits the
dependency archive, so installation does not depend on the upstream chart
repository. SeaweedFS is disabled by default. To replace only the external
object-storage dependency, layer this over the control-plane values:

```yaml
embeddedDependencies:
  objectStorage:
    enabled: true

secrets:
  objectStorage:
    generate: true
    existingSecret: ''

# Make this unique if more than one release shares a namespace.
seaweedfs:
  global:
    seaweedfs:
      serviceAccountName: osmo-seaweedfs
```

The PostgreSQL, Valkey, master-encryption-key, `externalUrl`, and component
image values are still required. The external object-storage endpoint and
bucket values are ignored in this mode. Enabling the dependency provisions a `10Gi`
`ReadWriteOnce` PVC, starts the all-in-one S3 endpoint, creates
`osmo-workflows`, `osmo-logs`, and `osmo-apps` idempotently, and configures
OSMO to use the release-scoped in-cluster endpoint. Override
`seaweedfs.allInOne.data.size` and `storageClass` before installation when the
cluster default is unsuitable. Bucket names can be changed in
`seaweedfs.allInOne.s3.createBuckets`; keep the workflows, logs, apps order.

Generated credentials follow the retained bootstrap pattern: a least-privilege
pre-install hook creates `<release>-seaweedfs-s3-secret` directly through the
Kubernetes API. Credential values are not rendered by Helm or stored in Helm
release state. Reinstall preserves the Secret. An upgrade fails if it is
missing instead of silently rotating credentials; restore the Secret, then
retry. The generated Secret and retained PVC are intentionally not removed by
`helm uninstall`.

To supply credentials instead, create one Secret with both keys below:

| Key | Content |
| --- | --- |
| `object-storage.yaml` | YAML containing `access_key_id`, `access_key`, and `addressing_style: path` |
| `seaweedfs_s3_config` | SeaweedFS S3 identity JSON granting the matching identity `Admin`, `Read`, and `Write` |

Then configure the same Secret in the parent and dependency values:

```yaml
embeddedDependencies:
  objectStorage:
    enabled: true
secrets:
  objectStorage:
    generate: false
    existingSecret: osmo-seaweedfs-s3
seaweedfs:
  allInOne:
    s3:
      existingConfigSecret: osmo-seaweedfs-s3
```

The chart rejects mismatched names because OSMO and SeaweedFS must read the
same identity. Existing Secrets are never created, changed, or deleted by the
chart.

### Availability, data protection, and scaling

The default all-in-one topology is persistent but **not highly available**.
It uses one pod and a `Recreate` update strategy. Do not increase
`allInOne.replicas` on a `ReadWriteOnce` volume; use the distributed topology
instead.

[`embedded-seaweedfs-ha-values.yaml`](embedded-seaweedfs-ha-values.yaml) is a
render-tested production-oriented starting point. It uses three masters,
three persistent volume servers, two filers, two S3 gateways, pod
anti-affinity, and `001` data replication. Multiple filers require one shared
metadata database; the example disables local LevelDB and references an
operator-managed PostgreSQL database and Secret. Replace every storage class,
capacity, endpoint, Secret name, and service-account name for the target
cluster. For zone failure protection, define named `seaweedfs.volumes` groups
with explicit `dataCenter`/`rack` placement and choose a replication policy
that places copies across those failure domains. Replica counts without a
matching replication policy do not protect object data.

Before production use:

- size master, volume, filer, S3, and PostgreSQL resources from load tests;
- use failure-domain-aware persistent volumes and confirm anti-affinity can be
  scheduled on the available nodes;
- back up the filer PostgreSQL database, SeaweedFS master metadata, object
  data, and the S3 credential Secret on the same recovery schedule;
- enable bucket versioning/object lock in `createBuckets` when the retention
  model requires it, understanding that object lock is irreversible;
- enable SeaweedFS transport security and namespace network policy when the
  cluster does not provide an equivalent trusted service network; and
- run restore and node-loss drills before relying on replication as data
  protection.

Scale volume servers by adding failure-domain-aware replicas or named volume
groups, then allow SeaweedFS to rebalance data. Scale stateless S3 gateways
independently. Scale filers only after configuring a shared metadata store.
Keep an odd number of masters and change master membership deliberately; do
not simply remove a quorum member and its PVC.

For upgrades, first back up metadata, data, and credentials; render the new
chart against current values; review upstream SeaweedFS release notes; and
upgrade one pinned dependency version at a time. Confirm master quorum, volume
replication, filer health, bucket access, and OSMO API health before removing
old replicas or backups. A normal pod failure is recovered by Kubernetes using
the same PVC. For a lost volume/PVC, replace capacity and let a healthy replica
restore data before reducing redundancy. For filer database loss, restore the
shared metadata database before accepting writes. For total loss, restore
credentials and metadata first, then object data, and validate all three OSMO
buckets.

### Provenance and packaged patch

The dependency comes from the SeaweedFS project-owned Helm repository and is
Apache-2.0 licensed. The upstream `seaweedfs-4.41.0.tgz` SHA-256 is
`9da44d817721fdf7c7e95afa8a06a5894e919bd726ea997ba280e112f0d71121`;
the OSMO-packaged archive SHA-256 is
`6e8a5f89696d87096e8ec06ee07a96c0fa72a64a34b56c9730a39e08c0986003`.
The difference is the reviewable patch in
`patches/seaweedfs-4.41.0-disable-unused-generated-secrets.patch`, which prevents
unused SFTP and placeholder database credentials from entering Helm output.
The upstream chart is not signed, and it selects the multi-architecture
`chrislusf/seaweedfs:4.41` image by tag rather than digest. Mirror and scan the
chart and image when organizational supply-chain policy requires it.

## External S3-compatible storage

To disable embedded storage, keep
`embeddedDependencies.objectStorage.enabled: false`, configure
`externalDependencies.objectStorage`, and reference an existing
`secrets.objectStorage.existingSecret` containing `object-storage.yaml`. No
SeaweedFS Deployment, StatefulSet, Service, PVC, RBAC, or hook is rendered.

## Exposure

Set `externalUrl` to the public URL clients use. The gateway can be exposed in
one of these ways:

- Keep `gateway.envoy.service.type: ClusterIP` for in-cluster access.
- Set `gateway.envoy.service.type: LoadBalancer` for a load balancer Service.
- Set `ingress.enabled: true` and configure `ingress.hostname`.
- Set `httproute.enabled: true` and configure `httproute.parentRefs` for an
  existing Gateway.

For local access to the default ClusterIP Service:

```bash
kubectl --namespace osmo port-forward service/osmo-gateway 8080:80
curl http://127.0.0.1:8080/api/version
```
