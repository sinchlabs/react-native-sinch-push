// The config plugin, run by Expo's mod compiler over a copy of the Expo 58 template.
import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';

const { compileModsAsync, withXcodeProject } = require('@expo/config-plugins');
const plist = require('@expo/plist').default;
const xcode = require('xcode');
const withSinchPush = require('../app.plugin.js');

const FIXTURE = path.join(__dirname, 'fixtures/expo58');
const TARGET = 'SinchNotificationService';
const APP_GROUPS = 'com.apple.security.application-groups';
const GROUP = 'group.com.example.app';

const roots: string[] = [];

function project() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'sinch-expo-'));
  roots.push(root);
  fs.cpSync(FIXTURE, root, { recursive: true });
  return root;
}

function appConfig(extra: Record<string, any> = {}) {
  return {
    name: 'app',
    slug: 'app',
    version: '2.3.4',
    ios: { bundleIdentifier: 'com.example.app', buildNumber: '7', appleTeamId: 'ABCDE12345' },
    android: { package: 'com.example.app', googleServicesFile: './google-services.json' },
    ...extra,
  };
}

// Every prebuild evaluates the app config afresh, so each run gets its own copy.
async function prebuild(root: string, options?: unknown, config: Record<string, any> = appConfig()) {
  const applied = withSinchPush(structuredClone(config), options);
  return compileModsAsync(applied, { projectRoot: root, platforms: ['ios', 'android'] });
}

const read = (root: string, file: string) => fs.readFileSync(path.join(root, file), 'utf8');
const readPlist = (root: string, file: string) => plist.parse(read(root, file));
const unquote = (value: unknown) => String(value).replace(/^"(.*)"$/, '$1');

function pbx(root: string) {
  const parsed = xcode.project(path.join(root, 'ios/app.xcodeproj/project.pbxproj'));
  parsed.parseSync();
  const objects = parsed.hash.project.objects;
  const entries = (isa: string) =>
    Object.entries<any>(objects[isa] ?? {}).filter(([key]) => !key.endsWith('_comment'));
  const targets = entries('PBXNativeTarget').map(([uuid, target]) => ({ uuid, ...target }));
  const settings = (name: string) => {
    const target = targets.find((t) => unquote(t.name) === name);
    return objects.XCConfigurationList[target.buildConfigurationList].buildConfigurations.map(
      ({ value }: { value: string }) => objects.XCBuildConfiguration[value].buildSettings
    );
  };
  return { objects, entries, targets, settings };
}

const snapshot = (root: string) =>
  [
    'ios/Podfile',
    'ios/app/Info.plist',
    'ios/app/app.entitlements',
    'android/gradle.properties',
  ].map((file) => read(root, file));

const gradle = (root: string) =>
  read(root, 'android/gradle.properties')
    .split('\n')
    .filter((line) => line.startsWith('SinchPush_'));

let warnings: jest.SpyInstance;
beforeEach(() => {
  // WarningAggregator prints through console.warn (its exports cannot be spied on).
  warnings = jest.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(() => warnings.mockRestore());
afterAll(() => roots.forEach((root) => fs.rmSync(root, { recursive: true, force: true })));

describe('defaults (plugin as a bare string)', () => {
  it('adds the push capability and the FCM mode, and no extension', async () => {
    const root = project();
    const result = await prebuild(root);

    expect(readPlist(root, 'ios/app/app.entitlements')).toEqual({ 'aps-environment': 'development' });
    expect(readPlist(root, 'ios/app/Info.plist').UIBackgroundModes).toEqual(['remote-notification']);
    expect(gradle(root)).toEqual(['SinchPush_firebaseMessaging=required']);
    expect(pbx(root).targets).toHaveLength(1);
    expect(read(root, 'ios/Podfile')).not.toContain(TARGET);
    expect(fs.existsSync(path.join(root, 'ios', TARGET))).toBe(false);
    expect(result.extra?.eas).toBeUndefined();
    expect(warnings).not.toHaveBeenCalled();
  });

  it('keeps existing entitlements, background modes and aps-environment', async () => {
    const root = project();
    const info = readPlist(root, 'ios/app/Info.plist');
    info.UIBackgroundModes = ['audio', 'remote-notification'];
    fs.writeFileSync(path.join(root, 'ios/app/Info.plist'), plist.build(info));
    fs.writeFileSync(
      path.join(root, 'ios/app/app.entitlements'),
      plist.build({ 'aps-environment': 'production', [APP_GROUPS]: ['group.other'] })
    );

    await prebuild(root, { ios: { appGroup: GROUP } });

    expect(readPlist(root, 'ios/app/app.entitlements')).toEqual({
      'aps-environment': 'production',
      [APP_GROUPS]: ['group.other', GROUP],
    });
    expect(readPlist(root, 'ios/app/Info.plist').UIBackgroundModes).toEqual([
      'audio',
      'remote-notification',
    ]);
  });
});

describe('ios.appGroup', () => {
  const options = { ios: { appGroup: GROUP } };

  it('creates the extension target, its files and its pod', async () => {
    const root = project();
    await prebuild(root, options);
    const { targets, settings, objects, entries } = pbx(root);

    expect(readPlist(root, 'ios/app/app.entitlements')[APP_GROUPS]).toEqual([GROUP]);
    expect(readPlist(root, `ios/${TARGET}/${TARGET}.entitlements`)).toEqual({ [APP_GROUPS]: [GROUP] });
    expect(readPlist(root, `ios/${TARGET}/Info.plist`)).toMatchObject({
      SinchAppGroup: GROUP,
      CFBundleShortVersionString: '$(MARKETING_VERSION)',
      CFBundleVersion: '$(CURRENT_PROJECT_VERSION)',
    });
    expect(read(root, `ios/${TARGET}/NotificationService.swift`)).toContain('session?.timeWillExpire()');

    expect(targets.map((t) => unquote(t.name))).toEqual(['app', TARGET]);
    const [app, extension] = targets;
    expect(unquote(extension.productType)).toBe('com.apple.product-type.app-extension');
    expect(app.dependencies).toHaveLength(1);
    expect(entries('PBXTargetDependency')[0][1].target).toBe(extension.uuid);

    for (const config of settings(TARGET)) {
      expect(config).toMatchObject({
        PRODUCT_BUNDLE_IDENTIFIER: `"com.example.app.${TARGET}"`,
        MARKETING_VERSION: '"2.3.4"',
        CURRENT_PROJECT_VERSION: '"7"',
        DEVELOPMENT_TEAM: '"ABCDE12345"',
        TARGETED_DEVICE_FAMILY: '"1,2"',
        APPLICATION_EXTENSION_API_ONLY: 'YES',
        CODE_SIGN_STYLE: 'Automatic',
      });
      expect(String(config.IPHONEOS_DEPLOYMENT_TARGET)).toBe('16.4');
      expect(String(config.SWIFT_VERSION)).toMatch(/^5(\.0)?$/);
    }

    // The embed phase sits before the script that bundles the JavaScript.
    const phases = app.buildPhases.map((phase: { comment: string }) => phase.comment);
    expect(phases.indexOf('Embed Foundation Extensions')).toBeGreaterThan(-1);
    expect(phases.indexOf('Embed Foundation Extensions')).toBeLessThan(
      phases.indexOf('Bundle React Native code and images')
    );
    const embed = entries('PBXCopyFilesBuildPhase')[0][1];
    expect(String(embed.dstSubfolderSpec)).toBe('13');
    expect(embed.files).toHaveLength(1);
    expect(unquote(objects.PBXFileReference[extension.productReference].path)).toBe(`${TARGET}.appex`);

    const podfile = read(root, 'ios/Podfile');
    expect(podfile).toContain(`target '${TARGET}' do`);
    const podPath = /pod 'SinchPushNotificationExtension', :path => '([^']+)'/.exec(podfile)![1]!;
    expect(path.isAbsolute(podPath)).toBe(false);
    expect(fs.realpathSync(path.resolve(fs.realpathSync(path.join(root, 'ios')), podPath))).toBe(
      fs.realpathSync(path.join(__dirname, '..'))
    );
    expect(podfile).toContain("ENV['USE_FRAMEWORKS']");
    expect(podfile).toContain("podfile_properties['ios.useFrameworks']");
  });

  it('gives the same project on a second run', async () => {
    const root = project();
    await prebuild(root, options);
    const first = snapshot(root);
    const firstProject = pbx(root);

    await prebuild(root, options);

    expect(snapshot(root)).toEqual(first);
    const second = pbx(root);
    expect(second.targets).toHaveLength(2);
    for (const isa of [
      'PBXBuildFile',
      'PBXFileReference',
      'PBXGroup',
      'PBXCopyFilesBuildPhase',
      'PBXTargetDependency',
      'PBXContainerItemProxy',
      'XCBuildConfiguration',
    ]) {
      expect(second.entries(isa)).toHaveLength(firstProject.entries(isa).length);
    }
    expect(read(root, 'ios/Podfile').split(`target '${TARGET}'`)).toHaveLength(2);
  });

  // Listed before this plugin, so its Xcode mod runs after ours (like expo-build-properties).
  const withAppTargetEdit = (config: any, edit: (objects: any, list: any) => void) =>
    withXcodeProject(config, (mod: any) => {
      const objects = mod.modResults.hash.project.objects;
      const app = Object.values<any>(objects.PBXNativeTarget).find((t) => unquote(t.name) === 'app');
      edit(objects, objects.XCConfigurationList[app.buildConfigurationList]);
      return mod;
    });

  it('follows a deployment target set by a plugin listed earlier', async () => {
    const root = project();
    const config = () =>
      withAppTargetEdit(appConfig(), (objects, list) => {
        for (const { value } of list.buildConfigurations) {
          objects.XCBuildConfiguration[value].buildSettings.IPHONEOS_DEPLOYMENT_TARGET = '17.0';
        }
      });
    const targetsOf = () =>
      pbx(root)
        .settings(TARGET)
        .map((s: any) => String(s.IPHONEOS_DEPLOYMENT_TARGET));

    await compileModsAsync(withSinchPush(config(), options), { projectRoot: root, platforms: ['ios'] });
    expect(targetsOf()).toEqual(['17.0', '17.0']);
    const first = read(root, 'ios/app.xcodeproj/project.pbxproj').match(/IPHONEOS_DEPLOYMENT_TARGET.*/g);

    await compileModsAsync(withSinchPush(config(), options), { projectRoot: root, platforms: ['ios'] });
    expect(read(root, 'ios/app.xcodeproj/project.pbxproj').match(/IPHONEOS_DEPLOYMENT_TARGET.*/g)).toEqual(first);
  });

  it('has a configuration for each one of the app, also those added later', async () => {
    const root = project();
    // A second run over the same project must add nothing.
    const config = () =>
      withAppTargetEdit(appConfig(), (objects, list) => {
        for (const [name, from] of [['Staging', 1], ['StagingDebug', 0]] as const) {
          const uuid = `AAAAAAAAAAAAAAAAAAAAAA0${from}`;
          if (objects.XCBuildConfiguration[uuid]) continue;
          const source = objects.XCBuildConfiguration[list.buildConfigurations[from].value];
          objects.XCBuildConfiguration[uuid] = { ...structuredClone(source), name };
          objects.XCBuildConfiguration[`${uuid}_comment`] = name;
          list.buildConfigurations.push({ value: uuid, comment: name });
        }
      });

    for (let run = 0; run < 2; run++) {
      await compileModsAsync(withSinchPush(config(), options), { projectRoot: root, platforms: ['ios'] });

      const settings = pbx(root).settings(TARGET);
      // Order of the app: Debug, Release, Staging, StagingDebug.
      expect(settings.map((s: any) => unquote(s.SWIFT_OPTIMIZATION_LEVEL))).toEqual([
        '-Onone',
        'undefined',
        'undefined',
        '-Onone',
      ]);
      for (const s of settings) {
        expect(s).toMatchObject({ SKIP_INSTALL: 'YES', MARKETING_VERSION: '"2.3.4"' });
      }
    }
  });

  it('escapes quotes in the version', async () => {
    const root = project();
    await prebuild(root, options, appConfig({ version: '1.0 "beta"' }));

    expect(pbx(root).settings(TARGET)[0].MARKETING_VERSION).toBe('"1.0 \\"beta\\""');
  });

  it('refreshes version, team and bundle id of the existing target', async () => {
    const root = project();
    await prebuild(root, options);
    await prebuild(
      root,
      options,
      appConfig({
        version: '2.3.4',
        ios: { bundleIdentifier: 'com.example.other', version: '3.0.0', appleTeamId: 'ZZZZZ99999' },
      })
    );

    for (const config of pbx(root).settings(TARGET)) {
      expect(config).toMatchObject({
        PRODUCT_BUNDLE_IDENTIFIER: `"com.example.other.${TARGET}"`,
        MARKETING_VERSION: '"3.0.0"',
        CURRENT_PROJECT_VERSION: '"1"',
        DEVELOPMENT_TEAM: '"ZZZZZ99999"',
      });
    }
  });

  it('declares the extension for EAS Build without dropping others', async () => {
    const other = { targetName: 'Widget', bundleIdentifier: 'com.example.app.Widget' };
    const extra = { eas: { projectId: 'id', build: { experimental: { ios: { appExtensions: [other] } } } } };
    const expected = {
      targetName: TARGET,
      bundleIdentifier: `com.example.app.${TARGET}`,
      entitlements: { [APP_GROUPS]: [GROUP] },
    };

    const once = withSinchPush(appConfig({ extra }), options);
    // Applied again to its own output (e.g. a config written back by a tool).
    delete once._internal;
    const twice = withSinchPush(once, options);

    expect(twice.extra.eas.projectId).toBe('id');
    expect(twice.extra.eas.build.experimental.ios.appExtensions).toEqual([other, expected]);
  });
});

describe('android options', () => {
  it('replaces existing properties and writes the given flags', async () => {
    const root = project();
    fs.appendFileSync(path.join(root, 'android/gradle.properties'), '\nSinchPush_firebaseMessaging=optional\n');
    const options = { android: { firebaseMessaging: 'none', defaultNotificationChannel: false, relay: true } };

    await prebuild(root, options);
    await prebuild(root, options);

    expect(gradle(root)).toEqual([
      'SinchPush_firebaseMessaging=none',
      'SinchPush_defaultNotificationChannel=false',
      'SinchPush_relay=true',
    ]);
    expect(read(root, 'android/gradle.properties')).toContain('newArchEnabled=true');
  });

  it.each(['required', 'optional'])('warns without google-services.json in %s mode', async (mode) => {
    await prebuild(project(), { android: { firebaseMessaging: mode } }, appConfig({ android: {} }));
    expect(warnings).toHaveBeenCalledWith(
      expect.stringMatching(/@sinch\/react-native-sinch-push.*googleServicesFile/)
    );
  });

  it('does not warn in none mode', async () => {
    await prebuild(project(), { android: { firebaseMessaging: 'none' } }, appConfig({ android: {} }));
    expect(warnings).not.toHaveBeenCalled();
  });
});

describe('invalid options', () => {
  it.each([
    [{ ios: { appGroup: 'com.example.app' } }, 'ios.appGroup must be a string starting with "group."'],
    [{ ios: { appGroup: true } }, 'ios.appGroup must be'],
    [{ android: { firebaseMessaging: 'Required' } }, 'android.firebaseMessaging must be one of'],
    [{ android: { relay: 'true' } }, 'android.relay must be true or false'],
    [{ appGroup: GROUP }, 'unknown option "appGroup"'],
    [{ ios: { appgroup: GROUP } }, 'unknown option "appgroup" in ios'],
    [{ android: { fcm: 'none' } }, 'unknown option "fcm" in android'],
    [{ ios: null }, 'ios must be an object'],
  ])('%j', (options, message) => {
    expect(() => withSinchPush(appConfig(), options)).toThrow(`@sinch/react-native-sinch-push: `);
    expect(() => withSinchPush(appConfig(), options)).toThrow(message);
  });

  it('needs a bundle identifier for the extension', () => {
    expect(() => withSinchPush(appConfig({ ios: {} }), { ios: { appGroup: GROUP } })).toThrow(
      '@sinch/react-native-sinch-push: ios.appGroup needs expo.ios.bundleIdentifier'
    );
    expect(() => withSinchPush(appConfig({ ios: {} }))).not.toThrow();
  });
});

describe('autolinking', () => {
  const ROOT = path.join(__dirname, '..');
  const { apple } = JSON.parse(read(ROOT, 'expo-module.config.json'));
  const pkg = JSON.parse(read(ROOT, 'package.json'));

  it('points at existing podspecs and public subscriber classes', () => {
    for (const podspec of [apple.podspecPath].flat()) {
      expect(fs.existsSync(path.join(ROOT, podspec))).toBe(true);
    }
    const swift = fs
      .readdirSync(path.join(ROOT, 'expo/ios'))
      .filter((file) => file.endsWith('.swift'))
      .map((file) => read(ROOT, `expo/ios/${file}`))
      .join('\n');
    expect(apple.appDelegateSubscribers.length).toBeGreaterThan(0);
    for (const name of apple.appDelegateSubscribers) {
      expect(swift).toMatch(new RegExp(`^public class ${name}\\b`, 'm'));
    }
  });

  it('ships in the npm package', () => {
    expect(pkg.files).toEqual(expect.arrayContaining(['app.plugin.js', 'expo-module.config.json', 'expo']));
    // expo/ is reached by file path only, so it needs no export.
    expect(pkg.exports).toMatchObject({
      './app.plugin.js': './app.plugin.js',
      './expo-module.config.json': './expo-module.config.json',
    });
  });
});
