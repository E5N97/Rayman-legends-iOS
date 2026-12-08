// ios_play.mm - Play Together through Helix (ios_play.h). The game can't run in lockstep (the recompiled engine is
// multithreaded and keeps time by the clock), so the host streams:
//
//   picture  host: the guest output, scaled to 720p in the present's own command buffer, HEVC (H.264 where HEVC
//            has no low-latency mode), real time, no B-frames; split into numbered packets on Helix's data channel
//            (at most 1,200 bytes: they still fit over Tailscale). guest: reassembled, shown with
//            AVSampleBufferDisplayLayer; a missing packet drops frames up to the next full frame, which the guest
//            asks for on the control channel. Each second the guest reports its losses and the host's bitrate
//            follows (6 Mbps to start, 2 to 10).
//   sound    AAC-ELD (low delay) through AudioConverter; its magic cookie on the control channel. guest: an
//            adaptive jitter buffer into AVAudioEngine, held at its target by playing up to 0.5% fast or slow.
//   pad      guest -> host on the data channel, 120 times a second, each packet the last 8 states (a lost packet
//            costs nothing; TCP would hold up every button behind it over Tailscale). host: a virtual controller
//            per guest (play_input.h), guest player N is the game's player N + 1.
//
// Helix calls back on its network queue: everything here copies the bytes and returns, decoding on its own queues.
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>

#include <dlfcn.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <vector>

#include <rex/audio/audio_driver.h>
#include <rex/cvar.h>
#include <rex/logging.h>
#include <rex/ui/presenter.h>

#include "HelixPlayTogether.h"
#include "ios_overlay.h"
#include "ios_play.h"
#include "ios_touch.h"

REXCVAR_DECLARE(bool, audio_mute);

namespace {

// MARK: Helix

int (*hp_available)(void);
void (*hp_register)(const HelixPlayCallbacks *, void *);
int (*hp_current_player)(void);
int (*hp_send_control)(int, const void *, size_t);
int (*hp_send_data)(int, const void *, size_t);
void (*hp_leave)(void);
HelixPlayLaunch (*hp_launch_intent)(void);
int (*hp_round_trip)(int);  // Helix 1103 on; null before
void (*hp_log)(NSString *, ...);

// Into the log the user shares from Helix (Settings > Play Together > Share log), and Rayman's own.
void plog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
void plog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (hp_log)
        hp_log(@"Rayman: %@", line);
    REXLOG_INFO("Play Together: {}", line.UTF8String);
}

// MARK: Wire format (little-endian; ours, inside Helix's channels)

constexpr uint32_t kProtocol = 2;  // 2: capture times in the picture and sound packets
enum : uint8_t {
    // control
    kHello = 1,       // host -> guest: u32 protocol, then the host's build (CFBundleVersion)
    kAudioCookie = 2, // host -> guest: AAC-ELD magic cookie
    kKeyRequest = 3,  // guest -> host: send a full frame
    kLossReport = 4,  // guest -> host: u32 frames shown, u32 frames lost, in the last second
    // data
    kVideo = 0x10,    // u8 type, u8 codec, u8 flags (1: key), u8 0, u32 frame, u16 fragment, u16 count,
                      // u32 capture time (host ms); payload
    kAudio = 0x20,    // u8 type, u8 0 0 0, u32 sequence, u32 capture time (host ms); one AAC-ELD packet
    kPad = 0x30,      // u8 type, u8 count, u16 0, u32 newest sequence; count states (newest first), 12 bytes each
};
constexpr size_t kMaxData = 1200;
constexpr size_t kVideoHeader = 16;
constexpr size_t kAudioHeader = 12;
constexpr size_t kVideoChunk = kMaxData - kVideoHeader;
constexpr uint8_t kCodecHEVC = 0, kCodecH264 = 1;
constexpr int kPadHistory = 8;
constexpr double kSampleRate = 48000;

template <typename T> void put(std::vector<uint8_t> &v, T value) {
    const size_t at = v.size();
    v.resize(at + sizeof(T));
    std::memcpy(v.data() + at, &value, sizeof(T));
}
template <typename T> T get(const uint8_t *p) {
    T value;
    std::memcpy(&value, p, sizeof(T));
    return value;
}

double now_seconds() { return CACurrentMediaTime(); }
uint32_t ms_of(double seconds) { return uint32_t(int64_t(seconds * 1000.0)); }

// Counters for the log, every 5 seconds.
struct Stats {
    std::atomic<uint32_t> video_packets{0}, frames{0}, frames_lost{0}, key_requests{0}, keys{0};
    std::atomic<uint32_t> audio_packets{0}, audio_late{0}, audio_lost{0}, audio_dropped{0}, pads{0};
    std::atomic<int64_t> video_latency_sum{0}, audio_latency_sum{0};  // ms over the clock offset's floor
    std::atomic<uint32_t> video_latency_n{0}, audio_latency_n{0};
    std::atomic<uint32_t> buffer_ms{0};
    // Guest sound: times it ran dry and the silence that caused, the buffer it now aims for, the playback speed's
    // correction (parts per million), the latest packet over the fastest trip.
    std::atomic<uint32_t> audio_underruns{0}, audio_gap_frames{0}, audio_target_ms{0}, audio_late_max{0};
    std::atomic<int32_t> audio_ppm{0};
    // Host sound: the game's sound callback arriving late (gaps over 25 ms between calls), and the longest.
    std::atomic<uint32_t> tap_gaps{0}, tap_gap_max_ms{0};
} g_stats;
dispatch_source_t g_stats_timer;

std::string build_number() {
    NSString *v = NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"];
    return v ? v.UTF8String : "0";
}

// MARK: Session state

std::atomic<int> g_role{0};          // HelixPlayRole, 0 when not in a session
std::atomic<int> g_player{-1};
std::atomic<bool> g_viewer_up{false};
std::atomic<bool> g_join_pending{false};  // opened by Helix to join: the viewer, waiting for `started`
std::atomic<bool> g_game_running{false};
std::mutex g_names_mutex;
std::map<int, std::string> g_names;

void banner(NSString *text, bool sticky = false);

// MARK: Host: guests' controllers

struct RemotePadSlot {
    bool connected = false;
    uint32_t sequence = 0;
    double received = 0;
    RlRemotePad pad{};
};
std::mutex g_pads_mutex;
RemotePadSlot g_pads[4];

void pad_received(int from, const uint8_t *p, size_t n) {
    if (from < 1 || from > 3 || n < 8)
        return;
    const int count = std::min<int>(p[1], int((n - 8) / 12));
    if (count < 1)
        return;
    const uint32_t newest = get<uint32_t>(p + 4);
    std::lock_guard<std::mutex> lock(g_pads_mutex);
    RemotePadSlot &slot = g_pads[from];
    // Out of order or a repeat: everything in it is already older than what the game has.
    if (slot.sequence && int32_t(newest - slot.sequence) <= 0)
        return;
    const uint8_t *s = p + 8;  // the newest state first: earlier ones only fill a gap, and the newest wins anyway
    RlRemotePad pad;
    pad.buttons = get<uint16_t>(s);
    pad.left_trigger = s[2];
    pad.right_trigger = s[3];
    pad.lx = get<int16_t>(s + 4);
    pad.ly = get<int16_t>(s + 6);
    pad.rx = get<int16_t>(s + 8);
    pad.ry = get<int16_t>(s + 10);
    slot.pad = pad;
    slot.sequence = newest;
    g_stats.pads.fetch_add(1, std::memory_order_relaxed);
    slot.received = now_seconds();
}

// MARK: Host: picture

struct Video {
    dispatch_queue_t queue;  // the encoder's settings and the session (re)creation
    VTCompressionSessionRef session = nullptr;
    uint8_t codec = kCodecHEVC;
    int width = 0, height = 0;
    CVPixelBufferPoolRef pool = nullptr;
    CVMetalTextureCacheRef texture_cache = nullptr;
    id<MTLRenderPipelineState> pipeline;
    id<MTLSamplerState> sampler;
    std::atomic<bool> force_key{true};
    std::atomic<int> bitrate{6'000'000};
    std::atomic<int> in_flight{0};
    std::atomic<bool> busy{false};  // a session being created
    uint32_t frame = 0;             // the encoder's callback thread only
    double last_capture = 0;
    int clean_seconds = 0;
    bool adapted = false;  // the guests' loss reports have moved the bitrate (the round trip no longer picks it)
} g_video;

std::atomic<int> g_guests{0};

constexpr const char *kScaleShader = R"(
#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; float2 uv; };
vertex V play_vs(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    V v;
    v.position = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
    v.uv = uv;
    return v;
}
fragment float4 play_fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
    return float4(t.sample(s, in.uv).rgb, 1);
}
)";

void send_video_frame(CMSampleBufferRef sample) {
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    if (!block)
        return;
    bool key = true;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (attachments && CFArrayGetCount(attachments)) {
        CFDictionaryRef a = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        key = !CFDictionaryContainsKey(a, kCMSampleAttachmentKey_NotSync);
    }
    std::vector<uint8_t> payload;
    if (key) {
        // The parameter sets first: the guest builds its decoder's format from them.
        CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
        size_t count = 0;
        const bool hevc = g_video.codec == kCodecHEVC;
        OSStatus status = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, 0, nullptr, nullptr,
                                                                                    &count, nullptr)
                               : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, nullptr, nullptr,
                                                                                    &count, nullptr);
        if (status != noErr)
            return;
        put<uint8_t>(payload, uint8_t(count));
        for (size_t i = 0; i < count; ++i) {
            const uint8_t *set = nullptr;
            size_t size = 0;
            status = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, i, &set, &size, nullptr,
                                                                               nullptr)
                          : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &set, &size, nullptr,
                                                                               nullptr);
            if (status != noErr)
                return;
            put<uint16_t>(payload, uint16_t(size));
            payload.insert(payload.end(), set, set + size);
        }
    }
    const size_t length = CMBlockBufferGetDataLength(block);
    const size_t at = payload.size();
    payload.resize(at + length);
    if (CMBlockBufferCopyDataBytes(block, 0, length, payload.data() + at) != kCMBlockBufferNoErr)
        return;

    const uint32_t captured = ms_of(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)));
    const uint32_t frame = ++g_video.frame;
    g_stats.frames.fetch_add(1, std::memory_order_relaxed);
    if (key)
        g_stats.keys.fetch_add(1, std::memory_order_relaxed);
    const size_t count = (payload.size() + kVideoChunk - 1) / kVideoChunk;
    if (count > 0xFFFF)
        return;
    uint8_t packet[kMaxData];
    for (size_t i = 0; i < count; ++i) {
        const size_t offset = i * kVideoChunk;
        const size_t n = std::min(kVideoChunk, payload.size() - offset);
        packet[0] = kVideo;
        packet[1] = g_video.codec;
        packet[2] = key ? 1 : 0;
        packet[3] = 0;
        std::memcpy(packet + 4, &frame, 4);
        const uint16_t fragment = uint16_t(i), total = uint16_t(count);
        std::memcpy(packet + 8, &fragment, 2);
        std::memcpy(packet + 10, &total, 2);
        std::memcpy(packet + 12, &captured, 4);
        std::memcpy(packet + kVideoHeader, payload.data() + offset, n);
        hp_send_data(HELIX_PLAY_EVERYONE, packet, kVideoHeader + n);
    }
}

void encoded(void *, void *, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    g_video.in_flight.fetch_sub(1);
    if (status != noErr || !sample || (flags & kVTEncodeInfo_FrameDropped) || !CMSampleBufferDataIsReady(sample))
        return;
    send_video_frame(sample);
}

void set_property(VTCompressionSessionRef s, CFStringRef key, CFTypeRef value) {
    const OSStatus status = VTSessionSetProperty(s, key, value);
    if (status != noErr)
        REXLOG_WARN("Play Together: encoder setting {} not taken ({})",
                    [(__bridge NSString *)key UTF8String], int(status));
}

void apply_bitrate(VTCompressionSessionRef s, int bitrate) {
    set_property(s, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef) @(bitrate));
    // At most 1.5x the average in any half second: a full frame is spread rather than one burst.
    VTSessionSetProperty(s, kVTCompressionPropertyKey_DataRateLimits,
                         (__bridge CFTypeRef) @[ @(bitrate * 3 / 4 / 8), @0.5 ]);
}

// The encoder queue: a new session for a new size.
bool make_session(int width, int height) {
    if (g_video.session) {
        VTCompressionSessionCompleteFrames(g_video.session, kCMTimeInvalid);
        VTCompressionSessionInvalidate(g_video.session);
        CFRelease(g_video.session);
        g_video.session = nullptr;
    }
    if (g_video.pool) {
        CVPixelBufferPoolRelease(g_video.pool);
        g_video.pool = nullptr;
    }
    NSDictionary *low_latency = @{(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES};
    struct Try { CMVideoCodecType type; uint8_t codec; NSDictionary *spec; };
    const Try tries[] = {{kCMVideoCodecType_HEVC, kCodecHEVC, low_latency},
                         {kCMVideoCodecType_H264, kCodecH264, low_latency},
                         {kCMVideoCodecType_HEVC, kCodecHEVC, nil}};
    VTCompressionSessionRef session = nullptr;
    for (const Try &t : tries) {
        if (VTCompressionSessionCreate(nullptr, width, height, t.type, (__bridge CFDictionaryRef)t.spec, nullptr,
                                       nullptr, encoded, nullptr, &session) == noErr) {
            g_video.codec = t.codec;
            plog(@"stream: %s %dx%d%s", t.codec == kCodecHEVC ? "HEVC" : "H.264", width, height,
                 t.spec ? ", low-latency rate control" : "");
            break;
        }
        session = nullptr;
    }
    if (!session)
        return false;
    set_property(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    set_property(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);  // no B-frames
    set_property(session, kVTCompressionPropertyKey_ProfileLevel,
                 g_video.codec == kCodecHEVC ? kVTProfileLevel_HEVC_Main_AutoLevel
                                             : kVTProfileLevel_H264_ConstrainedHigh_AutoLevel);
    set_property(session, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef) @60);
    set_property(session, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (__bridge CFTypeRef) @10);
    set_property(session, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
    // The game's picture is display-referred sRGB: tagged so, the guest's display shows the same colours.
    set_property(session, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
    set_property(session, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2);
    set_property(session, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    apply_bitrate(session, g_video.bitrate.load());
    VTCompressionSessionPrepareToEncodeFrames(session);

    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferWidthKey : @(width),
        (__bridge NSString *)kCVPixelBufferHeightKey : @(height),
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey : @YES,
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    CVPixelBufferPoolCreate(nullptr, nullptr, (__bridge CFDictionaryRef)attributes, &g_video.pool);
    g_video.session = session;
    g_video.width = width;
    g_video.height = height;
    g_video.force_key = true;
    return g_video.pool != nullptr;
}

// The presenting thread, each frame painted: the game's picture into a 720p pixel buffer, in the present's own
// command buffer; to the encoder once the GPU is done with it.
void picture_tap(void *command_buffer_ptr, void *texture_ptr) {
    if (g_guests.load(std::memory_order_relaxed) == 0 || g_video.busy.load())
        return;
    const double now = now_seconds();
    if (now - g_video.last_capture < 1.0 / 64)  // 60 a second, whatever the display's rate
        return;
    if (g_video.in_flight.load() >= 3)  // the encoder behind: skip a frame rather than queue latency
        return;
    id<MTLCommandBuffer> command_buffer = (__bridge id<MTLCommandBuffer>)command_buffer_ptr;
    id<MTLTexture> source = (__bridge id<MTLTexture>)texture_ptr;
    // 720 lines (or the picture's own, under that); the picture's shape, a multiple of 16 wide.
    const int height = std::min<int>(720, int(source.height)) & ~1;
    int width = int(double(source.width) * height / double(source.height) + 8) & ~15;
    width = std::min(width, 1920);
    if (width < 64 || height < 64)
        return;
    if (!g_video.pipeline) {
        id<MTLDevice> device = command_buffer.device;
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:@(kScaleShader) options:nil error:&error];
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"play_vs"];
        d.fragmentFunction = [library newFunctionWithName:@"play_fs"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        g_video.pipeline = library ? [device newRenderPipelineStateWithDescriptor:d error:&error] : nil;
        MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
        s.minFilter = MTLSamplerMinMagFilterLinear;
        s.magFilter = MTLSamplerMinMagFilterLinear;
        g_video.sampler = [device newSamplerStateWithDescriptor:s];
        CVMetalTextureCacheCreate(nullptr, nullptr, device, nullptr, &g_video.texture_cache);
        if (!g_video.pipeline || !g_video.texture_cache) {
            REXLOG_ERROR("Play Together: no picture scaler ({})", error ? error.localizedDescription.UTF8String : "");
            g_guests = 0;
            return;
        }
    }
    if (width != g_video.width || height != g_video.height || !g_video.session) {
        g_video.busy = true;
        dispatch_async(g_video.queue, ^{
            if (!make_session(width, height))
                REXLOG_ERROR("Play Together: no video encoder for {}x{}", width, height);
            g_video.busy = false;
        });
        return;
    }
    CVPixelBufferRef pixels = nullptr;
    if (CVPixelBufferPoolCreatePixelBuffer(nullptr, g_video.pool, &pixels) != kCVReturnSuccess)
        return;
    CVMetalTextureRef cv_texture = nullptr;
    if (CVMetalTextureCacheCreateTextureFromImage(nullptr, g_video.texture_cache, pixels, nullptr,
                                                  MTLPixelFormatBGRA8Unorm, width, height, 0,
                                                  &cv_texture) != kCVReturnSuccess) {
        CVPixelBufferRelease(pixels);
        return;
    }
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = CVMetalTextureGetTexture(cv_texture);
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [command_buffer renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:g_video.pipeline];
    [encoder setFragmentTexture:source atIndex:0];
    [encoder setFragmentSamplerState:g_video.sampler atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];

    g_video.last_capture = now;
    g_video.in_flight.fetch_add(1);
    const CMTime pts = CMTimeMakeWithSeconds(now, 1000000);
    [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> done) {
        CFRelease(cv_texture);
        const bool drawn = done.status == MTLCommandBufferStatusCompleted;
        // On the encoder's queue: the session is only ever replaced there.
        dispatch_async(g_video.queue, ^{
            VTCompressionSessionRef session = g_video.session;
            if (!drawn || !session || int(CVPixelBufferGetWidth(pixels)) != g_video.width ||
                int(CVPixelBufferGetHeight(pixels)) != g_video.height) {
                g_video.in_flight.fetch_sub(1);
                CVPixelBufferRelease(pixels);
                return;
            }
            NSDictionary *options = nil;
            if (g_video.force_key.exchange(false))
                options = @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES};
            if (VTCompressionSessionEncodeFrame(session, pixels, pts, kCMTimeInvalid,
                                                (__bridge CFDictionaryRef)options, nullptr, nullptr) != noErr)
                g_video.in_flight.fetch_sub(1);
            CVPixelBufferRelease(pixels);
        });
    }];
}

// A guest's report each second: lower the bitrate on any loss, raise it again after 3 clean seconds.
void loss_report(uint32_t shown, uint32_t lost) {
    dispatch_async(g_video.queue, ^{
        int bitrate = g_video.bitrate.load();
        if (lost > 0) {
            bitrate = std::max(2'000'000, int(bitrate * (lost > shown / 10 ? 0.6 : 0.8)));
            g_video.clean_seconds = 0;
        } else if (++g_video.clean_seconds >= 3 && shown > 0) {
            bitrate = std::min(10'000'000, int(bitrate * 1.1));
            g_video.clean_seconds = 0;
        }
        if (bitrate != g_video.bitrate.load()) {
            g_video.adapted = true;
            g_video.bitrate = bitrate;
            if (g_video.session)
                apply_bitrate(g_video.session, bitrate);
            plog(@"bitrate %.1f Mbps (guest: %u frames, %u lost)", bitrate / 1e6, shown, lost);
        }
    });
}

// The starting bitrate from the data channel's round trip, once Helix knows it (up to 5 s after a join): a short
// trip is the same Wi-Fi, a long one Tailscale (and maybe a relay). Losses take over from there.
void bitrate_from_round_trip(int player) {
    if (!hp_round_trip)
        return;
    const int rtt = hp_round_trip(player);
    if (rtt < 0)
        return;
    dispatch_async(g_video.queue, ^{
        if (g_video.adapted)
            return;
        const int bitrate = rtt < 15 ? 8'000'000 : rtt < 40 ? 6'000'000 : rtt < 80 ? 4'000'000 : 3'000'000;
        plog(@"round trip to player %d: %d ms; starting at %.1f Mbps", player + 1, rtt, bitrate / 1e6);
        if (bitrate == g_video.bitrate.load())
            return;
        g_video.bitrate = bitrate;
        if (g_video.session)
            apply_bitrate(g_video.session, bitrate);
    });
}

// MARK: Host: sound

struct AudioEncoder {
    dispatch_queue_t queue;
    AudioConverterRef converter = nullptr;
    UInt32 frames_per_packet = 480;
    std::vector<float> pcm;  // interleaved stereo waiting for a whole packet
    double pcm_time = 0;     // capture time of pcm's first frame
    std::vector<uint8_t> cookie;
    uint32_t sequence = 0;
} g_audio_out;

struct Feed {
    const float *data;
    UInt32 frames;
};

OSStatus feed_pcm(AudioConverterRef, UInt32 *packets, AudioBufferList *io, AudioStreamPacketDescription **, void *user) {
    Feed *feed = static_cast<Feed *>(user);
    if (feed->frames == 0) {
        *packets = 0;
        return 1;  // nothing more now: the converter keeps what it has
    }
    const UInt32 n = std::min(*packets, feed->frames);
    io->mNumberBuffers = 1;
    io->mBuffers[0].mData = const_cast<float *>(feed->data);
    io->mBuffers[0].mDataByteSize = n * 8;
    io->mBuffers[0].mNumberChannels = 2;
    feed->data += n * 2;
    feed->frames -= n;
    *packets = n;
    return noErr;
}

bool make_audio_encoder() {
    AudioStreamBasicDescription in = {};
    in.mSampleRate = kSampleRate;
    in.mFormatID = kAudioFormatLinearPCM;
    in.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    in.mBytesPerPacket = 8;
    in.mFramesPerPacket = 1;
    in.mBytesPerFrame = 8;
    in.mChannelsPerFrame = 2;
    in.mBitsPerChannel = 32;
    AudioStreamBasicDescription out = {};
    out.mSampleRate = kSampleRate;
    out.mFormatID = kAudioFormatMPEG4AAC_ELD;
    out.mChannelsPerFrame = 2;
    out.mFramesPerPacket = 480;
    if (AudioConverterNew(&in, &out, &g_audio_out.converter) != noErr) {
        out.mFramesPerPacket = 0;
        if (AudioConverterNew(&in, &out, &g_audio_out.converter) != noErr) {
            REXLOG_ERROR("Play Together: no AAC-ELD encoder");
            return false;
        }
    }
    UInt32 bitrate = 96000;
    AudioConverterSetProperty(g_audio_out.converter, kAudioConverterEncodeBitRate, sizeof(bitrate), &bitrate);
    UInt32 size = sizeof(out);
    AudioConverterGetProperty(g_audio_out.converter, kAudioConverterCurrentOutputStreamDescription, &size, &out);
    g_audio_out.frames_per_packet = out.mFramesPerPacket ? out.mFramesPerPacket : 480;
    UInt32 cookie_size = 0;
    if (AudioConverterGetPropertyInfo(g_audio_out.converter, kAudioConverterCompressionMagicCookie, &cookie_size,
                                      nullptr) == noErr &&
        cookie_size) {
        g_audio_out.cookie.resize(cookie_size);
        AudioConverterGetProperty(g_audio_out.converter, kAudioConverterCompressionMagicCookie, &cookie_size,
                                  g_audio_out.cookie.data());
        g_audio_out.cookie.resize(cookie_size);
    }
    plog(@"sound: AAC-ELD 96 kbps, %u frames (%.0f ms) a packet", unsigned(g_audio_out.frames_per_packet),
         g_audio_out.frames_per_packet * 1000.0 / kSampleRate);
    return true;
}

void encode_audio() {
    const UInt32 fpp = g_audio_out.frames_per_packet;
    uint8_t packet[kMaxData];
    while (g_audio_out.pcm.size() / 2 >= fpp) {
        Feed feed{g_audio_out.pcm.data(), fpp};
        UInt32 packets = 1;
        AudioStreamPacketDescription description = {};
        AudioBufferList list;
        list.mNumberBuffers = 1;
        list.mBuffers[0].mNumberChannels = 2;
        list.mBuffers[0].mDataByteSize = kMaxData - kAudioHeader;
        list.mBuffers[0].mData = packet + kAudioHeader;
        const uint32_t captured = ms_of(g_audio_out.pcm_time);
        const OSStatus status =
            AudioConverterFillComplexBuffer(g_audio_out.converter, feed_pcm, &feed, &packets, &list, &description);
        const UInt32 consumed = fpp - feed.frames;
        g_audio_out.pcm.erase(g_audio_out.pcm.begin(), g_audio_out.pcm.begin() + consumed * 2);
        g_audio_out.pcm_time += consumed / kSampleRate;
        if (packets == 1 && list.mBuffers[0].mDataByteSize) {
            packet[0] = kAudio;
            packet[1] = packet[2] = packet[3] = 0;
            const uint32_t sequence = ++g_audio_out.sequence;
            std::memcpy(packet + 4, &sequence, 4);
            std::memcpy(packet + 8, &captured, 4);
            hp_send_data(HELIX_PLAY_EVERYONE, packet, kAudioHeader + list.mBuffers[0].mDataByteSize);
            g_stats.audio_packets.fetch_add(1, std::memory_order_relaxed);
        }
        if (consumed == 0 || (status != noErr && status != 1))
            break;
    }
}

// The audio output thread, every 256 frames (about 5 ms).
void sound_tap(const float *stereo, uint32_t frames) {
    static double last_call = 0;
    const double captured = now_seconds();
    const double gap = captured - last_call;
    last_call = captured;
    if (g_guests.load(std::memory_order_relaxed) == 0)
        return;
    if (gap > 0.025 && gap < 5) {  // the game's own sound stalling, which guests hear too
        g_stats.tap_gaps.fetch_add(1, std::memory_order_relaxed);
        const uint32_t ms = uint32_t(gap * 1000);
        uint32_t prev = g_stats.tap_gap_max_ms.load(std::memory_order_relaxed);
        while (ms > prev && !g_stats.tap_gap_max_ms.compare_exchange_weak(prev, ms, std::memory_order_relaxed)) {
        }
    }
    NSData *copy = [NSData dataWithBytes:stereo length:frames * 8];
    dispatch_async(g_audio_out.queue, ^{
        if (!g_audio_out.converter)
            return;
        if (g_audio_out.pcm.empty())
            g_audio_out.pcm_time = captured;
        const float *p = static_cast<const float *>(copy.bytes);
        g_audio_out.pcm.insert(g_audio_out.pcm.end(), p, p + copy.length / 4);
        if (g_audio_out.pcm.size() > 48000 * 2) {  // never more than a second behind
            g_audio_out.pcm.clear();
            g_audio_out.pcm_time = captured;
        }
        encode_audio();
    });
}

void send_hello(int player) {
    std::vector<uint8_t> hello;
    put<uint8_t>(hello, kHello);
    put<uint32_t>(hello, kProtocol);
    const std::string build = build_number();
    hello.insert(hello.end(), build.begin(), build.end());
    hp_send_control(player, hello.data(), hello.size());
    dispatch_async(g_audio_out.queue, ^{
        if (g_audio_out.cookie.empty())
            return;
        std::vector<uint8_t> message;
        put<uint8_t>(message, kAudioCookie);
        message.insert(message.end(), g_audio_out.cookie.begin(), g_audio_out.cookie.end());
        hp_send_control(player, message.data(), message.size());
    });
    g_video.force_key = true;
}

// MARK: Guest: clock

// The lowest (arrival - host capture time) seen lately: the host's clock against ours plus the fastest trip. A packet
// later than that by more than the jitter buffer holds is late. Renewed every 10 s (the clocks drift, the route
// changes).
std::mutex g_clock_mutex;
int64_t g_offset_floor = INT64_MAX, g_offset_next = INT64_MAX;
double g_offset_renew = 0;

// How late this packet is, in ms, over the fastest trip lately.
int64_t lateness(uint32_t captured) {
    const double now = now_seconds();
    const int64_t offset = int64_t(ms_of(now)) - int64_t(captured);
    std::lock_guard<std::mutex> lock(g_clock_mutex);
    g_offset_next = std::min(g_offset_next, offset);
    if (g_offset_floor == INT64_MAX || offset < g_offset_floor)
        g_offset_floor = offset;
    if (now >= g_offset_renew) {
        if (g_offset_renew != 0)
            g_offset_floor = g_offset_next;
        g_offset_next = INT64_MAX;
        g_offset_renew = now + 10;
    }
    return offset - g_offset_floor;
}

// MARK: Guest: picture

struct Assembly {
    uint8_t codec = 0;
    bool key = false;
    uint16_t count = 0, received = 0;
    std::vector<uint8_t> bytes;
    std::vector<bool> have;
    size_t last_size = 0;
    double first = 0;
};

struct Viewer {
    dispatch_queue_t video_queue;
    std::map<uint32_t, Assembly> frames;
    uint32_t next = 0;           // the frame that continues the picture
    bool waiting_key = true;
    double key_requested = 0;
    uint8_t codec = 0;
    CMVideoFormatDescriptionRef format = nullptr;
    AVSampleBufferDisplayLayer *layer;
    uint32_t shown = 0, lost = 0;
    double report_at = 0;
    bool any_picture = false;
} g_view;

void request_key() {
    const double now = now_seconds();
    if (now - g_view.key_requested < 0.25)
        return;
    g_view.key_requested = now;
    const uint8_t message = kKeyRequest;
    hp_send_control(0, &message, 1);
    g_stats.key_requests.fetch_add(1, std::memory_order_relaxed);
}

void show_frame(const Assembly &a) {
    const uint8_t *p = a.bytes.data();
    size_t n = a.bytes.size();
    if (a.key) {
        if (n < 1)
            return;
        const size_t sets = p[0];
        size_t at = 1;
        std::vector<const uint8_t *> pointers;
        std::vector<size_t> sizes;
        for (size_t i = 0; i < sets; ++i) {
            if (at + 2 > n)
                return;
            const uint16_t size = get<uint16_t>(p + at);
            at += 2;
            if (at + size > n)
                return;
            pointers.push_back(p + at);
            sizes.push_back(size);
            at += size;
        }
        CMVideoFormatDescriptionRef format = nullptr;
        const OSStatus status =
            a.codec == kCodecHEVC
                ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(nullptr, sets, pointers.data(), sizes.data(), 4,
                                                                      nullptr, &format)
                : CMVideoFormatDescriptionCreateFromH264ParameterSets(nullptr, sets, pointers.data(), sizes.data(), 4,
                                                                      &format);
        if (status != noErr)
            return;
        if (g_view.format)
            CFRelease(g_view.format);
        g_view.format = format;
        g_view.codec = a.codec;
        p += at;
        n -= at;
    }
    if (!g_view.format || n == 0)
        return;
    CMBlockBufferRef block = nullptr;
    if (CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, n, nullptr, nullptr, 0, n, 0, &block) != noErr)
        return;
    CMBlockBufferReplaceDataBytes(p, block, 0, n);
    CMSampleBufferRef sample = nullptr;
    const size_t sample_size = n;
    CMSampleBufferCreateReady(nullptr, block, g_view.format, 1, 0, nullptr, 1, &sample_size, &sample);
    CFRelease(block);
    if (!sample)
        return;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
    CFMutableDictionaryRef first = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    CFDictionarySetValue(first, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    AVSampleBufferVideoRenderer *renderer = g_view.layer.sampleBufferRenderer;
    if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [renderer flush];
        g_view.waiting_key = true;
        request_key();
    } else {
        [renderer enqueueSampleBuffer:sample];
        ++g_view.shown;
        g_stats.frames.fetch_add(1, std::memory_order_relaxed);
        if (!g_view.any_picture) {
            g_view.any_picture = true;
            dispatch_async(dispatch_get_main_queue(), ^{ banner(nil); });
        }
    }
    CFRelease(sample);
}

// Lost: everything up to the next full frame is undecodable.
void picture_broke() {
    ++g_view.lost;
    g_stats.frames_lost.fetch_add(1, std::memory_order_relaxed);
    g_view.waiting_key = true;
    for (auto it = g_view.frames.begin(); it != g_view.frames.end();)
        it = it->second.key ? std::next(it) : g_view.frames.erase(it);
    request_key();
}

void video_fragment(const uint8_t *p, size_t n) {
    if (n <= kVideoHeader)
        return;
    const uint8_t codec = p[1];
    const bool key = p[2] & 1;
    const uint32_t id = get<uint32_t>(p + 4);
    const uint16_t fragment = get<uint16_t>(p + 8), count = get<uint16_t>(p + 10);
    if (count == 0 || fragment >= count)
        return;
    g_stats.video_packets.fetch_add(1, std::memory_order_relaxed);
    const int64_t late = lateness(get<uint32_t>(p + 12));
    const double now = now_seconds();
    if (!g_view.waiting_key && int32_t(id - g_view.next) < 0)
        return;  // already past it
    if (g_view.waiting_key && !key) {
        if (now - g_view.key_requested > 0.5)
            request_key();  // the full frame asked for went missing too
        return;
    }
    Assembly &a = g_view.frames[id];
    if (a.count == 0) {
        a.codec = codec;
        a.key = key;
        a.count = count;
        a.bytes.resize(size_t(count) * kVideoChunk);
        a.have.assign(count, false);
        a.first = now;
    }
    if (a.count != count || a.have[fragment])
        return;
    a.have[fragment] = true;
    ++a.received;
    const size_t size = n - kVideoHeader;
    std::memcpy(a.bytes.data() + size_t(fragment) * kVideoChunk, p + kVideoHeader, size);
    if (fragment == count - 1)
        a.last_size = size;
    if (a.received == a.count) {  // how late the picture is when whole (shown at once from here)
        g_stats.video_latency_sum.fetch_add(late, std::memory_order_relaxed);
        g_stats.video_latency_n.fetch_add(1, std::memory_order_relaxed);
    }

    // Whole frames, in order, from the one that continues the picture (or any full frame while waiting for one).
    for (;;) {
        auto it = g_view.waiting_key ? g_view.frames.end() : g_view.frames.find(g_view.next);
        if (g_view.waiting_key) {
            for (auto k = g_view.frames.begin(); k != g_view.frames.end(); ++k)
                if (k->second.key && k->second.received == k->second.count)
                    it = k;  // the newest complete one
        }
        if (it == g_view.frames.end() || it->second.received != it->second.count)
            break;
        Assembly done = std::move(it->second);
        const uint32_t done_id = it->first;
        done.bytes.resize(size_t(done.count - 1) * kVideoChunk + done.last_size);
        g_view.frames.erase(g_view.frames.begin(), std::next(g_view.frames.find(done_id)));
        g_view.waiting_key = false;
        g_view.next = done_id + 1;
        show_frame(done);
    }
    // A frame still missing pieces while later ones arrive, or for too long: gone.
    if (!g_view.waiting_key && !g_view.frames.empty()) {
        auto oldest = g_view.frames.begin();
        const bool overtaken = int32_t(g_view.frames.rbegin()->first - g_view.next) >= 3;
        if (overtaken || now - oldest->second.first > 0.12 ||
            (oldest->first != g_view.next && now - oldest->second.first > 0.05))
            picture_broke();
    }
    if (g_view.waiting_key)
        for (auto it = g_view.frames.begin(); it != g_view.frames.end();)
            it = now - it->second.first > 0.3 ? g_view.frames.erase(it) : std::next(it);
    if (now >= g_view.report_at) {
        g_view.report_at = now + 1.0;
        std::vector<uint8_t> report;
        put<uint8_t>(report, kLossReport);
        put<uint32_t>(report, g_view.shown);
        put<uint32_t>(report, g_view.lost);
        hp_send_control(0, report.data(), report.size());
        g_view.shown = g_view.lost = 0;
    }
}

// MARK: Guest: sound

struct AudioPlayer {
    dispatch_queue_t queue;
    AudioConverterRef decoder = nullptr;
    AVAudioEngine *engine;
    // A single-producer, single-consumer ring of interleaved stereo: the decoder in, the render thread out.
    static constexpr uint32_t kCapacity = 48000;  // frames
    float ring[kCapacity * 2];
    std::atomic<uint32_t> write{0}, read{0};
    std::atomic<bool> playing{false};
    // The render thread's own: how full it aims to keep the ring (grows after running dry, shrinks back after 10 s
    // without), the queue smoothed, where between two frames it reads, and how far into a fade-in it is.
    uint32_t target = 0;
    // Set by the decoder: the worst lateness of the last 10 to 20 s plus 10 ms, in frames. The target never goes
    // below it, so a route that is steadily 70 ms jittery holds about 80 ms instead of running dry every minute.
    std::atomic<uint32_t> floor{0};
    int64_t late_now = 0, late_before = 0;
    double late_window = 0;
    double smoothed = 0, phase = 0;
    uint64_t since_dry = 0;
    uint32_t fade = 0;
    bool started = false;
    const uint8_t *packet = nullptr;
    UInt32 packet_size = 0;
    AudioStreamPacketDescription description{};
    uint32_t last_sequence = 0;
} *g_audio_in;

OSStatus feed_packet(AudioConverterRef, UInt32 *packets, AudioBufferList *io, AudioStreamPacketDescription **out,
                     void *user) {
    AudioPlayer *a = static_cast<AudioPlayer *>(user);
    if (!a->packet) {
        *packets = 0;
        return 1;
    }
    io->mNumberBuffers = 1;
    io->mBuffers[0].mData = const_cast<uint8_t *>(a->packet);
    io->mBuffers[0].mDataByteSize = a->packet_size;
    io->mBuffers[0].mNumberChannels = 2;
    a->description = {0, 0, a->packet_size};
    if (out)
        *out = &a->description;
    *packets = 1;
    a->packet = nullptr;
    return noErr;
}

void audio_cookie(const uint8_t *p, size_t n) {
    std::vector<uint8_t> cookie(p, p + n);
    dispatch_async(g_audio_in->queue, ^{
        if (g_audio_in->decoder)
            return;
        AudioStreamBasicDescription in = {};
        in.mSampleRate = kSampleRate;
        in.mFormatID = kAudioFormatMPEG4AAC_ELD;
        in.mChannelsPerFrame = 2;
        in.mFramesPerPacket = 0;
        UInt32 size = sizeof(in);
        AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, UInt32(cookie.size()), cookie.data(), &size, &in);
        AudioStreamBasicDescription out = {};
        out.mSampleRate = kSampleRate;
        out.mFormatID = kAudioFormatLinearPCM;
        out.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
        out.mBytesPerPacket = 8;
        out.mFramesPerPacket = 1;
        out.mBytesPerFrame = 8;
        out.mChannelsPerFrame = 2;
        out.mBitsPerChannel = 32;
        if (AudioConverterNew(&in, &out, &g_audio_in->decoder) != noErr) {
            REXLOG_ERROR("Play Together: no AAC-ELD decoder");
            return;
        }
        AudioConverterSetProperty(g_audio_in->decoder, kAudioConverterDecompressionMagicCookie, UInt32(cookie.size()),
                                  cookie.data());
    });
}

// Sound: a jitter buffer that starts at 60 ms (or the worst recent lateness plus 10 ms, if more), grows by 20 ms each
// time it runs dry (up to 160) and shrinks by 5 ms after each 10 s without (down to 40, or that lateness). Playback runs up to 0.5% fast or slow to hold it there, which also absorbs
// the two devices' clocks drifting apart. Lost packets play as silence so what follows stays in step; late ones
// still play (the speed correction takes the delay back out); over 120 ms too much is queued and the excess goes.
constexpr uint32_t kStartFrames = 2880, kMinFrames = 1920, kMaxTarget = 7680, kGrowFrames = 960, kShrinkFrames = 240;
constexpr uint32_t kTrimOver = 5760;

void audio_packet(const uint8_t *p, size_t n) {
    if (n <= kAudioHeader)
        return;
    g_stats.audio_packets.fetch_add(1, std::memory_order_relaxed);
    std::vector<uint8_t> packet(p + kAudioHeader, p + n);
    const uint32_t sequence = get<uint32_t>(p + 4);
    const int64_t late = lateness(get<uint32_t>(p + 8));
    dispatch_async(g_audio_in->queue, ^{
        AudioPlayer *a = g_audio_in;
        if (!a->decoder)
            return;
        if (a->last_sequence && int32_t(sequence - a->last_sequence) <= 0) {
            g_stats.audio_late.fetch_add(1, std::memory_order_relaxed);
            return;  // out of order: its moment has passed
        }
        {
            const double now = now_seconds();
            if (now >= a->late_window) {
                a->late_before = a->late_now;
                a->late_now = 0;
                a->late_window = now + 10;
            }
            a->late_now = std::max(a->late_now, late);
            const int64_t worst = std::max(a->late_now, a->late_before) + 10;
            a->floor.store(uint32_t(std::min<int64_t>(worst * int64_t(kSampleRate) / 1000, kMaxTarget)),
                           std::memory_order_relaxed);
        }
        if (late > 0) {
            uint32_t prev = g_stats.audio_late_max.load(std::memory_order_relaxed);
            while (uint32_t(late) > prev &&
                   !g_stats.audio_late_max.compare_exchange_weak(prev, uint32_t(late), std::memory_order_relaxed)) {
            }
        }
        const uint32_t missing = a->last_sequence ? sequence - a->last_sequence - 1 : 0;
        a->last_sequence = sequence;
        float pcm[2048 * 2];
        UInt32 frames = 2048;
        AudioBufferList list;
        list.mNumberBuffers = 1;
        list.mBuffers[0].mNumberChannels = 2;
        list.mBuffers[0].mDataByteSize = sizeof(pcm);
        list.mBuffers[0].mData = pcm;
        a->packet = packet.data();
        a->packet_size = UInt32(packet.size());
        AudioConverterFillComplexBuffer(a->decoder, feed_packet, a, &frames, &list, nullptr);
        a->packet = nullptr;
        uint32_t write = a->write.load(std::memory_order_relaxed);
        const uint32_t read = a->read.load(std::memory_order_acquire);
        // A few packets lost: their time as silence, so what follows stays in step.
        if (missing > 0 && missing <= 5 && a->playing.load(std::memory_order_relaxed)) {
            g_stats.audio_lost.fetch_add(missing, std::memory_order_relaxed);
            const uint32_t silence = std::min<uint32_t>(missing * frames, AudioPlayer::kCapacity - (write - read));
            for (uint32_t i = 0; i < silence; ++i) {
                const uint32_t at = (write + i) % AudioPlayer::kCapacity;
                a->ring[at * 2] = a->ring[at * 2 + 1] = 0;
            }
            write += silence;
        } else if (missing > 5) {
            g_stats.audio_lost.fetch_add(missing, std::memory_order_relaxed);
        }
        if (write - read + frames > AudioPlayer::kCapacity) {
            a->write.store(write, std::memory_order_release);
            return;
        }
        for (UInt32 i = 0; i < frames; ++i) {
            const uint32_t at = (write + i) % AudioPlayer::kCapacity;
            a->ring[at * 2] = pcm[i * 2];
            a->ring[at * 2 + 1] = pcm[i * 2 + 1];
        }
        a->write.store(write + frames, std::memory_order_release);
        // When this packet plays: how late it is now plus what's queued ahead of it.
        g_stats.audio_latency_sum.fetch_add(late + int64_t(write - read) * 1000 / int64_t(kSampleRate),
                                            std::memory_order_relaxed);
        g_stats.audio_latency_n.fetch_add(1, std::memory_order_relaxed);
    });
}

void start_audio_player() {
    AudioPlayer *a = g_audio_in;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    [session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:0 error:nil];
    [session setPreferredIOBufferDuration:0.005 error:nil];
    [session setActive:YES error:nil];
    a->engine = [AVAudioEngine new];
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kSampleRate channels:2];
    AVAudioSourceNode *source = [[AVAudioSourceNode alloc]
        initWithFormat:format
           renderBlock:^OSStatus(BOOL *silence, const AudioTimeStamp *, AVAudioFrameCount frames,
                                 AudioBufferList *out) {
               float *left = static_cast<float *>(out->mBuffers[0].mData);
               float *right = out->mNumberBuffers > 1 ? static_cast<float *>(out->mBuffers[1].mData) : left;
               uint32_t read = a->read.load(std::memory_order_relaxed);
               const uint32_t write = a->write.load(std::memory_order_acquire);
               uint32_t queued = write - read;
               const uint32_t floor = a->floor.load(std::memory_order_relaxed);
               if (a->target < floor)
                   a->target = floor;
               if (a->target == 0)
                   a->target = kStartFrames;
               g_stats.buffer_ms.store(queued * 1000 / uint32_t(kSampleRate), std::memory_order_relaxed);
               g_stats.audio_target_ms.store(a->target * 1000 / uint32_t(kSampleRate), std::memory_order_relaxed);
               auto quiet = [&] {
                   std::memset(left, 0, frames * 4);
                   if (right != left)
                       std::memset(right, 0, frames * 4);
               };
               if (!a->playing.load(std::memory_order_relaxed)) {
                   if (a->started)
                       g_stats.audio_gap_frames.fetch_add(frames, std::memory_order_relaxed);
                   if (queued < a->target) {
                       quiet();
                       *silence = YES;
                       return noErr;
                   }
                   a->playing.store(true, std::memory_order_relaxed);
                   a->started = true;
                   a->smoothed = queued;
                   a->phase = 0;
                   a->fade = 96;  // 2 ms in, no click
               }
               if (queued > a->target + kTrimOver) {  // a burst far past the buffer: drop the oldest
                   g_stats.audio_dropped.fetch_add(queued - a->target, std::memory_order_relaxed);
                   read = write - a->target;
                   queued = a->target;
                   a->smoothed = queued;
               }
               // Hold the queue at the target: 10 ms over plays 0.2% fast.
               a->smoothed += (double(queued) - a->smoothed) * 0.02;
               const double error_ms = (a->smoothed - double(a->target)) * 1000.0 / kSampleRate;
               const double speed = 1.0 + std::clamp(error_ms * 0.0002, -0.005, 0.005);
               g_stats.audio_ppm.store(int32_t((speed - 1.0) * 1e6), std::memory_order_relaxed);
               double pos = a->phase;
               AVAudioFrameCount i = 0;
               for (; i < frames; ++i) {
                   const uint32_t whole = uint32_t(pos);
                   if (whole + 1 >= queued)
                       break;
                   const float t = float(pos - whole);
                   const uint32_t at = (read + whole) % AudioPlayer::kCapacity;
                   const uint32_t next = (at + 1) % AudioPlayer::kCapacity;
                   float l = a->ring[at * 2] + (a->ring[next * 2] - a->ring[at * 2]) * t;
                   float r = a->ring[at * 2 + 1] + (a->ring[next * 2 + 1] - a->ring[at * 2 + 1]) * t;
                   if (a->fade) {
                       const float g = 1.0f - float(a->fade) / 96.0f;
                       l *= g;
                       r *= g;
                       --a->fade;
                   }
                   left[i] = l;
                   right[i] = r;
                   pos += speed;
               }
               if (i < frames) {  // ran dry: fade what's left of this buffer to silence, then buffer up more
                   for (AVAudioFrameCount j = i; j < frames; ++j)
                       left[j] = right[j] = 0;
                   for (AVAudioFrameCount j = 0; j < std::min<AVAudioFrameCount>(i, 48); ++j) {
                       const float g = float(j) / 48.0f;
                       left[i - 1 - j] *= g;
                       right[i - 1 - j] *= g;
                   }
                   g_stats.audio_underruns.fetch_add(1, std::memory_order_relaxed);
                   g_stats.audio_gap_frames.fetch_add(frames - i, std::memory_order_relaxed);
                   a->playing.store(false, std::memory_order_relaxed);
                   a->target = std::min(a->target + kGrowFrames, kMaxTarget);
                   a->since_dry = 0;
                   a->read.store(read + std::min<uint32_t>(uint32_t(pos), queued), std::memory_order_release);
                   a->phase = 0;
                   return noErr;
               }
               a->since_dry += frames;
               if (a->since_dry >= 10 * uint64_t(kSampleRate) && a->target > std::max(kMinFrames, floor)) {
                   a->target = std::max(a->target - kShrinkFrames, std::max(kMinFrames, floor));
                   a->since_dry = 0;
               }
               const uint32_t used = uint32_t(pos);
               a->phase = pos - used;
               a->read.store(read + used, std::memory_order_release);
               return noErr;
           }];
    [a->engine attachNode:source];
    [a->engine connect:source to:a->engine.mainMixerNode format:format];
    NSError *error = nil;
    if (![a->engine startAndReturnError:&error])
        REXLOG_ERROR("Play Together: no sound ({})", error.localizedDescription.UTF8String);
}

void stop_audio_player() {
    AudioPlayer *a = g_audio_in;
    if (!a)
        return;
    [a->engine stop];
    a->engine = nil;
    dispatch_sync(a->queue, ^{
        if (a->decoder) {
            AudioConverterDispose(a->decoder);
            a->decoder = nullptr;
        }
        a->last_sequence = 0;
        a->write = 0;
        a->read = 0;
        a->playing = false;
        a->target = 0;
        a->started = false;
        a->floor = 0;
        a->late_now = a->late_before = 0;
        a->late_window = 0;
    });
}

// MARK: Guest: controller

dispatch_source_t g_pad_timer;
std::atomic<void *> g_view_touch{nullptr};  // the viewer's on-screen controls (kept alive by its controller)
uint8_t g_pad_history[kPadHistory][12];
uint32_t g_pad_sequence = 0;

// The keyboard as the guest's controller, laid out as in the game (rayman_legends_app.h): WASD or the arrows move,
// Space or K jumps (✕), J attacks (□), L or Backspace (○), I (△), E or U runs (R2), Q (L2), Return or Enter is
// Options (pause, and joining as a player), Tab is Back. Keys come as presses to the viewer (all a game in a Helix
// window gets) and from GameController's keyboard, whichever has them.
std::atomic<uint64_t> g_keys[4];  // HID usage codes 0-255 held, from presses

void key_set(int code, bool down) {
    if (code < 0 || code > 255)
        return;
    const uint64_t bit = uint64_t(1) << (code & 63);
    if (down)
        g_keys[code >> 6].fetch_or(bit, std::memory_order_relaxed);
    else
        g_keys[code >> 6].fetch_and(~bit, std::memory_order_relaxed);
}

bool read_keyboard(uint8_t state[12]) {
    GCKeyboardInput *k = GCKeyboard.coalescedKeyboard.keyboardInput;
    auto held = [&](GCKeyCode code) {
        const int c = int(code);
        if (c >= 0 && c < 256 && (g_keys[c >> 6].load(std::memory_order_relaxed) >> (c & 63) & 1))
            return true;
        return k && [k buttonForKeyCode:code].isPressed;
    };
    auto any = [&](std::initializer_list<GCKeyCode> codes) {
        for (GCKeyCode c : codes)
            if (held(c))
                return true;
        return false;
    };
    uint16_t buttons = 0;
    if (any({GCKeyCodeSpacebar, GCKeyCodeKeyK})) buttons |= 0x1000;
    if (any({GCKeyCodeKeyL, GCKeyCodeDeleteOrBackspace})) buttons |= 0x2000;
    if (any({GCKeyCodeKeyJ})) buttons |= 0x4000;
    if (any({GCKeyCodeKeyI})) buttons |= 0x8000;
    if (any({GCKeyCodeReturnOrEnter, GCKeyCodeKeypadEnter})) buttons |= 0x0010;
    if (any({GCKeyCodeTab})) buttons |= 0x0020;
    const bool left = any({GCKeyCodeKeyA, GCKeyCodeLeftArrow}), right = any({GCKeyCodeKeyD, GCKeyCodeRightArrow});
    const bool up = any({GCKeyCodeKeyW, GCKeyCodeUpArrow}), down = any({GCKeyCodeKeyS, GCKeyCodeDownArrow});
    const int16_t lx = int16_t((right ? 32767 : 0) - (left ? 32767 : 0));
    const int16_t ly = int16_t((up ? 32767 : 0) - (down ? 32767 : 0));
    const uint8_t rt = any({GCKeyCodeKeyE, GCKeyCodeKeyU}) ? 255 : 0;
    const uint8_t lt = any({GCKeyCodeKeyQ}) ? 255 : 0;
    if (!buttons && !lx && !ly && !rt && !lt)
        return false;
    std::memcpy(state, &buttons, 2);
    state[2] = lt;
    state[3] = rt;
    std::memcpy(state + 4, &lx, 2);
    std::memcpy(state + 6, &ly, 2);
    return true;
}

void read_pad(uint8_t state[12]) {
    std::memset(state, 0, 12);
    GCController *controller = GCController.current;
    if (!controller.extendedGamepad)
        for (GCController *c in GCController.controllers)
            if (c.extendedGamepad) {
                controller = c;
                break;
            }
    GCExtendedGamepad *pad = controller.extendedGamepad;
    if (!pad) {
        // No controller: the keyboard, then the on-screen controls (shown when there's no keyboard either).
        if (read_keyboard(state))
            return;
        RLTouchPad *touch = (__bridge RLTouchPad *)g_view_touch.load();
        if (!touch || !touch.active)
            return;
        const RlTouchState t = [touch state];
        std::memcpy(state, &t.buttons, 2);
        state[2] = t.left_trigger;
        state[3] = t.right_trigger;
        std::memcpy(state + 4, &t.lx, 2);
        std::memcpy(state + 6, &t.ly, 2);
        return;
    }
    uint16_t buttons = 0;
    auto bit = [&](GCControllerButtonInput *b, uint16_t mask) {
        if (b.isPressed)
            buttons |= mask;
    };
    bit(pad.dpad.up, 0x0001);
    bit(pad.dpad.down, 0x0002);
    bit(pad.dpad.left, 0x0004);
    bit(pad.dpad.right, 0x0008);
    bit(pad.buttonMenu, 0x0010);
    bit(pad.buttonOptions, 0x0020);
    bit(pad.leftThumbstickButton, 0x0040);
    bit(pad.rightThumbstickButton, 0x0080);
    bit(pad.leftShoulder, 0x0100);
    bit(pad.rightShoulder, 0x0200);
    bit(pad.buttonA, 0x1000);
    bit(pad.buttonB, 0x2000);
    bit(pad.buttonX, 0x4000);
    bit(pad.buttonY, 0x8000);
    auto axis = [](float v) { return int16_t(std::clamp(v, -1.0f, 1.0f) * 32767.0f); };
    const uint8_t lt = uint8_t(std::clamp(pad.leftTrigger.value, 0.0f, 1.0f) * 255.0f + 0.5f);
    const uint8_t rt = uint8_t(std::clamp(pad.rightTrigger.value, 0.0f, 1.0f) * 255.0f + 0.5f);
    const int16_t sticks[4] = {axis(pad.leftThumbstick.xAxis.value), axis(pad.leftThumbstick.yAxis.value),
                               axis(pad.rightThumbstick.xAxis.value), axis(pad.rightThumbstick.yAxis.value)};
    std::memcpy(state, &buttons, 2);
    state[2] = lt;
    state[3] = rt;
    std::memcpy(state + 4, sticks, 8);
}

void send_pad() {
    std::memmove(g_pad_history[1], g_pad_history[0], sizeof(g_pad_history[0]) * (kPadHistory - 1));
    read_pad(g_pad_history[0]);
    ++g_pad_sequence;
    const int count = int(std::min<uint32_t>(g_pad_sequence, kPadHistory));
    uint8_t packet[8 + kPadHistory * 12];
    packet[0] = kPad;
    packet[1] = uint8_t(count);
    packet[2] = packet[3] = 0;
    std::memcpy(packet + 4, &g_pad_sequence, 4);
    std::memcpy(packet + 8, g_pad_history, size_t(count) * 12);
    hp_send_data(0, packet, 8 + size_t(count) * 12);
}

void start_pad_sender() {
    g_pad_sequence = 0;
    g_pad_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                         dispatch_queue_create("rl.play.pad", DISPATCH_QUEUE_SERIAL));
    dispatch_source_set_timer(g_pad_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 120, NSEC_PER_SEC / 1000);
    dispatch_source_set_event_handler(g_pad_timer, ^{ send_pad(); });
    dispatch_resume(g_pad_timer);
}

void stop_pad_sender() {
    if (g_pad_timer) {
        dispatch_source_cancel(g_pad_timer);
        g_pad_timer = nil;
    }
}

// MARK: UI

UIWindowScene *scene() {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class])
            return (UIWindowScene *)s;
    return nil;
}

// A line over whatever is showing (the game, the viewer), for a few seconds; nil hides it.
UIWindow *g_banner_window;
UILabel *g_banner_label;
NSUInteger g_banner_serial = 0;

void banner(NSString *text, bool sticky) {
    if (!text) {
        g_banner_window.hidden = YES;
        return;
    }
    if (!g_banner_window) {
        UIWindowScene *s = scene();
        g_banner_window = s ? [[UIWindow alloc] initWithWindowScene:s] : [[UIWindow alloc] init];
        g_banner_window.windowLevel = UIWindowLevelAlert + 10;
        g_banner_window.userInteractionEnabled = NO;
        g_banner_window.backgroundColor = UIColor.clearColor;
        UIViewController *root = [UIViewController new];
        root.view.backgroundColor = UIColor.clearColor;
        root.view.userInteractionEnabled = NO;
        g_banner_window.rootViewController = root;
        g_banner_label = [UILabel new];
        g_banner_label.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        g_banner_label.textColor = UIColor.whiteColor;
        g_banner_label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
        g_banner_label.textAlignment = NSTextAlignmentCenter;
        g_banner_label.numberOfLines = 2;
        g_banner_label.layer.cornerRadius = 14;
        g_banner_label.layer.masksToBounds = YES;
        g_banner_label.translatesAutoresizingMaskIntoConstraints = NO;
        [root.view addSubview:g_banner_label];
        [NSLayoutConstraint activateConstraints:@[
            [g_banner_label.centerXAnchor constraintEqualToAnchor:root.view.centerXAnchor],
            [g_banner_label.topAnchor constraintEqualToAnchor:root.view.safeAreaLayoutGuide.topAnchor constant:12],
            [g_banner_label.widthAnchor constraintLessThanOrEqualToAnchor:root.view.widthAnchor multiplier:0.8],
            [g_banner_label.heightAnchor constraintGreaterThanOrEqualToConstant:40],
        ]];
    }
    g_banner_label.text = [NSString stringWithFormat:@"   %@   ", text];
    g_banner_window.hidden = NO;
    const NSUInteger serial = ++g_banner_serial;
    if (sticky)
        return;  // up until replaced or hidden (a guest waiting for the host's picture)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (serial == g_banner_serial)
            g_banner_window.hidden = YES;  // out of the hierarchy: no compositing over the game
    });
}

void banner_async(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{ banner(text); });
}

std::string name_of(int player) {
    std::lock_guard<std::mutex> lock(g_names_mutex);
    auto it = g_names.find(player);
    return it != g_names.end() && !it->second.empty() ? it->second : "Player " + std::to_string(player + 1);
}

// MARK: Guest: viewer screen

}  // namespace

@interface RLPlayView : UIView
@end
@implementation RLPlayView
+ (Class)layerClass {
    return AVSampleBufferDisplayLayer.class;
}
@end

@interface RLPlayViewController : UIViewController
@property(nonatomic, strong) RLTouchPad *touch;
@property(nonatomic, strong) UISegmentedControl *fit;
@end
@implementation RLPlayViewController
// How the host's picture meets this screen: Fit (all of it, bars where the shapes differ), Fill (the whole screen,
// the overflow cut off) or Stretch (the whole screen, reshaped). Remembered.
static NSString *const kViewerFit = @"play.viewerFit";
- (void)loadView {
    RLPlayView *view = [RLPlayView new];
    view.backgroundColor = UIColor.blackColor;
    self.view = view;
    self.touch = [[RLTouchPad alloc] initWithFrame:view.bounds];
    [view addSubview:self.touch];
    g_view_touch = (__bridge void *)self.touch;
    self.fit = [[UISegmentedControl alloc] initWithItems:@[ @"Fit", @"Fill", @"Stretch" ]];
    self.fit.selectedSegmentIndex = [NSUserDefaults.standardUserDefaults integerForKey:kViewerFit];
    [self.fit addTarget:self action:@selector(fitChanged) forControlEvents:UIControlEventValueChanged];
    self.fit.translatesAutoresizingMaskIntoConstraints = NO;
    self.fit.alpha = 0;
    [view addSubview:self.fit];
    [NSLayoutConstraint activateConstraints:@[
        [self.fit.centerXAnchor constraintEqualToAnchor:view.centerXAnchor],
        [self.fit.topAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.topAnchor constant:12],
    ]];
    [self applyFit];
    // Two fingers show the picture choice for a few seconds (one finger is the controls').
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(showFit)];
    tap.numberOfTouchesRequired = 2;
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesEnded = NO;  // else a lift is held back while it decides, and the stick can miss it
    [view addGestureRecognizer:tap];
}
- (BOOL)canBecomeFirstResponder {
    return YES;  // the keyboard's presses come here
}
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    bool ours = false;
    for (UIPress *p in presses)
        if (p.key) {
            key_set(int(p.key.keyCode), true);
            ours = true;
        }
    if (!ours)
        [super pressesBegan:presses withEvent:event];
}
- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    for (UIPress *p in presses)
        if (p.key)
            key_set(int(p.key.keyCode), false);
    [super pressesEnded:presses withEvent:event];
}
- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    for (UIPress *p in presses)
        if (p.key)
            key_set(int(p.key.keyCode), false);
    [super pressesCancelled:presses withEvent:event];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self becomeFirstResponder];
    [self showFit];  // once at the start, so it's found
}
- (void)applyFit {
    NSArray *gravities = @[ AVLayerVideoGravityResizeAspect, AVLayerVideoGravityResizeAspectFill, AVLayerVideoGravityResize ];
    const NSInteger i = std::clamp<NSInteger>(self.fit.selectedSegmentIndex, 0, 2);
    ((AVSampleBufferDisplayLayer *)self.view.layer).videoGravity = gravities[i];
}
- (void)fitChanged {
    [NSUserDefaults.standardUserDefaults setInteger:self.fit.selectedSegmentIndex forKey:kViewerFit];
    [self applyFit];
    [self showFit];
}
- (void)showFit {
    [UIView animateWithDuration:0.2 animations:^{ self.fit.alpha = 1; }];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideFit) object:nil];
    [self performSelector:@selector(hideFit) withObject:nil afterDelay:4];
}
- (void)hideFit {
    [UIView animateWithDuration:0.3 animations:^{ self.fit.alpha = 0; }];
}
- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}
- (BOOL)prefersStatusBarHidden {
    return YES;
}
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    return UIRectEdgeAll;
}
@end

namespace {

UIWindow *g_viewer_window;
bool g_held_game = false, g_was_muted = false;

void viewer_open() {
    if (g_viewer_window)
        return;
    if (g_game_running.load()) {
        // This device was playing its own game: held at its next frame and silent until the session ends. Only the
        // host's picture and sound, and this controller goes only to the host.
        g_held_game = true;
        g_was_muted = REXCVAR_GET(audio_mute);
        REXCVAR_SET(audio_mute, true);
        rl_ios_overlay_hold(true);
    }
    plog(@"viewer started%s", g_held_game ? " (this device's game held and muted)" : "");
    UIWindowScene *s = scene();
    g_viewer_window = s ? [[UIWindow alloc] initWithWindowScene:s] : [[UIWindow alloc] init];
    g_viewer_window.windowLevel = UIWindowLevelNormal + 2;  // over the launcher (or the game)
    RLPlayViewController *controller = [RLPlayViewController new];
    g_viewer_window.rootViewController = controller;
    [g_viewer_window makeKeyAndVisible];
    dispatch_sync(g_view.video_queue, ^{
        g_view.layer = (AVSampleBufferDisplayLayer *)controller.view.layer;
        g_view.frames.clear();
        g_view.waiting_key = true;
        g_view.any_picture = false;
        g_view.key_requested = 0;
        g_view.report_at = now_seconds() + 1;
    });
    start_audio_player();
    start_pad_sender();
    // Up until the host's picture arrives: joining can wait up to 90 s for the host's game to start hosting.
    banner(g_role.load() == HelixPlayRoleGuest ? [NSString stringWithFormat:@"Joining %s…", name_of(0).c_str()]
                                               : @"Waiting for the host…",
           true);
    g_viewer_up = true;
}

void viewer_close() {
    if (!g_viewer_window)
        return;
    stop_pad_sender();
    stop_audio_player();
    dispatch_sync(g_view.video_queue, ^{
        [g_view.layer.sampleBufferRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:nil];
        g_view.layer = nil;
        g_view.frames.clear();
        if (g_view.format) {
            CFRelease(g_view.format);
            g_view.format = nullptr;
        }
    });
    g_view_touch = nullptr;
    g_viewer_window.hidden = YES;
    g_viewer_window.rootViewController = nil;
    g_viewer_window = nil;
    g_viewer_up = false;
    if (g_held_game) {
        g_held_game = false;
        REXCVAR_SET(audio_mute, g_was_muted);
        rl_ios_overlay_hold(false);
    }
    plog(@"viewer closed");
}

// MARK: Callbacks (Helix's network queue)

void on_started(HelixPlayRole role, int player, void *) {
    g_player = player;
    g_role = role;
    g_join_pending = false;
    plog(@"%s as player %d", role == HelixPlayRoleHost ? "hosting" : "joined", player + 1);
    if (role == HelixPlayRoleGuest && g_game_running.load()) {
        // Joined from the Helix bar with this game already running: the viewer over it.
        dispatch_async(dispatch_get_main_queue(), ^{ viewer_open(); });
    } else if (role == HelixPlayRoleGuest) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_viewer_up.load() && !g_view.any_picture)
                banner([NSString stringWithFormat:@"Joining %s…", name_of(0).c_str()], true);
        });
    } else if (role == HelixPlayRoleHost) {
        banner_async(@"Hosting Play Together: waiting for players");
    }
}

void on_joined(int player, const char *name, void *) {
    {
        std::lock_guard<std::mutex> lock(g_names_mutex);
        g_names[player] = name ? name : "";
    }
    if (g_role.load() != HelixPlayRoleHost || player < 1)
        return;
    {
        std::lock_guard<std::mutex> lock(g_pads_mutex);
        g_pads[std::min(player, 3)] = RemotePadSlot{};
        g_pads[std::min(player, 3)].connected = player <= 3;
    }
    g_guests.fetch_add(1);
    send_hello(player);
    for (double delay : {0.3, 2.0, 5.5})
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(delay * NSEC_PER_SEC)), g_video.queue,
                       ^{ bitrate_from_round_trip(player); });
    banner_async([NSString stringWithFormat:@"%s joined as player %d", name_of(player).c_str(), player + 1]);
}

void on_left(int player, void *) {
    if (g_role.load() == HelixPlayRoleHost && player >= 1) {
        {
            std::lock_guard<std::mutex> lock(g_pads_mutex);
            if (player <= 3)
                g_pads[player] = RemotePadSlot{};
        }
        if (g_guests.fetch_sub(1) <= 1)
            g_guests = 0;
    }
    banner_async([NSString stringWithFormat:@"%s left", name_of(player).c_str()]);
}

void on_control(int from, const void *bytes, size_t length, void *) {
    const uint8_t *p = static_cast<const uint8_t *>(bytes);
    if (length < 1)
        return;
    switch (p[0]) {
        case kHello: {
            if (length < 5)
                return;
            const uint32_t protocol = get<uint32_t>(p + 1);
            const std::string host_build(reinterpret_cast<const char *>(p + 5), length - 5);
            const std::string mine = build_number();
            if (protocol != kProtocol || host_build != mine) {
                REXLOG_WARN("Play Together: host build {} (protocol {}), this one {}", host_build, protocol, mine);
                NSString *text = [NSString stringWithFormat:@"%s has Rayman build %s, you have %s. Both need the same "
                                                            @"version to play together.",
                                                            name_of(0).c_str(), host_build.c_str(), mine.c_str()];
                banner_async(text);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(4 * NSEC_PER_SEC)), dispatch_get_main_queue(),
                               ^{ hp_leave(); });
            }
            break;
        }
        case kAudioCookie:
            if (g_role.load() == HelixPlayRoleGuest)
                audio_cookie(p + 1, length - 1);
            break;
        case kKeyRequest:
            if (g_role.load() == HelixPlayRoleHost) {
                g_video.force_key = true;
                g_stats.key_requests.fetch_add(1, std::memory_order_relaxed);
            }
            break;
        case kLossReport:
            if (g_role.load() == HelixPlayRoleHost && length >= 9)
                loss_report(get<uint32_t>(p + 1), get<uint32_t>(p + 5));
            break;
    }
    (void)from;
}

void on_data(int from, const void *bytes, size_t length, void *) {
    const uint8_t *p = static_cast<const uint8_t *>(bytes);
    if (length < 1)
        return;
    switch (p[0]) {
        case kPad:
            if (g_role.load() == HelixPlayRoleHost)
                pad_received(from, p, length);
            break;
        case kVideo: {
            if (g_role.load() != HelixPlayRoleGuest || !g_viewer_up.load())
                return;
            NSData *copy = [NSData dataWithBytes:bytes length:length];
            dispatch_async(g_view.video_queue, ^{
                if (g_view.layer)
                    video_fragment(static_cast<const uint8_t *>(copy.bytes), copy.length);
            });
            break;
        }
        case kAudio:
            if (g_role.load() == HelixPlayRoleGuest && g_viewer_up.load())
                audio_packet(p, length);
            break;
    }
}

void on_ended(HelixPlayEndReason reason, void *) {
    const bool was_guest = g_role.load() == HelixPlayRoleGuest;
    g_role = 0;
    g_player = -1;
    g_guests = 0;
    {
        std::lock_guard<std::mutex> lock(g_pads_mutex);
        for (RemotePadSlot &slot : g_pads)
            slot = RemotePadSlot{};
    }
    g_join_pending = false;
    plog(@"ended (%d)", int(reason));
    NSString *text = reason == HelixPlayEndedHostLeft       ? @"The host ended Play Together"
                     : reason == HelixPlayEndedLostConnection ? @"Play Together: connection lost"
                     : reason == HelixPlayEndedNotJoined      ? @"Couldn't join: the host declined or couldn't be reached"
                                                            : @"Left Play Together";
    dispatch_async(dispatch_get_main_queue(), ^{
        if ((was_guest || g_viewer_up.load()) && g_game_running.load())
            viewer_close();  // rl_play_run_viewer closes its own
        // A guest whose host ended the session or dropped: Helix shows that itself (from v19), so not twice.
        if (was_guest && (reason == HelixPlayEndedHostLeft || reason == HelixPlayEndedLostConnection))
            return;
        banner(text);
    });
}

// Every 5 s during a session: what went through, into the shared log.
void start_stats() {
    g_stats_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                           dispatch_queue_create("rl.play.stats", DISPATCH_QUEUE_SERIAL));
    dispatch_source_set_timer(g_stats_timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC,
                              NSEC_PER_SEC / 2);
    dispatch_source_set_event_handler(g_stats_timer, ^{
        Stats &t = g_stats;
        auto take = [](std::atomic<uint32_t> &v) { return v.exchange(0, std::memory_order_relaxed); };
        auto average = [](std::atomic<int64_t> &sum, std::atomic<uint32_t> &n) {
            const uint32_t count = n.exchange(0, std::memory_order_relaxed);
            const int64_t total = sum.exchange(0, std::memory_order_relaxed);
            return count ? int(total / count) : -1;
        };
        const int role = g_role.load();
        if (role == HelixPlayRoleHost && g_guests.load() > 0) {
            plog(@"host 5 s: %u frames (%u full), %.1f Mbps, %u sound packets (game sound stalled %u times, longest "
                 @"%u ms), %u controller packets, round trip %d ms",
                 take(t.frames), take(t.keys), g_video.bitrate.load() / 1e6, take(t.audio_packets), take(t.tap_gaps),
                 take(t.tap_gap_max_ms), take(t.pads), hp_round_trip ? hp_round_trip(1) : -1);
        } else if (g_viewer_up.load()) {
            const int video_late = average(t.video_latency_sum, t.video_latency_n);
            const int audio_late = average(t.audio_latency_sum, t.audio_latency_n);
            plog(@"guest 5 s: %u video packets, %u frames shown, %u lost, %u full frames asked for; %u sound packets, "
                 @"%u out of order, %u lost, %u frames trimmed; ran dry %u times (%u ms silent); buffer %u ms, aiming "
                 @"%u, speed %+d ppm; picture +%d ms, sound +%d ms (worst +%u) over the fastest trip; round trip %d ms",
                 take(t.video_packets), take(t.frames), take(t.frames_lost), take(t.key_requests),
                 take(t.audio_packets), take(t.audio_late), take(t.audio_lost), take(t.audio_dropped),
                 take(t.audio_underruns), take(t.audio_gap_frames) * 1000 / uint32_t(kSampleRate),
                 t.buffer_ms.load(), t.audio_target_ms.load(), int(t.audio_ppm.load()), video_late, audio_late,
                 take(t.audio_late_max), hp_round_trip ? hp_round_trip(0) : -1);
        } else {
            for (auto *v : {&t.video_packets, &t.frames, &t.frames_lost, &t.key_requests, &t.keys, &t.audio_packets,
                            &t.audio_late, &t.audio_lost, &t.audio_dropped, &t.pads, &t.audio_underruns,
                            &t.audio_gap_frames, &t.audio_late_max, &t.tap_gaps, &t.tap_gap_max_ms})
                take(*v);
            average(t.video_latency_sum, t.video_latency_n);
            average(t.audio_latency_sum, t.audio_latency_n);
        }
    });
    dispatch_resume(g_stats_timer);
}

}  // namespace

// MARK: Public

void rl_play_init(void) {
    hp_available = (int (*)(void))dlsym(RTLD_DEFAULT, "HelixPlayAvailable");
    if (!hp_available || hp_available() < 1)
        return;  // not in Helix, or Play Together off there
    hp_register = (void (*)(const HelixPlayCallbacks *, void *))dlsym(RTLD_DEFAULT, "HelixPlayRegister");
    hp_current_player = (int (*)(void))dlsym(RTLD_DEFAULT, "HelixPlayCurrentPlayer");
    hp_send_control = (int (*)(int, const void *, size_t))dlsym(RTLD_DEFAULT, "HelixPlaySendControl");
    hp_send_data = (int (*)(int, const void *, size_t))dlsym(RTLD_DEFAULT, "HelixPlaySendData");
    hp_leave = (void (*)(void))dlsym(RTLD_DEFAULT, "HelixPlayLeave");
    hp_launch_intent = (HelixPlayLaunch(*)(void))dlsym(RTLD_DEFAULT, "HelixPlayLaunchIntent");
    hp_round_trip = (int (*)(int))dlsym(RTLD_DEFAULT, "HelixPlayRoundTrip");
    hp_log = (void (*)(NSString *, ...))dlsym(RTLD_DEFAULT, "HelixPlayTogetherLog");
    if (!hp_register || !hp_send_control || !hp_send_data || !hp_leave) {
        REXLOG_WARN("Play Together: Helix's API is incomplete; off");
        return;
    }
    g_video.queue = dispatch_queue_create("rl.play.video-out", DISPATCH_QUEUE_SERIAL);
    g_audio_out.queue = dispatch_queue_create("rl.play.audio-out", DISPATCH_QUEUE_SERIAL);
    g_view.video_queue = dispatch_queue_create("rl.play.video-in", DISPATCH_QUEUE_SERIAL);
    g_audio_in = new AudioPlayer;
    g_audio_in->queue = dispatch_queue_create("rl.play.audio-in", DISPATCH_QUEUE_SERIAL);
    // Opened to join: the viewer straight away (the launcher hands over), never this device's game.
    if (hp_launch_intent && hp_launch_intent() == HelixPlayLaunchJoin)
        g_join_pending = true;
    start_stats();
    static const HelixPlayCallbacks callbacks = {on_started, on_joined, on_left, on_control, on_data, on_ended};
    hp_register(&callbacks, nullptr);
    plog(@"available (Helix API %d, build %s%s)", hp_available(), build_number().c_str(),
         g_join_pending.load() ? ", opened to join" : "");
}

bool rl_play_hosting_at_launch(void) {
    if (!hp_send_data)
        return false;
    const bool hosting = g_role.load() == HelixPlayRoleHost ||
                         (hp_launch_intent && hp_launch_intent() == HelixPlayLaunchHost);
    if (hosting)
        plog(@"hosting at launch: the game renders at 16:9 for every guest's screen");
    return hosting;
}

bool rl_play_guest_waiting(void) {
    return (g_join_pending.load() || g_role.load() == HelixPlayRoleGuest) && !g_viewer_up.load();
}

void rl_play_run_viewer(void) {
    @autoreleasepool {
        viewer_open();
        // The launcher's kind of loop: UIKit runs in the run loop's turns until the session ends.
        while (g_join_pending.load() || g_role.load() == HelixPlayRoleGuest) {
            SInt32 r;
            do
                r = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.000002, true);
            while (r == kCFRunLoopRunHandledSource);
            do
                r = CFRunLoopRunInMode((CFStringRef)UITrackingRunLoopMode, 0.000002, true);
            while (r == kCFRunLoopRunHandledSource);
            [NSThread sleepForTimeInterval:1.0 / 120.0];
        }
        viewer_close();
    }
}

void rl_play_host_attach(void) {
    g_game_running = true;
    if (!hp_send_data)
        return;
    dispatch_async(g_audio_out.queue, ^{ make_audio_encoder(); });
    rex::ui::SetGuestOutputTap(picture_tap);
    rex::audio::SetOutputTap(sound_tap);
}

bool rl_play_remote_pad(int player, RlRemotePad *out, uint32_t *packet) {
    if (player < 1 || player > 3)
        return false;
    std::lock_guard<std::mutex> lock(g_pads_mutex);
    const RemotePadSlot &slot = g_pads[player];
    if (!slot.connected)
        return false;
    if (out) {
        // Nothing for a quarter of a second (the guest's network stalled; it sends 120 a second, each with the last
        // 8): hands off, rather than P2 running on with the stick held.
        *out = now_seconds() - slot.received < 0.25 ? slot.pad : RlRemotePad{};
    }
    if (packet)
        *packet = slot.sequence;
    return true;
}
