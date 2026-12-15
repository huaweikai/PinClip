#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Vision/Vision.h>
#import <ImageIO/ImageIO.h>
#include <stdlib.h>
#include <string.h>

// Recognizes text blocks with normalized top-left bounding boxes from PNG/JPEG bytes.
// Returns a newly allocated UTF-8 JSON string (caller must free with pinclip_free_string),
// or NULL on failure (writing an error description to *out_error if non-NULL).
char *pinclip_vision_ocr_png(const unsigned char *data, size_t len, char **out_error) {
    @autoreleasepool {
        if (data == NULL || len == 0) {
            if (out_error) *out_error = strdup("Empty image data");
            return NULL;
        }

        NSData *nsData = [NSData dataWithBytesNoCopy:(void *)data length:len freeWhenDone:NO];
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)nsData, NULL);
        if (!source) {
            if (out_error) *out_error = strdup("Failed to decode image source");
            return NULL;
        }

        CGImageRef cgImage = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        CFRelease(source);
        if (!cgImage) {
            if (out_error) *out_error = strdup("Failed to create CGImage");
            return NULL;
        }

        NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
        __block NSError *requestError = nil;

        if (@available(macOS 10.15, *)) {
            VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc]
                initWithCompletionHandler:^(VNRequest *req, NSError *err) {
                    if (err) {
                        requestError = err;
                        return;
                    }
                    for (VNRecognizedTextObservation *obs in req.results) {
                        VNRecognizedText *candidate = [[obs topCandidates:1] firstObject];
                        if (!candidate || candidate.string.length == 0) {
                            continue;
                        }
                        // Vision uses bottom-left normalized coordinates; convert to top-left.
                        CGRect box = obs.boundingBox;
                        double x = box.origin.x;
                        double y = 1.0 - box.origin.y - box.size.height;
                        double w = box.size.width;
                        double h = box.size.height;

                        [results addObject:@{
                            @"text": candidate.string,
                            @"x": @(x),
                            @"y": @(y),
                            @"width": @(w),
                            @"height": @(h),
                        }];
                    }
                }];

            request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
            request.usesLanguageCorrection = YES;
            if (@available(macOS 13.0, *)) {
                request.automaticallyDetectsLanguage = YES;
            }
            request.recognitionLanguages = @[@"zh-Hans", @"zh-Hant", @"en-US", @"ja-JP", @"ko-KR"];

            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
                initWithCGImage:cgImage
                        options:@{}];
            NSError *performError = nil;
            BOOL ok = [handler performRequests:@[request] error:&performError];
            CGImageRelease(cgImage);

            if (!ok || performError || requestError) {
                NSError *err = performError ?: requestError;
                const char *msg = err ? err.localizedDescription.UTF8String : "Vision OCR failed";
                if (out_error) *out_error = strdup(msg ?: "Vision OCR failed");
                return NULL;
            }
        } else {
            CGImageRelease(cgImage);
            if (out_error) *out_error = strdup("Apple Vision OCR requires macOS 10.15 or newer");
            return NULL;
        }

        // Sort reading order: top-to-bottom, then left-to-right within similar lines.
        [results sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double ay = [a[@"y"] doubleValue];
            double by = [b[@"y"] doubleValue];
            double ah = [a[@"height"] doubleValue];
            double bh = [b[@"height"] doubleValue];
            double lineTol = fmax(ah, bh) * 0.5;
            if (fabs(ay - by) > lineTol) {
                return ay < by ? NSOrderedAscending : NSOrderedDescending;
            }
            double ax = [a[@"x"] doubleValue];
            double bx = [b[@"x"] doubleValue];
            return ax < bx ? NSOrderedAscending : (ax > bx ? NSOrderedDescending : NSOrderedSame);
        }];

        NSError *jsonError = nil;
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:results options:0 error:&jsonError];
        if (!jsonData || jsonError) {
            if (out_error) *out_error = strdup("Failed to serialize OCR results");
            return NULL;
        }

        char *out = (char *)malloc(jsonData.length + 1);
        if (!out) {
            if (out_error) *out_error = strdup("Out of memory");
            return NULL;
        }
        memcpy(out, jsonData.bytes, jsonData.length);
        out[jsonData.length] = '\0';
        return out;
    }
}

void pinclip_free_string(char *ptr) {
    if (ptr) {
        free(ptr);
    }
}

char *pinclip_system_locale(void) {
    @autoreleasepool {
        NSString *lang = [[NSLocale preferredLanguages] firstObject];
        if (!lang || lang.length == 0) {
            return NULL;
        }
        const char *utf8 = lang.UTF8String;
        return utf8 ? strdup(utf8) : NULL;
    }
}

void pinclip_configure_unified_titlebar(void *ns_window_ptr) {
    @autoreleasepool {
        if (!ns_window_ptr) return;
        NSWindow *win = (__bridge NSWindow *)ns_window_ptr;
        win.titleVisibility = NSWindowTitleHidden;
        win.titlebarAppearsTransparent = YES;
        NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"PinClipUnifiedToolbar"];
        win.toolbar = toolbar;
        if (@available(macOS 11.0, *)) {
            win.toolbarStyle = NSWindowToolbarStyleUnifiedCompact;
        }
    }
}

void pinclip_configure_rounded_frameless_window(void *ns_window_ptr, double radius) {
    @autoreleasepool {
        if (!ns_window_ptr) return;
        NSWindow *win = (__bridge NSWindow *)ns_window_ptr;
        win.opaque = NO;
        win.backgroundColor = [NSColor clearColor];
        win.hasShadow = YES;
        NSView *content = win.contentView;
        if (content) {
            content.wantsLayer = YES;
            content.layer.cornerRadius = (CGFloat)radius;
            content.layer.masksToBounds = YES;
        }
        [win invalidateShadow];
    }
}
