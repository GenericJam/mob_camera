// mob_camera plugin — Android live H264 camera stream + MobCamera.PreviewView.
//
// Pipeline (no per-frame pixel copy through the CPU):
//
//   CameraX Preview ──▶ SurfaceTexture (GL_TEXTURE_EXTERNAL_OES) ──GL──▶ MediaCodec input Surface (H264)
//                                                                  └──GL──▶ each mounted PreviewView SurfaceView
//
// Why CameraX Preview + our own GL renderer, not Camera2 with the encoder
// Surface as a direct capture target:
//   * The camera writes sensor-oriented buffers. A SurfaceView/TextureView
//     consumer honours the buffer transform the camera attaches, but a
//     MediaCodec input Surface ignores it, so a direct encoder target yields a
//     sideways stream. The contract wants upright frames, which needs one GPU
//     pass anyway.
//   * With a GL pass in between, the encoder never sees a camera switch: the
//     new camera feeds a new SurfaceTexture and the same encoder Surface keeps
//     receiving frames, so set_video_facing only forces a sync frame.
//   * CameraX (already a dependency, pinned 1.4.2) handles the OEM camera
//     quirks, frame-rate ranges and lifecycle; SnapSession uses it too.
//   * The preview is drawn from the same texture, so it shows exactly what is
//     being encoded (aspect-fill, mirrored for the front camera) and needs no
//     second camera stream.
//
// Orientation: the camera's buffer transform (sensor rotation, plus a
// horizontal flip for the front camera) is part of SurfaceTexture's transform
// matrix (CameraX's TransformationInfo.hasCameraTransform). Sampling through
// that matrix gives the picture as a portrait phone shows it: upright, and
// mirrored for the front camera. The encoder pass undoes the mirror; the
// preview pass keeps it.
//
// Lifecycle: the session's CameraX lifecycle follows the host activity. While
// the activity is stopped (app in the background) the camera is closed and no
// frame is sent; the encoder and session stay, and the first frame after the
// activity starts again is a keyframe. No foreground service.
//
// Teardown (stop, or any setup/runtime failure) is complete before the slot is
// freed: frame delivery is gated off first, then the camera is unbound (main),
// the codec stopped and its callback thread joined, and each camera
// SurfaceTexture released only once CameraX hands it back (provideSurface's
// result), then EGL and the GL thread go. stop_video_stream returns after
// that; a failure reports {:camera, :video_error, _} after that.
//
// Threads: CameraX binding on the main thread; GL + SurfaceTextures on
// "mob_camera_gl"; MediaCodec callbacks (drain + delivery) on "mob_camera_enc".
// Requires API 23 (MediaCodec.setCallback(cb, handler), KEY_PRIORITY); the one
// newer key (KEY_MAX_B_FRAMES, API 29) is guarded.
package io.mob.camera

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecInfo.CodecProfileLevel
import android.media.MediaCodecList
import android.media.MediaFormat
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.Matrix
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.util.Range
import android.util.Size
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.widget.FrameLayout
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import androidx.camera.core.Preview
import androidx.camera.core.SurfaceRequest
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

private const val TAG = "MobCamera"

// stop_video_stream waits this long for the teardown, then answers
// {:error, :stopping}; the session keeps the slot until the teardown ends
// (frames are already gated off).
private const val TEARDOWN_TIMEOUT_MS = 5_000L

// After this long without CameraX's provideSurface result the renderer logs
// a warning; it keeps waiting (never frees a surface the camera may use).
private const val SURFACE_RETURN_TIMEOUT_MS = 2_000L

// set_video_facing waits this long for the new camera's first keyframe.
private const val SWITCH_TIMEOUT_MS = 3_000L

/**
 * Stream options. MobCamera (Elixir) validates the ranges (even 16..1920,
 * fps 1..30, bitrate 50_000..20_000_000, keyframe_interval 1..60 s); anything
 * else here is a caller bug and fails the parse (badarg). Values are never
 * clamped: what the device can't do is {:error, {:unsupported, _}}.
 */
internal class VideoConfig(
    val front: Boolean,
    val width: Int,
    val height: Int,
    val fps: Int,
    val bitrate: Int,
    val keyframeInterval: Int,
) {
    companion object {
        fun parse(json: String): VideoConfig {
            val o = JSONObject(json)
            val facing = o.getString("facing")
            require(facing == "front" || facing == "back") { "facing $facing" }
            val cfg =
                VideoConfig(
                    front = facing == "front",
                    width = o.getInt("width"),
                    height = o.getInt("height"),
                    fps = o.getInt("fps"),
                    bitrate = o.getInt("bitrate"),
                    keyframeInterval = o.getInt("keyframe_interval"),
                )
            require(cfg.width in 16..1920 && cfg.width % 2 == 0) { "width ${cfg.width}" }
            require(cfg.height in 16..1920 && cfg.height % 2 == 0) { "height ${cfg.height}" }
            require(cfg.fps in 1..30) { "fps ${cfg.fps}" }
            require(cfg.bitrate in 50_000..20_000_000) { "bitrate ${cfg.bitrate}" }
            require(cfg.keyframeInterval in 1..60) { "keyframe_interval ${cfg.keyframeInterval}" }
            return cfg
        }
    }
}

/** The AVC encoder picked for a stream: it supports the size, rate and bitrate. */
internal class EncoderChoice(
    val name: String,
    val constrainedBaseline: Boolean,
    val cbr: Boolean,
    val bitrateRange: Range<Int>,
)

/** A mounted PreviewView's surface and its size in pixels. */
internal class PreviewTarget(
    val surface: Surface,
    val width: Int,
    val height: Int,
)

/**
 * Stream entry points (called from MobCameraBridge's NIF methods) + preview
 * registry. Result strings: "" is :ok, "reason" is {:error, reason},
 * "reason:detail" is {:error, {reason, detail}}.
 */
internal object MobCameraVideo {
    private var session: VideoSession? = null

    // The stopped stream: video_stats keeps reporting its counters (with
    // running false, fps 0) until the next start replaces it.
    private var lastSession: VideoSession? = null

    // Facing reported by video_stats once the stream has stopped.
    private var lastFront = true

    // PreviewViews register here whether or not a stream runs; the renderer
    // picks them up on its next frame (previewVersion).
    val previews = ConcurrentHashMap<Any, PreviewTarget>()
    val previewVersion = AtomicInteger(0)

    @Synchronized
    fun start(
        activity: Activity?,
        pid: Long,
        json: String,
    ): String {
        session?.let { return if (it.isEnding) "stopping" else "already_running" }
        val act = activity ?: return "no_activity"
        val ctx = act.applicationContext
        val cfg =
            try {
                VideoConfig.parse(json)
            } catch (e: Exception) {
                Log.w(TAG, "[mob_camera] start_video_stream: bad options $json: ${e.message}")
                return "badarg"
            }
        if (ContextCompat.checkSelfPermission(ctx, Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            return "permission_denied"
        }
        cameraProblem(ctx, cfg.front, cfg.fps)?.let { return it }
        val encoder =
            when (val pick = chooseEncoder(cfg)) {
                is EncoderChoice -> pick
                else -> return pick as String
            }
        lastFront = cfg.front
        val s = VideoSession(ctx, (act as? LifecycleOwner)?.lifecycle, pid, cfg, encoder, ::sessionFailed, ::sessionEnded)
        session = s
        lastSession = null
        s.start()
        Log.i(
            TAG,
            "[mob_camera] video stream start ${cfg.width}x${cfg.height}@${cfg.fps} " +
                "${cfg.bitrate}bps kf=${cfg.keyframeInterval}s ${facingName(cfg.front)} on ${encoder.name}",
        )
        return ""
    }

    // Blocks until the camera, codec, surfaces and threads are released; no
    // frame is delivered once this returns. Runs on the bridge's control
    // thread; its result goes back as the NIF's pending reply.
    // "stopping" when the teardown is still running after the timeout: the
    // session keeps the slot (start answers "stopping") until it completes.
    fun stop(): String {
        val s = synchronized(this) { session } ?: return ""
        s.stopRequested = true
        s.shutdown()
        if (Looper.myLooper() == Looper.getMainLooper()) {
            Log.w(TAG, "[mob_camera] stop_video_stream on the main thread: not waiting for teardown")
            return "stopping"
        }
        if (!s.awaitDone(TEARDOWN_TIMEOUT_MS)) {
            Log.w(TAG, "[mob_camera] video teardown still running after ${TEARDOWN_TIMEOUT_MS}ms; slot kept until it ends")
            return "stopping"
        }
        Log.i(TAG, "[mob_camera] video stream stop")
        return ""
    }

    // A setup or runtime failure: tear the session down completely; the
    // error goes out from sessionEnded once that is done.
    private fun sessionFailed(
        s: VideoSession,
        reason: String,
        detail: String?,
    ) {
        if (s.fail(reason, detail)) Log.e(TAG, "[mob_camera] video_error $reason ${detail ?: ""}: tearing the stream down")
    }

    // GL thread, once the session's teardown has really completed: only now
    // is the slot freed, and a failure reported (unless the caller asked to
    // stop, which answers it instead).
    @Synchronized
    private fun sessionEnded(s: VideoSession) {
        if (session === s) {
            session = null
            lastSession = s
        }
        val failure = s.failure
        if (failure != null && !s.stopRequested) MobCameraBridge.nativeDeliverVideoError(s.pid, failure.first, failure.second)
    }

    // Blocks (bridge control thread) until the new camera's first frame, a
    // keyframe, has been delivered: every old-camera frame goes out before
    // :ok, none after. One switch at a time: any call while one is pending
    // answers "switching". While the host is in the background the switch is
    // applied on resume and this returns at once.
    fun setFacing(facing: String): String {
        val front =
            when (facing) {
                "front" -> true
                "back" -> false
                else -> return "badarg"
            }
        val s: VideoSession
        val switched: CountDownLatch
        synchronized(this) {
            s = session?.takeUnless { it.isEnding } ?: return "not_running"
            if (s.switchPending) return "switching"
            if (front == lastFront) return ""
            cameraProblem(s.context, front, s.cfg.fps)?.let { return it }
            lastFront = front
            switched = s.setFacing(front)
            s.switch = switched
        }
        if (Looper.myLooper() == Looper.getMainLooper()) return ""
        // A timeout doesn't end the switch: the rebind is still under way, and
        // later calls keep answering "switching" until its keyframe (or the
        // teardown) opens the latch.
        if (!switched.await(SWITCH_TIMEOUT_MS, TimeUnit.MILLISECONDS)) return "timeout"
        return if (s.isEnding) "not_running" else ""
    }

    @Synchronized
    fun requestKeyframe() {
        session?.renderer?.requestKeyframe()
    }

    @Synchronized
    fun setBitrate(bps: Int): String {
        val s = session ?: return ""
        if (!s.encoder.bitrateRange.contains(bps)) return "unsupported:bitrate"
        s.renderer.setBitrate(bps)
        return ""
    }

    // "running facing width height frames keyframes bytes fps dropped",
    // parsed into the stats map by the Zig NIF.
    @Synchronized
    fun stats(): String {
        val s = session ?: lastSession
        val r = s?.renderer
        val running = session != null && session?.isEnding == false
        val w = s?.cfg?.width ?: 0
        val h = s?.cfg?.height ?: 0
        val frames = r?.framesEncoded?.get() ?: 0L
        val keys = r?.keyframes?.get() ?: 0L
        val bytes = r?.bytesOut?.get() ?: 0L
        val fps = if (running) r?.fpsMeasured() ?: 0.0 else 0.0
        val dropped = r?.dropped?.get() ?: 0L
        return "${if (running) 1 else 0} ${facingName(lastFront)} $w $h $frames $keys $bytes ${"%.2f".format(java.util.Locale.ROOT, fps)} $dropped"
    }

    fun previewAttached(
        key: Any,
        target: PreviewTarget,
    ) {
        previews[key] = target
        previewVersion.incrementAndGet()
    }

    // SurfaceView contract: the surface must not be drawn to once
    // surfaceDestroyed returns, so drop its EGL surface synchronously.
    fun previewDetached(key: Any) {
        if (previews.remove(key) == null) return
        previewVersion.incrementAndGet()
        val r = synchronized(this) { session?.renderer }
        r?.syncPreviewsBlocking()
    }

    fun facingName(front: Boolean) = if (front) "front" else "back"

    // null when a camera with this facing exists and can deliver fps; else
    // "no_camera" or "unsupported:fps".
    private fun cameraProblem(
        ctx: Context,
        front: Boolean,
        fps: Int,
    ): String? {
        val want = if (front) CameraCharacteristics.LENS_FACING_FRONT else CameraCharacteristics.LENS_FACING_BACK
        return try {
            val cm = ctx.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val chars = cm.cameraIdList.map { cm.getCameraCharacteristics(it) }.filter { it.get(CameraCharacteristics.LENS_FACING) == want }
            when {
                chars.isEmpty() -> "no_camera"
                chars.none { c -> c.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)?.any { it.upper >= fps } != false } ->
                    "unsupported:fps"
                else -> null
            }
        } catch (e: Exception) {
            Log.w(TAG, "[mob_camera] camera query failed: ${e.message}")
            "no_camera"
        }
    }

    // The first AVC encoder (hardware ones are listed first) that offers
    // Baseline and takes the size, size+rate and bitrate. Returns an
    // EncoderChoice, or "unsupported:<what>" from the first candidate that
    // offers Baseline.
    private fun chooseEncoder(cfg: VideoConfig): Any {
        val mime = MediaFormat.MIMETYPE_VIDEO_AVC
        var problem: String? = null
        val infos =
            try {
                MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
            } catch (e: Exception) {
                return "encoder:${e.message}"
            }
        for (info in infos) {
            if (!info.isEncoder || info.supportedTypes.none { it.equals(mime, ignoreCase = true) }) continue
            val caps =
                try {
                    info.getCapabilitiesForType(mime)
                } catch (e: Exception) {
                    continue
                }
            val profiles = caps.profileLevels.map { it.profile }
            val cbp = CodecProfileLevel.AVCProfileConstrainedBaseline in profiles
            if (!cbp && CodecProfileLevel.AVCProfileBaseline !in profiles) continue
            // Both capability getters are @Nullable from the API 37 SDK on (a
            // codec that isn't a video codec, or not an encoder, has none). An
            // AVC encoder without video capabilities can't be checked against
            // the size, rate and bitrate, so it is skipped like one that lacks
            // Baseline; without encoder capabilities, CBR counts as unsupported.
            val vc = caps.videoCapabilities
            if (vc == null) {
                Log.i(TAG, "[mob_camera] ${info.name}: no video capabilities, skipped")
                continue
            }
            val why =
                when {
                    !vc.isSizeSupported(cfg.width, cfg.height) -> "unsupported:size"
                    !vc.areSizeAndRateSupported(cfg.width, cfg.height, cfg.fps.toDouble()) -> "unsupported:fps"
                    !vc.bitrateRange.contains(cfg.bitrate) -> "unsupported:bitrate"
                    else -> null
                }
            if (why == null) {
                val cbr = caps.encoderCapabilities
                    ?.isBitrateModeSupported(MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR) == true
                return EncoderChoice(info.name, cbp, cbr, vc.bitrateRange)
            }
            Log.i(TAG, "[mob_camera] ${info.name}: $why for ${cfg.width}x${cfg.height}@${cfg.fps} ${cfg.bitrate}bps")
            if (problem == null) problem = why
        }
        return problem ?: "encoder:no Baseline H264 encoder"
    }
}

/**
 * One running stream: the CameraX binding (main thread) and its renderer.
 * Has its own LifecycleOwner, driven by the host activity's lifecycle, so the
 * activity's own use cases and SnapSession are left alone.
 */
internal class VideoSession(
    val context: Context,
    private val host: Lifecycle?,
    val pid: Long,
    val cfg: VideoConfig,
    val encoder: EncoderChoice,
    private val onFailed: (VideoSession, String, String?) -> Unit,
    private val onEnded: (VideoSession) -> Unit,
) : LifecycleOwner {
    private val registry = LifecycleRegistry(this)
    override val lifecycle: Lifecycle get() = registry

    private val main = Handler(Looper.getMainLooper())
    val renderer = VideoRenderer(pid, cfg, encoder) { reason, detail -> onFailed(this, reason, detail) }
    private var provider: ProcessCameraProvider? = null
    private var preview: Preview? = null
    private var front = cfg.front
    private var stopped = false
    private val ending = AtomicBoolean(false)
    private val done = CountDownLatch(1)

    val isEnding: Boolean get() = ending.get()

    // Set by stop(): a failure during this teardown is not reported.
    @Volatile var stopRequested = false

    // The latest set_video_facing's latch (guarded by MobCameraVideo's lock).
    // The switch is pending until it opens: the new camera's first keyframe
    // was delivered, or the stream tore down (closeOutput opens every latch).
    var switch: CountDownLatch? = null

    val switchPending: Boolean get() = (switch?.count ?: 0L) > 0L

    // The first failure (reason, detail), reported once the teardown ends.
    @Volatile var failure: Pair<String, String?>? = null
        private set

    // Camera open only while the host activity is started. A destroyed host
    // (finished, or recreated) ends the stream: {:camera, :video_error,
    // :host_destroyed}; the caller restarts it against the new activity.
    private val hostObserver =
        LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START -> resume()
                Lifecycle.Event.ON_STOP -> pause()
                Lifecycle.Event.ON_DESTROY -> onFailed(this, "host_destroyed", null)
                else -> Unit
            }
        }

    fun start() {
        renderer.start()
        onMain {
            if (stopped) return@onMain
            registry.currentState = Lifecycle.State.CREATED
            // Replays the host's current state: ON_START now if it's started.
            host?.addObserver(hostObserver)
            try {
                val future = ProcessCameraProvider.getInstance(context)
                future.addListener({
                    try {
                        provider = future.get()
                        bind()
                    } catch (e: Exception) {
                        onFailed(this, "camera", "camera provider unavailable: ${e.message}")
                    }
                }, ContextCompat.getMainExecutor(context))
            } catch (e: Exception) {
                onFailed(this, "camera", "camera provider unavailable: ${e.message}")
            }
        }
    }

    /**
     * Rebinds to the other camera. The returned latch opens once that
     * camera's first keyframe is out: it rides on this bind's own surface
     * provider, so no other camera's surface can open it. Opened at once if
     * the stream is already tearing down.
     */
    fun setFacing(newFront: Boolean): CountDownLatch {
        val switched = CountDownLatch(1)
        if (!renderer.registerSwitch(switched)) return switched
        onMain {
            if (stopped || newFront == front) {
                switched.countDown()
                return@onMain
            }
            front = newFront
            // The next bind serves this switch: the one below, or the
            // stream's first bind when the camera provider isn't ready yet.
            switchForNextBind = switched
            preview?.let { provider?.unbind(it) }
            preview = null
            bind()
            // Camera closed (host in the background): nothing to wait for;
            // the new camera's first frame is still a keyframe on resume.
            if (registry.currentState != Lifecycle.State.RESUMED) switched.countDown()
            Log.i(TAG, "[mob_camera] video facing -> ${MobCameraVideo.facingName(front)}")
        }
        return switched
    }

    /** Records the first failure and starts the teardown; false if already ending. */
    fun fail(
        reason: String,
        detail: String?,
    ): Boolean =
        synchronized(this) {
            if (ending.get()) return false
            failure = reason to detail
            shutdown()
        }

    /**
     * Starts the teardown once (false if it already started): gates frame
     * delivery off now, then unbinds the camera and releases the renderer.
     * awaitDone() returns once everything is released.
     */
    fun shutdown(): Boolean {
        if (!ending.compareAndSet(false, true)) return false
        renderer.closeOutput()
        onMain {
            stopped = true
            host?.removeObserver(hostObserver)
            try {
                preview?.let { provider?.unbind(it) }
            } catch (e: Exception) {
                Log.w(TAG, "[mob_camera] unbind failed: ${e.message}")
            }
            preview = null
            if (registry.currentState.isAtLeast(Lifecycle.State.CREATED)) registry.currentState = Lifecycle.State.DESTROYED
            renderer.release {
                onEnded(this)
                done.countDown()
            }
        }
        return true
    }

    fun awaitDone(ms: Long): Boolean = done.await(ms, TimeUnit.MILLISECONDS)

    private fun pause() {
        if (stopped || registry.currentState != Lifecycle.State.RESUMED) return
        registry.currentState = Lifecycle.State.CREATED
        Log.i(TAG, "[mob_camera] video paused: host activity stopped, camera closed")
    }

    private fun resume() {
        if (stopped) return
        registry.currentState = Lifecycle.State.RESUMED
        renderer.syncOnNextFrame()
        Log.i(TAG, "[mob_camera] video resumed: host activity started")
    }

    private fun onMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) block() else main.post(block)
    }

    // Main thread: the set_video_facing the next bind serves, if any.
    private var switchForNextBind: CountDownLatch? = null

    private fun bind() {
        if (stopped) return
        val p = provider ?: return
        val switched = switchForNextBind
        switchForNextBind = null
        val selector = if (front) CameraSelector.DEFAULT_FRONT_CAMERA else CameraSelector.DEFAULT_BACK_CAMERA
        val lensFacing = if (front) CameraSelector.LENS_FACING_FRONT else CameraSelector.LENS_FACING_BACK
        val info =
            p.availableCameraInfos.firstOrNull { it.lensFacing == lensFacing }
                ?: return onFailed(this, "no_camera", null)
        // Sizes are in the sensor's (landscape) frame: the long edge first.
        val longEdge = maxOf(cfg.width, cfg.height)
        val shortEdge = minOf(cfg.width, cfg.height)
        val wide = longEdge * 3 > shortEdge * 4 + shortEdge / 2
        val builder =
            Preview
                .Builder()
                .setTargetRotation(Surface.ROTATION_0)
                .setResolutionSelector(
                    ResolutionSelector
                        .Builder()
                        .setAspectRatioStrategy(
                            if (wide) AspectRatioStrategy.RATIO_16_9_FALLBACK_AUTO_STRATEGY else AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY,
                        ).setResolutionStrategy(
                            ResolutionStrategy(Size(longEdge, shortEdge), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER),
                        ).build(),
                )
        pickFrameRate(info.supportedFrameRateRanges)?.let { builder.setTargetFrameRate(it) }
        val useCase = builder.build()
        val streamFront = front
        useCase.setSurfaceProvider(renderer.executor) { req -> renderer.onSurfaceRequest(req, streamFront, switched) }
        val camera: Camera =
            try {
                p.bindToLifecycle(this, selector, useCase)
            } catch (e: Exception) {
                return onFailed(this, "camera", "could not bind the camera: ${e.message}")
            }
        preview = useCase
        camera.cameraInfo.cameraState.observe(this) { onCameraState(it) }
        if (host == null) registry.currentState = Lifecycle.State.RESUMED
    }

    // The camera runs at least as fast as the stream; the renderer drops the
    // surplus. Prefer a fixed range (steady timing), the lowest one >= fps.
    private fun pickFrameRate(ranges: Set<Range<Int>>): Range<Int>? =
        ranges
            .filter { it.upper >= cfg.fps }
            .sortedWith(compareBy<Range<Int>> { it.upper }.thenByDescending { it.lower })
            .firstOrNull()

    private fun onCameraState(state: CameraState) {
        val err = state.error ?: return
        Log.w(TAG, "[mob_camera] video camera state ${state.type} error ${err.code} (${err.type})")
        if (err.type == CameraState.ErrorType.CRITICAL) onFailed(this, "camera", "camera error ${err.code}")
    }
}

/** One camera's SurfaceTexture (a new one per CameraX surface request). */
private class CameraInput(
    val texId: Int,
    val surfaceTexture: SurfaceTexture,
    val surface: Surface,
    val bufferSize: Size,
    val front: Boolean,
) {
    @Volatile var rotationDegrees = -1
    var released = false

    // GL thread: whether a frame from this camera reached the encoder yet.
    var encodedOnce = false

    // The set_video_facing waiting for this camera's first keyframe, if any.
    var switchLatch: CountDownLatch? = null

    // GL thread, with the context current.
    fun release() {
        if (released) return
        released = true
        surfaceTexture.setOnFrameAvailableListener(null)
        surface.release()
        surfaceTexture.release()
        GLES20.glDeleteTextures(1, intArrayOf(texId), 0)
    }
}

/**
 * GL thread: owns EGL, the encoder's input Surface, the camera
 * SurfaceTextures and the PreviewView EGL surfaces. The encoder's output is
 * drained on its own thread through MediaCodec's async callback.
 */
internal class VideoRenderer(
    private val pid: Long,
    private val cfg: VideoConfig,
    private val choice: EncoderChoice,
    private val reportError: (String, String?) -> Unit,
) {
    private val glThread = HandlerThread("mob_camera_gl").also { it.start() }
    private val gl = Handler(glThread.looper)
    val executor = Executor { gl.post(it) }
    private val encThread = HandlerThread("mob_camera_enc").also { it.start() }
    private val enc = Handler(encThread.looper)

    private var dpy: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var ctx: EGLContext = EGL14.EGL_NO_CONTEXT
    private var eglConfig: EGLConfig? = null

    // 1x1 pbuffer: keeps the context current for texture work when no window
    // surface is (the encoder's goes first at teardown).
    private var pbuffer: EGLSurface = EGL14.EGL_NO_SURFACE
    private var encoderEgl: EGLSurface = EGL14.EGL_NO_SURFACE
    private var codec: MediaCodec? = null
    private var encoderSurface: Surface? = null
    private var program = 0
    private var aPos = 0
    private var aUv = 0
    private var uTex = 0
    private val quad: FloatBuffer =
        ByteBuffer
            .allocateDirect(16 * 4)
            .order(ByteOrder.nativeOrder())
            .asFloatBuffer()
            .apply {
                put(floatArrayOf(-1f, -1f, 0f, 0f, 1f, -1f, 1f, 0f, -1f, 1f, 0f, 1f, 1f, 1f, 1f, 1f))
                position(0)
            }

    private var current: CameraInput? = null
    private val inputs = mutableListOf<CameraInput>()
    private val previewEgl = HashMap<Any, Pair<PreviewTarget, EGLSurface>>()
    private var previewSeen = -1

    // GL-thread state: ready after setup, releasing once teardown began,
    // released once EGL is gone.
    private var ready = false
    private var releasing = false
    private var released = false
    private var onReleased: (() -> Unit)? = null

    @Volatile private var failed = false

    // Frame/err delivery gate: closed (under the lock) before stop returns.
    private val outputLock = Any()
    private var outputClosed = false

    private val stMatrix = FloatArray(16)
    private val modelMatrix = FloatArray(16)
    private val texMatrix = FloatArray(16)

    // Frame pacing (ns, camera clock).
    private val frameIntervalNs = 1_000_000_000L / cfg.fps
    private var nextFrameNs = 0L
    private var lastPtsNs = 0L

    @Volatile private var syncPending = false
    private var loggedTransform = false

    // Stats (written on the encoder thread, read from the NIF thread).
    val framesEncoded = AtomicLong(0)
    val keyframes = AtomicLong(0)
    val bytesOut = AtomicLong(0)
    val dropped = AtomicLong(0)
    private val fpsLock = Any()
    private var fpsWindowStartMs = 0L
    private var fpsWindowFrames = 0
    private var fpsValue = 0.0
    private var lastFrameMs = 0L

    // SPS/PPS (Annex-B) from the codec-config buffer, prepended to keyframes.
    private var csd: ByteArray? = null

    private val surfaceReturnTimeout =
        Runnable {
            Log.w(TAG, "[mob_camera] camera still holds ${inputs.size} surface(s) after ${SURFACE_RETURN_TIMEOUT_MS}ms; waiting for CameraX")
        }

    // Camera cutover: the presentation time (us) of the first frame a new
    // camera fed the encoder, or -1. Output at or after it is held back until
    // a keyframe, so a new camera's first delivered frame is a sync frame.
    @Volatile private var cutoverPtsUs = -1L

    // set_video_facing waits. Each rides on its own bind's surface provider
    // (CameraInput.switchLatch) and opens with that camera's cutover
    // keyframe; teardown opens all. Guarded by outputLock.
    @Volatile private var cutoverLatch: CountDownLatch? = null
    private val armedSwitches = mutableListOf<CountDownLatch>()

    fun start() {
        gl.post { setup() }
    }

    /** False (and the latch opened) when output is already closed. */
    fun registerSwitch(latch: CountDownLatch): Boolean =
        synchronized(outputLock) {
            if (outputClosed) {
                latch.countDown()
                false
            } else {
                armedSwitches += latch
                true
            }
        }

    // Frames stop now; any pending set_video_facing is released.
    fun closeOutput() {
        synchronized(outputLock) {
            outputClosed = true
            armedSwitches.forEach { it.countDown() }
            armedSwitches.clear()
        }
    }

    /** Tears everything down on the GL thread, then calls onDone (on it). */
    fun release(onDone: () -> Unit) {
        if (!gl.post { beginRelease(onDone) }) onDone()
    }

    fun requestKeyframe() {
        setCodecParam(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
    }

    fun syncOnNextFrame() {
        syncPending = true
    }

    fun setBitrate(bps: Int) {
        setCodecParam(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, bps)
    }

    private fun setCodecParam(
        key: String,
        value: Int,
    ) {
        gl.post {
            try {
                codec?.setParameters(Bundle().apply { putInt(key, value) })
            } catch (e: IllegalStateException) {
                Log.w(TAG, "[mob_camera] setParameters($key) failed: ${e.message}")
            }
        }
    }

    fun fpsMeasured(): Double =
        synchronized(fpsLock) {
            // A stalled (or paused) stream reads as 0, not as its last rate.
            if (SystemClock.elapsedRealtime() - lastFrameMs > 2000) 0.0 else fpsValue
        }

    // ── GL thread ─────────────────────────────────────────────────────────

    // Every step can throw (EGL, codec, shader); any failure reports once and
    // the session's teardown releases whatever was created.
    private fun setup() {
        try {
            initEgl()
            val c = createEncoder()
            codec = c
            val input = c.createInputSurface()
            encoderSurface = input
            encoderEgl = EGL14.eglCreateWindowSurface(dpy, eglConfig, input, intArrayOf(EGL14.EGL_NONE), 0)
            check(encoderEgl != EGL14.EGL_NO_SURFACE) { "eglCreateWindowSurface(encoder): ${EGL14.eglGetError()}" }
            c.start()
            check(EGL14.eglMakeCurrent(dpy, encoderEgl, encoderEgl, ctx)) { "eglMakeCurrent: ${EGL14.eglGetError()}" }
            program = buildProgram()
            aPos = GLES20.glGetAttribLocation(program, "aPos")
            aUv = GLES20.glGetAttribLocation(program, "aUv")
            uTex = GLES20.glGetUniformLocation(program, "uTex")
            ready = true
            Log.i(TAG, "[mob_camera] encoder ${c.name} ${cfg.width}x${cfg.height} started")
        } catch (e: Throwable) {
            fail("encoder", "${e.javaClass.simpleName}: ${e.message}")
        }
    }

    private fun fail(
        reason: String,
        detail: String,
    ) {
        if (failed) return
        failed = true
        reportError(reason, detail)
    }

    private fun initEgl() {
        dpy = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        check(dpy != EGL14.EGL_NO_DISPLAY) { "no EGL display" }
        val version = IntArray(2)
        check(EGL14.eglInitialize(dpy, version, 0, version, 1)) { "eglInitialize: ${EGL14.eglGetError()}" }
        val attribs =
            intArrayOf(
                EGL14.EGL_RED_SIZE, 8,
                EGL14.EGL_GREEN_SIZE, 8,
                EGL14.EGL_BLUE_SIZE, 8,
                EGL14.EGL_ALPHA_SIZE, 8,
                EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT or EGL14.EGL_PBUFFER_BIT,
                EGL_RECORDABLE_ANDROID, 1,
                EGL14.EGL_NONE,
            )
        val configs = arrayOfNulls<EGLConfig>(1)
        val num = IntArray(1)
        check(EGL14.eglChooseConfig(dpy, attribs, 0, configs, 0, 1, num, 0) && num[0] > 0) { "no recordable EGL config" }
        eglConfig = configs[0]
        ctx = EGL14.eglCreateContext(dpy, eglConfig, EGL14.EGL_NO_CONTEXT, intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0)
        check(ctx != EGL14.EGL_NO_CONTEXT) { "eglCreateContext: ${EGL14.eglGetError()}" }
        pbuffer = EGL14.eglCreatePbufferSurface(dpy, eglConfig, intArrayOf(EGL14.EGL_WIDTH, 1, EGL14.EGL_HEIGHT, 1, EGL14.EGL_NONE), 0)
        check(pbuffer != EGL14.EGL_NO_SURFACE) { "eglCreatePbufferSurface: ${EGL14.eglGetError()}" }
    }

    private fun makeCurrentForResources() {
        if (pbuffer != EGL14.EGL_NO_SURFACE) EGL14.eglMakeCurrent(dpy, pbuffer, pbuffer, ctx)
    }

    // Constrained Baseline when the encoder lists it, else Baseline (hardware
    // encoders never use the FMO/ASO/redundant-slice tools that Baseline adds;
    // the SPS constraint_set1 flag is set on output, see patchSps). With and
    // then without a level; never without a profile, since the default profile
    // is device-specific. The SPS is checked again on output.
    private fun createEncoder(): MediaCodec {
        val mime = MediaFormat.MIMETYPE_VIDEO_AVC
        val c = MediaCodec.createByCodecName(choice.name)
        try {
            val profiles =
                if (choice.constrainedBaseline) {
                    listOf(CodecProfileLevel.AVCProfileConstrainedBaseline, CodecProfileLevel.AVCProfileBaseline)
                } else {
                    listOf(CodecProfileLevel.AVCProfileBaseline)
                }
            var last: Exception? = null
            for (profile in profiles) {
                for (withLevel in listOf(true, false)) {
                    val fmt =
                        MediaFormat.createVideoFormat(mime, cfg.width, cfg.height).apply {
                            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                            setInteger(MediaFormat.KEY_BIT_RATE, cfg.bitrate)
                            setInteger(MediaFormat.KEY_FRAME_RATE, cfg.fps)
                            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, cfg.keyframeInterval)
                            setInteger(MediaFormat.KEY_PRIORITY, 0) // real time
                            if (choice.cbr) setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR)
                            if (Build.VERSION.SDK_INT >= 29) setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
                            setInteger(MediaFormat.KEY_PROFILE, profile)
                            if (withLevel) setInteger(MediaFormat.KEY_LEVEL, CodecProfileLevel.AVCLevel31)
                        }
                    try {
                        c.setCallback(encoderCallback, enc)
                        c.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                        Log.i(TAG, "[mob_camera] encoder format $fmt")
                        return c
                    } catch (e: Exception) {
                        last = e
                        Log.w(TAG, "[mob_camera] encoder configure rejected $fmt: ${e.message}")
                        c.reset()
                    }
                }
            }
            throw IllegalStateException("${choice.name} rejected every Baseline configuration: ${last?.message}")
        } catch (e: Exception) {
            c.release()
            throw e
        }
    }

    // switched: the set_video_facing this camera's bind serves, if any.
    fun onSurfaceRequest(
        req: SurfaceRequest,
        front: Boolean,
        switched: CountDownLatch?,
    ) {
        if (!ready || releasing || failed) {
            req.willNotProvideSurface()
            return
        }
        try {
            makeCurrentForResources()
            val tex = IntArray(1)
            GLES20.glGenTextures(1, tex, 0)
            GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, tex[0])
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
            val st = SurfaceTexture(tex[0])
            st.setDefaultBufferSize(req.resolution.width, req.resolution.height)
            val input = CameraInput(tex[0], st, Surface(st), req.resolution, front)
            input.switchLatch = switched
            req.setTransformationInfoListener(executor) { info ->
                input.rotationDegrees = info.rotationDegrees
                Log.i(
                    TAG,
                    "[mob_camera] camera ${MobCameraVideo.facingName(front)} ${req.resolution} rotation ${info.rotationDegrees} " +
                        "cameraTransform ${info.hasCameraTransform()} mirroring ${info.isMirroring}",
                )
            }
            st.setOnFrameAvailableListener({ onFrame(input) }, gl)
            inputs += input
            current = input
            loggedTransform = false
            syncPending = true
            // CameraX is done with the surface once the result arrives (camera
            // switched or unbound): only then is it released.
            req.provideSurface(input.surface, executor) { surfaceReturned(input) }
        } catch (e: Exception) {
            if (!req.isServiced) req.willNotProvideSurface()
            fail("encoder", "camera surface setup failed: ${e.message}")
        }
    }

    private fun surfaceReturned(input: CameraInput) {
        inputs.remove(input)
        if (current === input) current = null
        if (released) return
        makeCurrentForResources()
        input.release()
        if (releasing && inputs.isEmpty()) finishRelease()
    }

    private fun onFrame(input: CameraInput) {
        if (releasing || input.released) return
        try {
            makeCurrentForResources()
            input.surfaceTexture.updateTexImage()
            if (failed || input !== current || input.rotationDegrees < 0) return
            input.surfaceTexture.getTransformMatrix(stMatrix)
            if (!loggedTransform) {
                loggedTransform = true
                Log.i(TAG, "[mob_camera] st matrix ${stMatrix.joinToString(",") { "%.2f".format(java.util.Locale.ROOT, it) }}")
            }
            val sideways = input.rotationDegrees % 180 != 0
            val srcW = if (sideways) input.bufferSize.height else input.bufferSize.width
            val srcH = if (sideways) input.bufferSize.width else input.bufferSize.height

            val ts = input.surfaceTexture.timestamp
            if (shouldEncode(ts)) encodeFrame(input, srcW, srcH, ts)
            drawPreviews(input, srcW, srcH)
        } catch (e: Exception) {
            // A replaced camera's surface may already be abandoned; only the
            // live one's failure ends the stream.
            if (input === current) fail("encoder", "frame render failed: ${e.message}") else Log.w(TAG, "[mob_camera] old camera frame: ${e.message}")
        }
    }

    // Caps the camera rate at cfg.fps: a frame is taken once the next slot
    // is at most half an interval away, and slots advance by one interval.
    private fun shouldEncode(ts: Long): Boolean {
        if (nextFrameNs == 0L || ts - nextFrameNs > frameIntervalNs) nextFrameNs = ts
        if (ts < nextFrameNs - frameIntervalNs / 2) return false
        nextFrameNs += frameIntervalNs
        return true
    }

    private fun encodeFrame(
        input: CameraInput,
        srcW: Int,
        srcH: Int,
        ts: Long,
    ) {
        EGL14.eglMakeCurrent(dpy, encoderEgl, encoderEgl, ctx)
        GLES20.glViewport(0, 0, cfg.width, cfg.height)
        // The camera transform mirrors the front camera; the stream is not mirrored.
        draw(input, srcW, srcH, cfg.width, cfg.height, mirror = input.front)
        if (syncPending) {
            syncPending = false
            try {
                codec?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) })
            } catch (e: IllegalStateException) {
                Log.w(TAG, "[mob_camera] sync-frame request failed: ${e.message}")
            }
        }
        val pts = if (ts > lastPtsNs) ts else lastPtsNs + 1_000
        lastPtsNs = pts
        if (!input.encodedOnce) {
            input.encodedOnce = true
            cutoverLatch = input.switchLatch
            cutoverPtsUs = pts / 1000
        }
        EGLExt.eglPresentationTimeANDROID(dpy, encoderEgl, pts)
        if (!EGL14.eglSwapBuffers(dpy, encoderEgl)) {
            dropped.incrementAndGet()
            Log.w(TAG, "[mob_camera] encoder swap failed: ${EGL14.eglGetError()}")
        }
    }

    private fun drawPreviews(
        input: CameraInput,
        srcW: Int,
        srcH: Int,
    ) {
        syncPreviews()
        for ((_, pair) in previewEgl) {
            val (target, surf) = pair
            if (!EGL14.eglMakeCurrent(dpy, surf, surf, ctx)) continue
            GLES20.glViewport(0, 0, target.width, target.height)
            // Keep the camera transform's mirror for the front camera (selfie view).
            draw(input, srcW, srcH, target.width, target.height, mirror = false)
            EGL14.eglSwapBuffers(dpy, surf)
        }
    }

    /** Blocks the caller until the GL thread has dropped detached previews. */
    fun syncPreviewsBlocking() {
        if (Looper.myLooper() == gl.looper) return syncPreviews()
        val done = CountDownLatch(1)
        val posted =
            gl.post {
                try {
                    syncPreviews()
                } catch (e: Exception) {
                    Log.w(TAG, "[mob_camera] preview sync failed: ${e.message}")
                } finally {
                    done.countDown()
                }
            }
        if (posted) done.await(500, TimeUnit.MILLISECONDS)
    }

    private fun syncPreviews() {
        val version = MobCameraVideo.previewVersion.get()
        if (!ready || releasing || version == previewSeen) return
        previewSeen = version
        val wanted = MobCameraVideo.previews
        val it = previewEgl.entries.iterator()
        while (it.hasNext()) {
            val entry = it.next()
            val pair = entry.value
            val target = wanted[entry.key]
            if (target == null || target.surface !== pair.first.surface) {
                makeCurrentForResources()
                EGL14.eglDestroySurface(dpy, pair.second)
                it.remove()
            } else if (target !== pair.first) {
                entry.setValue(target to pair.second)
            }
        }
        for ((key, target) in wanted) {
            if (previewEgl.containsKey(key) || !target.surface.isValid) continue
            val surf = EGL14.eglCreateWindowSurface(dpy, eglConfig, target.surface, intArrayOf(EGL14.EGL_NONE), 0)
            if (surf == EGL14.EGL_NO_SURFACE) {
                Log.w(TAG, "[mob_camera] preview eglCreateWindowSurface failed: ${EGL14.eglGetError()}")
                continue
            }
            // Never let a preview's vsync pace the encoder.
            EGL14.eglMakeCurrent(dpy, surf, surf, ctx)
            EGL14.eglSwapInterval(dpy, 0)
            previewEgl[key] = target to surf
        }
    }

    // Aspect-fill: the upright source (srcW x srcH) is centre-cropped to the
    // destination's aspect, optionally mirrored, then sampled through the
    // SurfaceTexture matrix (which rotates sensor buffers upright).
    private fun draw(
        input: CameraInput,
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int,
        mirror: Boolean,
    ) {
        val srcAspect = srcW.toFloat() / srcH
        val dstAspect = dstW.toFloat() / dstH
        var sx = 1f
        var sy = 1f
        if (srcAspect > dstAspect) sx = dstAspect / srcAspect else sy = srcAspect / dstAspect
        Matrix.setIdentityM(modelMatrix, 0)
        Matrix.translateM(modelMatrix, 0, 0.5f, 0.5f, 0f)
        Matrix.scaleM(modelMatrix, 0, if (mirror) -sx else sx, sy, 1f)
        Matrix.translateM(modelMatrix, 0, -0.5f, -0.5f, 0f)
        Matrix.multiplyMM(texMatrix, 0, stMatrix, 0, modelMatrix, 0)

        GLES20.glUseProgram(program)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, input.texId)
        GLES20.glUniformMatrix4fv(uTex, 1, false, texMatrix, 0)
        quad.position(0)
        GLES20.glVertexAttribPointer(aPos, 2, GLES20.GL_FLOAT, false, 16, quad)
        GLES20.glEnableVertexAttribArray(aPos)
        quad.position(2)
        GLES20.glVertexAttribPointer(aUv, 2, GLES20.GL_FLOAT, false, 16, quad)
        GLES20.glEnableVertexAttribArray(aUv)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
    }

    private fun buildProgram(): Int {
        val shaders = mutableListOf<Int>()

        fun shader(
            type: Int,
            src: String,
        ): Int {
            val s = GLES20.glCreateShader(type)
            check(s != 0) { "glCreateShader: ${GLES20.glGetError()}" }
            shaders += s
            GLES20.glShaderSource(s, src)
            GLES20.glCompileShader(s)
            val ok = IntArray(1)
            GLES20.glGetShaderiv(s, GLES20.GL_COMPILE_STATUS, ok, 0)
            check(ok[0] != 0) { "shader: ${GLES20.glGetShaderInfoLog(s)}" }
            return s
        }
        val p = GLES20.glCreateProgram()
        try {
            check(p != 0) { "glCreateProgram: ${GLES20.glGetError()}" }
            GLES20.glAttachShader(p, shader(GLES20.GL_VERTEX_SHADER, VERTEX_SHADER))
            GLES20.glAttachShader(p, shader(GLES20.GL_FRAGMENT_SHADER, FRAGMENT_SHADER))
            GLES20.glLinkProgram(p)
            val ok = IntArray(1)
            GLES20.glGetProgramiv(p, GLES20.GL_LINK_STATUS, ok, 0)
            check(ok[0] != 0) { "link: ${GLES20.glGetProgramInfoLog(p)}" }
            return p
        } catch (e: Exception) {
            if (p != 0) GLES20.glDeleteProgram(p)
            throw e
        } finally {
            shaders.forEach { GLES20.glDeleteShader(it) } // freed with the program
        }
    }

    // Teardown, step 1 (GL thread): stop drawing, stop + release the codec and
    // join its callback thread (no output callback runs after this), drop the
    // window surfaces. The camera inputs stay until CameraX returns them.
    private fun beginRelease(onDone: () -> Unit) {
        if (releasing) return
        releasing = true
        onReleased = onDone
        current = null
        codec?.let {
            try {
                it.stop()
            } catch (_: Exception) {
            }
            try {
                it.release()
            } catch (_: Exception) {
            }
        }
        codec = null
        encThread.quitSafely()
        try {
            encThread.join(1_000)
        } catch (_: InterruptedException) {
        }
        if (dpy != EGL14.EGL_NO_DISPLAY) {
            makeCurrentForResources()
            for ((_, pair) in previewEgl) EGL14.eglDestroySurface(dpy, pair.second)
            previewEgl.clear()
            if (encoderEgl != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(dpy, encoderEgl)
        }
        encoderEgl = EGL14.EGL_NO_SURFACE
        encoderSurface?.release()
        encoderSurface = null
        if (inputs.isEmpty()) finishRelease() else gl.postDelayed(surfaceReturnTimeout, SURFACE_RETURN_TIMEOUT_MS)
    }

    // Teardown, step 2: every camera surface is back; free the textures, EGL
    // and the GL thread.
    private fun finishRelease() {
        if (released) return
        released = true
        gl.removeCallbacks(surfaceReturnTimeout)
        if (dpy != EGL14.EGL_NO_DISPLAY) {
            makeCurrentForResources()
            inputs.forEach { it.release() }
            if (program != 0) GLES20.glDeleteProgram(program)
            EGL14.eglMakeCurrent(dpy, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
            if (pbuffer != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(dpy, pbuffer)
            if (ctx != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(dpy, ctx)
            EGL14.eglTerminate(dpy)
        }
        inputs.clear()
        program = 0
        pbuffer = EGL14.EGL_NO_SURFACE
        ctx = EGL14.EGL_NO_CONTEXT
        dpy = EGL14.EGL_NO_DISPLAY
        glThread.quitSafely()
        onReleased?.invoke()
        onReleased = null
    }

    // ── Encoder thread ────────────────────────────────────────────────────

    private val encoderCallback =
        object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(
                codec: MediaCodec,
                index: Int,
            ) = Unit // Surface input.

            override fun onOutputBufferAvailable(
                codec: MediaCodec,
                index: Int,
                info: MediaCodec.BufferInfo,
            ) {
                try {
                    val buf = codec.getOutputBuffer(index)
                    if (buf != null && info.size > 0) {
                        buf.position(info.offset)
                        buf.limit(info.offset + info.size)
                        val bytes = ByteArray(info.size)
                        buf.get(bytes)
                        if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                            acceptCsd(bytes)
                        } else if (csd != null) {
                            deliver(bytes, info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0, info.presentationTimeUs)
                        }
                    }
                    codec.releaseOutputBuffer(index, false)
                } catch (e: IllegalStateException) {
                    // Codec stopped under us (stream stopping).
                }
            }

            override fun onError(
                codec: MediaCodec,
                e: MediaCodec.CodecException,
            ) {
                Log.e(TAG, "[mob_camera] encoder error ${e.diagnosticInfo}")
                fail("encoder", e.diagnosticInfo)
            }

            override fun onOutputFormatChanged(
                codec: MediaCodec,
                format: MediaFormat,
            ) {
                Log.i(TAG, "[mob_camera] encoder output format $format")
                // Some encoders only report SPS/PPS here, never as a config buffer.
                if (csd == null) {
                    val sps = format.getByteBuffer("csd-0")
                    val pps = format.getByteBuffer("csd-1")
                    if (sps != null && pps != null) {
                        val out = ByteArray(sps.remaining() + pps.remaining())
                        sps.duplicate().get(out, 0, sps.remaining())
                        pps.duplicate().get(out, sps.remaining(), pps.remaining())
                        acceptCsd(out)
                    }
                }
            }
        }

    // The stream must stay Baseline whatever the encoder was configured with:
    // a non-Baseline SPS ends the stream before any frame goes out.
    private fun acceptCsd(bytes: ByteArray) {
        val profile = spsProfile(bytes)
        if (profile != null && profile != PROFILE_IDC_BASELINE) {
            fail("encoder", "${choice.name} produced H264 profile_idc $profile, not Baseline")
            return
        }
        patchSps(bytes)
        csd = bytes
    }

    private fun deliver(
        au: ByteArray,
        keyframe: Boolean,
        ptsUs: Long,
    ) {
        if (failed) return
        var cutover = false
        val cut = cutoverPtsUs
        if (cut >= 0 && ptsUs >= cut) {
            if (!keyframe) {
                // New camera, no sync frame yet: hold it back and ask again.
                dropped.incrementAndGet()
                requestKeyframe()
                return
            }
            cutoverPtsUs = -1
            cutover = true
        }
        val out =
            if (keyframe) {
                if (hasNal(au, NAL_SPS)) {
                    val profile = spsProfile(au)
                    if (profile != null && profile != PROFILE_IDC_BASELINE) {
                        fail("encoder", "${choice.name} produced H264 profile_idc $profile, not Baseline")
                        return
                    }
                    au.also { patchSps(it) }
                } else {
                    csd!! + au
                }
            } else {
                au
            }
        synchronized(outputLock) {
            if (outputClosed) return
            framesEncoded.incrementAndGet()
            if (keyframe) keyframes.incrementAndGet()
            bytesOut.addAndGet(out.size.toLong())
            val now = SystemClock.elapsedRealtime()
            synchronized(fpsLock) {
                if (fpsWindowStartMs == 0L || now - lastFrameMs > 2000) {
                    fpsWindowStartMs = now
                    fpsWindowFrames = 0
                }
                fpsWindowFrames++
                lastFrameMs = now
                val elapsed = now - fpsWindowStartMs
                if (elapsed >= 1000) {
                    fpsValue = fpsWindowFrames * 1000.0 / elapsed
                    fpsWindowStartMs = now
                    fpsWindowFrames = 0
                }
            }
            MobCameraBridge.nativeDeliverVideoFrame(pid, out, keyframe, cfg.width, cfg.height, ptsUs / 1000)
        }
        if (cutover) {
            cutoverLatch?.let {
                it.countDown()
                synchronized(outputLock) { armedSwitches.remove(it) }
            }
            cutoverLatch = null
        }
    }

    companion object {
        private const val EGL_RECORDABLE_ANDROID = 0x3142
        private const val NAL_SPS = 7
        private const val PROFILE_IDC_BASELINE = 66

        private const val VERTEX_SHADER =
            "uniform mat4 uTex;\n" +
                "attribute vec4 aPos;\n" +
                "attribute vec4 aUv;\n" +
                "varying vec2 vUv;\n" +
                "void main() {\n" +
                "  gl_Position = aPos;\n" +
                "  vUv = (uTex * aUv).xy;\n" +
                "}\n"

        private const val FRAGMENT_SHADER =
            "#extension GL_OES_EGL_image_external : require\n" +
                "precision mediump float;\n" +
                "varying vec2 vUv;\n" +
                "uniform samplerExternalOES sTex;\n" +
                "void main() {\n" +
                "  gl_FragColor = texture2D(sTex, vUv);\n" +
                "}\n"

        // Offsets of each NAL header byte in an Annex-B buffer.
        private fun nalHeaders(b: ByteArray): List<Int> {
            val out = ArrayList<Int>(4)
            var i = 0
            while (i + 3 < b.size) {
                if (b[i].toInt() == 0 && b[i + 1].toInt() == 0) {
                    if (b[i + 2].toInt() == 1) {
                        out += i + 3
                        i += 3
                        continue
                    }
                    if (b[i + 2].toInt() == 0 && b[i + 3].toInt() == 1) {
                        out += i + 4
                        i += 4
                        continue
                    }
                }
                i++
            }
            return out
        }

        private fun hasNal(
            b: ByteArray,
            type: Int,
        ) = nalHeaders(b).any { it < b.size && (b[it].toInt() and 0x1f) == type }

        // profile_idc of the first SPS, or null when there is none.
        private fun spsProfile(b: ByteArray): Int? =
            nalHeaders(b)
                .firstOrNull { it + 1 < b.size && (b[it].toInt() and 0x1f) == NAL_SPS }
                ?.let { b[it + 1].toInt() and 0xff }

        // Baseline SPS (profile_idc 66) gets constraint_set1_flag, making it
        // Constrained Baseline (profile-level-id 42e0xx/42c0xx), which WebRTC
        // and browsers negotiate. The flag byte follows profile_idc directly
        // (fixed-length, no emulation-prevention between them).
        fun patchSps(b: ByteArray) {
            for (h in nalHeaders(b)) {
                if (h + 2 < b.size && (b[h].toInt() and 0x1f) == NAL_SPS && (b[h + 1].toInt() and 0xff) == PROFILE_IDC_BASELINE) {
                    b[h + 2] = (b[h + 2].toInt() or 0x40).toByte()
                }
            }
        }
    }
}

// ── MobCamera.PreviewView ──────────────────────────────────────────────────

/**
 * The generated registration's factory: mob_dev calls it with the props and
 * the host's native event sender (typed in the host package, hence `Any?`).
 * The view sends no events.
 */
@Composable
fun MobCameraPreviewView(
    props: Map<String, Any?>,
    @Suppress("UNUSED_PARAMETER") send: Any?,
) {
    MobCameraPreviewView(props)
}

@Composable
fun MobCameraPreviewView(props: Map<String, Any?>) {
    val w = (props["width"] as? Number)?.toFloat()
    val h = (props["height"] as? Number)?.toFloat()
    val modifier = if (w != null && h != null) Modifier.size(w.dp, h.dp) else Modifier.fillMaxSize()
    // clipToBounds: a SurfaceView otherwise draws past its declared bounds.
    Box(modifier = modifier.clipToBounds()) {
        AndroidView(factory = { ctx -> CameraPreviewLayout(ctx) }, modifier = Modifier.fillMaxSize())
    }
}

/**
 * A SurfaceView the stream renderer draws the camera into (aspect-fill,
 * mirrored for the front camera). Black while no stream runs.
 */
internal class CameraPreviewLayout(
    context: Context,
) : FrameLayout(context),
    SurfaceHolder.Callback {
    private val surfaceView = SurfaceView(context)

    init {
        setBackgroundColor(android.graphics.Color.BLACK)
        // A self-view usually sits as a PiP over a full-screen remote
        // MobWebrtc.VideoView, itself a SurfaceView: two default SurfaceViews
        // have no defined order and the remote one covered the PiP. The media
        // overlay layer puts this surface above regular SurfaceViews while
        // staying below the window, so UI drawn over the PiP still shows. (A
        // TextureView would also work but adds a composition copy per frame.)
        surfaceView.setZOrderMediaOverlay(true)
        surfaceView.holder.addCallback(this)
        addView(surfaceView, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
    }

    override fun surfaceCreated(holder: SurfaceHolder) = Unit

    override fun surfaceChanged(
        holder: SurfaceHolder,
        format: Int,
        width: Int,
        height: Int,
    ) {
        MobCameraVideo.previewAttached(this, PreviewTarget(holder.surface, width, height))
        Log.i(TAG, "[mob_camera] preview surface ${width}x$height")
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        MobCameraVideo.previewDetached(this)
    }
}
