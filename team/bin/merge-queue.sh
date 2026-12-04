#!/usr/bin/env bash
# Prepare a clean agents/<agent>/ai-office checkout with reviewed commits.
# From the team repository, run: bash team/bin/merge-queue.sh <agent> <slug>
# Read STATUS.md for the merge result; exit 2 means conflicts and exit 3 means failed tests.
# For a release, detach a clean AI Office copy at origin/main and prepare the signing key.
# In that copy, run: bash <dev-team>/team/bin/release.sh
set -euo pipefail

if [[ $# != 2 || ! $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ || ! $2 =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
  echo "Usage: bash team/bin/merge-queue.sh <agent> <slug>" >&2
  exit 1
fi
agent=$1 slug=$2
team=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd -- "$team/../agents/$agent/ai-office"
lock="$team/.ai-office-queue.lock"
mkdir -- "$lock" || {
  echo "AI Office queue is busy: $lock. See release.sh for stale-lock recovery." >&2
  exit 1
}
trap 'rm -f -- "$lock/tests" "$lock/retry"; rmdir -- "$lock"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

status() {
  printf '| %s | %s | %s | %s | %s |\n' "$(date +%H:%M)" "$agent" "$1" "$2" "$3" >> "$team/STATUS.md"
}

require_clean() {
  local changes
  changes=$(git status --porcelain --untracked-files=all)
  if [[ -n $changes || -e $(git rev-parse --git-path MERGE_HEAD) ]]; then
    echo "Finish existing Git operations and clean the AI Office working tree." >&2
    exit 1
  fi
}

check_secrets() {
  local paths
  paths=$(git log --format= --name-only --full-history -m -z "$base..HEAD" -- \
    ':(glob,icase)**/.env*' ':(glob,icase)**/*.key' ':(glob,icase)**/*.pem' | tr -d '\000\n')
  if [[ -n $paths ]]; then
    status "$slug-merge" blocked "Restricted file in outgoing commits"
    exit 1
  fi
}

run_tests() {
  local result=0 spec
  local -x FORCE_COLOR=0
  npm.cmd test > "$lock/tests" 2>&1 || result=$?
  cat "$lock/tests"
  # The spec reporter repeats each failed name with its source location after the totals.
  spec=$(node - "$lock/tests" <<'NODE'
const { readFileSync } = require('node:fs');
const log = readFileSync(process.argv[2], 'utf8');
const passes = [...log.matchAll(/^ℹ pass (\d+)\r?$/gm)];
const fails = [...log.matchAll(/^ℹ fail (\d+)\r?$/gm)];
const failed = [...log.matchAll(/^test at (.+\.test\.mjs):\d+:\d+\r?\n✖ (.+) \([\d.]+ms\)\r?$/gm)];
const total = fails.reduce((sum, match) => sum + Number(match[1]), 0);
if (passes.length !== 2 || fails.length !== 2 || total !== failed.length ||
    !/^Smoke passed: 12 checks\r?$/m.test(log)) process.exit(1);
console.log(passes.map((match, index) => Number(match[1]) + Number(fails[index][1])).join(' '));
for (const [, file, name] of failed) {
  console.log(JSON.stringify({ name, file }));
}
NODE
  ) || return 1
  local counts=${spec%%$'\n'*}
  read -r main_pass qa_pass <<< "$counts"
  if [[ $spec == "$counts" ]]; then
    [[ $result == 0 ]]
    return
  fi
  [[ $result == 1 ]] || return 1
  local retry_failed=0
  while IFS= read -r failure; do
    node - "$failure" > "$lock/retry" 2>&1 <<'NODE' || retry_failed=1
const { spawnSync } = require('node:child_process');
const { name, file } = JSON.parse(process.argv[2]);
const pattern = '^' + name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '$';
const run = spawnSync(process.execPath, ['--test', '--test-reporter=spec',
  '--test-name-pattern', pattern, '--', file], { encoding: 'utf8' });
const output = run.stdout || '';
process.stdout.write(output);
process.stderr.write(run.stderr || '');
process.exit(run.status === 0 && /^ℹ pass 1\r?$/m.test(output) && /^ℹ fail 0\r?$/m.test(output) ? 0 : 1);
NODE
    cat "$lock/retry"
  done <<< "${spec#*$'\n'}"
  return "$retry_failed"
}

require_clean
original=$(git rev-parse --verify HEAD)
base=
for attempt in 0 1 2; do
  git fetch origin main
  previous_base=$base
  base=$(git rev-parse FETCH_HEAD)
  if [[ $attempt != 0 && $base == "$previous_base" ]]; then
    echo "Push failed and origin/main has not advanced." >&2
    exit 1
  fi
  if git merge-base --is-ancestor "$original" "$base"; then
    echo "No unpublished commit to merge." >&2
    exit 1
  fi
  check_secrets
  if ! git merge --no-edit "$base"; then
    conflicts=$(git -c core.quotePath=false diff --name-only --diff-filter=U | paste -sd ',' -)
    reason=${conflicts:-"git merge failed"}
    if [[ -e $(git rev-parse --git-path MERGE_HEAD) ]] && ! git merge --abort; then
      reason+=" (git merge --abort failed; clean the checkout before retrying)"
    fi
    status "$slug-merge" blocked "${reason//|/\\|}"
    [[ -z $conflicts ]] || exit 2
    exit 1
  fi
  check_secrets
  tested=$(git rev-parse HEAD)
  if ! run_tests; then
    status "$slug-merge" blocked "npm test failed"
    exit 3
  fi
  require_clean
  [[ $(git rev-parse HEAD) == "$tested" ]] || { echo "HEAD changed during testing." >&2; exit 1; }
  if push=$(git -c push.followTags=false push --porcelain --no-follow-tags --recurse-submodules=no origin "$tested:refs/heads/main" 2>&1); then
    printf '%s\n' "$push"
    status "$slug" merged "${tested:0:7} — npm test $main_pass/0 + $qa_pass/0, smoke 12"
    exit 0
  fi
  printf '%s\n' "$push" >&2
  if [[ $attempt == 2 ]]; then
    exit 1
  fi
done
