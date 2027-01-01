#!/usr/bin/env bash
set -euo pipefail

KSU_FLAVOR=sukisu exec bash "$(dirname "$0")/build_rock_kernel.sh" "$@"
