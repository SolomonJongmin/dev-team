import assert from 'node:assert/strict';
import { createHash, generateKeyPairSync, verify } from 'node:crypto';
import { execFileSync, spawnSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const source = fileURLToPath(new URL('merge-queue.sh', import.meta.url));
const releaseSource = fileURLToPath(new URL('release.sh', import.meta.url));
const temp = fileURLToPath(new URL('../../.job-tmp/', import.meta.url));

function git(cwd, ...args) {
  return execFileSync('git', args, {
    cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
    env: { ...process.env, GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: path.join(temp, 'no-git-config') },
  }).trim();
}

function commit(cwd, file, content) {
  writeFileSync(path.join(cwd, file), content);
  git(cwd, 'add', file);
  git(cwd, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test', 'commit', '-m', file);
}

function setup(t) {
  const root = mkdtempSync(path.join(temp, 'merge-queue-'));
  t.after(() => {
    assert.equal(path.dirname(root), path.resolve(temp));
    rmSync(root, { recursive: true, force: true });
  });
  const remote = path.join(root, 'remote.git');
  const other = path.join(root, 'other');
  const office = path.join(root, 'agents', 'daon', 'ai-office');
  const bin = path.join(root, 'team', 'bin');
  mkdirSync(bin, { recursive: true });
  mkdirSync(path.dirname(office), { recursive: true });
  copyFileSync(source, path.join(bin, 'merge-queue.sh'));
  copyFileSync(releaseSource, path.join(bin, 'release.sh'));
  git(root, 'init', '--bare', '--initial-branch=main', remote);
  git(root, 'clone', remote, other);
  commit(other, 'shared.txt', 'base\n');
  git(other, 'push', 'origin', 'main');
  git(root, 'clone', remote, office);
  git(office, 'switch', '-c', 'feature');
  git(office, 'config', 'user.name', 'Fixture');
  git(office, 'config', 'user.email', 'fixture@example.test');
  commit(office, 'shared.txt', 'feature\n');
  return {
    office, other, remote, bin, root,
    run(mode) {
      const launcher = process.platform === 'win32'
        ? '@echo off\r\nnode "%~dp0npm-fixture.cjs"\r\n'
        : '#!/usr/bin/env bash\nexec node "$(dirname "$0")/npm-fixture.cjs"\n';
      writeFileSync(path.join(bin, 'npm.cmd'), launcher, { mode: 0o755 });
      writeFileSync(path.join(bin, 'npm-fixture.cjs'), `
const { execFileSync, spawnSync } = require('node:child_process');
const { existsSync, writeFileSync } = require('node:fs');
const { join } = require('node:path');
const marker = join(__dirname, 'race-ran');
if (process.env.MODE === 'race' && !existsSync(marker)) {
  writeFileSync(marker, '');
  execFileSync('git', ['-C', join(__dirname, '../../other'), 'push', 'origin', 'main'], { stdio: 'inherit' });
}
if (process.env.MODE === 'fail' || process.env.MODE === 'flaky') {
  process.exitCode = spawnSync(process.execPath, ['--test', '--test-reporter=spec', '--', 'broken.test.mjs'],
    { stdio: 'inherit' }).status ?? 1;
} else {
  console.log('ℹ pass 3\\nℹ fail 0');
}
console.log('ℹ pass 2\\nℹ fail 0\\nSmoke passed: 12 checks');
`);
      const env = { ...process.env, MODE: mode, GIT_CONFIG_NOSYSTEM: '1',
        GIT_CONFIG_GLOBAL: path.join(temp, 'no-git-config') };
      delete env.NODE_TEST_CONTEXT;
      const run = spawnSync(process.env.TEST_BASH || 'bash', ['-c',
        'export PATH="$PWD/team/bin:$PATH"; bash team/bin/merge-queue.sh daon example'], {
        cwd: root, encoding: 'utf8', env,
      });
      if (run.error) throw run.error;
      return { ...run, board: readFileSync(path.join(root, 'team', 'STATUS.md'), 'utf8') };
    },
  };
}

test('publishes tested HEAD and records both suite totals', t => {
  const fixture = setup(t);
  commit(fixture.office, 'broken.test.mjs', `
import { test } from 'node:test';
import { existsSync, writeFileSync } from 'node:fs';
test('flaky failure [EBUSY]', () => {
  const marker = '../../flaky-ran';
  if (!existsSync(marker)) {
    writeFileSync(marker, '');
    throw new Error('fixture error');
  }
});

test('other test', () => console.log('OTHER_TEST_RAN'));
`);
  const run = fixture.run('flaky');
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.equal(run.stdout.match(/OTHER_TEST_RAN/g)?.length, 1, run.stdout);
  assert.equal(git(fixture.remote, 'rev-parse', 'main'), git(fixture.office, 'rev-parse', 'HEAD'));
  assert.match(run.board, /daon \| example \| merged \| [a-f0-9]+ — npm test 2\/0 \+ 2\/0, smoke 12/);
});

test('aborts a conflicting merge and lists the conflicted file', t => {
  const fixture = setup(t);
  const before = git(fixture.office, 'rev-parse', 'HEAD');
  commit(fixture.other, 'shared.txt', 'main\n');
  git(fixture.other, 'push', 'origin', 'main');
  const run = fixture.run('conflict');
  assert.equal(run.status, 2, run.stderr);
  assert.equal(git(fixture.office, 'rev-parse', 'HEAD'), before);
  assert.equal(git(fixture.office, 'status', '--porcelain'), '');
  assert.match(run.board, /daon \| example-merge \| blocked \| shared\.txt/);
});

test('retries the failed test once and blocks if it still fails', t => {
  const fixture = setup(t);
  const before = git(fixture.remote, 'rev-parse', 'main');
  commit(fixture.office, 'broken.test.mjs', `
import { test } from 'node:test';
test('persistent failure [EBUSY]', () => { throw new Error('fixture error'); });
test('other test', () => console.log('OTHER_TEST_RAN'));
`);
  const run = fixture.run('fail');
  assert.equal(run.status, 3, run.stderr);
  assert.equal(git(fixture.remote, 'rev-parse', 'main'), before);
  assert.equal(run.stdout.match(/fixture error/g)?.length, 2, run.stdout);
  assert.equal(run.stdout.match(/OTHER_TEST_RAN/g)?.length, 1, run.stdout);
  assert.match(run.board, /daon \| example-merge \| blocked \| npm test failed/);
});

test('merges a competing push and tests the new HEAD before publishing', t => {
  const fixture = setup(t);
  commit(fixture.other, 'other.txt', 'competing change\n');
  const competing = git(fixture.other, 'rev-parse', 'HEAD');
  const run = fixture.run('race');
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stderr, /\[rejected\]/);
  assert.equal(run.stdout.match(/Smoke passed/g)?.length, 2);
  assert.equal(git(fixture.remote, 'rev-parse', 'main^2'), competing);
  assert.match(run.board, /daon \| example \| merged/);
});

test('aborts a merge whose commit hook rejects a conflict-free result', t => {
  const fixture = setup(t);
  const before = git(fixture.office, 'rev-parse', 'HEAD');
  commit(fixture.other, 'other.txt', 'competing change\n');
  git(fixture.other, 'push', 'origin', 'main');
  writeFileSync(path.join(fixture.office, '.git', 'hooks', 'pre-merge-commit'),
    '#!/bin/sh\nexit 1\n', { mode: 0o755 });
  const run = fixture.run('hook');
  assert.equal(run.status, 1, run.stdout + run.stderr);
  assert.equal(git(fixture.office, 'rev-parse', 'HEAD'), before);
  assert.equal(git(fixture.office, 'status', '--porcelain'), '');
  assert.throws(() => git(fixture.office, 'rev-parse', '--verify', 'MERGE_HEAD'));
  assert.match(run.board, /example-merge \| blocked \| git merge failed/);
});

test('pushes the tested object when HEAD moves just before git push', t => {
  const fixture = setup(t);
  const tested = git(fixture.office, 'rev-parse', 'HEAD');
  writeFileSync(path.join(fixture.bin, 'git'), `#!/usr/bin/env bash
set -e
real_git=$(type -aP git | sed -n '2p')
if [[ $* == *" push --porcelain "* ]]; then
  "$real_git" commit --allow-empty -m "untested"
fi
exec "$real_git" "$@"
`, { mode: 0o755 });
  const run = fixture.run('head-moves');
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.notEqual(git(fixture.office, 'rev-parse', 'HEAD'), tested);
  assert.equal(git(fixture.remote, 'rev-parse', 'main'), tested);
  assert.match(run.board, new RegExp(tested.slice(0, 7)));
});

for (const scenario of ['standard', 'legacy-name', 'competing push', 'old pending', 'missing dependency',
  'partial dependency', 'failed import', 'child environment']) {
  const legacy = scenario === 'legacy-name';
  const race = scenario === 'competing push';
  const oldPending = scenario === 'old pending';
  const childEnvironment = scenario === 'child environment';
  const rejectedBuild = ['missing dependency', 'partial dependency', 'failed import'].includes(scenario);
  const title = rejectedBuild ? `blocks publication on ${scenario}` :
    race ? 'retires a rejected pending release and rebuilds from current main' :
      oldPending ? 'rebuilds an old pending release before publication' :
        childEnvironment ? 'publishes with no signing-key variable in install or import children' :
          `resumes interrupted ${scenario} publication for the same commit`;
  test(title, t => {
    const fixture = setup(t);
    commit(fixture.other, 'package.json', JSON.stringify({
      name: 'ai-office', version: '0.1.1',
      dependencies: scenario === 'partial dependency'
        ? { 'smol-toml': '1.9.1', 'other-runtime': '1.0.0' }
        : { 'smol-toml': '1.9.1' },
    }, null, 2) + '\n');
    commit(fixture.other, '.gitignore', 'dist/\n');
    git(fixture.other, 'push', 'origin', 'main');
    const base = git(fixture.other, 'rev-parse', 'HEAD');
    git(fixture.other, 'switch', '--detach', base);
    git(fixture.other, 'config', 'user.name', 'Fixture');
    git(fixture.other, 'config', 'user.email', 'fixture@example.test');
    const home = path.join(fixture.root, 'home');
    const builds = path.join(home, 'projects', 'ai-office-builds');
    const manifestFile = path.join(builds, 'releases.json');
    mkdirSync(race || rejectedBuild || oldPending || childEnvironment ? builds : manifestFile, { recursive: true });
    mkdirSync(path.join(home, '.ai-office-release'));
    const { privateKey, publicKey } = generateKeyPairSync('ed25519');
    writeFileSync(path.join(home, '.ai-office-release', 'key'), privateKey.export({ type: 'pkcs8', format: 'pem' }));
    writeFileSync(path.join(builds, 'previous.exe'), 'previous');
    const launcher = process.platform === 'win32'
      ? '@echo off\r\nnode "%~dp0dist-fixture.cjs" %*\r\n'
      : '#!/usr/bin/env bash\nexec node "$(dirname "$0")/dist-fixture.cjs" "$@"\n';
    writeFileSync(path.join(fixture.bin, 'npm.cmd'), launcher, { mode: 0o755 });
    if (process.platform !== 'win32') {
      writeFileSync(path.join(fixture.bin, 'cygpath'), '#!/bin/sh\nprintf "%s\\n" "$2"\n', { mode: 0o755 });
    }
    writeFileSync(path.join(fixture.bin, 'dist-fixture.cjs'), `
const { execFileSync } = require('node:child_process');
const { appendFileSync, copyFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } = require('node:fs');
const { createHash, sign } = require('node:crypto');
const { join } = require('node:path');
const ciMarker = join(__dirname, 'ci-ran');
if (process.argv[2] === 'ci') {
  if ('OFFICE_RELEASE_KEY' in process.env) throw new Error('Unexpected signing-key variable');
  appendFileSync(ciMarker, 'ci\\n');
  return;
}
readFileSync(ciMarker);
const { version } = require(process.cwd() + '/package.json');
const commit = execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim().slice(0, 7);
const builtAt = 1796357533249;
const name = 'AI Office Setup ' + version + '-' + commit + '-20261204-' + builtAt + '.exe';
const bytes = ${JSON.stringify(oldPending)} ? readFileSync(ciMarker, 'utf8') : 'installer fixture';
const releases = [{ commit, name, builtAt, sha256: createHash('sha256').update(bytes).digest('hex') }];
const signature = sign(null, Buffer.from(JSON.stringify(releases)),
  readFileSync(join(__dirname, '../../home/.ai-office-release/key'))).toString('base64');
const unpacked = 'dist/win-unpacked';
const app = unpacked + '/resources/app';
const dependency = app + '/node_modules/smol-toml';
const repaired = existsSync(join(__dirname, 'package-repaired'));
mkdirSync(dependency, { recursive: true });
if (repaired || ${JSON.stringify(scenario)} !== 'missing dependency') {
  writeFileSync(dependency + '/package.json',
    JSON.stringify({ exports: { '.': './index.mjs', './*': './*.mjs' } }));
  writeFileSync(dependency + '/index.mjs', 'export {}');
}
if (${JSON.stringify(scenario)} === 'partial dependency') {
  const partial = app + '/node_modules/other-runtime';
  mkdirSync(partial, { recursive: true });
  writeFileSync(partial + '/package.json', JSON.stringify({ exports: './missing.mjs' }));
  if (repaired) writeFileSync(partial + '/missing.mjs', 'export {}');
}
mkdirSync(app + '/adapter', { recursive: true });
const failImport = !repaired && (${JSON.stringify(scenario)} === 'failed import' ||
  (${JSON.stringify(oldPending)} && readFileSync(ciMarker, 'utf8') !== 'ci\\n'));
writeFileSync(app + '/adapter/server.mjs',
  "if ('OFFICE_RELEASE_KEY' in process.env) throw new Error('Unexpected signing-key variable');\\n" +
  (failImport ? "throw new Error('adapter fixture failure: ' + import.meta.url);" : "import 'smol-toml';"));
copyFileSync(process.execPath, unpacked + '/AI Office.exe');
writeFileSync('dist/' + name, bytes);
writeFileSync('dist/releases.json', JSON.stringify({ releases, signature }));
`);
    const run = option => {
      const result = spawnSync(process.env.TEST_BASH || 'bash', ['-c',
        'export PATH="$PWD/team/bin:$PATH" HOME="$PWD/home" USERPROFILE="$PWD/home"; ' +
        'cd other && bash ../team/bin/release.sh "$@"', 'release-fixture', ...option], {
        cwd: fixture.root, encoding: 'utf8',
        env: { ...process.env, OFFICE_RELEASE_KEY: 'fixture-sentinel', GIT_CONFIG_NOSYSTEM: '1',
          GIT_CONFIG_GLOBAL: path.join(temp, 'no-git-config') },
      });
      if (result.error) throw result.error;
      return result;
    };
    if (rejectedBuild) {
      const result = run([]);
      assert.equal(result.status, 1, result.stdout + result.stderr);
      if (scenario === 'failed import') {
        assert.match(result.stderr, /^Packaged AI Office adapter import failed\. Check the local import log and rebuild\.$/m);
        assert.doesNotMatch(result.stdout + result.stderr, /adapter fixture failure|file:\/\//);
        const dist = path.join(fixture.other, 'dist');
        const log = readdirSync(dist).find(name => /^adapter-import\..*\.log$/.test(name));
        assert.ok(log);
        assert.match(readFileSync(path.join(dist, log), 'utf8'), /adapter fixture failure: file:\/\//);
      } else {
        const missing = scenario === 'partial dependency' ? 'other-runtime' : 'smol-toml';
        assert.ok(result.stderr.includes(`Missing packaged AI Office dependencies: ${missing}.`));
      }
      assert.equal(git(fixture.remote, 'rev-parse', 'main'), base);
      assert.throws(() => readFileSync(manifestFile), { code: 'ENOENT' });
      assert.deepEqual(readdirSync(builds), ['previous.exe']);
      assert.equal(git(fixture.other, 'rev-parse', 'HEAD'), base);
      writeFileSync(path.join(fixture.bin, 'package-repaired'), '');
      const retried = run([]);
      assert.equal(retried.status, 0, retried.stdout + retried.stderr);
      assert.equal(git(fixture.remote, 'rev-parse', 'main^'), base);
      assert.ok(readFileSync(manifestFile, 'utf8'));
      return;
    }
    if (childEnvironment) {
      const result = run([]);
      assert.equal(result.status, 0, result.stdout + result.stderr);
      assert.equal(git(fixture.remote, 'rev-parse', 'main^'), base);
      return;
    }
    if (oldPending) {
      const hook = path.join(fixture.other, '.git', 'hooks', 'pre-push');
      writeFileSync(hook, '#!/bin/sh\nexit 1\n', { mode: 0o755 });
      const interrupted = run(['--legacy-name']);
      assert.notEqual(interrupted.status, 0, interrupted.stdout + interrupted.stderr);
      const metadata = path.join(builds, '.release.pending', 'release');
      const [parent, commit, version, artifact, hash] = readFileSync(metadata, 'utf8').trimEnd().split('\n');
      assert.match(hash, /^[a-f0-9]{64}$/);
      rmSync(hook);
      writeFileSync(metadata, [parent, commit, version, artifact, '0'.repeat(64), ''].join('\n'));
      const rejected = run([]);
      assert.notEqual(rejected.status, 0, rejected.stdout + rejected.stderr);
      assert.match(rejected.stderr, /Pending installer or release manifest failed verification/);
      assert.equal(git(fixture.remote, 'rev-parse', 'main'), base);
      assert.throws(() => readFileSync(manifestFile), { code: 'ENOENT' });
      writeFileSync(metadata, [parent, commit, version, artifact, ''].join('\n'));
      const failedRebuild = run([]);
      assert.equal(failedRebuild.status, 1, failedRebuild.stdout + failedRebuild.stderr);
      assert.match(failedRebuild.stderr, /Packaged AI Office adapter import failed/);
      assert.equal(git(fixture.remote, 'rev-parse', 'main'), base);
      assert.throws(() => readFileSync(manifestFile), { code: 'ENOENT' });
      assert.equal(git(fixture.other, 'rev-parse', 'HEAD'), base);
      assert.equal(readFileSync(metadata, 'utf8').trimEnd(), [parent, commit, version, artifact].join('\n'));
      writeFileSync(path.join(fixture.bin, 'package-repaired'), '');
      const rebuilt = run([]);
      assert.equal(rebuilt.status, 0, rebuilt.stdout + rebuilt.stderr);
      assert.match(rebuilt.stderr, /no package validation record/);
      const { releases } = JSON.parse(readFileSync(manifestFile, 'utf8'));
      assert.match(releases[0].name, /^AI Office Setup 0\.1\.0-/);
      assert.equal(readFileSync(path.join(builds, releases[0].name), 'utf8'), 'ci\nci\nci\n');
      return;
    }
    if (race) {
      git(fixture.office, 'fetch', 'origin', 'main');
      git(fixture.office, 'switch', '-c', 'competing', 'FETCH_HEAD');
      commit(fixture.office, 'competing.txt', 'competing change\n');
      const competing = git(fixture.office, 'rev-parse', 'HEAD');
      const hook = path.join(fixture.other, '.git', 'hooks', 'pre-push');
      writeFileSync(hook, '#!/bin/sh\ngit -C ../agents/daon/ai-office push origin HEAD:main\n', { mode: 0o755 });
      const rejected = run([]);
      assert.notEqual(rejected.status, 0, rejected.stdout + rejected.stderr);
      assert.match(rejected.stderr, /rejected/);
      assert.equal(git(fixture.remote, 'rev-parse', 'main'), competing);
      const pending = path.join(builds, '.release.pending', 'release');
      assert.match(readFileSync(pending, 'utf8'), new RegExp(base));
      const retired = run([]);
      assert.match(retired.stderr, /advanced without the pending release/);
      assert.throws(() => readFileSync(pending), { code: 'ENOENT' });
      assert.throws(() => readFileSync(manifestFile), { code: 'ENOENT' });
      rmSync(hook);
      git(fixture.other, 'switch', '--detach', competing);
      const rebuilt = run([]);
      assert.equal(rebuilt.status, 0, rebuilt.stdout + rebuilt.stderr);
      assert.equal(git(fixture.remote, 'rev-parse', 'main^'), competing);
      return;
    }
    const first = run(legacy ? ['--legacy-name'] : []);
    assert.notEqual(first.status, 0, first.stdout + first.stderr);
    const released = git(fixture.remote, 'rev-parse', 'main');
    assert.equal(git(fixture.remote, 'rev-parse', 'main^'), base, first.stdout + first.stderr);
    const name = `AI Office Setup ${legacy ? '0.1.0' : '0.1.2'}-${released.slice(0, 7)}-20261204-1796357533249.exe`;
    assert.equal(readFileSync(path.join(builds, name), 'utf8'), 'installer fixture');
    assert.equal(readFileSync(path.join(builds, 'previous.exe'), 'utf8'), 'previous');
    rmSync(manifestFile, { recursive: true });
    if (!legacy) {
      // This fixture owns the lock directory and has no running release process.
      const lock = path.join(fixture.root, 'team', '.ai-office-queue.lock');
      mkdirSync(lock);
      const busy = run([]);
      assert.equal(busy.status, 1, busy.stdout + busy.stderr);
      assert.match(busy.stderr, /stale-lock recovery/);
      rmSync(lock, { recursive: true });
    }
    git(fixture.other, 'switch', '--detach', base);
    const board = path.join(fixture.root, 'team', 'STATUS.md');
    if (!legacy) {
      const mv = path.join(fixture.bin, 'mv');
      writeFileSync(mv, `#!/usr/bin/env bash
if [[ $3 == */.release.pending ]]; then exit 1; fi
exec "$(type -aP mv | sed -n '2p')" "$@"
`, { mode: 0o755 });
      const interrupted = run([]);
      assert.notEqual(interrupted.status, 0, interrupted.stdout + interrupted.stderr);
      assert.match(readFileSync(board, 'utf8'), / \| built \| /);
      assert.ok(readFileSync(path.join(builds, '.release.pending', 'release'), 'utf8'));
      rmSync(mv);
    }
    const resumed = run([]);
    assert.equal(resumed.status, 0, resumed.stdout + resumed.stderr);
    assert.equal(git(fixture.remote, 'rev-parse', 'main'), released);
    assert.equal(readFileSync(board, 'utf8').match(/ \| built \| /g)?.length, 1);
    assert.match(git(fixture.remote, 'show', 'main:package.json'), /"version": "0\.1\.2"/);
    const { releases, signature } = JSON.parse(readFileSync(manifestFile, 'utf8'));
    assert.equal(releases[0].name, name);
    assert.equal(releases[0].builtAt, 1796357533249);
    assert.equal(releases[0].sha256, createHash('sha256').update(readFileSync(path.join(builds, name))).digest('hex'));
    assert.ok(verify(null, Buffer.from(JSON.stringify(releases)), publicKey, Buffer.from(signature, 'base64')));
    assert.equal(readFileSync(path.join(builds, 'OLD_previous.exe'), 'utf8'), 'previous');
    assert.throws(() => readFileSync(path.join(builds, '.release.pending', 'release')), { code: 'ENOENT' });
  });
}
