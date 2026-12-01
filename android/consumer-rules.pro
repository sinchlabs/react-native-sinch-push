# Consumer ProGuard rules for the Sinch Push library.
#
# In "optional" mode the library's SinchPushFirebaseMessagingService extends
# com.google.firebase.messaging.FirebaseMessagingService but the dependency is
# compileOnly, so firebase-messaging is not bundled by the library. When the
# host app also does not include firebase-messaging, the superclass reference
# must not cause R8 full-mode failures.
#
# In "required" mode firebase-messaging is on the implementation classpath, so
# these rules are harmless. They are also harmless when the host DOES ship FCM.

-dontwarn com.google.firebase.messaging.**
-dontwarn com.google.firebase.**

# Preserve the service so Android can instantiate it via the manifest entry,
# and so R8 does not strip the FirebaseMessagingService superclass reference.
-keep class com.sinchpush.SinchPushFirebaseMessagingService { *; }
-keep class com.sinchpush.FcmProvider { *; }
-keep class com.sinchpush.socket.SinchPushSocketService { *; }

# No rules for the Square Wire types in android/src/main/wire, deliberately.
#
# Wire's generated code contains no reflection at all — no Class.forName, no
# getDeclaredField, no enum valueOf by string — so nothing has to be kept for
# ProtoAdapter to find a field. The two things the generator *does* rely on are
# already covered by the ruleset AGP applies to every app build
# (com.android.tools.build:gradle's proguard-common.txt):
#
#   -keepclassmembers enum * { public static **[] values(); ... valueOf(...) }
#   -keepclassmembers class * implements android.os.Parcelable {
#       public static final ** CREATOR; }
#
# which is why `android = true` (AndroidMessage -> Parcelable) is safe without
# anything added here.
#
# The generated classes are reachable anyway: FrameCodec's tag table names every
# adapter it uses, so R8 cannot shrink them away from the code that reads them.

# E2EE opener (com.sinchpush.e2ee): stock Tink HPKE (tink-android).
#
# Verified in spike R0 with R8 (full mode, obfuscation on, only E2eeHpke kept as a root): the
# shrunk and obfuscated closure still opens the vector envelopes. The only reflection Tink needs
# is its shaded protobuf-lite reading the fields of the keyset messages; tink-android ships the
# same rule in META-INF/proguard/protobuf.pro (AGP applies it for apps), repeated here so a host
# that repackages the jar or uses another shrinker keeps it.
#
# No -dontwarn lines (N8): tink-android's POM declares error_prone_annotations and jsr305 as
# ordinary (compile-scope) dependencies, so the annotation classes are on the host's classpath
# and R8 reports nothing missing. (Checked with R8 run directly on tink-android 1.18.0 plus the
# E2eeHpke entry point; AGP does not minify a library's own androidTest, so there is no
# instrumented minified run in this repo.)
-keepclassmembers class * extends com.google.crypto.tink.shaded.protobuf.GeneratedMessageLite {
  <fields>;
}

# Tink 1.24+ (a host may resolve it over the pinned version) references the platform's android.crypto.hpke classes
# from its X-Wing path, which this library never uses; without this an R8 build fails with a missing class.
-dontwarn android.crypto.hpke.**
