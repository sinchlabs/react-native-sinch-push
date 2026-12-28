const { WarningAggregator, withGradleProperties } = require('expo/config-plugins');

const pkg = require('../../package.json');

function setProperty(properties, key, value) {
  const matches = (item) => item.type === 'property' && item.key === key;
  const at = properties.findIndex(matches);
  const next = properties.filter((item) => !matches(item));
  next.splice(at === -1 ? next.length : at, 0, { type: 'property', key, value });
  return next;
}

/** Writes the library's Gradle options (android/build.gradle reads `SinchPush_*`). */
module.exports = function withSinchPushAndroid(config, options) {
  const { firebaseMessaging = 'required', defaultNotificationChannel, relay } = options;
  const values = { firebaseMessaging, defaultNotificationChannel, relay };

  return withGradleProperties(config, (mod) => {
    for (const [name, value] of Object.entries(values)) {
      if (value !== undefined) {
        mod.modResults = setProperty(mod.modResults, `SinchPush_${name}`, String(value));
      }
    }
    if (firebaseMessaging !== 'none' && !mod.android?.googleServicesFile) {
      WarningAggregator.addWarningAndroid(
        pkg.name,
        'expo.android.googleServicesFile is not set, so FCM push cannot work. Download google-services.json ' +
          'from the Firebase console and set "android": { "googleServicesFile": "./google-services.json" }, ' +
          'or set the plugin option android.firebaseMessaging to "none".'
      );
    }
    return mod;
  });
};
