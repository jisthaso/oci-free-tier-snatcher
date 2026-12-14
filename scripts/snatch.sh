#!/usr/bin/env bash
# oci-free-tier-snatcher core loop.
# Repeatedly tries to launch one Oracle Cloud Always Free instance until
# capacity appears. Safe to run several copies in parallel (see README).
set -u

# ---------------------------------------------------------------------------
# Configuration (all overridable via environment variables)
# ---------------------------------------------------------------------------
OCI_BIN="${OCI_BIN:-oci}"                 # path to the OCI CLI binary
OCI_PROFILE="${OCI_PROFILE:-DEFAULT}"     # profile name in ~/.oci/config
REGION="${REGION:-us-sanjose-1}"          # example only: set to YOUR home region
# Availability domain. Leave empty to auto-pick the first AD in REGION.
# AD names look like "<tenancy-prefix>:US-SANJOSE-1-AD-1" and differ per tenancy.
AVAILABILITY_DOMAIN="${AVAILABILITY_DOMAIN:-}"
# Compartment to create the instance in. Leave empty to use the tenancy root
# compartment read from ~/.oci/config.
COMPARTMENT_ID="${COMPARTMENT_ID:-}"
# Public subnet OCID. Leave empty to auto-pick the first subnet in the
# compartment (you need a VCN with a public subnet first; see README).
SUBNET_ID="${SUBNET_ID:-}"
# OS image OCID. Leave empty to auto-pick the latest Canonical Ubuntu image
# compatible with SHAPE (see README for how to list images manually).
IMAGE_ID="${IMAGE_ID:-}"
IMAGE_OS="${IMAGE_OS:-Canonical Ubuntu}"
IMAGE_OS_VERSION="${IMAGE_OS_VERSION:-24.04}"

INSTANCE_NAME="${INSTANCE_NAME:-free-instance}"
SHAPE="${SHAPE:-VM.Standard.A1.Flex}"     # or VM.Standard.E2.1.Micro
OCPUS="${OCPUS:-1}"                       # A1.Flex only (ignored for E2.1.Micro)
MEMORY_GB="${MEMORY_GB:-6}"               # A1.Flex only
BOOT_VOLUME_GB="${BOOT_VOLUME_GB:-50}"    # OCI minimum is 50; smaller is rejected
BOOT_VOLUME_VPUS="${BOOT_VOLUME_VPUS:-10}" # 10 = balanced (free-tier safe default)
SSH_PUBKEY_FILE="${SSH_PUBKEY_FILE:-$HOME/.ssh/id_ed25519.pub}"

INTERVAL_SEC="${INTERVAL_SEC:-120}"             # wait between capacity retries
RATE_LIMIT_WAIT_SEC="${RATE_LIMIT_WAIT_SEC:-300}" # wait after HTTP 429
LIMIT_WAIT_SEC="${LIMIT_WAIT_SEC:-300}"         # wait after LimitExceeded
START_DELAY_SEC="${START_DELAY_SEC:-0}"         # stagger parallel copies
LOG_FILE="${LOG_FILE:-./snatch-${INSTANCE_NAME}.log}"

oci() { "$OCI_BIN" --profile "$OCI_PROFILE" --region "$REGION" "$@"; }
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }
die() { log "ERROR: $*"; exit 1; }

command -v "$OCI_BIN" >/dev/null 2>&1 || die "OCI CLI not found: $OCI_BIN (install it, see README)"
[ -f "$SSH_PUBKEY_FILE" ] || die "SSH public key not found: $SSH_PUBKEY_FILE"

# --- Resolve compartment (default: tenancy root from ~/.oci/config) --------
if [ -z "$COMPARTMENT_ID" ]; then
  COMPARTMENT_ID=$(awk -v p="[$OCI_PROFILE]" '
    $0 == p { in_profile = 1; next }
    /^\[/   { in_profile = 0 }
    in_profile && /^tenancy[[:space:]]*=/ {
      sub(/^tenancy[[:space:]]*=[[:space:]]*/, ""); print; exit
    }' "$HOME/.oci/config" 2>/dev/null)
  [ -n "$COMPARTMENT_ID" ] || die "could not read tenancy from ~/.oci/config; set COMPARTMENT_ID"
fi

# --- Resolve availability domain -------------------------------------------
if [ -z "$AVAILABILITY_DOMAIN" ]; then
  AVAILABILITY_DOMAIN=$(oci iam availability-domain list \
    --compartment-id "$COMPARTMENT_ID" \
    --query 'data[0].name' --raw-output 2>/dev/null)
  [ -n "$AVAILABILITY_DOMAIN" ] && [ "$AVAILABILITY_DOMAIN" != "null" ] \
    || die "could not list availability domains; set AVAILABILITY_DOMAIN"
fi

# --- Resolve subnet ----------------------------------------------------------
if [ -z "$SUBNET_ID" ]; then
  SUBNET_ID=$(oci network subnet list \
    --compartment-id "$COMPARTMENT_ID" --all \
    --query 'data[?prohibitPublicIPOnVnic==`false`].id | [0]' --raw-output 2>/dev/null)
  [ -n "$SUBNET_ID" ] && [ "$SUBNET_ID" != "null" ] \
    || die "no public subnet found; create a VCN first (README) or set SUBNET_ID"
fi

# --- Resolve image -----------------------------------------------------------
if [ -z "$IMAGE_ID" ]; then
  IMAGE_ID=$(oci compute image list \
    --compartment-id "$COMPARTMENT_ID" \
    --operating-system "$IMAGE_OS" \
    --operating-system-version "$IMAGE_OS_VERSION" \
    --shape "$SHAPE" \
    --sort-by TIMECREATED --sort-order DESC \
    --query 'data[0].id' --raw-output 2>/dev/null)
  [ -n "$IMAGE_ID" ] && [ "$IMAGE_ID" != "null" ] \
    || die "no $IMAGE_OS $IMAGE_OS_VERSION image for $SHAPE in $REGION; set IMAGE_ID"
fi

log "target: name=$INSTANCE_NAME shape=$SHAPE ocpus=$OCPUS mem=${MEMORY_GB}G boot=${BOOT_VOLUME_GB}G/${BOOT_VOLUME_VPUS}vpu region=$REGION ad=$AVAILABILITY_DOMAIN"

# Stagger parallel copies so they do not hit the API in the same second.
if [ "$START_DELAY_SEC" -gt 0 ] 2>/dev/null; then
  log "start delay ${START_DELAY_SEC}s (staggering parallel copies)"
  sleep "$START_DELAY_SEC"
fi

# Shape config only applies to flexible shapes.
SHAPE_CONFIG_ARGS=()
case "$SHAPE" in
  *.Flex) SHAPE_CONFIG_ARGS=(--shape-config "{\"ocpus\":$OCPUS,\"memoryInGBs\":$MEMORY_GB}") ;;
esac

COUNT=0
while true; do
  COUNT=$((COUNT + 1))

  # Duplicate guard: if an instance with this name already exists (e.g. a
  # parallel copy landed it), stop instead of creating a second one.
  EXISTING=$(oci compute instance list -c "$COMPARTMENT_ID" --all --output json 2>/dev/null \
    | INSTANCE_NAME="$INSTANCE_NAME" python3 -c '
import json, os, sys
try:
    data = json.load(sys.stdin).get("data", [])
except Exception:
    data = []
name = os.environ["INSTANCE_NAME"]
print(next((x["id"] for x in data
            if x.get("display-name") == name
            and x.get("lifecycle-state") != "TERMINATED"), ""))
' 2>/dev/null || true)
  if [ -n "${EXISTING:-}" ]; then
    log "instance '$INSTANCE_NAME' already exists ($EXISTING); stopping."
    break
  fi

  log "[attempt $COUNT] launching $INSTANCE_NAME ..."
  OUT=$(oci compute instance launch \
    --availability-domain "$AVAILABILITY_DOMAIN" \
    --compartment-id "$COMPARTMENT_ID" \
    --display-name "$INSTANCE_NAME" \
    --shape "$SHAPE" \
    "${SHAPE_CONFIG_ARGS[@]}" \
    --source-details "{\"sourceType\":\"image\",\"imageId\":\"$IMAGE_ID\",\"bootVolumeSizeInGBs\":$BOOT_VOLUME_GB,\"bootVolumeVpusPerGB\":$BOOT_VOLUME_VPUS}" \
    --subnet-id "$SUBNET_ID" \
    --assign-public-ip true \
    --ssh-authorized-keys-file "$SSH_PUBKEY_FILE" \
    --wait-for-state RUNNING \
    --max-wait-seconds 1800 2>&1)
  CODE=$?
  echo "$OUT" >> "$LOG_FILE"

  if [ "$CODE" -eq 0 ]; then
    log "SUCCESS after $COUNT attempt(s): $INSTANCE_NAME is RUNNING."
    echo "$OUT"
    break
  elif [ "$CODE" -eq 2 ]; then
    # --wait-for-state timed out; the instance may exist anyway.
    log "wait-for-RUNNING timed out; re-checking existing instances in ${INTERVAL_SEC}s"
    sleep "$INTERVAL_SEC"
  elif echo "$OUT" | grep -qi 'out of host capacity\|OutOfHostCapacity'; then
    log "no capacity in $AVAILABILITY_DOMAIN; retry in ${INTERVAL_SEC}s"
    sleep "$INTERVAL_SEC"
  elif echo "$OUT" | grep -qi 'TooManyRequests\|Too many requests'; then
    log "rate limited (429); backing off ${RATE_LIMIT_WAIT_SEC}s"
    sleep "$RATE_LIMIT_WAIT_SEC"
  elif echo "$OUT" | grep -qi 'LimitExceeded'; then
    # KEY FIX: when several copies run in parallel, their in-flight launch
    # requests stack against the free-tier quota (e.g. 1 OCPU + 2 OCPU > 2
    # OCPU limit) and OCI reports LimitExceeded even though nothing is
    # running. That is a false alarm, not a real quota exhaustion: wait and
    # retry. If a parallel copy actually landed the instance, the duplicate
    # guard at the top of the next loop stops this copy.
    log "LimitExceeded (common false alarm with parallel copies); waiting ${LIMIT_WAIT_SEC}s and retrying"
    sleep "$LIMIT_WAIT_SEC"
  elif echo "$OUT" | grep -qi 'InvalidParameter\|NotAuthorizedOrNotFound\|InvalidParameterValue'; then
    log "fatal parameter/permission error (exit $CODE); stopping to avoid pointless retries. See $LOG_FILE"
    break
  elif echo "$OUT" | grep -qi 'RequestException\|timed out\|Connection\|InternalError\|502\|503\|504'; then
    log "transient network/server error; retry in ${INTERVAL_SEC}s"
    sleep "$INTERVAL_SEC"
  else
    log "unrecognized error (exit $CODE); stopping. See $LOG_FILE"
    break
  fi
done
