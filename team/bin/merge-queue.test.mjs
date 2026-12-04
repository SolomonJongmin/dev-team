import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const source = fileURLToPath(new URL('merge-queue.sh', import.meta.url));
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
    office, other, remote,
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
