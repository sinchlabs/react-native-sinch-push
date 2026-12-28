// Expo config plugin for @sinch/react-native-sinch-push (see docs/expo.md).
const { createRunOncePlugin } = require('expo/config-plugins');

const pkg = require('../../package.json');
const withSinchPushAndroid = require('./android');
const withSinchPushIos = require('./ios');

const FIREBASE_MODES = ['required', 'optional', 'none'];
const APP_GROUP = /^group\.[A-Za-z0-9._-]+$/;

/**
 * @typedef {object} SinchPushPluginOptions
 * @property {{ appGroup?: string }} [ios] `appGroup` adds the Notification Service Extension.
 * @property {{
 *   firebaseMessaging?: 'required' | 'optional' | 'none',
 *   defaultNotificationChannel?: boolean,
 *   relay?: boolean,
 * }} [android]
 */

function fail(message) {
  throw new Error(`${pkg.name}: ${message}`);
}

function checkKeys(value, path, allowed) {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) {
    fail(`${path} must be an object.`);
  }
  for (const key of Object.keys(value)) {
    if (!allowed.includes(key)) {
      fail(`unknown option "${key}" in ${path}. Allowed: ${allowed.join(', ')}.`);
    }
  }
}

function validate(config, options) {
  checkKeys(options, 'the plugin options', ['ios', 'android']);
  const { ios = {}, android = {} } = options;
  checkKeys(ios, 'ios', ['appGroup']);
  checkKeys(android, 'android', ['firebaseMessaging', 'defaultNotificationChannel', 'relay']);

  if (ios.appGroup !== undefined) {
    if (typeof ios.appGroup !== 'string' || !APP_GROUP.test(ios.appGroup)) {
      fail('ios.appGroup must be a string starting with "group.", e.g. "group.com.example.app".');
    }
    if (!config.ios?.bundleIdentifier) {
      fail('ios.appGroup needs expo.ios.bundleIdentifier in the app config.');
    }
  }
  const { firebaseMessaging } = android;
  if (firebaseMessaging !== undefined && !FIREBASE_MODES.includes(firebaseMessaging)) {
    fail(`android.firebaseMessaging must be one of ${FIREBASE_MODES.join(' | ')}.`);
  }
  for (const key of ['defaultNotificationChannel', 'relay']) {
    if (android[key] !== undefined && typeof android[key] !== 'boolean') {
      fail(`android.${key} must be true or false.`);
    }
  }
  return { ios, android };
}

/** @type {import('expo/config-plugins').ConfigPlugin<SinchPushPluginOptions | void>} */
const withSinchPush = (config, options) => {
  const { ios, android } = validate(config, options ?? {});
  return withSinchPushAndroid(withSinchPushIos(config, ios), android);
};

module.exports = createRunOncePlugin(withSinchPush, pkg.name, pkg.version);
