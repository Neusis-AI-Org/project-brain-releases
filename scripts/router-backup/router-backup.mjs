// Nightly backup of the router volume (omniroute_data) into ./backups/omniroute.
// Runs in the router's own image, so it opens storage.sqlite with the same
// better-sqlite3 build the router uses.
//
//   node router-backup.mjs           back up every day at ROUTER_BACKUP_AT (UTC), and
//                                    sooner when that would leave too long a gap
//   node router-backup.mjs --once    back up now, print one JSON line, exit 1 on failure
//   node router-backup.mjs --health  exit 1 when the newest archive is over 26 h old
//
// An archive, omniroute-<UTC time>.tgz, holds:
//   - storage.sqlite, copied with VACUUM INTO on a read-only connection. That is
//     a consistent snapshot, and it does not block the router's writers. The copy
//     must pass integrity_check before the archive is written.
//   - the volume's other top-level files (server.env and the like).
// Directories (call_logs/, cache/, logs/, db_backups/) are left out.
//
// The container runs as root so each archive can be handed to the owner of the
// backups directory, whoever that is on the host. The database is read by a
// child process running as the owner of storage.sqlite, so SQLite never creates
// a root-owned -shm file in the volume that the router could not open.
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';
import { fileURLToPath } from 'node:url';
import zlib from 'node:zlib';

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;

const DATA_DIR = '/app/data';
const BACKUP_DIR = '/backups';
const ROUTER_URL = 'http://omniroute:20128';
const DB_FILE = 'storage.sqlite';
const ARCHIVE_RE = /^omniroute-(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z\.tgz$/;
const PARTIAL_RE = /^\.omniroute-.*\.partial$/;

// The router gives up on a lock after 2 s; a read-only copy takes no write lock,
// so this only bounds waiting for a reader slot.
const BUSY_MS = 30_000;
const READY_WAIT_MS = 30 * MIN;
const READY_POLL_MS = MIN;
const COPY_TIMEOUT_MS = 20 * MIN;
const MAX_RUN_MS = READY_WAIT_MS + COPY_TIMEOUT_MS + 10 * MIN;
const CATCH_UP_AFTER_MS = DAY;
const HEALTHY_FOR_MS = 26 * HOUR;
const PARTIAL_MIN_AGE_MS = HOUR;

// No two archives are planned further apart than this. An archive lands at
// most MAX_RUN_MS after its run starts, so the newest is never over
// HEALTHY_FOR_MS old while the backups run.
const MAX_GAP_MS = HEALTHY_FOR_MS - MAX_RUN_MS;
// A daily slot this soon after the newest archive is skipped, so a catch-up
// run shortly before it makes no second archive that night. The next day's
// slot is then at most MAX_GAP_MS after that archive.
const MIN_GAP_MS = MAX_GAP_MS - DAY;
// The volume's secrets: STORAGE_ENCRYPTION_KEY, JWT_SECRET and API_KEY_SECRET.
// The router writes this file on its first start, before it creates the
// database, unless its environment supplies them, which PB's compose files do
// not. The key encrypts the provider credentials and, since 3.8.55, the router
// keys in api_keys.key too, so an archive without it cannot restore either. A
// run that finds the file missing or cannot copy it fails. No other file on the
// volume holds key material: cli-token-salt.json is only a salt, and the router
// makes a new one if it is lost.
const REQUIRED_SIDE_FILES = ['server.env'];
// Copies left in the container's /tmp by a run that was killed.
const TMP_PREFIX = 'router-backup-';
const STALE_TMP_MS = MAX_RUN_MS;
// The volume's top-level files are small config files; anything bigger is
// left out and reported rather than copied.
const MAX_SIDE_FILE_BYTES = 16 * 1024 * 1024;

const SELF = fileURLToPath(import.meta.url);
const require = createRequire(import.meta.url);
const openDb = (file, options) => {
  const Database = require('/app/node_modules/better-sqlite3');
  return new Database(file, { fileMustExist: true, ...options });
};

// The router's scheduled vacuum runs at 02:00 (its default vacuumHour; the
// container clock is UTC). Nothing here starts inside 01:45-02:30.
const QUIET_FROM = 105;
const QUIET_TO = 150;
const minuteOfDay = (ms) => {
  const d = new Date(ms);
  return d.getUTCHours() * 60 + d.getUTCMinutes();
};
export const inQuietWindow = (ms) => {
  const m = minuteOfDay(ms);
  return m >= QUIET_FROM && m <= QUIET_TO;
};
const quietWindowEnd = (ms) => {
  const d = new Date(ms);
  return Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate(), 0, QUIET_TO + 1);
};

// Checked before the daemon starts, so a bad value shows as a restart loop.
export function readConfig(env = process.env) {
  const at = env.ROUTER_BACKUP_AT ?? '03:30';
  const hhmm = /^([01]\d|2[0-3]):([0-5]\d)$/.exec(at);
  if (!hhmm) throw new Error(`ROUTER_BACKUP_AT must be HH:MM (UTC), got "${at}"`);
  const minute = Number(hhmm[1]) * 60 + Number(hhmm[2]);
  if (minute >= QUIET_FROM && minute <= QUIET_TO) {
    throw new Error(
      `ROUTER_BACKUP_AT ${at} is inside 01:45-02:30 UTC, next to the router's vacuum`,
    );
  }
  const keep = env.ROUTER_BACKUP_KEEP_DAYS ?? '14';
  if (!/^[1-9]\d*$/.test(keep)) {
    throw new Error(`ROUTER_BACKUP_KEEP_DAYS must be a whole number of days, 1 or more, got "${keep}"`);
  }
  return { at, keepDays: Number(keep) };
}

export function nextRunAt(at, fromMs) {
  const [h, m] = at.split(':').map(Number);
  const d = new Date(fromMs);
  let next = Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate(), h, m);
  if (next <= fromMs) next += DAY;
  return next;
}

// When the daemon starts its next run: the daily time, unless that is more
// than MAX_GAP_MS after the newest archive (no archive yet, or the daemon was
// down over a daily time). Then the run comes once the newest archive is a
// day old: a minute after start, or an hour after a run that left no archive,
// never inside the vacuum window, never later than the daily time. A
// catch-up run leaves the next daily time in place, so the schedule never
// drifts away from it.
export function planNextRun(at, nowMs, newestMs, lastStartMs = 0) {
  const daily = nextRunAt(
    at,
    Math.max(nowMs, lastStartMs + MIN, newestMs === null ? 0 : newestMs + MIN_GAP_MS),
  );
  if (newestMs !== null && daily - newestMs <= MAX_GAP_MS) return daily;
  let soon = lastStartMs ? Math.max(nowMs, lastStartMs + HOUR) : nowMs + MIN;
  if (newestMs !== null) soon = Math.max(soon, newestMs + CATCH_UP_AFTER_MS);
  if (inQuietWindow(soon)) soon = quietWindowEnd(soon);
  return Math.min(soon, daily);
}

export function archiveName(ms) {
  const iso = new Date(ms).toISOString();
  return `omniroute-${iso.slice(0, 19).replace(/[-:]/g, '')}Z.tgz`;
}

// Archives in `dir`, oldest first. Other files are ignored.
export function listArchives(dir) {
  let names;
  try {
    names = fs.readdirSync(dir);
  } catch (err) {
    if (err.code === 'ENOENT') return [];
    throw err;
  }
  return names
    .map((name) => {
      const m = ARCHIVE_RE.exec(name);
      if (!m) return null;
      const [y, mo, d, h, mi, s] = m.slice(1).map(Number);
      return { name, ms: Date.UTC(y, mo - 1, d, h, mi, s) };
    })
    .filter(Boolean)
    .sort((a, b) => a.ms - b.ms);
}

// Deletes archives older than keepDays, always keeping the newest, and partial
// files a crashed run left behind.
export function pruneArchives(dir, nowMs, keepDays) {
  const archives = listArchives(dir);
  const newest = archives.at(-1)?.name;
  const deleted = [];
  for (const a of archives) {
    if (a.name === newest || nowMs - a.ms <= keepDays * DAY) continue;
    fs.rmSync(path.join(dir, a.name), { force: true });
    deleted.push(a.name);
  }
  for (const name of fs.readdirSync(dir)) {
    if (!PARTIAL_RE.test(name)) continue;
    const p = path.join(dir, name);
    let mtimeMs;
    try {
      ({ mtimeMs } = fs.lstatSync(p));
    } catch (err) {
      // A run finishing next to this one renamed it into place.
      if (err.code === 'ENOENT') continue;
      throw err;
    }
    if (nowMs - mtimeMs < PARTIAL_MIN_AGE_MS) continue;
    fs.rmSync(p, { force: true });
    deleted.push(name);
  }
  return { kept: archives.length - deleted.filter((n) => ARCHIVE_RE.test(n)).length, deleted };
}

export function health(dir, nowMs) {
  let newest = null;
  try {
    newest = listArchives(dir).at(-1) ?? null;
  } catch {
    newest = null;
  }
  return {
    healthy: newest !== null && nowMs - newest.ms <= HEALTHY_FOR_MS,
    newest: newest?.name ?? null,
  };
}

// Copies one regular file without following a symlink or blocking on a FIFO
// put in its place. Returns null when copied, 'gone' when it disappeared, or
// why it was left out.
function copySideFile(src, dest) {
  let fd;
  try {
    fd = fs.openSync(src, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
  } catch (err) {
    if (err.code === 'ENOENT') return 'gone';
    return err.code === 'ELOOP' ? 'a symlink' : err.code || err.message;
  }
  try {
    const st = fs.fstatSync(fd);
    if (!st.isFile()) return 'not a regular file';
    if (st.size > MAX_SIDE_FILE_BYTES) return `over ${MAX_SIDE_FILE_BYTES} bytes`;
    fs.writeFileSync(dest, fs.readFileSync(fd), { mode: 0o600, flag: 'wx' });
    return null;
  } catch (err) {
    return err.code || err.message;
  } finally {
    fs.closeSync(fd);
  }
}

// Copies the database and the volume's top-level files into outDir. Runs as
// the owner of storage.sqlite.
export function copyDatabase(dataDir, outDir) {
  const dest = path.join(outDir, DB_FILE);
  const live = openDb(path.join(dataDir, DB_FILE), { readonly: true, timeout: BUSY_MS });
  try {
    live.exec(`VACUUM INTO '${dest.replaceAll("'", "''")}'`);
  } finally {
    live.close();
  }
  const copy = openDb(dest, { readonly: true });
  let integrity;
  let tables;
  try {
    integrity = copy.pragma('integrity_check', { simple: true });
    tables = copy.prepare("SELECT count(*) AS n FROM sqlite_master WHERE type = 'table'").get().n;
  } finally {
    copy.close();
  }
  if (integrity !== 'ok') throw new Error(`integrity_check on the copy: ${integrity}`);
  const files = [DB_FILE];
  const skipped = [];
  for (const name of REQUIRED_SIDE_FILES) {
    const why = copySideFile(path.join(dataDir, name), path.join(outDir, name));
    if (why !== null) {
      const reason = why === 'gone' ? 'not found' : why;
      throw new Error(`${name} could not be copied (${reason}); no archive written`);
    }
    files.push(name);
  }
  for (const e of fs.readdirSync(dataDir, { withFileTypes: true })) {
    if (!e.isFile() || /^storage\.sqlite(-wal|-shm|-journal)?$/.test(e.name)) continue;
    if (REQUIRED_SIDE_FILES.includes(e.name)) continue;
    // Any other unreadable or vanished side file must not cost the database copy.
    const why = copySideFile(path.join(dataDir, e.name), path.join(outDir, e.name));
    if (why === null) files.push(e.name);
    else if (why !== 'gone') skipped.push(`${e.name}: ${why}`);
  }
  return { tables, files, skipped };
}

// As root, the copy runs in a child process as the database's owner. Run as
// anyone else, it runs here.
function copyAsOwner(dataDir, outDir) {
  // lstat: a symlinked database could point root at another file.
  const owner = fs.lstatSync(path.join(dataDir, DB_FILE));
  if (!owner.isFile()) throw new Error(`${DB_FILE} is not a regular file`);
  if (process.getuid?.() !== 0) return copyDatabase(dataDir, outDir);
  // The router never runs as root, so a root-owned database is not one to read as root.
  if (owner.uid === 0) throw new Error(`${DB_FILE} is owned by root; refusing to read it as root`);
  fs.chownSync(outDir, owner.uid, owner.gid);
  const res = spawnSync(process.execPath, [SELF, '--copy', dataDir, outDir], {
    uid: owner.uid,
    gid: owner.gid,
    encoding: 'utf8',
    timeout: COPY_TIMEOUT_MS,
  });
  if (res.error) throw res.error;
  if (res.status !== 0) {
    throw new Error((res.stderr || `copy exited with ${res.status ?? res.signal}`).trim());
  }
  return JSON.parse(res.stdout);
}

// Writes `srcDir` as a gzipped tar to `dest`, mode 0600, owned by the owner of
// the backups directory. A partial file is renamed into place only on success.
async function writeArchive(srcDir, dest) {
  const dir = path.dirname(dest);
  const partial = path.join(dir, `.${path.basename(dest)}.partial`);
  // Created exclusively and changed only through its descriptor, so a symlink
  // swapped in at that path is never followed.
  const fd = fs.openSync(partial, 'wx', 0o600);
  const tar = spawn('tar', ['-cf', '-', '-C', srcDir, '.'], { stdio: ['ignore', 'pipe', 'pipe'] });
  let stderr = '';
  tar.stderr.on('data', (b) => {
    stderr += b;
  });
  const exited = new Promise((resolve, reject) => {
    tar.on('error', reject);
    tar.on('close', (code) => resolve(code));
  });
  try {
    await pipeline(tar.stdout, zlib.createGzip(), fs.createWriteStream(null, { fd, autoClose: false }));
    const code = await exited;
    if (code !== 0) throw new Error(`tar exited with ${code}: ${stderr.trim()}`);
    fs.fchmodSync(fd, 0o600);
    if (process.getuid?.() === 0) {
      const owner = fs.statSync(dir);
      fs.fchownSync(fd, owner.uid, owner.gid);
    }
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fs.renameSync(partial, dest);
  } catch (err) {
    try {
      fs.closeSync(fd);
    } catch {
      // already closed
    }
    fs.rmSync(partial, { force: true });
    throw err;
  }
  return fs.statSync(dest).size;
}

async function routerReady(url) {
  try {
    const res = await fetch(`${url}/healthz`, { signal: AbortSignal.timeout(5000) });
    return res.status === 200 ? true : `router not ready (${res.status})`;
  } catch (err) {
    return `router unreachable (${err.cause?.code || err.name})`;
  }
}

// Waits for the router to finish starting (its migrations), up to waitMs.
async function waitForRouter(url, waitMs, pollMs) {
  const deadline = Date.now() + waitMs;
  for (;;) {
    const gate = await routerReady(url);
    if (gate === true || Date.now() + pollMs > deadline) return gate;
    await new Promise((r) => setTimeout(r, pollMs));
  }
}

// The copy of the run in progress, removed on exit or SIGTERM. A run killed
// outright leaves it behind; the next run sweeps it.
let currentTmp = null;
function removeCurrentTmp() {
  if (currentTmp) fs.rmSync(currentTmp, { recursive: true, force: true });
  currentTmp = null;
}

export function sweepStaleCopies(tmpRoot, nowMs) {
  const removed = [];
  let names = [];
  try {
    names = fs.readdirSync(tmpRoot);
  } catch {
    return removed;
  }
  for (const name of names) {
    if (!name.startsWith(TMP_PREFIX)) continue;
    const p = path.join(tmpRoot, name);
    try {
      const st = fs.lstatSync(p);
      if (!st.isDirectory() || nowMs - st.mtimeMs < STALE_TMP_MS) continue;
      fs.rmSync(p, { recursive: true, force: true });
      removed.push(name);
    } catch {
      // gone, or not ours to remove
    }
  }
  return removed;
}

export async function runOnce(opts = {}) {
  const {
    dataDir = DATA_DIR,
    backupDir = BACKUP_DIR,
    routerUrl = ROUTER_URL,
    now = Date.now(),
    keepDays = 14,
    readyWaitMs = READY_WAIT_MS,
    readyPollMs = READY_POLL_MS,
    tmpRoot = os.tmpdir(),
  } = opts;
  const report = { at: new Date(now).toISOString() };
  sweepStaleCopies(tmpRoot, Date.now());
  const gate = await waitForRouter(routerUrl, readyWaitMs, readyPollMs);
  if (gate !== true) return { ...report, ok: false, skipped: gate };
  try {
    const started = Date.now();
    currentTmp = fs.mkdtempSync(path.join(tmpRoot, TMP_PREFIX));
    const { tables, files, skipped } = copyAsOwner(dataDir, currentTmp);
    const name = archiveName(now);
    const bytes = await writeArchive(currentTmp, path.join(backupDir, name));
    Object.assign(report, { archive: name, bytes, tables, files, ms: Date.now() - started });
    if (skipped?.length) report.skippedFiles = skipped;
    report.ok = true;
  } catch (err) {
    report.error = [err.code, err.message].filter(Boolean).join(' ');
    report.ok = false;
  } finally {
    removeCurrentTmp();
  }
  // The archive is written by now; a failed prune is reported, not a failed backup.
  if (report.ok) {
    try {
      report.pruned = pruneArchives(backupDir, now, keepDays).deleted;
    } catch (err) {
      report.pruneError = [err.code, err.message].filter(Boolean).join(' ');
    }
  }
  return report;
}

function daemon(config) {
  let child = null;
  let timer = null;
  let lastStart = 0;
  const stop = () => {
    clearTimeout(timer);
    if (child) child.kill('SIGTERM');
    process.exit(0);
  };
  process.on('SIGTERM', stop);
  process.on('SIGINT', stop);
  const schedule = () => {
    const newest = listArchives(BACKUP_DIR).at(-1)?.ms ?? null;
    const at = planNextRun(config.at, Date.now(), newest, lastStart);
    console.log(JSON.stringify({ nextRunAt: new Date(at).toISOString() }));
    timer = setTimeout(() => {
      lastStart = Date.now();
      // Each run is a fresh process, so an updated script applies from the next run.
      child = spawn(process.execPath, [SELF, '--once'], { stdio: 'inherit' });
      const kill = setTimeout(() => child?.kill('SIGKILL'), MAX_RUN_MS);
      child.on('error', (err) => console.log(JSON.stringify({ error: String(err) })));
      child.on('close', () => {
        clearTimeout(kill);
        child = null;
        schedule();
      });
    }, Math.max(0, at - Date.now()));
  };
  console.log(JSON.stringify({ started: config }));
  schedule();
}

if (process.argv[1] && path.resolve(process.argv[1]) === SELF) {
  const mode = process.argv[2];
  if (mode === '--health') {
    const h = health(BACKUP_DIR, Date.now());
    console.log(JSON.stringify(h));
    process.exit(h.healthy ? 0 : 1);
  } else if (mode === '--copy') {
    process.umask(0o077);
    try {
      const result = copyDatabase(process.argv[3], process.argv[4]);
      process.stdout.write(`${JSON.stringify(result)}\n`, () => process.exit(0));
    } catch (err) {
      process.stderr.write(`${err.message}\n`, () => process.exit(1));
    }
  } else if (mode === '--once') {
    process.umask(0o077);
    // docker stop, or the daemon stopping: take the plaintext copy with us.
    process.on('SIGTERM', () => {
      removeCurrentTmp();
      process.exit(1);
    });
    Promise.resolve()
      .then(() => runOnce({ keepDays: readConfig().keepDays }))
      .catch((err) => ({ ok: false, error: err.message }))
      .then((report) =>
        process.stdout.write(`${JSON.stringify(report)}\n`, () => process.exit(report.ok ? 0 : 1)),
      );
  } else {
    let config;
    try {
      config = readConfig();
    } catch (err) {
      console.error(JSON.stringify({ error: err.message }));
      process.exit(1);
    }
    daemon(config);
  }
}
