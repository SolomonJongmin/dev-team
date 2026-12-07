#!/usr/bin/env bash
# Exercise the launchers against a disposable STATUS board and shell-only engines.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mkdir -p "$root/.job-tmp"
fixture=$(mktemp -d "$root/.job-tmp/launcher-signals.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/team/bin" "$fixture/work"
cp "$root"/team/bin/{job-common,profile-id,run-codex,run-claude,run-review}.sh "$fixture/team/bin/"
cp -R "$root/team/profiles" "$root/team/roles" "$fixture/team/"
printf 'Fake launcher job\n' > "$fixture/brief.md"
export fixture
export CODEX_FULL_ACCESS=0 CLAUDE_FULL_ACCESS=0 REVIEWER=dohyun

fake_engine() {
  local output= child
  while (( $# )); do
    if [[ "$1" == -o ]]; then output=$2; shift; fi
    shift
  done
  if [[ "$test_mode" == cancel ]]; then
    (while :; do sleep 1; done) &
    child=$!
    printf '%s %s\n' "$BASHPID" "$child" > "$fixture/pids"
    wait "$child"
  elif [[ -n "$output" ]]; then
    printf 'fake report\n' > "$output"
  else
    printf 'fake report\n'
  fi
}
codex() { fake_engine "$@"; }
claude() { fake_engine "$@"; }
git() { printf 'fake review diff\n'; }
taskkill.exe() {
  # The sandbox denies native taskkill. The fake tree is entirely in Bash's group.
  local pgid
  [[ "$1" == /PID && "$3" == /T && "$4" == /F ]] || return 1
  pgid=$(ps | awk -v winpid="$2" '$4 == winpid { print $3 }')
  [[ -n "$pgid" ]] && kill -KILL -- "-$pgid"
}
engine_alive() {
  if [[ "$OSTYPE" == msys* ]]; then
    kill -0 "$1" 2>/dev/null
  else
    ps -p "$1" -o stat= | grep -q '^[^Z]'
  fi
}
date() {
  if [[ "$1" == '+%Y-%m-%d %H:%M:%S' && -s "$fixture/team/STATUS.md" ]]; then
    if [[ "$test_mode" == late ]]; then
      kill -TERM "$$"
    elif [[ "$test_mode" == cancel ]]; then
      local engine_pid child_pid
      if read -r engine_pid child_pid < "$fixture/pids" &&
        { engine_alive "$engine_pid" || engine_alive "$child_pid"; }; then
        printf 'terminal append before engine exit\n' > "$fixture/premature"
      fi
    fi
  fi
  command date "$@"
}
export -f fake_engine codex claude git taskkill.exe engine_alive date

run_case() {
  local launcher=$1 mode=$2 engine=${3:-codex} pid rc=0 expected=0 state=done
  local engine_pid child_pid i rows_ok=0 engine_stopped=0
  local args=(jun developer "$fixture/work" "$fixture/brief.md")
  [[ "$launcher" != review ]] || args=("$fixture/work" HEAD fake)
  : > "$fixture/team/STATUS.md"
  : > "$fixture/pids"
  : > "$fixture/premature"
  REVIEW_ENGINE=$engine test_mode=$mode bash "$fixture/team/bin/run-$launcher.sh" "${args[@]}" > "$fixture/output" &
  pid=$!
  if [[ "$mode" == cancel ]]; then
    expected=143 state=cancelled
    for (( i=0; i<200; i++ )); do
      [[ $(cat "$fixture/pids") == *' '* ]] && break
      sleep 0.05
    done
    if ! read -r engine_pid child_pid < "$fixture/pids"; then
      kill -TERM "$pid" 2>/dev/null || :
      wait "$pid" || :
      return 1
    fi
    kill -TERM "$pid" || return 1
  fi
  wait "$pid" || rc=$?
  if [[ "$mode" == cancel ]]; then
    if ! engine_alive "$engine_pid" && ! engine_alive "$child_pid"; then
      engine_stopped=1
    fi
    # Clean up a surviving fake on a regression.
    kill -TERM "$child_pid" "$engine_pid" 2>/dev/null || :
  fi
  awk -F ' *[|] *' -v state="$state" '
    NR == 1 { worker=$3; slug=$4; report=$6; running=($5 == "running") }
    NR == 2 { terminal=($3 == worker && $4 == slug && $5 == state && $6 == report) }
    END { exit !(NR == 2 && running && terminal) }
  ' "$fixture/team/STATUS.md" && rows_ok=1
  [[ "$rc" == "$expected" && "$rows_ok" == 1 ]] || return 1
  if [[ "$mode" == cancel ]]; then
    [[ "$engine_stopped" == 1 && ! -s "$fixture/premature" ]]
  else
    [[ $(cat "$fixture/output") == "done $(awk -F ' *[|] *' 'NR == 2 { print $6 }' "$fixture/team/STATUS.md")" ]]
  fi
}

passed=0 failed=0
for entry in codex claude review:codex review:claude; do
  for mode in normal cancel late; do
    if run_case "${entry%%:*}" "$mode" "${entry##*:}"; then
      passed=$((passed+1))
    else
      echo "FAIL: $entry $mode" >&2
      failed=$((failed+1))
    fi
  done
done
printf 'Launcher signal checks: %s passed, %s failed\n' "$passed" "$failed"
(( failed == 0 ))
