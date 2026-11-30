'use strict';

// Manages the per-user LaunchAgent that runs the sync loop in the background
// and starts it at login.

const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const paths = require('./paths');

const domain = `gui/${process.getuid()}`;
const service = `${domain}/${paths.label}`;

const launchctl = (...args) => spawnSync('/bin/launchctl', args, { encoding: 'utf8' });
const xml = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const sleep = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

function plist(helperPath) {
  const args = [helperPath, 'run', '--config', paths.configFile];
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${xml(paths.label)}</string>
  <key>ProgramArguments</key>
  <array>
${args.map((a) => `    <string>${xml(a)}</string>`).join('\n')}
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>${xml(paths.logFile)}</string>
  <key>StandardErrorPath</key>
  <string>${xml(paths.logFile)}</string>
</dict>
</plist>
`;
}

function status() {
  const enabled = fs.existsSync(paths.plistFile);
  const r = launchctl('print', service);
  if (r.status !== 0) return { loaded: false, running: false, enabled, pid: null };
  const pick = (re) => (re.exec(r.stdout) || [])[1];
  const pid = pick(/^\s*pid = (\d+)/m);
  return {
    loaded: true,
    enabled,
    running: pick(/^\s*state = (\S+)/m) === 'running',
    pid: pid ? Number(pid) : null,
    lastExit: pick(/^\s*last exit code = (.+)$/m),
  };
}

function start(helperPath) {
  fs.mkdirSync(path.dirname(paths.plistFile), { recursive: true });
  fs.mkdirSync(path.dirname(paths.logFile), { recursive: true });
  fs.writeFileSync(paths.plistFile, plist(helperPath));
  launchctl('bootout', service);
  launchctl('enable', service);
  // bootout finishes asynchronously; bootstrap fails with EIO until it has.
  let r;
  for (let i = 0; i < 15; i++) {
    r = launchctl('bootstrap', domain, paths.plistFile);
    if (r.status === 0) return;
    sleep(300);
  }
  throw new Error(`launchctl bootstrap failed: ${(r.stderr || r.stdout).trim()}`);
}

function stop() {
  launchctl('bootout', service);
  fs.rmSync(paths.plistFile, { force: true });
}

function restart() {
  launchctl('kickstart', '-k', service);
  for (let i = 0; i < 15 && !status().running; i++) sleep(200);
}

// Ask the running helper to re-read its config right away.
function reload() {
  launchctl('kill', 'SIGHUP', service);
}

module.exports = { status, start, stop, restart, reload, sleep };
