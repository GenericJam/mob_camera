defmodule MobCameraTest do
  use ExUnit.Case, async: true

  alias MobDev.Plugin.{Manifest, Validator}

  @plugin_dir Path.expand("..", __DIR__)

  describe "plugin manifest" do
    setup do
      {:ok, manifest} = Manifest.load(@plugin_dir)
      %{manifest: manifest}
    end

    test "loads and validates clean (round-trips)", %{manifest: m} do
      assert {:ok, ^m} = Manifest.validate(m)
    end

    test "classifies as tier 3 (NIF + a demo screen)", %{manifest: m} do
      # The capability NIF alone is tier 1; the bundled demo screen (a tier-3
      # :screens section) lifts it to 3. tier/1 reports the highest section.
      assert Manifest.tier(m) == 3
    end

    test "passes the full pre-publish validator (paths, NIF modules, permissions)",
         %{manifest: m} do
      assert %{errors: []} = Validator.validate_plugin(m, @plugin_dir)
    end

    test "declares the cross-platform NIF pattern: one module, both platforms",
         %{manifest: m} do
      assert [ios, android] = m.nifs
      assert ios.module == :mob_camera_nif and ios.platform == :ios and ios.lang == :objc
      assert android.module == :mob_camera_nif and android.platform == :android
      assert android.lang == :zig
    end

    test "owns :camera but NOT :microphone (mic stays in core for audio)", %{manifest: m} do
      assert [%{capability: :camera}] = m.permissions
      refute Enum.any?(m.permissions, &(&1.capability == :microphone))
    end

    test "declares the FileProvider host requirement for non-template hosts",
         %{manifest: m} do
      assert [req] = m.host_requirements
      assert req =~ "FileProvider"
    end

    test "every native source dir + Kotlin bridge the manifest references exists",
         %{manifest: m} do
      for %{native_dir: dir} <- m.nifs do
        assert File.dir?(Path.join(@plugin_dir, dir)), "missing #{dir}"
      end

      for kt <- List.wrap(m.android.bridge_kt) do
        assert File.exists?(Path.join(@plugin_dir, kt)), "missing #{kt}"
      end
    end

    test "ships MobCamera.PreviewView as a native view on both platforms", %{manifest: m} do
      assert [view] = m.ui_components
      assert view.tag == "CameraPreview"
      assert view.props == [:id, :width, :height]
      # Registry key = the Mob.Component module name, dots → underscores.
      assert view.ios.view_module == "MobCamera_PreviewView"
      assert view.android.composable == "MobCamera_PreviewView"
      assert Code.ensure_loaded?(MobCamera.PreviewView)

      # The bootstrap instantiates the Swift struct by name; the struct reaches
      # the ObjC view by class name and selector, which the compiler can't check.
      assert [swift] = m.ios.swift_files
      swift_src = File.read!(Path.join(@plugin_dir, swift))
      assert swift_src =~ "public struct #{view.ios.swift_struct}: View"
      assert swift_src =~ "public init(props: [String: Any])"
      [_, class] = Regex.run(~r/NSClassFromString\("(\w+)"\)/, swift_src)
      [_, selector] = Regex.run(~r/NSSelectorFromString\("(\w+)"\)/, swift_src)

      objc_src = File.read!(Path.join(@plugin_dir, "priv/native/ios/mob_camera_nif.m"))
      assert objc_src =~ "@implementation #{class}"
      assert objc_src =~ "+ (instancetype)#{selector} {"
    end

    test "links the frameworks the iOS video stream uses", %{manifest: m} do
      for framework <- ~w(AVFoundation VideoToolbox CoreMedia CoreVideo) do
        assert framework in m.ios.frameworks
      end
    end
  end

  defp bridge_kt(m), do: m.android.bridge_kt |> List.wrap() |> hd()

  describe "android capture threading (regression)" do
    # The camera NIF callback arrives on a BEAM scheduler thread, but
    # ActivityResultRegistry.register() + launcher.launch() MUST run on the Android
    # main thread — off-thread they throw IllegalStateException / wedge the UI toolkit,
    # and the host app appears to hang on "Take Photo" (seen in GenericJam/sloppy_joe).
    # launchCapture must hop to the UI thread for BOTH the registration and the launch.
    # Source-level because JNI threading isn't exercisable from mix test (see AGENTS.md).
    setup do
      {:ok, m} = Manifest.load(@plugin_dir)
      %{src: File.read!(Path.join(@plugin_dir, bridge_kt(m)))}
    end

    test "registers + launches the ActivityResult inside runOnUiThread", %{src: src} do
      assert src =~ "runOnUiThread", "camera capture must hop to the Android main thread"

      # Everything after the hop: both the register and the launch must live inside it.
      [_before, after_hop] = String.split(src, "runOnUiThread", parts: 2)

      assert after_hop =~ "activityResultRegistry.register",
             "register() must run inside runOnUiThread"

      assert after_hop =~ "launcher.launch",
             "launch() must run inside runOnUiThread"
    end
  end

  describe "iOS stop_preview teardown (MOB-67 regression)" do
    # stop_preview used to nil only g_preview_session, and to do it on the main
    # queue while mob_camera_ensure_session mutates g_camera_input/g_camera_facing/
    # g_frame_output/g_frame_delegate on the serial mob_camera_queue(). That left
    # a stale, non-nil g_camera_input pointing at the discarded session's input:
    # the next ensure_session's fast path (`g_camera_input && facing matches`)
    # returned YES without ever adding an input to the NEW session — a silent
    # black preview. Source-level because AVCaptureSession state isn't
    # exercisable from `mix test` (see AGENTS.md).
    setup do
      %{src: File.read!(Path.join(@plugin_dir, "priv/native/ios/mob_camera_nif.m"))}
    end

    defp c_body(src, signature) do
      [_, body] = Regex.run(~r/#{Regex.escape(signature)} \{(.*?)\n\}/s, src)
      body
    end

    defp stop_preview_body(src) do
      c_body(
        src,
        "nif_camera_stop_preview(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])"
      )
    end

    test "teardown runs on mob_camera_queue(), not the main queue", %{src: src} do
      body = stop_preview_body(src)

      assert body =~ "dispatch_async(mob_camera_queue()",
             "stop_preview must serialize its teardown on the same queue " <>
               "mob_camera_ensure_session mutates the session globals on"

      refute String.trim(body) =~ ~r/^dispatch_async\(dispatch_get_main_queue\(\)/,
             "teardown must not mutate the session globals directly on the main queue"

      assert body =~ "mob_camera_drop_session();"
    end

    test "nils every session-identity global, not just g_preview_session", %{src: src} do
      body = c_body(src, "static void mob_camera_drop_session(void)")

      for global <-
            ~w(g_preview_session g_camera_input g_camera_facing g_frame_output g_frame_delegate) do
        assert body =~ "#{global} = nil;",
               "#{global} must be nilled when the session is dropped, or the next " <>
                 "ensure_session's fast path matches stale state and silently skips " <>
                 "adding an input to the new session"
      end

      # The video stream's output lives on the session: it goes first.
      assert body =~ ~r/^\s*mob_video_teardown\(\);/
    end
  end

  describe "iOS video stream follows every shared-input swap (review P2 regression)" do
    # start_preview / start_frame_stream with another facing swap the shared
    # session's camera input under a running video stream. The swap remakes
    # the video output's connection (rotation, mirroring) and changes the
    # device (frame rate), so the stream must be reconfigured wherever the
    # input changes — in mob_camera_ensure_session, which every swap goes
    # through — not only in set_video_facing. Source-level: AVCaptureSession
    # isn't exercisable from `mix test`.
    setup do
      %{src: File.read!(Path.join(@plugin_dir, "priv/native/ios/mob_camera_nif.m"))}
    end

    test "ensure_session reconfigures the stream after an input change", %{src: src} do
      body = c_body(src, "static BOOL mob_camera_ensure_session(NSString *facing)")
      assert body =~ "mob_video_input_changed();"

      [_, after_commit] = String.split(body, "commitConfiguration];", parts: 2)
      assert after_commit =~ "mob_video_input_changed();"
    end

    test "the reconfiguration re-orients, restores fps, updates facing, forces a keyframe",
         %{src: src} do
      body = c_body(src, "static void mob_video_input_changed(void)")

      for call <- [
            "mob_video_orient();",
            "mob_video_set_device_fps(g_enc_fps);",
            "g_video_facing =",
            "atomic_store(&g_force_keyframe, true);",
            "mob_camera_publish_session();"
          ] do
        assert body =~ call, "mob_video_input_changed must do #{call}"
      end
    end

    test "no other code swaps the shared session's input", %{src: src} do
      assert [_one] = Regex.scan(~r/\[g_preview_session addInput:input\]/, src)
      assert [_one] = Regex.scan(~r/\[g_preview_session removeInput:/, src)
    end
  end

  describe "iOS NIF compiles warning-free against the iPhoneOS SDK (MOB-294 regression)" do
    # The NIF used AVCaptureConnection's videoOrientation APIs, deprecated in
    # iOS 17 — the deployment target mob_dev builds plugins for. Every host
    # device build printed two deprecation warnings, and zig echoed the whole
    # objc compile under a `failed command:` header on otherwise-green builds.
    # This compiles the real source the way the plugin build does (arm64, iOS
    # 17 floor, ARC, modules) so a new deprecated or otherwise-warning API
    # surfaces here instead of in every consumer's build log.
    # Only a Mac with Xcode's iPhoneOS SDK can run this; anywhere else it is
    # skipped with the reason, never a spurious :enoent / compile failure.
    @iphoneos_sdk_missing (cond do
                             :os.type() != {:unix, :darwin} ->
                               "not macOS — no iPhoneOS SDK"

                             is_nil(System.find_executable("xcrun")) ->
                               "xcrun not on PATH — install Xcode"

                             match?(
                               {_, 0},
                               System.cmd("xcrun", ["-sdk", "iphoneos", "--show-sdk-path"],
                                 stderr_to_stdout: true
                               )
                             ) ->
                               nil

                             true ->
                               "iPhoneOS SDK not installed (xcrun -sdk iphoneos --show-sdk-path failed)"
                           end)

    @tag :macos_only
    if @iphoneos_sdk_missing, do: @tag(skip: @iphoneos_sdk_missing)
    # Exercises the shipped native source through the iPhoneOS toolchain, not
    # Elixir app code — VacuousTest can't see that.
    # credo:disable-for-next-line Jump.CredoChecks.VacuousTest
    test "syntax-checks with zero warnings at the iOS 17 deployment target" do
      erts_include =
        Path.join([
          to_string(:code.root_dir()),
          "erts-#{:erlang.system_info(:version)}",
          "include"
        ])

      {out, status} =
        System.cmd(
          "xcrun",
          [
            "-sdk",
            "iphoneos",
            "clang",
            "-arch",
            "arm64",
            "-miphoneos-version-min=17.0",
            "-fobjc-arc",
            "-fmodules",
            "-fsyntax-only",
            "-I",
            erts_include,
            Path.join(@plugin_dir, "priv/native/ios/mob_camera_nif.m")
          ],
          stderr_to_stdout: true
        )

      assert status == 0, "mob_camera_nif.m failed to compile:\n#{out}"
      refute out =~ "warning:", "mob_camera_nif.m compiled with warnings:\n#{out}"
    end
  end

  describe "NIF stub agreement" do
    # Guards the .erl stub / manifest, not app code — VacuousTest can't see that.
    # credo:disable-for-next-line Jump.CredoChecks.VacuousTest
    test "the manifest NIF module is the shipped .erl stub and loads on the host" do
      assert Code.ensure_loaded?(:mob_camera_nif)
    end

    # Guards the .erl stub / manifest, not app code — VacuousTest can't see that.
    # credo:disable-for-next-line Jump.CredoChecks.VacuousTest
    test "every NIF the public API calls is exported by the stub at the right arity" do
      exports = :mob_camera_nif.module_info(:exports)

      for fa <- [
            camera_capture_photo: 1,
            camera_capture_video: 1,
            camera_start_preview: 1,
            camera_stop_preview: 0,
            camera_start_frame_stream: 1,
            camera_stop_frame_stream: 0,
            camera_snap: 1,
            camera_start_video_stream: 1,
            camera_set_video_facing: 1,
            camera_request_keyframe: 0,
            camera_set_video_bitrate: 1,
            camera_stop_video_stream: 0,
            camera_video_stats: 0
          ] do
        assert fa in exports, "#{inspect(fa)} missing from mob_camera_nif exports"
      end
    end

    # Guards the .erl stub / manifest, not app code — VacuousTest can't see that.
    # credo:disable-for-next-line Jump.CredoChecks.VacuousTest
    test "host (no native linked) falls back to nif_not_loaded, not a load crash" do
      assert_raise ErlangError, ~r/nif_not_loaded/, fn ->
        :mob_camera_nif.camera_stop_preview()
      end
    end
  end

  describe "frame_stream_opts/1" do
    test "defaults are YOLO-friendly 640x640 rgb_f32 back camera, unthrottled" do
      assert MobCamera.frame_stream_opts([]) == %{
               "width" => 640,
               "height" => 640,
               "format" => "rgb_f32",
               "facing" => "back",
               "throttle_ms" => 0
             }
    end

    test "every option overrides its default and serialises to strings/ints" do
      opts = [width: 320, height: 240, format: :bgra_u8, facing: :front, throttle_ms: 100]

      assert MobCamera.frame_stream_opts(opts) == %{
               "width" => 320,
               "height" => 240,
               "format" => "bgra_u8",
               "facing" => "front",
               "throttle_ms" => 100
             }
    end

    test "the opts map round-trips through :json (what the NIF actually receives)" do
      decoded =
        MobCamera.frame_stream_opts([])
        |> :json.encode()
        |> IO.iodata_to_binary()
        |> :json.decode()

      assert decoded["format"] == "rgb_f32"
      assert decoded["width"] == 640
    end

    # MOB-308: `:json` encodes the Elixir atom `nil` as the STRING "nil", which
    # the iOS NIF read as 0 → every frame arrived 0×0 with empty bytes. Native
    # resolution must reach the NIF as a real JSON null.
    test "width: nil, height: nil (native resolution) reaches the NIF as JSON null" do
      json =
        MobCamera.frame_stream_opts(width: nil, height: nil)
        |> :json.encode()
        |> IO.iodata_to_binary()

      refute json =~ ~s("nil")
      assert %{"width" => :null, "height" => :null} = :json.decode(json)
    end

    test "nil for only one of :width / :height raises instead of guessing" do
      for opts <- [
            [width: nil],
            [height: nil],
            [width: nil, height: 480],
            [width: 320, height: nil]
          ] do
        assert_raise ArgumentError, ~r/both :width and :height/, fn ->
          MobCamera.frame_stream_opts(opts)
        end
      end
    end
  end

  describe "snap_opts/1" do
    test "defaults: back camera, no flash, 1600 px longest side, quality 85" do
      assert MobCamera.snap_opts([]) ==
               {:ok, %{"facing" => "back", "flash" => "off", "max_size" => 1600, "quality" => 85}}
    end

    test "every option overrides its default; boundaries are accepted" do
      assert MobCamera.snap_opts(facing: :front, flash: :auto, max_size: 1, quality: 100) ==
               {:ok, %{"facing" => "front", "flash" => "auto", "max_size" => 1, "quality" => 100}}

      assert {:ok, %{"flash" => "on", "quality" => 1}} =
               MobCamera.snap_opts(flash: :on, quality: 1)
    end

    test "max_size: nil (full sensor resolution) reaches the NIF as JSON null, not \"nil\"" do
      {:ok, opts} = MobCamera.snap_opts(max_size: nil)
      json = opts |> :json.encode() |> IO.iodata_to_binary()

      refute json =~ ~s("nil")
      assert %{"max_size" => :null} = :json.decode(json)
    end

    test "out-of-range or mistyped values are rejected with the offending key and value" do
      for {key, value} <- [
            facing: :left,
            facing: "back",
            flash: true,
            max_size: 0,
            max_size: -5,
            max_size: 1600.0,
            quality: 0,
            quality: 101,
            quality: 85.5
          ] do
        assert MobCamera.snap_opts([{key, value}]) == {:error, {:invalid_option, key, value}}
      end
    end

    test "unknown options are rejected rather than silently ignored" do
      assert MobCamera.snap_opts(zoom: 2) == {:error, {:unknown_option, :zoom}}
      assert MobCamera.snap_opts([:facing]) == {:error, {:unknown_option, :facing}}
    end
  end

  describe "snap/1" do
    # On the host the NIF stub raises nif_not_loaded, so an error tuple here
    # proves invalid options are refused before anything reaches the camera.
    test "invalid options return an error without calling the NIF" do
      assert MobCamera.snap(quality: 0) == {:error, {:invalid_option, :quality, 0}}
      assert MobCamera.snap(lens: :wide) == {:error, {:unknown_option, :lens}}
    end

    test "valid options are handed to the NIF" do
      assert_raise ErlangError, ~r/nif_not_loaded/, fn -> MobCamera.snap(facing: :front) end
    end
  end

  describe "public API surface (extraction parity with old Mob.Camera)" do
    test "exports the full extracted surface" do
      exports = MobCamera.__info__(:functions)

      for fa <- [
            capture_photo: 2,
            capture_video: 2,
            start_preview: 2,
            stop_preview: 1,
            start_frame_stream: 2,
            stop_frame_stream: 1,
            frame_stream_opts: 1,
            snap: 0,
            snap: 1,
            snap_opts: 1,
            start_video_stream: 0,
            start_video_stream: 1,
            video_stream_opts: 1,
            set_video_facing: 1,
            request_keyframe: 0,
            set_video_bitrate: 1,
            stop_video_stream: 0,
            video_stats: 0,
            preview_view: 1
          ] do
        assert fa in exports, "#{inspect(fa)} missing from MobCamera"
      end
    end
  end

  # ── nativeDeliverCameraFrame JNI-contract helpers (module scope) ──────────
  # Kotlin: `Long`/`ByteArray`/`Int`/`String` ⇄ zig JNI: `JLong`/`JByteArray`/`JInt`/`JString`.
  @kt_to_zig %{
    "Long" => "JLong",
    "ByteArray" => "JByteArray",
    "Int" => "JInt",
    "String" => "JString",
    "Double" => "JDouble",
    "Boolean" => "JBoolean"
  }

  # each param is `name: Type,` — capture the Type (allow a `jni.`/`*` prefix in zig).
  defp param_types(block) do
    ~r/\w+\s*:\s*\*?(?:jni\.)?([A-Za-z]\w*)/
    |> Regex.scan(block)
    |> Enum.map(fn [_, t] -> t end)
  end

  defp zig_frame_params(zig) do
    [_, block] =
      Regex.run(
        ~r/export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverCameraFrame\((.*?)\)\s*callconv/s,
        zig
      )

    block
  end

  describe "nativeDeliverCameraFrame JNI contract (MOB-41 regression)" do
    # JNI binds natives by NAME only, so the zig export's parameter list must
    # match the Kotlin `external fun` slot-for-slot (after the JNIEnv*/jclass
    # prefix). MOB-41: the byte[] param was declared as a `[*]const u8, usize`
    # pointer+length PAIR, shifting every later arg by one slot — the format
    # jstring landed in the timestamp slot and was deref'd as a C string →
    # guaranteed SIGSEGV on the first delivered frame. Source-level because the
    # JNI boundary isn't exercisable from `mix test` (see the sibling regressions
    # above and AGENTS.md).
    setup do
      {:ok, m} = Manifest.load(@plugin_dir)

      %{
        kt: File.read!(Path.join(@plugin_dir, bridge_kt(m))),
        zig: File.read!(Path.join(@plugin_dir, "priv/native/jni/mob_camera_nif.zig"))
      }
    end

    test "the zig export matches the Kotlin external fun slot-for-slot", %{kt: kt, zig: zig} do
      [_, kt_block] = Regex.run(~r/external fun nativeDeliverCameraFrame\((.*?)\)/s, kt)
      kt_types = param_types(kt_block)

      # Drop the JNIEnv* + jclass the JVM prepends; the rest must line up 1:1.
      zig_types = zig |> zig_frame_params() |> param_types() |> Enum.drop(2)

      assert length(zig_types) == length(kt_types),
             "arity mismatch: Kotlin declares #{length(kt_types)} params, zig export has " <>
               "#{length(zig_types)} (a JByteArray must be ONE slot, not a ptr+len pair)"

      assert Enum.map(kt_types, &Map.fetch!(@kt_to_zig, &1)) == zig_types
    end

    test "the byte[] param is a single JByteArray, never a raw pointer+length", %{zig: zig} do
      block = zig_frame_params(zig)

      assert block =~ "jni.JByteArray"

      refute block =~ ~r/\[\*\](?:const )?u8/,
             "byte[] must be read via GetByteArrayRegion, not a `[*]const u8` slot"
    end
  end

  defp zig_file_params(zig) do
    [_, block] =
      Regex.run(
        ~r/export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverCameraFile\((.*?)\)\s*callconv/s,
        zig
      )

    block
  end

  describe "nativeDeliverCameraFile JNI contract (MOB-68 regression)" do
    # Same failure class as MOB-41 above, one level over: MOB-68 extended this
    # export with width/height/durationSeconds to fix the missing result-map
    # fields, and JNI's name-only binding means any future edit to either side
    # (Kotlin `external fun` or the zig `export fn`) without the other is a
    # silent slot-shift, not a compile error.
    setup do
      {:ok, m} = Manifest.load(@plugin_dir)

      %{
        kt: File.read!(Path.join(@plugin_dir, bridge_kt(m))),
        zig: File.read!(Path.join(@plugin_dir, "priv/native/jni/mob_camera_nif.zig"))
      }
    end

    test "the zig export matches the Kotlin external fun slot-for-slot", %{kt: kt, zig: zig} do
      [_, kt_block] = Regex.run(~r/external fun nativeDeliverCameraFile\((.*?)\)/s, kt)
      kt_types = param_types(kt_block)

      zig_types = zig |> zig_file_params() |> param_types() |> Enum.drop(2)

      assert length(zig_types) == length(kt_types),
             "arity mismatch: Kotlin declares #{length(kt_types)} params, zig export has " <>
               "#{length(zig_types)} params"

      assert Enum.map(kt_types, &Map.fetch!(@kt_to_zig, &1)) == zig_types
    end
  end

  describe "snap delivery JNI contracts (MOB-386)" do
    # Same name-only JNI binding as the two contracts above: a Kotlin
    # `external fun` and its zig export must agree slot-for-slot.
    setup do
      {:ok, m} = Manifest.load(@plugin_dir)

      %{
        kt: File.read!(Path.join(@plugin_dir, bridge_kt(m))),
        zig: File.read!(Path.join(@plugin_dir, "priv/native/jni/mob_camera_nif.zig"))
      }
    end

    test "nativeDeliverSnapped and nativeDeliverSnapError match their zig exports",
         %{kt: kt, zig: zig} do
      for name <- ~w(nativeDeliverSnapped nativeDeliverSnapError) do
        [_, kt_block] = Regex.run(~r/external fun #{name}\((.*?)\)/s, kt)

        [_, zig_block] =
          Regex.run(
            ~r/export fn Java_io_mob_camera_MobCameraBridge_#{name}\((.*?)\)\s*callconv/s,
            zig
          )

        kt_types = param_types(kt_block)
        zig_types = zig_block |> param_types() |> Enum.drop(2)

        assert Enum.map(kt_types, &Map.fetch!(@kt_to_zig, &1)) == zig_types, name
      end
    end

    test "the zig NIF looks up camera_snap with the Kotlin signature", %{kt: kt, zig: zig} do
      assert kt =~ ~r/fun camera_snap\(\s*pid: Long,\s*optsJson: String,\s*\)/
      assert zig =~ ~s|"camera_snap", "(JLjava/lang/String;)V"|
    end
  end
end
