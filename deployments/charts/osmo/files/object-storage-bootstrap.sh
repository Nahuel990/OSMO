#!/bin/sh
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -eu

fail_if_missing=false
namespace=""
release_name=""
secret_name=""

log_error() {
    printf 'ERROR %s\n' "$*" >&2
}

read_secret_name() {
    kubectl get secret "$1" \
        --namespace "$namespace" \
        --ignore-not-found=true \
        -o go-template='{{.metadata.name}}'
}

read_secret_key() {
    target_secret=$1
    key=$2
    output_file=$3
    encoded_value=$(kubectl get secret "$target_secret" \
        --namespace "$namespace" \
        -o "go-template={{with index .data \"$key\"}}{{.}}{{end}}") || {
        log_error "Unable to read object-storage Secret $target_secret"
        return 1
    }
    if [ -z "$encoded_value" ]; then
        log_error "Object-storage Secret $target_secret is missing key $key"
        return 1
    fi
    if ! printf '%s' "$encoded_value" | base64 -d >"$output_file"; then
        log_error "Object-storage Secret $target_secret key $key is not valid base64"
        return 1
    fi
}

validate_secret() (
    target_secret=$1
    validation_directory=$(mktemp -d)
    trap 'rm -rf "$validation_directory"' EXIT INT TERM

    read_secret_key "$target_secret" object-storage.yaml \
        "$validation_directory/object-storage.yaml"
    read_secret_key "$target_secret" seaweedfs_s3_config \
        "$validation_directory/seaweedfs_s3_config"

    if ! grep -Eq '^access_key_id: [[:alnum:]]{20,}$' \
            "$validation_directory/object-storage.yaml" || \
            ! grep -Eq '^access_key: [[:alnum:]]{32,}$' \
            "$validation_directory/object-storage.yaml" || \
            ! grep -Fqx 'addressing_style: path' \
            "$validation_directory/object-storage.yaml"; then
        log_error "Object-storage Secret $target_secret key object-storage.yaml has invalid format"
        return 1
    fi
    if ! grep -Fq '"actions":["Admin","Read","Write"]' \
            "$validation_directory/seaweedfs_s3_config"; then
        log_error "Object-storage Secret $target_secret key seaweedfs_s3_config has invalid format"
        return 1
    fi

    rm -rf "$validation_directory"
    trap - EXIT INT TERM
)

random_hex() {
    byte_count=$1
    od -An -N "$byte_count" -tx1 /dev/urandom | tr -d ' \n'
}

create_secret() (
    target_secret=$1
    creation_directory=$(mktemp -d)
    trap 'rm -rf "$creation_directory"' EXIT INT TERM

    access_key_id=$(random_hex 12)
    secret_access_key=$(random_hex 32)
    printf 'access_key_id: %s\naccess_key: %s\naddressing_style: path\n' \
        "$access_key_id" "$secret_access_key" \
        >"$creation_directory/object-storage.yaml"
    printf '%s' \
        "{\"identities\":[{\"name\":\"osmo\",\"credentials\":[{\"accessKey\":\"$access_key_id\",\"secretKey\":\"$secret_access_key\"}],\"actions\":[\"Admin\",\"Read\",\"Write\"]}]}" \
        >"$creation_directory/seaweedfs_s3_config"

    kubectl create secret generic "$target_secret" \
        --namespace "$namespace" \
        --from-file=object-storage.yaml="$creation_directory/object-storage.yaml" \
        --from-file=seaweedfs_s3_config="$creation_directory/seaweedfs_s3_config" \
        --dry-run=client \
        -o yaml >"$creation_directory/secret.yaml"
    kubectl label --local -f "$creation_directory/secret.yaml" \
        app.kubernetes.io/managed-by=osmo-object-storage-bootstrap \
        "app.kubernetes.io/instance=$release_name" \
        -o yaml >"$creation_directory/labeled-secret.yaml"
    kubectl annotate --local -f "$creation_directory/labeled-secret.yaml" \
        osmo.nvidia.com/credential-source=osmo-chart-bootstrap \
        -o yaml >"$creation_directory/annotated-secret.yaml"

    if kubectl create -f "$creation_directory/annotated-secret.yaml" >/dev/null; then
        printf 'INFO Created object-storage Secret %s\n' "$target_secret"
        rm -rf "$creation_directory"
        trap - EXIT INT TERM
        return
    fi

    existing_name=$(read_secret_name "$target_secret") || {
        log_error "Unable to verify object-storage Secret $target_secret after create failure"
        return 1
    }
    if [ -z "$existing_name" ]; then
        log_error "Unable to create object-storage Secret $target_secret"
        return 1
    fi
    validate_secret "$target_secret"
    printf 'INFO Object-storage Secret %s was created concurrently; preserving it\n' \
        "$target_secret"
    rm -rf "$creation_directory"
    trap - EXIT INT TERM
)

ensure_secret() {
    target_secret=$1
    existing_name=$(read_secret_name "$target_secret") || {
        log_error "Unable to read object-storage Secret $target_secret"
        return 1
    }
    if [ -n "$existing_name" ]; then
        validate_secret "$target_secret"
        printf 'INFO Object-storage Secret %s already exists; preserving it\n' \
            "$target_secret"
        return
    fi
    if [ "$fail_if_missing" = true ]; then
        log_error "Object-storage Secret $target_secret is missing during upgrade; restore it instead of generating new credentials"
        return 1
    fi
    create_secret "$target_secret"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --fail-if-missing)
            fail_if_missing=true
            shift
            ;;
        --namespace|--release-name|--secret-name)
            if [ "$#" -lt 2 ]; then
                log_error "Missing value for $1"
                exit 2
            fi
            case "$1" in
                --namespace) namespace=$2 ;;
                --release-name) release_name=$2 ;;
                --secret-name) secret_name=$2 ;;
            esac
            shift 2
            ;;
        *)
            log_error "Unknown argument $1"
            exit 2
            ;;
    esac
done

if [ -z "$namespace" ] || [ -z "$release_name" ] || [ -z "$secret_name" ]; then
    log_error 'Namespace, release name, and Secret name are required'
    exit 2
fi

ensure_secret "$secret_name"
