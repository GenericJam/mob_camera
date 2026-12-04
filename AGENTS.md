# mob_camera — Agent Instructions

You're in **mob_camera**, a Mob plugin for on-device camera capture, live preview, and per-frame streaming. It's a Wave-2 extraction from mob core: one public Elixir surface (`MobCamera`), one NIF module (`:mob_camera_nif`) with per-platform implementations, and a Kotlin bridge on Android. Callers do `MobCamera.capture_photo/2`, `MobCamera.capture_video/2`, `MobCamera.start_preview/2`, or `MobCamera.start_frame_stream/2`; results come back as `handle_info({:camera, kind, %{…}}, socket)` messages.

**Also read [`~/code/mob/AGENTS.md`](../mob/AGENTS.md)** for the system view — mob's three-repo topology, plugin manifest schema, `Mob.Sigil`, and the cross-cutting pre-empt-failure rules. This file is mob_camera-specific.

> **Keep this file current.** When you change capture behaviour, wire up an Android use case that today only tracks state, or hit a gotcha that would trip the next agent, fix it here in the same commit — not in a follow-up.

## What mob_camera is, in one paragraph

A cross-platform plugin whose only Elixir surface is the `MobCamera` module. iOS uses `UIImagePickerController` for photo/video capture and a shared `AVCaptureSession` (with vImage for resize + BGRA→RGB f32) for preview + frame streaming — all in `priv/native/ios/mob_camera_nif.m`. Android uses the `TakePicture` / `CaptureVideo` activity contracts through a headless `CameraResultFragment` in `MobCameraBridge.kt`; the CameraX gradle deps are declared for the eventual `Preview` + `ImageAnalysis` binding, but the Android preview and frame-stream sides today only track state and never bind a use case, so no frame is delivered and the preview view stays blank. Capture works on both platforms; live preview and live frames are iOS-only for now. The plugin registers the `:camera` permission capability with the platform permission registry; hosts request it via `Mob.Permissions.request(socket, :camera)` before calling any capture API.

## What mob_camera is NOT

* **Not [mob_photos](https://hexdocs.pm/mob_photos).** That's the system photo/video *picker* — out-of-process, needs no camera permission, returns something the user already captured. mob_camera drives the camera itself.
* **Not [mob_scanner](https://hexdocs.pm/mob_scanner).** QR/barcode scanning. Scanner owns its own preview surface and activates mob_camera under the hood for the `:camera` permission; if you want to read a code from the camera, use mob_scanner, not this plugin.
* **Not [mob_video](https://hexdocs.pm/mob_video).** On-device clip / probe / thumbnail / extract-audio over AVFoundation + MediaCodec (no ffmpeg). Operates on a file after capture. mob_camera hands you the file; mob_video takes it from there.
* **Not [mob_screencast](https://hexdocs.pm/mob_screencast).** Captures the *device's own screen* as an H.264 stream. Nothing to do with the camera hardware.

## Anatomy of the plugin

| Path | Purpose |
|---|---|
| `lib/mob_camera.ex` | Public API. `capture_photo/2`, `capture_video/2`, `snap/1` (headless still), `start_preview/2` / `stop_preview/1`, `start_frame_stream/2` / `stop_frame_stream/1`, the H264 video stream (`start_video_stream/1`, `set_video_facing/1`, `request_keyframe/0`, `set_video_bitrate/1`, `stop_video_stream/0`, `video_stats/0`, `preview_view/1`), plus `frame_stream_opts/1`, `snap_opts/1` and `video_stream_opts/1` (pure, exposed for tests). Every function is a thin wrapper that JSON-encodes options and forwards to `:mob_camera_nif` (tests swap in a stub through `Application.put_env(:mob_camera, :nif, Stub)`). The socket-returning ones log a warning when the NIF answers `{:error, reason}` (MOB-424). |
| `lib/mob_camera/preview_view.ex` | `MobCamera.PreviewView` — the manifest's `ui_components` native view (registry key `MobCamera_PreviewView`): the video stream's camera, aspect-fill, mirrored for the front camera. Renders only `width`/`height`; the native side finds the session itself. |
| `lib/mob_camera/demo_screen.ex` | `MobCamera.DemoScreen` — the manifest's `:screens` entry. Requests `:camera`, captures a photo or snaps one headlessly, shows the temp path. Delete it in a real app. |
| `lib/mob_camera/self_test.ex` | `MobCamera.SelfTest` — the manifest's `selftest:` (`Mob.Plugin.SelfTest`, run by `mix mob.selftest`). Calls `camera_stop_preview/0` and passes on `:ok`; never opens a camera session. |
| `src/mob_camera_nif.erl` | Erlang NIF stubs (`camera_capture_photo/1`, `camera_capture_video/1`, `camera_start_preview/1`, `camera_stop_preview/0`, `camera_start_frame_stream/1`, `camera_stop_frame_stream/0`, `camera_snap/1`, `camera_start_video_stream/1`, `camera_set_video_facing/1`, `camera_request_keyframe/0`, `camera_set_video_bitrate/1`, `camera_stop_video_stream/0`, `camera_video_stats/0`). `on_load` tolerates a missing library so a host dev build (no native link) keeps compiling; the stubs raise `nif_not_loaded` until the on-device build links one. |
| `priv/mob_plugin.exs` | Plugin manifest. Declares the two NIF entries (iOS `:objc` + Android `:zig`), the `MobCamera.PreviewView` `ui_components` entry (iOS Swift struct + Android composable), the `:camera` permission with an iOS handler symbol, iOS frameworks (incl. VideoToolbox/CoreMedia/CoreVideo) + `swift_files` + `NSCameraUsageDescription`, Android CameraX gradle deps + `CAMERA` / `RECORD_AUDIO`, the Kotlin bridge files and class, and the FileProvider `host_requirements` warning. |
| `priv/native/ios/mob_camera_nif.m` | Objective-C NIF (ARC). Self-contained: capture delegate, shared `AVCaptureSession`, vImage frame path, the VideoToolbox H264 stream (`MobVideoDelegate` + `mob_video_output`), the `MobCameraPreviewLayerView` UIView behind `MobCamera.PreviewView`, the per-snap `MobSnapSession` (private `AVCaptureSession` + `AVCapturePhotoOutput`, ImageIO upright JPEG), and the `:camera` permission handler (`mob_camera_request_permission`) registered at NIF load. |
| `priv/native/ios/MobCameraPreviewNativeView.swift` | The SwiftUI struct (`MobCameraPreviewNativeView`) the iOS bootstrap registers for `MobCamera_PreviewView`; reaches `MobCameraPreviewLayerView` by class name and `+previewView` by selector (the host's bridging header doesn't import plugin headers). Not `MobCameraPreviewView`: core's `MobRootView.swift` declares a private struct of that name in the same Swift module, and the app fails to build ("invalid redeclaration"). |
| `priv/native/jni/mob_camera_nif.zig` | Android JNI NIF. Caches the `MobCameraBridge` jclass + method IDs, exports the 13 NIFs, wires the `nativeDeliverCamera*` / `nativeDeliverSnap*` thunks. Every NIF checks the class and its method ID before calling JNI: `snap` answers `{:error, :unavailable}`, the others `{:error, :bridge_not_registered}` when the bridge never registered or a lookup failed (the self-test fails on it; `test/mob_camera/bridge_guard_test.exs` enforces the check). |
| `priv/native/android/MobCameraBridge.kt` | Kotlin bridge, `io.mob.camera.MobCameraBridge`. Implements `MobPermissionProvider` (`:camera` → `Manifest.permission.CAMERA`) and `MobActivityAware`; captures via a headless `CameraResultFragment` so no MainActivity changes are needed. `SnapSession` (same file) drives `snap/1`: CameraX `ImageCapture` bound to its own `LifecycleOwner`. |
| `priv/native/android/MobCameraVideo.kt` | The Android H264 video stream and `MobCamera.PreviewView`'s composable (`MobCameraPreviewView`): CameraX `Preview` into a `SurfaceTexture`, one GL pass drawing into the MediaCodec input `Surface` (OMX.qcom AVC on the Moto, Constrained Baseline: the SPS reads `42 C0 1E`, `constraint_set1` forced on for profile 66) and into each preview `SurfaceView`. Needs API 23+ (hosts' minSdk is 28). Its bridge methods answer a `String`: `""` is `:ok`, anything else is the `{:error, atom}` name. While the host activity is stopped the camera is closed and no frame is sent (no foreground service); the encoder and the stream stay (`running: true`), and on return the camera reopens with a keyframe first. |
| `test/mob_camera_test.exs` | Manifest + API tests (see Testing). `test/mob_camera/self_test_test.exs` covers `MobCamera.SelfTest` with stub NIF modules. |
| `EXTRACTION.md` | The Wave-2 extraction record — why the preview *view* stayed in core, what net-new plugin-system capabilities the full move needs. Read it before you try to move `Mob.UI.camera_preview` here. |

There is no `decisions/` directory yet — the entanglement calls (microphone stays in core; scanner/CameraX coupling deferred; FileProvider stays a host_requirement) are recorded in EXTRACTION.md.

## Cross-repo work

**mob (framework):** the preview *view* node — `Mob.UI.camera_preview/1` and its iOS/Android renderers — still lives in mob core. This plugin owns the *session* (`start_preview/2` opens an `AVCaptureSession`), core owns the view that renders it. The view reads the session this plugin's NIF exports via a weak extern (`g_preview_session`) on iOS. That split is documented in the manifest's `DESCOPE` comment and in EXTRACTION.md. Do not delete `Mob.UI.camera_preview` from core; do not move it here until the plugin native-view-bound-to-state capability lands.

**mob_dev:** the manifest tests in `test/mob_camera_test.exs` run through `MobDev.Plugin.{Manifest, Validator}` — the real pre-publish validator. mob_dev is a test-only dep and never ships.

**mob_new templates:** hosts scaffolded by `mob_new` include the FileProvider (`res/xml/file_provider_paths.xml` + the `<provider>` in AndroidManifest) that Android capture needs. Hand-rolled hosts must add it themselves or capture returns `:cancelled`. That's why the manifest has a `host_requirements` warning printed on every `mix mob.deploy --native`.

**mob_scanner (Wave 3, in progress):** shares the CameraX gradle deps. Gradle de-dups, so both can declare `androidx.camera:*:1.4.2` until scanner is extracted and points at this plugin.

## Testing

Elixir suite:

```bash
mix deps.get
mix test
```

The suite is manifest + pure-Elixir contract tests: it round-trips `Manifest.validate/1`, runs the full `Validator.validate_plugin/2` (paths, NIF modules, permissions), asserts the cross-platform NIF pattern (one module, two platforms, `:objc` + `:zig`), and asserts `:camera` is owned here while `:microphone` is not.

Native changes (`.m` / `.zig` / `.kt`) are NOT exercised at runtime by `mix test`. They need `mix mob.deploy --native` of a host app plus a physical-device check before committing — iOS simulator will show a preview but obscures capture path handling; Android emulator masks the OEM camera-service quirks (Moto G is the reference device). The one native check `mix test` does run on macOS (tagged `:macos_only`, excluded in CI) syntax-checks `mob_camera_nif.m` against the iPhoneOS SDK at the iOS 17 deployment target and fails on any warning — a deprecated AVFoundation API shows up there before it shows up in every host's build log.

## The pre-empt-failure rules that matter here

1. **`path` in `{:camera, :photo|:video, %{path: path}}` is a temp file.** Copy it elsewhere before the next capture — the next capture may reuse or reap it.
2. **Frame-stream receiver is the calling process.** `start_frame_stream/2` sends `{:camera, :frame, _}` to whoever called it. Call it from a `Mob.Screen` mount/handle_info, not from a helper GenServer that will exit while the stream is live.
3. **Android live preview + frame stream are stubs today** (the H264 video stream is not: it is real, in `MobCameraVideo.kt`). `camera_start_preview` and `camera_start_frame_stream` in `MobCameraBridge.kt` set fields and bump a revision counter; nothing binds a CameraX `Preview` / `ImageAnalysis` use case, so `deliverFrame` is never called. Both calls return successfully — silent no-op, not an error. If you're touching the Android side, do not write docs that imply feature parity with iOS; check the Limits section in the README and reconcile.
4. **`:microphone` stays in core.** Video capture needs `RECORD_AUDIO` / `NSMicrophoneUsageDescription`, and the manifest declares them here so hosts get them without a second plugin, but the `:microphone` permission *capability* is registered by mob_audio / core. Do not add a `:microphone` entry to `permissions:` here — it would collide.
5. **The preview view is in core, the preview session is here.** `start_preview/2` opens the session; `Mob.UI.camera_preview/1` from core displays it, via the `extern g_preview_session` bridging decl on iOS. Rename or restatic-ify that global and the view goes blank with no error.
6. **CameraX is pinned to 1.4.2 for a reason.** 1.6.x needs `compileSdk 36` + AGP 8.9.1+ (device-build-verified failure against the current toolchain's `compileSdk 34` / AGP 8.2.0); 1.3.4 predates the 16 KB page-aligned `libimage_processing_util_jni.so` fix. Do not bump without a device build across both floors.
7. **Frame size is capped at ~4 MP.** Mismatched aspect ratios are center-cropped on the long axis before scaling. That cap keeps the BEAM mailbox bounded; do not raise it without also raising the drop policy.
8. **`snap/1` sends exactly one message per `:ok`, to the caller pid captured in the NIF.** Every native path (errors, the 10 s timeouts, interruptions) must end in `{:camera, :snapped, _}` or `{:camera, :snap_error, _}` and unbind/stop the camera *before* the message, so a retry on receipt never sees `:busy`. On Android never call `unbindAll()` from the snap path — it would tear down the activity's own `Mob.UI.camera_preview/1`; unbind only the snap's `ImageCapture` and metering `ImageAnalysis`. On iOS, `teardown` drops `g_snap` (possibly the last strong ref to the session): read ivars before calling it.
9. **iOS video stream: four owners, one rule each.** The session config and `g_video_output` belong to `mob_camera_queue()`, the encoder (`g_vt`, the pixel-transfer session) to the video queue the capture callbacks run on, the receiver pid / reused send env / counters to `g_video_lock` (the VideoToolbox output callback runs on VideoToolbox's own thread). Teardown clears `g_video_running` first (no message after it), removes the output, then `dispatch_sync`s onto the video queue to flush and destroy the encoder — never the other way round, or a capture callback deadlocks the stop. The output connection is remade by every input swap, and `start_preview` / `start_frame_stream` swap the input too when asked for the other facing: so every swap goes through `mob_camera_ensure_session`, which calls `mob_video_input_changed` (re-orient: rotation 90°, mirroring off; the stream's fps on the new device; `g_video_facing`; a forced keyframe; the preview views told). Never add or remove the session's input anywhere else (`test/mob_camera_test.exs` checks). Only the preview layer is mirrored. Per frame, nothing is allocated but the message binary: keep it that way (pool buffers for scaling, atoms made at load, the one env cleared after each send).
10. **`<CameraPreview>` in `~MOB` is core's camera_preview**, not `MobCamera.PreviewView` (the sigil turns the tag into `:camera_preview`, core's node). Place the plugin view with `MobCamera.preview_view/1` or `<NativeView module={MobCamera.PreviewView} …/>`.

## Pre-commit + release

Same pre-commit gate as the rest of mob:

```bash
mix test
mix format
mix credo --strict     # includes ExSlop + jump_credo_checks
```

Native changes (`.m` / `.zig` / `.kt`) aren't exercised by `mix test` — they need a `mix mob.deploy --native` of a host app (e.g. `mob_plugin_demo`) and a physical-device check before committing (see Testing).

The pre-push hook (`.githooks/pre-push`, activated once via `mix setup`, which does `git config core.hooksPath .githooks`) runs format / credo / compile on every push and the full suite when `mix.exs` changes (release preflight).

Releases: bumping `@version` in `mix.exs` on master triggers `.github/workflows/release.yml` (tag + GitHub Release + Hex publish, each step idempotent). See [`~/code/mob/RELEASE.md`](../mob/RELEASE.md) for the trigger model. Do not bump versions without explicit permission.

## Observing a running app (Insider)

When a problem shows up only while the plugin runs inside an app (a reply that never arrives, a crash in a callback, a process that stalls or a mailbox that grows), observe the host app's dev node with [Insider](https://hexdocs.pm/insider) instead of guessing from the code:

1. Install the CLI once: `mix escript.install hex insider_lab`, and put Mix's escripts directory on `PATH`.
2. In the host app (e.g. `~/code/mob_plugin_demo`), deploy a dev build with `mix mob.deploy`. Its `config/config.exs` needs `if config_env() == :dev, do: config(:insider, :environment, :development)`: Insider only observes development nodes, and Mix doesn't run on a device. On Android, run `mix mob.connect --no-iex` first.
3. In the host app, `mix mob.insider` (mob_dev 0.7.37 or later) prints the node, the cookie file and the commands. The loop: `capabilities --load`, `start --component logger`, `mark`, exercise the plugin on the device, `digest --since-mark --human`, `stop`.

iOS simulators and Android devices only: a physical iPhone's node isn't on this Mac's loopback, and `insider-lab` refuses it. Release builds (`mix mob.release`) are refused too. Full walkthrough: [Observing a running app with Insider](https://hexdocs.pm/mob/agentic_coding.html#observing-a-running-app-with-insider).
