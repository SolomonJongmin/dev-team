import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash, generateKeyPairSync, sign } from 'node:crypto';
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const source = fileURLToPath(new URL('./release.sh', import.meta.url));
const temp = fileURLToPath(new URL('../../.job-tmp/', import.meta.url));
const base = 'a'.repeat(40);
const commit = 'b'.repeat(40);
const version = '0.1.2';
const installer = 'AI Office Setup 0.1.2-bbbbbbb-20261208-1796659200000.exe';
const bundle = 'office-web-1.json';
const installerBytes = 'installer fixture';
const bundleBytes = '{"web":"fixture"}';
const hash = bytes => createHash('sha256').update(bytes).digest('hex');

function setup(t, withBundle = true) {
  mkdirSync(temp, { recursive: true });
  const root = mkdtempSync(join(temp, 'release-'));
  t.after(() => {
    assert.equal(dirname(root), dirname(join(temp, 'fixture')));
    rmSync(root, { recursive: true, force: true });
  });
  const bin = join(root, 'team', 'bin');
  const dest = join(root, 'home', 'projects', 'ai-office-builds');
  const pending = join(dest, '.release.pending');
  mkdirSync(bin, { recursive: true });
  mkdirSync(pending, { recursive: true });
  copyFileSync(source, join(bin, 'release.sh'));
  const { privateKey } = generateKeyPairSync('ed25519');
  const keyDir = join(root, 'home', '.ai-office-release');
  mkdirSync(keyDir);
  writeFileSync(join(keyDir, 'key'), privateKey.export({ type: 'pkcs8', format: 'pem' }), { mode: 0o600 });
  const entry = { name: installer, commit: commit.slice(0, 7), sha256: hash(installerBytes) };
  if (withBundle) {
    entry.releaseScopes = { sequence: 1 };
    entry.webBundle = { name: bundle, size: Buffer.byteLength(bundleBytes), sha256: hash(bundleBytes) };
    writeFileSync(join(pending, bundle), bundleBytes);
  }
  function manifestFor(release) {
    const releases = [release];
    const signature = sign(null, Buffer.from(JSON.stringify(releases)), privateKey).toString('base64');
    return JSON.stringify({ releases, signature }, null, 2) + '\r\n';
  }
  const manifest = manifestFor(entry);
  writeFileSync(join(pending, 'releases.json'), manifest);
  writeFileSync(join(pending, installer), installerBytes);
  writeFileSync(join(pending, 'release'), [base, commit, version, installer, entry.sha256, ''].join('\n'));
  return {
    dest, pending, manifest,
    run({ remote = base, swapManifest = false } = {}) {
      if (swapManifest) {
        writeFileSync(join(root, 'home', 'replacement.json'),
          manifestFor({ ...entry, name: installer.replace('0.1.2', '0.1.3') }));
      }
      const result = spawnSync(process.env.TEST_BASH || 'bash', ['-c', `
        export HOME="$PWD/home" USERPROFILE="$PWD/home"
        git() {
          case "$*" in
            'rev-parse --show-toplevel') pwd ;;
            'fetch origin main'|"merge-base --is-ancestor $commit $remote") ;;
            'rev-parse FETCH_HEAD') printf '%s\n' "$remote" ;;
            "rev-parse $commit^") printf '%s\n' "$base" ;;
            "diff-tree --no-commit-id --name-only -r $commit") printf 'package.json\n' ;;
            "show $commit:package.json") printf '{"version":"0.1.2"}\n' ;;
            "-c push.followTags=false push --no-follow-tags --recurse-submodules=no origin $commit:refs/heads/main")
              printf 'push\n' > "$HOME/pushed" ;;
            *) printf 'Unexpected fixture Git call: %s\n' "$*" >&2; return 99 ;;
          esac
        }
        cygpath() {
          if type -P cygpath > /dev/null; then command cygpath "$@"; else printf '%s\n' "$2"; fi
        }
        node() {
          command node "$@" || return $?
          if [[ $2 == 'AI Office Setup '* && -f $HOME/replacement.json ]]; then
            mv -f -- "$HOME/replacement.json" "$HOME/projects/ai-office-builds/.release.pending/releases.json"
          fi
        }
        source team/bin/release.sh
      `], {
        cwd: root, encoding: 'utf8', timeout: 15000,
        env: { ...process.env, base, commit, remote },
      });
      if (result.error) throw result.error;
      return result;
    },
  };
}

for (const [scenario, bytes, error] of [
  ['missing', null, /Missing regular release bundle/],
  ['size mismatch', bundleBytes + 'extra', /Release bundle size or SHA-256 mismatch/],
  ['hash mismatch', bundleBytes.replace('fixture', 'changed'), /Release bundle size or SHA-256 mismatch/],
]) {
  test(`a ${scenario} web bundle stops publication`, t => {
    const { dest, pending, run } = setup(t);
    const file = join(pending, bundle);
    if (bytes === null) rmSync(file);
    else writeFileSync(file, bytes);
    writeFileSync(join(dest, 'releases.json'), 'previous manifest');
    const result = run();
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, error);
    assert.deepEqual(readdirSync(dest).sort(), ['.release.pending', 'releases.json']);
    assert.equal(readFileSync(join(dest, 'releases.json'), 'utf8'), 'previous manifest');
    assert.throws(() => readFileSync(join(dest, '../../pushed')), { code: 'ENOENT' });
  });
}

test('publishes the validated manifest bytes even when the pending manifest is replaced', t => {
  const { dest, manifest, run } = setup(t);
  const result = run({ swapManifest: true });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.equal(readFileSync(join(dest, 'releases.json'), 'utf8'), manifest);
  assert.equal(readFileSync(join(dest, bundle), 'utf8'), bundleBytes);
  assert.equal(readFileSync(join(dest, installer), 'utf8'), installerBytes);
  assert.deepEqual(readdirSync(dest).sort(), [installer, bundle, 'releases.json'].sort());
});

test('retry reuses published files and removes the pending release', t => {
  const { dest, manifest, run } = setup(t);
  writeFileSync(join(dest, bundle), bundleBytes);
  writeFileSync(join(dest, installer), installerBytes);
  const result = run({ remote: commit });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.equal(readFileSync(join(dest, 'releases.json'), 'utf8'), manifest);
  assert.equal(readFileSync(join(dest, bundle), 'utf8'), bundleBytes);
  assert.equal(readFileSync(join(dest, installer), 'utf8'), installerBytes);
  assert.deepEqual(readdirSync(dest).sort(), [installer, bundle, 'releases.json'].sort());
});

test('an installer-only pending release still publishes', t => {
  const { dest, manifest, run } = setup(t, false);
  const result = run();
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.equal(readFileSync(join(dest, 'releases.json'), 'utf8'), manifest);
  assert.equal(readFileSync(join(dest, installer), 'utf8'), installerBytes);
  assert.deepEqual(readdirSync(dest).sort(), [installer, 'releases.json'].sort());
});
