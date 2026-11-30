'use strict';

const os = require('node:os');
const path = require('node:path');

const home = os.homedir();
const appDir = path.join(home, 'Library', 'Application Support', 'bsync');
const label = 'com.bsync.agent';

module.exports = {
  appDir,
  label,
  // Binary shipped inside the npm package.
  helperPackaged: path.join(__dirname, '..', 'prebuilt', 'bsync-helper'),
  // Stable copy the login item runs, so it survives node/nvm version switches.
  helperInstalled: path.join(appDir, 'bsync-helper'),
  configFile: path.join(appDir, 'config.json'),
  logFile: path.join(home, 'Library', 'Logs', 'bsync.log'),
  plistFile: path.join(home, 'Library', 'LaunchAgents', `${label}.plist`),
};
