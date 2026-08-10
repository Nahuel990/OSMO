#!/bin/ash
# shellcheck shell=sh disable=SC3040
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -eu
set -o pipefail

namespace=""
release_name=""
source_configmap=""
source_key=""
target_secret=""
target_key=""

log_error() {
    printf 'ERROR %s\n' "$*" >&2
}

resource_name() {
    kubectl get "$1" "$2" \
        --namespace "$namespace" \
        --ignore-not-found=true \
        -o go-template='{{.metadata.name}}'
}

read_configmap_key() {
    kubectl get configmap "$source_configmap" \
        --namespace "$namespace" \
        -o "go-template={{with index .data \"$source_key\"}}{{.}}{{end}}"
}

read_secret_key() {
    encoded_value=$(kubectl get secret "$target_secret" \
        --namespace "$namespace" \
        -o "go-template={{with index .data \"$target_key\"}}{{.}}{{end}}") || {
        log_error "Unable to read target MEK Secret $target_secret"
        return 1
    }
    if [ -z "$encoded_value" ]; then
        log_error "Target MEK Secret $target_secret is missing key $target_key"
        return 1
    fi
    if ! printf '%s' "$encoded_value" | base64 -d; then
        log_error "Target MEK Secret $target_secret key $target_key is invalid"
        return 1
    fi
}

validate_mek_file() {
    mek_file="$1"
    if [ ! -s "$mek_file" ]; then
        log_error 'Legacy MEK value is empty'
        return 1
    fi
}

create_target_secret() {
    mek_file="$1"
    if kubectl create secret generic "$target_secret" \
            --namespace "$namespace" \
            "--from-file=$target_key=$mek_file" \
            --dry-run=client \
            -o yaml \
        | kubectl label --local -f - \
            app.kubernetes.io/managed-by=osmo-mek-migration \
            "app.kubernetes.io/instance=$release_name" \
            -o yaml \
        | kubectl annotate --local -f - \
            osmo.nvidia.com/credential-source=legacy-configmap-migration \
            -o yaml \
        | kubectl create -f - >/dev/null; then
        printf 'INFO Migrated MEK ConfigMap %s to Secret %s; source retained for rollback\n' \
            "$source_configmap" "$target_secret"
        return
    fi

    existing_name=$(resource_name secret "$target_secret") || {
        log_error "Unable to verify target MEK Secret $target_secret after create failure"
        return 1
    }
    if [ -z "$existing_name" ]; then
        log_error "Unable to create target MEK Secret $target_secret"
        return 1
    fi
    read_secret_key > "$mek_file.target"
    if ! cmp -s "$mek_file" "$mek_file.target"; then
        log_error "Target MEK Secret $target_secret differs from legacy ConfigMap $source_configmap"
        return 1
    fi
    printf 'INFO Target MEK Secret %s was created concurrently with identical bytes; preserving it\n' \
        "$target_secret"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --namespace|--release-name|--source-configmap|--source-key|--target-secret|--target-key)
            if [ "$#" -lt 2 ]; then
                log_error "Missing value for $1"
                exit 2
            fi
            option="$1"
            value="$2"
            case "$option" in
                --namespace) namespace="$value" ;;
                --release-name) release_name="$value" ;;
                --source-configmap) source_configmap="$value" ;;
                --source-key) source_key="$value" ;;
                --target-secret) target_secret="$value" ;;
                --target-key) target_key="$value" ;;
            esac
            shift 2
            ;;
        *)
            log_error "Unknown argument $1"
            exit 2
            ;;
    esac
done

if [ -z "$namespace" ] || [ -z "$release_name" ] \
        || [ -z "$source_configmap" ] || [ -z "$source_key" ] \
        || [ -z "$target_secret" ] || [ -z "$target_key" ]; then
    log_error 'Namespace, release name, source ConfigMap/key, and target Secret/key are required'
    exit 2
fi

temporary_directory=$(mktemp -d)
trap 'rm -rf "$temporary_directory"' EXIT INT TERM
source_file="$temporary_directory/source-mek.yaml"
target_file="$temporary_directory/target-mek.yaml"

target_name=$(resource_name secret "$target_secret") || {
    log_error "Unable to check target MEK Secret $target_secret"
    exit 1
}
source_name=$(resource_name configmap "$source_configmap") || {
    log_error "Unable to check legacy MEK ConfigMap $source_configmap"
    exit 1
}

if [ -z "$source_name" ]; then
    if [ -z "$target_name" ]; then
        log_error "Neither legacy MEK ConfigMap $source_configmap nor target Secret $target_secret exists"
        exit 1
    fi
    read_secret_key > "$target_file"
    validate_mek_file "$target_file"
    printf 'INFO Legacy MEK ConfigMap %s is absent; preserving existing Secret %s\n' \
        "$source_configmap" "$target_secret"
    exit 0
fi

read_configmap_key > "$source_file"
validate_mek_file "$source_file"

if [ -n "$target_name" ]; then
    read_secret_key > "$target_file"
    if ! cmp -s "$source_file" "$target_file"; then
        log_error "Target MEK Secret $target_secret differs from legacy ConfigMap $source_configmap"
        exit 1
    fi
    printf 'INFO Target MEK Secret %s already contains the legacy MEK bytes; preserving both resources\n' \
        "$target_secret"
    exit 0
fi

create_target_secret "$source_file"
