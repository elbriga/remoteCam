# AGENTS.md

## Project

RemoteCam is a Flutter Android app that turns an old phone into a remote
time-lapse camera. A Kotlin foreground service owns the camera (CameraX) and
an HTTP server; the Flutter UI only starts/stops the service and shows status.
It is controlled over the local network via `curl` from a Raspberry Pi.

- Package / applicationId: `net.elbriga.remotecam`
- Native MethodChannel: `net.elbriga.remotecam/control`
- minSdk 26, Java 17, CameraX 1.6.2, `LifecycleService`

## Architecture

- `lib/main.dart` — Flutter UI; talks to native code over the MethodChannel.
- `android/app/src/main/kotlin/net/elbriga/remotecam/`
  - `MainActivity.kt` — MethodChannel handler + camera/notification permissions.
  - `CameraForegroundService.kt` — CameraX, WakeLocks, capture controls.
  - `CameraHttpServer.kt` — dependency-free HTTP server.
- `scripts/test_api.sh` — end-to-end HTTP smoke test.

## HTTP API

No authentication — intended for trusted LAN only.

- `GET /health` — status, readiness, captures, last photo, WakeLocks, errors
- `GET /settings` — current values and zoom/EV ranges
- `GET /photo.jpg` — captures a new JPEG, `X-Capture-Time` header
- `PUT /settings` — partial JSON: `zoom`, `ev`, `focus` (`auto`/`locked`),
  `exposure` (`auto`/`locked`)

Errors: `409` busy, `422` unsupported value, `503` not ready, `504` timeout.

## Commands

```bash
flutter run
flutter test
flutter build apk --debug
scripts/test_api.sh http://<phone-ip>:8080
```

## Notes

- The service must be started by the user while the app is visible (Android 14+
  background-start restrictions for `camera` FGS). After that it is resilient:
  `START_STICKY` (system recreates it after process kill), a 10 s watchdog that
  re-binds the camera / restarts the HTTP server / re-acquires WakeLocks, and a
  `BOOT_COMPLETED` receiver that auto-restarts on Android 14 or older. On
  Android 15+ (targetSdk 35+) the OS forbids launching a `camera` FGS from boot,
  so a manual tap is required after each reboot.
- The app requests battery-optimization exemption (`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`)
  to avoid Doze suspending the service with the screen off.
- No TLS — intended for trusted LAN only. Do not port-forward.
- README.md has full setup, troubleshooting, and physical-testing instructions.
