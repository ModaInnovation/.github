#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

prebuilt_dir="${GITHUB_WORKSPACE:-$PWD}/.build/bin"
prebuilt_path="${prebuilt_dir}/${MODA_APP_NAME}"
printf 'MODA_APP_NAME=%s\n' "$MODA_APP_NAME"
printf 'MODA_APP_SLUG=%s\n' "$MODA_APP_SLUG"
printf 'MODA_ENV_PREFIX=%s\n' "$MODA_ENV_PREFIX"
printf 'MODA_ARTIFACT_NAME=%s\n' "$MODA_ARTIFACT_NAME"
printf 'MODA_PREBUILT_DIR=%s\n' "$prebuilt_dir"
printf 'MODA_PREBUILT=%s\n' "$prebuilt_path"
printf '%s_PREBUILT=%s\n' "$MODA_ENV_PREFIX" "$prebuilt_path"
