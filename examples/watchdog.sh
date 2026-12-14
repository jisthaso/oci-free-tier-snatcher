#!/usr/bin/env bash
# Watchdog: restart any snatcher copy that died (VM reboot, OOM, session
# cleanup, ...). Run from cron every 5 minutes, e.g.:
#
#   */5 * * * * /path/to/oci-free-tier-snatcher/examples/watchdog.sh
#
# It only restarts copies whose process is gone. A copy that landed its
# instance exits on its own and, on the next watchdog pass, would be
# restarted once, see the same-named instance, and exit again -- harmless,
# but once everything has landed you should remove the cron entry.
set -u

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$DIR" || exit 1

# name:script:start-delay-seconds   (delays stagger the three copies)
COPIES=(
  "a1-1c6g:scripts/snatch-a1-1c6g.sh:0"
  "a1-2c12g:scripts/snatch-a1-2c12g.sh:40"
  "e2-micro:scripts/snatch-e2-micro.sh:80"
)

for entry in "${COPIES[@]}"; do
  name="${entry%%:*}"; rest="${entry#*:}"
  script="${rest%%:*}"; delay="${rest##*:}"
  if pgrep -f "$script" >/dev/null 2>&1; then
    continue
  fi
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $name not running; restarting (delay ${delay}s)"
  setsid nohup env START_DELAY_SEC="$delay" \
    bash "$DIR/$script" >> "$DIR/snatch-${name}.out" 2>&1 < /dev/null &
done
