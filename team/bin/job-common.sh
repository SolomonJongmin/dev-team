#!/usr/bin/env bash
# Atomic allocation prevents simultaneous reruns from overwriting reports.
roster_model() {
  [[ -f "$team/roster.json" ]] && command -v node >/dev/null || return 0
  node -e '
    const fs = require("node:fs");
    const [file, name, engine] = process.argv.slice(1);
    let roster;
    try {
      roster = JSON.parse(fs.readFileSync(file, "utf8"));
    } catch {
      process.exit(0);
    }
    if (!Array.isArray(roster)) process.exit(0);
    const matches = roster.filter(person => person &&
      (person.id === name.toLowerCase() || person.name === name));
    if (matches.length !== 1) process.exit(0);
    const person = matches[0];
    if (person.active === true && person.engine === engine &&
        typeof person.model === "string" && /^[a-zA-Z0-9][a-zA-Z0-9._-]*$/.test(person.model)) {
      process.stdout.write(person.model);
    }
  ' "$team/roster.json" "$name" "$1"
}

check_role_fit() {
  [[ "$role" =~ ^[a-z][a-z-]*$ ]] || { echo 'invalid role name' >&2; return 2; }
  case "$role" in researcher|architect|reviewer|qa)
    grep -Eq '^Mode: read-only\r?$' "$brief" || {
      echo "role $role requires Mode: read-only in the brief" >&2; return 2;
    } ;;
  esac
}
start_job() {
  mkdir -p "$team/reports"
  report=$(mktemp "$team/reports/$(date +%Y-%m-%d-%H%M%S)-$name-$slug.XXXXXX.md")
  final="$report.final.txt"
  if [[ "${1:-}" == tracked ]]; then
    job_open=0 job_recording=0 job_signal=0
    trap 'job_interrupted 143' TERM
    trap 'job_interrupted 130' INT
    trap 'job_interrupted 129' HUP
    trap 'job_exit' EXIT
    record_job_state running
    return
  fi
  status_row running
}
status_row() {
  echo "| $(date '+%Y-%m-%d %H:%M:%S') | $name | $slug | $1 | $report |" >> "$team/STATUS.md"
}
record_job_state() {
  local rc=0
  # Defer signal handling until the append and the in-memory state agree.
  job_recording=1
  if status_row "$1"; then
    job_open=0
    [[ "$1" != running ]] || job_open=1
  else
    rc=$?
  fi
  job_recording=0
  (( job_signal == 0 )) || exit "$job_signal"
  return "$rc"
}
job_interrupted() {
  (( job_signal != 0 )) || job_signal=$1
  (( job_recording )) || exit "$job_signal"
}
job_exit() {
  local rc=$? state=failed
  (( job_open )) || return "$rc"
  trap '' TERM INT HUP
  (( job_signal == 0 )) || state=cancelled
  status_row "$state" || echo "Could not record terminal STATUS for $report" >&2
  return "$rc"
}
job_environment() {
  mkdir -p "$PWD/.job-tmp"
  export TMP="$PWD/.job-tmp" TEMP="$PWD/.job-tmp" TMPDIR="$PWD/.job-tmp"
}
finish_job() {
  local rc=$1 state=done
  if [[ ! -s "$report" && -s "$final" ]]; then cat "$final" > "$report"; fi
  if head -n 1 "$report" | grep -q '^BLOCKED:'; then state=blocked
  elif (( rc != 0 )) || [[ ! -s "$report" ]]; then state=failed; fi
  record_job_state "$state"
  echo "$state $report"
  (( rc == 0 )) || return "$rc"
  [[ "$state" == done ]]
}
