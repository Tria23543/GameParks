//
//  VideoDecoderRenderer.m
//  Moonlight
//
//  Created by Cameron Gutman on 10/18/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "VideoDecoderRenderer.h"
#import "StreamView.h"

#include <libavcodec/avcodec.h>
#include <libavcodec/cbs.h>
#include <libavcodec/cbs_av1.h>
#include <libavformat/avio.h>
#include <libavutil/mem.h>

// Private libavformat API for writing the AV1 Codec Configuration Box
extern int ff_isom_write_av1c(AVIOContext *pb, const uint8_t *buf, int size,
                              int write_seq_header);

@implementation VideoDecoderRenderer {
    // Review-6: weak — the screen owns the view and is the
    // callbacks; strong references here completed the cycle
    // that leaked every stream's graph. The connection (and
    // its published static) owns this renderer while streaming.
    __weak StreamView* _view;
    __weak id<ConnectionCallbacks> _callbacks;
    float _streamAspectRatio;

    AVSampleBufferDisplayLayer* displayLayer;
    int videoFormat;
    int frameRate;

    NSMutableArray *parameterSetBuffers;
    NSData *masteringDisplayColorVolume;
    NSData *contentLightLevelInfo;
    CMVideoFormatDescriptionRef formatDesc;

    CADisplayLink* _displayLink;
    BOOL framePacing;
    // Audit M13/M15/L4 state.
    int _gpDecodedWidth;
    int _gpDecodedHeight;
    NSArray<NSData*>* _gpLastParameterSets;
    NSData* _gpLastAv1Header;
    NSData* _gpLastHdrMdcv;
    NSData* _gpLastHdrCll;
    BOOL _gpVideoContentShownSent;
}

// GameParks: the display layer's geometry is computed from the stream
// view's bounds. Upstream is landscape-only, so those bounds never
// change after setup; GameParks pushes this view from a portrait app,
// so the bounds change when the interface rotates into landscape.
// This method is the ONLY writer of the layer's bounds/position and it
// reads the view's bounds fresh at write time. It is called when the
// layer is (re)created and again from StreamView.layoutSubviews on
// every size change — v2.1 instead relied on KVO of the view's
// "bounds" property, which UIKit does not deliver for layer-backed
// views when the frame is assigned during layout, so the refit never
// reached the layer on device (the layoutSubviews-driven on-screen
// controls in the same view did refit, proving the hook fires).
- (void)updateDisplayLayerGeometry
{
    if (displayLayer == nil || _view == nil) {
        return;
    }

    // GameParks: the aspect the fit math works from — the stream's
    // own, or the fixed ratio a Lock mode names. Fill and Stretch
    // don't use it.
    float effectiveAspect = _streamAspectRatio;
    switch (_gpDisplayMode) {
        case GPDisplayModeLock16x9: effectiveAspect = 16.0f / 9.0f; break;
        case GPDisplayModeLock4x3:  effectiveAspect = 4.0f / 3.0f;  break;
        case GPDisplayModeLock21x9: effectiveAspect = 21.0f / 9.0f; break;
        default: break;
    }

    CGSize viewSize = _view.bounds.size;
    // Audit M15: zero-size view (mid-rotation) — no
    // division by zero, keep the last good geometry.
    if (viewSize.width <= 0 || viewSize.height <= 0) {
        return;
    }
    CGSize videoSize;
    if (_gpDisplayMode == GPDisplayModeStretch) {
        // Fill the screen exactly, distorting the picture.
        videoSize = viewSize;
    } else {
        // A-99: never divide by an unset aspect ratio.
        if (effectiveAspect <= 0) {
            return;
        }
        if (_gpDisplayMode == GPDisplayModeFill) {
            // Cover the screen, cropping whatever overflows.
            if (viewSize.width / viewSize.height > effectiveAspect) {
                videoSize = CGSizeMake(viewSize.width, viewSize.width / effectiveAspect);
            } else {
                videoSize = CGSizeMake(viewSize.height * effectiveAspect, viewSize.height);
            }
        } else {
            // Fit (and the Lock modes): the whole picture, letterboxed.
            if (viewSize.width > viewSize.height * effectiveAspect) {
                videoSize = CGSizeMake(viewSize.height * effectiveAspect, viewSize.height);
            } else {
                videoSize = CGSizeMake(viewSize.width, viewSize.width / effectiveAspect);
            }
        }
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    displayLayer.position = CGPointMake(CGRectGetMidX(_view.bounds), CGRectGetMidY(_view.bounds));
    displayLayer.bounds = CGRectMake(0, 0, videoSize.width, videoSize.height);
    [CATransaction commit];
}

- (void)reinitializeDisplayLayer
{
    CALayer *oldLayer = displayLayer;

    displayLayer = [[AVSampleBufferDisplayLayer alloc] init];
    displayLayer.backgroundColor = [UIColor blackColor].CGColor;

    // Ensure the AVSampleBufferDisplayLayer is sized to preserve the aspect ratio
    // of the video stream. We used to use AVLayerVideoGravityResizeAspect, but that
    // respects the PAR encoded in the SPS which causes our computed video-relative
    // touch location to be wrong in StreamView if the aspect ratio of the host
    // desktop doesn't match the aspect ratio of the stream.
    [self updateDisplayLayerGeometry];
    displayLayer.videoGravity = AVLayerVideoGravityResize;

    // Hide the layer until we get an IDR frame. This ensures we
    // can see the loading progress label as the stream is starting.
    displayLayer.hidden = YES;
    
    if (oldLayer != nil) {
        // Switch out the old display layer with the new one
        [_view.layer replaceSublayer:oldLayer with:displayLayer];
    }
    else {
        [_view.layer addSublayer:displayLayer];
    }
    
    if (formatDesc != nil) {
        CFRelease(formatDesc);
        formatDesc = nil;
    }
    _gpLastParameterSets = nil; // Audit M13
    _gpLastAv1Header = nil;
}

- (id)initWithView:(StreamView*)view callbacks:(id<ConnectionCallbacks>)callbacks streamAspectRatio:(float)aspectRatio useFramePacing:(BOOL)useFramePacing
{
    self = [super init];
    
    _view = view;
    _callbacks = callbacks;
    _streamAspectRatio = aspectRatio;
    framePacing = useFramePacing;
    
    parameterSetBuffers = [[NSMutableArray alloc] init];

    [self reinitializeDisplayLayer];

    // GameParks: hand ourselves to the stream view so its
    // layoutSubviews can drive updateDisplayLayerGeometry whenever
    // its size changes (see the note on that method). The view holds
    // us weakly; the connection machinery owns the renderer.
    _view.videoRenderer = self;

    return self;
}

- (void)setupWithVideoFormat:(int)videoFormat width:(int)videoWidth height:(int)videoHeight frameRate:(int)frameRate
{
    self->videoFormat = videoFormat;
    self->frameRate = frameRate;
    // Audit M15: actual decoded size drives aspect, not
    // only the launch config (host may renegotiate).
    if (videoWidth > 0 && videoHeight > 0
        && (videoWidth != _gpDecodedWidth
            || videoHeight != _gpDecodedHeight)) {
        _gpDecodedWidth = videoWidth;
        _gpDecodedHeight = videoHeight;
        _streamAspectRatio = (float)videoWidth / (float)videoHeight;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateDisplayLayerGeometry];
        });
    }
}

- (void)start
{
    // Audit M7: never stack display links; a stopped
    // renderer whose layer was removed gets a fresh one.
    [_displayLink invalidate];
    _displayLink = nil;
    if (displayLayer == nil || displayLayer.superlayer == nil) {
        [self reinitializeDisplayLayer];
    }
    int gpRate = self->frameRate > 0 ? self->frameRate : 60;
    _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(displayLinkCallback:)];
    if (@available(iOS 15.0, tvOS 15.0, *)) {
        _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(gpRate, gpRate, gpRate);
    }
    else {
        _displayLink.preferredFramesPerSecond = gpRate;
    }
    [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSDefaultRunLoopMode];
}

// TODO: Refactor this
int DrSubmitDecodeUnit(PDECODE_UNIT decodeUnit);

- (void)displayLinkCallback:(CADisplayLink *)sender
{
    VIDEO_FRAME_HANDLE handle;
    PDECODE_UNIT du;
    
    // Audit M1: bounded main-thread work per tick — at
    // least one frame, then stop after ~8 ms so input/UI
    // are never starved by a burst of queued frames; the
    // next display tick drains more. (Full off-main
    // submission would need the display layer + OSC
    // geometry thread-safe; documented in audit notes.)
    NSTimeInterval gpTickStart = CACurrentMediaTime();
    BOOL gpSubmittedAny = NO;
    while (LiPollNextVideoFrame(&handle, &du)) {
        @autoreleasepool {
            LiCompleteVideoFrame(handle, DrSubmitDecodeUnit(du));
        }
        gpSubmittedAny = YES;
        if (CACurrentMediaTime() - gpTickStart > 0.008) {
            break;
        }

        if (framePacing) {
            // Calculate the actual display refresh rate
            double displayRefreshRate = 1 / (_displayLink.targetTimestamp - _displayLink.timestamp);
            
            // Only pace frames if the display refresh rate is >= 90% of our stream frame rate.
            // Battery saver, accessibility settings, or device thermals can cause the actual
            // refresh rate of the display to drop below the physical maximum.
            if (displayRefreshRate >= frameRate * 0.9f) {
                // Keep one pending frame to smooth out gaps due to
                // network jitter at the cost of 1 frame of latency
                if (LiGetPendingVideoFrames() == 1) {
                    break;
                }
            }
        }
    }
}

- (void)stop
{
    // Audit M7: invalidate + nil, flush queued frames and
    // detach the layer so a stopped stream holds no
    // decoded frames or layer in the view hierarchy.
    [_displayLink invalidate];
    _displayLink = nil;
    if (displayLayer != nil) {
        [displayLayer flush];
        [displayLayer removeFromSuperlayer];
    }
}

// Review-31: there was no dealloc, so the format
// description created for the last IDR frame (and never
// replaced, because the stream ended) leaked on every
// stream. reinitializeDisplayLayer and the next IDR
// release theirs; this releases the final one.
- (void)dealloc
{
    [_displayLink invalidate];
    if (formatDesc != NULL) {
        CFRelease(formatDesc);
        formatDesc = NULL;
    }
}

#define NALU_START_PREFIX_SIZE 3
#define NAL_LENGTH_PREFIX_SIZE 4

- (BOOL)updateAnnexBBufferForRange:(CMBlockBufferRef)frameBuffer dataBlock:(CMBlockBufferRef)dataBuffer offset:(int)offset length:(int)nalLength
{
    // Audit M14: malformed ranges fail the frame instead
    // of building a corrupt sample buffer.
    if (nalLength <= NALU_START_PREFIX_SIZE || offset < 0) {
        return NO;
    }
    OSStatus status;
    size_t oldOffset = CMBlockBufferGetDataLength(frameBuffer);
    
    // Append a 4 byte buffer to the frame block for the length prefix
    status = CMBlockBufferAppendMemoryBlock(frameBuffer, NULL,
                                            NAL_LENGTH_PREFIX_SIZE,
                                            kCFAllocatorDefault, NULL, 0,
                                            NAL_LENGTH_PREFIX_SIZE, 0);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferAppendMemoryBlock failed: %d", (int)status);
        return NO;
    }
    
    // Write the length prefix to the new buffer
    const int dataLength = nalLength - NALU_START_PREFIX_SIZE;
    const uint8_t lengthBytes[] = {(uint8_t)(dataLength >> 24), (uint8_t)(dataLength >> 16),
        (uint8_t)(dataLength >> 8), (uint8_t)dataLength};
    status = CMBlockBufferReplaceDataBytes(lengthBytes, frameBuffer,
                                           oldOffset, NAL_LENGTH_PREFIX_SIZE);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferReplaceDataBytes failed: %d", (int)status);
        return NO;
    }
    
    // Attach the data buffer to the frame buffer by reference
    status = CMBlockBufferAppendBufferReference(frameBuffer, dataBuffer, offset + NALU_START_PREFIX_SIZE, dataLength, 0);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferAppendBufferReference failed: %d", (int)status);
        return NO;
    }
    return YES;
}

- (NSData*)getAv1CodecConfigurationBox:(NSData*)frameData  {
    AVIOContext* ioctx = NULL;
    int err;
    
    err = avio_open_dyn_buf(&ioctx);
    if (err < 0) {
        Log(LOG_E, @"avio_open_dyn_buf() failed: %d", err);
        return nil;
    }

    // Submit the IDR frame to write the av1C blob
    err = ff_isom_write_av1c(ioctx, (uint8_t*)frameData.bytes, (int)frameData.length, 1);
    if (err < 0) {
        Log(LOG_E, @"ff_isom_write_av1c() failed: %d", err);
        // Fall-through to close and free buffer
    }
    
    // Close the dynbuf and get the underlying buffer back (which we must free)
    uint8_t* av1cBuf = NULL;
    int av1cBufLen = avio_close_dyn_buf(ioctx, &av1cBuf);
    
    Log(LOG_D, @"av1C block is %d bytes", av1cBufLen); // Audit L3
    
    // Only return data if ff_isom_write_av1c() was successful
    NSData* data = nil;
    if (err >= 0 && av1cBufLen > 0) {
        data = [NSData dataWithBytes:av1cBuf length:av1cBufLen];
    }
    else {
        data = nil;
    }
    
    av_free(av1cBuf);
    return data;
}

// Much of this logic comes from Chrome
- (CMVideoFormatDescriptionRef)createAV1FormatDescriptionForIDRFrame:(NSData*)frameData {
    NSMutableDictionary* extensions = [[NSMutableDictionary alloc] init];

    CodedBitstreamContext* cbsCtx = NULL;
    int err = ff_cbs_init(&cbsCtx, AV_CODEC_ID_AV1, NULL);
    if (err < 0) {
        Log(LOG_E, @"ff_cbs_init() failed: %d", err);
        return nil;
    }
    
    AVPacket avPacket = {};
    avPacket.data = (uint8_t*)frameData.bytes;
    avPacket.size = (int)frameData.length;
    
    // Read the sequence header OBU
    CodedBitstreamFragment cbsFrag = {};
    err = ff_cbs_read_packet(cbsCtx, &cbsFrag, &avPacket);
    if (err < 0) {
        Log(LOG_E, @"ff_cbs_read_packet() failed: %d", err);
        ff_cbs_close(&cbsCtx);
        return nil;
    }
    
#define SET_CFSTR_EXTENSION(key, value) extensions[(__bridge NSString*)key] = (__bridge NSString*)(value)
#define SET_EXTENSION(key, value) extensions[(__bridge NSString*)key] = (value)

    SET_EXTENSION(kCMFormatDescriptionExtension_FormatName, @"av01");
    
    // We use the value for YUV without alpha, same as Chrome
    // https://developer.apple.com/library/archive/qa/qa1183/_index.html
    SET_EXTENSION(kCMFormatDescriptionExtension_Depth, @24);
    
    CodedBitstreamAV1Context* bitstreamCtx = (CodedBitstreamAV1Context*)cbsCtx->priv_data;
    AV1RawSequenceHeader* seqHeader = bitstreamCtx->sequence_header;
    if (seqHeader == NULL) {
        Log(LOG_E, @"AV1 sequence header not found in IDR frame!");
        ff_cbs_fragment_free(&cbsFrag);
        ff_cbs_close(&cbsCtx);
        return nil;
    }
    
    switch (seqHeader->color_config.color_primaries) {
        case 1: // CP_BT_709
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_ITU_R_709_2);
            break;
            
        case 6: // CP_BT_601
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_SMPTE_C);
            break;
            
        case 9: // CP_BT_2020
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_ITU_R_2020);
            break;
            
        default:
            Log(LOG_W, @"Unsupported color_primaries value: %d", seqHeader->color_config.color_primaries);
            break;
    }
    
    switch (seqHeader->color_config.transfer_characteristics) {
        case 1: // TC_BT_709
        case 6: // TC_BT_601
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_709_2);
            break;
            
        case 7: // TC_SMPTE_240
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_SMPTE_240M_1995);
            break;
            
        case 8: // TC_LINEAR
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_Linear);
            break;
            
        case 14: // TC_BT_2020_10_BIT
        case 15: // TC_BT_2020_12_BIT
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_2020);
            break;
            
        case 16: // TC_SMPTE_2084
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ);
            break;
            
        case 17: // TC_HLG
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG);
            break;
            
        default:
            Log(LOG_W, @"Unsupported transfer_characteristics value: %d", seqHeader->color_config.transfer_characteristics);
            break;
    }
    
    switch (seqHeader->color_config.matrix_coefficients) {
        case 1: // MC_BT_709
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2);
            break;
            
        case 6: // MC_BT_601
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4);
            break;
            
        case 7: // MC_SMPTE_240
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995);
            break;
            
        case 9: // MC_BT_2020_NCL
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_2020);
            break;
            
        default:
            Log(LOG_W, @"Unsupported matrix_coefficients value: %d", seqHeader->color_config.matrix_coefficients);
            break;
    }
    
    SET_EXTENSION(kCMFormatDescriptionExtension_FullRangeVideo, @(seqHeader->color_config.color_range == 1));
    
    // Progressive content
    SET_EXTENSION(kCMFormatDescriptionExtension_FieldCount, @(1));
    
    switch (seqHeader->color_config.chroma_sample_position) {
        case 1: // CSP_VERTICAL
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ChromaLocationTopField,
                                kCMFormatDescriptionChromaLocation_Left);
            break;
            
        case 2: // CSP_COLOCATED
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ChromaLocationTopField,
                                kCMFormatDescriptionChromaLocation_TopLeft);
            break;
            
        default:
            Log(LOG_W, @"Unsupported chroma_sample_position value: %d", seqHeader->color_config.chroma_sample_position);
            break;
    }
    
    if (contentLightLevelInfo) {
        SET_EXTENSION(kCMFormatDescriptionExtension_ContentLightLevelInfo, contentLightLevelInfo);
    }
    
    if (masteringDisplayColorVolume) {
        SET_EXTENSION(kCMFormatDescriptionExtension_MasteringDisplayColorVolume, masteringDisplayColorVolume);
    }
    
    // Referenced the VP9 code in Chrome that performs a similar function
    // https://source.chromium.org/chromium/chromium/src/+/main:media/gpu/mac/vt_config_util.mm;drc=977dc02c431b4979e34c7792bc3d646f649dacb4;l=155
    // Review-32: getAv1CodecConfigurationBox: returns nil
    // when ff_isom_write_av1c fails (malformed/truncated
    // IDR) — embedding that nil in the dictionary literal
    // raised NSInvalidArgumentException and crashed the
    // stream instead of failing this frame. No av1C, no
    // format description: return nil and the caller
    // answers DR_NEED_IDR, so a fresh IDR gets another
    // chance to build one.
    NSData* av1CodecConfigurationBox = [self getAv1CodecConfigurationBox:frameData];
    if (av1CodecConfigurationBox.length == 0) {
        Log(LOG_E, @"AV1 codec configuration box unavailable for IDR frame");
        ff_cbs_fragment_free(&cbsFrag);
        ff_cbs_close(&cbsCtx);
        return nil;
    }
    extensions[(__bridge NSString*)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] =
    @{
        @"av1C" : av1CodecConfigurationBox,
    };
    extensions[@"BitsPerComponent"] = @(bitstreamCtx->bit_depth);
    
#undef SET_EXTENSION
#undef SET_CFSTR_EXTENSION
    
    // AV1 doesn't have a special format description function like H.264 and HEVC have, so we just use the generic one
    CMVideoFormatDescriptionRef formatDesc = NULL;
    OSStatus status = CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCMVideoCodecType_AV1,
                                                     bitstreamCtx->frame_width, bitstreamCtx->frame_height,
                                                     (__bridge CFDictionaryRef)extensions,
                                                     &formatDesc);
    if (status != noErr) {
        Log(LOG_E, @"Failed to create AV1 format description: %d", (int)status);
        formatDesc = NULL;
    }
    
    ff_cbs_fragment_free(&cbsFrag);
    ff_cbs_close(&cbsCtx);
    return formatDesc;
}

// This function must free data for bufferType == BUFFER_TYPE_PICDATA
- (int)submitDecodeBuffer:(unsigned char *)data length:(int)length bufferType:(int)bufferType decodeUnit:(PDECODE_UNIT)du
{
    OSStatus status;
    
    // Audit M13/M14: format description rebuilt only when
    // the parameter sets / AV1 header / HDR metadata
    // actually changed; malformed host data fails this
    // frame (DR_NEED_IDR), never reads out of bounds,
    // accumulates unboundedly, or abort()s.
    if (du->frameType == FRAME_TYPE_IDR) {
        if (bufferType != BUFFER_TYPE_PICDATA) {
            if (bufferType == BUFFER_TYPE_VPS || bufferType == BUFFER_TYPE_SPS || bufferType == BUFFER_TYPE_PPS) {
                if (data == NULL || length < 4
                    || data[0] != 0 || data[1] != 0
                    || (data[2] != 0x01
                        && !(data[2] == 0 && length > 4 && data[3] == 0x01))) {
                    Log(LOG_W, @"Dropping malformed parameter set (length %d)", length);
                    return DR_OK;
                }
                int startLen = data[2] == 0x01 ? 3 : 4;
                if (length - startLen <= 0) {
                    return DR_OK;
                }
                NSData* gpSet = [NSData dataWithBytes:&data[startLen]
                                               length:length - startLen];
                if (![parameterSetBuffers containsObject:gpSet]
                    && parameterSetBuffers.count < 8) {
                    [parameterSetBuffers addObject:gpSet];
                }
            }
            return DR_OK;
        }
        if (data == NULL || length <= 0) {
            [parameterSetBuffers removeAllObjects];
            return DR_NEED_IDR;
        }

        // Snapshot HDR metadata under the same lock
        // setHdrMode: writes with (Audit M3).
        NSData* gpMdcv;
        NSData* gpCll;
        @synchronized (self) {
            gpMdcv = masteringDisplayColorVolume;
            gpCll = contentLightLevelInfo;
        }
        BOOL gpHdrSame = ((gpMdcv == nil && _gpLastHdrMdcv == nil)
                          || [gpMdcv isEqualToData:_gpLastHdrMdcv])
            && ((gpCll == nil && _gpLastHdrCll == nil)
                || [gpCll isEqualToData:_gpLastHdrCll]);

        BOOL gpReuse = NO;
        NSData* gpAv1Header = nil;
        if (formatDesc != NULL && gpHdrSame) {
            if (videoFormat & (VIDEO_FORMAT_MASK_H264 | VIDEO_FORMAT_MASK_H265)) {
                gpReuse = _gpLastParameterSets != nil
                    && [parameterSetBuffers isEqualToArray:_gpLastParameterSets];
            } else if (videoFormat & VIDEO_FORMAT_MASK_AV1) {
                // Sequence header lives at the frame head;
                // identical head + HDR = identical av1C.
                gpAv1Header = [NSData dataWithBytes:data
                                             length:MIN(length, 8192)];
                gpReuse = _gpLastAv1Header != nil
                    && [gpAv1Header isEqualToData:_gpLastAv1Header];
            }
        }
        if (gpReuse) {
            [parameterSetBuffers removeAllObjects];
        } else {
            if (formatDesc != NULL) {
                CFRelease(formatDesc);
                formatDesc = NULL;
            }
            _gpLastHdrMdcv = gpMdcv;
            _gpLastHdrCll = gpCll;
            if (videoFormat & VIDEO_FORMAT_MASK_H264) {
                size_t parameterSetCount = [parameterSetBuffers count];
                const uint8_t* parameterSetPointers[parameterSetCount];
                size_t parameterSetSizes[parameterSetCount];
                for (int i = 0; i < parameterSetCount; i++) {
                    NSData* parameterSet = parameterSetBuffers[i];
                    parameterSetPointers[i] = parameterSet.bytes;
                    parameterSetSizes[i] = parameterSet.length;
                }
                Log(LOG_D, @"Constructing new H264 format description");
                status = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault,
                                                                             parameterSetCount,
                                                                             parameterSetPointers,
                                                                             parameterSetSizes,
                                                                             NAL_LENGTH_PREFIX_SIZE,
                                                                             &formatDesc);
                if (status != noErr) {
                    Log(LOG_E, @"Failed to create H264 format description: %d", (int)status);
                    formatDesc = NULL;
                }
                _gpLastParameterSets = [parameterSetBuffers copy];
                [parameterSetBuffers removeAllObjects];
            }
            else if (videoFormat & VIDEO_FORMAT_MASK_H265) {
                size_t parameterSetCount = [parameterSetBuffers count];
                const uint8_t* parameterSetPointers[parameterSetCount];
                size_t parameterSetSizes[parameterSetCount];
                for (int i = 0; i < parameterSetCount; i++) {
                    NSData* parameterSet = parameterSetBuffers[i];
                    parameterSetPointers[i] = parameterSet.bytes;
                    parameterSetSizes[i] = parameterSet.length;
                }
                Log(LOG_D, @"Constructing new HEVC format description");
                NSMutableDictionary* videoFormatParams = [[NSMutableDictionary alloc] init];
                if (gpCll) {
                    [videoFormatParams setObject:gpCll forKey:(__bridge NSString*)kCMFormatDescriptionExtension_ContentLightLevelInfo];
                }
                if (gpMdcv) {
                    [videoFormatParams setObject:gpMdcv forKey:(__bridge NSString*)kCMFormatDescriptionExtension_MasteringDisplayColorVolume];
                }
                status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault,
                                                                             parameterSetCount,
                                                                             parameterSetPointers,
                                                                             parameterSetSizes,
                                                                             NAL_LENGTH_PREFIX_SIZE,
                                                                             (__bridge CFDictionaryRef)videoFormatParams,
                                                                             &formatDesc);
                if (status != noErr) {
                    Log(LOG_E, @"Failed to create HEVC format description: %d", (int)status);
                    formatDesc = NULL;
                }
                _gpLastParameterSets = [parameterSetBuffers copy];
                [parameterSetBuffers removeAllObjects];
            }
            else if (videoFormat & VIDEO_FORMAT_MASK_AV1) {
                NSData* fullFrameData = [NSData dataWithBytesNoCopy:data length:length freeWhenDone:NO];
                Log(LOG_D, @"Constructing new AV1 format description");
                @synchronized (self) {
                    formatDesc = [self createAV1FormatDescriptionForIDRFrame:fullFrameData];
                }
                if (formatDesc != NULL) {
                    _gpLastAv1Header = gpAv1Header
                        ?: [NSData dataWithBytes:data
                                           length:MIN(length, 8192)];
                }
                [parameterSetBuffers removeAllObjects];
            }
            else {
                Log(LOG_E, @"Unsupported video format: %d", videoFormat);
                [parameterSetBuffers removeAllObjects];
                free(data);
                return DR_NEED_IDR;
            }
        }
    }
    else if (bufferType != BUFFER_TYPE_PICDATA) {
        // Parameter sets outside an IDR: nothing to submit.
        return DR_OK;
    }

    if (formatDesc == NULL) {
        // Can't decode if we haven't gotten our parameter sets yet
        free(data);
        return DR_NEED_IDR;
    }
    
    // Check for previous decoder errors before doing anything
    if (displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        Log(LOG_E, @"Display layer rendering failed: %@", displayLayer.error);
        
        // Recreate the display layer. We are already on the main thread,
        // so this is safe to do right here.
        [self reinitializeDisplayLayer];
        
        // Request an IDR frame to initialize the new decoder
        free(data);
        return DR_NEED_IDR;
    }
    
    // Now we're decoding actual frame data here
    CMBlockBufferRef frameBlockBuffer;
    CMBlockBufferRef dataBlockBuffer;
    
    status = CMBlockBufferCreateWithMemoryBlock(NULL, data, length, kCFAllocatorDefault, NULL, 0, length, 0, &dataBlockBuffer);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferCreateWithMemoryBlock failed: %d", (int)status);
        free(data);
        return DR_NEED_IDR;
    }
    
    // From now on, CMBlockBuffer owns the data pointer and will free it when it's dereferenced
    
    status = CMBlockBufferCreateEmpty(NULL, 0, 0, &frameBlockBuffer);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferCreateEmpty failed: %d", (int)status);
        CFRelease(dataBlockBuffer);
        return DR_NEED_IDR;
    }
    
    // H.264 and HEVC formats require NAL prefix fixups from Annex B to length-delimited
    if (videoFormat & (VIDEO_FORMAT_MASK_H264 | VIDEO_FORMAT_MASK_H265)) {
        int lastOffset = -1;
        for (int i = 0; i < length - NALU_START_PREFIX_SIZE; i++) {
            // Search for a NALU
            if (data[i] == 0 && data[i+1] == 0 && data[i+2] == 1) {
                // It's the start of a new NALU
                if (lastOffset != -1) {
                    if (![self updateAnnexBBufferForRange:frameBlockBuffer dataBlock:dataBlockBuffer offset:lastOffset length:i - lastOffset]) {
                        CFRelease(dataBlockBuffer);
                        CFRelease(frameBlockBuffer);
                        return DR_NEED_IDR; // Audit M14
                    }
                }
                
                lastOffset = i;
            }
        }
        
        if (lastOffset != -1) {
            if (![self updateAnnexBBufferForRange:frameBlockBuffer dataBlock:dataBlockBuffer offset:lastOffset length:length - lastOffset]) {
                CFRelease(dataBlockBuffer);
                CFRelease(frameBlockBuffer);
                return DR_NEED_IDR; // Audit M14
            }
        }
    }
    else {
        // For formats that require no length-changing fixups, just append a reference to the raw data block
        status = CMBlockBufferAppendBufferReference(frameBlockBuffer, dataBlockBuffer, 0, length, 0);
        if (status != noErr) {
            Log(LOG_E, @"CMBlockBufferAppendBufferReference failed: %d", (int)status);
            // Review-31: release both buffers on this path
            // too (the sample-buffer failure below already
            // did). dataBlockBuffer owns the malloc'd frame
            // data, so leaking it leaked the frame as well —
            // on every failed AV1 append.
            CFRelease(dataBlockBuffer);
            CFRelease(frameBlockBuffer);
            return DR_NEED_IDR;
        }
    }
        
    CMSampleBufferRef sampleBuffer;
    
    CMSampleTimingInfo sampleTiming = {kCMTimeInvalid, CMTimeMake(du->presentationTimeUs, 1000000), kCMTimeInvalid};
    
    status = CMSampleBufferCreateReady(kCFAllocatorDefault,
                                  frameBlockBuffer,
                                  formatDesc, 1, 1,
                                  &sampleTiming, 0, NULL,
                                  &sampleBuffer);
    if (status != noErr) {
        Log(LOG_E, @"CMSampleBufferCreate failed: %d", (int)status);
        CFRelease(dataBlockBuffer);
        CFRelease(frameBlockBuffer);
        return DR_NEED_IDR;
    }

    // Enqueue the next frame
    [self->displayLayer enqueueSampleBuffer:sampleBuffer];
    
    if (du->frameType == FRAME_TYPE_IDR) {
        self->displayLayer.hidden = NO;
        // Audit L4: once per renderer, not per IDR (each
        // call dispatched to main in the parent VC).
        if (!_gpVideoContentShownSent) {
            _gpVideoContentShownSent = YES;
            [self->_callbacks videoContentShown];
        }
    }
    
    // Dereference the buffers
    CFRelease(dataBlockBuffer);
    CFRelease(frameBlockBuffer);
    CFRelease(sampleBuffer);
    
    return DR_OK;
}

- (void)setHdrMode:(BOOL)enabled {
    // Audit M3: called from the control thread while the
    // submit path reads these ivars on main.
    @synchronized (self) {
    SS_HDR_METADATA hdrMetadata;
    
    BOOL hasMetadata = enabled && LiGetHdrMetadata(&hdrMetadata);
    BOOL metadataChanged = NO;
    
    if (hasMetadata && hdrMetadata.displayPrimaries[0].x != 0 && hdrMetadata.maxDisplayLuminance != 0) {
        // This data is all in big-endian
        struct {
          vector_ushort2 primaries[3];
          vector_ushort2 white_point;
          uint32_t luminance_max;
          uint32_t luminance_min;
        } __attribute__((packed, aligned(4))) mdcv;

        // mdcv is in GBR order while SS_HDR_METADATA is in RGB order
        mdcv.primaries[0].x = __builtin_bswap16(hdrMetadata.displayPrimaries[1].x);
        mdcv.primaries[0].y = __builtin_bswap16(hdrMetadata.displayPrimaries[1].y);
        mdcv.primaries[1].x = __builtin_bswap16(hdrMetadata.displayPrimaries[2].x);
        mdcv.primaries[1].y = __builtin_bswap16(hdrMetadata.displayPrimaries[2].y);
        mdcv.primaries[2].x = __builtin_bswap16(hdrMetadata.displayPrimaries[0].x);
        mdcv.primaries[2].y = __builtin_bswap16(hdrMetadata.displayPrimaries[0].y);

        mdcv.white_point.x = __builtin_bswap16(hdrMetadata.whitePoint.x);
        mdcv.white_point.y = __builtin_bswap16(hdrMetadata.whitePoint.y);

        // These luminance values are in 10000ths of a nit
        mdcv.luminance_max = __builtin_bswap32((uint32_t)hdrMetadata.maxDisplayLuminance * 10000);
        mdcv.luminance_min = __builtin_bswap32(hdrMetadata.minDisplayLuminance);

        NSData* newMdcv = [NSData dataWithBytes:&mdcv length:sizeof(mdcv)];
        if (masteringDisplayColorVolume == nil || ![newMdcv isEqualToData:masteringDisplayColorVolume]) {
            masteringDisplayColorVolume = newMdcv;
            metadataChanged = YES;
        }
    }
    else if (masteringDisplayColorVolume != nil) {
        masteringDisplayColorVolume = nil;
        metadataChanged = YES;
    }
    
    if (hasMetadata && hdrMetadata.maxContentLightLevel != 0 && hdrMetadata.maxFrameAverageLightLevel != 0) {
        // This data is all in big-endian
        struct {
            uint16_t max_content_light_level;
            uint16_t max_frame_average_light_level;
        } __attribute__((packed, aligned(2))) cll;

        cll.max_content_light_level = __builtin_bswap16(hdrMetadata.maxContentLightLevel);
        cll.max_frame_average_light_level = __builtin_bswap16(hdrMetadata.maxFrameAverageLightLevel);

        NSData* newCll = [NSData dataWithBytes:&cll length:sizeof(cll)];
        if (contentLightLevelInfo == nil || ![newCll isEqualToData:contentLightLevelInfo]) {
            contentLightLevelInfo = newCll;
            metadataChanged = YES;
        }
    }
    else if (contentLightLevelInfo != nil) {
        contentLightLevelInfo = nil;
        metadataChanged = YES;
    }
    
    if (metadataChanged) {
        LiRequestIdrFrame();
    }
    } // @synchronized (self)
}

@end
