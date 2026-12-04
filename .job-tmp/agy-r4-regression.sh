#!/usr/bin/env bash
set -euo pipefail
fixture=$(mktemp -d "$PWD/.job-tmp/agy-r4.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/team/bin" "$fixture/team/profiles/jun" "$fixture/team/roles" "$fixture/bin"
cp team/bin/{run-antigravity,job-common,profile-id}.sh "$fixture/team/bin/"
cp team/profiles/jun/{soul,workstyle,memory}.md "$fixture/team/profiles/jun/"
cp team/roles/{developer,reviewer}.md "$fixture/team/roles/"
printf 'Synthetic regression brief\n' > "$fixture/brief.md"
cat > "$fixture/bin/agy" <<'ENGINE'
#!/usr/bin/env bash
case "$CASE" in
  success) echo '{"status":"SUCCESS","response":"Ordinary report."}' ;;
  prose) echo '{"status":"SUCCESS","response":"Bearer authentication works."}' ;;
  header) echo '{"status":"SUCCESS","response":"Authorization: Bearer short"}' ;;
  standalone) echo '{"status":"SUCCESS","response":"Bearer Ab3_fixtureX"}' ;;
  timeout) exec sleep 30 ;;
  forced) trap '' TERM; exec sleep 30 ;;
  killed) kill -KILL "$$" ;;
  error) exit 3 ;;
  *) exit 99 ;;
esac
ENGINE
chmod +x "$fixture/bin/agy"
export PATH="$fixture/bin:$PATH"
passed=0 failed=0
run() {
  local test_case=$1 expected_status=$2 expected_exit=$3 expected_report=$4
  local seconds=${5:-20} role=${6:-developer} output rc=0 report
  output=$(CASE="$test_case" AGY_TIMEOUT_SECONDS="$seconds" bash "$fixture/team/bin/run-antigravity.sh" jun "$role" "$fixture" "$fixture/brief.md" 2>"$fixture/diagnostics") || rc=$?
  report=${output#* }
  if [[ $rc == "$expected_exit" && $output == "$expected_status "* && -f $report ]] &&
    grep -Fq -- "$expected_report" "$report" &&
    grep -Fq "| $expected_status | $report |" "$fixture/team/STATUS.md"; then
    printf '✓ %s\n' "$test_case"
    passed=$((passed + 1))
  else
    printf '✖ %s (expected %s/%s, got %s/%s)\n' "$test_case" "$expected_status" "$expected_exit" "${output%% *}" "$rc"
    failed=$((failed + 1))
  fi
}
run success done 0 'Ordinary report.'
run prose done 0 'Bearer authentication works.'
run header failed 1 'contained a possible credential'
run timeout blocked 124 'timed out' 2
run forced blocked 124 'timed out' 2
run killed failed 137 'process exit: 137'
run error failed 3 'process exit: 3'
run role blocked 1 'supports developer jobs only' 20 reviewer
run standalone failed 1 'contained a possible credential'
printf '%s passed, %s failed\n' "$passed" "$failed"
(( failed == 0 ))
