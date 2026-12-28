#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef bool (*PinClipGifFrameCallback)(
    void *ctx,
    const uint8_t *bgra,
    uint32_t width,
    uint32_t height,
    uint64_t elapsed_ms
);

static char *dup_nsstring(NSString *str) {
    if (!str) return NULL;
    const char *utf8 = [str UTF8String];
    if (!utf8) return NULL;
    size_t len = strlen(utf8);
    char *copy = (char *)malloc(len + 1);
    if (!copy) return NULL;
    memcpy(copy, utf8, len + 1);
    return copy;
}

@interface PinClipMacRecorderSession : NSObject <SCStreamOutput, SCStreamDelegate>
@property (nonatomic, strong) SCStream *stream;
@property (nonatomic, strong) dispatch_queue_t sampleQueue;
@property (nonatomic, strong) AVAssetWriter *assetWriter;
@property (nonatomic, strong) AVAssetWriterInput *videoInput;
@property (nonatomic, assign) BOOL isGifMode;
@property (nonatomic, assign) BOOL sessionStarted;
@property (atomic, assign) BOOL stopped;
@property (atomic, assign) uint64_t frameCount;
@property (nonatomic, assign) double startMonotonicSec;
@property (nonatomic, assign) CMTime firstGifPresentationTime;
@property (nonatomic, assign) uint64_t firstGifElapsedMs;
@property (nonatomic, assign) PinClipGifFrameCallback gifCallback;
@property (nonatomic, assign) void *gifContext;
@property (nonatomic, assign) uint8_t *gifScratch;
@property (nonatomic, assign) size_t gifScratchSize;
@property (atomic, copy) NSString *runtimeError;
@end

static uint64_t elapsed_ms(PinClipMacRecorderSession *session) {
    double now = NSProcessInfo.processInfo.systemUptime;
    return (uint64_t)(MAX(0.0, now - session.startMonotonicSec) * 1000.0);
}

@implementation PinClipMacRecorderSession

- (void)dealloc {
    if (self.gifScratch) {
        free(self.gifScratch);
        self.gifScratch = NULL;
        self.gifScratchSize = 0;
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    if (error && !self.stopped) {
        self.runtimeError = error.localizedDescription ?: @"ScreenCaptureKit stream stopped";
    }
}

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type {
    if (self.stopped || self.runtimeError || type != SCStreamOutputTypeScreen) {
        return;
    }
    if (!CMSampleBufferIsValid(sampleBuffer) || !CMSampleBufferDataIsReady(sampleBuffer)) {
        return;
    }

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        if (dict) {
            CFNumberRef statusNum = (CFNumberRef)CFDictionaryGetValue(dict, SCStreamFrameInfoStatus);
            if (statusNum) {
                NSInteger status = 0;
                CFNumberGetValue(statusNum, kCFNumberNSIntegerType, &status);
                if (status != SCFrameStatusComplete && status != SCFrameStatusStarted) {
                    return;
                }
            }
        }
    }

    CVImageBufferRef imageBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!imageBuf) return;

    if (self.isGifMode) {
        if (!self.gifCallback) return;
        if (CVPixelBufferLockBaseAddress(imageBuf, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
            self.runtimeError = @"无法读取 GIF 画面帧";
            return;
        }
        size_t w = CVPixelBufferGetWidth(imageBuf);
        size_t h = CVPixelBufferGetHeight(imageBuf);
        size_t bpr = CVPixelBufferGetBytesPerRow(imageBuf);
        const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddress(imageBuf);
        size_t rowBytes = w * 4;
        size_t needed = rowBytes * h;
        if (base && bpr > rowBytes) {
            if (self.gifScratchSize < needed) {
                uint8_t *buf = (uint8_t *)realloc(self.gifScratch, needed);
                if (buf) {
                    self.gifScratch = buf;
                    self.gifScratchSize = needed;
                }
            }
            if (self.gifScratchSize >= needed) {
                for (size_t row = 0; row < h; row++) {
                    memcpy(self.gifScratch + row * rowBytes, base + row * bpr, rowBytes);
                }
                base = self.gifScratch;
            } else {
                base = NULL;
            }
        }
        uint64_t elapsed = elapsed_ms(self);
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        if (CMTIME_IS_NUMERIC(pts)) {
            if (!CMTIME_IS_NUMERIC(self.firstGifPresentationTime)) {
                self.firstGifPresentationTime = pts;
                self.firstGifElapsedMs = elapsed;
            }
            CMTime delta = CMTimeSubtract(pts, self.firstGifPresentationTime);
            if (CMTIME_IS_NUMERIC(delta)) {
                elapsed = self.firstGifElapsedMs + (uint64_t)(MAX(0.0, CMTimeGetSeconds(delta)) * 1000.0);
            }
        }
        if (base && w > 0 && h > 0 && bpr >= rowBytes
            && self.gifCallback(self.gifContext, base, (uint32_t)w, (uint32_t)h, elapsed)) {
            self.frameCount += 1;
        } else {
            self.runtimeError = @"写入 GIF 画面帧失败";
        }
        CVPixelBufferUnlockBaseAddress(imageBuf, kCVPixelBufferLock_ReadOnly);
        return;
    }

    if (!self.assetWriter || !self.videoInput) {
        return;
    }
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (!CMTIME_IS_NUMERIC(pts)) {
        return;
    }
    if (!self.sessionStarted) {
        if (self.assetWriter.status == AVAssetWriterStatusUnknown) {
            if (![self.assetWriter startWriting]) {
                self.runtimeError = self.assetWriter.error.localizedDescription ?: @"AVAssetWriter startWriting failed";
                return;
            }
            [self.assetWriter startSessionAtSourceTime:pts];
            self.sessionStarted = YES;
        } else {
            return;
        }
    }
    if (self.assetWriter.status == AVAssetWriterStatusWriting && self.videoInput.isReadyForMoreMediaData) {
        if ([self.videoInput appendSampleBuffer:sampleBuffer]) {
            self.frameCount += 1;
        } else {
            self.runtimeError = self.assetWriter.error.localizedDescription ?: @"写入 MP4 画面帧失败";
        }
    } else if (self.assetWriter.status == AVAssetWriterStatusFailed) {
        self.runtimeError = self.assetWriter.error.localizedDescription ?: @"MP4 编码中断";
    }
}

@end

static void *start_session_common(
    double x,
    double y,
    double width,
    double height,
    uint32_t fps,
    uint32_t max_edge,
    BOOL showCursor,
    BOOL isGif,
    const char *output_path,
    PinClipGifFrameCallback gif_cb,
    void *gif_ctx,
    uint32_t *out_pixel_w,
    uint32_t *out_pixel_h,
    char **out_error
) {
    @autoreleasepool {
        __block SCShareableContent *content = nil;
        __block NSError *contentErr = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                                   onScreenWindowsOnly:YES
                                                     completionHandler:^(SCShareableContent *c, NSError *err) {
            content = c;
            contentErr = err;
            dispatch_semaphore_signal(sem);
        }];
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC))) != 0) {
            if (out_error) *out_error = dup_nsstring(@"获取 macOS 屏幕列表超时");
            return NULL;
        }
        if (contentErr || !content || content.displays.count == 0) {
            NSString *msg = contentErr.localizedDescription ?: @"未获得 macOS 屏幕录制权限";
            if (out_error) *out_error = dup_nsstring(msg);
            return NULL;
        }

        CGRect target = CGRectMake(x, y, width, height);
        CGPoint center = CGPointMake(CGRectGetMidX(target), CGRectGetMidY(target));
        SCDisplay *display = content.displays.firstObject;
        for (SCDisplay *cand in content.displays) {
            if (CGRectContainsPoint(cand.frame, center)) {
                display = cand;
                break;
            }
        }

        CGRect displayFrame = display.frame;
        CGRect localRect = CGRectMake(
            target.origin.x - displayFrame.origin.x,
            target.origin.y - displayFrame.origin.y,
            target.size.width,
            target.size.height
        );
        CGRect bounds = CGRectMake(0, 0, displayFrame.size.width, displayFrame.size.height);
        CGRect clamped = CGRectIntersection(localRect, bounds);
        if (CGRectIsNull(clamped) || clamped.size.width < 16 || clamped.size.height < 16) {
            if (out_error) *out_error = dup_nsstring(@"录制区域超出显示器范围");
            return NULL;
        }

        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display.displayID);
        double scale = 1.0;
        if (mode) {
            size_t pw = CGDisplayModeGetPixelWidth(mode);
            if (displayFrame.size.width > 0 && pw > 0) {
                scale = (double)pw / (double)displayFrame.size.width;
            }
            CGDisplayModeRelease(mode);
        }
        if (scale < 1.0) scale = 1.0;

        uint32_t pixelW = ((uint32_t)llround(clamped.size.width * scale)) & ~1u;
        uint32_t pixelH = ((uint32_t)llround(clamped.size.height * scale)) & ~1u;
        if (pixelW < 16) pixelW = 16;
        if (pixelH < 16) pixelH = 16;

        uint32_t cap = 0;
        if (max_edge >= 16) {
            cap = isGif ? (max_edge > 1280 ? 1280 : max_edge) : max_edge;
        } else if (isGif) {
            cap = 1080;
        }
        uint32_t longEdge = pixelW > pixelH ? pixelW : pixelH;
        if (cap > 0 && longEdge > cap) {
            double ratio = (double)cap / (double)longEdge;
            pixelW = ((uint32_t)llround((double)pixelW * ratio)) & ~1u;
            pixelH = ((uint32_t)llround((double)pixelH * ratio)) & ~1u;
            if (pixelW < 16) pixelW = 16;
            if (pixelH < 16) pixelH = 16;
        }

        PinClipMacRecorderSession *session = [[PinClipMacRecorderSession alloc] init];
        session.isGifMode = isGif;
        session.gifCallback = gif_cb;
        session.gifContext = gif_ctx;
        session.startMonotonicSec = NSProcessInfo.processInfo.systemUptime;
        session.firstGifPresentationTime = kCMTimeInvalid;
        session.sampleQueue = dispatch_queue_create("com.pinclip.recorder.samples", DISPATCH_QUEUE_SERIAL);

        if (!isGif) {
            NSString *pathStr = [NSString stringWithUTF8String:output_path];
            NSURL *outURL = [NSURL fileURLWithPath:pathStr];
            [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];

            NSError *writerErr = nil;
            AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:outURL
                                                             fileType:AVFileTypeMPEG4
                                                                error:&writerErr];
            if (!writer || writerErr) {
                if (out_error) *out_error = dup_nsstring(writerErr.localizedDescription ?: @"创建 MP4 写入器失败");
                return NULL;
            }
            NSUInteger bitrate = (NSUInteger)((uint64_t)pixelW * (uint64_t)pixelH * (uint64_t)fps / 4);
            if (bitrate < 1500000) bitrate = 1500000;
            if (bitrate > 14000000) bitrate = 14000000;

            NSDictionary *videoSettings = @{
                AVVideoCodecKey: AVVideoCodecTypeH264,
                AVVideoWidthKey: @(pixelW),
                AVVideoHeightKey: @(pixelH),
                AVVideoCompressionPropertiesKey: @{
                    AVVideoAverageBitRateKey: @(bitrate),
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                }
            };
            AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                           outputSettings:videoSettings];
            input.expectsMediaDataInRealTime = YES;
            if (![writer canAddInput:input]) {
                if (out_error) *out_error = dup_nsstring(@"无法添加视频编码轨道");
                return NULL;
            }
            [writer addInput:input];
            session.assetWriter = writer;
            session.videoInput = input;
        }

        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
        SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
        cfg.sourceRect = clamped;
        cfg.width = pixelW;
        cfg.height = pixelH;
        cfg.scalesToFit = YES;
        cfg.minimumFrameInterval = CMTimeMake(1, (int32_t)fps);
        cfg.pixelFormat = kCVPixelFormatType_32BGRA;
        cfg.showsCursor = showCursor;
        cfg.queueDepth = 4;

        SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:session];
        NSError *addErr = nil;
        if (![stream addStreamOutput:session type:SCStreamOutputTypeScreen sampleHandlerQueue:session.sampleQueue error:&addErr]) {
            if (out_error) *out_error = dup_nsstring(addErr.localizedDescription ?: @"配置录屏输出失败");
            return NULL;
        }

        __block NSError *startErr = nil;
        dispatch_semaphore_t startSem = dispatch_semaphore_create(0);
        [stream startCaptureWithCompletionHandler:^(NSError *err) {
            startErr = err;
            dispatch_semaphore_signal(startSem);
        }];
        BOOL started = dispatch_semaphore_wait(startSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC))) == 0;
        if (!started || startErr) {
            session.stopped = YES;
            [stream stopCaptureWithCompletionHandler:nil];
            // The caller may release the GIF callback context as soon as startup returns.
            dispatch_sync(session.sampleQueue, ^{});
            if (out_error) {
                NSString *message = started ? startErr.localizedDescription : @"启动录屏流超时";
                *out_error = dup_nsstring(message ?: @"启动录屏流失败");
            }
            return NULL;
        }

        session.stream = stream;
        if (out_pixel_w) *out_pixel_w = pixelW;
        if (out_pixel_h) *out_pixel_h = pixelH;
        return (__bridge_retained void *)session;
    }
}

void *pinclip_mac_rec_start_mp4(
    double x,
    double y,
    double width,
    double height,
    uint32_t fps,
    uint32_t max_edge,
    bool show_cursor,
    const char *output_path,
    uint32_t *out_pixel_w,
    uint32_t *out_pixel_h,
    char **out_error
) {
    return start_session_common(x, y, width, height, fps, max_edge, show_cursor ? YES : NO, NO, output_path, NULL, NULL, out_pixel_w, out_pixel_h, out_error);
}

void *pinclip_mac_rec_start_gif(
    double x,
    double y,
    double width,
    double height,
    uint32_t fps,
    uint32_t max_edge,
    bool show_cursor,
    PinClipGifFrameCallback cb,
    void *cb_ctx,
    uint32_t *out_pixel_w,
    uint32_t *out_pixel_h,
    char **out_error
) {
    return start_session_common(x, y, width, height, fps, max_edge, show_cursor ? YES : NO, YES, NULL, cb, cb_ctx, out_pixel_w, out_pixel_h, out_error);
}

uint64_t pinclip_mac_rec_frame_count(void *handle) {
    if (!handle) return 0;
    PinClipMacRecorderSession *session = (__bridge PinClipMacRecorderSession *)handle;
    return session.frameCount;
}

uint64_t pinclip_mac_rec_elapsed_ms(void *handle) {
    if (!handle) return 0;
    return elapsed_ms((__bridge PinClipMacRecorderSession *)handle);
}

char *pinclip_mac_rec_copy_runtime_error(void *handle) {
    if (!handle) return NULL;
    @autoreleasepool {
        PinClipMacRecorderSession *session = (__bridge PinClipMacRecorderSession *)handle;
        NSString *message = session.runtimeError;
        if (!message && session.assetWriter.status == AVAssetWriterStatusFailed) {
            message = session.assetWriter.error.localizedDescription ?: @"MP4 编码中断";
        }
        return dup_nsstring(message);
    }
}

bool pinclip_mac_rec_stop(void *handle, bool cancel, uint64_t *out_frame_count, char **out_error) {
    if (!handle) return true;
    @autoreleasepool {
        PinClipMacRecorderSession *session = (__bridge_transfer PinClipMacRecorderSession *)handle;
        session.stopped = YES;

        if (session.stream) {
            __block NSError *stopError = nil;
            dispatch_semaphore_t stopSem = dispatch_semaphore_create(0);
            [session.stream stopCaptureWithCompletionHandler:^(NSError *err) {
                stopError = err;
                dispatch_semaphore_signal(stopSem);
            }];
            BOOL stopped = dispatch_semaphore_wait(stopSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))) == 0;
            if (!cancel && !session.runtimeError) {
                session.runtimeError = stopped ? stopError.localizedDescription : @"停止录屏流超时";
            }
        }

        // Drain any in-flight sample callback before finalizing writer / freeing callback ctx.
        if (session.sampleQueue) {
            dispatch_sync(session.sampleQueue, ^{});
        }
        if (out_frame_count) *out_frame_count = session.frameCount;

        if (session.isGifMode) {
            if (cancel) return true;
            if (!session.runtimeError && session.frameCount > 0) return true;
            if (out_error) *out_error = dup_nsstring(session.runtimeError ?: @"未捕获到任何画面帧");
            return false;
        }

        if (!session.assetWriter) {
            return true;
        }
        if (session.assetWriter.status == AVAssetWriterStatusFailed) {
            if (!cancel && out_error) {
                *out_error = dup_nsstring(session.assetWriter.error.localizedDescription ?: @"MP4 编码中断");
            }
            return cancel;
        }
        if (cancel || session.runtimeError || session.frameCount == 0) {
            [session.assetWriter cancelWriting];
            if (!cancel && out_error) {
                *out_error = dup_nsstring(session.runtimeError ?: @"未捕获到任何画面帧");
            }
            return cancel ? true : false;
        }

        // The writer finishes its inputs after all sample callbacks have drained.
        dispatch_semaphore_t finSem = dispatch_semaphore_create(0);
        [session.assetWriter finishWritingWithCompletionHandler:^{
            dispatch_semaphore_signal(finSem);
        }];
        if (dispatch_semaphore_wait(finSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))) != 0) {
            if (out_error) *out_error = dup_nsstring(@"封装 MP4 文件超时");
            return false;
        }
        if (session.assetWriter.status != AVAssetWriterStatusCompleted) {
            NSString *msg = session.assetWriter.error.localizedDescription ?: session.runtimeError ?: @"封装 MP4 文件失败";
            if (out_error) *out_error = dup_nsstring(msg);
            return false;
        }
        return true;
    }
}

void pinclip_mac_rec_free_cstr(char *ptr) {
    if (ptr) free(ptr);
}
