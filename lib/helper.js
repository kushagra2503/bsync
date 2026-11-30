'use strict';

const fs = require('node:fs');
const { spawnSync } = require('node:child_process');
const paths = require('./paths');

/**
 * Copies the packaged native helper to ~/Library/Application Support/bsync and
 * returns its path. Replaces it via rename (never in place) so a copy that is
 * already running keeps a valid code signature.
 */
function installHelper() {
  if (!fs.existsSync(paths.helperPackaged)) {
    throw new Error(
      `The native helper is missing (${paths.helperPackaged}). Reinstall bsync, or run "npm run build" in its folder.`,
    );
  }
  const packaged = fs.readFileSync(paths.helperPackaged);
  let installed = null;
  try {
    installed = fs.readFileSync(paths.helperInstalled);
  } catch {
    // not installed yet
  }
  const changed = !installed || !installed.equals(packaged);
  if (changed) {
    fs.mkdirSync(paths.appDir, { recursive: true });
    const tmp = `${paths.helperInstalled}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, packaged, { mode: 0o755 });
    fs.renameSync(tmp, paths.helperInstalled);
  }
  return { path: paths.helperInstalled, changed };
}

function exec(args, { timeout = 20000 } = {}) {
  const bin = installHelper().path;
  const r = spawnSync(bin, args, { encoding: 'utf8', timeout });
  if (r.error) {
    if (r.error.code === 'ETIMEDOUT') throw new Error(`bsync-helper ${args[0]} timed out`);
    throw r.error;
  }
  return r;
}

function json(args, opts) {
  const r = exec(args, opts);
  try {
    return JSON.parse(r.stdout);
  } catch {
    throw new Error(r.stderr.trim() || `bsync-helper ${args[0]} failed (exit ${r.status})`);
  }
}

module.exports = {
  installHelper,
  listDisplays: () => json(['list', '--config', paths.configFile]),
  builtinBrightness() {
    try {
      return json(['get']).brightness;
    } catch {
      return null;
    }
  },
  setBrightness: (target, percent) =>
    json(['set', String(target), String(percent), '--config', paths.configFile]),
};
