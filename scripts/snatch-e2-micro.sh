#!/usr/bin/env bash
# Preset: E2.1.Micro (Always Free allows 2 of these).
# Boot volume minimum is 50 GB; anything smaller is rejected with
# InvalidParameter. A1 60 + E2 50 + E2 50 = 160 GB, inside the 200 GB
# Always Free block-volume pool.
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SHAPE="${SHAPE:-VM.Standard.E2.1.Micro}"
export INSTANCE_NAME="${INSTANCE_NAME:-e2-micro-2}"
export BOOT_VOLUME_GB="${BOOT_VOLUME_GB:-50}"
exec bash "$DIR/snatch.sh"
