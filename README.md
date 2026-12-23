# 🍅 Pomodoro Pro

A beautiful and feature-rich Pomodoro timer app built with **Flutter**.

Works on **Web (PWA)**, **Android (APK)**, and iOS — all from a single codebase.

## ✨ Features

- ⏱️ **Pomodoro Timer** — focus / short break / long break with full control
- 🔕 **Background Timer (Android)** — exact scheduled notification fires even if the app is closed
- 🔊 **Real Sound Effects** — tick, completion chime & alarm (Android + web)
- 📁 **Projects** — organize sessions and track progress per project
- ✅ **Tasks** — to-do list with estimated & completed pomodoros
- 📊 **Statistics** — daily, weekly & monthly charts, start-of-week setting
- 🌙 **Dark Mode** — manual toggle + follows system
- 🌧️ **Ambient Sounds** — rain, forest, ocean, cafe, white noise (web)
- 🔔 **Notifications** — web notifications when a session ends
- 💾 **Backup & Restore** — export/import your data as JSON
- 📤 **CSV Export** — sessions & tasks export via share sheet
- 📲 **PWA** — installable on any device, works offline (web)
- 🎯 **Daily Goal** & **Long Break Interval** customization

## 🚀 Live App

Try it online: **https://amr-2155.github.io/pomodoro-pro/**

Landing page (source in [`landing/`](landing/)): **https://amr-2155.github.io/pomodoro-pro/landing/**

## 📲 Download Android APK

This is the **main app** — the same build as the web version, packaged for Android.

Direct, always-latest download (arm64):
**https://github.com/amr-2155/pomodoro-pro/releases/latest/download/pomodoro-pro-arm64.apk**

> On your phone, enable "Install from unknown sources" to sideload the APK.
> The `releases/latest/download/pomodoro-pro-arm64.apk` link always resolves to
> the newest release, so it never points at an old build.

## 🛠️ Build from source

```bash
flutter pub get

# Web
flutter build web --base-href /pomodoro-pro/
flutter run -d chrome

# Android — split per ABI, then publish only the arm64-v8a APK
flutter build apk --release --split-per-abi
```

> **Use `--split-per-abi`, not a plain `flutter build apk --release`.**
> A universal/single-target build drags plugin AARs' `armeabi-v7a`/`x86_64`
> copies of `libdartjni.so` into the APK while shipping `libflutter.so` for one
> ABI only; Android then treats the APK as 32-bit compatible, installs it, and
> the app crashes on launch. `.github/workflows/android-release.yml` builds and
> verifies this automatically.

### Release signing

Release APKs are signed with the real upload key when `android/key.properties`
exists, and fall back to the debug keystore (with a build warning) otherwise.
Set it up once:

```bash
cp android/key.properties.example android/key.properties   # then fill in values
keytool -genkeypair -v -keystore android/upload-keystore.jks \
  -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```

`android/key.properties` and the `.jks` are git-ignored — never commit them, and
back them up: losing the key means you can no longer update existing installs.

### Tests

```bash
flutter analyze
flutter test
```

## 🏗️ Tech Stack

- **Framework:** Flutter 3.x / Dart
- **Storage:** Hive (fast, local, no server needed)
- **State:** Provider
- **Web:** PWA + Service Worker, Web Audio API for ambient sounds

## 📄 License

MIT
