#!/usr/bin/env bash
# Wait for the latest exact slug; unsuccessful terminal states fail.
set -euo pipefail
[[ $# -gt 0 ]] || { echo 'usage: wait-job.sh <slug>...' >&2; exit 2; }
status="$(dirname "${BASH_SOURCE[0]}")/status.mjs"
rc=0
for slug in "$@"; do
  while :; do
    if rows=$(node "$status" slug "$slug"); then
      state=$(awk -F '|' '
        {
          v=$5; gsub(/^[ \t]+|[ \t]+$/, "", v)
          if(v=="running") {run=$6; latest=v}
          else if(run=="" || run==$6) latest=v
        }
        END {print latest}' <<< "$rows")
      case "$state" in
        done) break ;;
        failed|blocked|cancelled) rc=1; break ;;
      esac
    elif [[ $? -ne 1 ]]; then
      echo 'wait-job: status query failed' >&2
      exit 2
    fi
    sleep 30
  done
done
exit "$rc"
