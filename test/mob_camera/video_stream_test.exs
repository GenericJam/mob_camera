defmodule MobCamera.VideoStreamTest do
  # Not async: the stub NIF goes into the :mob_camera app env, which is global.
  use ExUnit.Case, async: false

  # Reports every call, with the process it ran in, to the test process.
  defmodule RecordingNif do
    def camera_start_video_stream(json), do: record(:start, IO.iodata_to_binary(json), :ok)
    def camera_set_video_facing(facing), do: record(:facing, facing, :ok)
    def camera_request_keyframe, do: record(:keyframe, nil, :ok)
    def camera_set_video_bitrate(bps), do: record(:bitrate, bps, :ok)
    def camera_stop_video_stream, do: record(:stop, nil, :ok)

    def camera_video_stats do
      record(:stats, nil, %{
        running: true,
        facing: :front,
        width: 480,
        height: 640,
        frames_encoded: 480,
        keyframes: 10,
        bytes: 2_000_000,
        fps_measured: 24.0,
        dropped: 0
      })
    end

    defp record(call, arg, answer) do
      send(Application.fetch_env!(:mob_camera, :test_pid), {:nif, call, arg, self()})
      answer
    end
  end

  defmodule RefusingNif do
    def camera_start_video_stream(_json), do: {:error, :permission_denied}
    def camera_set_video_facing(_facing), do: {:error, :not_running}
  end

  # Android's shape: start/facing/stop answer {:pending, ref} and the result
  # arrives later as {:mob_camera_reply, ref, result} to the calling process.
  # A reply for another ref is sent first: the wrapper must not take it.
  defmodule PendingNif do
    def camera_start_video_stream(_json), do: pending({:error, :no_camera})
    def camera_set_video_facing(_facing), do: pending(:ok)
    def camera_stop_video_stream, do: pending(:ok)

    defp pending(result) do
      ref = System.unique_integer([:positive])
      caller = self()

      spawn(fn ->
        send(caller, {:mob_camera_reply, ref + 1, :not_mine})
        Process.sleep(20)
        send(caller, {:mob_camera_reply, ref, result})
      end)

      {:pending, ref}
    end
  end

  setup do
    previous = Application.fetch_env(:mob_camera, :nif)
    Application.put_env(:mob_camera, :nif, RecordingNif)
    Application.put_env(:mob_camera, :test_pid, self())

    on_exit(fn ->
      Application.delete_env(:mob_camera, :test_pid)

      case previous do
        {:ok, nif} -> Application.put_env(:mob_camera, :nif, nif)
        :error -> Application.delete_env(:mob_camera, :nif)
      end
    end)
  end

  @defaults %{
    "facing" => "front",
    "width" => 480,
    "height" => 640,
    "fps" => 24,
    "bitrate" => 800_000,
    "keyframe_interval" => 2
  }

  describe "video_stream_opts/1" do
    test "defaults: front camera, 480x640 portrait, 24 fps, 800 kbit/s, keyframe every 2 s" do
      assert MobCamera.video_stream_opts([]) == {:ok, @defaults}
    end

    test "every option overrides its default; both ends of every range are accepted" do
      opts = [facing: :back, width: 720, height: 1280, fps: 30, bitrate: 2_500_000]

      assert MobCamera.video_stream_opts([{:keyframe_interval, 5} | opts]) ==
               {:ok,
                %{
                  "facing" => "back",
                  "width" => 720,
                  "height" => 1280,
                  "fps" => 30,
                  "bitrate" => 2_500_000,
                  "keyframe_interval" => 5
                }}

      # The limits both platforms honour without clamping (agreed iOS/Android).
      assert {:ok, %{"width" => 16, "height" => 1920, "fps" => 1, "keyframe_interval" => 1}} =
               MobCamera.video_stream_opts(width: 16, height: 1920, fps: 1, keyframe_interval: 1)

      assert {:ok, %{"width" => 1920, "height" => 16, "fps" => 30, "keyframe_interval" => 60}} =
               MobCamera.video_stream_opts(
                 width: 1920,
                 height: 16,
                 fps: 30,
                 keyframe_interval: 60
               )

      assert {:ok, %{"bitrate" => 50_000}} = MobCamera.video_stream_opts(bitrate: 50_000)
      assert {:ok, %{"bitrate" => 20_000_000}} = MobCamera.video_stream_opts(bitrate: 20_000_000)
    end

    test "out-of-range or mistyped values are rejected with the offending key and value" do
      for {key, value} <- [
            facing: :left,
            facing: "front",
            width: 481,
            width: 14,
            width: 1922,
            width: 2160,
            width: 480.0,
            height: 14,
            height: 3840,
            height: nil,
            fps: 0,
            fps: 31,
            fps: 60,
            fps: 24.0,
            bitrate: 49_999,
            bitrate: 20_000_001,
            bitrate: 1,
            bitrate: 8.0e5,
            keyframe_interval: 0,
            keyframe_interval: 61,
            keyframe_interval: 0.5,
            keyframe_interval: 2.0,
            keyframe_interval: :auto
          ] do
        assert MobCamera.video_stream_opts([{key, value}]) ==
                 {:error, {:invalid_option, key, value}}
      end
    end

    test "unknown options are rejected rather than silently ignored" do
      assert MobCamera.video_stream_opts(audio: true) == {:error, {:unknown_option, :audio}}
      assert MobCamera.video_stream_opts([:fps]) == {:error, {:unknown_option, :fps}}
    end
  end

  describe "start_video_stream/1" do
    test "hands the options to the NIF as JSON and answers what the NIF answers" do
      assert MobCamera.start_video_stream(facing: :back, bitrate: 500_000) == :ok
      assert_received {:nif, :start, json, _pid}
      assert :json.decode(json) == %{@defaults | "facing" => "back", "bitrate" => 500_000}

      Application.put_env(:mob_camera, :nif, RefusingNif)
      assert MobCamera.start_video_stream() == {:error, :permission_denied}
    end

    test "invalid options never reach the NIF" do
      assert MobCamera.start_video_stream(fps: 0) == {:error, {:invalid_option, :fps, 0}}
      assert MobCamera.start_video_stream(mic: true) == {:error, {:unknown_option, :mic}}
      refute_received {:nif, _, _, _}
    end

    # The native side sends {:camera, :video_frame, _} to the pid that called
    # camera_start_video_stream/1, so the call must run in the caller's
    # process, not in a server MobCamera would own.
    test "calls the NIF in the calling process, the one frames are sent to" do
      caller = Task.async(fn -> MobCamera.start_video_stream() end)
      assert Task.await(caller) == :ok
      assert_received {:nif, :start, _json, pid}
      assert pid == caller.pid
    end

    test "on the host (no native library) the stub NIF raises nif_not_loaded" do
      Application.delete_env(:mob_camera, :nif)
      assert_raise ErlangError, ~r/nif_not_loaded/, fn -> MobCamera.start_video_stream() end
    end
  end

  describe "controls of the running stream" do
    test "set_video_facing/1 passes the facing atom and the NIF's answer" do
      assert MobCamera.set_video_facing(:back) == :ok
      assert_received {:nif, :facing, :back, _}

      Application.put_env(:mob_camera, :nif, RefusingNif)
      assert MobCamera.set_video_facing(:front) == {:error, :not_running}
    end

    test "set_video_facing/1 refuses anything but :front / :back without the NIF" do
      assert MobCamera.set_video_facing(:left) == {:error, {:invalid_option, :facing, :left}}
      assert MobCamera.set_video_facing("back") == {:error, {:invalid_option, :facing, "back"}}
      refute_received {:nif, _, _, _}
    end

    test "set_video_bitrate/1 passes bits per second within the start limits; else refuses" do
      assert MobCamera.set_video_bitrate(300_000) == :ok
      assert_received {:nif, :bitrate, 300_000, _}
      assert MobCamera.set_video_bitrate(50_000) == :ok
      assert MobCamera.set_video_bitrate(20_000_000) == :ok

      for bad <- [49_999, 20_000_001, 0, -1, 3.0e5, nil] do
        assert MobCamera.set_video_bitrate(bad) == {:error, {:invalid_option, :bitrate, bad}}
        refute_received {:nif, :bitrate, ^bad, _}
      end
    end

    test "request_keyframe/0 and stop_video_stream/0 go to the NIF" do
      assert MobCamera.request_keyframe() == :ok
      assert_received {:nif, :keyframe, nil, _}
      assert MobCamera.stop_video_stream() == :ok
      assert_received {:nif, :stop, nil, _}
    end

    test "video_stats/0 returns the NIF's counters" do
      assert %{running: true, facing: :front, frames_encoded: 480, fps_measured: 24.0} =
               MobCamera.video_stats()

      assert_received {:nif, :stats, nil, _}
    end
  end

  describe "pending native replies (Android)" do
    setup do
      Application.put_env(:mob_camera, :nif, PendingNif)
      :ok
    end

    test "start/facing/stop wait for their own reply and return its result" do
      assert MobCamera.start_video_stream() == {:error, :no_camera}
      assert MobCamera.set_video_facing(:back) == :ok
      assert MobCamera.stop_video_stream() == :ok
    end

    test "replies for other refs stay in the mailbox" do
      assert MobCamera.stop_video_stream() == :ok
      assert_received {:mob_camera_reply, _other, :not_mine}
    end

    test "a direct answer (iOS) passes straight through" do
      Application.put_env(:mob_camera, :nif, RefusingNif)
      assert MobCamera.start_video_stream() == {:error, :permission_denied}
      assert MobCamera.set_video_facing(:front) == {:error, :not_running}
    end
  end

  describe "MobCamera.PreviewView" do
    test "preview_view/1 is a native_view of the component, props kept" do
      assert MobCamera.preview_view(id: :self_view, width: 108, height: 156) == %{
               type: :native_view,
               props: %{module: MobCamera.PreviewView, id: :self_view, width: 108, height: 156},
               children: []
             }
    end

    test "renders only its size, defaulting to 120x160 and keeping it across updates" do
      socket = Mob.Socket.new(MobCamera.PreviewView)

      {:ok, mounted} = MobCamera.PreviewView.mount(%{id: :self_view, width: 108}, socket)
      assert MobCamera.PreviewView.render(mounted.assigns) == %{width: 108, height: 160}

      {:ok, updated} = MobCamera.PreviewView.update(%{height: 156}, mounted)
      assert MobCamera.PreviewView.render(updated.assigns) == %{width: 108, height: 156}
    end
  end
end
