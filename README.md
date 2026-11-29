# mob_camera

Native camera capture, live preview, frame streaming and a hardware H264
video stream for apps built with [Mob](https://hexdocs.pm/mob) — `Mob.Camera`,
extracted from mob core as a plugin.

iOS: `UIImagePickerController` + a shared `AVCaptureSession` (vImage frame
conversion, VideoToolbox H264), `AVCapturePhotoOutput` for headless stills.
Android: `TakePicture`/`CaptureVideo` activity contracts, CameraX
`ImageCapture` for headless stills, CameraX + MediaCodec for the H264 stream.

## Platform support

| Feature | iOS | Android |
|---|---|---|
| `capture_photo/2`, `capture_video/2` | ✅ | ✅ |
| `snap/1` (headless still, no UI) | ✅ (`:no_camera` on the simulator) | ✅ |
| `start_preview/2` + `Mob.UI.camera_preview/1` | ✅ live feed | ⏳ accepted, renders nothing |
| `start_frame_stream/2` | ✅ delivers frames | ⏳ accepted, delivers nothing |
| `start_video_stream/1` (H264) + `MobCamera.PreviewView` | ✅ VideoToolbox | ✅ MediaCodec |

Capture works fully on both platforms today. Live preview and frame streaming
are **iOS-only** for now — on Android, `start_preview/2` and
`start_frame_stream/2` return successfully and track state, but nothing binds
a CameraX `ImageAnalysis`/`Preview` use case to that state, so no frame is
ever delivered and the preview view stays blank. No error is raised; see
[Limits](#limits) for why and what's blocking it.

## Installation

```elixir
# mix.exs
{:mob_camera, "~> 0.1"}

# mob.exs
config :mob, :plugins, [:mob_camera]
```

The plugin manifest merges `NSCameraUsageDescription` (iOS) and `CAMERA` /
`RECORD_AUDIO` (Android) into the host app at build time, and registers the
`:camera` permission capability — request it via
`Mob.Permissions.request(socket, :camera)` before capturing. (`:microphone`,
needed for video, stays in core.)

## Usage

```elixir
socket = MobCamera.capture_photo(socket, quality: :high)
socket = MobCamera.capture_video(socket, max_duration: 60)

def handle_info({:camera, :photo, %{path: path, width: w, height: h}}, socket), do: ...
def handle_info({:camera, :video, %{path: path, duration: seconds}}, socket), do: ...
def handle_info({:camera, :cancelled}, socket), do: ...
```

`path` is a local temp file — copy it elsewhere before the next capture.

### Headless still: `snap/1`

`snap/1` takes a photo with no preview and no shutter — for code (an agent, a
timer, a sensor trigger) that wants to see what the camera sees. Call it from
any process; the result is sent to that process:

```elixir
:ok = MobCamera.snap(facing: :back, max_size: 1600, quality: 85, flash: :off)

receive do
  {:camera, :snapped, %{path: path, width: w, height: h, facing: :back}} -> ...
  {:camera, :snap_error, reason} -> ...  # :no_camera | :permission | :busy | :background | "platform error"
end
```

The native side opens the camera, waits for exposure/focus/white balance to
settle (so the frame isn't black), shoots, releases the camera and writes an
**upright** JPEG (orientation applied to the pixels, EXIF orientation 1) to
the app's cache/temp dir. `max_size` caps the longest side (`nil` = full
sensor resolution). It never prompts for permission: request `:camera` first,
or you get `{:camera, :snap_error, :permission}`. Exactly one message arrives
per `:ok`; both platforms give up after 10 s (`:busy`/`:background` when
that's why, else an error string). Bad options return
`{:error, {:invalid_option, key, value}}` / `{:error, {:unknown_option, key}}`
and nothing is sent.

- **Android**: CameraX `ImageCapture` plus a small frame-dropping
  `ImageAnalysis` stream for 3A metering (no `Preview`) on its own
  `LifecycleOwner`, so the activity's lifecycle is untouched; core's
  `Mob.UI.camera_preview/1` view, if running, pauses while the snap holds the
  camera and resumes after. Upright by gravity (`OrientationEventListener`),
  falling back to the display rotation when the phone lies flat.
  `:background` when no activity is started (Android refuses the camera to
  background apps). `max_size: nil` decodes the full-size photo in memory.
- **iOS**: a private `AVCaptureSession` + `AVCapturePhotoOutput` (no preview
  layer), upright by gravity (`AVCaptureDeviceRotationCoordinator`). `:busy`
  while the shared `start_preview/2` / `start_frame_stream/2` session runs —
  it keeps running after `stop_frame_stream/1` until `stop_preview/1` — or a
  `capture_photo/2` / `capture_video/2` picker is open. `max_size: nil` uses
  the largest photo size the format supports (up to 48 MP). The simulator
  has no camera: `:no_camera`.

For real-time work (object detection, AR, custom filters), stream frames
(**iOS only** — see [Platform support](#platform-support)):

```elixir
socket = MobCamera.start_frame_stream(socket, width: 640, height: 640, format: :rgb_f32)

def handle_info({:camera, :frame, %{bytes: bin, width: w, height: h,
                                    format: :rgb_f32, timestamp_ms: _t,
                                    dropped: _n}}, socket) do
  # :rgb_f32 is Nx-ready: Nx.from_binary(bin, :f32) |> Nx.reshape({1, h, w, 3})
end
```

Resize + format conversion happen natively, and late frames are dropped
natively, so the BEAM mailbox stays bounded. Other options: `format: :bgra_u8`,
`facing: :front`, `throttle_ms:`. Stop with `MobCamera.stop_frame_stream/1`.

Live preview pairs a session from this plugin with a view component from core
(**iOS only** — see [Platform support](#platform-support)):

```elixir
socket = MobCamera.start_preview(socket, facing: :back)
# in render/1:
{Mob.UI.camera_preview(facing: :back)}
```

### Live H264 video stream

`start_video_stream/1` encodes the camera in hardware and sends the calling
process one H264 access unit per frame — what a WebRTC sender
(`MobWebrtc.send_h264/4`) takes:

```elixir
:ok = MobCamera.start_video_stream(facing: :front, width: 480, height: 640,
                                   fps: 24, bitrate: 800_000, keyframe_interval: 2)

def handle_info({:camera, :video_frame, %{bytes: annex_b, keyframe: kf?, width: 480,
                                          height: 640, timestamp_ms: t}}, socket), do: ...
def handle_info({:camera, :video_error, reason}, socket), do: ...  # e.g. {:encoder, detail}

:ok = MobCamera.set_video_facing(:back)     # no restart; the next frame is a keyframe
:ok = MobCamera.request_keyframe()          # e.g. on an RTCP PLI
:ok = MobCamera.set_video_bitrate(500_000)  # e.g. from congestion feedback
MobCamera.video_stats()  # %{running, facing, width, height, frames_encoded, keyframes,
                         #   bytes, fps_measured, dropped}
:ok = MobCamera.stop_video_stream()         # no frame follows
```

- `bytes` is one Annex-B access unit (start codes); every keyframe carries its
  SPS and PPS in-band. Constrained Baseline, no B-frames, 4:2:0, real-time
  encoder mode: decodable by browsers and `MobWebrtc.VideoView`.
- Frames are rotated upright to the portrait `width` × `height` (camera
  image center-cropped to that aspect) and never mirrored.
- Limits, checked before anything reaches the camera and honoured on both
  platforms without clamping: `width`/`height` even, `16..1920`; `fps`
  `1..30`; `bitrate` `50_000..20_000_000` (also for `set_video_bitrate/1`);
  `keyframe_interval` whole seconds `1..60`.
- `start_video_stream/1` answers `{:error, reason}` for bad options
  (`{:invalid_option, key, value}` / `{:unknown_option, key}`),
  `:permission_denied` (request `:camera` first), `:no_camera`,
  `:already_running`, `{:unsupported, _}` (below), `{:encoder, detail}`, and
  on iOS `:busy` when the shared session can't take another video output.
- Android only: `start_video_stream/1` answers `{:error, :stopping}` while a
  previous stream is still tearing down; `stop_video_stream/0` answers
  `{:error, :stopping}` when its teardown outlasts 5 s (no frame follows
  either way); `set_video_facing/1` returns once the new camera's first frame
  (a keyframe) is delivered, or `{:error, :timeout}` after 3 s, and answers
  `{:error, :switching}` at once while another switch is pending; and
  `{:camera, :video_error, :host_destroyed}` arrives when the host activity is
  destroyed (the stream is torn down first).
- No microphone: the stream is video only.
- Android: CameraX `Preview` → a GL pass into the MediaCodec encoder (and
  into each `MobCamera.PreviewView`), API 23+.
- In the background the stream pauses; it is not stopped, and no foreground
  service keeps the camera. Android: while the host activity is stopped the
  camera is closed and no frame is sent; the encoder and the stream stay
  (`video_stats/0` says `running: true`, `fps_measured` falls to 0), and when
  the activity starts again the camera reopens and the first frame is a
  keyframe. iOS: the system interrupts the `AVCaptureSession` while the app is
  in the background (no camera for background apps), so no frame is sent;
  when the interruption ends the session resumes, and if VideoToolbox
  invalidated the encoder meanwhile it is rebuilt, starting with a keyframe.
- `{:error, {:unsupported, :size | :fps | :bitrate}}`: an accepted value
  this device can't do (Android: the encoder refuses the size, size + fps or
  bitrate, or the camera can't reach the fps; iOS: the camera can't reach the
  fps). `set_video_facing/1` gives `{:unsupported, :fps}` when the other
  camera can't, and stays on the current one.

The self-view is a native view showing the stream's camera, aspect-fill,
mirrored for the front camera:

```elixir
# in render/1:
{MobCamera.preview_view(id: :self_view, width: 108, height: 156)}
# or, in ~MOB: <NativeView module={MobCamera.PreviewView} id={:self_view} width={108} height={156} />
```

(`<CameraPreview>` in `~MOB` is core's `Mob.UI.camera_preview/1`.) iOS: an
`AVCaptureVideoPreviewLayer` on the shared session; it is black while no
session runs. On iOS the stream shares the `start_preview/2` session: it sets
that session's preset to about the encoded size while it runs, a running
stream keeps the camera through `stop_preview/1`, and stopping the stream
releases the camera unless a preview or frame stream still uses it. One
session has one camera: `start_preview/2` or `start_frame_stream/2` with the
other facing switches the running stream's camera too, as
`set_video_facing/1` would (upright, unmirrored, a keyframe, `video_stats/0`
reports the new facing) — except that a camera that can't reach the stream's
fps is kept at its own rate instead of refused.

Android: the preview's `SurfaceView` is a media overlay
(`setZOrderMediaOverlay(true)`), so a picture-in-picture self-view shows over
a full-screen `MobWebrtc.VideoView`, and UI drawn over it still shows.

## Host app requirements

Photo/video capture saves through a FileProvider: `AndroidManifest.xml` must
declare an `androidx.core.content.FileProvider` `<provider>` with
`res/xml/file_provider_paths.xml`. mob_new-generated apps include it;
hand-rolled hosts must add it or capture returns `:cancelled`.

## Limits

- **Android live preview and frame streaming are not implemented — only
  state tracking is.** `camera_start_preview`/`camera_start_frame_stream` in
  `MobCameraBridge.kt` set fields and bump a revision counter; nothing binds
  a CameraX `Preview`/`ImageAnalysis` use case to the capture session, so
  `deliverFrame` (which would forward pixel data to the BEAM) is never
  called. `start_preview/2` and `start_frame_stream/2` both return
  successfully — there is no error, the calls just have no effect on
  Android. Capture (`capture_photo/2`, `capture_video/2`) is unaffected and
  fully implemented on both platforms.
- The preview *view* node (`Mob.UI.camera_preview/1`) stays in mob core for
  now — this plugin owns the session (`start_preview/2` / `stop_preview/1`).
  Moving that view here, and wiring the Android CameraX binding above, are
  separate from `MobCamera.PreviewView`, which shows the video stream's camera.
- Frame size is capped at ~4 MP; mismatched aspect ratios are center-cropped
  on the long axis before scaling. `width: nil, height: nil` (both) delivers
  the camera's native resolution uncropped and unscaled (upright portrait).
  (iOS only — see above.)

## Self-test

`MobCamera.SelfTest` proves the native side is linked and initialised without opening the camera: run `mix mob.selftest` from a host app that depends on mob_camera (mob_dev >= 0.7.17), while no preview is running (on iOS, no frame stream either).

## Development

Clone, then run once:

```bash
mix setup
```

That fetches deps and activates the repo's git hooks (`.githooks/pre-push`):
`mix format --check`, `mix credo --strict` (incl. ExSlop), and `mix compile --warnings-as-errors` run on every push, plus the full test
suite when `mix.exs` changes — the same gate CI enforces before publishing.

## License

MIT
