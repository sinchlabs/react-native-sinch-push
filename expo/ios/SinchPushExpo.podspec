require "json"

package = JSON.parse(File.read(File.join(__dir__, "..", "..", "package.json")))

# Expo apps only (autolinked through expo-module.config.json): forwards the
# UIApplicationDelegate callbacks to the SDK. Lives outside ios/ because the
# main pod compiles everything under it.

# The minimum iOS of ExpoModulesCore differs per Expo SDK, and a Swift pod cannot
# import a module built for a newer one, so take the installed version's.
# (`Pod::Config.instance.podfile` is not usable: podspecs are read while the
# Podfile is still being evaluated.)
expo_modules_min_ios = lambda do
  script = "const from = (name, dir) => require.resolve(name + '/package.json', { paths: [dir] });" \
    "process.stdout.write(from('expo-modules-core', require('path').dirname(from('expo', process.argv[1]))))"
  manifest = IO.popen(["node", "-e", script, Pod::Config.instance.installation_root.to_s], &:read)
  podspec = File.join(File.dirname(manifest), "ExpoModulesCore.podspec")
  File.read(podspec)[/:ios\s*=>\s*['"]([\d.]+)['"]/, 1] || "15.1"
end
Pod::Spec.new do |s|
  s.name         = "SinchPushExpo"
  s.version      = package["version"]
  s.summary      = "Sinch Push AppDelegate forwards for Expo apps."
  s.homepage     = "https://github.com/sinchlabs/react-native-sinch-push"
  s.license      = package["license"]
  s.authors      = package["author"]

  s.platforms     = { :ios => expo_modules_min_ios.call }
  s.swift_version = "5.9"
  s.source        = { :git => "https://github.com/sinchlabs/react-native-sinch-push.git", :tag => "#{s.version}" }

  s.static_framework = true
  s.source_files     = "*.swift"

  s.dependency "ExpoModulesCore"
  s.dependency "react-native-sinch-push"
end
