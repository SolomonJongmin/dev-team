#!/usr/bin/env bash
set -euo pipefail
fixture=$(mktemp -d "$PWD/.job-tmp/agy-usage.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/team/bin" "$fixture/team/profiles/jun" "$fixture/team/roles" "$fixture/bin"
cp team/bin/{run-antigravity,job-common,profile-id}.sh "$fixture/team/bin/"
cp team/profiles/jun/{soul,workstyle,memory}.md "$fixture/team/profiles/jun/"
cp team/roles/developer.md "$fixture/team/roles/"
printf 'Synthetic regression brief\n' > "$fixture/brief.md"
cat > "$fixture/bin/agy" <<'ENGINE'
#!/usr/bin/env bash
case "$CASE" in
  success|write-failure) echo '{"status":"SUCCESS","response":"Ordinary report.","usage":{"total_tokens":42}}' ;;
  failure) echo '{"status":"FAILED","usage":{"total_tokens":99}}'; exit 3 ;;
  missing-usage) echo '{"status":"SUCCESS","response":"Ordinary report."}' ;;
  invalid-usage) echo '{"status":"SUCCESS","response":"Ordinary report.","usage":{"total_tokens":"42"}}' ;;
  blocked-report) echo '{"status":"SUCCESS","response":"BLOCKED: fixture","usage":{"total_tokens":99}}' ;;
  *) exit 99 ;;
esac
ENGINE
chmod +x "$fixture/bin/agy"
export PATH="$fixture/bin:$PATH"
ledger="$fixture/team/antigravity-usage"
week=$(node -p 'const kst = new Date(Date.now() + 32400000); new Date(Date.UTC(kst.getUTCFullYear(), kst.getUTCMonth(), kst.getUTCDate() - (kst.getUTCDay() + 6) % 7)).toISOString().slice(0, 10)')
passed=0 failed=0
run() {
  local test_case=$1 expected_state=$2 expected_exit=$3 expected_text=$4
  local output rc=0 report
  output=$(CASE="$test_case" bash "$fixture/team/bin/run-antigravity.sh" jun developer "$fixture" "$fixture/brief.md" 2>"$fixture/diagnostics") || rc=$?
  report=${output#* }
  [[ $rc == "$expected_exit" && $output == "$expected_state "* && -f $report ]] &&
    grep -Fxq "$expected_text" "$report" &&
    grep -Fq "| $expected_state | $report |" "$fixture/team/STATUS.md"
}
check() {
  local test_case=$1
  shift
  if "$@"; then
    printf 'PASS %s\n' "$test_case"
    passed=$((passed + 1))
  else
    printf 'FAIL %s\n' "$test_case"
    failed=$((failed + 1))
  fi
}
without_record() {
  run "$@" && [[ ! -e $ledger ]]
}
with_record() {
  run success done 0 'Ordinary report.' &&
    cmp -s "$ledger/$week.log" <(printf '\n42\n')
}
write_failure() {
  mv "$ledger" "$fixture/saved-ledger" 2>/dev/null || [[ ! -e $ledger ]] || return 1
  touch "$ledger" &&
    run write-failure done 0 'Ordinary report.' &&
    grep -Fxq 'Could not record Antigravity usage.' "$fixture/diagnostics"
}
check failure without_record failure failed 3 'FAILED: Antigravity reported an unsuccessful run (process exit: 3).'
check missing-usage without_record missing-usage done 0 'Ordinary report.'
check invalid-usage without_record invalid-usage done 0 'Ordinary report.'
check blocked-report without_record blocked-report blocked 1 'BLOCKED: fixture'
check success with_record
check write-failure write_failure
printf '%s passed, %s failed\n' "$passed" "$failed"
(( failed == 0 ))
