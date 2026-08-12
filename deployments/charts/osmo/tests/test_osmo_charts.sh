#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

MODE="${1:-all}"
if [[ -n "${TEST_SRCDIR:-}" && -n "${TEST_WORKSPACE:-}" ]]; then
    CHARTS_ROOT="$TEST_SRCDIR/$TEST_WORKSPACE/deployments/charts"
else
    CHARTS_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
fi
TEST_DIRECTORY=$(mktemp -d)
trap 'rm -rf "$TEST_DIRECTORY"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

for required_command in awk grep helm tar; do
    command -v "$required_command" >/dev/null || \
        fail "required command not found: $required_command"
done

helm_template() {
    helm template "$@" --kube-version 1.30.0
}

require_contains() {
    local file=$1
    local expected=$2
    grep -Fq -- "$expected" "$file" || fail "expected '$expected' in $file"
}

require_not_contains() {
    local file=$1
    local unexpected=$2
    if grep -Fiq -- "$unexpected" "$file"; then
        fail "did not expect '$unexpected' in $file"
    fi
}

require_occurrences() {
    local file=$1
    local expected=$2
    local count=$3
    local actual
    actual=$(grep -Fc -- "$expected" "$file" || true)
    [[ "$actual" -eq "$count" ]] || \
        fail "expected '$expected' $count times in $file, found $actual"
}

require_no_grep_matches() {
    local output_file=$1
    local failure_message=$2
    shift 2
    if grep -ERn -- "$@" >"$output_file"; then
        cat "$output_file" >&2
        fail "$failure_message"
    else
        local status=$?
        [[ "$status" -eq 1 ]] || fail "grep failed with status $status"
    fi
}

deployment_names() {
    awk '
        /^kind: Deployment$/ { deployment = 1; metadata = 0; next }
        deployment && /^metadata:$/ { metadata = 1; next }
        deployment && metadata && /^  name: / {
            sub(/^  name: /, "")
            print
            deployment = 0
            metadata = 0
        }
        /^---$/ { deployment = 0; metadata = 0 }
    ' "$1"
}

resource_document() {
    local file=$1
    local kind=$2
    local name=$3
    awk -v kind="$kind" -v name="$name" '
        BEGIN { RS = "---" }
        $0 ~ ("\nkind: " kind "\n") && $0 ~ ("\n  name: " name "\n") { print }
    ' "$file"
}

require_deployment() {
    local file=$1
    local name=$2
    deployment_names "$file" | grep -Fxq -- "$name" || fail "expected Deployment/$name"
}

require_no_deployment() {
    local file=$1
    local name=$2
    if deployment_names "$file" | grep -Fxq -- "$name"; then
        fail "did not expect Deployment/$name"
    fi
}

require_clean_osmo_sources() {
    require_no_grep_matches "$TEST_DIRECTORY/legacy-template-values.out" \
        "osmo templates still reference legacy values" \
        '\.Values\.(global|controlPlane|components|services\.(configFile|configs|defaultAdmin|localstackS3|postgres|redis))' \
        "$CHARTS_ROOT/osmo/templates"
    require_no_grep_matches "$TEST_DIRECTORY/legacy-external-values.out" \
        "osmo templates still reference the legacy external values block" \
        '\.Values\.external([^[:alnum:]_]|$)' "$CHARTS_ROOT/osmo/templates"
    require_no_grep_matches "$TEST_DIRECTORY/legacy-default-values.out" \
        "osmo defaults still expose legacy values" \
        '^(global|controlPlane|components):|^    (imageName|imageTag|imagePullPolicy|serviceAccountName):' \
        "$CHARTS_ROOT/osmo/values.yaml"
    require_not_contains "$CHARTS_ROOT/osmo/Chart.yaml" "dependencies:"
    [[ ! -e "$CHARTS_ROOT/osmo/Chart.lock" ]] || fail "osmo must not have a dependency lock"
    [[ ! -d "$CHARTS_ROOT/osmo/charts" ]] || fail "osmo must not contain packaged dependencies"
    [[ ! -e "$CHARTS_ROOT/osmo/templates/postgres.yaml" ]] || \
        fail "osmo must not contain an unimplemented embedded PostgreSQL template"
    [[ ! -e "$CHARTS_ROOT/osmo/templates/redis.yaml" ]] || \
        fail "osmo must not contain an unimplemented embedded Valkey template"
    [[ ! -e "$CHARTS_ROOT/osmo/templates/localstack-s3.yaml" ]] || \
        fail "osmo must not contain an unimplemented embedded object-storage template"
}

test_control_umbrella() {
    local charts_copy="$TEST_DIRECTORY/charts"
    local rendered="$TEST_DIRECTORY/osmo.yaml"
    mkdir -p "$charts_copy"
    cp -R "$CHARTS_ROOT/osmo" "$charts_copy/osmo"
    rm -rf "$charts_copy/osmo/charts"
    rm -f "$charts_copy/osmo/Chart.lock"

    helm package "$charts_copy/osmo" --destination "$TEST_DIRECTORY" >/dev/null
    tar -tzf "$TEST_DIRECTORY/osmo-0.1.0.tgz" >"$TEST_DIRECTORY/osmo-package.txt"
    require_not_contains "$TEST_DIRECTORY/osmo-package.txt" "osmo/tests/"
    require_not_contains "$TEST_DIRECTORY/osmo-package.txt" "osmo/migrations/"
    require_not_contains "$TEST_DIRECTORY/osmo-package.txt" "/migration-job.yaml"
    require_contains "$TEST_DIRECTORY/osmo-package.txt" \
        "osmo/files/migrate-mek-configmap.sh"
    require_contains "$TEST_DIRECTORY/osmo-package.txt" \
        "osmo/files/backend-token-bootstrap.sh"

    helm_template osmo "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        >"$rendered"

    require_deployment "$rendered" "osmo-service"
    require_deployment "$rendered" "osmo-worker"
    require_deployment "$rendered" "osmo-router"
    require_deployment "$rendered" "osmo-logger"
    require_deployment "$rendered" "osmo-agent"
    require_deployment "$rendered" "osmo-delayed-job-monitor"
    require_deployment "$rendered" "osmo-ui"
    require_deployment "$rendered" "osmo-gateway-envoy"
    require_no_deployment "$rendered" "postgres"
    require_no_deployment "$rendered" "redis"
    require_no_deployment "$rendered" "localstack-s3"
    require_no_deployment "$rendered" "osmo-backend-listener"
    require_no_deployment "$rendered" "osmo-backend-worker"
    require_contains "$rendered" "external-postgresql"
    require_contains "$rendered" "external-valkey"
    require_contains "$rendered" "name: external-postgresql-secret"
    require_contains "$rendered" "name: external-valkey-secret"
    require_contains "$rendered" "secretName: external-object-storage-secret"
    require_contains "$rendered" "secretName: external-master-encryption-key-secret"
    require_contains "$rendered" "key: object-storage.yaml"
    require_not_contains "$rendered" "kind: Secret"
    require_contains "$rendered" "https://s3.external.example.com"
    require_contains "$rendered" "nvcr.io/nvidia/osmo/service:6.3.1"
    require_contains "$rendered" "- INFO"
    require_contains "$rendered" "service_base_url: http://osmo-gateway"
    require_not_contains "$rendered" "service_base_url: http://osmo-gateway-envoy"
    require_not_contains "$rendered" "vault.hashicorp.com"
    require_not_contains "$rendered" "labels_config:"
    require_not_contains "$rendered" "OSMO_SCHEMA_VERSION"

    helm_template secret-rollout "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set secrets.postgresql.rolloutNonce=postgres-v2 \
        --set secrets.valkey.rolloutNonce=valkey-v2 \
        --set secrets.objectStorage.rolloutNonce=storage-v2 \
        --set secrets.masterEncryptionKey.rolloutNonce=mek-v2 \
        --set secrets.defaultAdmin.rolloutNonce=admin-v2 \
        >"$TEST_DIRECTORY/osmo-secret-rollout.yaml"
    require_occurrences "$TEST_DIRECTORY/osmo-secret-rollout.yaml" \
        'osmo.nvidia.com/postgresql-secret-rollout: "postgres-v2"' 6
    require_occurrences "$TEST_DIRECTORY/osmo-secret-rollout.yaml" \
        'osmo.nvidia.com/valkey-secret-rollout: "valkey-v2"' 6
    require_occurrences "$TEST_DIRECTORY/osmo-secret-rollout.yaml" \
        'osmo.nvidia.com/object-storage-secret-rollout: "storage-v2"' 6
    require_occurrences "$TEST_DIRECTORY/osmo-secret-rollout.yaml" \
        'osmo.nvidia.com/mek-secret-rollout: "mek-v2"' 6
    require_occurrences "$TEST_DIRECTORY/osmo-secret-rollout.yaml" \
        'osmo.nvidia.com/default-admin-secret-rollout: "admin-v2"' 1

    helm_template mek-migration "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set secrets.masterEncryptionKey.migration.enabled=true \
        >"$TEST_DIRECTORY/osmo-mek-migration.yaml"
    require_contains "$TEST_DIRECTORY/osmo-mek-migration.yaml" \
        "name: mek-migration-osmo-mek-migration"
    require_contains "$TEST_DIRECTORY/osmo-mek-migration.yaml" \
        "resourceNames: [\"external-master-encryption-key-secret\"]"
    require_contains "$TEST_DIRECTORY/osmo-mek-migration.yaml" \
        "resourceNames: [\"mek-config\"]"
    require_contains "$TEST_DIRECTORY/osmo-mek-migration.yaml" \
        "--source-configmap"
    require_contains "$TEST_DIRECTORY/osmo-mek-migration.yaml" \
        "--target-secret"
    require_not_contains "$TEST_DIRECTORY/osmo-mek-migration.yaml" \
        "kind: Secret"
    bash -n "$CHARTS_ROOT/osmo/files/migrate-mek-configmap.sh"
    bash "$CHARTS_ROOT/osmo/tests/mek-migration-tests.sh"

    helm_template backend-token-existing "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set services.backendApiTokens.enabled=true \
        --set services.backendApiTokens.rolloutNonce=backend-v2 \
        --set services.backendApiTokens.credentials[0].name=default \
        --set services.backendApiTokens.credentials[0].existingSecret.name=backend-token \
        >"$TEST_DIRECTORY/osmo-backend-token-existing.yaml"
    resource_document "$TEST_DIRECTORY/osmo-backend-token-existing.yaml" Deployment \
        backend-token-existing-osmo-service \
        >"$TEST_DIRECTORY/osmo-backend-token-api.yaml"
    require_contains "$TEST_DIRECTORY/osmo-backend-token-api.yaml" \
        "--backend_token_directory"
    require_contains "$TEST_DIRECTORY/osmo-backend-token-api.yaml" \
        "/etc/osmo/backend-tokens/default"
    require_contains "$TEST_DIRECTORY/osmo-backend-token-api.yaml" \
        'secretName: "backend-token"'
    require_contains "$TEST_DIRECTORY/osmo-backend-token-api.yaml" \
        'osmo.nvidia.com/backend-token-rollout: "backend-v2"'
    require_not_contains "$TEST_DIRECTORY/osmo-backend-token-existing.yaml" \
        "backend-token-bootstrap"

    helm_template backend-token-managed "$charts_copy/osmo" \
        --is-upgrade \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set services.backendApiTokens.enabled=true \
        --set services.backendApiTokens.credentials[0].name=development \
        --set services.backendApiTokens.credentials[0].managedSecret.name=backend-token-dev \
        >"$TEST_DIRECTORY/osmo-backend-token-managed.yaml"
    require_contains "$TEST_DIRECTORY/osmo-backend-token-managed.yaml" \
        "name: backend-token-managed-osmo-backend-token-bootstrap"
    require_contains "$TEST_DIRECTORY/osmo-backend-token-managed.yaml" \
        'image: "alpine/kubectl:1.33.4"'
    require_contains "$TEST_DIRECTORY/osmo-backend-token-managed.yaml" \
        "--fail-if-missing"
    require_contains "$TEST_DIRECTORY/osmo-backend-token-managed.yaml" \
        "--from-file=token=/dev/stdin"
    require_contains "$TEST_DIRECTORY/osmo-backend-token-managed.yaml" \
        "osmo.nvidia.com/credential-source=osmo-chart-bootstrap"
    require_not_contains "$TEST_DIRECTORY/osmo-backend-token-managed.yaml" \
        "kind: Secret"

    if helm_template conflicting-backend-token-source "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set services.backendApiTokens.enabled=true \
        --set services.backendApiTokens.credentials[0].name=default \
        --set services.backendApiTokens.credentials[0].existingSecret.name=one \
        --set services.backendApiTokens.credentials[0].managedSecret.name=two \
        >"$TEST_DIRECTORY/conflicting-backend-token-source.out" 2>&1; then
        fail "expected conflicting backend token sources to fail"
    fi
    bash -n "$CHARTS_ROOT/osmo/files/backend-token-bootstrap.sh"
    bash "$CHARTS_ROOT/osmo/tests/backend-token-bootstrap-tests.sh"

    resource_document "$rendered" Deployment osmo-agent \
        >"$TEST_DIRECTORY/osmo-agent.yaml"
    require_occurrences "$TEST_DIRECTORY/osmo-agent.yaml" "        ports:" 1
    require_contains "$TEST_DIRECTORY/osmo-agent.yaml" "- --redis_db_number"

    resource_document "$rendered" Deployment osmo-logger \
        >"$TEST_DIRECTORY/osmo-logger.yaml"
    require_occurrences "$TEST_DIRECTORY/osmo-logger.yaml" "        ports:" 1
    require_contains "$TEST_DIRECTORY/osmo-logger.yaml" "- --redis_db_number"

    helm_template review-release "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-review-values.yaml" \
        >"$TEST_DIRECTORY/osmo-review.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" 'value: "*docs"'
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" 'value: "&install"'
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" Deployment \
        review-release-osmo-worker >"$TEST_DIRECTORY/osmo-review-worker.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-worker.yaml" \
        "topologyKey: worker-zone"
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" Deployment \
        review-release-osmo-delayed-job-monitor \
        >"$TEST_DIRECTORY/osmo-review-delayed-job-monitor.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-delayed-job-monitor.yaml" \
        "cpu: 321m"
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" Deployment \
        review-release-osmo-router >"$TEST_DIRECTORY/osmo-review-router.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-router.yaml" \
        "name: EMPTY_VALUE"
    require_contains "$TEST_DIRECTORY/osmo-review-router.yaml" 'value: ""'
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" Deployment \
        review-release-osmo-agent >"$TEST_DIRECTORY/osmo-review-agent.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-agent.yaml" \
        "serviceAccountName: review-release-osmo-agent"
    require_contains "$TEST_DIRECTORY/osmo-review-agent.yaml" \
        "path: /review-ready"
    require_contains "$TEST_DIRECTORY/osmo-review-agent.yaml" \
        "periodSeconds: 17"
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" ServiceAccount \
        review-release-osmo-agent \
        >"$TEST_DIRECTORY/osmo-review-agent-service-account.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-agent-service-account.yaml" \
        "name: review-release-osmo-agent"
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" Service \
        review-release-osmo-gateway \
        >"$TEST_DIRECTORY/osmo-review-gateway-service.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-gateway-service.yaml" \
        "type: ClusterIP"
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" \
        'value: "review-release-osmo-gateway:80"'
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" \
        "address: review-release-osmo-service"
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" \
        "address: review-release-osmo-router-headless"
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" \
        "address: review-release-osmo-ui"
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" \
        "address: review-release-osmo-agent"
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" \
        "address: review-release-osmo-logger-headless"
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" \
        "name: review-release-osmo-otel-monitor"
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" \
        "name: review-release-osmo-gateway-envoy-monitor"
    require_contains "$TEST_DIRECTORY/osmo-review.yaml" \
        "name: review-release-osmo-gateway-oauth2-proxy-monitor"
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" NetworkPolicy \
        review-release-osmo-gateway-allow-envoy-to-service \
        >"$TEST_DIRECTORY/osmo-review-service-network-policy.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-service-network-policy.yaml" \
        "app: review-release-osmo-service"
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" Deployment \
        review-release-osmo-gateway-oauth2-proxy \
        >"$TEST_DIRECTORY/osmo-review-oauth2-proxy.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-oauth2-proxy.yaml" \
        "name: OAUTH2_PROXY_REDIS_PASSWORD"
    require_contains "$TEST_DIRECTORY/osmo-review-oauth2-proxy.yaml" \
        "key: redis-password"
    require_contains "$TEST_DIRECTORY/osmo-review-oauth2-proxy.yaml" \
        "secretName: oauth-client"
    require_contains "$TEST_DIRECTORY/osmo-review-oauth2-proxy.yaml" \
        "secretName: oauth-cookie"
    require_contains "$TEST_DIRECTORY/osmo-review-oauth2-proxy.yaml" \
        "key: client_secret"
    require_contains "$TEST_DIRECTORY/osmo-review-oauth2-proxy.yaml" \
        "key: cookie_secret"
    require_contains "$TEST_DIRECTORY/osmo-review-oauth2-proxy.yaml" \
        "mountPath: /etc/oauth2-proxy/client-secret"
    require_contains "$TEST_DIRECTORY/osmo-review-oauth2-proxy.yaml" \
        "mountPath: /etc/oauth2-proxy/cookie-secret"
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" Deployment \
        review-release-osmo-gateway-ratelimit \
        >"$TEST_DIRECTORY/osmo-review-ratelimit.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-ratelimit.yaml" \
        "name: REDIS_AUTH"
    require_contains "$TEST_DIRECTORY/osmo-review-ratelimit.yaml" \
        'value: "false"'
    helm_template authz-database "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set configuration.enabled=false \
        --set gateway.authz.enabled=true \
        >"$TEST_DIRECTORY/osmo-authz-database.yaml"
    resource_document "$TEST_DIRECTORY/osmo-authz-database.yaml" Deployment \
        authz-database-osmo-gateway-authz \
        >"$TEST_DIRECTORY/osmo-authz-database-deployment.yaml"
    require_contains "$TEST_DIRECTORY/osmo-authz-database-deployment.yaml" \
        "--postgres-ssl-mode=disable"
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" Ingress \
        review-release-osmo-gateway \
        >"$TEST_DIRECTORY/osmo-review-ingress.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-ingress.yaml" \
        "alb.ingress.kubernetes.io/backend-protocol: HTTPS"
    resource_document "$TEST_DIRECTORY/osmo-review.yaml" Deployment \
        review-release-osmo-service >"$TEST_DIRECTORY/osmo-review-api.yaml"
    require_contains "$TEST_DIRECTORY/osmo-review-api.yaml" "path: /health"
    require_not_contains "$TEST_DIRECTORY/osmo-review-api.yaml" "x-osmo-roles"

    helm_template osmo-tls "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set externalDependencies.postgresql.tls.enabled=true \
        --set externalDependencies.postgresql.tls.caExistingSecret=postgresql-ca \
        --set externalDependencies.valkey.tls.enabled=true \
        --set externalDependencies.valkey.tls.caExistingSecret=valkey-ca \
        --set configuration.enabled=false \
        --set gateway.authz.enabled=true \
        >"$TEST_DIRECTORY/osmo-tls.yaml"
    require_contains "$TEST_DIRECTORY/osmo-tls.yaml" "secretName: postgresql-ca"
    require_contains "$TEST_DIRECTORY/osmo-tls.yaml" "secretName: valkey-ca"
    require_contains "$TEST_DIRECTORY/osmo-tls.yaml" "name: PGSSLROOTCERT"
    require_contains "$TEST_DIRECTORY/osmo-tls.yaml" "/etc/osmo/ca/postgresql/ca.crt"
    require_contains "$TEST_DIRECTORY/osmo-tls.yaml" "name: SSL_CERT_FILE"
    require_contains "$TEST_DIRECTORY/osmo-tls.yaml" "/etc/osmo/ca/valkey/ca-bundle.crt"
    require_contains "$TEST_DIRECTORY/osmo-tls.yaml" "key: ca-bundle.crt"
    resource_document "$TEST_DIRECTORY/osmo-tls.yaml" Deployment \
        osmo-tls-gateway-authz >"$TEST_DIRECTORY/osmo-authz-tls.yaml"
    require_contains "$TEST_DIRECTORY/osmo-authz-tls.yaml" "secretName: postgresql-ca"
    require_contains "$TEST_DIRECTORY/osmo-authz-tls.yaml" "/etc/osmo/ca/postgresql"
    require_contains "$TEST_DIRECTORY/osmo-authz-tls.yaml" \
        "--postgres-ssl-mode=verify-full"

    if helm_template unsupported-migration "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set services.migration.enabled=true \
        >"$TEST_DIRECTORY/unsupported-migration.out" 2>&1; then
        fail "expected services.migration to fail schema validation"
    fi
    require_contains "$TEST_DIRECTORY/unsupported-migration.out" "migration"

    helm_template osmo "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-mcp-values.yaml" \
        --set commonLabels.team=platform \
        --set-string 'podDefaults.nodeSelector.kubernetes\.io/os=linux' \
        >"$TEST_DIRECTORY/osmo-mcp.yaml"
    require_deployment "$TEST_DIRECTORY/osmo-mcp.yaml" "osmo-mcp"
    require_deployment "$TEST_DIRECTORY/osmo-mcp.yaml" "osmo-gateway-authz"
    require_contains "$TEST_DIRECTORY/osmo-mcp.yaml" "path: /mcp"
    require_contains "$TEST_DIRECTORY/osmo-mcp.yaml" \
        '\"resource\":\"https://osmo.example.com/mcp\"'
    require_contains "$TEST_DIRECTORY/osmo-mcp.yaml" \
        "issuer: https://issuer.example.com"
    require_contains "$TEST_DIRECTORY/osmo-mcp.yaml" \
        "uri: https://issuer.example.com/.well-known/jwks.json"
    require_occurrences "$TEST_DIRECTORY/osmo-mcp.yaml" \
        "kubernetes.io/os: linux" 10

    helm_template osmo "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set commonLabels.team=platform \
        --set-string 'podDefaults.nodeSelector.kubernetes\.io/os=linux' \
        --set services.worker.image.name=custom-worker \
        --set services.worker.image.tag=test-tag \
        --set services.logger.enabled=false \
        >"$TEST_DIRECTORY/osmo-overrides.yaml"
    require_contains "$TEST_DIRECTORY/osmo-overrides.yaml" \
        "nvcr.io/nvidia/osmo/custom-worker:test-tag"
    require_contains "$TEST_DIRECTORY/osmo-overrides.yaml" "team: platform"
    require_contains "$TEST_DIRECTORY/osmo-overrides.yaml" "kubernetes.io/os: linux"
    require_no_deployment "$TEST_DIRECTORY/osmo-overrides.yaml" "osmo-logger"

    if helm_template unsupported-compute "$charts_copy/osmo" \
        --set planes.compute.enabled=true \
        >"$TEST_DIRECTORY/unsupported-compute.out" 2>&1; then
        fail "expected planes.compute.enabled=true to fail"
    fi
    require_contains "$TEST_DIRECTORY/unsupported-compute.out" \
        "compute plane is not implemented"

    if helm_template unsupported-embedded "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.postgresql.enabled=true \
        >"$TEST_DIRECTORY/unsupported-embedded.out" 2>&1; then
        fail "expected embeddedDependencies.postgresql.enabled=true to fail"
    fi
    require_contains "$TEST_DIRECTORY/unsupported-embedded.out" \
        "embedded PostgreSQL is not implemented"

    if helm_template unsupported-exposure "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set exposure.mode=gateway \
        >"$TEST_DIRECTORY/unsupported-exposure.out" 2>&1; then
        fail "expected exposure.mode=gateway to fail"
    fi
    require_contains "$TEST_DIRECTORY/unsupported-exposure.out" \
        "only external exposure is implemented"

    if helm_template unsupported-generated-secret "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set secrets.postgresql.generate=true \
        >"$TEST_DIRECTORY/unsupported-generated-secret.out" 2>&1; then
        fail "expected secrets.postgresql.generate=true to fail"
    fi
    require_contains "$TEST_DIRECTORY/unsupported-generated-secret.out" \
        "generated Secrets are not implemented"

    if helm_template unsupported-generated-oauth-secret "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set secrets.oauthClientSecret.generate=true \
        >"$TEST_DIRECTORY/unsupported-generated-oauth-secret.out" 2>&1; then
        fail "expected secrets.oauthClientSecret.generate=true to fail"
    fi
    require_contains "$TEST_DIRECTORY/unsupported-generated-oauth-secret.out" \
        "generated Secrets are not implemented"

    if helm_template missing-oauth-client-secret "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set gateway.oauth2Proxy.enabled=true \
        >"$TEST_DIRECTORY/missing-oauth-client-secret.out" 2>&1; then
        fail "expected an enabled OAuth2 proxy without credential Secrets to fail"
    fi
    require_contains "$TEST_DIRECTORY/missing-oauth-client-secret.out" \
        "secrets.oauthClientSecret.existingSecret is required when the OAuth2 proxy is enabled"

    if helm_template legacy-oauth-secret-values "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set gateway.oauth2Proxy.secretName=legacy-oauth \
        >"$TEST_DIRECTORY/legacy-oauth-secret-values.out" 2>&1; then
        fail "expected legacy OAuth Secret values to fail"
    fi
    require_contains "$TEST_DIRECTORY/legacy-oauth-secret-values.out" \
        "gateway.oauth2Proxy legacy Secret values are not supported"

    if helm_template untyped-postgresql-secret "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set-string secrets.postgresql.inlinePassword=do-not-render \
        >"$TEST_DIRECTORY/untyped-postgresql-secret.out" 2>&1; then
        fail "expected an inline PostgreSQL password field to fail schema validation"
    fi
    require_contains "$TEST_DIRECTORY/untyped-postgresql-secret.out" \
        "additional properties 'inlinePassword' not allowed"
    require_not_contains "$TEST_DIRECTORY/untyped-postgresql-secret.out" "do-not-render"

    if helm_template unsupported-legacy-values "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set controlPlane.enabled=true \
        >"$TEST_DIRECTORY/unsupported-legacy-values.out" 2>&1; then
        fail "expected legacy controlPlane values to fail"
    fi
    require_contains "$TEST_DIRECTORY/unsupported-legacy-values.out" \
        "controlPlane"

    if helm_template unsupported-legacy-external "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set external.postgresql.host=legacy-postgresql \
        >"$TEST_DIRECTORY/unsupported-legacy-external.out" 2>&1; then
        fail "expected legacy external values to fail schema validation"
    fi
    require_contains "$TEST_DIRECTORY/unsupported-legacy-external.out" "external"

    if helm_template invalid-replicas "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set-string services.worker.replicas=invalid \
        >"$TEST_DIRECTORY/invalid-replicas.out" 2>&1; then
        fail "expected non-integer services.worker.replicas to fail schema validation"
    fi
    require_contains "$TEST_DIRECTORY/invalid-replicas.out" "replicas"
    require_contains "$TEST_DIRECTORY/invalid-replicas.out" "integer"

    if helm_template invalid-mcp-timeout "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-mcp-values.yaml" \
        --set services.mcp.requestTimeoutSeconds=61 \
        >"$TEST_DIRECTORY/invalid-mcp-timeout.out" 2>&1; then
        fail "expected services.mcp.requestTimeoutSeconds=61 to fail schema validation"
    fi
    require_contains "$TEST_DIRECTORY/invalid-mcp-timeout.out" \
        "requestTimeoutSeconds"
    require_contains "$TEST_DIRECTORY/invalid-mcp-timeout.out" "60"

    local required_value
    local expected_message
    while IFS='|' read -r required_value expected_message; do
        if helm_template missing-required "$charts_copy/osmo" \
            -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
            -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
            --set-string "$required_value=" \
            >"$TEST_DIRECTORY/missing-required.out" 2>&1; then
            fail "expected empty $required_value to fail"
        fi
        require_contains "$TEST_DIRECTORY/missing-required.out" "$expected_message"
    done <<'EOF'
exposure.baseUrl|exposure.baseUrl is required
externalDependencies.objectStorage.buckets.workflows|buckets.workflows is required
externalDependencies.objectStorage.buckets.logs|buckets.logs is required
externalDependencies.objectStorage.buckets.apps|buckets.apps is required
EOF

    if helm_template unknown-root "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set unsupportedRoot.enabled=true \
        >"$TEST_DIRECTORY/unknown-root.out" 2>&1; then
        fail "expected an unknown top-level value to fail schema validation"
    fi
    require_contains "$TEST_DIRECTORY/unknown-root.out" "unsupportedRoot"

    if helm_template legacy-component "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set services.worker.imageName=legacy-worker \
        >"$TEST_DIRECTORY/legacy-component.out" 2>&1; then
        fail "expected legacy per-service fields to fail schema validation"
    fi
    require_contains "$TEST_DIRECTORY/legacy-component.out" "worker"
}

case "$MODE" in
    osmo|all)
        require_clean_osmo_sources
        test_control_umbrella
        ;;
    *)
        fail "unknown test mode: $MODE"
        ;;
esac

echo "PASS: OSMO Helm chart tests ($MODE)"
