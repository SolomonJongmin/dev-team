#!/usr/bin/env bash
set -euo pipefail
unset OFFICE_RELEASE_KEY

check_packaged_dependencies() {
  node - "$1" <<'NODE'
const { globSync, readFileSync, realpathSync, statSync } = require('node:fs');
const { isAbsolute, join, relative, sep } = require('node:path');
const { dependencies } = JSON.parse(readFileSync('package.json', 'utf8'));
const app = realpathSync(process.argv[2]);
function isPackagedFile(file) {
  if (!statSync(file, { throwIfNoEntry: false })?.isFile()) return false;
  const location = relative(app, realpathSync(file));
  return !isAbsolute(location) && location.split(sep)[0] !== '..';
}
function exportTargets(value) {
  if (typeof value === 'string') return [value];
  if (!value || typeof value !== 'object') return [];
  return Object.entries(value)
    .filter(([key]) => key !== 'types' && !key.startsWith('types@'))
    .flatMap(([, target]) => exportTargets(target));
}
const missing = Object.keys(dependencies ?? {}).filter(name => {
  const dir = join(app, 'node_modules', name);
  const manifest = join(dir, 'package.json');
  if (!isPackagedFile(manifest)) return true;
  const { main, exports } = JSON.parse(readFileSync(manifest, 'utf8'));
  const targets = exportTargets(exports);
  if (main || exports == null) targets.push(main || 'index.js');
  return !targets.length || targets.some(target => {
    if (isAbsolute(target)) return true;
    const files = target.includes('*') ? globSync(target, { cwd: dir }) : [target];
    return !files.some(file => isPackagedFile(join(dir, file)));
  });
});
if (missing.length) {
  console.error(`Missing packaged AI Office dependencies: ${missing.join(', ')}. Fix packaging and rebuild before publishing.`);
  process.exitCode = 1;
}
NODE
}

seed_release_history() {
  OFFICE_RELEASE_KEY="$signing_key" node - "$dest" <<'NODE'
const { lstatSync, mkdirSync, readFileSync, unlinkSync, writeFileSync } = require('node:fs');
const { createPublicKey, verify } = require('node:crypto');
const { join } = require('node:path');
const path = join(process.argv[2], 'releases.json');
const output = 'dist/releases.json';
const key = createPublicKey(readFileSync(process.env.OFFICE_RELEASE_KEY));
let history;
if (lstatSync(path, { throwIfNoEntry: false })?.isFile()) {
  const bytes = readFileSync(path);
  try {
    const { releases, signature } = JSON.parse(bytes) ?? {};
    if (Array.isArray(releases) && typeof signature === 'string' &&
        /^[A-Za-z0-9+/]{86}==$/.test(signature) && key.asymmetricKeyType === 'ed25519' &&
        verify(null, Buffer.from(JSON.stringify(releases)), key, Buffer.from(signature, 'base64'))) {
      history = bytes;
    }
  } catch (error) {
    if (!(error instanceof SyntaxError)) throw error;
  }
}
// Never let the build use stale local history when the destination has no trusted history.
if (lstatSync(output, { throwIfNoEntry: false })) unlinkSync(output);
if (history) {
  mkdirSync('dist', { recursive: true });
  writeFileSync(output, history, { flag: 'wx' });
}
NODE
}

stage_release_bundles() {
  OFFICE_RELEASE_KEY="$signing_key" node - "$@" <<'NODE'
const { closeSync, constants, fstatSync, lstatSync, openSync, readFileSync, readSync, writeFileSync } = require('node:fs');
const { createHash, createPublicKey, verify } = require('node:crypto');
const { join } = require('node:path');
const [source, target, manifest] = process.argv.slice(2);
const { releases, signature } = JSON.parse(readFileSync(manifest, 'utf8'));
const key = createPublicKey(readFileSync(process.env.OFFICE_RELEASE_KEY));
if (!Array.isArray(releases) || !releases[0] || typeof signature !== 'string' ||
    !verify(null, Buffer.from(JSON.stringify(releases)), key, Buffer.from(signature, 'base64'))) {
  throw new Error('Cannot stage bundles from an unverified release manifest.');
}
const entry = releases[0];
for (const [kind, limit] of [['web', 96], ['adapter', 32]]) {
  const field = kind + 'Bundle';
  if (!Object.hasOwn(entry, field)) continue;
  const bundle = entry[field];
  const sequence = entry.releaseScopes?.sequence;
  if (!Number.isSafeInteger(sequence) || sequence < 1 ||
      bundle?.name !== `office-${kind}-${sequence}.json` ||
      !Number.isSafeInteger(bundle.size) || bundle.size < 1 || bundle.size > limit * 1024 ** 2 ||
      !/^[a-f0-9]{64}$/.test(bundle.sha256)) {
    throw new Error(`Invalid ${kind} bundle metadata in the release manifest.`);
  }
  const file = join(source, bundle.name);
  if (!lstatSync(file, { throwIfNoEntry: false })?.isFile()) {
    throw new Error(`Missing regular release bundle: ${bundle.name}`);
  }
  const mismatch = `Release bundle size or SHA-256 mismatch: ${bundle.name}`;
  const fd = openSync(file, constants.O_RDONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW);
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile()) throw new Error(`Missing regular release bundle: ${bundle.name}`);
    if (stat.size !== bundle.size) throw new Error(mismatch);
    // Read at most one byte past the signed size to detect growth after fstat.
    const bytes = Buffer.allocUnsafe(bundle.size + 1);
    let length = 0;
    while (length < bytes.length) {
      const count = readSync(fd, bytes, length, bytes.length - length, null);
      if (count === 0) break;
      length += count;
    }
    const content = bytes.subarray(0, length);
    if (length !== bundle.size || createHash('sha256').update(content).digest('hex') !== bundle.sha256) {
      throw new Error(mismatch);
    }
    writeFileSync(join(target, bundle.name), content, { flag: 'wx' });
  } finally {
    closeSync(fd);
  }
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
rollback_commit=
cleanup() {
  if [[ -n $rollback_commit ]]; then
    if [[ $(git rev-parse HEAD) != "$rollback_commit" ]] ||
       git symbolic-ref -q HEAD >/dev/null ||
       ! git switch --detach "$base"; then
      echo "Could not restore the release checkout. Inspect it and detach at origin/main before retrying." >&2
    fi
  fi
  if [[ -n $staging ]]; then
    rm -f -- "$staging/"*.exe "$staging/"office-{web,adapter}-*.json "$staging/releases.json" "$staging/release"
    rmdir -- "$staging"
  fi
  rmdir -- "$lock"
}
trap cleanup EXIT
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
signing_key=$(cygpath -aw "$key")

if [[ -d $pending ]]; then
  if ! mapfile -t release < "$pending/release" || [[ ${#release[@]} != 4 && ${#release[@]} != 5 ]]; then
    echo "Invalid pending release metadata. Inspect $pending before retrying." >&2
    exit 1
  fi
fi

if [[ ! -d $pending || ${#release[@]} == 4 ]]; then
  changes=$(git status --porcelain --untracked-files=all)
  if [[ -n $changes || -e $(git rev-parse --git-path MERGE_HEAD) ]] || git symbolic-ref -q HEAD >/dev/null; then
    echo "Use a clean, detached AI Office main copy." >&2
    exit 1
  fi
  base=$remote
  if [[ -d $pending ]]; then
    # An older pending release never recorded the packaged dependency checks.
    old_base=${release[0]}
    old_commit=${release[1]}
    head=$(git rev-parse HEAD)
    if [[ $head != "$base" && ( $head == "$old_base" || $head == "$old_commit" ) &&
          $old_base =~ ^[0-9a-f]{40,64}$ && $old_commit =~ ^[0-9a-f]{40,64}$ &&
          $(git rev-parse "$old_commit^") == "$old_base" &&
          $(git diff-tree --no-commit-id --name-only -r "$old_commit") == package.json ]] &&
       git merge-base --is-ancestor "$old_base" "$base"; then
      git switch --detach "$base"
    fi
  fi
  if [[ $(git rev-parse HEAD) != "$base" ]]; then
    echo "Detach at the current origin/main and retry." >&2
    exit 1
  fi
  if [[ -d $pending ]]; then
    if [[ ${release[2]} != 0.1.0 && ${release[3]} == "AI Office Setup 0.1.0-"* ]]; then
      legacy_name=true
    fi
    echo "Pending release has no package validation record. Rebuilding from origin/main." >&2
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
  # Until validated pending metadata is installed, retry from the verified base.
  rollback_commit=$commit
  [[ $(git diff-tree --no-commit-id --name-only -r "$commit") == package.json ]]
  seed_release_history
  OFFICE_RELEASE_KEY="$signing_key" npm.cmd run dist
  packaged_app=dist/win-unpacked/resources/app
  check_packaged_dependencies "$packaged_app"
  import_log=$(umask 077; mktemp "$PWD/dist/adapter-import.XXXXXXXX.log")
  (
    cd -- "$packaged_app"
    # The adapter only listens when executed directly.
    if ! ELECTRON_RUN_AS_NODE=1 "../../AI Office.exe" --input-type=module -e "await import('./adapter/server.mjs')" >"$import_log" 2>&1; then
      echo "Packaged AI Office adapter import failed. Check the local import log and rebuild." >&2
      exit 1
    fi
  )
  rm -f -- "$import_log"

  validated=$(OFFICE_RELEASE_KEY="$signing_key" node - "$version" "$commit" <<'NODE'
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
console.log(entry.sha256);
NODE
  )
  source=${validated%$'\n'*}
  validated_hash=${validated##*$'\n'}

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
      OFFICE_RELEASE_KEY="$signing_key" node - "$artifact" <<'NODE'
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
  stage_release_bundles dist "$staging" "$staging/releases.json"
  [[ ! -e $dest/$artifact && ! -L $dest/$artifact ]]
  [[ $(git rev-parse HEAD) == "$commit" && $(git rev-parse HEAD^) == "$base" ]]
  printf '%s\n' "$base" "$commit" "$version" "$artifact" "$validated_hash" > "$staging/release"
  if [[ -d $pending ]]; then
    # Keep the old record, including its naming mode, through a failed rebuild.
    abandoned=$(mktemp -d "$dest/.release.abandoned.XXXXXXXX")
    mv -T -- "$pending" "$abandoned/pending"
  fi
  mv -T -- "$staging" "$pending"
  rollback_commit=
  staging=
fi

if ! mapfile -t release < "$pending/release" || [[ ${#release[@]} != 5 ]]; then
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
# Bind the pending installer and bundles to the manifest copy that will be published.
staging=$(mktemp -d "$dest/.release.XXXXXXXX")
cp -- "$pending/releases.json" "$staging/releases.json"
(
  cd -- "$pending"
  OFFICE_RELEASE_KEY="$signing_key" node - "$artifact" "${commit:0:7}" "${release[4]}" "$staging/releases.json" <<'NODE'
const { readFileSync } = require('node:fs');
const { createHash, createPublicKey, verify } = require('node:crypto');
const [artifact, commit, validatedHash, manifest] = process.argv.slice(2);
const { releases, signature } = JSON.parse(readFileSync(manifest, 'utf8'));
const key = createPublicKey(readFileSync(process.env.OFFICE_RELEASE_KEY));
const entry = releases[0];
if (entry?.name !== artifact || entry.commit !== commit || entry.sha256 !== validatedHash ||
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
# Keep the staged copies intact until publication, archival and status succeed.
# The moves are on the destination filesystem and fail if a target is a directory.
stage_release_bundles "$pending" "$staging" "$staging/releases.json"
bundles=("$staging/"office-{web,adapter}-*.json)
for bundle in "${bundles[@]}"; do
  target="$dest/${bundle##*/}"
  if [[ -e $target || -L $target ]]; then
    [[ -f $target && ! -L $target ]] && cmp -s -- "$bundle" "$target" || {
      echo "Release bundle already exists with different contents: ${bundle##*/}" >&2
      exit 1
    }
  fi
done
if [[ $remote == "$base" ]]; then
  git -c push.followTags=false push --no-follow-tags --recurse-submodules=no origin "$commit:refs/heads/main"
fi
if [[ ! -e $dest/$artifact ]]; then
  cp -- "$pending/$artifact" "$staging/$artifact"
  mv -T -- "$staging/$artifact" "$dest/$artifact"
fi
for bundle in "${bundles[@]}"; do
  target="$dest/${bundle##*/}"
  mv -T -n -- "$bundle" "$target"
  if [[ -e $bundle ]]; then
    [[ -f $target && ! -L $target ]] && cmp -s -- "$bundle" "$target" || {
      echo "Release bundle target changed during publication: ${bundle##*/}" >&2
      exit 1
    }
    rm -- "$bundle"
  fi
done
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
