#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

CHART_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
MIGRATION_SCRIPT="$CHART_DIR/files/migrate-mek-configmap.sh"
TEST_DIRECTORY=$(mktemp -d)
trap 'rm -rf "$TEST_DIRECTORY"' EXIT INT TERM
FAKE_BIN="$TEST_DIRECTORY/bin"
FAKE_STATE_DIRECTORY="$TEST_DIRECTORY/state"
mkdir -p "$FAKE_BIN" "$FAKE_STATE_DIRECTORY"

cat > "$FAKE_BIN/kubectl" <<'FAKE_KUBECTL'
#!/bin/sh
set -eu

kind="${2:-}"
name="${3:-}"
arguments="$*"

if [ "$1" = get ]; then
    state_file="$FAKE_STATE_DIRECTORY/$kind-$name"
    if [ ! -f "$state_file" ]; then
        case "$arguments" in
            *--ignore-not-found=true*) exit 0 ;;
            *) exit 1 ;;
        esac
    fi
    case "$arguments" in
        *metadata.name*) printf '%s' "$name" ;;
        *index*.data*)
            if [ "$kind" = secret ]; then
                base64 < "$state_file" | tr -d '\n'
            else
                cat "$state_file"
            fi
            ;;
    esac
    exit 0
fi

if [ "$1" = create ] && [ "$2" = secret ]; then
    secret_name="$4"
    for argument in "$@"; do
        case "$argument" in
            --from-file=*) source_file="${argument#*=}"; source_file="${source_file#*=}" ;;
        esac
    done
    cp "$source_file" "$FAKE_STATE_DIRECTORY/pending-secret"
    printf '%s' "$secret_name" > "$FAKE_STATE_DIRECTORY/pending-name"
    printf '%s\n' 'apiVersion: v1' 'kind: Secret' 'metadata:' "  name: $secret_name"
    exit 0
fi

if { [ "$1" = label ] || [ "$1" = annotate ]; } && [ "$2" = --local ]; then
    cat
    exit 0
fi

if [ "$1" = create ] && [ "$2" = -f ]; then
    cat >/dev/null
    secret_name=$(cat "$FAKE_STATE_DIRECTORY/pending-name")
    cp "$FAKE_STATE_DIRECTORY/pending-secret" \
        "$FAKE_STATE_DIRECTORY/secret-$secret_name"
    exit 0
fi

printf 'Unexpected fake kubectl command: %s\n' "$*" >&2
exit 1
FAKE_KUBECTL
chmod +x "$FAKE_BIN/kubectl"

export FAKE_STATE_DIRECTORY
export PATH="$FAKE_BIN:$PATH"

run_migration() {
    bash "$MIGRATION_SCRIPT" \
        --namespace osmo \
        --release-name test-release \
        --source-configmap mek-config \
        --source-key mek.yaml \
        --target-secret osmo-mek \
        --target-key mek.yaml
}

mek_value='currentMek: "key1"
meks: {key1: eyJrIjoiZXhhbXBsZSIsImtpZCI6ImtleTEiLCJrdHkiOiJvY3QifQ==}'
printf '%s\n' "$mek_value" > "$FAKE_STATE_DIRECTORY/configmap-mek-config"
cp "$FAKE_STATE_DIRECTORY/configmap-mek-config" \
    "$TEST_DIRECTORY/mek-config.backup"

output=$(run_migration)
cmp "$FAKE_STATE_DIRECTORY/configmap-mek-config" \
    "$FAKE_STATE_DIRECTORY/secret-osmo-mek"
if [[ "$output" == *'eyJrI'* ]]; then
    echo 'MEK migration output exposed key material' >&2
    exit 1
fi
if [[ "$output" != *'source retained for rollback'* ]]; then
    echo 'MEK migration did not explain rollback retention' >&2
    exit 1
fi

output=$(run_migration)
if [[ "$output" != *'already contains the legacy MEK bytes'* ]]; then
    echo 'Matching target Secret was not preserved' >&2
    exit 1
fi

printf '%s\n' 'currentMek: other' 'meks:' '  other: different' \
    > "$FAKE_STATE_DIRECTORY/secret-osmo-mek"
if output=$(run_migration 2>&1); then
    echo 'Mismatched target Secret was accepted' >&2
    exit 1
fi
if [[ "$output" != *'differs from legacy ConfigMap'* ]]; then
    echo 'MEK mismatch error did not identify the conflict' >&2
    exit 1
fi

cp "$FAKE_STATE_DIRECTORY/configmap-mek-config" \
    "$FAKE_STATE_DIRECTORY/secret-osmo-mek"
rm "$FAKE_STATE_DIRECTORY/configmap-mek-config"
output=$(run_migration)
if [[ "$output" != *'is absent; preserving existing Secret'* ]]; then
    echo 'Post-migration upgrade did not preserve the target Secret' >&2
    exit 1
fi

rm "$FAKE_STATE_DIRECTORY/secret-osmo-mek"
if output=$(run_migration 2>&1); then
    echo 'Migration accepted missing source and target resources' >&2
    exit 1
fi
if [[ "$output" != *'Neither legacy MEK ConfigMap'* ]]; then
    echo 'Missing-resource error did not explain recovery requirements' >&2
    exit 1
fi

cp "$TEST_DIRECTORY/mek-config.backup" \
    "$FAKE_STATE_DIRECTORY/configmap-mek-config"
output=$(run_migration)
cmp "$TEST_DIRECTORY/mek-config.backup" \
    "$FAKE_STATE_DIRECTORY/secret-osmo-mek"
if [[ "$output" != *'source retained for rollback'* ]]; then
    echo 'Restored MEK backup could not be migrated again' >&2
    exit 1
fi

rm "$FAKE_STATE_DIRECTORY/secret-osmo-mek"
: > "$FAKE_STATE_DIRECTORY/configmap-mek-config"
if output=$(run_migration 2>&1); then
    echo 'Migration accepted an empty MEK value' >&2
    exit 1
fi
if [[ "$output" != *'Legacy MEK value is empty'* ]]; then
    echo 'Empty-MEK error did not identify the malformed source' >&2
    exit 1
fi
