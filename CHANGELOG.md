# Changelog

All notable changes to **mob_camera** are documented here.

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versioning: [SemVer](https://semver.org/spec/v2.0.0.html).

---

## [Unreleased]

## [0.2.1] - 2026-12-30

### Fixed
- **Compiles against Android API 37 (MOB-619).** The API 37 SDK marks
  `MediaCodecInfo.CodecCapabilities.getVideoCapabilities()` and
  `getEncoderCapabilities()` `@Nullable`, so the video stream's encoder
  selection (`MobCameraVideo.kt`) failed to compile in an app with
  `compileSdk 37`, as mob_new's template now has. An AVC encoder that reports
  no video capabilities is now skipped (logged, like one without Baseline),
  and one with no encoder capabilities counts as not supporting CBR. Both
  getters return non-null for a real video encoder, so devices pick the same
  encoder as before.

## [0.2.0] - 2026-11-29

### Added
- **Live H264 video stream: `start_video_stream/1`.** The camera is encoded in
  hardware (VideoToolbox on iOS, MediaCodec on Android) and the calling
  process gets `{:camera, :video_frame, %{bytes, keyframe, width, height,
  timestamp_ms}}` per frame: one Annex-B access unit, SPS/PPS in-band on
  every keyframe, Constrained Baseline without B-frames, upright portrait,
  never mirrored. Options `:facing`, `:width`, `:height` (even, `16..1920`),
  `:fps` (`1..30`), `:bitrate` (`50_000..20_000_000`), `:keyframe_interval`
  (whole seconds, `1..60`), validated by `video_stream_opts/1` and honoured
  on both platforms without clamping (`{:error, {:unsupported, _}}` when a
  device can't); asynchronous failures arrive as
  `{:camera, :video_error, reason}`. With
  `set_video_facing/1` (switch camera without a restart, next frame a
  keyframe), `request_keyframe/0`, `set_video_bitrate/1`,
  `stop_video_stream/0` and `video_stats/0`.
- **`MobCamera.PreviewView`** (`preview_view/1`), a native view showing the
  stream's camera, aspect-fill, mirrored for the front camera. iOS: an
  `AVCaptureVideoPreviewLayer` on the shared session.

### Changed
- iOS: `stop_preview/1` leaves the camera to a running video stream, which
  releases it when it stops. The manifest links VideoToolbox, CoreMedia and
  CoreVideo, and ships `MobCameraPreviewNativeView.swift`.

## [0.1.15] - 2026-10-18

### Fixed
- **iOS: `capture_video/2` no longer aborts the app on a physical iPhone.**
  The picker set `cameraCaptureMode` to video before adding the movie type
  to `mediaTypes`, and `UIImagePickerController` throws
  `NSInvalidArgumentException` for a capture mode its media types don't
  allow; nothing caught it, so the app was killed (SIGABRT, seen on an
  iPhone SE 3rd gen, iOS 26.5). The media types are now set first.
- **iOS: a captured video's `duration` is its length in seconds**, read
  from the file, as on Android; it was always `0.0`. And
  `capture_video/2`'s `:max_duration` now limits the recording on iOS
  (`videoMaximumDuration`); it was read and ignored there.

## [0.1.14] - 2026-10-13

### Fixed
- **Android: a capture, preview or frame-stream call before the bridge
  registers no longer aborts the VM** (MOB-424). `camera_capture_photo/1`,
  `camera_capture_video/1`, `camera_start_preview/1` and
  `camera_start_frame_stream/1` called JNI through the cached
  `MobCameraBridge` class and method ID without checking them, so a call
  before `MobCameraBridge.register()` ran (or after a failed method-ID
  lookup) crashed the app. They now answer `{:error, :bridge_not_registered}`
  like `camera_stop_preview/0` already did. `nativeRegister` now clears the
  `NoSuchMethodError` a failed method-ID lookup leaves pending, so that
  method ID stays null instead of the error being thrown out of
  `MobCameraBridge.register()`.
- **The `MobCamera` functions that return the socket log a refused call.**
  `capture_photo/2`, `capture_video/2`, `start_preview/2`, `stop_preview/1`,
  `start_frame_stream/2` and `stop_frame_stream/1` log a warning naming the
  function and the reason when the NIF answers `{:error, reason}`, instead of
  dropping it. They still return the socket.

## [0.1.13] - 2026-10-09

### Added
- **On-device self-test** (MOB-418). `MobCamera.SelfTest` implements
  `Mob.Plugin.SelfTest` and is declared in the manifest as `selftest:`. It
  calls `camera_stop_preview/0`, a no-op while nothing previews,
  and passes on `:ok`: on iOS the Objective-C NIF answered, on Android the
  zig NIF reached the registered Kotlin `MobCameraBridge` through JNI. No
  camera session is opened, so a simulator or emulator without a camera
  passes too. Run it with `mix mob.selftest` from a host app (mob_dev
  0.7.17).

### Changed
- Requires mob >= 0.9.15 (was `~> 0.7`), for `Mob.Plugin.SelfTest`;
  `mob_version` in the manifest is now `~> 0.9` (was `~> 0.6`).

### Fixed
- **Android: `camera_stop_preview/0` and `camera_stop_frame_stream/0` report
  an unregistered bridge.** They answer `{:error, :bridge_not_registered}`
  instead of calling JNI with a null class or method ID when
  `MobCameraBridge.register()` never ran or a method-ID lookup failed.
  `MobCamera.stop_preview/1` and `stop_frame_stream/1` are unchanged (they
  ignore the return value); the self-test turns it into a failure.

## [0.1.12] - 2026-10-04

### Added
- **`MobCamera.snap/1`: headless still capture** (MOB-386). Takes one photo
  with no preview and no user action: opens the camera, waits for
  exposure/focus/white balance to settle, shoots, releases the camera and
  writes an upright JPEG (orientation applied to the pixels, EXIF
  orientation 1) to the app's cache/temp dir. The calling process — any
  process, not just a screen — gets `{:camera, :snapped, %{path, width,
  height, facing}}` or `{:camera, :snap_error, reason}` with `reason` one of
  `:no_camera`, `:permission`, `:busy`, `:background` or a platform error
  string. Options: `facing:`, `flash:`, `max_size:` (default 1600 px, `nil`
  for full resolution), `quality:` (default 85). Android: CameraX
  `ImageCapture` on its own lifecycle owner, 10 s native timeout. iOS:
  `AVCaptureSession` + `AVCapturePhotoOutput`, gravity-based upright angle;
  the simulator reports `:no_camera`.
- `MobCamera.snap_opts/1`, the pure option validation behind `snap/1`.
- The demo screen has a "Snap (no shutter)" button.

## [0.1.11] - 2026-09-30

### Fixed
- **`start_frame_stream(width: nil, height: nil)` delivered empty 0×0 frames**
  (MOB-308). The documented native-resolution option was serialised with
  OTP `:json`, which encodes Elixir `nil` as the string `"nil"`; the iOS NIF
  read that as a 0×0 target and every frame arrived with `width: 0`,
  `height: 0` and empty bytes. Native resolution is now sent as JSON `null`,
  and the iOS NIF delivers the capture buffer as-is — no crop, no scale,
  upright portrait (e.g. 1080×1920 on an iPhone), byte size `w*h*4`
  (`:bgra_u8`) / `w*h*3*4` (`:rgb_f32`), downscaled with its aspect ratio
  kept only past the ~4 MP cap. The Android bridge reads the same null pair
  as native, but that is state handling only: Android still binds no
  `ImageAnalysis`, so it delivers no frames.

### Changed
- **Passing `nil` for only one of `:width` / `:height` now raises
  `ArgumentError`.** Before, it silently produced 0-width or 0-height frames.

## [0.1.10] - 2026-09-30

### Fixed
- **iOS deprecation warnings on every device build** (MOB-294). The frame
  stream's portrait rotation fell back to `AVCaptureConnection`'s
  `isVideoOrientationSupported` / `videoOrientation`, deprecated since iOS 17
  — the deployment target — so the fallback was dead code that still warned
  and made zig print the objc compile step under a `failed command:` header.
  The NIF now uses only `isVideoRotationAngleSupported:` /
  `videoRotationAngle = 90` (portrait upright, back and front camera), and
  logs when a connection can't rotate instead of claiming it did. Photo and
  video capture (`UIImagePickerController`) are unaffected.

### Changed
- **Signed with full file coverage** (MOB-297). Signed in CI by mob_dev
  0.7.3, whose signature now covers every packaged file, including the
  Objective-C NIF source that 0.1.9's signature left out. Hosts on mob_dev
  0.7.2 still verify it; 0.7.3+ also enforces the coverage.
- A macOS-only test compiles the iOS NIF against the iPhoneOS SDK and fails
  on any compiler warning (skipped when the SDK isn't installed).

## [0.1.9] - 2026-09-30

### Changed
- **Re-signed with plugin envelope v2** (MOB-287). mob_dev 0.7.2+ verifies
  this signature before evaluating the manifest. mob_dev 0.7.0 / 0.7.1 can't
  read v2 signatures and report this release as `invalid signature` —
  upgrade the host app to `{:mob_dev, "~> 0.7.2", only: :dev, runtime: false}`.
  No plugin code changes.

## [0.1.8] - 2026-08-25

### Fixed
- **Android 15+ 16 KB page-alignment warning.** `libimage_processing_util_jni.so`
  (androidx.camera) was flagged as not 16 KB page-aligned on Android 15+
  devices/emulators. Bumped `androidx.camera:camera-{camera2,lifecycle,view}`
  1.3.4 → 1.4.2 (the earliest CameraX release with 16 KB-aligned native
  libs). Deliberately not the current-stable 1.6.x line — 1.6.1 requires
  compileSdk 36 + AGP 8.9.1+, which a real device build against this
  toolchain's compileSdk 34/AGP 8.2.0 confirmed fails outright. Device-
  verified on a physical Moto G: build, boot, and `MobCamera` module load
  all clean. (MOB-95)

## [0.1.7] - 2026-08-21

### Docs
- **README and moduledoc presented Android live preview and frame
  streaming as working, when neither is implemented.** The README's
  opening line claimed "CameraX `ImageAnalysis`" for Android, and the
  usage examples for `start_frame_stream/2` / `start_preview/2` were shown
  with no platform caveat. In reality `camera_start_preview`/
  `camera_start_frame_stream` in `MobCameraBridge.kt` only set state fields
  and bump a revision counter — nothing binds a CameraX `Preview`/
  `ImageAnalysis` use case to the session, so `deliverFrame` is never
  called and no frame or preview ever reaches Android. Both calls return
  successfully with no error, so a caller following the docs would see a
  `FunctionClauseError`-free but silently no-op integration. Added an
  explicit "Platform support" matrix to the README and `MobCamera`
  moduledoc, caveated both usage examples, and expanded the Limits section
  to name the exact gap (state tracking exists, the CameraX binding
  doesn't) rather than only describing the preview view's core/plugin
  split. Capture (`capture_photo/2`, `capture_video/2`) is unaffected —
  fully implemented on both platforms. (MOB-66)

## [0.1.6] - 2026-08-20

### Fixed
- **iOS `stop_preview` left `g_camera_input`/`g_camera_facing`/`g_frame_output`/
  `g_frame_delegate` stale, and mutated the shared session globals on the main
  queue instead of the serial queue everything else uses — a silent black
  preview on the next `start_preview`/`start_frame_stream`.**
  `nif_camera_stop_preview` only nilled `g_preview_session`, on
  `dispatch_get_main_queue()`, while `mob_camera_ensure_session` (and
  `start_frame_stream`) mutate the other four globals on the serial
  `mob_camera_queue()` — a cross-queue race. Worse, leaving `g_camera_input`
  non-nil meant the next `ensure_session` call with the same facing hit its
  fast path (`g_camera_input && [g_camera_facing isEqualToString:facing]`)
  and returned success without ever adding an input to the freshly-created
  session. Fixed by moving the teardown onto `mob_camera_queue()` and nilling
  all five session-identity globals together. Added a source-level
  regression test asserting both properties. Device-verified on a physical
  iPhone SE (3rd gen): starting preview, stopping, and starting again now
  shows a live feed both times (previously black the second time).
  (MOB-67)

## [0.1.5] - 2026-08-20

### Fixed
- **Android capture result map was missing `:width`/`:height` (photo) and
  `:duration` (video), contradicting the documented shapes.**
  `nativeDeliverCameraFile` only ever built `%{path: p}`, so the
  `{:camera, :photo, %{path:, width:, height:}}` / `{:camera, :video,
  %{path:, duration:}}` clauses shown in the README and moduledoc could never
  match on Android — any `handle_info` written against the docs raised
  `FunctionClauseError` and crashed the screen GenServer. iOS already
  included these fields, making this a silent platform asymmetry. Fixed by
  having `MobCameraBridge.kt` decode the captured file (`BitmapFactory`
  bounds for photo dimensions, `MediaMetadataRetriever` duration for video,
  converted from ms to seconds) and extending `nativeDeliverCameraFile`'s
  JNI signature to carry `width`/`height`/`duration_seconds` through to the
  Zig NIF, which now builds the kind-appropriate map. Device-verified on a
  physical Moto G Power (2021): photo delivered real `width: 4000, height:
  3000`; video delivered real `duration: 30.104`. (MOB-68)

## [0.1.4] - 2026-08-19

### Fixed
- **Guaranteed native crash (SIGSEGV) on the first delivered camera frame on
  Android.** The `nativeDeliverCameraFrame` zig export declared a raw
  `[*]const u8, usize` pointer+length pair for what Kotlin's `external fun`
  declares as a single `ByteArray` — JNI binds natives by name only, so every
  argument after `bytes` shifted one slot: `nbytes` received `width`, and
  `format` received the `timestampMs` value, later dereferenced as a C string
  via `enif_make_atom`. Fixed to match the Kotlin signature slot-for-slot (a
  `jbyteArray` copied via `GetByteArrayRegion`, a `jstring` read via
  `GetStringUTFChars`), mirroring the sibling `nativeDeliverCameraFile`
  export. Was latent — nothing on Android drives `deliverFrame` yet — but
  guaranteed to crash the instant anything does. Source-contract regression
  test added; device-verified on a physical Moto G Power (2021). (MOB-41, #2)

## [0.1.3] - 2026-06-24

### Fixed
- **Taking a photo no longer wedges the app on Android.** `launchCapture`
  arrives on a BEAM scheduler thread, but `ActivityResultRegistry.register()`
  and `ActivityResultLauncher.launch()` must run on the Android main thread
  (off-thread they throw `IllegalStateException` / wedge the UI toolkit, so the
  host froze on "Take Photo"). Both now run inside `activity.runOnUiThread`.
  Source-contract regression test; device-verified on a Moto G power 5G. (#1)

### Security
- Bumped `plug` 1.19.2 → 1.20.1 (dev/test-only transitive via `mob_dev`),
  clearing EEF-CVE-2026-54892 (quadratic-time nested-param decoding DoS).
  Lockfile-only; does not ship in the package.

---

## [0.1.2] - 2026-06-16

### Changed
- Signed release: the published package now carries a verified Ed25519
  signature (shared mob first-party key, regenerated in CI on every
  release). Generated apps trust it via `config :mob, :trusted_plugins`,
  so it clears the plugin signature gate without `acknowledge_unsafe_plugins`.

## [0.1.1] - 2026-06-15

### Added
- Bundled `MobCamera.DemoScreen` — a ready-to-run capture sample declared in the manifest's `:screens`, so a generated app can kick the tires on activation. It's pure-Elixir and hot-pushable; the plugin is now tier 3 (NIF + screens). Delete the screen + its `:screens` entry in a real app.

## [0.1.0] - 2026-06-12

Initial release. Native camera capture, live preview, and frame streaming for Mob apps.

- `MobCamera.capture_photo/1`, `start_preview/2` / `stop_preview/1`, and `start_frame_stream/2` for on-device frame delivery.
- Extracted from mob core in the 0.7.0 plugin-extraction wave.
- Requires `mob ~> 0.7`.
