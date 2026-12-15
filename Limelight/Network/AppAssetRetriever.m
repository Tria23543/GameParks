//
//  AppAssetRetriever.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/31/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "AppAssetRetriever.h"
#import "HttpManager.h"
#import "CryptoManager.h"
#import "AppAssetResponse.h"
#import "HttpRequest.h"
#import "IdManager.h"
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>

// Dimension bounds for host-served art. Header dimensions
// beyond these are refused BEFORE any decode: a tiny
// compressed body can declare e.g. 100000x100000, and even
// thumbnail decoding is not guaranteed to avoid a full-size
// raster for every format. 8192 px / 32 MP is already far
// beyond any real cover. Art merely large (over the stored
// thresholds below) is re-encoded down instead of refused.
static const double GPBoxArtMaxHeaderDimension = 8192;
static const double GPBoxArtMaxHeaderPixels = 32 * 1000 * 1000;
static const double GPBoxArtMaxStoredDimension = 2048;
static const double GPBoxArtMaxStoredPixels = 4 * 1000 * 1000;

// Re-encode art as a downsampled JPEG (PNG when it carries
// real alpha, which JPEG would flatten to black) so what is
// STORED is bounded regardless of the original's size or
// dimensions. Returns nil on any failure; the caller then
// stores nothing rather than the unbounded original.
static NSData *GPReencodedBoxArt(NSData *data, size_t maxPixelSize, double quality) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (source == NULL) {
        return nil;
    }
    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxPixelSize),
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
    };
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (image == NULL) {
        return nil;
    }
    CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
    BOOL hasAlpha = alpha != kCGImageAlphaNone
        && alpha != kCGImageAlphaNoneSkipFirst
        && alpha != kCGImageAlphaNoneSkipLast;
    NSMutableData *encoded = [NSMutableData data];
    // UTI strings directly: kUTTypeJPEG/kUTTypePNG need the
    // deprecated MobileCoreServices import for two constants.
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)encoded,
        (__bridge CFStringRef)(hasAlpha ? @"public.png" : @"public.jpeg"), 1, NULL);
    if (destination == NULL) {
        CGImageRelease(image);
        return nil;
    }
    NSDictionary *properties = hasAlpha ? @{} : @{
        (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(quality),
    };
    CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(image);
    return ok && encoded.length > 0 ? encoded : nil;
}

@implementation AppAssetRetriever
static const double RETRY_DELAY = 2; // seconds
static const int MAX_ATTEMPTS = 5;

- (void) main {
    BOOL success = NO;
    // GP v2.7 (C-05): the outcome this operation reports to the
    // manager when it finishes. Only DefinitiveNoArt (a 4xx, or a
    // final 200 whose body never decodes) may stamp the no-art
    // memory; transport errors, 5xx and write failures stay
    // OtherFailure so a recovered host is re-asked on the next
    // trigger instead of being suppressed for an hour.
    AppAssetRetrievalOutcome outcome = AppAssetRetrievalOutcomeOtherFailure;
    // Review-31: total budget across retries, like the
    // app-list fetch. Each attempt can burn HttpManager's
    // 45 s appasset deadline; five deadline failures held
    // a retriever slot (4 total) for ~233 s per cover.
    // Quick transient failures still retry up to
    // MAX_ATTEMPTS, an attempt that ran to the deadline
    // is not retried, and no retry starts unless a full
    // deadline attempt still fits the budget.
    // Review-32: the fit check reserved only the 45 s
    // transfer deadline. An attempt's real worst case
    // also includes the HTTPS-port lookup inside
    // newAppAssetRequestWithAppId: (normal-timeout
    // serverinfo, 5 s idle + 3 s overall = 8 s; the
    // manager is rebuilt per attempt, and for a protected
    // host the looked-up port is never written back, so
    // the lookup repeats) and the image decode/re-encode
    // after the transfer, which lastAttemptSeconds did
    // not even measure (it stopped at the execute call).
    // A retry starting with 45 s of budget left could
    // hold its slot well past the budget. The reserve is
    // now the full attempt — lookup + transfer + decode
    // allowance — and lastAttemptSeconds is re-measured
    // at the retry decision so decode time counts
    // against the deadline-attempt gate too.
    static const NSTimeInterval GPBoxArtRetryBudgetSeconds = 90;
    static const NSTimeInterval GPBoxArtAttemptWorstSeconds =
        8 /* HTTPS-port lookup */ + 45 /* transfer deadline */
        + 10 /* decode/re-encode allowance */;
    NSTimeInterval budgetStart =
        [NSProcessInfo processInfo].systemUptime;
    NSTimeInterval lastAttemptSeconds = 0;
    int attempts = 0;
    while (![self isCancelled] && attempts++ < MAX_ATTEMPTS) {
        NSTimeInterval attemptStart =
            [NSProcessInfo processInfo].systemUptime;
        HttpManager* hMan = [[HttpManager alloc] initWithHost:_host];
        AppAssetResponse* appAssetResp = [[AppAssetResponse alloc] init];
        [hMan executeRequestSynchronously:[HttpRequest requestForResponse:appAssetResp withUrlRequest:[hMan newAppAssetRequestWithAppId:self.app.id]]];
        lastAttemptSeconds =
            [NSProcessInfo processInfo].systemUptime - attemptStart;

        // Whether THIS attempt proved the host has no art for this
        // app via a 200 with an undecodable body; reset per attempt
        // so only the final attempt's result decides the outcome if
        // the retry budget runs out.
        BOOL attemptProvedNoArt = NO;

        // GP v2.7 (C-09, also the B-20 re-open): the HTTP status
        // check is hoisted ABOVE the data check. A 4xx is permanent
        // — retrying cannot help — so break at once, regardless of
        // whether the response carried a body. (Previously the
        // break sat inside if (data != nil) and data was forced nil
        // for empty bodies, so Sunshine's normal no-art shape — a
        // bare 404 with no body — was retried all 5 attempts.)
        NSInteger statusCode = appAssetResp.statusCode;
        // Review-31: definitive TLS/auth failures are
        // neither retryable nor proof of no art. A 401
        // (Sunshine no longer paired with this client) used
        // to fall into the 4xx arm below, stamp the
        // definitive-no-art memory, and suppress the cover
        // for an hour — including after the user re-paired,
        // when the art would have fetched fine. TLS pin /
        // certificate failures (-1200..-1207), authentication
        // required (-1013) and user-cancelled authentication
        // (-1012, HttpManager's raw pin-failure code) were
        // retried all MAX_ATTEMPTS. All of these break at
        // once as OtherFailure: no stamp, re-asked on the
        // next trigger (e.g. after re-pairing).
        BOOL definitiveTLSOrAuth = statusCode == 401
            || statusCode == 403 || statusCode == 407
            || (statusCode >= -1207 && statusCode <= -1200)
            || statusCode == NSURLErrorUserAuthenticationRequired
            || statusCode == NSURLErrorUserCancelledAuthentication;
        if (definitiveTLSOrAuth) {
            outcome = AppAssetRetrievalOutcomeOtherFailure;
            break;
        }
        // Review-12 B-L10: 408/425/429 are transient — treating
        // every 4xx as definitive suppressed art for an hour
        // after a timeout or rate-limit.
        BOOL transient4xx = statusCode == 408 || statusCode == 425 || statusCode == 429;
        if (statusCode >= 400 && statusCode < 500 && !transient4xx) {
            outcome = AppAssetRetrievalOutcomeDefinitiveNoArt;
            break;
        }

        // GP v2.6 (B-02): an empty body is no body at all — v2.5's
        // data != nil test let a 0-byte 200 response be written as a
        // "cover" that no existence check would ever re-fetch.
        // Review-12 B-L10: bound the body — an unbounded 200
        // was probed, validated and written to disk as-is.
        NSData *data = (appAssetResp.data.length > 0
                        && appAssetResp.data.length <= 16 * 1024 * 1024)
            ? appAssetResp.data : nil;
        if (statusCode == 200 && data != nil) {
            // GP v2.5 (A-02): only a real 200 body is box art. An error
            // body must never be cached. (5xx and transport failures
            // fall past this block to the retry below: a 5xx —
            // Sunshine busy or restarting — is transient and uses the
            // existing attempt budget.)
            // GP v2.6 (B-02): status alone is not enough — only
            // bytes that actually decode as an image may be
            // written as box art. A 200 HTML/XML error page or a
            // truncated body must never reach the disk cache.
            // Validation is by ImageIO thumbnail, not by
            // drawing the image itself: decoding is lazy and
            // header dimensions alone would let a
            // header-valid truncated body pass (GP v2.7
            // C-04), but drawing a UIImage first forces a
            // full-size raster — host-controlled
            // dimensions, so even the old ~10 MP-capped
            // draw (D-02/E-02/F-02) allocated ~40 MB and
            // rasterised at that size just to prove the
            // bytes decode, four retrievers at a time. A
            // thumbnail capped at 512 px on its long side
            // is downsampled as it decodes and never
            // materialises the full raster (the same
            // downsample-in-the-decoder route the display
            // side takes in GPCatalog). What is written
            // below is bounded separately: original bytes
            // only within GPBoxArtMaxStoredBytes and the
            // stored dimension/pixel caps, otherwise a
            // re-encoded downsample — a large valid cover
            // is shrunk, not refused, and never stored at
            // host-controlled size. FromImageAlways ignores any
            // embedded thumbnail (a valid embedded preview
            // must not bless a corrupt main image) and
            // ShouldCacheImmediately forces the decode here.
            // GP v2.8 (D-03) semantics are kept on the
            // thumbnail: it is drawn into a raw CGContext
            // over a zero-filled buffer (premultipliedLast,
            // mirroring the display side) and the bytes are
            // scanned — "decodable" means at least one
            // non-zero byte appeared. An opaque image always
            // sets alpha bytes 0xFF, so all-black opaque art
            // still passes; a fully transparent image scans
            // all-zero and fails (accepted — it is
            // invisible art, and the display side no longer
            // deletes for an all-zero raster, D-04). The
            // C-04 limit is unchanged: a truncated body
            // rasterising partial non-blank pixels still
            // passes. Only zero/negative dimensions are
            // probeRejected (nothing can be drawn at all),
            // as a transient OtherFailure, never
            // DefinitiveNoArt (E-02).
            BOOL decodable = NO;
            BOOL probeRejected = NO;
            // Header dimensions, kept for the stored-size
            // decision below; oversizedArt is the pre-decode
            // refusal (see GPBoxArtMaxHeaderDimension).
            double artWidth = 0;
            double artHeight = 0;
            BOOL hasArtDimensions = NO;
            BOOL oversizedArt = NO;
            CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
            if (source != NULL) {
                if (CGImageSourceGetCount(source) > 0) {
                    // Header dimensions, read without
                    // decoding: an explicitly zero/negative
                    // size is probeRejected; a header
                    // carrying no dimensions at all is left
                    // for the thumbnail to decide, as on the
                    // display side (GPCatalog's
                    // boxArtSourceSize fallback).
                    CFDictionaryRef properties = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
                    if (properties != NULL) {
                        CFTypeRef widthValue = CFDictionaryGetValue(properties, kCGImagePropertyPixelWidth);
                        CFTypeRef heightValue = CFDictionaryGetValue(properties, kCGImagePropertyPixelHeight);
                        double headerWidth = 0;
                        double headerHeight = 0;
                        BOOL hasHeaderWidth = widthValue != NULL
                            && CFGetTypeID(widthValue) == CFNumberGetTypeID()
                            && CFNumberGetValue((CFNumberRef)widthValue, kCFNumberDoubleType, &headerWidth);
                        BOOL hasHeaderHeight = heightValue != NULL
                            && CFGetTypeID(heightValue) == CFNumberGetTypeID()
                            && CFNumberGetValue((CFNumberRef)heightValue, kCFNumberDoubleType, &headerHeight);
                        if ((hasHeaderWidth && headerWidth <= 0)
                            || (hasHeaderHeight && headerHeight <= 0)) {
                            probeRejected = YES;
                        }
                        if (hasHeaderWidth && hasHeaderHeight
                            && headerWidth > 0 && headerHeight > 0) {
                            artWidth = headerWidth;
                            artHeight = headerHeight;
                            hasArtDimensions = YES;
                            if (headerWidth > GPBoxArtMaxHeaderDimension
                                || headerHeight > GPBoxArtMaxHeaderDimension
                                || headerWidth * headerHeight > GPBoxArtMaxHeaderPixels) {
                                oversizedArt = YES;
                            }
                        }
                        CFRelease(properties);
                    }
                    if (!probeRejected && !oversizedArt) {
                        NSDictionary *thumbnailOptions = @{
                            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                            // Apply EXIF orientation in the
                            // decoder, as the display side does.
                            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
                            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @512,
                            (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
                        };
                        CGImageRef thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)thumbnailOptions);
                        if (thumbnail != NULL) {
                            size_t probeWidth = CGImageGetWidth(thumbnail);
                            size_t probeHeight = CGImageGetHeight(thumbnail);
                            if (probeWidth == 0 || probeHeight == 0) {
                                probeRejected = YES;
                            } else {
                                size_t bytesPerRow = probeWidth * 4;
                                // calloc: the buffer starts
                                // zero-filled, so any non-zero
                                // byte after the draw was put
                                // there by the raster.
                                unsigned char *buffer = calloc(probeHeight, bytesPerRow);
                                if (buffer != NULL) {
                                    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
                                    CGContextRef context = colorSpace != NULL
                                        ? CGBitmapContextCreate(buffer, probeWidth, probeHeight, 8, bytesPerRow, colorSpace, (CGBitmapInfo)kCGImageAlphaPremultipliedLast)
                                        : NULL;
                                    if (colorSpace != NULL) {
                                        CGColorSpaceRelease(colorSpace);
                                    }
                                    if (context != NULL) {
                                        CGContextDrawImage(context, CGRectMake(0, 0, probeWidth, probeHeight), thumbnail);
                                        size_t byteCount = bytesPerRow * probeHeight;
                                        for (size_t index = 0; index < byteCount; index++) {
                                            if (buffer[index] != 0) {
                                                decodable = YES;
                                                break;
                                            }
                                        }
                                        CGContextRelease(context);
                                    }
                                    free(buffer);
                                }
                            }
                            CGImageRelease(thumbnail);
                        }
                    }
                }
                CFRelease(source);
            }
            if (decodable) {
                // GP v2.5 (A-64): a cancelled retriever must not write.
                if ([self isCancelled]) {
                    break;
                }
                // GP v2.7 (C-01): a retriever created before an
                // app-list signature change must not write its
                // pre-change art after the change, even if the
                // cancellation landed after the isCancelled check
                // above — the manager bumped the host's art epoch
                // when the signature changed, so a moved epoch
                // skips the write (the manager has already queued
                // a fresh retriever for the current art). GP v2.9
                // (E-01): the stale-delete case below reports its
                // own outcome, so the manager re-queues a pass even
                // when the delete removed a fresh retriever's file.
                if (self.artEpochStillCurrentBlock != nil && !self.artEpochStillCurrentBlock()) {
                    break;
                }
                // Bounded storage: the original bytes are
                // stored only within the byte/dimension/pixel
                // caps. Anything larger is re-encoded as a
                // <=1024 px downsample (<=512 px if that still
                // exceeds the byte cap); if neither fits, store
                // nothing — never fall back to the unbounded
                // original. OtherFailure, not DefinitiveNoArt:
                // art exists, a later pass may succeed, and
                // the break below avoids re-downloading the
                // same oversized body four more times now.
                NSData *storedData = data;
                BOOL needsReencode = data.length > GPBoxArtMaxStoredBytes
                    || (hasArtDimensions
                        && (artWidth > GPBoxArtMaxStoredDimension
                            || artHeight > GPBoxArtMaxStoredDimension
                            || artWidth * artHeight > GPBoxArtMaxStoredPixels));
                if (needsReencode) {
                    storedData = GPReencodedBoxArt(data, 1024, 0.85);
                    if (storedData.length == 0
                        || storedData.length > GPBoxArtMaxStoredBytes) {
                        storedData = GPReencodedBoxArt(data, 512, 0.75);
                    }
                    if (storedData.length == 0
                        || storedData.length > GPBoxArtMaxStoredBytes) {
                        Log(LOG_W, @"AppAssetRetriever: box art for %@ "
                            @"(%lu bytes, %.0fx%.0f) could not be "
                            @"re-encoded within %d stored bytes; "
                            @"not caching it",
                            self.app.name, (unsigned long)data.length,
                            artWidth, artHeight, GPBoxArtMaxStoredBytes);
                        outcome = AppAssetRetrievalOutcomeOtherFailure;
                        break;
                    }
                }
                // Re-check after the re-encode: it is real work
                // on a side queue, and a cancel/epoch move that
                // landed during it must not write (same rule as
                // the pre-write checks above).
                if ([self isCancelled]
                    || (self.artEpochStillCurrentBlock != nil
                        && !self.artEpochStillCurrentBlock())) {
                    break;
                }
                // GP v2.5 (A-67): path from the host this retriever was
                // given (_host), via the manager's host-explicit variant.
                NSString* boxArtPath = [AppAssetManager boxArtPathForApp:self.app host:_host];
                [[NSFileManager defaultManager] createDirectoryAtPath:[boxArtPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
                // GP v2.5 (A-04): atomic write, result checked; the
                // callback below reports success only when this wrote.
                success = [storedData writeToFile:boxArtPath atomically:YES];
                // GP v2.8 (D-01): the pre-write checks above are a
                // check-then-write window — a signature change (or
                // cancellation) landing between them and the atomic
                // write would still bless pre-change art. Re-check
                // both immediately AFTER a successful write and, if
                // stale or cancelled, delete the just-written file
                // and report the write as failed: success = NO makes
                // the callback report failure, and the failure
                // outcome below can neither stamp the no-art memory
                // (only DefinitiveNoArt may) nor be read as a
                // genuine fetch success (only WroteFile is).
                BOOL staleWriteDeleted = NO;
                if (success && ([self isCancelled] || (self.artEpochStillCurrentBlock != nil && !self.artEpochStillCurrentBlock()))) {
                    [[NSFileManager defaultManager] removeItemAtPath:boxArtPath error:nil];
                    success = NO;
                    staleWriteDeleted = YES;
                }
                if (success) {
                    outcome = AppAssetRetrievalOutcomeWroteFile;
                } else if (staleWriteDeleted) {
                    // GP v2.9 (E-01): the delete above removes
                    // whatever is at the path NOW — if a fresh
                    // retriever's write landed between this write
                    // and the delete, the FRESH art is gone, and a
                    // plain failure report re-queues nothing (the
                    // session's callback discards failures). Report
                    // the distinct stale-delete outcome instead, so
                    // the manager re-queues the host's retrieval
                    // pass itself: every ordering then ends with
                    // current art present or actively being fetched,
                    // with no dependence on an unrelated trigger.
                    outcome = AppAssetRetrievalOutcomeStaleWriteDeleted;
                } else {
                    // A write failure is a transient failure, never
                    // proof of no art — clear any definitive outcome
                    // an earlier attempt in this loop recorded.
                    outcome = AppAssetRetrievalOutcomeOtherFailure;
                }
                break;
            }
            // A 200 whose body does not decode: possibly a truncated
            // transfer that completes on a retry, so fall through to
            // the retry below — but remember this attempt proved
            // no-art, so if the budget runs out on undecodable 200s
            // the outcome is definitive (GP v2.7, C-05).
            // GP v2.8 (D-02): a probe rejected for size/dimensions
            // proved nothing about art existing — it must not set
            // this flag, so its outcome stays OtherFailure.
            if (oversizedArt) {
                // Dimensions beyond the header cap: retrying
                // fetches the same refused art, so end now.
                // Definitive (the no-art memory suppresses
                // re-asking for an hour; an app-list signature
                // change clears it sooner if the art is fixed).
                Log(LOG_W, @"AppAssetRetriever: box art for %@ is "
                    @"%.0fx%.0f, beyond the dimension cap; "
                    @"not caching it",
                    self.app.name, artWidth, artHeight);
                outcome = AppAssetRetrievalOutcomeDefinitiveNoArt;
                break;
            }
            if (!probeRejected) {
                attemptProvedNoArt = YES;
            }
        }

        if (attemptProvedNoArt) {
            outcome = AppAssetRetrievalOutcomeDefinitiveNoArt;
        } else if (outcome == AppAssetRetrievalOutcomeDefinitiveNoArt) {
            // A later attempt failed some other way (transport, 5xx,
            // empty body): the undecodable-200 evidence is stale.
            outcome = AppAssetRetrievalOutcomeOtherFailure;
        }

        // GP v2.7 (C-26): sleep only when another attempt will
        // actually follow — after the final failed attempt the old
        // code still slept the full delay, holding a queue slot
        // ~2 s longer than necessary.
        // Review-31: and only when the budget allows another
        // attempt (see GPBoxArtRetryBudgetSeconds above) —
        // a deadline-length attempt, or elapsed time that
        // leaves no room for one, ends the loop here instead
        // of starting a retry that runs past the budget.
        // Review-32: re-measure the attempt here, not at
        // the execute call, so the decode/re-encode work
        // above counts in lastAttemptSeconds; and reserve
        // the full attempt worst case (lookup + transfer
        // + decode), not the 45 s transfer alone.
        lastAttemptSeconds =
            [NSProcessInfo processInfo].systemUptime - attemptStart;
        NSTimeInterval elapsed =
            [NSProcessInfo processInfo].systemUptime - budgetStart;
        if ([self isCancelled] || attempts >= MAX_ATTEMPTS
            || lastAttemptSeconds >= 40
            || elapsed + RETRY_DELAY + GPBoxArtAttemptWorstSeconds
                >= GPBoxArtRetryBudgetSeconds) {
            break;
        }
        [NSThread sleepForTimeInterval:RETRY_DELAY];
    }
    self.retrievalOutcome = outcome;
    // GP v2.5 (A-65): report success/failure, not unconditional success.
    BOOL wrote = success;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.callback respondsToSelector:@selector(receivedAssetForApp:success:)]) {
            [self.callback receivedAssetForApp:self.app success:wrote];
        } else {
            [self.callback receivedAssetForApp:self.app];
        }
    });
}

@end
