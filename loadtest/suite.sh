#!/usr/bin/env bash
# Host-side. The whole load + fault suite in every layout, unattended:
#   for each layout: ./lab.sh up, deploy, verify, then loadtest/run.sh all
#   finally: back to the external layout (verified)
# A failure in one layout is logged and the suite moves on.
#   loadtest/suite.sh [layouts...]        default: external in-cluster operator
# Output: $RESULTS (default results/<date>)/suite.log and per-run directories.
set -uo pipefail
cd "$(dirname "$0")/.."
export RESULTS=${RESULTS:-results/$(date +%Y%m%d)}
mkdir -p "$RESULTS"
LOG="$RESULTS/suite.log"
layouts=("$@"); [[ ${#layouts[@]} -eq 0 ]] && layouts=(external in-cluster operator)
say() { echo "######## $(date '+%F %T') $*" | tee -a "$LOG"; }

for l in "${layouts[@]}"; do
  say "LAYOUT=$l: up + deploy + verify"
  if ! { LAYOUT=$l ./lab.sh up && LAYOUT=$l ./lab.sh deploy && LAYOUT=$l ./lab.sh verify; } >> "$LOG" 2>&1; then
    say "LAYOUT=$l: setup or verify FAILED, skipping its load tests (see log)"
    continue
  fi
  say "LAYOUT=$l: load + fault scenarios"
  LAYOUT=$l loadtest/run.sh all 2>&1 | tee -a "$LOG" | grep -E '^(==>|---|  (before|fault|after|longest|failures|total|SKIPPED|pre-check))' || true
  say "LAYOUT=$l: done"
done
say "back to the external layout"
{ LAYOUT=external ./lab.sh up && LAYOUT=external ./lab.sh deploy && LAYOUT=external ./lab.sh verify; } >> "$LOG" 2>&1 \
  && say "external layout verified" || say "external layout verify FAILED (see log)"
