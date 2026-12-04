#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 0 ]]; then
  echo "Run bash <dev-team>/team/bin/release.sh from a clean, detached AI Office main copy." >&2
  exit 1
fi
team=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
lock="$team/.ai-office-queue.lock"
mkdir -- "$lock" || { echo "AI Office queue is busy: $lock" >&2; exit 1; }
staging=
trap 'if [[ -n $staging ]]; then rm -f -- "$staging/"*.exe "$staging/releases.json"; rmdir -- "$staging"; fi; rmdir -- "$lock"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cd -- "$(git rev-parse --show-toplevel)"
changes=$(git status --porcelain --untracked-files=all)
if [[ -n $changes || -e $(git rev-parse --git-path MERGE_HEAD) ]] || git symbolic-ref -q HEAD >/dev/null; then
  echo "Use a clean, detached AI Office main copy." >&2
  exit 1
fi
key="$(cygpath -u "${USERPROFILE:?USERPROFILE must be set}")/.ai-office-release/key"
if [[ ! -f $key || ! -r $key || ! -s $key ]]; then
  echo "AI Office release signing key absent or unreadable." >&2
  exit 1
fi
export OFFICE_RELEASE_KEY
OFFICE_RELEASE_KEY=$(cygpath -aw "$key")
git fetch origin main
base=$(git rev-parse FETCH_HEAD)
if [[ $(git rev-parse HEAD) != "$base" ]]; then
  echo "Detach at the current origin/main and retry." >&2
  exit 1
fi

version=$(node <<'NODE'
const fs = require('node:fs');
const source = fs.readFileSync('package.json', 'utf8');
const pkg = JSON.parse(source);
if (pkg.name !== 'ai-office' || !/^\d+\.\d+\.\d+$/.test(pkg.version) ||
    !/(^\s*"version"\s*:\s*)"\d+\.\d+\.\d+"/m.test(source)) {
  throw new Error('Expected AI Office package.json with a three-part version.');
}
const [major, minor, patch] = pkg.version.split('.');
const next = [major, minor, BigInt(patch) + 1n].join('.');
fs.writeFileSync('package.json', source.replace(/(^\s*"version"\s*:\s*)"\d+\.\d+\.\d+"/m,
  (_, prefix) => prefix + JSON.stringify(next)));
console.log(next);
NODE
)
heading=''
if [[ -f RELEASE-NOTES.md ]]; then
  heading=$(awk '/^##[[:space:]]/ { print; exit }' RELEASE-NOTES.md)
fi
version_pattern=${version//./\\.}
if [[ ! $heading =~ (^|[^0-9.])v?$version_pattern([^0-9.]|$) ]]; then
  echo "Warning: RELEASE-NOTES.md has no top release entry for $version." >&2
fi
git add -- package.json
git commit --only -m "Release $version" -- package.json
commit=$(git rev-parse HEAD)
[[ $(git diff-tree --no-commit-id --name-only -r "$commit") == package.json ]]
npm.cmd run dist

artifact=$(node - "$version" "$commit" <<'NODE'
const { readFileSync } = require('node:fs');
const { createHash, createPublicKey, verify } = require('node:crypto');
const [version, commit] = process.argv.slice(2);
const { releases, signature } = JSON.parse(readFileSync('dist/releases.json', 'utf8'));
const publicKey = createPublicKey(readFileSync(process.env.OFFICE_RELEASE_KEY));
const entry = releases[0];
const prefix = `AI Office Setup ${version}-${commit.slice(0, 7)}-`;
if (!signature || !verify(null, Buffer.from(JSON.stringify(releases)), publicKey, Buffer.from(signature, 'base64')) ||
    entry?.commit !== commit.slice(0, 7) || !entry.name.startsWith(prefix) ||
    !/^\d{8}-\d+\.exe$/.test(entry.name.slice(prefix.length)) ||
    createHash('sha256').update(readFileSync('dist/' + entry.name)).digest('hex') !== entry.sha256) {
  throw new Error('Expected a signed installer and matching release manifest for this commit.');
}
console.log(entry.name);
NODE
)

dest="$HOME/projects/ai-office-builds"
mkdir -p -- "$dest"
staging=$(mktemp -d "$dest/.release.XXXXXXXX")
cp -- "dist/$artifact" dist/releases.json "$staging/"
shopt -s nullglob nocaseglob
previous=()
for installer in "$dest/"*.exe; do
  file=${installer##*/}
  [[ ${file^^} == OLD_* ]] && continue
  if [[ -e $dest/OLD_$file || -L $dest/OLD_$file ]]; then
    echo "Archive already exists for $file. Resolve it before publishing." >&2
    exit 1
  fi
  previous+=("$file")
done
[[ ! -e $dest/$artifact && ! -L $dest/$artifact ]]
[[ $(git rev-parse HEAD) == "$commit" && $(git rev-parse HEAD^) == "$base" ]]
git -c push.followTags=false push --no-follow-tags --recurse-submodules=no origin HEAD:main
mv -- "$staging/$artifact" "$dest/$artifact"
mv -- "$staging/releases.json" "$dest/releases.json"
for file in "${previous[@]}"; do
  mv -- "$dest/$file" "$dest/OLD_$file"
done
printf '| %s | PL | office-release-%s | built | %s — %s, releases.json |\n' \
  "$(date +%H:%M)" "$version" "${commit:0:7}" "$artifact" >> "$team/STATUS.md"
