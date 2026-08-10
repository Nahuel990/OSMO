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

require_resource() {
    local file=$1
    local kind=$2
    local name=$3
    local document=$TEST_DIRECTORY/resource.yaml
    resource_document "$file" "$kind" "$name" >"$document"
    [[ -s "$document" ]] || fail "expected $kind/$name"
}

require_no_resource() {
    local file=$1
    local kind=$2
    local name=$3
    local document=$TEST_DIRECTORY/resource.yaml
    resource_document "$file" "$kind" "$name" >"$document"
    [[ ! -s "$document" ]] || fail "did not expect $kind/$name"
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
    require_contains "$CHARTS_ROOT/osmo/Chart.yaml" "dependencies:"
    require_contains "$CHARTS_ROOT/osmo/Chart.yaml" "- name: valkey"
    require_contains "$CHARTS_ROOT/osmo/Chart.yaml" "version: 0.11.0"
    require_contains "$CHARTS_ROOT/osmo/Chart.yaml" \
        "repository: https://valkey.io/valkey-helm/"
    require_contains "$CHARTS_ROOT/osmo/Chart.yaml" \
        "condition: embeddedDependencies.valkey.enabled"
    [[ -e "$CHARTS_ROOT/osmo/Chart.lock" ]] || fail "osmo must have a dependency lock"
    require_contains "$CHARTS_ROOT/osmo/Chart.lock" "version: 0.11.0"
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
    if ! compgen -G "$charts_copy/osmo/charts/valkey-0.11.0.tgz" >/dev/null; then
        helm dependency build "$charts_copy/osmo" >/dev/null
    fi

    helm package "$charts_copy/osmo" --destination "$TEST_DIRECTORY" >/dev/null
    tar -tzf "$TEST_DIRECTORY/osmo-0.1.0.tgz" >"$TEST_DIRECTORY/osmo-package.txt"
    if ! grep -Fq "osmo/charts/valkey/Chart.yaml" \
        "$TEST_DIRECTORY/osmo-package.txt" && \
        ! grep -Fq "osmo/charts/valkey-0.11.0.tgz" \
        "$TEST_DIRECTORY/osmo-package.txt"; then
        fail "packaged OSMO chart does not contain Valkey 0.11.0"
    fi
    require_not_contains "$TEST_DIRECTORY/osmo-package.txt" "osmo/tests/"
    require_not_contains "$TEST_DIRECTORY/osmo-package.txt" "osmo/migrations/"
    require_not_contains "$TEST_DIRECTORY/osmo-package.txt" "/migration-job.yaml"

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
    require_no_deployment "$rendered" "osmo-valkey"
    require_no_resource "$rendered" StatefulSet "osmo-valkey"
    require_no_resource "$rendered" Service "osmo-valkey"
    require_no_resource "$rendered" ServiceAccount "osmo-valkey"
    require_no_resource "$rendered" NetworkPolicy "osmo-valkey"
    require_no_resource "$rendered" Secret "osmo-valkey-credentials"
    require_no_resource "$rendered" PersistentVolumeClaim "osmo-valkey"
    require_no_deployment "$rendered" "localstack-s3"
    require_no_deployment "$rendered" "osmo-backend-listener"
    require_no_deployment "$rendered" "osmo-backend-worker"
    require_contains "$rendered" "external-postgresql"
    require_contains "$rendered" "external-valkey"
    require_contains "$rendered" "name: external-postgresql-secret"
    require_contains "$rendered" "name: external-valkey-secret"
    require_contains "$rendered" "secretName: external-object-storage-secret"
    require_contains "$rendered" "secretName: external-master-encryption-key-secret"
    require_contains "$rendered" "https://s3.external.example.com"
    require_contains "$rendered" "nvcr.io/nvidia/osmo/service:6.3.1"
    require_contains "$rendered" "- INFO"
    require_contains "$rendered" "service_base_url: http://osmo-gateway"
    require_not_contains "$rendered" "service_base_url: http://osmo-gateway-envoy"
    require_not_contains "$rendered" "vault.hashicorp.com"
    require_not_contains "$rendered" "labels_config:"
    require_not_contains "$rendered" "OSMO_SCHEMA_VERSION"

    resource_document "$rendered" Deployment osmo-ui \
        >"$TEST_DIRECTORY/osmo-ui.yaml"
    require_contains "$TEST_DIRECTORY/osmo-ui.yaml" \
        "serviceAccountName: default"

    helm_template osmo "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set secrets.valkey.generate=true \
        --set-string secrets.valkey.existingSecret= \
        >"$TEST_DIRECTORY/osmo-embedded-valkey.yaml"

    require_deployment "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" "osmo-valkey"
    require_resource "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" Service "osmo-valkey"
    require_resource "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" \
        PersistentVolumeClaim "osmo-valkey"
    require_resource "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" \
        ServiceAccount "osmo-valkey"
    require_resource "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" \
        NetworkPolicy "osmo-valkey"
    require_resource "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" \
        Secret "osmo-valkey-credentials"

    resource_document "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" Deployment \
        osmo-valkey >"$TEST_DIRECTORY/osmo-valkey.yaml"
    require_contains "$TEST_DIRECTORY/osmo-valkey.yaml" "type: Recreate"
    require_contains "$TEST_DIRECTORY/osmo-valkey.yaml" "readinessProbe:"
    require_contains "$TEST_DIRECTORY/osmo-valkey.yaml" "livenessProbe:"
    require_contains "$TEST_DIRECTORY/osmo-valkey.yaml" "startupProbe:"
    require_contains "$TEST_DIRECTORY/osmo-valkey.yaml" "readOnlyRootFilesystem: true"
    require_contains "$TEST_DIRECTORY/osmo-valkey.yaml" "allowPrivilegeEscalation: false"
    require_contains "$TEST_DIRECTORY/osmo-valkey.yaml" "automountServiceAccountToken: false"
    require_contains "$TEST_DIRECTORY/osmo-valkey.yaml" "resources:"

    resource_document "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" \
        PersistentVolumeClaim osmo-valkey >"$TEST_DIRECTORY/osmo-valkey-pvc.yaml"
    require_contains "$TEST_DIRECTORY/osmo-valkey-pvc.yaml" \
        '"helm.sh/resource-policy": keep'
    require_contains "$TEST_DIRECTORY/osmo-valkey-pvc.yaml" "ReadWriteOnce"
    require_contains "$TEST_DIRECTORY/osmo-valkey-pvc.yaml" "storage: 8Gi"

    resource_document "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" ConfigMap \
        osmo-valkey-config >"$TEST_DIRECTORY/osmo-valkey-config.yaml"
    require_contains "$TEST_DIRECTORY/osmo-valkey-config.yaml" "appendonly yes"
    require_contains "$TEST_DIRECTORY/osmo-valkey-config.yaml" "appendfsync everysec"
    require_contains "$TEST_DIRECTORY/osmo-valkey.yaml" \
        "secretName: osmo-valkey-credentials"
    require_contains "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" \
        "redis-password:"

    local valkey_consumer
    for valkey_consumer in service worker logger agent delayed-job-monitor; do
        resource_document "$TEST_DIRECTORY/osmo-embedded-valkey.yaml" Deployment \
            "osmo-$valkey_consumer" \
            >"$TEST_DIRECTORY/osmo-$valkey_consumer-valkey.yaml"
        require_contains "$TEST_DIRECTORY/osmo-$valkey_consumer-valkey.yaml" \
            "- osmo-valkey"
        require_contains "$TEST_DIRECTORY/osmo-$valkey_consumer-valkey.yaml" \
            "name: osmo-valkey-credentials"
        require_contains "$TEST_DIRECTORY/osmo-$valkey_consumer-valkey.yaml" \
            "key: redis-password"
    done

    helm_template osmo "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-review-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set secrets.valkey.generate=true \
        --set-string secrets.valkey.existingSecret= \
        >"$TEST_DIRECTORY/osmo-embedded-valkey-gateway.yaml"
    resource_document "$TEST_DIRECTORY/osmo-embedded-valkey-gateway.yaml" \
        Deployment osmo-gateway-oauth2-proxy \
        >"$TEST_DIRECTORY/osmo-embedded-valkey-oauth2-proxy.yaml"
    require_contains "$TEST_DIRECTORY/osmo-embedded-valkey-oauth2-proxy.yaml" \
        "--redis-connection-url=redis://osmo-valkey:6379/0"
    require_contains "$TEST_DIRECTORY/osmo-embedded-valkey-oauth2-proxy.yaml" \
        "name: osmo-valkey-credentials"
    resource_document "$TEST_DIRECTORY/osmo-embedded-valkey-gateway.yaml" \
        Deployment osmo-gateway-ratelimit \
        >"$TEST_DIRECTORY/osmo-embedded-valkey-ratelimit.yaml"
    require_contains "$TEST_DIRECTORY/osmo-embedded-valkey-ratelimit.yaml" \
        "value: osmo-valkey:6379"
    require_contains "$TEST_DIRECTORY/osmo-embedded-valkey-ratelimit.yaml" \
        "name: osmo-valkey-credentials"
    require_contains "$TEST_DIRECTORY/osmo-embedded-valkey-ratelimit.yaml" \
        'value: "false"'

    helm_template existing-embedded "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set-string secrets.valkey.existingSecret=existing-embedded-valkey \
        --set-string valkey.auth.usersExistingSecret=existing-embedded-valkey \
        >"$TEST_DIRECTORY/osmo-existing-embedded-valkey.yaml"
    require_not_contains "$TEST_DIRECTORY/osmo-existing-embedded-valkey.yaml" \
        "kind: Secret"
    require_contains "$TEST_DIRECTORY/osmo-existing-embedded-valkey.yaml" \
        "secretName: existing-embedded-valkey"

    if helm_template conflicting-embedded "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set secrets.valkey.generate=true \
        --set-string secrets.valkey.existingSecret=existing-embedded-valkey \
        >"$TEST_DIRECTORY/conflicting-embedded.out" 2>&1; then
        fail "expected embedded and external Valkey configuration to fail"
    fi
    require_contains "$TEST_DIRECTORY/conflicting-embedded.out" \
        "externalDependencies.valkey.host must be empty"

    if helm_template missing-embedded-credentials "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set-string secrets.valkey.existingSecret= \
        >"$TEST_DIRECTORY/missing-embedded-credentials.out" 2>&1; then
        fail "expected missing embedded Valkey credentials to fail"
    fi
    require_contains "$TEST_DIRECTORY/missing-embedded-credentials.out" \
        "requires generated or existing credentials"

    if helm_template duplicate-embedded-credentials "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set secrets.valkey.generate=true \
        --set-string secrets.valkey.existingSecret=existing-embedded-valkey \
        >"$TEST_DIRECTORY/duplicate-embedded-credentials.out" 2>&1; then
        fail "expected duplicate embedded Valkey credential ownership to fail"
    fi
    require_contains "$TEST_DIRECTORY/duplicate-embedded-credentials.out" \
        "generate and existingSecret are mutually exclusive"

    if helm_template inline-embedded-password "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set secrets.valkey.generate=true \
        --set-string secrets.valkey.existingSecret= \
        --set-string valkey.auth.aclUsers.default.password=plaintext \
        >"$TEST_DIRECTORY/inline-embedded-password.out" 2>&1; then
        fail "expected inline embedded Valkey credentials to fail"
    fi
    require_contains "$TEST_DIRECTORY/inline-embedded-password.out" \
        "inline Valkey passwords are not supported"

    if helm_template mismatched-embedded-secret "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set-string secrets.valkey.existingSecret=existing-embedded-valkey \
        --set-string valkey.auth.usersExistingSecret=other-valkey \
        >"$TEST_DIRECTORY/mismatched-embedded-secret.out" 2>&1; then
        fail "expected mismatched embedded Valkey Secret names to fail"
    fi
    require_contains "$TEST_DIRECTORY/mismatched-embedded-secret.out" \
        "must match the effective Valkey Secret"

    if helm_template context-sensitive-embedded-secret "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set-string secrets.valkey.existingSecret=osmo \
        --set-literal 'valkey.auth.usersExistingSecret={{ .Chart.Name }}' \
        >"$TEST_DIRECTORY/context-sensitive-embedded-secret.out" 2>&1; then
        fail "expected context-sensitive embedded Valkey Secret name to fail"
    fi
    require_contains "$TEST_DIRECTORY/context-sensitive-embedded-secret.out" \
        "must not contain templates when using an existing Secret"

    helm_template first-generated-upgrade "$charts_copy/osmo" \
        --is-upgrade \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set secrets.valkey.generate=true \
        --set-string secrets.valkey.existingSecret= \
        >"$TEST_DIRECTORY/first-generated-upgrade.yaml"
    require_resource "$TEST_DIRECTORY/first-generated-upgrade.yaml" Secret \
        "first-generated-upgrade-valkey-credentials"
    require_contains "$CHARTS_ROOT/osmo/templates/valkey-secret.yaml" \
        "restore it before upgrading"
    require_contains "$CHARTS_ROOT/osmo/templates/valkey-secret.yaml" \
        'valkey-data-%s-0'

    if helm_template embedded-tls "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set secrets.valkey.generate=true \
        --set-string secrets.valkey.existingSecret= \
        --set valkey.tls.enabled=true \
        --set valkey.tls.existingSecret=valkey-tls \
        >"$TEST_DIRECTORY/embedded-tls.out" 2>&1; then
        fail "expected unsupported embedded Valkey TLS to fail"
    fi
    require_contains "$TEST_DIRECTORY/embedded-tls.out" \
        "embedded Valkey TLS is not supported"

    if helm_template embedded-custom-port "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set secrets.valkey.generate=true \
        --set-string secrets.valkey.existingSecret= \
        --set valkey.service.port=6380 \
        >"$TEST_DIRECTORY/embedded-custom-port.out" 2>&1; then
        fail "expected unsupported embedded Valkey port to fail"
    fi
    require_contains "$TEST_DIRECTORY/embedded-custom-port.out" \
        "embedded Valkey requires service port 6379"

    helm_template replicated-embedded "$charts_copy/osmo" \
        -f "$charts_copy/osmo/profiles/split-plane-control.yaml" \
        -f "$CHARTS_ROOT/osmo/tests/control-external-values.yaml" \
        --set embeddedDependencies.valkey.enabled=true \
        --set-string externalDependencies.valkey.host= \
        --set secrets.valkey.generate=true \
        --set-string secrets.valkey.existingSecret= \
        --set valkey.replica.enabled=true \
        >"$TEST_DIRECTORY/osmo-replicated-valkey.yaml"
    require_resource "$TEST_DIRECTORY/osmo-replicated-valkey.yaml" StatefulSet \
        replicated-embedded-valkey
    require_resource "$TEST_DIRECTORY/osmo-replicated-valkey.yaml" \
        PodDisruptionBudget replicated-embedded-valkey
    resource_document "$TEST_DIRECTORY/osmo-replicated-valkey.yaml" StatefulSet \
        replicated-embedded-valkey \
        >"$TEST_DIRECTORY/osmo-replicated-valkey-statefulset.yaml"
    require_contains "$TEST_DIRECTORY/osmo-replicated-valkey-statefulset.yaml" \
        "replicas: 3"
    require_contains "$TEST_DIRECTORY/osmo-replicated-valkey-statefulset.yaml" \
        "whenDeleted: Retain"
    require_contains "$TEST_DIRECTORY/osmo-replicated-valkey-statefulset.yaml" \
        "whenScaled: Retain"
    require_contains "$TEST_DIRECTORY/osmo-replicated-valkey-statefulset.yaml" \
        "storage: \"8Gi\""
    resource_document "$TEST_DIRECTORY/osmo-replicated-valkey.yaml" ConfigMap \
        replicated-embedded-valkey-init-scripts \
        >"$TEST_DIRECTORY/osmo-replicated-valkey-init.yaml"
    require_contains "$TEST_DIRECTORY/osmo-replicated-valkey-init.yaml" \
        "min-replicas-to-write 1"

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
        -f "$CHARTS_ROOT/osmo/tests/control-review-values.yaml" \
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
    resource_document "$TEST_DIRECTORY/osmo-tls.yaml" Deployment \
        osmo-tls-gateway-oauth2-proxy \
        >"$TEST_DIRECTORY/osmo-oauth2-proxy-tls.yaml"
    require_contains "$TEST_DIRECTORY/osmo-oauth2-proxy-tls.yaml" \
        "--redis-connection-url=rediss://external-valkey:6379/0"
    require_contains "$TEST_DIRECTORY/osmo-oauth2-proxy-tls.yaml" \
        "name: SSL_CERT_FILE"
    require_contains "$TEST_DIRECTORY/osmo-oauth2-proxy-tls.yaml" \
        "/etc/osmo/ca/valkey/ca-bundle.crt"
    require_contains "$TEST_DIRECTORY/osmo-oauth2-proxy-tls.yaml" \
        "secretName: valkey-ca"
    resource_document "$TEST_DIRECTORY/osmo-tls.yaml" Deployment \
        osmo-tls-gateway-ratelimit \
        >"$TEST_DIRECTORY/osmo-ratelimit-tls.yaml"
    require_contains "$TEST_DIRECTORY/osmo-ratelimit-tls.yaml" \
        "name: SSL_CERT_FILE"
    require_contains "$TEST_DIRECTORY/osmo-ratelimit-tls.yaml" \
        "/etc/osmo/ca/valkey/ca-bundle.crt"
    require_contains "$TEST_DIRECTORY/osmo-ratelimit-tls.yaml" \
        "secretName: valkey-ca"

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
