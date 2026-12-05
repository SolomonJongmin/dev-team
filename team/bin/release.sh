#!/usr/bin/env bash
set -euo pipefail

check_packaged_dependencies() {
  node - "$1" <<'NODE'
const { readFileSync, statSync } = require('node:fs');
const { join } = require('node:path');
const { dependencies } = JSON.parse(readFileSync('package.json', 'utf8'));
const missing = Object.keys(dependencies ?? {}).filter(name => {
  const dir = join(process.argv[2], 'node_modules', name);
  return !statSync(dir, { throwIfNoEntry: false })?.isDirectory() ||
    !statSync(join(dir, 'package.json'), { throwIfNoEntry: false })?.isFile();
});
if (missing.length) {
  console.error(`Missing packaged AI Office dependencies: ${missing.join(', ')}. Fix packaging and rebuild before publishing.`);
  process.exitCode = 1;
}
NODE
}

legacy_name=false
if [[ $# == 1 && $1 == --legacy-name ]]; then
  legacy_name=true
elif [[ $# != 0 ]]; then
  echo "Usage: bash <dev-team>/team/bin/release.sh [--legacy-name] from an AI Office checkout." >&2
  exit 1
fi
team=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
lock="$team/.ai-office-queue.lock"
# Stale-lock recovery: pause new queue/release launches for this team directory.
# On every host sharing it, confirm all queue/release shells and their Git,
# build, and publication children have exited (a reboot also confirms this
# for that host). Only then remove the lock's tests/retry files and the
# directory. Leave .release.pending in the builds directory and rerun release.
mkdir -- "$lock" || {
  echo "AI Office queue is busy: $lock. See release.sh for stale-lock recovery." >&2
  exit 1
}
staging=
trap 'if [[ -n $staging ]]; then rm -f -- "$staging/"*.exe "$staging/releases.json" "$staging/release"; rmdir -- "$staging"; fi; rmdir -- "$lock"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cd -- "$(git rev-parse --show-toplevel)"
dest="$HOME/projects/ai-office-builds"
pending="$dest/.release.pending"
git fetch origin main
remote=$(git rev-parse FETCH_HEAD)

key="$(cygpath -u "${USERPROFILE:?USERPROFILE must be set}")/.ai-office-release/key"
if [[ ! -f $key || ! -r $key || ! -s $key ]]; then
  echo "AI Office release signing key absent or unreadable." >&2
  exit 1
fi
export OFFICE_RELEASE_KEY
OFFICE_RELEASE_KEY=$(cygpath -aw "$key")

if [[ ! -d $pending ]]; then
  changes=$(git status --porcelain --untracked-files=all)
  if [[ -n $changes || -e $(git rev-parse --git-path MERGE_HEAD) ]] || git symbolic-ref -q HEAD >/dev/null; then
    echo "Use a clean, detached AI Office main copy." >&2
    exit 1
  fi
  base=$remote
  if [[ $(git rev-parse HEAD) != "$base" ]]; then
    echo "Detach at the current origin/main and retry." >&2
    exit 1
  fi

  npm.cmd ci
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
  packaged_app=dist/win-unpacked/resources/app
  check_packaged_dependencies "$packaged_app"
  (
    cd -- "$packaged_app"
    # The adapter only listens when executed directly.
    if ! ELECTRON_RUN_AS_NODE=1 "../../AI Office.exe" --input-type=module -e "await import('./adapter/server.mjs')"; then
      echo "Packaged AI Office adapter import failed. Fix the build before publishing." >&2
      exit 1
    fi
  )

  source=$(node - "$version" "$commit" <<'NODE'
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

  artifact=$source
  if $legacy_name; then
    artifact="AI Office Setup 0.1.0-${source#"AI Office Setup $version-"}"
    if [[ ! $artifact =~ -[0-9]{8}-[0-9]{13}\.exe$ ]]; then
      echo "The legacy updater requires a 13-digit build timestamp in the installer name." >&2
      exit 1
    fi
  fi
  mkdir -p -- "$dest"
  staging=$(mktemp -d "$dest/.release.XXXXXXXX")
  cp -- "dist/$source" "$staging/$artifact"
  cp -- dist/releases.json "$staging/releases.json"
  if $legacy_name; then
    (
      cd -- "$staging"
      node - "$artifact" <<'NODE'
const { readFileSync, writeFileSync } = require('node:fs');
const { sign } = require('node:crypto');
const manifest = JSON.parse(readFileSync('releases.json', 'utf8'));
manifest.releases[0].name = process.argv[2];
const key = readFileSync(process.env.OFFICE_RELEASE_KEY);
manifest.signature = sign(null, Buffer.from(JSON.stringify(manifest.releases)), key).toString('base64');
writeFileSync('releases.json', JSON.stringify(manifest, null, 2) + '\n');
NODE
    )
  fi
  [[ ! -e $dest/$artifact && ! -L $dest/$artifact ]]
  [[ $(git rev-parse HEAD) == "$commit" && $(git rev-parse HEAD^) == "$base" ]]
  printf '%s\n' "$base" "$commit" "$version" "$artifact" > "$staging/release"
  mv -T -- "$staging" "$pending"
  staging=
fi

if ! mapfile -t release < "$pending/release" || [[ ${#release[@]} != 4 ]]; then
  echo "Invalid pending release metadata. Inspect $pending before retrying." >&2
  exit 1
fi
base=${release[0]} commit=${release[1]} version=${release[2]} artifact=${release[3]}
if [[ ! $base =~ ^[0-9a-f]{40,64}$ || ! $commit =~ ^[0-9a-f]{40,64}$ ||
      ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ||
      ! $artifact =~ ^AI\ Office\ Setup\ ([0-9]+\.[0-9]+\.[0-9]+)-${commit:0:7}-[0-9]{8}-[0-9]+\.exe$ ||
      $(git rev-parse "$commit^") != "$base" ||
      $(git diff-tree --no-commit-id --name-only -r "$commit") != package.json ||
      ! -f $pending/$artifact || ! -f $pending/releases.json ]]; then
  echo "Invalid pending release. Inspect $pending before retrying." >&2
  exit 1
fi
remote_version=$(git show "$commit:package.json" | node -p 'JSON.parse(require("node:fs").readFileSync(0,"utf8")).version')
[[ $remote_version == "$version" ]] || { echo "Pending release commit has a different version." >&2; exit 1; }
if [[ $remote != "$base" ]]; then
  if git merge-base --is-ancestor "$commit" "$remote"; then
    :
  elif [[ $? == 1 ]] && git merge-base --is-ancestor "$base" "$remote" &&
       [[ ! -e $dest/$artifact && ! -L $dest/$artifact && $(git rev-parse --is-shallow-repository) == false ]]; then
    abandoned=$(mktemp -d "$dest/.release.abandoned.XXXXXXXX")
    mv -T -- "$pending" "$abandoned/pending"
    echo "Origin/main advanced without the pending release. Saved it in $abandoned. Detach at current origin/main and retry." >&2
    exit 1
  else
    echo "Cannot confirm the pending release was unpublished. Inspect $pending before retrying." >&2
    exit 1
  fi
fi
if [[ $remote != "$base" && $remote != "$commit" ]]; then
  remote_version=$(git show "$remote:package.json" | node -p 'JSON.parse(require("node:fs").readFileSync(0,"utf8")).version')
  [[ $remote_version == "$version" ]] || { echo "Origin/main has a newer release. Inspect $pending." >&2; exit 1; }
fi
(
  cd -- "$pending"
  node - "$artifact" "${commit:0:7}" <<'NODE'
const { readFileSync } = require('node:fs');
const { createHash, createPublicKey, verify } = require('node:crypto');
const [artifact, commit] = process.argv.slice(2);
const { releases, signature } = JSON.parse(readFileSync('releases.json', 'utf8'));
const key = createPublicKey(readFileSync(process.env.OFFICE_RELEASE_KEY));
const entry = releases[0];
if (entry?.name !== artifact || entry.commit !== commit ||
    !verify(null, Buffer.from(JSON.stringify(releases)), key, Buffer.from(signature, 'base64')) ||
    createHash('sha256').update(readFileSync(artifact)).digest('hex') !== entry.sha256) {
  throw new Error('Pending installer or release manifest failed verification.');
}
NODE
)

shopt -s nullglob nocaseglob
previous=()
for installer in "$dest/"*.exe; do
  file=${installer##*/}
  [[ ${file^^} == OLD_* || $file == "$artifact" ]] && continue
  if [[ -e $dest/OLD_$file || -L $dest/OLD_$file ]]; then
    echo "Archive already exists for $file. Resolve it before publishing." >&2
    exit 1
  fi
  previous+=("$file")
done
if [[ -e $dest/$artifact || -L $dest/$artifact ]]; then
  [[ $remote != "$base" && -f $dest/$artifact && ! -L $dest/$artifact ]] &&
    cmp -s -- "$pending/$artifact" "$dest/$artifact" || {
      echo "Installer already exists and cannot be reused: $artifact" >&2
      exit 1
    }
fi
if [[ $remote == "$base" ]]; then
  git -c push.followTags=false push --no-follow-tags --recurse-submodules=no origin "$commit:refs/heads/main"
fi
# Keep the staged copies intact until publication, archival and status succeed.
# The moves are on the destination filesystem and fail if a target is a directory.
staging=$(mktemp -d "$dest/.release.XXXXXXXX")
if [[ ! -e $dest/$artifact ]]; then
  cp -- "$pending/$artifact" "$staging/$artifact"
  mv -T -- "$staging/$artifact" "$dest/$artifact"
fi
cp -- "$pending/releases.json" "$staging/releases.json"
mv -T -- "$staging/releases.json" "$dest/releases.json"
for file in "${previous[@]}"; do
  mv -T -- "$dest/$file" "$dest/OLD_$file"
done
board="$team/STATUS.md"
recorded=
if [[ -e $board || -L $board ]]; then
  if grep -Fq -e " | PL | office-release-$version | built | $commit — " \
      -e " | PL | office-release-$version | built | ${commit:0:7} — $artifact, releases.json |" -- "$board"; then
    recorded=yes
  elif [[ $? != 1 ]]; then
    exit 1
  fi
fi
if [[ -z $recorded ]]; then
  printf '| %s | PL | office-release-%s | built | %s — %s, releases.json |\n' \
    "$(date +%H:%M)" "$version" "$commit" "$artifact" >> "$board"
fi
retired=$staging
rmdir -- "$staging"
staging=
mv -T -- "$pending" "$retired"
staging=$retired
