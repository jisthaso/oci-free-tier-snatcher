#!/usr/bin/env bash
# Preset: A1.Flex 2 OCPU / 12 GB (the full Always Free A1 allowance).
# Shares INSTANCE_NAME with the 1c6g preset on purpose: whichever lands
# first, the other copy sees the same-named instance and stops.
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SHAPE="${SHAPE:-VM.Standard.A1.Flex}"
export OCPUS="${OCPUS:-2}"
export MEMORY_GB="${MEMORY_GB:-12}"
export INSTANCE_NAME="${INSTANCE_NAME:-a1-ubuntu-arm64}"
export BOOT_VOLUME_GB="${BOOT_VOLUME_GB:-60}"
exec bash "$DIR/snatch.sh"
