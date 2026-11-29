/* mob_camera_nif — iOS camera tier-1/2 plugin NIF (Objective-C).
 *
 * Extracted from mob-core ios/mob_nif.m: UIImagePickerController capture, a
 * shared AVCaptureSession for live preview + frame streaming (vImage resize +
 * BGRA->RGB f32) + the hardware H264 video stream (VideoToolbox), the
 * MobCamera.PreviewView native view, and the :camera permission flow.
 * Self-contained — core's
 * mob_send2 / mob_root_vc are private statics, so this ships its own
 * (cam_send2 / cam_root_vc); the :camera permission handler registers with
 * core's runtime permission registry (mob_register_permission_handler, an
 * exported core symbol linked into the same static binary). Compiled as ObjC
 * (-fobjc-arc) via the plugin objc-NIF path (manifest lang: :objc).
 *
 * g_preview_session is intentionally a non-static global so core's
 * Mob.UI.camera_preview renderer can `extern` and display it.
 */
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <VideoToolbox/VideoToolbox.h>
#include <erl_nif.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <time.h>

/* Defined in core mob's ios/mob_nif.m, linked into the same static binary. */
extern void mob_register_permission_handler(const char *cap, void (*fn)(ErlNifPid));

// Self-contained {atom, atom} send (core's mob_send2 is a private static).
static void cam_send2(const ErlNifPid *pid, const char *a1, const char *a2) {
  ErlNifEnv *e = enif_alloc_env();
  ERL_NIF_TERM msg = enif_make_tuple2(e, enif_make_atom(e, a1), enif_make_atom(e, a2));
  enif_send(NULL, (ErlNifPid *)pid, e, msg);
  enif_free_env(e);
}

// Root view controller for presenting the capture picker (core's mob_root_vc
// is a private static).
static UIViewController *cam_root_vc(void) {
  for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
    if ([scene isKindOfClass:[UIWindowScene class]]) {
      UIWindowScene *ws = (UIWindowScene *)scene;
      UIWindow *w = ws.keyWindow ?: ws.windows.firstObject;
      if (w.rootViewController)
        return w.rootViewController;
    }
  }
  return nil;
}

// ── :camera permission (registered with core's registry at NIF load) ──────
static void cam_send_permission(ErlNifPid pid, const char *status) {
  ErlNifEnv *e = enif_alloc_env();
  ERL_NIF_TERM msg = enif_make_tuple3(e, enif_make_atom(e, "permission"),
                                      enif_make_atom(e, "camera"), enif_make_atom(e, status));
  enif_send(NULL, &pid, e, msg);
  enif_free_env(e);
}

static void mob_camera_request_permission(ErlNifPid pid) {
  [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                           completionHandler:^(BOOL granted) {
                             cam_send_permission(pid, granted ? "granted" : "denied");
                           }];
}

// ── Camera capture ────────────────────────────────────────────────────────

@interface MobCameraDelegate
    : NSObject <UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@property(nonatomic) ErlNifPid pid;
@property(nonatomic) BOOL isVideo;
@end

static MobCameraDelegate *g_camera_delegate = nil;

@implementation MobCameraDelegate
- (void)imagePickerController:(UIImagePickerController *)picker
    didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    [picker dismissViewControllerAnimated:YES completion:nil];
    ErlNifPid p = self.pid;
    BOOL isVid = self.isVideo;
    g_camera_delegate = nil;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      ErlNifEnv *e = enif_alloc_env();
      ERL_NIF_TERM msg;
      if (!isVid) {
          UIImage *img = info[UIImagePickerControllerOriginalImage];
          NSString *tmp = [NSTemporaryDirectory()
              stringByAppendingPathComponent:[NSString stringWithFormat:@"mob_photo_%@.jpg",
                                                                        [NSUUID UUID].UUIDString]];
          [UIImageJPEGRepresentation(img, 0.9) writeToFile:tmp atomically:YES];
          const char *path = tmp.UTF8String;
          ErlNifBinary pbin;
          enif_alloc_binary(strlen(path), &pbin);
          memcpy(pbin.data, path, strlen(path));
          ERL_NIF_TERM keys[3] = {enif_make_atom(e, "path"), enif_make_atom(e, "width"),
                                  enif_make_atom(e, "height")};
          ERL_NIF_TERM vals[3] = {enif_make_binary(e, &pbin), enif_make_int(e, (int)img.size.width),
                                  enif_make_int(e, (int)img.size.height)};
          ERL_NIF_TERM map;
          enif_make_map_from_arrays(e, keys, vals, 3, &map);
          msg = enif_make_tuple3(e, enif_make_atom(e, "camera"), enif_make_atom(e, "photo"), map);
      } else {
          NSURL *url = info[UIImagePickerControllerMediaURL];
          NSString *tmp = [NSTemporaryDirectory()
              stringByAppendingPathComponent:[NSString stringWithFormat:@"mob_video_%@.mp4",
                                                                        [NSUUID UUID].UUIDString]];
          double duration = 0.0;
          if (url && [[NSFileManager defaultManager] copyItemAtPath:url.path toPath:tmp error:nil]) {
              CMTime t = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:tmp] options:nil].duration;
              if (CMTIME_IS_NUMERIC(t)) duration = CMTimeGetSeconds(t);
          }
          const char *path = tmp.UTF8String;
          ErlNifBinary pbin;
          enif_alloc_binary(strlen(path), &pbin);
          memcpy(pbin.data, path, strlen(path));
          ERL_NIF_TERM keys[2] = {enif_make_atom(e, "path"), enif_make_atom(e, "duration")};
          ERL_NIF_TERM vals[2] = {enif_make_binary(e, &pbin), enif_make_double(e, duration)};
          ERL_NIF_TERM map;
          enif_make_map_from_arrays(e, keys, vals, 2, &map);
          msg = enif_make_tuple3(e, enif_make_atom(e, "camera"), enif_make_atom(e, "video"), map);
      }
      enif_send(NULL, &p, e, msg);
      enif_free_env(e);
    });
}
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
    cam_send2(&_pid, "camera", "cancelled");
    g_camera_delegate = nil;
}
@end

static void present_image_picker(ErlNifPid pid, UIImagePickerControllerSourceType src,
                                 UIImagePickerControllerCameraCaptureMode mode, int max_sec) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (![UIImagePickerController isSourceTypeAvailable:src]) {
          cam_send2(&pid, "camera", "not_available");
          return;
      }
      UIImagePickerController *picker = [[UIImagePickerController alloc] init];
      picker.sourceType = src;
      // mediaTypes first: setting a capture mode the media types don't allow
      // (video, with the default image-only types) throws and aborts the app.
      if (mode == UIImagePickerControllerCameraCaptureModeVideo) {
          picker.mediaTypes = @[ UTTypeMovie.identifier ];
          if (max_sec > 0) picker.videoMaximumDuration = max_sec;
      }
      picker.cameraCaptureMode = mode;
      g_camera_delegate = [[MobCameraDelegate alloc] init];
      g_camera_delegate.pid = pid;
      g_camera_delegate.isVideo = (mode == UIImagePickerControllerCameraCaptureModeVideo);
      picker.delegate = g_camera_delegate;

      [cam_root_vc() presentViewController:picker animated:YES completion:nil];
    });
}

static ERL_NIF_TERM nif_camera_capture_photo(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifPid pid;
    enif_self(env, &pid);
    present_image_picker(pid, UIImagePickerControllerSourceTypeCamera,
                         UIImagePickerControllerCameraCaptureModePhoto, 0);
    return enif_make_atom(env, "ok");
}

static ERL_NIF_TERM nif_camera_capture_video(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifPid pid;
    enif_self(env, &pid);
    int max_sec = 60;
    enif_get_int(env, argv[0], &max_sec);
    present_image_picker(pid, UIImagePickerControllerSourceTypeCamera,
                         UIImagePickerControllerCameraCaptureModeVideo, max_sec);
    return enif_make_atom(env, "ok");
}

// ── Camera preview ────────────────────────────────────────────────────────

// One shared AVCaptureSession per app — iOS won't allow two sessions on
// the same physical camera, and a single session can carry multiple
// outputs (preview layer + AVCaptureVideoDataOutput). Both
// `start_preview` and `start_frame_stream` configure this same session;
// the serial queue serializes all mutation so they can be called in
// either order.
AVCaptureSession *g_preview_session = nil; // exported name preserved for SwiftUI
static AVCaptureDeviceInput *g_camera_input = nil;
static NSString *g_camera_facing = nil;
static dispatch_queue_t g_camera_queue = NULL;

// Frame-stream output + delegate globals — declared here (rather than next
// to MobFrameDelegate below) because nif_camera_stop_preview must nil them
// out alongside the preview-session globals above.
@class MobFrameDelegate;
static AVCaptureVideoDataOutput *g_frame_output = nil;
static MobFrameDelegate *g_frame_delegate = nil;

static dispatch_queue_t mob_camera_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      g_camera_queue = dispatch_queue_create("io.mob.camera.config", DISPATCH_QUEUE_SERIAL);
    });
    return g_camera_queue;
}

// start_preview/2 asked for the session (until stop_preview/1). With neither
// it nor a frame stream, stopping the video stream releases the camera.
static BOOL g_preview_requested = NO; // mob_camera_queue() only

// What MobCamera.PreviewView shows: the shared session and its facing, copied
// from mob_camera_queue() under a lock so the main thread can read them
// without racing the queue's writes to g_preview_session / g_camera_facing.
static os_unfair_lock g_view_lock = OS_UNFAIR_LOCK_INIT;
static AVCaptureSession *g_view_session = nil;
static NSString *g_view_facing = nil;

// mob_camera_queue() only. Publish the session state, then tell the preview
// views (MobCamera.PreviewView and core's camera_preview) on the main queue.
static void mob_camera_publish_session(void) {
    os_unfair_lock_lock(&g_view_lock);
    g_view_session = g_preview_session;
    g_view_facing = g_camera_facing;
    os_unfair_lock_unlock(&g_view_lock);
    dispatch_async(dispatch_get_main_queue(), ^{
      [[NSNotificationCenter defaultCenter] postNotificationName:@"MobCameraSessionChanged"
                                                          object:nil];
    });
}

// The video stream (below) is torn down before the session it feeds from.
static void mob_video_teardown(void);
static void mob_video_input_changed(void);
static BOOL mob_video_streaming(void);

// mob_camera_queue() only. Discard the shared session and every global that
// names a part of it. Leaving any of them non-nil means the next
// ensure_session's fast path (`g_camera_input && [g_camera_facing
// isEqualToString:facing]`) matches an input that belonged to the discarded
// session and returns YES without adding an input to the new one — a silent
// black preview (MOB-67).
static void mob_camera_drop_session(void) {
    mob_video_teardown();
    AVCaptureSession *old = g_preview_session;
    g_preview_session = nil;
    g_camera_input = nil;
    g_camera_facing = nil;
    g_frame_output = nil;
    g_frame_delegate = nil;
    g_preview_requested = NO;
    mob_camera_publish_session();
    // Stop the session off the camera queue so we don't block it.
    if (old)
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
          [old stopRunning];
        });
}

// Configure session input for the requested facing. Idempotent — if the
// facing already matches, leaves the input alone. Must be called from
// the serial camera queue. Every input swap of the shared session goes
// through here — start_preview, start_frame_stream, set_video_facing — so a
// running video stream is reconfigured for the new camera here
// (mob_video_input_changed), whoever asked for the swap.
static BOOL mob_camera_ensure_session(NSString *facing) {
    if (!g_preview_session) {
        g_preview_session = [[AVCaptureSession alloc] init];
        g_preview_session.sessionPreset = AVCaptureSessionPresetHigh;
        NSLog(@"[mob/camera] created shared AVCaptureSession");
    }
    if (g_camera_input && [g_camera_facing isEqualToString:facing]) {
        return YES;
    }

    AVCaptureDevicePosition position = [facing isEqualToString:@"front"]
                                           ? AVCaptureDevicePositionFront
                                           : AVCaptureDevicePositionBack;
    AVCaptureDevice *device =
        [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                           mediaType:AVMediaTypeVideo
                                            position:position];
    if (!device) {
        NSLog(@"[mob/camera] no camera device for facing=%@", facing);
        return NO;
    }
    NSError *err = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&err];
    if (!input) {
        NSLog(@"[mob/camera] AVCaptureDeviceInput failed: %@", err);
        return NO;
    }

    AVCaptureDeviceInput *old = g_camera_input;
    [g_preview_session beginConfiguration];
    if (old)
        [g_preview_session removeInput:old];
    BOOL added = [g_preview_session canAddInput:input];
    if (added) {
        [g_preview_session addInput:input];
        g_camera_input = input;
        g_camera_facing = [facing copy];
        NSLog(@"[mob/camera] added input facing=%@", facing);
    } else {
        NSLog(@"[mob/camera] canAddInput=NO for facing=%@", facing);
        // Keep the camera the session had rather than leaving it without one.
        if (old && [g_preview_session canAddInput:old])
            [g_preview_session addInput:old];
        else
            g_camera_input = nil;
    }
    [g_preview_session commitConfiguration];
    // Removing an input remakes the outputs' connections, even when the old
    // camera went back in.
    if (added || old)
        mob_video_input_changed();
    return added;
}

static ERL_NIF_TERM nif_camera_start_preview(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary bin;
    NSString *facing = @"back";
    if (enif_inspect_binary(env, argv[0], &bin) ||
        enif_inspect_iolist_as_binary(env, argv[0], &bin)) {
        NSString *json = [[NSString alloc] initWithBytes:bin.data
                                                  length:bin.size
                                                encoding:NSUTF8StringEncoding];
        NSDictionary *opts =
            [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                            options:0
                                              error:nil];
        if ([opts[@"facing"] isEqualToString:@"front"])
            facing = @"front";
    }

    dispatch_async(mob_camera_queue(), ^{
      if (!mob_camera_ensure_session(facing))
          return;
      g_preview_requested = YES;
      if (!g_preview_session.isRunning) {
          [g_preview_session startRunning];
          NSLog(@"[mob/camera] session startRunning (from preview)");
      }
      mob_camera_publish_session();
    });
    return enif_make_atom(env, "ok");
}

static ERL_NIF_TERM nif_camera_stop_preview(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    // Teardown must run on mob_camera_queue() — the same serial queue
    // mob_camera_ensure_session and start_frame_stream mutate g_camera_input/
    // g_camera_facing/g_frame_output/g_frame_delegate on. Running it on the
    // main queue instead (as before) raced those mutations (MOB-67; see
    // mob_camera_drop_session). A running video stream keeps the camera: it
    // releases it when it stops.
    dispatch_async(mob_camera_queue(), ^{
      if (mob_video_streaming())
          g_preview_requested = NO;
      else
          mob_camera_drop_session();
    });
    return enif_make_atom(env, "ok");
}

// ── Camera frame stream ───────────────────────────────────────────────────
// Delivers per-frame pixel data to a BEAM process as messages of shape:
//
//   {camera, frame, #{bytes, width, height, format, timestamp_ms, dropped}}
//
// The capture session here is independent of the preview session — they
// each own their own AVCaptureDeviceInput on the same camera device (an
// arrangement AVFoundation allows). This means start_frame_stream can run
// headlessly (no visible preview) and start_preview can run without ML
// inference. The two compose cleanly when both are active.
//
// vImage handles resize + format conversion on the capture queue so the
// BEAM mailbox never sees raw camera buffers. Late frames are discarded
// at the AVFoundation layer (alwaysDiscardsLateVideoFrames=YES is the
// iOS default and we leave it on); throttle_ms adds an additional
// software gate when callers want a slower delivery rate than the
// camera's native 30fps.
//
// Native mode (Elixir `width: nil, height: nil`, sent as JSON null) skips
// the crop + resize: frames are delivered at the capture buffer's own size,
// which is already portrait because the connection's 90° rotation physically
// rotates the buffer.

// Per-frame pixel cap (~4 MP = 2048×2048) keeping the BEAM mailbox bounded.
#define MOB_FRAME_MAX_PIXELS (4 * 1024 * 1024)

@interface MobFrameDelegate : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@end

@implementation MobFrameDelegate {
    ErlNifPid _receiver_pid;
    int _target_width;
    int _target_height;
    BOOL _native;
    NSString *_format;
    int _throttle_ms;
    uint64_t _last_delivered_ms;
    uint64_t _dropped_count;
}

- (instancetype)initWithPid:(ErlNifPid)pid
                      width:(int)width
                     height:(int)height
                     native:(BOOL)native
                     format:(NSString *)format
                 throttleMs:(int)throttleMs {
    if ((self = [super init])) {
        _receiver_pid = pid;
        _target_width = width;
        _target_height = height;
        _native = native;
        _format = format;
        _throttle_ms = throttleMs;
        _last_delivered_ms = 0;
        _dropped_count = 0;
    }
    return self;
}

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection {
    uint64_t now_ms = (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000.0);

    // Software-side throttle: gate at most one frame per `throttle_ms`.
    // Frames arriving faster get counted in `dropped` for visibility.
    if (_throttle_ms > 0 && (now_ms - _last_delivered_ms) < (uint64_t)_throttle_ms) {
        _dropped_count++;
        return;
    }

    CVPixelBufferRef pixbuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixbuf) {
        _dropped_count++;
        return;
    }

    CVPixelBufferLockBaseAddress(pixbuf, kCVPixelBufferLock_ReadOnly);

    size_t src_w = CVPixelBufferGetWidth(pixbuf);
    size_t src_h = CVPixelBufferGetHeight(pixbuf);
    void *src_base = CVPixelBufferGetBaseAddress(pixbuf);
    size_t src_stride = CVPixelBufferGetBytesPerRow(pixbuf);

    // Destination size. Native mode keeps the buffer's own (portrait)
    // dimensions, only downscaling — aspect kept — past the ~4 MP cap.
    int dst_w = _target_width;
    int dst_h = _target_height;
    if (_native) {
        dst_w = (int)src_w;
        dst_h = (int)src_h;
        double pixels = (double)src_w * (double)src_h;
        if (pixels > MOB_FRAME_MAX_PIXELS) {
            double s = sqrt(MOB_FRAME_MAX_PIXELS / pixels);
            dst_w = MAX(1, (int)((double)src_w * s));
            dst_h = MAX(1, (int)((double)src_h * s));
        }
    }
    if (dst_w <= 0 || dst_h <= 0 || src_w == 0 || src_h == 0) {
        CVPixelBufferUnlockBaseAddress(pixbuf, kCVPixelBufferLock_ReadOnly);
        _dropped_count++;
        return;
    }

    // Center-crop the source to the destination aspect ratio so the
    // resize doesn't squash a 16:9 camera frame into a 1:1 tensor.
    // For a 1920×1080 source and a 640×640 destination: take a centered
    // 1080×1080 square (cuts 420 px from each side), then scale to
    // 640×640. Native mode always keeps the whole source: even when the cap
    // downscales it, rounding can nudge dst's aspect off the source's, and
    // cropping a row or column for that would break the uncropped contract.
    double src_aspect = (double)src_w / (double)src_h;
    double dst_aspect = (double)dst_w / (double)dst_h;

    size_t crop_x = 0, crop_y = 0, crop_w = src_w, crop_h = src_h;
    if (_native) {
        // Full source; vImage scales it (or it's packed as-is) below.
    } else if (src_aspect > dst_aspect) {
        // Source is wider than destination — crop horizontally.
        crop_w = (size_t)((double)src_h * dst_aspect);
        crop_x = (src_w - crop_w) / 2;
    } else if (src_aspect < dst_aspect) {
        // Source is taller than destination — crop vertically.
        crop_h = (size_t)((double)src_w / dst_aspect);
        crop_y = (src_h - crop_h) / 2;
    }

    // vImage source descriptor pointing at the (possibly-offset) crop region.
    // Bytes per pixel for BGRA = 4.
    vImage_Buffer vsrc = {
        .data = (uint8_t *)src_base + (crop_y * src_stride) + (crop_x * 4),
        .height = crop_h,
        .width = crop_w,
        .rowBytes = src_stride,
    };

    // BGRA8 pixels at the target size to pack from: the camera buffer itself
    // when no crop/scale is needed (native resolution), else a vImage-scaled
    // intermediate. Rows may be padded, so packing honours `bgra_stride`.
    const uint8_t *bgra = vsrc.data;
    size_t bgra_stride = src_stride;
    uint8_t *scaled = NULL;
    if (crop_w != (size_t)dst_w || crop_h != (size_t)dst_h) {
        scaled = malloc((size_t)dst_w * dst_h * 4);
        if (!scaled) {
            CVPixelBufferUnlockBaseAddress(pixbuf, kCVPixelBufferLock_ReadOnly);
            _dropped_count++;
            return;
        }
        vImage_Buffer vdst = {
            .data = scaled,
            .height = (vImagePixelCount)dst_h,
            .width = (vImagePixelCount)dst_w,
            .rowBytes = (size_t)dst_w * 4,
        };
        vImageScale_ARGB8888(&vsrc, &vdst, NULL, kvImageHighQualityResampling);
        bgra = scaled;
        bgra_stride = (size_t)dst_w * 4;
    }

    // Pack into the requested output format.
    ErlNifEnv *msg_env = enif_alloc_env();
    ErlNifBinary out_bin;

    if ([_format isEqualToString:@"rgb_f32"]) {
        enif_alloc_binary((size_t)dst_w * dst_h * 3 * sizeof(float), &out_bin);
        float *out = (float *)out_bin.data;

        // vImage delivers BGRA8 in iOS-native channel order. Convert to
        // interleaved RGB f32 in [0, 1]. Straight loop is fine — vImage
        // doesn't ship a BGRA→RGB-interleaved-f32 single-call so this
        // would otherwise be three passes (BGRA→RGBA→planar→combine).
        // The single-pass loop is ~1ms on a 640×640 frame.
        for (int y = 0; y < dst_h; y++) {
            const uint8_t *row = bgra + (size_t)y * bgra_stride;
            float *out_row = out + (size_t)y * dst_w * 3;
            for (int x = 0; x < dst_w; x++) {
                out_row[x * 3 + 0] = (float)row[x * 4 + 2] / 255.0f;
                out_row[x * 3 + 1] = (float)row[x * 4 + 1] / 255.0f;
                out_row[x * 3 + 2] = (float)row[x * 4 + 0] / 255.0f;
            }
        }
    } else {
        // :bgra_u8 — copy bytes directly, row by row to drop any padding.
        size_t row_bytes = (size_t)dst_w * 4;
        enif_alloc_binary(row_bytes * dst_h, &out_bin);
        for (int y = 0; y < dst_h; y++) {
            memcpy(out_bin.data + (size_t)y * row_bytes, bgra + (size_t)y * bgra_stride, row_bytes);
        }
    }
    free(scaled);
    CVPixelBufferUnlockBaseAddress(pixbuf, kCVPixelBufferLock_ReadOnly);

    // Build the result map. Keys are atoms so the Elixir side gets
    // %{bytes:, width:, height:, format:, timestamp_ms:, dropped:}.
    ERL_NIF_TERM bytes_term = enif_make_binary(msg_env, &out_bin);
    ERL_NIF_TERM map = enif_make_new_map(msg_env);
    enif_make_map_put(msg_env, map, enif_make_atom(msg_env, "bytes"), bytes_term, &map);
    enif_make_map_put(msg_env, map, enif_make_atom(msg_env, "width"), enif_make_int(msg_env, dst_w),
                      &map);
    enif_make_map_put(msg_env, map, enif_make_atom(msg_env, "height"),
                      enif_make_int(msg_env, dst_h), &map);
    enif_make_map_put(msg_env, map, enif_make_atom(msg_env, "format"),
                      enif_make_atom(msg_env, [_format UTF8String]), &map);
    enif_make_map_put(msg_env, map, enif_make_atom(msg_env, "timestamp_ms"),
                      enif_make_uint64(msg_env, now_ms), &map);
    enif_make_map_put(msg_env, map, enif_make_atom(msg_env, "dropped"),
                      enif_make_uint64(msg_env, _dropped_count), &map);

    ERL_NIF_TERM tagged = enif_make_tuple3(msg_env, enif_make_atom(msg_env, "camera"),
                                           enif_make_atom(msg_env, "frame"), map);

    // enif_send is documented thread-safe; this delegate callback runs
    // on the capture session's serial queue, not the BEAM scheduler.
    // Passing NULL for caller_env is the standard pattern from a
    // non-BEAM thread.
    enif_send(NULL, &_receiver_pid, msg_env, tagged);
    enif_free_env(msg_env);

    _last_delivered_ms = now_ms;
    _dropped_count = 0;
}

@end

// Frame stream output + delegate attach to the shared g_preview_session.
// AVCaptureVideoDataOutput does NOT retain its delegate, so g_frame_delegate
// is the canonical strong reference that keeps it alive. (g_frame_output/
// g_frame_delegate themselves are declared up near g_preview_session — see
// the comment there.)
static dispatch_queue_t g_frame_delivery_queue = NULL;

// Integer option, or `dflt` when absent or not a JSON number (e.g. null).
static int mob_opt_int(NSDictionary *opts, NSString *key, int dflt) {
    id v = opts[key];
    return [v isKindOfClass:[NSNumber class]] ? [v intValue] : dflt;
}

static ERL_NIF_TERM nif_camera_start_frame_stream(ErlNifEnv *env, int argc,
                                                  const ERL_NIF_TERM argv[]) {
    ErlNifBinary bin;
    if (!enif_inspect_binary(env, argv[0], &bin) &&
        !enif_inspect_iolist_as_binary(env, argv[0], &bin)) {
        return enif_make_badarg(env);
    }

    NSString *json = [[NSString alloc] initWithBytes:bin.data
                                              length:bin.size
                                            encoding:NSUTF8StringEncoding];
    NSDictionary *opts =
        [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                        options:0
                                          error:nil];

    // width/height both JSON null (Elixir `width: nil, height: nil`) = native
    // resolution; the Elixir side rejects a lone nil before it gets here.
    BOOL native = [opts[@"width"] isKindOfClass:[NSNull class]] &&
                  [opts[@"height"] isKindOfClass:[NSNull class]];
    int target_w = native ? 0 : mob_opt_int(opts, @"width", 640);
    int target_h = native ? 0 : mob_opt_int(opts, @"height", 640);
    NSString *facing = [opts[@"facing"] isEqualToString:@"front"] ? @"front" : @"back";
    NSString *format = [opts[@"format"] isEqualToString:@"bgra_u8"] ? @"bgra_u8" : @"rgb_f32";
    int throttle_ms = mob_opt_int(opts, @"throttle_ms", 0);

    // Cap pixel count to keep mailbox bounded. Native frames are capped
    // per-frame in the delegate (aspect kept), since their size is only
    // known once the buffers arrive.
    if ((int64_t)target_w * (int64_t)target_h > MOB_FRAME_MAX_PIXELS) {
        target_w = 2048;
        target_h = 2048;
    }

    ErlNifPid caller_pid;
    enif_self(env, &caller_pid);

    NSLog(@"[mob/camera] start_frame_stream w=%d h=%d native=%d facing=%@ format=%@ throttle=%d",
          target_w, target_h, native, facing, format, throttle_ms);

    if (!g_frame_delivery_queue) {
        g_frame_delivery_queue =
            dispatch_queue_create("io.mob.camera.frame_delivery", DISPATCH_QUEUE_SERIAL);
    }

    dispatch_async(mob_camera_queue(), ^{
      if (!mob_camera_ensure_session(facing)) {
          NSLog(@"[mob/camera] ensure_session failed");
          return;
      }

      [g_preview_session beginConfiguration];
      if (g_frame_output) {
          [g_preview_session removeOutput:g_frame_output];
          g_frame_output = nil;
          g_frame_delegate = nil;
      }

      AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
      output.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)};
      output.alwaysDiscardsLateVideoFrames = YES;

      MobFrameDelegate *delegate = [[MobFrameDelegate alloc] initWithPid:caller_pid
                                                                   width:target_w
                                                                  height:target_h
                                                                  native:native
                                                                  format:format
                                                              throttleMs:throttle_ms];
      // Per Apple: setSampleBufferDelegate:queue: does NOT retain the
      // delegate. Hold our own strong ref in g_frame_delegate.
      [output setSampleBufferDelegate:delegate queue:g_frame_delivery_queue];

      if ([g_preview_session canAddOutput:output]) {
          [g_preview_session addOutput:output];
          g_frame_output = output;
          g_frame_delegate = delegate;
          NSLog(@"[mob/camera] added AVCaptureVideoDataOutput");
      } else {
          NSLog(@"[mob/camera] canAddOutput=NO");
      }
      [g_preview_session commitConfiguration];

      // Rotate the connection to portrait so the model sees upright
      // pixels. The sensor's native orientation is landscape-right;
      // without this, YOLO sees a 90°-rotated scene and misclassifies
      // everything (a jar becomes a horizontal bar that looks like
      // "laptop"). A 90° rotation angle is portrait upright for both the
      // back and front camera (it is what AVCaptureVideoOrientationPortrait
      // mapped to). The deployment target is iOS 17, so videoRotationAngle
      // is always available.
      AVCaptureConnection *conn = [output connectionWithMediaType:AVMediaTypeVideo];
      if (conn && [conn isVideoRotationAngleSupported:90.0]) {
          conn.videoRotationAngle = 90.0;
          NSLog(@"[mob/camera] frame output rotated to portrait");
      } else {
          NSLog(@"[mob/camera] frame output rotation unsupported; frames stay sensor-native");
      }

      if (!g_preview_session.isRunning) {
          [g_preview_session startRunning];
          NSLog(@"[mob/camera] session startRunning (from frame_stream)");
      } else {
          NSLog(@"[mob/camera] session already running");
      }
    });

    return enif_make_atom(env, "ok");
}

static ERL_NIF_TERM nif_camera_stop_frame_stream(ErlNifEnv *env, int argc,
                                                 const ERL_NIF_TERM argv[]) {
    dispatch_async(mob_camera_queue(), ^{
      if (g_frame_output) {
          [g_preview_session beginConfiguration];
          [g_preview_session removeOutput:g_frame_output];
          [g_preview_session commitConfiguration];
          g_frame_output = nil;
          g_frame_delegate = nil;
          NSLog(@"[mob/camera] stop_frame_stream removed output");
      }
    });
    return enif_make_atom(env, "ok");
}

// ── H264 video stream ─────────────────────────────────────────────────────
// MobCamera.start_video_stream/1. The pipeline:
//
//   shared AVCaptureSession → AVCaptureVideoDataOutput (NV12 full range,
//   rotated portrait-upright, never mirrored) on g_video_queue
//   → VTPixelTransferSession (center crop + scale into the encoder's pool;
//     only when the camera size isn't the encoded size)
//   → VTCompressionSession (real time, Constrained Baseline, no reordering)
//   → mob_video_output (VideoToolbox's thread): AVCC → Annex-B, SPS/PPS
//     in-band on keyframes, written straight into the message binary, sent as
//     {camera, video_frame, #{bytes, keyframe, width, height, timestamp_ms}}
//     to the pid that started the stream.
//
// Ownership: g_video_output / g_video_delegate / g_video_observers and the
// session configuration belong to mob_camera_queue(); the encoder (g_vt,
// g_transfer, g_crop_aperture) to g_video_queue; the receiver pid, the send
// env and the counters to g_video_lock. The g_enc_* settings are written on
// mob_camera_queue() before the output exists, so the capture callbacks only
// read them. Per frame nothing is allocated but the message binary: the
// scaled picture comes from the encoder's pixel buffer pool, the message is
// built in one reused env from atoms made at load.

@class MobVideoDelegate;
static AVCaptureVideoDataOutput *g_video_output = nil;
static MobVideoDelegate *g_video_delegate = nil;
static NSMutableArray *g_video_observers = nil;

static VTCompressionSessionRef g_vt = NULL;
static VTPixelTransferSessionRef g_transfer = NULL;
static CFDictionaryRef g_crop_aperture = NULL;
static size_t g_crop_src_w = 0, g_crop_src_h = 0;
static CFDictionaryRef g_force_keyframe_props = NULL;
static atomic_bool g_force_keyframe = false;
// set_video_facing holds this while it tries the other camera, so no frame of
// a camera it then backs out of (it can't reach the fps) is encoded.
static atomic_bool g_video_paused = false;

static int g_enc_w = 0, g_enc_h = 0, g_enc_fps = 24;
static double g_enc_keyframe_interval = 2.0;
static int g_enc_bitrate = 800000; // g_video_queue after start

static os_unfair_lock g_video_lock = OS_UNFAIR_LOCK_INIT;
static BOOL g_video_running = NO;
static ErlNifPid g_video_pid;
static ErlNifEnv *g_video_env = NULL;
static const char *g_video_facing = "front";
static uint64_t g_video_frames = 0, g_video_keyframes = 0, g_video_bytes = 0, g_video_dropped = 0;
static double g_video_fps = 0.0;
static uint64_t g_fps_window_start_ns = 0, g_fps_last_frame_ns = 0;
static uint32_t g_fps_window_frames = 0;
static BOOL g_video_error_sent = NO;

// Atoms, made once at load (atoms are valid in every env).
static ERL_NIF_TERM a_ok, a_error, a_true, a_false, a_camera, a_video_frame, a_video_error,
    a_encoder, a_bytes, a_keyframe, a_width, a_height, a_timestamp_ms, a_running, a_facing,
    a_frames_encoded, a_keyframes, a_fps_measured, a_dropped, a_front, a_back;

static dispatch_queue_t mob_video_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      q = dispatch_queue_create("io.mob.camera.video", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static uint64_t mob_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// mob_camera_queue() only (the only writer of g_video_output).
static BOOL mob_video_streaming(void) { return g_video_output != nil; }

// g_video_lock held; `reason` is built in g_video_env. One
// {camera, video_error, Reason} per stream; later failures only count as
// dropped frames.
static void mob_video_send_error_locked(ERL_NIF_TERM reason) {
    if (g_video_running && !g_video_error_sent) {
        g_video_error_sent = YES;
        enif_send(NULL, &g_video_pid, g_video_env,
                  enif_make_tuple3(g_video_env, a_camera, a_video_error, reason));
    }
    enif_clear_env(g_video_env);
}

static void mob_video_count_drop(void) {
    os_unfair_lock_lock(&g_video_lock);
    g_video_dropped++;
    os_unfair_lock_unlock(&g_video_lock);
}

static void mob_video_encoder_failed(OSStatus status) {
    NSLog(@"[mob_camera] encoder error %d", (int)status);
    os_unfair_lock_lock(&g_video_lock);
    g_video_dropped++;
    mob_video_send_error_locked(
        enif_make_tuple2(g_video_env, a_encoder, enif_make_int(g_video_env, (int)status)));
    os_unfair_lock_unlock(&g_video_lock);
}

// VideoToolbox's output thread. AVCC (4-byte big-endian NAL lengths) becomes
// Annex-B in place: the block buffer is copied once into the message binary,
// after the SPS/PPS a keyframe carries, and each length prefix is overwritten
// with a 00 00 00 01 start code.
static void mob_video_output(void *refcon, void *frame_refcon, OSStatus status,
                             VTEncodeInfoFlags info, CMSampleBufferRef sb) {
    (void)refcon;
    (void)frame_refcon;
    if (status != noErr) {
        mob_video_encoder_failed(status);
        return;
    }
    if ((info & kVTEncodeInfo_FrameDropped) || !sb || !CMSampleBufferDataIsReady(sb)) {
        mob_video_count_drop();
        return;
    }

    // A sync sample (IDR) is a keyframe: the NotSync attachment is absent or false.
    BOOL keyframe = YES;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFBooleanRef not_sync = NULL;
        if (CFDictionaryGetValueIfPresent(dict, kCMSampleAttachmentKey_NotSync,
                                          (const void **)&not_sync) &&
            not_sync)
            keyframe = !CFBooleanGetValue(not_sync);
    }

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sb);
    size_t pset_count = 0;
    int nal_len_size = 4;
    if (fmt)
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &pset_count,
                                                           &nal_len_size);
    if (nal_len_size != 4) {
        mob_video_encoder_failed(kVTParameterErr);
        return;
    }
    size_t pset_bytes = 0;
    if (keyframe) {
        for (size_t i = 0; i < pset_count; i++) {
            size_t len = 0;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, NULL, &len, NULL,
                                                                   NULL) == noErr)
                pset_bytes += 4 + len;
        }
    }
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
    size_t es_bytes = block ? CMBlockBufferGetDataLength(block) : 0;
    if (es_bytes == 0) {
        mob_video_count_drop();
        return;
    }
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    int64_t ts_ms = CMTIME_IS_NUMERIC(pts) ? (int64_t)(CMTimeGetSeconds(pts) * 1000.0) : 0;
    size_t total = pset_bytes + es_bytes;

    os_unfair_lock_lock(&g_video_lock);
    if (!g_video_running) {
        os_unfair_lock_unlock(&g_video_lock);
        return;
    }
    ERL_NIF_TERM bytes;
    uint8_t *out = enif_make_new_binary(g_video_env, total, &bytes);
    size_t off = 0;
    for (size_t i = 0; keyframe && i < pset_count; i++) {
        const uint8_t *pset = NULL;
        size_t len = 0;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &pset, &len, NULL, NULL) ==
            noErr) {
            out[off] = 0, out[off + 1] = 0, out[off + 2] = 0, out[off + 3] = 1;
            memcpy(out + off + 4, pset, len);
            off += 4 + len;
        }
    }
    BOOL ok = CMBlockBufferCopyDataBytes(block, 0, es_bytes, out + off) == kCMBlockBufferNoErr;
    while (ok && off + 4 <= total) {
        uint32_t n = ((uint32_t)out[off] << 24) | ((uint32_t)out[off + 1] << 16) |
                     ((uint32_t)out[off + 2] << 8) | (uint32_t)out[off + 3];
        if (n == 0 || n > total - off - 4) {
            ok = NO;
            break;
        }
        out[off] = 0, out[off + 1] = 0, out[off + 2] = 0, out[off + 3] = 1;
        off += 4 + n;
    }
    if (!ok || off != total) {
        enif_clear_env(g_video_env);
        g_video_dropped++;
        os_unfair_lock_unlock(&g_video_lock);
        NSLog(@"[mob_camera] dropped a malformed AVCC access unit (%zu bytes)", es_bytes);
        return;
    }

    ERL_NIF_TERM keys[5] = {a_bytes, a_keyframe, a_width, a_height, a_timestamp_ms};
    ERL_NIF_TERM vals[5] = {bytes, keyframe ? a_true : a_false, enif_make_int(g_video_env, g_enc_w),
                            enif_make_int(g_video_env, g_enc_h),
                            enif_make_int64(g_video_env, ts_ms)};
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(g_video_env, keys, vals, 5, &map);
    enif_send(NULL, &g_video_pid, g_video_env,
              enif_make_tuple3(g_video_env, a_camera, a_video_frame, map));
    enif_clear_env(g_video_env);

    g_video_frames++;
    g_video_bytes += total;
    if (keyframe)
        g_video_keyframes++;
    // fps over windows of about a second.
    uint64_t now = mob_now_ns();
    g_fps_last_frame_ns = now;
    g_fps_window_frames++;
    if (g_fps_window_start_ns == 0) {
        g_fps_window_start_ns = now;
        g_fps_window_frames = 0;
    } else if (now - g_fps_window_start_ns >= NSEC_PER_SEC) {
        g_video_fps = g_fps_window_frames * (double)NSEC_PER_SEC / (double)(now - g_fps_window_start_ns);
        g_fps_window_start_ns = now;
        g_fps_window_frames = 0;
    }
    os_unfair_lock_unlock(&g_video_lock);
}

static void mob_video_apply_bitrate(VTCompressionSessionRef s, int bps) {
    VTSessionSetProperty(s, kVTCompressionPropertyKey_AverageBitRate,
                         (__bridge CFNumberRef) @(bps));
    // Hard ceiling: 1.5× the average in any one-second window, in bytes.
    NSArray *limits = @[ @((int64_t)bps * 3 / 16), @1.0 ];
    VTSessionSetProperty(s, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)limits);
}

// g_video_queue only.
static void mob_video_destroy_encoder(void) {
    if (g_vt) {
        VTCompressionSessionCompleteFrames(g_vt, kCMTimeInvalid);
        VTCompressionSessionInvalidate(g_vt);
        CFRelease(g_vt);
        g_vt = NULL;
    }
    if (g_transfer) {
        VTPixelTransferSessionInvalidate(g_transfer);
        CFRelease(g_transfer);
        g_transfer = NULL;
    }
    if (g_crop_aperture) {
        CFRelease(g_crop_aperture);
        g_crop_aperture = NULL;
    }
}

// g_video_queue only.
static OSStatus mob_video_create_encoder(void) {
    NSDictionary *src_attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        (id)kCVPixelBufferWidthKey : @(g_enc_w),
        (id)kCVPixelBufferHeightKey : @(g_enc_h),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    VTCompressionSessionRef s = NULL;
    OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, g_enc_w, g_enc_h,
                                             kCMVideoCodecType_H264, NULL,
                                             (__bridge CFDictionaryRef)src_attrs, NULL,
                                             mob_video_output, NULL, &s);
    if (st != noErr || !s) {
        NSLog(@"[mob_camera] VTCompressionSessionCreate failed: %d", (int)st);
        return st != noErr ? st : kVTVideoEncoderNotAvailableNowErr;
    }
    VTSessionSetProperty(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    // Constrained Baseline, no B-frames: what browsers and the mob_webrtc
    // decoders take (packetization-mode 1, profile-level-id 42e0xx).
    st = VTSessionSetProperty(s, kVTCompressionPropertyKey_ProfileLevel,
                              kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel);
    if (st != noErr) {
        NSLog(@"[mob_camera] Constrained Baseline refused (%d)", (int)st);
        VTCompressionSessionInvalidate(s);
        CFRelease(s);
        return st;
    }
    VTSessionSetProperty(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(s, kVTCompressionPropertyKey_ExpectedFrameRate,
                         (__bridge CFNumberRef) @(g_enc_fps));
    VTSessionSetProperty(s, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                         (__bridge CFNumberRef) @(g_enc_keyframe_interval));
    int kf_frames = MAX(1, (int)lround(g_enc_keyframe_interval * g_enc_fps));
    VTSessionSetProperty(s, kVTCompressionPropertyKey_MaxKeyFrameInterval,
                         (__bridge CFNumberRef) @(kf_frames));
    mob_video_apply_bitrate(s, g_enc_bitrate);
    st = VTCompressionSessionPrepareToEncodeFrames(s);
    if (st != noErr) {
        NSLog(@"[mob_camera] PrepareToEncodeFrames failed: %d", (int)st);
        VTCompressionSessionInvalidate(s);
        CFRelease(s);
        return st;
    }
    g_vt = s;
    NSLog(@"[mob_camera] encoder %dx%d @ %d fps, %d bps, keyframe every %.1fs", g_enc_w, g_enc_h,
          g_enc_fps, g_enc_bitrate, g_enc_keyframe_interval);
    return noErr;
}

// g_video_queue only. The camera picture center-cropped to the encoded aspect
// and scaled into a buffer of the encoder's pool; +1, or NULL.
static CVPixelBufferRef mob_video_scale(CVPixelBufferRef px) {
    if (!g_transfer) {
        if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &g_transfer) != noErr) {
            g_transfer = NULL;
            return NULL;
        }
        VTSessionSetProperty(g_transfer, kVTPixelTransferPropertyKey_ScalingMode,
                             kVTScalingMode_CropSourceToCleanAperture);
    }
    size_t w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px);
    if (!g_crop_aperture || w != g_crop_src_w || h != g_crop_src_h) {
        double cw = w, ch = h;
        if ((double)w * g_enc_h > (double)g_enc_w * h)
            cw = (double)h * g_enc_w / g_enc_h; // wider than the target: trim the sides
        else
            ch = (double)w * g_enc_h / g_enc_w; // taller: trim top and bottom
        NSDictionary *aperture = @{
            (id)kCVImageBufferCleanApertureWidthKey : @(cw),
            (id)kCVImageBufferCleanApertureHeightKey : @(ch),
            (id)kCVImageBufferCleanApertureHorizontalOffsetKey : @0,
            (id)kCVImageBufferCleanApertureVerticalOffsetKey : @0,
        };
        if (g_crop_aperture)
            CFRelease(g_crop_aperture);
        g_crop_aperture = CFBridgingRetain(aperture);
        g_crop_src_w = w;
        g_crop_src_h = h;
    }
    CVBufferSetAttachment(px, kCVImageBufferCleanApertureKey, g_crop_aperture,
                          kCVAttachmentMode_ShouldNotPropagate);
    CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(g_vt);
    CVPixelBufferRef out = NULL;
    if (!pool || CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) !=
                     kCVReturnSuccess)
        return NULL;
    if (VTPixelTransferSessionTransferImage(g_transfer, px, out) != noErr) {
        CVPixelBufferRelease(out);
        return NULL;
    }
    return out;
}

@interface MobVideoDelegate : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@end

@implementation MobVideoDelegate

// g_video_queue.
- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection {
    if (atomic_load(&g_video_paused)) {
        mob_video_count_drop();
        return;
    }
    CVPixelBufferRef px = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!px) {
        mob_video_count_drop();
        return;
    }
    // The encoder is gone after VideoToolbox invalidated it (the app was in
    // the background): a new one starts with a keyframe.
    if (!g_vt) {
        OSStatus st = mob_video_create_encoder();
        if (st != noErr) {
            mob_video_encoder_failed(st);
            return;
        }
    }
    CVPixelBufferRef scaled = NULL;
    if ((int)CVPixelBufferGetWidth(px) != g_enc_w || (int)CVPixelBufferGetHeight(px) != g_enc_h) {
        scaled = mob_video_scale(px);
        if (!scaled) {
            mob_video_count_drop();
            return;
        }
    }
    BOOL force = atomic_exchange(&g_force_keyframe, false);
    OSStatus st = VTCompressionSessionEncodeFrame(
        g_vt, scaled ? scaled : px, CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
        CMTimeMake(1, g_enc_fps), force ? g_force_keyframe_props : NULL, NULL, NULL);
    if (scaled)
        CVPixelBufferRelease(scaled);
    if (st == noErr)
        return;
    if (force)
        atomic_store(&g_force_keyframe, true);
    if (st == kVTInvalidSessionErr) {
        NSLog(@"[mob_camera] encoder invalidated; recreating it");
        mob_video_destroy_encoder();
        mob_video_count_drop();
    } else {
        mob_video_encoder_failed(st);
    }
}

// g_video_queue. Late frames the output discarded.
- (void)captureOutput:(AVCaptureOutput *)output
    didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer
         fromConnection:(AVCaptureConnection *)connection {
    mob_video_count_drop();
}

@end

// mob_camera_queue() only. Portrait-upright pixels; the stream is never
// mirrored (only the self-view is). An input swap makes new connections, so
// this runs after every one.
static void mob_video_orient(void) {
    AVCaptureConnection *c = [g_video_output connectionWithMediaType:AVMediaTypeVideo];
    if (!c)
        return;
    if ([c isVideoRotationAngleSupported:90.0])
        c.videoRotationAngle = 90.0;
    if (c.isVideoMirroringSupported) {
        c.automaticallyAdjustsVideoMirroring = NO;
        c.videoMirrored = NO;
    }
    // The frame stream's connection was remade too; keep it upright as
    // start_frame_stream set it.
    AVCaptureConnection *fc = [g_frame_output connectionWithMediaType:AVMediaTypeVideo];
    if (fc && [fc isVideoRotationAngleSupported:90.0])
        fc.videoRotationAngle = 90.0;
}

// mob_camera_queue() only. A fixed frame rate on the current camera; `fps` 0
// hands the rate back to the session preset. NO when the camera's format
// can't run at `fps` (nothing changed then).
static BOOL mob_video_set_device_fps(int fps) {
    AVCaptureDevice *d = g_camera_input.device;
    if (!d)
        return NO;
    CMTime duration = kCMTimeInvalid;
    if (fps > 0) {
        BOOL supported = NO;
        for (AVFrameRateRange *r in d.activeFormat.videoSupportedFrameRateRanges)
            supported = supported || (fps >= r.minFrameRate - 0.01 && fps <= r.maxFrameRate + 0.01);
        if (!supported) {
            NSLog(@"[mob_camera] the %@ camera can't run at %d fps", g_camera_facing, fps);
            return NO;
        }
        duration = CMTimeMake(1, fps);
    }
    if ([d lockForConfiguration:nil]) {
        d.activeVideoMinFrameDuration = duration;
        d.activeVideoMaxFrameDuration = duration;
        [d unlockForConfiguration];
    }
    return YES;
}

// mob_camera_queue() only; mob_camera_ensure_session calls it after every
// input change. The preview views follow the new camera; a running stream
// is re-oriented (the swap remade its connection), gets its frame rate back
// on the new device, reports the new facing and starts again with a keyframe.
static void mob_video_input_changed(void) {
    mob_camera_publish_session();
    if (!g_video_output)
        return;
    mob_video_orient();
    mob_video_set_device_fps(g_enc_fps);
    os_unfair_lock_lock(&g_video_lock);
    g_video_facing = [g_camera_facing isEqualToString:@"back"] ? "back" : "front";
    os_unfair_lock_unlock(&g_video_lock);
    atomic_store(&g_force_keyframe, true);
    NSLog(@"[mob_camera] video stream follows the %@ camera", g_camera_facing);
}

// The smallest preset whose portrait picture covers width × height, so the
// camera delivers about the encoded size and the crop/scale has little to do.
static AVCaptureSessionPreset mob_video_preset(int w, int h) {
    int long_side = MAX(w, h), short_side = MIN(w, h);
    if (long_side <= 640 && short_side <= 480)
        return AVCaptureSessionPreset640x480;
    if (long_side <= 1280 && short_side <= 720)
        return AVCaptureSessionPreset1280x720;
    if (long_side <= 1920 && short_side <= 1080)
        return AVCaptureSessionPreset1920x1080;
    return AVCaptureSessionPreset3840x2160;
}

static AVCaptureDevice *mob_camera_device(NSString *facing) {
    return [AVCaptureDevice
        defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                          mediaType:AVMediaTypeVideo
                           position:[facing isEqualToString:@"front"] ? AVCaptureDevicePositionFront
                                                                      : AVCaptureDevicePositionBack];
}

// mob_camera_queue() only. Stop the stream: no message is sent once
// g_video_running is cleared. The camera session stays.
static void mob_video_teardown(void) {
    if (!g_video_output)
        return;
    os_unfair_lock_lock(&g_video_lock);
    g_video_running = NO;
    os_unfair_lock_unlock(&g_video_lock);

    for (id token in g_video_observers)
        [[NSNotificationCenter defaultCenter] removeObserver:token];
    g_video_observers = nil;

    [g_preview_session beginConfiguration];
    [g_preview_session removeOutput:g_video_output];
    if ([g_preview_session canSetSessionPreset:AVCaptureSessionPresetHigh])
        g_preview_session.sessionPreset = AVCaptureSessionPresetHigh;
    [g_preview_session commitConfiguration];
    mob_video_set_device_fps(0);
    g_video_output = nil;
    g_video_delegate = nil;
    // Waits out a capture callback in flight, then flushes the encoder.
    dispatch_sync(mob_video_queue(), ^{
      mob_video_destroy_encoder();
    });
    NSLog(@"[mob_camera] video stream stopped");
}

// mob_camera_queue() only. Errors of the shared session, for the stream's owner.
static void mob_video_observe_session(void) {
    __weak AVCaptureSession *session = g_preview_session;
    id token = [[NSNotificationCenter defaultCenter]
        addObserverForName:AVCaptureSessionRuntimeErrorNotification
                    object:g_preview_session
                     queue:nil
                usingBlock:^(NSNotification *n) {
                  NSError *e = n.userInfo[AVCaptureSessionErrorKey];
                  NSLog(@"[mob_camera] capture session error: %@", e);
                  const char *text = (e.localizedDescription ?: @"capture session error").UTF8String;
                  size_t len = strlen(text);
                  os_unfair_lock_lock(&g_video_lock);
                  ERL_NIF_TERM detail;
                  memcpy(enif_make_new_binary(g_video_env, len, &detail), text, len);
                  mob_video_send_error_locked(enif_make_tuple2(g_video_env, a_camera, detail));
                  os_unfair_lock_unlock(&g_video_lock);
                  // Media services reset: the session can run again.
                  dispatch_async(mob_camera_queue(), ^{
                    if (g_video_output && session == g_preview_session && !session.isRunning)
                        [session startRunning];
                  });
                }];
    g_video_observers = [NSMutableArray arrayWithObject:token];
}

static BOOL mob_get_facing(ErlNifEnv *env, ERL_NIF_TERM term, NSString **facing) {
    char buf[8];
    ErlNifBinary bin;
    if (enif_get_atom(env, term, buf, sizeof buf, ERL_NIF_LATIN1) <= 0) {
        if (!enif_inspect_binary(env, term, &bin) || bin.size >= sizeof buf)
            return NO;
        memcpy(buf, bin.data, bin.size);
        buf[bin.size] = 0;
    }
    if (strcmp(buf, "front") == 0)
        *facing = @"front";
    else if (strcmp(buf, "back") == 0)
        *facing = @"back";
    else
        return NO;
    return YES;
}

// {error, Reason}: "encoder" → {encoder, Status}, "unsupported_fps" →
// {unsupported, fps}, anything else the atom.
static ERL_NIF_TERM mob_error(ErlNifEnv *env, const char *reason, OSStatus status) {
    ERL_NIF_TERM r;
    if (strcmp(reason, "encoder") == 0)
        r = enif_make_tuple2(env, a_encoder, enif_make_int(env, (int)status));
    else if (strcmp(reason, "unsupported_fps") == 0)
        r = enif_make_tuple2(env, enif_make_atom(env, "unsupported"), enif_make_atom(env, "fps"));
    else
        r = enif_make_atom(env, reason);
    return enif_make_tuple2(env, a_error, r);
}

// Dirty I/O: configures the camera and starts the session before answering.
static ERL_NIF_TERM nif_camera_start_video_stream(ErlNifEnv *env, int argc,
                                                  const ERL_NIF_TERM argv[]) {
    ErlNifBinary bin;
    if (!enif_inspect_iolist_as_binary(env, argv[0], &bin))
        return enif_make_badarg(env);
    NSDictionary *opts = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bin.data
                                                                               length:bin.size]
                                                         options:0
                                                           error:nil];
    if (![opts isKindOfClass:[NSDictionary class]])
        return enif_make_badarg(env);
    NSString *facing = [opts[@"facing"] isEqual:@"back"] ? @"back" : @"front";
    // MobCamera.video_stream_opts/1 has validated these; anything outside its
    // limits is a caller bypassing it: badarg, never a silent clamp.
    int width = mob_opt_int(opts, @"width", 480);
    int height = mob_opt_int(opts, @"height", 640);
    int fps = mob_opt_int(opts, @"fps", 24);
    int bitrate = mob_opt_int(opts, @"bitrate", 800000);
    int keyframe_interval = mob_opt_int(opts, @"keyframe_interval", 2);
    // Even sizes: 4:2:0 chroma is subsampled 2×2.
    if (width < 16 || width > 1920 || (width & 1) || height < 16 || height > 1920 ||
        (height & 1) || fps < 1 || fps > 30 || bitrate < 50000 || bitrate > 20000000 ||
        keyframe_interval < 1 || keyframe_interval > 60)
        return enif_make_badarg(env);

    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] !=
        AVAuthorizationStatusAuthorized)
        return mob_error(env, "permission_denied", noErr);

    ErlNifPid pid;
    enif_self(env, &pid);

    __block const char *err = NULL;
    __block OSStatus err_status = noErr;
    dispatch_sync(mob_camera_queue(), ^{
      if (g_video_output) {
          err = "already_running";
          return;
      }
      if (!mob_camera_device(facing)) {
          err = "no_camera";
          return;
      }
      g_enc_w = width;
      g_enc_h = height;
      g_enc_fps = fps;
      g_enc_keyframe_interval = keyframe_interval;
      __block OSStatus st = noErr;
      dispatch_sync(mob_video_queue(), ^{
        g_enc_bitrate = bitrate;
        mob_video_destroy_encoder();
        st = mob_video_create_encoder();
      });
      if (st != noErr) {
          err = "encoder";
          err_status = st;
          return;
      }
      if (!mob_camera_ensure_session(facing)) {
          dispatch_sync(mob_video_queue(), ^{
            mob_video_destroy_encoder();
          });
          err = "no_camera";
          return;
      }

      AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
      output.videoSettings = @{
          (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
      };
      output.alwaysDiscardsLateVideoFrames = YES;
      MobVideoDelegate *delegate = [[MobVideoDelegate alloc] init];
      // The output does not retain its delegate: g_video_delegate does.
      [output setSampleBufferDelegate:delegate queue:mob_video_queue()];

      [g_preview_session beginConfiguration];
      AVCaptureSessionPreset preset = mob_video_preset(width, height);
      if ([g_preview_session canSetSessionPreset:preset])
          g_preview_session.sessionPreset = preset;
      BOOL added = [g_preview_session canAddOutput:output];
      if (added)
          [g_preview_session addOutput:output];
      else if ([g_preview_session canSetSessionPreset:AVCaptureSessionPresetHigh])
          g_preview_session.sessionPreset = AVCaptureSessionPresetHigh;
      [g_preview_session commitConfiguration];
      if (!added) {
          NSLog(@"[mob_camera] canAddOutput=NO for the video stream");
          dispatch_sync(mob_video_queue(), ^{
            mob_video_destroy_encoder();
          });
          err = "busy";
          return;
      }
      if (!mob_video_set_device_fps(fps)) {
          // Undo before any frame can reach the caller (g_video_running is
          // still NO, so a frame encoded meanwhile is dropped).
          [g_preview_session beginConfiguration];
          [g_preview_session removeOutput:output];
          if ([g_preview_session canSetSessionPreset:AVCaptureSessionPresetHigh])
              g_preview_session.sessionPreset = AVCaptureSessionPresetHigh;
          [g_preview_session commitConfiguration];
          dispatch_sync(mob_video_queue(), ^{
            mob_video_destroy_encoder();
          });
          if (!g_preview_requested && !g_frame_output)
              mob_camera_drop_session();
          err = "unsupported_fps";
          return;
      }

      os_unfair_lock_lock(&g_video_lock);
      g_video_pid = pid;
      g_video_facing = [facing isEqualToString:@"front"] ? "front" : "back";
      g_video_frames = g_video_keyframes = g_video_bytes = g_video_dropped = 0;
      g_video_fps = 0.0;
      g_fps_window_start_ns = g_fps_last_frame_ns = 0;
      g_fps_window_frames = 0;
      g_video_error_sent = NO;
      g_video_running = YES;
      os_unfair_lock_unlock(&g_video_lock);
      atomic_store(&g_force_keyframe, false);

      g_video_output = output;
      g_video_delegate = delegate;
      mob_video_orient();
      mob_video_observe_session();
      if (!g_preview_session.isRunning)
          [g_preview_session startRunning];
      mob_camera_publish_session();
      NSLog(@"[mob_camera] video stream started: %@ %dx%d @ %d fps, %d bps (preset %@)", facing,
            width, height, fps, bitrate, g_preview_session.sessionPreset);
    });
    return err ? mob_error(env, err, err_status) : a_ok;
}

// Dirty I/O: swaps the session's input before answering.
static ERL_NIF_TERM nif_camera_set_video_facing(ErlNifEnv *env, int argc,
                                                const ERL_NIF_TERM argv[]) {
    NSString *facing = nil;
    if (!mob_get_facing(env, argv[0], &facing))
        return enif_make_badarg(env);
    __block const char *err = NULL;
    dispatch_sync(mob_camera_queue(), ^{
      if (!g_video_output) {
          err = "not_running";
          return;
      }
      // ensure_session reconfigures the stream (mob_video_input_changed).
      NSString *previous = g_camera_facing;
      atomic_store(&g_video_paused, true);
      if (!mob_camera_device(facing) || !mob_camera_ensure_session(facing)) {
          err = "no_camera";
      } else if (!mob_video_set_device_fps(g_enc_fps)) {
          // Stay on the camera that can.
          if (previous)
              mob_camera_ensure_session(previous);
          err = "unsupported_fps";
      }
      atomic_store(&g_force_keyframe, true);
      atomic_store(&g_video_paused, false);
    });
    return err ? mob_error(env, err, noErr) : a_ok;
}

static ERL_NIF_TERM nif_camera_request_keyframe(ErlNifEnv *env, int argc,
                                                const ERL_NIF_TERM argv[]) {
    atomic_store(&g_force_keyframe, true);
    return a_ok;
}

static ERL_NIF_TERM nif_camera_set_video_bitrate(ErlNifEnv *env, int argc,
                                                 const ERL_NIF_TERM argv[]) {
    int bps;
    if (!enif_get_int(env, argv[0], &bps) || bps < 50000 || bps > 20000000)
        return enif_make_badarg(env);
    dispatch_async(mob_video_queue(), ^{
      g_enc_bitrate = bps;
      if (g_vt)
          mob_video_apply_bitrate(g_vt, bps);
    });
    return a_ok;
}

// Dirty I/O: once this answers, no frame follows.
static ERL_NIF_TERM nif_camera_stop_video_stream(ErlNifEnv *env, int argc,
                                                 const ERL_NIF_TERM argv[]) {
    dispatch_sync(mob_camera_queue(), ^{
      if (!g_video_output)
          return;
      mob_video_teardown();
      // Release the camera unless a preview or frame stream still wants it.
      if (!g_preview_requested && !g_frame_output)
          mob_camera_drop_session();
      else
          mob_camera_publish_session();
    });
    return a_ok;
}

static ERL_NIF_TERM nif_camera_video_stats(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    os_unfair_lock_lock(&g_video_lock);
    BOOL running = g_video_running;
    const char *facing = g_video_facing;
    uint64_t frames = g_video_frames, keyframes = g_video_keyframes, bytes = g_video_bytes,
             dropped = g_video_dropped;
    // A stalled stream measures 0, not its last window.
    double fps = (running && mob_now_ns() - g_fps_last_frame_ns < 2 * NSEC_PER_SEC) ? g_video_fps
                                                                                    : 0.0;
    os_unfair_lock_unlock(&g_video_lock);

    ERL_NIF_TERM keys[9] = {a_running,  a_facing,    a_width,        a_height, a_frames_encoded,
                            a_keyframes, a_bytes, a_fps_measured, a_dropped};
    ERL_NIF_TERM vals[9] = {running ? a_true : a_false,
                            strcmp(facing, "back") == 0 ? a_back : a_front,
                            enif_make_int(env, g_enc_w),
                            enif_make_int(env, g_enc_h),
                            enif_make_uint64(env, frames),
                            enif_make_uint64(env, keyframes),
                            enif_make_uint64(env, bytes),
                            enif_make_double(env, fps),
                            enif_make_uint64(env, dropped)};
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 9, &map);
    return map;
}

// ── MobCamera.PreviewView (iOS) ───────────────────────────────────────────
// The UIView behind the SwiftUI MobCameraPreviewNativeView
// (MobCameraPreviewNativeView.swift, registry key "MobCamera_PreviewView"),
// which creates it by class name through
// +previewView: an AVCaptureVideoPreviewLayer on the shared session,
// aspect-fill, portrait, mirrored for the front camera. It follows the session
// through MobCameraSessionChanged, reading the copy mob_camera_publish_session
// keeps under g_view_lock.

@interface MobCameraPreviewLayerView : UIView
+ (instancetype)previewView;
@end

@implementation MobCameraPreviewLayerView {
    id _observer;
}

+ (Class)layerClass {
    return [AVCaptureVideoPreviewLayer class];
}

+ (instancetype)previewView {
    return [[self alloc] initWithFrame:CGRectZero];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.blackColor;
        self.clipsToBounds = YES;
        ((AVCaptureVideoPreviewLayer *)self.layer).videoGravity = AVLayerVideoGravityResizeAspectFill;
        __weak MobCameraPreviewLayerView *weakSelf = self;
        _observer = [[NSNotificationCenter defaultCenter]
            addObserverForName:@"MobCameraSessionChanged"
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
                      [weakSelf follow];
                    }];
        [self follow];
    }
    return self;
}

// Main thread.
- (void)follow {
    os_unfair_lock_lock(&g_view_lock);
    AVCaptureSession *session = g_view_session;
    NSString *facing = g_view_facing;
    os_unfair_lock_unlock(&g_view_lock);
    AVCaptureVideoPreviewLayer *layer = (AVCaptureVideoPreviewLayer *)self.layer;
    if (layer.session != session)
        layer.session = session;
    AVCaptureConnection *c = layer.connection;
    if (!c)
        return;
    if ([c isVideoRotationAngleSupported:90.0])
        c.videoRotationAngle = 90.0;
    if (c.isVideoMirroringSupported) {
        c.automaticallyAdjustsVideoMirroring = NO;
        c.videoMirrored = [facing isEqualToString:@"front"];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:_observer];
}

@end

// ── Headless still capture (snap) ─────────────────────────────────────────
// One still with no preview and no user action:
//   {camera, snapped, #{path, width, height, facing}} | {camera, snap_error, Reason}
// A private AVCaptureSession + AVCapturePhotoOutput (no preview layer) is
// built per snap on mob_camera_queue(), run until exposure/focus/white balance
// stop adjusting (bounded), shot, and stopped before the JPEG is written. The
// shared preview/frame-stream session is never touched: while it runs, a snap
// reports busy instead of competing for the camera. Exactly one message per
// snap: `_done` (camera queue only) is claimed by the shot, an error or the
// timeout.

#define MOB_SNAP_TIMEOUT_SEC 10.0
#define MOB_SNAP_SETTLE_MIN_SEC 0.3
#define MOB_SNAP_SETTLE_MAX_SEC 2.5
#define MOB_SNAP_POLL_SEC 0.05
// Consecutive polls with nothing adjusting before shooting.
#define MOB_SNAP_STILL_POLLS 3

// reason: an atom when `atom` is non-NULL, else a binary carrying `text`.
static void snap_send_error(ErlNifPid pid, const char *atom, NSString *text) {
    ErlNifEnv *e = enif_alloc_env();
    ERL_NIF_TERM reason;
    if (atom) {
        reason = enif_make_atom(e, atom);
    } else {
        const char *s = text.UTF8String ?: "unknown camera error";
        size_t n = strlen(s);
        unsigned char *buf = enif_make_new_binary(e, n, &reason);
        memcpy(buf, s, n);
    }
    ERL_NIF_TERM msg =
        enif_make_tuple3(e, enif_make_atom(e, "camera"), enif_make_atom(e, "snap_error"), reason);
    enif_send(NULL, &pid, e, msg);
    enif_free_env(e);
}

static void snap_send_ok(ErlNifPid pid, NSString *path, size_t w, size_t h, NSString *facing) {
    ErlNifEnv *e = enif_alloc_env();
    const char *p = path.UTF8String;
    size_t n = strlen(p);
    ERL_NIF_TERM path_term;
    memcpy(enif_make_new_binary(e, n, &path_term), p, n);
    ERL_NIF_TERM keys[4] = {enif_make_atom(e, "path"), enif_make_atom(e, "width"),
                            enif_make_atom(e, "height"), enif_make_atom(e, "facing")};
    ERL_NIF_TERM vals[4] = {path_term, enif_make_uint64(e, w), enif_make_uint64(e, h),
                            enif_make_atom(e, facing.UTF8String)};
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(e, keys, vals, 4, &map);
    ERL_NIF_TERM msg =
        enif_make_tuple3(e, enif_make_atom(e, "camera"), enif_make_atom(e, "snapped"), map);
    enif_send(NULL, &pid, e, msg);
    enif_free_env(e);
}

// Decode with the EXIF orientation applied to the pixels, cap the longest side
// at max_size (0 = keep the full size), and write a JPEG tagged orientation 1.
// Returns the written path, or nil with *err set.
static NSString *snap_write_upright_jpeg(NSData *data, int max_size, int quality, size_t *w,
                                         size_t *h, NSString **err) {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) {
        *err = @"could not read the captured photo";
        return nil;
    }
    NSDictionary *props =
        (__bridge_transfer NSDictionary *)CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
    int longest = MAX([props[(id)kCGImagePropertyPixelWidth] intValue],
                      [props[(id)kCGImagePropertyPixelHeight] intValue]);
    int target = (max_size > 0 && max_size < longest) ? max_size : longest;
    NSDictionary *thumb_opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform : @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize : @(target),
        (id)kCGImageSourceShouldCacheImmediately : @YES,
    };
    CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)thumb_opts);
    CFRelease(src);
    if (!img) {
        *err = @"could not decode the captured photo";
        return nil;
    }

    NSString *path = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:@"mob_snap_%@.jpg",
                                                                  [NSUUID UUID].UUIDString]];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], (__bridge CFStringRef)UTTypeJPEG.identifier,
        1, NULL);
    BOOL ok = NO;
    if (dst) {
        NSDictionary *dst_opts = @{
            (id)kCGImageDestinationLossyCompressionQuality : @(quality / 100.0),
            (id)kCGImagePropertyOrientation : @1,
        };
        CGImageDestinationAddImage(dst, img, (__bridge CFDictionaryRef)dst_opts);
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    *w = CGImageGetWidth(img);
    *h = CGImageGetHeight(img);
    CGImageRelease(img);
    if (!ok) {
        *err = @"could not write the photo";
        return nil;
    }
    return path;
}

@interface MobSnapSession : NSObject <AVCapturePhotoCaptureDelegate>
- (instancetype)initWithPid:(ErlNifPid)pid
                     facing:(NSString *)facing
                      flash:(AVCaptureFlashMode)flash
                    maxSize:(int)maxSize
                    quality:(int)quality;
- (void)start;
@end

// The snap in flight (mob_camera_queue() only) — also the strong reference
// that keeps the session and its photo delegate alive.
static MobSnapSession *g_snap = nil;

@implementation MobSnapSession {
    ErlNifPid _pid;
    NSString *_facing;
    AVCaptureFlashMode _flash;
    int _maxSize;
    int _quality;
    AVCaptureDevice *_device;
    AVCaptureSession *_session;
    AVCapturePhotoOutput *_output;
    AVCaptureDeviceRotationCoordinator *_rotation;
    NSMutableArray *_observers;
    CFAbsoluteTime _runningSince;
    int _stillPolls;
    BOOL _shot;
    BOOL _done;
}

- (instancetype)initWithPid:(ErlNifPid)pid
                     facing:(NSString *)facing
                      flash:(AVCaptureFlashMode)flash
                    maxSize:(int)maxSize
                    quality:(int)quality {
    if ((self = [super init])) {
        _pid = pid;
        _facing = facing;
        _flash = flash;
        _maxSize = maxSize;
        _quality = quality;
        _observers = [NSMutableArray array];
    }
    return self;
}

// mob_camera_queue(). Ends the snap: stops the camera, then messages the caller.
// teardown drops g_snap — possibly the last strong reference to self, and ARC
// does not retain self across a method — so nothing after it may touch an ivar.
- (void)failWithAtom:(const char *)atom text:(NSString *)text {
    if (_done)
        return;
    _done = YES;
    ErlNifPid pid = _pid;
    [self teardown];
    NSLog(@"[mob/camera] snap failed: %s", atom ?: text.UTF8String);
    snap_send_error(pid, atom, text);
}

// mob_camera_queue(). Idempotent.
- (void)teardown {
    for (id token in _observers)
        [[NSNotificationCenter defaultCenter] removeObserver:token];
    [_observers removeAllObjects];
    if (_session.isRunning)
        [_session stopRunning];
    _session = nil;
    _output = nil;
    _rotation = nil;
    _device = nil;
    if (g_snap == self)
        g_snap = nil;
}

- (void)start {
    __weak MobSnapSession *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MOB_SNAP_TIMEOUT_SEC * NSEC_PER_SEC)),
                   mob_camera_queue(), ^{
                     [weakSelf failWithAtom:NULL
                                       text:@"timed out after 10 s waiting for the camera"];
                   });

    AVCaptureDevicePosition position =
        [_facing isEqualToString:@"front"] ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack;
    _device = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                 mediaType:AVMediaTypeVideo
                                                  position:position];
    if (!_device) {
        [self failWithAtom:"no_camera" text:nil];
        return;
    }
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] !=
        AVAuthorizationStatusAuthorized) {
        [self failWithAtom:"permission" text:nil];
        return;
    }

    NSError *err = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:_device error:&err];
    if (!input) {
        [self failWithAtom:NULL
                      text:[NSString stringWithFormat:@"camera input failed: %@",
                                                      err.localizedDescription]];
        return;
    }
    _session = [[AVCaptureSession alloc] init];
    _output = [[AVCapturePhotoOutput alloc] init];
    [_session beginConfiguration];
    _session.sessionPreset = AVCaptureSessionPresetPhoto;
    BOOL wired = [_session canAddInput:input] && [_session canAddOutput:_output];
    if (wired) {
        [_session addInput:input];
        [_session addOutput:_output];
        // Full sensor resolution when max_size is nil; otherwise the output's
        // default size, scaled down on write.
        NSArray<NSValue *> *dims = _device.activeFormat.supportedMaxPhotoDimensions;
        if (_maxSize == 0 && dims.count > 0)
            _output.maxPhotoDimensions = dims.lastObject.CMVideoDimensionsValue;
    }
    [_session commitConfiguration];
    if (!wired) {
        [self failWithAtom:NULL text:@"could not configure the capture session"];
        return;
    }

    // Gravity-based upright angle; nil preview layer = no preview.
    _rotation = [[AVCaptureDeviceRotationCoordinator alloc] initWithDevice:_device previewLayer:nil];
    [self observe:AVCaptureSessionWasInterruptedNotification
            using:^(NSNotification *n) {
              NSInteger why = [n.userInfo[AVCaptureSessionInterruptionReasonKey] integerValue];
              if (why == AVCaptureSessionInterruptionReasonVideoDeviceNotAvailableInBackground)
                  [weakSelf failWithAtom:"background" text:nil];
              else if (why == AVCaptureSessionInterruptionReasonVideoDeviceInUseByAnotherClient ||
                       why ==
                           AVCaptureSessionInterruptionReasonVideoDeviceNotAvailableWithMultipleForegroundApps)
                  [weakSelf failWithAtom:"busy" text:nil];
              else
                  [weakSelf
                      failWithAtom:NULL
                              text:[NSString stringWithFormat:@"capture session interrupted (%ld)",
                                                              (long)why]];
            }];
    [self observe:AVCaptureSessionRuntimeErrorNotification
            using:^(NSNotification *n) {
              NSError *e = n.userInfo[AVCaptureSessionErrorKey];
              [weakSelf failWithAtom:NULL
                                text:[NSString stringWithFormat:@"capture session error: %@",
                                                                e.localizedDescription]];
            }];

    [_session startRunning];
    if (_done)
        return;
    _runningSince = CFAbsoluteTimeGetCurrent();
    [self pollSettle];
}

- (void)observe:(NSNotificationName)name using:(void (^)(NSNotification *))handler {
    id token = [[NSNotificationCenter defaultCenter]
        addObserverForName:name
                    object:_session
                     queue:nil
                usingBlock:^(NSNotification *n) {
                  dispatch_async(mob_camera_queue(), ^{
                    handler(n);
                  });
                }];
    [_observers addObject:token];
}

// mob_camera_queue(). Shoot once exposure, focus and white balance have
// stopped adjusting for a few polls, or at the settle cap regardless.
- (void)pollSettle {
    if (_done || _shot)
        return;
    CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - _runningSince;
    BOOL adjusting = _device.isAdjustingExposure || _device.isAdjustingFocus ||
                     _device.isAdjustingWhiteBalance;
    _stillPolls = adjusting ? 0 : _stillPolls + 1;
    if (elapsed >= MOB_SNAP_SETTLE_MAX_SEC ||
        (elapsed >= MOB_SNAP_SETTLE_MIN_SEC && _stillPolls >= MOB_SNAP_STILL_POLLS)) {
        [self shootAfter:elapsed];
        return;
    }
    __weak MobSnapSession *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MOB_SNAP_POLL_SEC * NSEC_PER_SEC)),
                   mob_camera_queue(), ^{
                     [weakSelf pollSettle];
                   });
}

- (void)shootAfter:(CFAbsoluteTime)elapsed {
    _shot = YES;
    AVCapturePhotoSettings *settings =
        [_output.availablePhotoCodecTypes containsObject:AVVideoCodecTypeJPEG]
            ? [AVCapturePhotoSettings photoSettingsWithFormat:@{AVVideoCodecKey : AVVideoCodecTypeJPEG}]
            : [AVCapturePhotoSettings photoSettings];
    if ([_output.supportedFlashModes containsObject:@(_flash)])
        settings.flashMode = _flash;
    if (_maxSize == 0)
        settings.maxPhotoDimensions = _output.maxPhotoDimensions;
    AVCaptureConnection *conn = [_output connectionWithMediaType:AVMediaTypeVideo];
    CGFloat angle = _rotation.videoRotationAngleForHorizonLevelCapture;
    if (conn && [conn isVideoRotationAngleSupported:angle])
        conn.videoRotationAngle = angle;
    // Same scene as the back camera / Android: not mirrored.
    if (conn.isVideoMirroringSupported) {
        conn.automaticallyAdjustsVideoMirroring = NO;
        conn.videoMirrored = NO;
    }
    NSLog(@"[mob/camera] snap: shooting %@ after %.2fs (angle %.0f)", _facing, elapsed, angle);
    [_output capturePhotoWithSettings:settings delegate:self];
}

- (void)captureOutput:(AVCapturePhotoOutput *)output
    didFinishProcessingPhoto:(AVCapturePhoto *)photo
                       error:(NSError *)error {
    NSData *data = error ? nil : [photo fileDataRepresentation];
    dispatch_async(mob_camera_queue(), ^{
      if (self->_done)
          return;
      if (!data) {
          [self failWithAtom:NULL
                        text:[NSString stringWithFormat:@"capture failed: %@",
                                                        error.localizedDescription ?: @"no data"]];
          return;
      }
      self->_done = YES;
      ErlNifPid pid = self->_pid;
      NSString *facing = self->_facing;
      int max_size = self->_maxSize;
      int quality = self->_quality;
      [self teardown];
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        size_t w = 0, h = 0;
        NSString *err = nil;
        NSString *path = snap_write_upright_jpeg(data, max_size, quality, &w, &h, &err);
        if (path) {
            NSLog(@"[mob/camera] snap: wrote %zux%zu %@", w, h, path);
            snap_send_ok(pid, path, w, h, facing);
        } else {
            snap_send_error(pid, NULL, err);
        }
      });
    });
}
@end

// {camera, snapped | snap_error, _} arrives later; this only validates the JSON.
static ERL_NIF_TERM nif_camera_snap(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary bin;
    if (!enif_inspect_binary(env, argv[0], &bin) &&
        !enif_inspect_iolist_as_binary(env, argv[0], &bin)) {
        return enif_make_badarg(env);
    }
    NSDictionary *opts = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bin.data
                                                                               length:bin.size]
                                                         options:0
                                                           error:nil];
    if (![opts isKindOfClass:[NSDictionary class]])
        return enif_make_badarg(env);

    NSString *facing = [opts[@"facing"] isEqual:@"front"] ? @"front" : @"back";
    AVCaptureFlashMode flash = [opts[@"flash"] isEqual:@"on"]     ? AVCaptureFlashModeOn
                               : [opts[@"flash"] isEqual:@"auto"] ? AVCaptureFlashModeAuto
                                                                  : AVCaptureFlashModeOff;
    // JSON null = full sensor resolution (0 here).
    int max_size = [opts[@"max_size"] isKindOfClass:[NSNull class]] ? 0
                                                                     : MAX(1, mob_opt_int(opts, @"max_size", 1600));
    int quality = MIN(100, MAX(1, mob_opt_int(opts, @"quality", 85)));

    ErlNifPid pid;
    enif_self(env, &pid);

    // applicationState and the picker delegate are main-thread state; the
    // session work then runs on the camera queue that owns g_snap and the
    // shared preview session.
    dispatch_async(dispatch_get_main_queue(), ^{
      if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) {
          snap_send_error(pid, "background", nil);
          return;
      }
      if (g_camera_delegate) {
          snap_send_error(pid, "busy", nil);
          return;
      }
      dispatch_async(mob_camera_queue(), ^{
        if (g_snap || g_preview_session.isRunning) {
            snap_send_error(pid, "busy", nil);
            return;
        }
        // A local strong ref: start may end the snap, and teardown nils g_snap.
        MobSnapSession *snap = [[MobSnapSession alloc] initWithPid:pid
                                                            facing:facing
                                                             flash:flash
                                                           maxSize:max_size
                                                           quality:quality];
        g_snap = snap;
        [snap start];
      });
    });
    return enif_make_atom(env, "ok");
}

// ── Registration ──────────────────────────────────────────────────────────
static int load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
  (void)priv_data;
  (void)load_info;
  a_ok = enif_make_atom(env, "ok");
  a_error = enif_make_atom(env, "error");
  a_true = enif_make_atom(env, "true");
  a_false = enif_make_atom(env, "false");
  a_camera = enif_make_atom(env, "camera");
  a_video_frame = enif_make_atom(env, "video_frame");
  a_video_error = enif_make_atom(env, "video_error");
  a_encoder = enif_make_atom(env, "encoder");
  a_bytes = enif_make_atom(env, "bytes");
  a_keyframe = enif_make_atom(env, "keyframe");
  a_width = enif_make_atom(env, "width");
  a_height = enif_make_atom(env, "height");
  a_timestamp_ms = enif_make_atom(env, "timestamp_ms");
  a_running = enif_make_atom(env, "running");
  a_facing = enif_make_atom(env, "facing");
  a_frames_encoded = enif_make_atom(env, "frames_encoded");
  a_keyframes = enif_make_atom(env, "keyframes");
  a_fps_measured = enif_make_atom(env, "fps_measured");
  a_dropped = enif_make_atom(env, "dropped");
  a_front = enif_make_atom(env, "front");
  a_back = enif_make_atom(env, "back");
  g_video_env = enif_alloc_env();
  g_force_keyframe_props =
      CFBridgingRetain(@{(id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES});
  mob_register_permission_handler("camera", mob_camera_request_permission);
  return 0;
}

static ErlNifFunc nif_funcs[] = {
    {"camera_capture_photo", 1, nif_camera_capture_photo, 0},
    {"camera_capture_video", 1, nif_camera_capture_video, 0},
    {"camera_start_preview", 1, nif_camera_start_preview, 0},
    {"camera_stop_preview", 0, nif_camera_stop_preview, 0},
    {"camera_start_frame_stream", 1, nif_camera_start_frame_stream, 0},
    {"camera_stop_frame_stream", 0, nif_camera_stop_frame_stream, 0},
    {"camera_snap", 1, nif_camera_snap, 0},
    // These three wait on the camera queue (session configuration,
    // startRunning, the encoder flush): dirty I/O, off the schedulers.
    {"camera_start_video_stream", 1, nif_camera_start_video_stream, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"camera_set_video_facing", 1, nif_camera_set_video_facing, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"camera_stop_video_stream", 0, nif_camera_stop_video_stream, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"camera_request_keyframe", 0, nif_camera_request_keyframe, 0},
    {"camera_set_video_bitrate", 1, nif_camera_set_video_bitrate, 0},
    {"camera_video_stats", 0, nif_camera_video_stats, 0},
};

ERL_NIF_INIT(mob_camera_nif, nif_funcs, load, NULL, NULL, NULL)
