# Changelog

## [2.10.5] - 2026-12-23

### Fixed

- Automatic retry for local Agent model requests when encountering network jitter: on connection failure / connection reset / unreachable / transient DNS errors and HTTP 502/503/504, wait 3 seconds and retry, up to 2 times; the status bar shows retry progress. Connection timeout is 10 seconds, model read timeout is 120 seconds with no retry, and deterministic errors such as 4xx are not retried
- Working green dot not shown when local Agent is not selected: status polling no longer skips local Hub with an empty token
- Removed the bottom "press twice to stop" text hint while "thinking" (the double-ESC stop gesture is retained)

## [2.10.4] - 2026-12-20

### Fixed

- Model request timeout prompt changed to "Model service not responding (request timeout), please check the Provider address, model name and network"; timeout adjusted from 180s to 120s
- Local Agent chat failures/timeouts now show the failure prompt and a "Retry" button directly on the chat page; `onDone` is no longer falsely triggered after an SSE `error` event
- Documentation addition: the Provider model name must be the model ID actually returned by the model service; a wrong name causes requests to time out

## [2.10.3] - 2026-12-20

### Changed

- Provider default thinking effort changed to high: newly created models/Agents no longer fall back to medium; old configurations are automatically migrated from medium → high on upgrade
- Voiceprint gating and voice wake enabled by default; old-version settings are migrated once to enabled (can be turned off later on the settings page); default wake word `jarvis同学`

## [2.10.2] - 2026-12-17

### Fixed

- Voice and wake failure after the first sentence in the car: fixed the issue where the persistent capture flag was cleared after audio source rebuild / microphone profile switch; once formal recognition starts, `keepAlive` is always true, preventing this round's `stop()` from releasing the persistent microphone
- Simplified the in-car voice recovery logic into a single liveness watchdog

## [2.10.0] - 2026-12-15

### Added

- Voice wake integrated into the main flow: Settings → Voice adds a "Voice Wake" switch and wake word editing; in standby it reuses persistently captured frames for local detection, and automatically enters listening/conversation on a hit
- Voiceprint gating and wake word support mixed Chinese and English (built-in phoneme dictionary)

## [2.9.5] - 2026-12-12

### Fixed

- Agent chip working status indicator: the top chip render key now includes working/done/online/blink states, so unselected Agents also refresh immediately when working
