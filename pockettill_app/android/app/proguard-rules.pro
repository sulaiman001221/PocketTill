# R8 rules for the release build (see isMinifyEnabled in build.gradle.kts).
#
# Flutter's Gradle plugin adds its own embedding rules, and plugins that ship
# consumer rules (mobile_scanner keeps ML Kit / barhopper, in_app_update keeps
# Play's app-update classes) are picked up automatically. Only what no plugin
# declares for itself goes here.

# Flutter's embedding references Play Core's deferred-component classes; this
# app doesn't use deferred components, so they are absent and that's fine.
-dontwarn com.google.android.play.core.**

# Sunmi hardware plugins talk to the device's system services over AIDL/Binder
# by interface and service name. They're tiny, so keep them whole rather than
# risk a rename breaking the scanner/printer on a Sunmi terminal - something
# that can only be tested on that hardware.
-keep class com.sunmi.** { *; }
-keep class woyou.aidlservice.** { *; }
-keep class dev.francescodema.sunmi_scanner.** { *; }
-keep class br.com.brasizza.sunmi_printer_plus.** { *; }
-dontwarn com.sunmi.**
-dontwarn woyou.aidlservice.**
