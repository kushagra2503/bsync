#!/usr/bin/env node
'use strict';

if (process.platform !== 'darwin') {
  console.error('bsync only works on macOS.');
  process.exit(1);
}

const fs = require('node:fs');
const { spawn } = require('node:child_process');
const { parseArgs } = require('node:util');
const paths = require('../lib/paths');
const helper = require('../lib/helper');
const config = require('../lib/config');
const agent = require('../lib/agent');
const { version } = require('../package.json');

const useColor = process.stdout.isTTY && !process.env.NO_COLOR;
const paint = (code) => (s) => (useColor ? `\x1b[${code}m${s}\x1b[0m` : String(s));
const bold = paint('1');
const dim = paint('2');
const green = paint('32');
const red = paint('31');
const yellow = paint('33');

const HELP = `${bold('bsync')} ${version} — keep external monitor brightness in sync with your MacBook

${bold('Usage')}
  bsync start                   Sync in the background (also starts at login)
  bsync stop                    Stop syncing and remove the login item
  bsync status                  Show whether sync is running and what it controls
  bsync list                    List connected displays and their brightness
  bsync set <display|all> <0-100>
                                Set a monitor's brightness once
  bsync config [<display>] [--min N] [--max N] [--enable | --disable] [--reset]
               [--method auto|ddc|software]
                                Show or change how a monitor follows the MacBook
  bsync config --poll <ms>      How often to check the MacBook brightness (default 100)
  bsync run [-v]                Run in the foreground for debugging (Ctrl+C to quit)
  bsync logs [-f] [-n <lines>]  Show the background service log
  bsync uninstall               Remove the login item, helper, config and log

<display> is the number from ${bold('bsync list')}, part of its name, or its key.
A monitor's brightness = min + (max - min) x MacBook brightness.

Monitors are controlled over DDC/CI. Screens that don't support it (most TVs)
get software dimming, which darkens the picture, so set the TV's own brightness
to the maximum you want. --method forces one or the other.

${bold('Examples')}
  bsync start
  bsync config 1 --max 70       Monitor 1 reaches 70% when the MacBook is at 100%
  bsync config dell --min 10    Never let the Dell go below 10%
  bsync config tv --method software
`;

const CONTROL = { ddc: 'DDC/CI', apple: 'Apple', software: 'Software', none: '—' };

function fail(msg) {
  console.error(`${red('error:')} ${msg}`);
  process.exit(1);
}

function parsePercent(value, what) {
  const n = Number(value);
  if (value === undefined || value === '' || !Number.isFinite(n) || n < 0 || n > 100) {
    fail(`${what} must be a number from 0 to 100 (got "${value ?? ''}")`);
  }
  return n;
}

function externals(displays) {
  return displays.filter((d) => !d.builtin).map((d, i) => ({ ...d, index: i + 1 }));
}

function resolveDisplay(selector, list) {
  if (/^\d+$/.test(selector)) {
    const byIndex = list.find((d) => d.index === Number(selector));
    if (byIndex) return byIndex;
  }
  const byKey = list.find((d) => d.key === selector);
  if (byKey) return byKey;
  const matches = list.filter((d) => d.name.toLowerCase().includes(selector.toLowerCase()));
  if (matches.length === 1) return matches[0];
  if (matches.length > 1) fail(`"${selector}" matches more than one display — use its number from \`bsync list\``);
  return null;
}

function pad(s, n) {
  return String(s) + ' '.repeat(Math.max(0, n - String(s).length));
}

function printDisplays(displays, cfg) {
  const builtin = displays.find((d) => d.builtin);
  if (builtin) {
    const b = builtin.brightness == null ? 'unknown' : `${builtin.brightness}%`;
    console.log(`MacBook display: ${bold(builtin.name)} at ${bold(b)}`);
  } else {
    console.log(yellow('MacBook display is not active (lid closed?) — nothing to sync from right now.'));
  }

  const ext = externals(displays);
  if (!ext.length) {
    console.log('\nNo external monitors connected.');
    return;
  }

  const rows = ext.map((d) => {
    const c = config.forDisplay(cfg, d.key);
    let follows;
    if (d.method === 'none') follows = dim('not controllable');
    else if (!c.enabled) follows = yellow('off (disabled)');
    else follows = `${c.min}–${c.max}%`;
    let now = d.brightness == null ? '?' : `${d.brightness}%`;
    if (d.method === 'software' || d.method === 'none') now = '—';
    return [String(d.index), d.name, CONTROL[d.method] || d.method, now, follows, d];
  });
  const head = ['#', 'Monitor', 'Control', 'Now', 'Follows MacBook'];
  const widths = head.map((h, i) => Math.max(h.length, ...rows.map((r) => (i === 4 ? 0 : r[i].length))));

  console.log();
  console.log(`  ${dim(head.map((h, i) => pad(h, widths[i])).join('  '))}`);
  for (const r of rows) {
    console.log(`  ${r.slice(0, 4).map((c, i) => pad(c, widths[i])).join('  ')}  ${r[4]}`);
    const indent = `  ${' '.repeat(widths[0])}  `;
    if (r[5].reason) console.log(indent + dim(r[5].reason));
    if (r[5].method === 'software') {
      console.log(indent + dim(`dims the picture (${r[5].note || 'no DDC/CI'}) — set the screen's own brightness to max`));
    }
  }
}

function printAgentLine(s) {
  if (s.running) console.log(`${green('●')} bsync is running (pid ${s.pid}) and starts at login`);
  else if (s.loaded) console.log(`${yellow('●')} bsync is installed but not running (last exit: ${s.lastExit || 'unknown'}) — see ${bold('bsync logs')}`);
  else if (s.enabled) console.log(`${yellow('●')} bsync is set to start at login but isn't loaded — run ${bold('bsync start')}`);
  else console.log(`${dim('○')} bsync is not running — start it with ${bold('bsync start')}`);
}

function tailLog(lines) {
  try {
    return fs.readFileSync(paths.logFile, 'utf8').trimEnd().split('\n').slice(-lines).join('\n');
  } catch {
    return '';
  }
}

// ---------------------------------------------------------------- commands

function cmdStart() {
  const { path: bin } = helper.installHelper();
  const displays = helper.listDisplays(); // sanity check before registering the login item
  agent.start(bin);

  let s = agent.status();
  for (let i = 0; i < 10 && !s.running; i++) {
    agent.sleep(200);
    s = agent.status();
  }
  if (!s.running) {
    console.error(red('bsync was registered but did not start. Recent log:'));
    console.error(tailLog(15) || '(empty)');
    process.exit(1);
  }

  console.log(`${green('✓')} bsync is syncing in the background and will start automatically at login.\n`);
  printDisplays(displays, config.load());
  console.log(`\nTune a monitor with ${bold('bsync config <display> --min N --max N')}; stop with ${bold('bsync stop')}.`);
}

function cmdStop() {
  const s = agent.status();
  if (!s.loaded && !s.enabled) {
    console.log('bsync is not running.');
    return;
  }
  agent.stop();
  console.log(`${green('✓')} Stopped bsync and removed it from login items. Monitors keep their current brightness.`);
}

function cmdStatus() {
  printAgentLine(agent.status());
  console.log();
  printDisplays(helper.listDisplays(), config.load());
}

function cmdList() {
  printDisplays(helper.listDisplays(), config.load());
}

function cmdSet(positionals) {
  const [selector, value] = positionals;
  if (!selector || value === undefined) fail('usage: bsync set <display|all> <0-100>');
  const percent = parsePercent(value, 'Brightness');

  let target = 'all';
  if (selector !== 'all') {
    const d = resolveDisplay(selector, externals(helper.listDisplays()));
    if (!d) fail(`No external monitor matches "${selector}". Run \`bsync list\` to see them.`);
    target = d.key;
  }

  let ok = true;
  for (const r of helper.setBrightness(target, percent)) {
    if (r.ok) console.log(`${green('✓')} ${r.name} → ${percent}%`);
    else console.log(`${red('✗')} ${r.name}: ${r.error}`);
    ok = ok && r.ok;
  }
  if (agent.status().running) {
    console.log(dim('\nbsync is running, so this is overwritten the next time the MacBook brightness changes.'));
    console.log(dim('To make a monitor consistently brighter or dimmer, use `bsync config <display> --min/--max`.'));
  }
  if (!ok) process.exitCode = 1;
}

function cmdConfig(positionals, values) {
  const cfg = config.load();
  const [selector] = positionals;
  const changingDisplay = ['min', 'max', 'enable', 'disable', 'reset', 'method'].some((k) => values[k] !== undefined);
  if (values.method !== undefined && !config.METHODS.includes(values.method)) {
    fail(`--method must be one of: ${config.METHODS.join(', ')}`);
  }

  if (values.poll !== undefined) {
    const ms = Number(values.poll);
    if (!Number.isInteger(ms) || ms < 30 || ms > 2000) fail('--poll must be a whole number of milliseconds from 30 to 2000');
    cfg.pollMs = ms;
  }

  if (!selector) {
    if (changingDisplay) fail('Say which monitor to change, e.g. `bsync config 1 --max 70`');
    if (values.poll !== undefined) {
      saveConfig(cfg);
      console.log(`${green('✓')} Checking the MacBook brightness every ${cfg.pollMs} ms.`);
      return;
    }
    console.log(`Config file: ${paths.configFile}`);
    console.log(`Poll interval: ${cfg.pollMs} ms\n`);
    printDisplays(helper.listDisplays(), cfg);
    return;
  }

  const connected = externals(helper.listDisplays());
  let display = resolveDisplay(selector, connected);
  if (!display && cfg.displays[selector]) display = { key: selector, name: cfg.displays[selector].name || selector };
  if (!display) fail(`No external monitor matches "${selector}". Run \`bsync list\` to see them.`);

  if (values.reset) {
    delete cfg.displays[display.key];
  } else {
    const entry = { ...(cfg.displays[display.key] || {}), name: display.name };
    if (values.min !== undefined) entry.min = parsePercent(values.min, '--min');
    if (values.max !== undefined) entry.max = parsePercent(values.max, '--max');
    if (values.enable && values.disable) fail('Use either --enable or --disable, not both');
    if (values.enable) entry.enabled = true;
    if (values.disable) entry.enabled = false;
    if (values.method === 'auto') delete entry.method;
    else if (values.method) entry.method = values.method;
    if ((entry.min ?? 0) > (entry.max ?? 100)) fail(`--min (${entry.min ?? 0}) can't be higher than --max (${entry.max ?? 100})`);
    cfg.displays[display.key] = entry;
  }

  const c = config.forDisplay(cfg, display.key);
  const control = c.method === 'auto' && display.method ? `auto (now: ${CONTROL[display.method]})` : c.method;

  if (!changingDisplay && values.poll === undefined) {
    console.log(`${bold(display.name)} (${display.key})`);
    console.log(`  sync:    ${c.enabled ? 'on' : 'off'}`);
    console.log(`  range:   ${c.min}–${c.max}% (MacBook 0% → ${c.min}%, MacBook 100% → ${c.max}%)`);
    console.log(`  control: ${control}`);
    return;
  }

  saveConfig(cfg);
  let summary;
  if (values.reset) summary = 'reset to defaults (0–100%, automatic control)';
  else if (!c.enabled) summary = 'sync turned off';
  else summary = `follows the MacBook within ${c.min}–${c.max}%`;
  if (values.method && !values.reset) summary += `, control: ${values.method === 'auto' ? 'automatic' : CONTROL[values.method]}`;
  console.log(`${green('✓')} ${display.name}: ${summary}.`);
}

function saveConfig(cfg) {
  config.save(cfg);
  if (agent.status().running) agent.reload();
}

function cmdRun(values) {
  const { path: bin } = helper.installHelper();
  if (agent.status().running) {
    console.log(`${yellow('note:')} the background service is also running — stop it with ${bold('bsync stop')} so they don't both drive the monitors.\n`);
  }
  const args = ['run', '--config', paths.configFile];
  if (values.verbose) args.push('--verbose');
  const child = spawn(bin, args, { stdio: 'inherit' });
  // Ctrl+C reaches the helper directly (same process group); just wait for it.
  process.on('SIGINT', () => {});
  process.on('SIGTERM', () => child.kill('SIGTERM'));
  child.on('exit', (code, signal) => process.exit(code ?? (signal ? 1 : 0)));
}

function cmdLogs(values) {
  if (!fs.existsSync(paths.logFile)) {
    console.log(`No log yet (${paths.logFile}).`);
    return;
  }
  const lines = values.lines ? Number(values.lines) : 50;
  if (!Number.isInteger(lines) || lines < 1) fail('--lines must be a positive whole number');
  const args = ['-n', String(lines)];
  if (values.follow) args.push('-f');
  args.push(paths.logFile);
  const child = spawn('/usr/bin/tail', args, { stdio: 'inherit' });
  child.on('exit', (code) => process.exit(code ?? 0));
}

function cmdUninstall() {
  agent.stop();
  fs.rmSync(paths.appDir, { recursive: true, force: true });
  fs.rmSync(paths.logFile, { force: true });
  console.log(`${green('✓')} Removed the login item, helper, config and log.`);
  console.log(`To remove the command too: ${bold('npm uninstall -g brightness-sync')}`);
}

// ---------------------------------------------------------------- main

function main() {
  let parsed;
  try {
    parsed = parseArgs({
      allowPositionals: true,
      options: {
        help: { type: 'boolean', short: 'h' },
        version: { type: 'boolean' },
        verbose: { type: 'boolean', short: 'v' },
        follow: { type: 'boolean', short: 'f' },
        lines: { type: 'string', short: 'n' },
        min: { type: 'string' },
        max: { type: 'string' },
        enable: { type: 'boolean' },
        disable: { type: 'boolean' },
        reset: { type: 'boolean' },
        poll: { type: 'string' },
        method: { type: 'string' },
      },
    });
  } catch (e) {
    fail(`${e.message}\nRun \`bsync --help\` for usage.`);
  }
  const { values, positionals } = parsed;
  const [command, ...rest] = positionals;

  if (values.version) return console.log(version);
  if (values.help || !command || command === 'help') return process.stdout.write(HELP);

  // After `npm update -g`, swap the new helper in and restart the background service.
  if (!['uninstall', 'logs', 'log', 'stop'].includes(command)) {
    if (helper.installHelper().changed && agent.status().loaded) agent.restart();
  }

  switch (command) {
    case 'start': return cmdStart();
    case 'stop': return cmdStop();
    case 'status': return cmdStatus();
    case 'list': case 'ls': return cmdList();
    case 'set': return cmdSet(rest);
    case 'config': return cmdConfig(rest, values);
    case 'run': return cmdRun(values);
    case 'logs': case 'log': return cmdLogs(values);
    case 'uninstall': return cmdUninstall();
    default: fail(`Unknown command "${command}". Run \`bsync --help\` for usage.`);
  }
}

try {
  main();
} catch (e) {
  fail(e.message);
}
