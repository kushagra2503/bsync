'use strict';

const fs = require('node:fs');
const paths = require('./paths');

const DEFAULT_POLL_MS = 100;

function load() {
  let raw;
  try {
    raw = fs.readFileSync(paths.configFile, 'utf8');
  } catch (e) {
    if (e.code === 'ENOENT') return { pollMs: DEFAULT_POLL_MS, displays: {} };
    throw e;
  }
  let cfg;
  try {
    cfg = JSON.parse(raw);
  } catch (e) {
    throw new Error(`${paths.configFile} is not valid JSON (${e.message}). Fix it or delete it.`);
  }
  if (!cfg || typeof cfg !== 'object' || Array.isArray(cfg)) cfg = {};
  if (!cfg.displays || typeof cfg.displays !== 'object') cfg.displays = {};
  if (typeof cfg.pollMs !== 'number') cfg.pollMs = DEFAULT_POLL_MS;
  return cfg;
}

// Atomic write: the running helper watches the file's mtime and reloads it.
function save(cfg) {
  fs.mkdirSync(paths.appDir, { recursive: true });
  const tmp = `${paths.configFile}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, `${JSON.stringify(cfg, null, 2)}\n`);
  fs.renameSync(tmp, paths.configFile);
}

function forDisplay(cfg, key) {
  const c = cfg.displays[key] || {};
  return { enabled: c.enabled !== false, min: c.min ?? 0, max: c.max ?? 100, method: c.method || 'auto' };
}

const METHODS = ['auto', 'ddc', 'software'];

module.exports = { load, save, forDisplay, DEFAULT_POLL_MS, METHODS };
