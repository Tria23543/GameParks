//
//  Connection.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/19/14.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "Connection.h"
#import "Utils.h"

#import <VideoToolbox/VideoToolbox.h>
#import <AVFoundation/AVFoundation.h> // Audit M5

#define SDL_MAIN_HANDLED
#import <SDL.h>

#include "Limelight.h"
#include "opus_multistream.h"

@implementation Connection {
    SERVER_INFORMATION _serverInfo;
    STREAM_CONFIGURATION _streamConfig;
    CONNECTION_LISTENER_CALLBACKS _clCallbacks;
    DECODER_RENDERER_CALLBACKS _drCallbacks;
    AUDIO_RENDERER_CALLBACKS _arCallbacks;
    char _hostString[256];
    char _appVersionString[32];
    char _gfeVersionString[32];
    char _rtspSessionUrl[128];
    // Review-5: this connection's own callbacks/renderer. The
    // file statics below are what the C callbacks use, but they
    // are only pointed at these in main (under initLock), never
    // at init — a restart's new Connection used to overwrite
    // them while the old connection was still terminating, so
    // the old stream's termination/rumble landed on the new
    // screen (and its graceful termination popped it).
    // Review-6: weak — the stream screen owns the manager that
    // owns this connection; a strong reference back leaked the
    // graph. While started, the published static below retains
    // the screen until terminate clears it.
    __weak id<ConnectionCallbacks> _myCallbacks;
    VideoDecoderRenderer* _myRenderer;
    BOOL _gpTerminated;
    BOOL _gpStarted;
    BOOL _gpValid; // Review-14 B-F1
}

static NSLock* initLock;
static OpusMSDecoder* opusDecoder;
static id<ConnectionCallbacks> _callbacks;
static int lastFrameNumber;
static int activeVideoFormat;
static video_stats_t currentVideoStats;
static video_stats_t lastVideoStats;
static NSLock* videoStatsLock;

static SDL_AudioDeviceID audioDevice;
static OPUS_MULTISTREAM_CONFIGURATION audioConfig;
static void* audioBuffer;
static int audioFrameSize;

static VideoDecoderRenderer* renderer;

// Audit M5/L6: audio globals are serialised; interruption
// and route changes are observed while audio runs.
static NSLock* gpAudioLock;
static id gpAudioInterruptionObserver;
static id gpAudioRouteObserver;
static BOOL gpAudioSessionActive;
static void GPEnsureAudioLock(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gpAudioLock = [[NSLock alloc] init];
    });
}

// Review-12 B-M2: the locks were created check-then-set in
// init — two Connections initialising concurrently (double
// Connecting) could each create a different lock and then
// "serialise" on different objects. Create them exactly once.
static void GPEnsureConnectionLocks(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        initLock = [[NSLock alloc] init];
        videoStatsLock = [[NSLock alloc] init];
    });
}

// Defined after @end (it needs GPArDecodeAndPlaySampleLocked
// above and the audio lock); declared here so the callback
// assignment in initWithConfig: sees it — an undeclared
// identifier is a hard compile error, not a warning.
void ArDecodeAndPlaySample(char* sampleData, int sampleLength);

int DrDecoderSetup(int videoFormat, int width, int height, int redrawRate, void* context, int drFlags)
{
    [renderer setupWithVideoFormat:videoFormat width:width height:height frameRate:redrawRate];
    // Review-12 B-M2: reset under the same lock getVideoStats
    // reads with — an unlocked memset could hand the overlay a
    // half-reset stats window.
    GPEnsureConnectionLocks();
    [videoStatsLock lock];
    lastFrameNumber = 0;
    activeVideoFormat = videoFormat;
    memset(&currentVideoStats, 0, sizeof(currentVideoStats));
    memset(&lastVideoStats, 0, sizeof(lastVideoStats));
    [videoStatsLock unlock];
    return 0;
}

void DrStart(void)
{
    [renderer start];
}

void DrStop(void)
{
    [renderer stop];
}

-(BOOL) getVideoStats:(video_stats_t*)stats
{
    GPEnsureConnectionLocks();
    // We return lastVideoStats because it is a complete 1 second window
    [videoStatsLock lock];
    // Audit R-13/M16: a stalled stream stops flipping
    // the 1-second window; serving the last window
    // forever froze the overlay at healthy-looking
    // figures. Older than ~2 windows = no current stats.
    if (lastVideoStats.endTime != 0
        && CACurrentMediaTime() - lastVideoStats.endTime <= 2.0) {
        memcpy(stats, &lastVideoStats, sizeof(*stats));
        [videoStatsLock unlock];
        return YES;
    }
    
    // No stats yet
    [videoStatsLock unlock];
    return NO;
}

-(NSString*) getActiveCodecName
{
    GPEnsureConnectionLocks(); // Audit M3
    [videoStatsLock lock];
    int gpFormat = activeVideoFormat;
    [videoStatsLock unlock];
    switch (gpFormat)
    {
        case VIDEO_FORMAT_H264:
            return @"H.264";
        case VIDEO_FORMAT_H264_HIGH8_444:
            return @"H.264 (4:4:4)";
        case VIDEO_FORMAT_H265:
            return @"HEVC";
        case VIDEO_FORMAT_H265_REXT8_444:
            return @"HEVC (4:4:4)";
        case VIDEO_FORMAT_H265_MAIN10:
            if (LiGetCurrentHostDisplayHdrMode()) {
                return @"HEVC Main 10 HDR";
            }
            else {
                return @"HEVC Main 10 SDR";
            }
        case VIDEO_FORMAT_H265_REXT10_444:
            if (LiGetCurrentHostDisplayHdrMode()) {
                return @"HEVC Main 10 HDR (4:4:4)";
            }
            else {
                return @"HEVC Main 10 SDR (4:4:4)";
            }
        case VIDEO_FORMAT_AV1_MAIN8:
            return @"AV1";
        case VIDEO_FORMAT_AV1_HIGH8_444:
            return @"AV1 (4:4:4)";
        case VIDEO_FORMAT_AV1_MAIN10:
            if (LiGetCurrentHostDisplayHdrMode()) {
                return @"AV1 10-bit HDR";
            }
            else {
                return @"AV1 10-bit SDR";
            }
        case VIDEO_FORMAT_AV1_HIGH10_444:
            if (LiGetCurrentHostDisplayHdrMode()) {
                return @"AV1 10-bit HDR (4:4:4)";
            }
            else {
                return @"AV1 10-bit SDR (4:4:4)";
            }
        default:
            return @"UNKNOWN";
    }
}

int DrSubmitDecodeUnit(PDECODE_UNIT decodeUnit)
{
    // GameParks safe-a: decode-submit timing starts here;
    // LiGetMicroseconds shares its epoch with the
    // DECODE_UNIT receive/enqueue stamps (both are
    // moonlight-common-c's PltGetMicroseconds).
    uint64_t gpSubmitStartUs = LiGetMicroseconds();
    int offset = 0;
    int ret;
    unsigned char* data = (unsigned char*) malloc(decodeUnit->fullLength);
    if (data == NULL) {
        // A frame was lost due to OOM condition
        return DR_NEED_IDR;
    }
    
    // Audit M2 (accepted, documented): per-frame malloc +
    // copy stays. The buffer's ownership transfers to
    // CMBlockBuffer (which free()s it) and a dozen failure
    // paths free() it directly; a pool would need every
    // one converted plus a custom block source, and a
    // missed path is a use-after-free in the decode path.
    // Same-size repeated malloc is thread-cache cheap.
    // Audit M3/M16: all stats mutation under the lock
    // readers use; dropped delta clamped (frame-number
    // reset = new epoch, never negative dropped).
    GPEnsureConnectionLocks();
    [videoStatsLock lock];
    CFTimeInterval now = CACurrentMediaTime();
    if (!lastFrameNumber) {
        currentVideoStats.startTime = now;
        lastFrameNumber = decodeUnit->frameNumber;
    }
    else {
        if (now - currentVideoStats.startTime >= 1.0f) {
            currentVideoStats.endTime = now;
            lastVideoStats = currentVideoStats;
            memset(&currentVideoStats, 0, sizeof(currentVideoStats));
            currentVideoStats.startTime = now;
        }
        int gpDropped = decodeUnit->frameNumber - (lastFrameNumber + 1);
        if (gpDropped < 0) {
            gpDropped = 0; // reset/backwards: new epoch
        }
        currentVideoStats.networkDroppedFrames += gpDropped;
        currentVideoStats.totalFrames += gpDropped;
        lastFrameNumber = decodeUnit->frameNumber;
    }
    
    if (decodeUnit->frameHostProcessingLatency != 0) {
        if (currentVideoStats.minHostProcessingLatency == 0 || decodeUnit->frameHostProcessingLatency < currentVideoStats.minHostProcessingLatency) {
            currentVideoStats.minHostProcessingLatency = decodeUnit->frameHostProcessingLatency;
        }
        
        if (decodeUnit->frameHostProcessingLatency > currentVideoStats.maxHostProcessingLatency) {
            currentVideoStats.maxHostProcessingLatency = decodeUnit->frameHostProcessingLatency;
        }
        
        currentVideoStats.framesWithHostProcessingLatency++;
        currentVideoStats.totalHostProcessingLatency += decodeUnit->frameHostProcessingLatency;
    }
    
    currentVideoStats.receivedFrames++;
    currentVideoStats.totalFrames++;

    // GameParks safe-a: live-bitrate bytes and the
    // render-queue wait for this frame, counted after the
    // window flip above so they land in the same window as
    // receivedFrames. Implausible queue waits (clock/epoch
    // mismatch, a stalled pull loop) are dropped rather
    // than averaged in — no sample shows as —, never a
    // fabricated figure.
    if (decodeUnit->fullLength > 0) {
        currentVideoStats.totalReceivedBytes += decodeUnit->fullLength;
    }
    if (decodeUnit->enqueueTimeUs != 0
        && gpSubmitStartUs >= decodeUnit->enqueueTimeUs) {
        uint64_t queueUs = gpSubmitStartUs - decodeUnit->enqueueTimeUs;
        if (queueUs <= 5000000) {
            currentVideoStats.totalRenderQueueUs += (int64_t)queueUs;
            currentVideoStats.framesWithRenderQueue++;
        }
    }
    [videoStatsLock unlock];

    PLENTRY entry = decodeUnit->bufferList;
    while (entry != NULL) {
        // Submit parameter set NALUs directly since no copy is required by the decoder
        if (entry->bufferType != BUFFER_TYPE_PICDATA) {
            ret = [renderer submitDecodeBuffer:(unsigned char*)entry->data
                                        length:entry->length
                                    bufferType:entry->bufferType
                                     decodeUnit:decodeUnit];
            if (ret != DR_OK) {
                free(data);
                return ret;
            }
        }
        else {
            memcpy(&data[offset], entry->data, entry->length);
            offset += entry->length;
        }

        entry = entry->next;
    }

    // This function will take our picture data buffer
    ret = [renderer submitDecodeBuffer:data
                                length:offset
                            bufferType:BUFFER_TYPE_PICDATA
                            decodeUnit:decodeUnit];

    // GameParks safe-a: decode-submit sample — entry to
    // the display layer accepting the frame. The hardware
    // decode inside AVSampleBufferDisplayLayer is not
    // reported to us and is not claimed here. Outliers
    // (a main-thread stall, layer recreation on an IDR
    // error) are dropped, not averaged in.
    uint64_t gpSubmitEndUs = LiGetMicroseconds();
    if (gpSubmitEndUs >= gpSubmitStartUs) {
        uint64_t submitUs = gpSubmitEndUs - gpSubmitStartUs;
        if (submitUs <= 1000000) {
            [videoStatsLock lock];
            currentVideoStats.totalDecodeSubmitUs += (int64_t)submitUs;
            currentVideoStats.framesWithDecodeSubmit++;
            [videoStatsLock unlock];
        }
    }
    return ret;
}

int ArInit(int audioConfiguration, POPUS_MULTISTREAM_CONFIGURATION opusConfig, void* context, int flags)
{
    int err;
    SDL_AudioSpec want, have;

    // Audit L6: re-entry cleans the previous setup first
    // instead of leaking/overwriting live globals. One
    // active connection is the design (initLock in main).
    GPEnsureAudioLock();
    if (audioDevice != 0 || opusDecoder != NULL || audioBuffer != NULL) {
        ArCleanup();
    }
    // Audit M5: session category + activation BEFORE the
    // device opens, errors checked (was one unguarded line
    // after playback started, never activated/restored).
    NSError* gpSessionError = nil;
    AVAudioSession* gpSession = [AVAudioSession sharedInstance];
    if (![gpSession setCategory:AVAudioSessionCategoryPlayback
                    withOptions:AVAudioSessionCategoryOptionMixWithOthers
                          error:&gpSessionError]) {
        Log(LOG_W, @"Audio session category failed: %@", gpSessionError);
    }
    gpSessionError = nil;
    if (![gpSession setActive:YES error:&gpSessionError]) {
        Log(LOG_W, @"Audio session activation failed: %@", gpSessionError);
    } else {
        gpAudioSessionActive = YES;
    }
    if (gpAudioInterruptionObserver == nil) {
        gpAudioInterruptionObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:AVAudioSessionInterruptionNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification* note) {
            NSNumber* gpType = note.userInfo[AVAudioSessionInterruptionTypeKey];
            GPEnsureAudioLock();
            [gpAudioLock lock];
            if (audioDevice != 0) {
                if (gpType.unsignedIntegerValue
                        == AVAudioSessionInterruptionTypeBegan) {
                    SDL_PauseAudioDevice(audioDevice, 1);
                    SDL_ClearQueuedAudio(audioDevice);
                } else {
                    NSError* gpErr = nil;
                    [[AVAudioSession sharedInstance] setActive:YES
                                                         error:&gpErr];
                    SDL_PauseAudioDevice(audioDevice, 0);
                }
            }
            [gpAudioLock unlock];
        }];
    }
    if (gpAudioRouteObserver == nil) {
        gpAudioRouteObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:AVAudioSessionRouteChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification* note) {
            // Drop stale queued audio so the new route
            // starts from live samples, not a backlog.
            GPEnsureAudioLock();
            [gpAudioLock lock];
            if (audioDevice != 0) {
                SDL_ClearQueuedAudio(audioDevice);
            }
            [gpAudioLock unlock];
        }];
    }

    if (SDL_InitSubSystem(SDL_INIT_AUDIO) < 0) {
        Log(LOG_E, @"Failed to initialize audio subsystem: %s\n", SDL_GetError());
        return -1;
    }
        
    SDL_zero(want);
    want.freq = opusConfig->sampleRate;
    want.format = AUDIO_S16;
    want.channels = opusConfig->channelCount;
    want.samples = opusConfig->samplesPerFrame;

    audioDevice = SDL_OpenAudioDevice(NULL, 0, &want, &have, 0);
    if (audioDevice == 0) {
        Log(LOG_E, @"Failed to open audio device: %s\n", SDL_GetError());
        ArCleanup();
        return -1;
    }
    
    audioConfig = *opusConfig;
    audioFrameSize = opusConfig->samplesPerFrame * sizeof(short) * opusConfig->channelCount;
    audioBuffer = SDL_malloc(audioFrameSize);
    if (audioBuffer == NULL) {
        Log(LOG_E, @"Failed to allocate audio frame buffer");
        ArCleanup();
        return -1;
    }
    
    opusDecoder = opus_multistream_decoder_create(opusConfig->sampleRate,
                                                  opusConfig->channelCount,
                                                  opusConfig->streams,
                                                  opusConfig->coupledStreams,
                                                  opusConfig->mapping,
                                                  &err);
    if (opusDecoder == NULL) {
        Log(LOG_E, @"Failed to create Opus decoder");
        ArCleanup();
        return -1;
    }
    
    SDL_PauseAudioDevice(audioDevice, 0);
    return 0;
}

void ArCleanup(void)
{
    GPEnsureAudioLock();
    [gpAudioLock lock];
    if (opusDecoder != NULL) {
        opus_multistream_decoder_destroy(opusDecoder);
        opusDecoder = NULL;
    }
    
    if (audioDevice != 0) {
        SDL_CloseAudioDevice(audioDevice);
        audioDevice = 0;
    }
    
    if (audioBuffer != NULL) {
        SDL_free(audioBuffer);
        audioBuffer = NULL;
    }
    
    SDL_QuitSubSystem(SDL_INIT_AUDIO);
    [gpAudioLock unlock];
    // Audit M5: observers out, session handed back so
    // other audio un-ducks/resumes.
    if (gpAudioInterruptionObserver != nil) {
        [[NSNotificationCenter defaultCenter]
            removeObserver:gpAudioInterruptionObserver];
        gpAudioInterruptionObserver = nil;
    }
    if (gpAudioRouteObserver != nil) {
        [[NSNotificationCenter defaultCenter]
            removeObserver:gpAudioRouteObserver];
        gpAudioRouteObserver = nil;
    }
    if (gpAudioSessionActive) {
        gpAudioSessionActive = NO;
        NSError* gpErr = nil;
        [[AVAudioSession sharedInstance]
            setActive:NO
            withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                  error:&gpErr];
    }
}

static void GPArDecodeAndPlaySampleLocked(char* sampleData, int sampleLength)
{
    int decodeLen;

    // Audit H1: drop the sample if audio was never set up (or
    // has been torn down) instead of decoding into a null
    // buffer / dividing by a zero frame size below.
    if (sampleData == NULL || sampleLength <= 0
        || opusDecoder == NULL || audioBuffer == NULL
        || audioDevice == 0 || audioFrameSize <= 0
        || audioConfig.samplesPerFrame <= 0
        || audioConfig.channelCount <= 0) {
        return;
    }

    // Don't queue if there's already more than 30 ms of audio data waiting
    // in Moonlight's audio queue.
    if (LiGetPendingAudioDuration() > 30) {
        return;
    }

    decodeLen = opus_multistream_decode(opusDecoder, (unsigned char *)sampleData, sampleLength,
                                        (short*)audioBuffer, audioConfig.samplesPerFrame, 0);
    if (decodeLen > 0) {
        // Provide backpressure on the queue to ensure too many frames don't build up
        // in SDL's audio queue. Audit H1: bounded — if the
        // queue stops draining (interruption, route change,
        // device paused by the system) this thread is joined
        // by stopAudioStream, so an unbounded wait would hang
        // LiStopConnection under initLock and no later stream
        // could ever start. Drop this sample after ~50 ms;
        // the next one retries against the same bound.
        int gpWaitMs = 0;
        while (SDL_GetQueuedAudioSize(audioDevice) / audioFrameSize > 10) {
            if (gpWaitMs >= 50) {
                return;
            }
            SDL_Delay(1);
            gpWaitMs++;
        }
        if (audioDevice == 0) {
            return;
        }

        if (SDL_QueueAudio(audioDevice,
                           audioBuffer,
                           sizeof(short) * decodeLen * audioConfig.channelCount) < 0) {
            Log(LOG_E, @"Failed to queue audio sample: %s\n", SDL_GetError());
        }
    }
}

void ClStageStarting(int stage)
{
    [_callbacks stageStarting:LiGetStageName(stage)];
}

void ClStageComplete(int stage)
{
    [_callbacks stageComplete:LiGetStageName(stage)];
}

void ClStageFailed(int stage, int errorCode)
{
    [_callbacks stageFailed:LiGetStageName(stage) withError:errorCode portTestFlags:LiGetPortFlagsFromStage(stage)];
}

void ClConnectionStarted(void)
{
    [_callbacks connectionStarted];
}

void ClConnectionTerminated(int errorCode)
{
    [_callbacks connectionTerminated: errorCode];
}

void ClLogMessage(const char* format, ...)
{
    va_list va;
    va_start(va, format);
    vfprintf(stderr, format, va);
    va_end(va);
}

void ClRumble(unsigned short controllerNumber, unsigned short lowFreqMotor, unsigned short highFreqMotor)
{
    [_callbacks rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
}

void ClConnectionStatusUpdate(int status)
{
    [_callbacks connectionStatusUpdate:status];
}

void ClSetHdrMode(bool enabled)
{
    [renderer setHdrMode:enabled];
    [_callbacks setHdrMode:enabled];
}

void ClRumbleTriggers(uint16_t controllerNumber, uint16_t leftTriggerMotor, uint16_t rightTriggerMotor)
{
    [_callbacks rumbleTriggers:controllerNumber leftTrigger:leftTriggerMotor rightTrigger:rightTriggerMotor];
}

void ClSetMotionEventState(uint16_t controllerNumber, uint8_t motionType, uint16_t reportRateHz)
{
    [_callbacks setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
}

void ClSetControllerLED(uint16_t controllerNumber, uint8_t r, uint8_t g, uint8_t b)
{
    [_callbacks setControllerLed:controllerNumber r:r g:g b:b];
}

-(void) terminate
{
    GPEnsureConnectionLocks();
    BOOL started;
    @synchronized (self) {
        // Review-5: idempotent — willMove and the termination
        // callback both stop the stream, and a second async
        // LiStopConnection could land after a NEW connection
        // had started and stop that instead.
        if (_gpTerminated) {
            return;
        }
        _gpTerminated = YES;
        started = _gpStarted;
    }
    // Interrupt any action blocking LiStartConnection(). This is
    // thread-safe and done outside initLock on purpose, since we
    // won't be able to acquire it if LiStartConnection is in
    // progress. Review-5: only when main actually started —
    // interrupting before any start is unnecessary (main checks
    // the flag and never starts) and could poison the next
    // connection.
    if (started) {
        LiInterruptConnection();
    }

    // We dispatch this async to get out because this can be invoked
    // on a thread inside common and we don't want to deadlock. It also avoids
    // blocking on the caller's thread waiting to acquire initLock.
    // Review-6: capture the identity now — _myCallbacks is weak
    // and may nil out before the block runs if this connection
    // never published it to the statics.
    id<ConnectionCallbacks> myCallbacks = _myCallbacks;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        [initLock lock];
        BOOL wasStarted;
        @synchronized (self) {
            wasStarted = _gpStarted;
        }
        // Review-5: LiStopConnection is global. Only stop when
        // this connection started AND still owns the statics —
        // if a newer connection has taken them over, stopping
        // would kill the new stream; if this one never started
        // (terminated while queued), there is nothing to stop.
        if (wasStarted && myCallbacks != nil && _callbacks == myCallbacks) {
            LiStopConnection();
        }
        // Release the statics' hold on the stream screen and
        // renderer once this connection is done, so the whole
        // stream graph is not retained until the next stream.
        if (myCallbacks != nil && _callbacks == myCallbacks) {
            _callbacks = nil;
        }
        if (renderer == _myRenderer) {
            renderer = nil;
        }
        [initLock unlock];
    });
}

-(id) initWithConfig:(StreamConfiguration*)config renderer:(VideoDecoderRenderer*)myRenderer connectionCallbacks:(id<ConnectionCallbacks>)callbacks
{
    self = [super init];

    // Use a lock to ensure that only one thread is initializing
    // or deinitializing a connection at a time.
    GPEnsureConnectionLocks(); // Review-12 B-M2

    // Review-14 B-F1: every C string nil-guarded (gfeVersion and
    // rtspSessionUrl were not — strncpy(NULL) crash), and the
    // whole config validated before main may start: empty host,
    // empty/overlong versions, wrong-length riKey, missing
    // callbacks/renderer or absurd dimensions refuse to start
    // instead of launching an invisible/invalid connection.
    NSString *rawAddress = [Utils addressPortStringToAddress:config.host] ?: @"";
    NSRange addressRange = NSMakeRange(NSNotFound, 0);
    NSRange portRange = NSMakeRange(NSNotFound, 0);
    // Review-15 B2: take the real port range too (port:NULL
    // crashed the parser) and require both ranges to lie
    // inside the host string, with a real 1-65535 port when
    // one is present.
    BOOL hostParses = config.host.length > 0
        && [Utils parseAddressPortString:config.host address:&addressRange port:&portRange]
        && addressRange.location != NSNotFound
        && addressRange.length > 0
        && NSMaxRange(addressRange) <= config.host.length
        && (portRange.location == NSNotFound
            || (portRange.length > 0
                && NSMaxRange(portRange) <= config.host.length
                && [Utils addressPortStringToPort:config.host] >= 1));
    const char *hostCString = [rawAddress cStringUsingEncoding:NSUTF8StringEncoding];
    const char *appCString = [config.appVersion cStringUsingEncoding:NSUTF8StringEncoding];
    const char *gfeCString = [config.gfeVersion cStringUsingEncoding:NSUTF8StringEncoding];
    const char *rtspCString = [config.rtspSessionUrl cStringUsingEncoding:NSUTF8StringEncoding];
    _gpValid = config != nil && callbacks != nil && myRenderer != nil
        && hostParses && hostCString != NULL && hostCString[0] != '\0'
        && strlen(hostCString) < sizeof(_hostString)
        && appCString != NULL && appCString[0] != '\0'
        && strlen(appCString) < sizeof(_appVersionString)
        && (config.gfeVersion == nil
            || (gfeCString != NULL && strlen(gfeCString) < sizeof(_gfeVersionString)))
        && (config.rtspSessionUrl == nil
            || (rtspCString != NULL && strlen(rtspCString) < sizeof(_rtspSessionUrl)))
        && config.riKey.length == sizeof(_streamConfig.remoteInputAesKey)
        && config.width >= 320 && config.width <= 7680
        && config.height >= 240 && config.height <= 4320
        && config.frameRate >= 10 && config.frameRate <= 240
        && config.bitRate >= 100 && config.bitRate <= 200000;
    strncpy(_hostString, hostCString ?: "", sizeof(_hostString) - 1);
    strncpy(_appVersionString, appCString ?: "", sizeof(_appVersionString) - 1);
    if (config.gfeVersion != nil) {
        strncpy(_gfeVersionString, gfeCString ?: "", sizeof(_gfeVersionString) - 1);
    }
    if (config.rtspSessionUrl != nil) {
        strncpy(_rtspSessionUrl, rtspCString ?: "", sizeof(_rtspSessionUrl) - 1);
    }

    LiInitializeServerInformation(&_serverInfo);
    _serverInfo.address = _hostString;
    _serverInfo.serverInfoAppVersion = _appVersionString;
    if (config.gfeVersion != nil) {
        _serverInfo.serverInfoGfeVersion = _gfeVersionString;
    }
    if (config.rtspSessionUrl != nil) {
        _serverInfo.rtspSessionUrl = _rtspSessionUrl;
    }
    _serverInfo.serverCodecModeSupport = config.serverCodecModeSupport;

    // Review-5: stored, not yet published to the statics —
    // main publishes them under initLock (see the ivars).
    _myRenderer = myRenderer;
    _myCallbacks = callbacks;

    LiInitializeStreamConfiguration(&_streamConfig);
    _streamConfig.width = config.width;
    _streamConfig.height = config.height;
    _streamConfig.fps = config.frameRate;
    _streamConfig.bitrate = config.bitRate;
    _streamConfig.supportedVideoFormats = config.supportedVideoFormats;
    _streamConfig.audioConfiguration = config.audioConfiguration;
    
    // Since we require iOS 12 or above, we're guaranteed to be running
    // on a 64-bit device with ARMv8 crypto instructions, so we don't
    // need to check for that here.
    _streamConfig.encryptionFlags = ENCFLG_ALL;
    
    if ([Utils isActiveNetworkVPN]) {
        // Force remote streaming mode when a VPN is connected
        _streamConfig.streamingRemotely = STREAM_CFG_REMOTE;
        _streamConfig.packetSize = 1024;
    }
    else {
        // Detect remote streaming automatically based on the IP address of the target
        _streamConfig.streamingRemotely = STREAM_CFG_AUTO;
        _streamConfig.packetSize = 1392;
    }

    // Review-8: clamp to the fixed key field — a longer riKey
    // would overflow the stream config struct.
    if (config.riKey.length > 0) {
        memcpy(_streamConfig.remoteInputAesKey, [config.riKey bytes],
               MIN([config.riKey length], sizeof(_streamConfig.remoteInputAesKey)));
    }
    memset(_streamConfig.remoteInputAesIv, 0, 16);
    int riKeyId = htonl(config.riKeyId);
    memcpy(_streamConfig.remoteInputAesIv, &riKeyId, sizeof(riKeyId));

    LiInitializeVideoCallbacks(&_drCallbacks);
    _drCallbacks.setup = DrDecoderSetup;
    _drCallbacks.start = DrStart;
    _drCallbacks.stop = DrStop;
    _drCallbacks.capabilities = CAPABILITY_PULL_RENDERER |
                                CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC |
                                CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1;

    LiInitializeAudioCallbacks(&_arCallbacks);
    _arCallbacks.init = ArInit;
    _arCallbacks.cleanup = ArCleanup;
    _arCallbacks.decodeAndPlaySample = ArDecodeAndPlaySample;
    _arCallbacks.capabilities = CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;

    LiInitializeConnectionCallbacks(&_clCallbacks);
    _clCallbacks.stageStarting = ClStageStarting;
    _clCallbacks.stageComplete = ClStageComplete;
    _clCallbacks.stageFailed = ClStageFailed;
    _clCallbacks.connectionStarted = ClConnectionStarted;
    _clCallbacks.connectionTerminated = ClConnectionTerminated;
    _clCallbacks.logMessage = ClLogMessage;
    _clCallbacks.rumble = ClRumble;
    _clCallbacks.connectionStatusUpdate = ClConnectionStatusUpdate;
    _clCallbacks.setHdrMode = ClSetHdrMode;
    _clCallbacks.rumbleTriggers = ClRumbleTriggers;
    _clCallbacks.setMotionEventState = ClSetMotionEventState;
    _clCallbacks.setControllerLED = ClSetControllerLED;

    return self;
}

-(void) main
{
    GPEnsureConnectionLocks();
    [initLock lock];
    @synchronized (self) {
        // Review-5: terminated while queued — never start a
        // stream nobody is watching (the terminate path's
        // LiStop may already have run, so starting now would
        // leave it running unstopped).
        // Review-15 B9: terminated first. An invalid config
        // cancelled while queued still fired launchFailed,
        // surfacing an error alert for a stream the user had
        // already left.
        if (_gpTerminated) {
            [initLock unlock];
            return;
        }
        if (!_gpValid) {
            // Review-14 B-F1: surface, never start.
            id<ConnectionCallbacks> callbacks = _myCallbacks;
            [initLock unlock];
            [callbacks launchFailed:@"Invalid stream configuration."];
            return;
        }
        if (_myCallbacks == nil) {
            // Review-6: a dead screen (weak callbacks nil) must
            // never start an invisible stream either.
            [initLock unlock];
            return;
        }
        _gpStarted = YES;
    }
    renderer = _myRenderer;
    _callbacks = _myCallbacks;
    LiStartConnection(&_serverInfo,
                      &_streamConfig,
                      &_clCallbacks,
                      &_drCallbacks,
                      &_arCallbacks,
                      NULL, 0,
                      NULL, 0);
    [initLock unlock];
}

@end


// Audit L6: decode/queue serialised against cleanup, so
// teardown can never destroy the decoder/device under a
// sample in flight. The H1 backpressure bound (50 ms)
// caps how long cleanup can wait.
void ArDecodeAndPlaySample(char* sampleData, int sampleLength)
{
    GPEnsureAudioLock();
    [gpAudioLock lock];
    GPArDecodeAndPlaySampleLocked(sampleData, sampleLength);
    [gpAudioLock unlock];
}
