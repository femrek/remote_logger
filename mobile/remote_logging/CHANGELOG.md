## 0.2.0

- Add `LocalLogRetentionConfig` (`maxLogCount`, `maxLogAge`, `writeFlushInterval`) to `RemoteLoggingConfig` for local storage retention limits and debounced write batching.
- Add `maxPendingLogCount` and `maxBatchSize` configuration options to `RemoteLoggingConfig` for capping retry buffers and chunking large HTTP log batches.
- Add `trimLogs({int? maxCount, Duration? maxAge})` to `LocalLogRepository` (and implement it in `NoSaveLocalLogRepository`) and enforce retention trimming at startup.
- Add `flushLocalStorage()` to `RemoteLogging` and `LogSenderService`, plus an optional `onStop` hook on `RemoteLoggingInit.initRemote` and `RemoteLogging`.
- Prevent duplicate log entries when loading unsent logs from local storage during startup, and remove sent logs from pending local writes before flushing.

## 0.1.0

- Bump to beta (`0.1.0`).
- Add hardware attestation support (`AttestationProvider`, `NoAttestationProvider`, `EnrollmentMaterial`) with challenge, enrollment, and session proof flows in `AuthService`.
- Add automatic recovery and re-enrollment when a cached hardware key is invalidated, and improve attestation mode handling.
- Rename `device_uuid` to `device_id` in `DeviceMetadata`, `AuthExchangeRequest`, and auth flows.
- Add optional `sessionId` field to `ServerLog` and improve session/token handling in `LogSenderService`.
- Migrate to newer Dart/Flutter SDK versions and properly cancel log stream subscriptions on `stop()`.
- Reset `RemoteLoggingInit` state if initialization fails.
- Update `README.md` with hardware attestation and architecture documentation.

## 0.0.5

- Update interface and strategy naming.

## 0.0.4

- refactor(remote_logging): make gatewayUrl and channelId required parameters

## 0.0.3

- Split local only logger and remote logger.

## 0.0.2

- Make the initializer compatible for local only usage.

## 0.0.1

- initial release.
