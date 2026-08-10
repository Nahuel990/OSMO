#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

CHART_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$CHART_ROOT/files/object-storage-bootstrap.sh"
TEST_DIRECTORY=$(mktemp -d)
trap 'rm -rf "$TEST_DIRECTORY"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[[ -x "$SCRIPT" ]] || fail "bootstrap script is missing or not executable: $SCRIPT"

mkdir -p "$TEST_DIRECTORY/bin"
cat >"$TEST_DIRECTORY/bin/kubectl" <<'FAKE_KUBECTL'
#!/bin/sh
set -eu

command_name=$1
shift

case "$command_name" in
    get)
        secret_name=$2
        if [ ! -f "$FAKE_STATE/exists" ]; then
            exit 0
        fi
        case "$*" in
            *metadata.name*) printf '%s' "$secret_name" ;;
            *object-storage.yaml*)
                if [ -f "$FAKE_STATE/object-storage.yaml" ]; then
                    base64 <"$FAKE_STATE/object-storage.yaml" | tr -d '\n'
                fi
                ;;
            *seaweedfs_s3_config*)
                if [ -f "$FAKE_STATE/seaweedfs_s3_config" ]; then
                    base64 <"$FAKE_STATE/seaweedfs_s3_config" | tr -d '\n'
                fi
                ;;
        esac
        ;;
    create)
        if [ "${1:-}" = secret ]; then
            shift 2
            for argument in "$@"; do
                case "$argument" in
                    --from-file=*)
                        mapping=${argument#--from-file=}
                        key=${mapping%%=*}
                        source_file=${mapping#*=}
                        cp "$source_file" "$FAKE_STATE/$key"
                        ;;
                esac
            done
            printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: generated\n'
        else
            while IFS= read -r _line; do :; done
            touch "$FAKE_STATE/exists"
            if [ "${FAKE_CREATE_RACE:-false}" = true ]; then
                exit 1
            fi
        fi
        ;;
    label|annotate)
        cat
        ;;
    *)
        echo "unsupported fake kubectl command: $command_name" >&2
        exit 2
        ;;
esac
FAKE_KUBECTL
chmod +x "$TEST_DIRECTORY/bin/kubectl"

run_bootstrap() {
    local state_directory=$1
    shift
    mkdir -p "$state_directory"
    PATH="$TEST_DIRECTORY/bin:$PATH" FAKE_STATE="$state_directory" \
        TMPDIR="$state_directory" \
        "$SCRIPT" \
        --namespace osmo-6602-app \
        --release-name osmo-6602-app \
        --secret-name osmo-6602-app-seaweedfs-s3-secret \
        "$@"
}

generated_state="$TEST_DIRECTORY/generated"
run_bootstrap "$generated_state" >"$TEST_DIRECTORY/install.out"
[[ -f "$generated_state/exists" ]] || fail "bootstrap did not create the Secret"
grep -Fq 'access_key_id:' "$generated_state/object-storage.yaml" || \
    fail "OSMO credential file lacks access_key_id"
grep -Fq 'access_key:' "$generated_state/object-storage.yaml" || \
    fail "OSMO credential file lacks access_key"
grep -Fq 'addressing_style: path' "$generated_state/object-storage.yaml" || \
    fail "OSMO credential file does not force path addressing"
grep -Fq '"actions":["Admin","Read","Write"]' \
    "$generated_state/seaweedfs_s3_config" || \
    fail "SeaweedFS credential does not grant required S3 actions"
grep -Fq 'INFO Created object-storage Secret osmo-6602-app-seaweedfs-s3-secret' \
    "$TEST_DIRECTORY/install.out" || fail "bootstrap did not report fixed creation status"

before_osmo=$(sha256sum "$generated_state/object-storage.yaml")
before_seaweed=$(sha256sum "$generated_state/seaweedfs_s3_config")
run_bootstrap "$generated_state" >"$TEST_DIRECTORY/reinstall.out"
[[ "$before_osmo" = "$(sha256sum "$generated_state/object-storage.yaml")" ]] || \
    fail "repeat install changed OSMO credentials"
[[ "$before_seaweed" = "$(sha256sum "$generated_state/seaweedfs_s3_config")" ]] || \
    fail "repeat install changed SeaweedFS credentials"
grep -Fq 'already exists; preserving it' "$TEST_DIRECTORY/reinstall.out" || \
    fail "repeat install did not report credential preservation"

race_state="$TEST_DIRECTORY/race"
FAKE_CREATE_RACE=true run_bootstrap "$race_state" >"$TEST_DIRECTORY/race.out"
grep -Fq 'was created concurrently; preserving it' "$TEST_DIRECTORY/race.out" || \
    fail "concurrent Secret creation was not preserved"
if find "$race_state" -mindepth 1 -maxdepth 1 -type d | grep -q .; then
    fail "concurrent Secret creation leaked a credential temporary directory"
fi

missing_upgrade_state="$TEST_DIRECTORY/missing-upgrade"
if run_bootstrap "$missing_upgrade_state" --fail-if-missing \
        >"$TEST_DIRECTORY/missing-upgrade.out" 2>&1; then
    fail "upgrade unexpectedly regenerated a missing Secret"
fi
[[ ! -f "$missing_upgrade_state/exists" ]] || \
    fail "upgrade created a replacement Secret"
grep -Fq 'missing during upgrade' "$TEST_DIRECTORY/missing-upgrade.out" || \
    fail "missing upgrade Secret did not produce the recovery message"

malformed_state="$TEST_DIRECTORY/malformed"
mkdir -p "$malformed_state"
touch "$malformed_state/exists"
printf '%s\n' \
    'access_key_id: 0123456789abcdef01234567' \
    'access_key: 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef' \
    'addressing_style: path' >"$malformed_state/object-storage.yaml"
if run_bootstrap "$malformed_state" >"$TEST_DIRECTORY/malformed.out" 2>&1; then
    fail "bootstrap accepted a malformed retained Secret"
fi
if ! grep -Fq 'missing key seaweedfs_s3_config' "$TEST_DIRECTORY/malformed.out"; then
    cat "$TEST_DIRECTORY/malformed.out" >&2
    fail "malformed Secret did not identify its missing key"
fi

echo "PASS: object-storage credential bootstrap tests"
