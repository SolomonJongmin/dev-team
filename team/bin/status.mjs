import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { runInNewContext } from 'node:vm';

const usage = 'usage: node team/bin/status.mjs tail [N] | grep <pattern> | slug <slug>';
const grepTimeoutMs = 250;

export function statusRows(markdown) {
  return markdown.split(/\r?\n/).filter((line) => {
    const fields = line.trim().split('|');
    if (fields.length < 7 || fields[0] || fields.at(-1)) return false;
    const state = fields[4].trim();
    return state && state !== 'State' && !/^:?-+:?$/.test(state);
  });
}

function readStatusRows() {
  return statusRows(readFileSync(new URL('../STATUS.md', import.meta.url), 'utf8'));
}

export function queryStatus(args, readRows = readStatusRows) {
  const [command, value] = args;
  if (command === 'tail') {
    const count = value === undefined ? 20 : Number(value);
    if (args.length > 2 || (value !== undefined && !/^\d+$/.test(value))
        || !Number.isSafeInteger(count)) throw new Error(usage);
    const rows = readRows();
    return { code: 0, rows: count === 0 ? [] : rows.slice(-count) };
  }
  if (args.length !== 2 || !value || !['grep', 'slug'].includes(command)) {
    throw new Error(usage);
  }
  const pattern = command === 'grep' ? new RegExp(value) : null;
  let rows = readRows();
  if (pattern) {
    try {
      rows = runInNewContext('rows.filter((row) => pattern.test(row))', { rows, pattern }, {
        timeout: grepTimeoutMs,
      });
    } catch (error) {
      if (error.code !== 'ERR_SCRIPT_EXECUTION_TIMEOUT') throw error;
      throw new Error(`grep exceeded the ${grepTimeoutMs} ms time limit; use a simpler pattern`);
    }
  } else {
    rows = rows.filter((row) => row.split('|')[3].replace(/^[ \t]+|[ \t]+$/g, '') === value);
  }
  return { code: rows.length ? 0 : 1, rows };
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  try {
    const { code, rows } = queryStatus(process.argv.slice(2));
    if (rows.length) process.stdout.write(rows.join('\n') + '\n');
    process.exitCode = code;
  } catch (error) {
    console.error(`status: ${error.message}`);
    process.exitCode = 2;
  }
}
