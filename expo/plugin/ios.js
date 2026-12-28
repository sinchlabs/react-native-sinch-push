const { withEntitlementsPlist, withInfoPlist } = require('expo/config-plugins');

const withNotificationExtension = require('./extension');

const APP_GROUPS = 'com.apple.security.application-groups';

const addUnique = (list, value) => [...new Set([...(list ?? []), value])];

/** Push capability and background mode on the app; with an App Group also the extension. */
module.exports = function withSinchPushIos(config, { appGroup }) {
  config = withEntitlementsPlist(config, (mod) => {
    mod.modResults['aps-environment'] ??= 'development';
    if (appGroup) {
      mod.modResults[APP_GROUPS] = addUnique(mod.modResults[APP_GROUPS], appGroup);
    }
    return mod;
  });
  config = withInfoPlist(config, (mod) => {
    mod.modResults.UIBackgroundModes = addUnique(mod.modResults.UIBackgroundModes, 'remote-notification');
    return mod;
  });
  return appGroup ? withNotificationExtension(config, appGroup) : config;
};
