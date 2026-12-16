//
//  Connection.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/19/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "VideoDecoderRenderer.h"
#import "StreamConfiguration.h"

#define CONN_TEST_SERVER "ios.conntest.moonlight-stream.org"

typedef struct {
    CFTimeInterval startTime;
    CFTimeInterval endTime;
    int totalFrames;
    int receivedFrames;
    int networkDroppedFrames;
    int totalHostProcessingLatency;
    int framesWithHostProcessingLatency;
    int maxHostProcessingLatency;
    int minHostProcessingLatency;
    // GameParks safe-a: full-stats window measurements, all
    // accumulated in DrSubmitDecodeUnit over the same ~1 s
    // window as the fields above. totalReceivedBytes sums
    // DECODE_UNIT.fullLength for received frames (encoded
    // video payload; RTP/FEC/audio overhead excluded), so
    // the overlay's live bitrate is measured, not the
    // configured rate. The two latency pairs are the only
    // decode/render segments this client can measure:
    // AVSampleBufferDisplayLayer decodes and presents
    // internally and reports neither, so decode-submit is
    // the time to hand a frame to that layer and
    // render-queue is DECODE_UNIT.enqueueTimeUs -> submit
    // (the pull/frame-pacing wait). A zero count means the
    // metric is unavailable and the overlay shows —.
    int64_t totalReceivedBytes;
    int64_t totalDecodeSubmitUs;
    int framesWithDecodeSubmit;
    int64_t totalRenderQueueUs;
    int framesWithRenderQueue;
} video_stats_t;

@interface Connection : NSOperation <NSStreamDelegate>

-(id) initWithConfig:(StreamConfiguration*)config renderer:(VideoDecoderRenderer*)myRenderer connectionCallbacks:(id<ConnectionCallbacks>)callbacks;
-(void) terminate;
-(void) main;
-(BOOL) getVideoStats:(video_stats_t*)stats;
-(NSString*) getActiveCodecName;

@end
