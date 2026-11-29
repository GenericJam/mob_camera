%{
  name: :mob_camera,
  mob_version: "~> 0.9",
  plugin_spec_version: 1,
  # On-device proof for `mix mob.selftest` / mob_ci: camera_stop_preview/0
  # through the NIF, no camera session opened (see Mob.Plugin.SelfTest).
  selftest: MobCamera.SelfTest,
  description:
    "Native camera capture, live preview, and frame streaming — extracted from mob core in Wave 2",
  # A sample screen the host can navigate to by route (auto-listed by a home
  # that enumerates Mob.Plugins.screens/0). Pure-Elixir + hot-pushable; drop it
  # and this entry in a real app that builds its own UI.
  screens: [
    %{module: MobCamera.DemoScreen, default_route: "/mob_camera/demo"}
  ],
  nifs: [
    # iOS: Objective-C NIF — UIImagePickerController capture, a shared
    # AVCaptureSession for preview + frame streaming (vImage resize/convert)
    # + the VideoToolbox H264 video stream, the MobCamera.PreviewView UIView,
    # and the :camera permission flow. lang: :objc -> compiled as ObjC
    # (-fobjc-arc); platform: :ios so it isn't pulled into the Android build.
    %{module: :mob_camera_nif, native_dir: "priv/native/ios", lang: :objc, platform: :ios},
    # Android: zig NIF bridging to CameraX via the Kotlin MobCameraBridge.
    %{module: :mob_camera_nif, native_dir: "priv/native/jni", lang: :zig, platform: :android}
  ],
  # MobCamera.PreviewView: the self-view of the camera the video stream uses.
  # Core's Mob.UI.camera_preview (`<CameraPreview>` in ~MOB) stays in mob core
  # and still displays this plugin's shared session on iOS via the
  # `extern g_preview_session` (see EXTRACTION.md); this view is the plugin's
  # own, placed with MobCamera.preview_view/1 / Mob.UI.native_view.
  ui_components: [
    %{
      tag: "CameraPreview",
      atom: :camera_preview_view,
      props: [:id, :width, :height],
      # Registry key = Elixir module name, dots → underscores (the
      # Mob.Component convention). Android: the factory opts into mob_dev's
      # generated registration, qualified with the bridge package.
      ios: %{view_module: "MobCamera_PreviewView", swift_struct: "MobCameraPreviewNativeView"},
      android: %{composable: "MobCamera_PreviewView", factory: "MobCameraPreviewView"}
    }
  ],
  permissions: [
    # iOS handler self-registered at NIF load (mob_camera_request_permission ->
    # AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo); Android mapping
    # via MobCameraBridge implementing MobPermissionProvider. NOTE: :microphone
    # stays in CORE (audio recording needs it); this plugin only owns :camera.
    %{capability: :camera, ios: %{handler: "mob_camera_request_permission"}}
  ],
  android: %{
    bridge_kt: ["priv/native/android/MobCameraBridge.kt", "priv/native/android/MobCameraVideo.kt"],
    bridge_class: "io.mob.camera.MobCameraBridge",
    permissions: [
      "android.permission.CAMERA",
      # Video recording. Microphone permission is also declared by mob_audio /
      # core; set-unioned, so declaring it here too is harmless.
      "android.permission.RECORD_AUDIO"
    ],
    # Frame streaming (ImageAnalysis). Capture (TakePicture/CaptureVideo) ships
    # with the SDK. These are also used by the in-core QR scanner today — gradle
    # de-dups, so both can declare them until mob_scanner is extracted.
    gradle_deps: [
      # 1.4.2 (not the newer 1.6.1): 16 KB page-aligned
      # libimage_processing_util_jni.so, fixed starting at CameraX 1.4.0 (see
      # mob/issues.md #6) — 1.3.4 predates the fix. Deliberately NOT bumped to
      # the current-stable 1.6.x line: 1.6.1 requires compileSdk 36 + AGP
      # 8.9.1+ (device-build-verified failure against this toolchain's
      # compileSdk 34 / AGP 8.2.0); 1.4.2 needs neither.
      "androidx.camera:camera-camera2:1.4.2",
      "androidx.camera:camera-lifecycle:1.4.2",
      "androidx.camera:camera-view:1.4.2"
    ]
    # The capture FileProvider + <uses-feature camera> are AndroidManifest
    # fragments the plugin manifest can't yet contribute (Stage-2 decision,
    # tracked in EXTRACTION.md). Declared in :host_requirements below so every
    # native build reminds the host author; mob_new-generated apps already
    # carry the FileProvider in their template.
  },
  ios: %{
    frameworks: ["AVFoundation", "Photos", "MobileCoreServices", "VideoToolbox", "CoreMedia", "CoreVideo"],
    swift_files: ["priv/native/ios/MobCameraPreviewNativeView.swift"],
    plist_keys: %{
      "NSCameraUsageDescription" => "The camera is used for capture and preview."
      # NSMicrophoneUsageDescription stays in core (audio); video capture relies
      # on it but core/mob_audio declares it.
    }
  },
  # Manual host-app steps the build can't automate; printed as a warning on
  # every `mix mob.deploy --native` of the host. mob_new-generated apps already
  # satisfy this via their template AndroidManifest.
  host_requirements: [
    "Photo/video capture saves through a FileProvider: AndroidManifest.xml must " <>
      ~s(declare <provider android:name="androidx.core.content.FileProvider" ...> ) <>
      "with res/xml/file_provider_paths.xml (mob_new-generated apps include it; " <>
      "hand-rolled hosts must add it or capture returns cancelled)."
  ]
}
