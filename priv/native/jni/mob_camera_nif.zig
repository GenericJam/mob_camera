//! mob_camera_nif — Android camera tier-1/2 ZIG plugin NIF.
//!
//! Extracted from mob-core's `mob_nif.zig`: the 6 camera NIFs + the
//! mob_deliver_camera_frame term builder. The Kotlin side is the plugin-owned
//! bridge class `io.mob.camera.MobCameraBridge` (CameraX: TakePicture /
//! CaptureVideo activity contracts + ImageAnalysis frame stream, ARGB->BGRA
//! repack). Capture/frame results arrive back via the exported deliver thunks.
//!
//! Build path: compiled via `addZigObject` from `-Dplugin_zig_nifs`, reaching
//! mob-core ERTS / JNI bindings through `@import("erts")` / `@import("jni")`.
//! `get_jenv` + `g_jvm` are mob-core exports linked into the same `.so`.
const std = @import("std");
const erts = @import("erts");
const jni = @import("jni");

// mob-core exports (linked into the same .so). NOT duplicated.
extern fn get_jenv(attached: *c_int) ?*jni.JNIEnv;
extern var g_jvm: ?*jni.JavaVM;

// ── Plugin-owned bridge-class method-id cache ────────────────────────────
const CamMethods = struct {
    capture_photo: jni.JMethodID = null,
    capture_video: jni.JMethodID = null,
    start_preview: jni.JMethodID = null,
    stop_preview: jni.JMethodID = null,
    start_frame_stream: jni.JMethodID = null,
    stop_frame_stream: jni.JMethodID = null,
    snap: jni.JMethodID = null,
    start_video_stream: jni.JMethodID = null,
    set_video_facing: jni.JMethodID = null,
    request_keyframe: jni.JMethodID = null,
    set_video_bitrate: jni.JMethodID = null,
    stop_video_stream: jni.JMethodID = null,
    video_stats: jni.JMethodID = null,
};

var g_cam: CamMethods = .{};
var g_cam_cls: jni.JClass = null;

// ── nativeRegister thunk — cache the bridge jclass + method ids ───────────
export fn Java_io_mob_camera_MobCameraBridge_nativeRegister(jenv: *jni.JNIEnv, cls: jni.JClass) callconv(.c) void {
    g_cam_cls = jni.newGlobalRef(jenv, cls);
    if (g_cam_cls == null) return;
    // A failed lookup leaves NoSuchMethodError pending, which would break the
    // next JNI call and throw out of register(); clear it so the method ID
    // stays null and its NIF answers {error, bridge_not_registered} (MOB-424).
    g_cam.capture_photo = jni.getStaticMethodID(jenv, cls, "camera_capture_photo", "(JLjava/lang/String;)V");
    jni.exceptionClear(jenv);
    g_cam.capture_video = jni.getStaticMethodID(jenv, cls, "camera_capture_video", "(JLjava/lang/String;)V");
    jni.exceptionClear(jenv);
    g_cam.start_preview = jni.getStaticMethodID(jenv, cls, "camera_start_preview", "(JLjava/lang/String;)V");
    jni.exceptionClear(jenv);
    g_cam.stop_preview = jni.getStaticMethodID(jenv, cls, "camera_stop_preview", "()V");
    jni.exceptionClear(jenv);
    g_cam.start_frame_stream = jni.getStaticMethodID(jenv, cls, "camera_start_frame_stream", "(JLjava/lang/String;)V");
    jni.exceptionClear(jenv);
    g_cam.stop_frame_stream = jni.getStaticMethodID(jenv, cls, "camera_stop_frame_stream", "()V");
    jni.exceptionClear(jenv);
    g_cam.snap = jni.getStaticMethodID(jenv, cls, "camera_snap", "(JLjava/lang/String;)V");
    jni.exceptionClear(jenv);
    g_cam.start_video_stream = jni.getStaticMethodID(jenv, cls, "camera_start_video_stream", "(JJLjava/lang/String;)V");
    jni.exceptionClear(jenv);
    g_cam.set_video_facing = jni.getStaticMethodID(jenv, cls, "camera_set_video_facing", "(JJLjava/lang/String;)V");
    jni.exceptionClear(jenv);
    g_cam.request_keyframe = jni.getStaticMethodID(jenv, cls, "camera_request_keyframe", "()V");
    jni.exceptionClear(jenv);
    g_cam.set_video_bitrate = jni.getStaticMethodID(jenv, cls, "camera_set_video_bitrate", "(I)Ljava/lang/String;");
    jni.exceptionClear(jenv);
    g_cam.stop_video_stream = jni.getStaticMethodID(jenv, cls, "camera_stop_video_stream", "(JJ)V");
    jni.exceptionClear(jenv);
    g_cam.video_stats = jni.getStaticMethodID(jenv, cls, "camera_video_stats", "()Ljava/lang/String;");
    jni.exceptionClear(jenv);
}

// ── Thread-attach + pid round-trip helpers (mirror mob-core / location) ───
inline fn detachIfAttached(attached: c_int) void {
    if (attached != 0) {
        if (g_jvm) |jvm| jni.detachCurrentThread(jvm);
    }
}

inline fn pidToJlong(pid: erts.ErlNifPid) jni.JLong {
    if (@sizeOf(erts.ERL_NIF_TERM) == @sizeOf(jni.JLong)) {
        return @bitCast(pid.pid);
    }
    return @intCast(pid.pid);
}

inline fn pidFromLong(jpid: jni.JLong) erts.ErlNifPid {
    if (@sizeOf(erts.ERL_NIF_TERM) == @sizeOf(jni.JLong)) {
        return .{ .pid = @bitCast(jpid) };
    }
    const low: u32 = @truncate(@as(u64, @bitCast(jpid)));
    return .{ .pid = low };
}

/// Call `MobCameraBridge.<method>(pid_long, arg)` — async; results land later
/// via the deliver thunks. Returns :ok once the call is handed to the bridge,
/// {error, bridge_not_registered} when the bridge class or method ID is not
/// cached, :error when no JNI env can be attached.
fn callBridgePidStr(env: ?*erts.ErlNifEnv, method: jni.JMethodID, pid: erts.ErlNifPid, arg: ?[*:0]const u8) erts.ERL_NIF_TERM {
    if (g_cam_cls == null or method == null) return bridgeNotRegistered(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jarg: jni.JString = if (arg) |a| jni.newStringUTF(jenv, a) else null;
    jenv.*.CallStaticVoidMethod.?(jenv, g_cam_cls, method, pidToJlong(pid), jarg);
    if (jarg != null) jni.deleteLocalRef(jenv, jarg);
    detachIfAttached(attached);
    return erts.ok(env);
}

/// {error, bridge_not_registered}: nativeRegister never ran (MobPluginBootstrap
/// did not call MobCameraBridge.register()) or a method-ID lookup failed. The
/// MobCamera wrappers log it as a warning; MobCamera.SelfTest turns it into a
/// failure (MOB-418).
fn bridgeNotRegistered(env: ?*erts.ErlNifEnv) erts.ERL_NIF_TERM {
    return erts.makeTuple(env, .{ erts.atom(env, "error"), erts.atom(env, "bridge_not_registered") });
}

/// Call a no-arg static void bridge method.
fn callBridgeVoid(env: ?*erts.ErlNifEnv, method: jni.JMethodID) erts.ERL_NIF_TERM {
    if (g_cam_cls == null or method == null) return bridgeNotRegistered(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, g_cam_cls, method);
    detachIfAttached(attached);
    return erts.ok(env);
}

// ── Inbound delivery — Kotlin's ImageAnalysis callback calls this ─────────
// Builds {:camera, :frame, %{bytes, width, height, format, timestamp_ms, dropped}}.
// JNI binds natives by name only, so this export MUST match the Kotlin
// `external fun nativeDeliverCameraFrame(pid: Long, bytes: ByteArray, width: Int,
// height: Int, format: String, timestampMs: Long, dropped: Long)` slot-for-slot:
// one jbyteArray reference (NOT a pointer+length pair) and one jstring. The array
// is copied out with GetByteArrayRegion and the format read with GetStringUTFChars,
// mirroring the sibling nativeDeliverCameraFile below.
export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverCameraFrame(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    bytes: jni.JByteArray,
    width: jni.JInt,
    height: jni.JInt,
    format: jni.JString,
    timestamp_ms: jni.JLong,
    dropped: jni.JLong,
) callconv(.c) void {
    _ = cls;
    if (bytes == null or format == null) return;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    // Read the format jstring first — before allocating the binary — so an early
    // return can never leak the binary (matches nativeDeliverCameraFile ordering).
    const format_c = jenv.*.GetStringUTFChars.?(jenv, format, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, format, format_c);

    // Copy the Java byte[] out via the typed GetByteArrayRegion (no pin/release).
    const nbytes_j: jni.JInt = jenv.*.GetArrayLength.?(jenv, bytes);
    if (nbytes_j < 0) return;
    const nbytes: usize = @intCast(nbytes_j);
    var pix: erts.ErlNifBinary = undefined;
    if (erts.enif_alloc_binary(nbytes, &pix) == 0) return;
    if (nbytes_j > 0) {
        jenv.*.GetByteArrayRegion.?(jenv, bytes, 0, nbytes_j, @ptrCast(pix.data));
    }

    const keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "bytes"),
        erts.atom(env, "width"),
        erts.atom(env, "height"),
        erts.atom(env, "format"),
        erts.atom(env, "timestamp_ms"),
        erts.atom(env, "dropped"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_binary(env, &pix),
        erts.enif_make_int(env, @intCast(width)),
        erts.enif_make_int(env, @intCast(height)),
        erts.enif_make_atom(env, format_c),
        erts.enif_make_int64(env, timestamp_ms),
        erts.enif_make_int64(env, dropped),
    };
    const map = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "camera"), erts.atom(env, "frame"), map });
    _ = erts.enif_send(null, &pid, env, msg);
}

// Capture result: kind = "photo" | "video". Builds {:camera, :photo, %{path,
// width, height}} or {:camera, :video, %{path, duration}} — width/height/
// duration are computed on the Kotlin side (BitmapFactory bounds / MediaMetadataRetriever)
// and passed through here; the JNI export shape below MUST match
// MobCameraBridge.kt's `external fun nativeDeliverCameraFile` slot-for-slot
// (see MOB-41 for what happens when it doesn't).
export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverCameraFile(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    kind: jni.JString,
    path: jni.JString,
    width: jni.JInt,
    height: jni.JInt,
    duration_seconds: jni.JDouble,
) callconv(.c) void {
    _ = cls;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const kind_c = jenv.*.GetStringUTFChars.?(jenv, kind, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, kind, kind_c);
    const path_c = jenv.*.GetStringUTFChars.?(jenv, path, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, path, path_c);

    const plen = std.mem.len(path_c);
    var pbin: erts.ErlNifBinary = undefined;
    if (erts.enif_alloc_binary(plen, &pbin) == 0) return;
    @memcpy(pbin.data[0..plen], path_c[0..plen]);

    const is_video = std.mem.eql(u8, std.mem.sliceTo(kind_c, 0), "video");
    const map = if (is_video)
        erts.makeMap(env, &[_]erts.ERL_NIF_TERM{
            erts.atom(env, "path"),
            erts.atom(env, "duration"),
        }, &[_]erts.ERL_NIF_TERM{
            erts.enif_make_binary(env, &pbin),
            erts.enif_make_double(env, duration_seconds),
        })
    else
        erts.makeMap(env, &[_]erts.ERL_NIF_TERM{
            erts.atom(env, "path"),
            erts.atom(env, "width"),
            erts.atom(env, "height"),
        }, &[_]erts.ERL_NIF_TERM{
            erts.enif_make_binary(env, &pbin),
            erts.enif_make_int(env, width),
            erts.enif_make_int(env, height),
        });
    const built_map = map orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "camera"), erts.enif_make_atom(env, kind_c), built_map });
    _ = erts.enif_send(null, &pid, env, msg);
}

// {:camera, :cancelled}
export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverCameraCancelled(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
) callconv(.c) void {
    _ = jenv;
    _ = cls;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const msg = erts.makeTuple(env, .{ erts.atom(env, "camera"), erts.atom(env, "cancelled") });
    _ = erts.enif_send(null, &pid, env, msg);
}

fn binaryTerm(env: *erts.ErlNifEnv, s: [*:0]const u8) ?erts.ERL_NIF_TERM {
    const n = std.mem.len(s);
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_alloc_binary(n, &bin) == 0) return null;
    @memcpy(bin.data[0..n], s[0..n]);
    return erts.enif_make_binary(env, &bin);
}

// {:camera, :snapped, %{path, width, height, facing}}. MUST match
// MobCameraBridge.kt's `external fun nativeDeliverSnapped` slot-for-slot.
export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverSnapped(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    path: jni.JString,
    width: jni.JInt,
    height: jni.JInt,
    facing: jni.JString,
) callconv(.c) void {
    _ = cls;
    if (path == null or facing == null) return;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const path_c = jenv.*.GetStringUTFChars.?(jenv, path, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, path, path_c);
    const facing_c = jenv.*.GetStringUTFChars.?(jenv, facing, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, facing, facing_c);

    const path_term = binaryTerm(env, path_c) orelse return;
    const map = erts.makeMap(env, &[_]erts.ERL_NIF_TERM{
        erts.atom(env, "path"),
        erts.atom(env, "width"),
        erts.atom(env, "height"),
        erts.atom(env, "facing"),
    }, &[_]erts.ERL_NIF_TERM{
        path_term,
        erts.enif_make_int(env, width),
        erts.enif_make_int(env, height),
        erts.enif_make_atom(env, facing_c),
    }) orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "camera"), erts.atom(env, "snapped"), map });
    _ = erts.enif_send(null, &pid, env, msg);
}

// {:camera, :snap_error, reason}: reason is an atom when is_atom (no_camera,
// permission, busy, background), else a binary with the platform error text.
// MUST match MobCameraBridge.kt's `external fun nativeDeliverSnapError`.
export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverSnapError(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    reason: jni.JString,
    is_atom: jni.JBoolean,
) callconv(.c) void {
    _ = cls;
    if (reason == null) return;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const reason_c = jenv.*.GetStringUTFChars.?(jenv, reason, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, reason, reason_c);

    const reason_term = if (is_atom != 0) erts.enif_make_atom(env, reason_c) else binaryTerm(env, reason_c) orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "camera"), erts.atom(env, "snap_error"), reason_term });
    _ = erts.enif_send(null, &pid, env, msg);
}

// ── NIFs ──────────────────────────────────────────────────────────────────
fn nif_camera_capture_photo(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var q_buf: [16]u8 = @splat(0);
    jni.copyZ(&q_buf, "high");
    _ = erts.enif_get_atom(env, argv[0], &q_buf, q_buf.len, erts.ERL_NIF_LATIN1);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, g_cam.capture_photo, pid, jni.asCStr(&q_buf));
}

fn nif_camera_capture_video(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var dur: c_int = 60;
    _ = erts.enif_get_int(env, argv[0], &dur);
    var d_buf: [16]u8 = @splat(0);
    _ = std.fmt.bufPrint(&d_buf, "{d}", .{dur}) catch {};
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, g_cam.capture_video, pid, jni.asCStr(&d_buf));
}

// Copy a binary/iolist arg into a null-terminated buffer. The bridge call
// (newStringUTF) copies the jstring synchronously, so a stack buffer is fine.
fn binArgZ(env: ?*erts.ErlNifEnv, term: erts.ERL_NIF_TERM, buf: []u8) bool {
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, term, &bin) == 0 and
        erts.enif_inspect_iolist_as_binary(env, term, &bin) == 0) return false;
    const n = @min(bin.size, buf.len - 1);
    @memcpy(buf[0..n], bin.data[0..n]);
    buf[n] = 0;
    return true;
}

fn nif_camera_start_preview(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var jbuf: [2048]u8 = undefined;
    if (!binArgZ(env, argv[0], &jbuf)) return erts.badarg(env);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, g_cam.start_preview, pid, @ptrCast(&jbuf));
}

fn nif_camera_stop_preview(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return callBridgeVoid(env, g_cam.stop_preview);
}

fn nif_camera_start_frame_stream(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var jbuf: [2048]u8 = undefined;
    if (!binArgZ(env, argv[0], &jbuf)) return erts.badarg(env);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, g_cam.start_frame_stream, pid, @ptrCast(&jbuf));
}

fn nif_camera_stop_frame_stream(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return callBridgeVoid(env, g_cam.stop_frame_stream);
}

// Async: the outcome arrives as {:camera, :snapped | :snap_error, _}. The
// synchronous {:error, :unavailable} only covers a bridge that never registered.
fn nif_camera_snap(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var jbuf: [512]u8 = undefined;
    if (!binArgZ(env, argv[0], &jbuf)) return erts.badarg(env);
    if (g_cam_cls == null or g_cam.snap == null) {
        return erts.makeTuple(env, .{ erts.atom(env, "error"), erts.atom(env, "unavailable") });
    }
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.makeTuple(env, .{ erts.atom(env, "error"), erts.atom(env, "unavailable") });
    const jarg = jni.newStringUTF(jenv, @ptrCast(&jbuf));
    jenv.*.CallStaticVoidMethod.?(jenv, g_cam_cls, g_cam.snap, pidToJlong(pid), jarg);
    if (jarg != null) jni.deleteLocalRef(jenv, jarg);
    detachIfAttached(attached);
    return erts.ok(env);
}

// ── Live H264 stream (MobCameraVideo.kt) ─────────────────────────────────

// {:camera, :video_frame, %{bytes, keyframe, width, height, timestamp_ms}}: one
// Annex-B access unit, called from the MediaCodec drain thread (never an ERTS
// thread, so enif_send with a NULL env). MUST match MobCameraBridge.kt's
// `external fun nativeDeliverVideoFrame(pid: Long, bytes: ByteArray, keyframe:
// Boolean, width: Int, height: Int, timestampMs: Long)` slot-for-slot.
export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverVideoFrame(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    bytes: jni.JByteArray,
    keyframe: jni.JBoolean,
    width: jni.JInt,
    height: jni.JInt,
    timestamp_ms: jni.JLong,
) callconv(.c) void {
    _ = cls;
    if (bytes == null) return;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const n_j: jni.JInt = jenv.*.GetArrayLength.?(jenv, bytes);
    if (n_j < 0) return;
    const n: usize = @intCast(n_j);
    var au: erts.ErlNifBinary = undefined;
    if (erts.enif_alloc_binary(n, &au) == 0) return;
    if (n_j > 0) jenv.*.GetByteArrayRegion.?(jenv, bytes, 0, n_j, @ptrCast(au.data));

    const kf = if (keyframe != 0) erts.atom(env, "true") else erts.atom(env, "false");
    const keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "bytes"),
        erts.atom(env, "keyframe"),
        erts.atom(env, "width"),
        erts.atom(env, "height"),
        erts.atom(env, "timestamp_ms"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_binary(env, &au),
        kf,
        erts.enif_make_int(env, width),
        erts.enif_make_int(env, height),
        erts.enif_make_int64(env, timestamp_ms),
    };
    const map = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "camera"), erts.atom(env, "video_frame"), map });
    _ = erts.enif_send(null, &pid, env, msg);
}

// {:camera, :video_error, reason} or {:camera, :video_error, {reason, detail}}
// (detail a binary) when detail is non-null. MUST match MobCameraBridge.kt's
// `external fun nativeDeliverVideoError(pid: Long, reason: String, detail: String?)`.
export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverVideoError(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    reason: jni.JString,
    detail: jni.JString,
) callconv(.c) void {
    _ = cls;
    if (reason == null) return;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const reason_c = jenv.*.GetStringUTFChars.?(jenv, reason, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, reason, reason_c);
    const reason_atom = erts.enif_make_atom(env, reason_c);

    var term = reason_atom;
    if (detail != null) {
        const detail_c = jenv.*.GetStringUTFChars.?(jenv, detail, null) orelse return;
        defer jenv.*.ReleaseStringUTFChars.?(jenv, detail, detail_c);
        const detail_term = binaryTerm(env, detail_c) orelse return;
        term = erts.makeTuple(env, .{ reason_atom, detail_term });
    }
    const msg = erts.makeTuple(env, .{ erts.atom(env, "camera"), erts.atom(env, "video_error"), term });
    _ = erts.enif_send(null, &pid, env, msg);
}

/// Turn a bridge String result into a term: "" -> ok, "<reason>" ->
/// {error, reason}, "<reason>:<detail>" -> {error, {reason, detail}} (both
/// atoms, e.g. {error, {unsupported, fps}}). A null result (the Kotlin method
/// threw) clears the pending exception and answers {error, bridge_exception}.
fn resultTerm(env: ?*erts.ErlNifEnv, jenv: *jni.JNIEnv, res: jni.JObject) erts.ERL_NIF_TERM {
    if (res == null) {
        jni.exceptionClear(jenv);
        return erts.makeTuple(env, .{ erts.atom(env, "error"), erts.atom(env, "bridge_exception") });
    }
    defer jni.deleteLocalRef(jenv, res);
    const c = jenv.*.GetStringUTFChars.?(jenv, res, null) orelse
        return erts.makeTuple(env, .{ erts.atom(env, "error"), erts.atom(env, "bridge_exception") });
    defer jenv.*.ReleaseStringUTFChars.?(jenv, res, c);
    return resultFromString(env, std.mem.sliceTo(c, 0));
}

fn resultFromString(env: ?*erts.ErlNifEnv, s: []const u8) erts.ERL_NIF_TERM {
    if (s.len == 0) return erts.ok(env);
    var reason: [64]u8 = @splat(0);
    var detail: [192]u8 = @splat(0);
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse s.len;
    const rlen = @min(colon, reason.len - 1);
    @memcpy(reason[0..rlen], s[0..rlen]);
    const reason_atom = erts.enif_make_atom(env, @ptrCast(&reason));
    if (colon == s.len) return erts.makeTuple(env, .{ erts.atom(env, "error"), reason_atom });
    const rest = s[colon + 1 ..];
    const dlen = @min(rest.len, detail.len - 1);
    @memcpy(detail[0..dlen], rest[0..dlen]);
    const inner = erts.makeTuple(env, .{ reason_atom, erts.enif_make_atom(env, @ptrCast(&detail)) });
    return erts.makeTuple(env, .{ erts.atom(env, "error"), inner });
}

// ── Pending calls: start / facing / stop ─────────────────────────────────
// These take the camera hundreds of ms (rebind, teardown), so the NIF only
// hands the call to the bridge's control thread and returns {pending, Req} on
// the normal scheduler; the bridge answers with nativeDeliverReply below and
// the MobCamera wrapper waits for {mob_camera_reply, Req, Result}.
// u32: 64-bit atomics don't exist on armeabi-v7a. Ids only need to be unique
// among a process's outstanding calls, so wrapping is harmless.
var g_req = std.atomic.Value(u32).init(0);

// {mob_camera_reply, Req, Result}, Result as in resultTerm. MUST match
// MobCameraBridge.kt's `external fun nativeDeliverReply(pid: Long, req: Long,
// result: String)` slot-for-slot. Called from the bridge's control thread.
export fn Java_io_mob_camera_MobCameraBridge_nativeDeliverReply(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    req: jni.JLong,
    result: jni.JString,
) callconv(.c) void {
    _ = cls;
    if (result == null) return;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const c = jenv.*.GetStringUTFChars.?(jenv, result, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, result, c);
    const msg = erts.makeTuple(env, .{
        erts.atom(env, "mob_camera_reply"),
        erts.enif_make_int64(env, req),
        resultFromString(env, std.mem.sliceTo(c, 0)),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

/// Hand `method(pid, req[, arg])` to the bridge; {pending, Req} once handed.
fn callPending(env: ?*erts.ErlNifEnv, method: jni.JMethodID, arg: ?[*:0]const u8) erts.ERL_NIF_TERM {
    if (g_cam_cls == null or method == null) return bridgeNotRegistered(env);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);
    const req: i64 = g_req.fetchAdd(1, .monotonic) +% 1;
    if (arg) |a| {
        const jarg = jni.newStringUTF(jenv, a);
        defer if (jarg != null) jni.deleteLocalRef(jenv, jarg);
        jenv.*.CallStaticVoidMethod.?(jenv, g_cam_cls, method, pidToJlong(pid), @as(jni.JLong, req), jarg);
    } else {
        jenv.*.CallStaticVoidMethod.?(jenv, g_cam_cls, method, pidToJlong(pid), @as(jni.JLong, req));
    }
    jni.exceptionClear(jenv);
    return erts.makeTuple(env, .{ erts.atom(env, "pending"), erts.enif_make_int64(env, req) });
}

// camera_start_video_stream(Json) -> {pending, Req}; the reply is ok |
// {error, Reason}. Frames and asynchronous errors go to the calling pid.
fn nif_camera_start_video_stream(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var jbuf: [1024]u8 = undefined;
    if (!binArgZ(env, argv[0], &jbuf)) return erts.badarg(env);
    return callPending(env, g_cam.start_video_stream, @ptrCast(&jbuf));
}

// camera_set_video_facing(front | back) -> {pending, Req}; the reply comes
// once the new camera's first keyframe is out. Takes the atom (or the same
// name as a binary).
fn nif_camera_set_video_facing(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var fbuf: [16]u8 = @splat(0);
    if (erts.enif_get_atom(env, argv[0], &fbuf, fbuf.len, erts.ERL_NIF_LATIN1) == 0 and
        !binArgZ(env, argv[0], &fbuf)) return erts.badarg(env);
    return callPending(env, g_cam.set_video_facing, @ptrCast(&fbuf));
}

fn nif_camera_request_keyframe(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return callBridgeVoid(env, g_cam.request_keyframe);
}

// camera_set_video_bitrate(Bps) -> ok | {error, {unsupported, bitrate}}; ok
// when no stream runs.
fn nif_camera_set_video_bitrate(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var bps: c_int = 0;
    if (erts.enif_get_int(env, argv[0], &bps) == 0 or bps <= 0) return erts.badarg(env);
    if (g_cam_cls == null or g_cam.set_video_bitrate == null) return bridgeNotRegistered(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);
    const res = jenv.*.CallStaticObjectMethod.?(jenv, g_cam_cls, g_cam.set_video_bitrate, @as(jni.JInt, bps));
    return resultTerm(env, jenv, res);
}

// camera_stop_video_stream() -> {pending, Req}; the reply (ok, or {error,
// stopping} when the teardown outlasted 5 s) comes once the stream is
// released, and no frame follows it.
fn nif_camera_stop_video_stream(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return callPending(env, g_cam.stop_video_stream, null);
}

// camera_video_stats() -> #{running, facing, width, height, frames_encoded,
// keyframes, bytes, fps_measured, dropped}, parsed from the bridge's
// "running facing width height frames keyframes bytes fps dropped" string.
fn nif_camera_video_stats(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (g_cam_cls == null or g_cam.video_stats == null) return bridgeNotRegistered(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);
    const res = jenv.*.CallStaticObjectMethod.?(jenv, g_cam_cls, g_cam.video_stats);
    if (res == null) {
        jni.exceptionClear(jenv);
        return erts.makeTuple(env, .{ erts.atom(env, "error"), erts.atom(env, "bridge_exception") });
    }
    defer jni.deleteLocalRef(jenv, res);
    const c = jenv.*.GetStringUTFChars.?(jenv, res, null) orelse return erts.atom(env, "error");
    defer jenv.*.ReleaseStringUTFChars.?(jenv, res, c);
    return statsTerm(env, std.mem.sliceTo(c, 0)) orelse erts.makeTuple(env, .{ erts.atom(env, "error"), erts.atom(env, "bad_stats") });
}

fn statsTerm(env: ?*erts.ErlNifEnv, s: []const u8) ?erts.ERL_NIF_TERM {
    var it = std.mem.tokenizeScalar(u8, s, ' ');
    const running = it.next() orelse return null;
    const facing = it.next() orelse return null;
    var ints: [5]i64 = undefined; // width height frames keyframes bytes
    for (&ints) |*v| v.* = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    const fps = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    const dropped = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;

    var fbuf: [16]u8 = @splat(0);
    const flen = @min(facing.len, fbuf.len - 1);
    @memcpy(fbuf[0..flen], facing[0..flen]);

    const keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "running"),
        erts.atom(env, "facing"),
        erts.atom(env, "width"),
        erts.atom(env, "height"),
        erts.atom(env, "frames_encoded"),
        erts.atom(env, "keyframes"),
        erts.atom(env, "bytes"),
        erts.atom(env, "fps_measured"),
        erts.atom(env, "dropped"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        if (std.mem.eql(u8, running, "1")) erts.atom(env, "true") else erts.atom(env, "false"),
        erts.enif_make_atom(env, @ptrCast(&fbuf)),
        erts.enif_make_int64(env, ints[0]),
        erts.enif_make_int64(env, ints[1]),
        erts.enif_make_int64(env, ints[2]),
        erts.enif_make_int64(env, ints[3]),
        erts.enif_make_int64(env, ints[4]),
        erts.enif_make_double(env, fps),
        erts.enif_make_int64(env, dropped),
    };
    return erts.makeMap(env, &keys, &vals);
}

// ── NIF table + init entry point ─────────────────────────────────────────
fn nifLoad(env: ?*erts.ErlNifEnv, priv: *?*anyopaque, info: erts.ERL_NIF_TERM) callconv(.c) c_int {
    _ = env;
    _ = priv;
    _ = info;
    return 0;
}

const nif_funcs = [_]erts.ErlNifFunc{
    .{ .name = "camera_capture_photo", .arity = 1, .fptr = nif_camera_capture_photo, .flags = 0 },
    .{ .name = "camera_capture_video", .arity = 1, .fptr = nif_camera_capture_video, .flags = 0 },
    .{ .name = "camera_start_preview", .arity = 1, .fptr = nif_camera_start_preview, .flags = 0 },
    .{ .name = "camera_stop_preview", .arity = 0, .fptr = nif_camera_stop_preview, .flags = 0 },
    .{ .name = "camera_start_frame_stream", .arity = 1, .fptr = nif_camera_start_frame_stream, .flags = 0 },
    .{ .name = "camera_stop_frame_stream", .arity = 0, .fptr = nif_camera_stop_frame_stream, .flags = 0 },
    .{ .name = "camera_snap", .arity = 1, .fptr = nif_camera_snap, .flags = 0 },
    // start/facing/stop only hand the call to the bridge ({pending, Req}).
    .{ .name = "camera_start_video_stream", .arity = 1, .fptr = nif_camera_start_video_stream, .flags = 0 },
    .{ .name = "camera_set_video_facing", .arity = 1, .fptr = nif_camera_set_video_facing, .flags = 0 },
    .{ .name = "camera_request_keyframe", .arity = 0, .fptr = nif_camera_request_keyframe, .flags = 0 },
    .{ .name = "camera_set_video_bitrate", .arity = 1, .fptr = nif_camera_set_video_bitrate, .flags = 0 },
    .{ .name = "camera_stop_video_stream", .arity = 0, .fptr = nif_camera_stop_video_stream, .flags = 0 },
    .{ .name = "camera_video_stats", .arity = 0, .fptr = nif_camera_video_stats, .flags = 0 },
};

var nif_entry: erts.ErlNifEntry = .{
    .major = erts.ERL_NIF_MAJOR_VERSION,
    .minor = erts.ERL_NIF_MINOR_VERSION,
    .name = "mob_camera_nif",
    .num_of_funcs = nif_funcs.len,
    .funcs = &nif_funcs,
    .load = nifLoad,
    .reload = null,
    .upgrade = null,
    .unload = null,
    .vm_variant = erts.ERL_NIF_VM_VARIANT,
    .options = 1,
    .sizeof_ErlNifResourceTypeInit = erts.SIZEOF_ErlNifResourceTypeInit,
    .min_erts = erts.ERL_NIF_MIN_ERTS_VERSION,
};

pub export fn mob_camera_nif_nif_init() callconv(.c) *erts.ErlNifEntry {
    return &nif_entry;
}
