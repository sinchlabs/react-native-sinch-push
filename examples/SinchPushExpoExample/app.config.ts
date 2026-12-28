import { existsSync } from 'fs';
import { delimiter, join } from 'path';
import type { ExpoConfig } from 'expo/config';

// Only for this in-repo example: the library is linked from the repo root, so its config
// plugin cannot see this app's `expo` package. Let Node look here too. An app that installs
// the library from npm does not need this.
process.env.NODE_PATH = [join(__dirname, 'node_modules'), process.env.NODE_PATH].filter(Boolean).join(delimiter);
require('module').Module._initPaths();

// Ids come from .env (see .env.example). The defaults are placeholders.
const bundleId = process.env.APP_BUNDLE_ID || 'com.example.sinchpushexpo';
// One value for both the config plugin and SinchPush.initialize (through `extra`).
const appGroup = process.env.APP_GROUP || 'group.com.example.sinchpushexpo';

// EAS Build passes the path through a file environment variable.
const googleServicesFile = process.env.GOOGLE_SERVICES_JSON || './google-services.json';

const config: ExpoConfig = {
  name: 'Sinch Push Expo',
  slug: 'sinch-push-expo-example',
  version: '1.0.0',
  orientation: 'portrait',
  ios: {
    bundleIdentifier: bundleId,
    appleTeamId: process.env.APPLE_TEAM_ID || undefined,
  },
  android: {
    package: bundleId,
    ...(existsSync(googleServicesFile) ? { googleServicesFile } : {}),
  },
  plugins: [['@sinch/react-native-sinch-push', { ios: { appGroup } }]],
  extra: {
    sinch: {
      appGroup,
      projectID: process.env.SINCH_PROJECT_ID || 'YOUR_PROJECT_ID',
      clientID: process.env.SINCH_CLIENT_ID || 'YOUR_CLIENT_ID',
      iosConfigID: process.env.SINCH_IOS_CONFIG_ID || 'YOUR_IOS_CONFIG_ID',
      androidConfigID: process.env.SINCH_ANDROID_CONFIG_ID || 'YOUR_ANDROID_CONFIG_ID',
      env: process.env.SINCH_ENV || 'eu1',
      signedUserIdUrl: process.env.SINCH_SIGNED_USER_ID_URL || '',
    },
  },
};

export default config;
