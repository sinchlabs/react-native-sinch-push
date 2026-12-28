const path = require('path');
const { getDefaultConfig } = require('expo/metro-config');

// The library is consumed from the repo root (file: dependency -> symlink).
// Metro must watch it, and must resolve react / react-native / keychain from
// THIS app, not from the library's own devDependencies.
const libRoot = path.resolve(__dirname, '../..');
const escape = (p) => p.replace(/[.*+?^${}()|[\]\\/]/g, (c) => (c === '/' || c === '\\' ? '[/\\\\]' : `\\${c}`));

const config = getDefaultConfig(__dirname);

config.watchFolders = [libRoot];
config.resolver.nodeModulesPaths = [path.join(__dirname, 'node_modules')];
config.resolver.blockList = [
  ...[config.resolver.blockList ?? []].flat(),
  new RegExp(`${escape(path.join(libRoot, 'node_modules'))}[/\\\\](react|react-native|react-native-keychain)[/\\\\].*`),
  new RegExp(`${escape(path.join(libRoot, 'examples'))}[/\\\\](?!SinchPushExpoExample).*`),
];

module.exports = config;
