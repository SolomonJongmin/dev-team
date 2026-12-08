import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';
import { queryStatus, statusRows } from './status.mjs';

const historical = Array.from({ length: 20 }, (_, i) =>
  `| 12:${String(i).padStart(2, '0')} | 도윤 | 이전-${i} | done | report-${i}.md |`);
const exact = '| 12:21 | 도윤 | 상태-조회 | running | /작업/보고서.md | extra |  ';
const longer = '| 12:22 | 도윤 | 상태-조회-후속 | done | next.md |';
const finished = '| 12:23 | 도윤 | 상태-조회 | done | /작업/보고서.md | extra |';
const legacy = [...historical, exact, longer, finished];
const markdown = [
  '# Status board',
  '',
  '| Time | Worker | Job | State | Report |',
  '|---|---|---|---|---|',
  ...legacy,
  '',
].join('\r\n');
const query = (...args) => queryStatus(args, () => statusRows(markdown));

test('tail preserves legacy row text and event order, excluding the header', () => {
  assert.deepEqual(query('tail', '99'), { code: 0, rows: legacy });
  assert.deepEqual(query('tail'), { code: 0, rows: legacy.slice(-20) });
  assert.deepEqual(query('tail', '2'), { code: 0, rows: [longer, finished] });
  assert.deepEqual(query('tail', '0'), { code: 0, rows: [] });
});

test('slug matches the exact Korean job field across states', () => {
  assert.deepEqual(query('slug', '상태-조회'), { code: 0, rows: [exact, finished] });
  assert.deepEqual(query('slug', '상태'), { code: 1, rows: [] });
});

test('slug trims space and tab padding while preserving a trailing nonbreaking space', () => {
  const slug = '상태-조회\u00a0';
  const row = `| 12:24 | 도윤 | \t${slug}\t | done | nbsp.md |`;
  const readRows = () => statusRows(`${markdown}\r\n${row}`);
  assert.deepEqual(queryStatus(['slug', slug], readRows), { code: 0, rows: [row] });
  assert.deepEqual(queryStatus(['slug', '상태-조회'], readRows), { code: 0, rows: [exact, finished] });
});

test('grep searches serialized rows and returns 1 for an empty result', () => {
  assert.deepEqual(query('grep', '보고서\\.md.*extra'), { code: 0, rows: [exact, finished] });
  assert.deepEqual(query('grep', '^absent'), { code: 1, rows: [] });
  assert.deepEqual(queryStatus(['grep', 'done'], () => []), { code: 1, rows: [] });
});

test('invalid inputs exit 2 with a diagnostic and no rows', () => {
  const cli = fileURLToPath(new URL('./status.mjs', import.meta.url));
  for (const args of [[], ['grep', '['], ['tail', '-1'], ['slug', '']]) {
    const result = spawnSync(process.execPath, [cli, ...args], { encoding: 'utf8' });
    assert.equal(result.status, 2, result.stderr);
    assert.equal(result.stdout, '');
    assert.match(result.stderr, /^status: /);
  }
});

test('grep stops a slow match and discards earlier matches', () => {
  const rows = ['ab', `${'a'.repeat(100)}!`];
  assert.throws(() => queryStatus(['grep', '^(a+)+b$'], () => rows), /time limit.*simpler pattern/);
});
