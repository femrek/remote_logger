## 0.1.0

- Bump to beta (`0.1.0`).
- Add native hardware attestation support for Android (Keystore Key Attestation via `KeyAttestationPlugin`) and iOS (DeviceCheck App Attest via `AppAttestPlugin`).
- Add `PlatformAttestationProvider` as the default attestation provider in `FlutterRemoteLogging.initRemote` with graceful fallback handling on unsupported platforms.
- Replace `FakeAttestationProvider` in public exports with `NoAttestationProvider` (from `remote_logging`).
- Add Android ProGuard `consumer-rules.pro` for release builds with hardware attestation.
- Improve `FlutterDeviceDataGenerator` device metadata handling.
- Update `remote_logging` dependency to `>=0.1.0 <1.0.0` and update `README.md` with hardware attestation setup instructions.

## 0.0.2

- Update interface and strategy naming.

## 0.0.1

- initial release.
