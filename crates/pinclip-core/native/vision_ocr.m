#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <Vision/Vision.h>
#import <ImageIO/ImageIO.h>
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>

API_AVAILABLE(macos(10.15))
static NSArray<NSDictionary *> *recognized_text_spans(VNRecognizedText *candidate) {
    NSMutableArray<NSDictionary *> *spans = [NSMutableArray array];
    NSString *text = candidate.string;
    NSUInteger byteOffset = 0;
    for (NSUInteger i = 0; i < text.length;) {
        NSRange range = [text rangeOfComposedCharacterSequenceAtIndex:i];
        NSString *unit = [text substringWithRange:range];
        NSUInteger start = byteOffset;
        byteOffset += [unit lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        i = NSMaxRange(range);
        if ([unit stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length == 0) {
            continue;
        }
        VNRectangleObservation *observation = [candidate boundingBoxForRange:range error:NULL];
        if (!observation || CGRectIsEmpty(observation.boundingBox)) {
            continue;
        }
        CGRect box = observation.boundingBox;
        NSNumber *x = @(CGRectGetMinX(box));
        NSNumber *y = @(1.0 - CGRectGetMaxY(box));
        NSNumber *width = @(CGRectGetWidth(box));
        NSNumber *height = @(CGRectGetHeight(box));
        NSDictionary *previous = spans.lastObject;
        // Accurate Vision OCR may return the same word rectangle for several characters.
        if ([previous[@"end"] unsignedIntegerValue] == start &&
            [previous[@"x"] isEqual:x] && [previous[@"y"] isEqual:y] &&
            [previous[@"width"] isEqual:width] && [previous[@"height"] isEqual:height]) {
            start = [previous[@"start"] unsignedIntegerValue];
            [spans removeLastObject];
        }
        [spans addObject:@{
            @"start": @(start), @"end": @(byteOffset),
            @"x": x, @"y": y, @"width": width, @"height": height,
        }];
    }
    return spans;
}

static char *recognize_vision_text(CGImageRef cgImage, char **out_error) {
    @autoreleasepool {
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
                        if (!candidate || candidate.string.length == 0 || candidate.confidence < 0.25f) {
                            continue;
                        }
                        CGRect box = obs.boundingBox;
                        double x = box.origin.x;
                        double y = 1.0 - box.origin.y - box.size.height;
                        double w = box.size.width;
                        double h = box.size.height;

                        [results addObject:@{
                            @"text": candidate.string,
                            @"spans": recognized_text_spans(candidate),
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
                request.revision = VNRecognizeTextRequestRevision3;
                request.automaticallyDetectsLanguage = YES;
            } else {
                request.recognitionLanguages = @[@"zh-Hans", @"en-US", @"ja-JP", @"ko-KR"];
            }

            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
                initWithCGImage:cgImage
                        options:@{}];
            NSError *performError = nil;
            BOOL ok = [handler performRequests:@[request] error:&performError];

            if (!ok || performError || requestError) {
                NSError *err = performError ?: requestError;
                const char *msg = err ? err.localizedDescription.UTF8String : "Vision OCR failed";
                if (out_error) *out_error = strdup(msg ?: "Vision OCR failed");
                return NULL;
            }
        } else {
            if (out_error) *out_error = strdup("Apple Vision OCR requires macOS 10.15 or newer");
            return NULL;
        }

        [results sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double ay = [a[@"y"] doubleValue];
            double by = [b[@"y"] doubleValue];
            if (ay < by) return NSOrderedAscending;
            if (ay > by) return NSOrderedDescending;
            double ax = [a[@"x"] doubleValue];
            double bx = [b[@"x"] doubleValue];
            if (ax < bx) return NSOrderedAscending;
            if (ax > bx) return NSOrderedDescending;
            return NSOrderedSame;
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

// Recognizes text blocks with normalized top-left bounding boxes from PNG/JPEG bytes.
// Returns a newly allocated UTF-8 JSON string (caller must free with pinclip_core_free_cstr),
// or NULL on failure (writing an error description to *out_error if non-NULL).
char *pinclip_core_vision_ocr_png(const unsigned char *data, size_t len, bool keep_resolution, char **out_error) {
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

        CGImageRef cgImage = NULL;
        CFDictionaryRef props = keep_resolution ? NULL : CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
        NSInteger maxDim = 0;
        if (props) {
            NSNumber *pw = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
            NSNumber *ph = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
            maxDim = MAX(pw.integerValue, ph.integerValue);
            CFRelease(props);
        }
        // Cap ultra-high-res captures (>2400px) during decode to speed up Vision OCR 2-4x
        // without degrading normalized [0,1] text boxes or legibility.
        if (maxDim > 2400) {
            NSDictionary *thumbOpts = @{
                (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                (__bridge id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @2400,
            };
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)thumbOpts);
        }
        if (!cgImage) {
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        }
        CFRelease(source);
        if (!cgImage) {
            if (out_error) *out_error = strdup("Failed to create CGImage");
            return NULL;
        }

        char *result = recognize_vision_text(cgImage, out_error);
        CGImageRelease(cgImage);
        return result;
    }
}

void pinclip_core_free_cstr(char *ptr) {
    if (ptr) {
        free(ptr);
    }
}

// Detects QR codes and common barcodes from PNG/JPEG bytes using Apple Vision.
// Returns a newly allocated UTF-8 JSON array of unique non-empty payload strings
// (caller must free with pinclip_core_free_cstr), or NULL on failure.
char *pinclip_core_vision_qr_png(const unsigned char *data, size_t len, char **out_error) {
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

        NSMutableArray<NSString *> *payloads = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        __block NSError *requestError = nil;

        if (@available(macOS 10.15, *)) {
            VNDetectBarcodesRequest *request = [[VNDetectBarcodesRequest alloc]
                initWithCompletionHandler:^(VNRequest *req, NSError *err) {
                    if (err) {
                        requestError = err;
                        return;
                    }
                    for (VNBarcodeObservation *obs in req.results) {
                        NSString *str = obs.payloadStringValue;
                        if (!str || str.length == 0) {
                            continue;
                        }
                        if (![seen containsObject:str]) {
                            [seen addObject:str];
                            [payloads addObject:str];
                        }
                    }
                }];

            request.symbologies = @[
                VNBarcodeSymbologyQR,
                VNBarcodeSymbologyAztec,
                VNBarcodeSymbologyDataMatrix,
                VNBarcodeSymbologyPDF417,
                VNBarcodeSymbologyCode128,
                VNBarcodeSymbologyEAN13,
            ];

            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
                initWithCGImage:cgImage
                        options:@{}];
            NSError *performError = nil;
            BOOL ok = [handler performRequests:@[request] error:&performError];
            CGImageRelease(cgImage);

            if (!ok || performError || requestError) {
                NSError *err = performError ?: requestError;
                const char *msg = err ? err.localizedDescription.UTF8String : "Vision barcode detection failed";
                if (out_error) *out_error = strdup(msg ?: "Vision barcode detection failed");
                return NULL;
            }
        } else {
            CGImageRelease(cgImage);
            if (out_error) *out_error = strdup("Apple Vision barcode detection requires macOS 10.15 or newer");
            return NULL;
        }

        NSError *jsonError = nil;
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payloads options:0 error:&jsonError];
        if (!jsonData || jsonError) {
            if (out_error) *out_error = strdup("Failed to serialize QR results");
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

char *pinclip_core_system_locale(void) {
    @autoreleasepool {
        NSString *lang = [[NSLocale preferredLanguages] firstObject];
        if (!lang || lang.length == 0) {
            return NULL;
        }
        const char *utf8 = lang.UTF8String;
        return utf8 ? strdup(utf8) : NULL;
    }
}

static char *recognize_vision_faces(CGImageRef cgImage, char **out_error) {
    @autoreleasepool {
        NSMutableArray<NSDictionary *> *faces = [NSMutableArray array];
        __block NSError *requestError = nil;

        if (@available(macOS 10.13, *)) {
            VNDetectFaceRectanglesRequest *request = [[VNDetectFaceRectanglesRequest alloc]
                initWithCompletionHandler:^(VNRequest *req, NSError *err) {
                    if (err) {
                        requestError = err;
                        return;
                    }
                    for (VNFaceObservation *obs in req.results) {
                        CGRect box = obs.boundingBox;
                        double w = box.size.width;
                        double h = box.size.height;
                        if (w < 0.012 || h < 0.012) {
                            continue;
                        }
                        double x = box.origin.x;
                        double y = 1.0 - box.origin.y - h;
                        // Slightly pad around face to cover forehead/hair and chin cleanly.
                        double padX = w * 0.14;
                        double padTop = h * 0.24;
                        double padBottom = h * 0.14;
                        double nx = MAX(0.0, x - padX);
                        double ny = MAX(0.0, y - padTop);
                        double nr = MIN(1.0, x + w + padX);
                        double nb = MIN(1.0, y + h + padBottom);
                        if (nr > nx && nb > ny) {
                            [faces addObject:@{
                                @"x": @(nx),
                                @"y": @(ny),
                                @"width": @(nr - nx),
                                @"height": @(nb - ny),
                            }];
                        }
                    }
                }];

            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
                initWithCGImage:cgImage
                        options:@{}];
            NSError *performError = nil;
            BOOL ok = [handler performRequests:@[request] error:&performError];

            if (!ok || performError || requestError) {
                NSError *err = performError ?: requestError;
                const char *msg = err ? err.localizedDescription.UTF8String : "Vision face detection failed";
                if (out_error) *out_error = strdup(msg ?: "Vision face detection failed");
                return NULL;
            }
        } else {
            if (out_error) *out_error = strdup("Apple Vision face detection requires macOS 10.13 or newer");
            return NULL;
        }

        NSError *jsonError = nil;
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:faces options:0 error:&jsonError];
        if (!jsonData || jsonError) {
            if (out_error) *out_error = strdup("Failed to serialize face results");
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

// BGRA is packed, top-down and borrowed for the duration of the Vision call.
static CGImageRef vision_image_from_bgra(
    const unsigned char *data, size_t len, size_t width, size_t height, size_t max_edge
) {
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, data, len, NULL);
    if (!provider) return NULL;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bitmapInfo = kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst;
    CGImageRef image = CGImageCreate(width, height, 8, 32, width * 4, colorSpace, bitmapInfo,
                                     provider, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);

    size_t longEdge = MAX(width, height);
    if (image && longEdge > max_edge) {
        size_t resizedWidth = MAX(1, width * max_edge / longEdge);
        size_t resizedHeight = MAX(1, height * max_edge / longEdge);
        CGContextRef context = CGBitmapContextCreate(NULL, resizedWidth, resizedHeight, 8, 0,
                                                     colorSpace, bitmapInfo);
        if (context) {
            CGContextSetInterpolationQuality(context, kCGInterpolationMedium);
            CGContextDrawImage(context, CGRectMake(0, 0, resizedWidth, resizedHeight), image);
            CGImageRef resized = CGBitmapContextCreateImage(context);
            CGContextRelease(context);
            if (resized) {
                CGImageRelease(image);
                image = resized;
            }
        }
    }
    CGColorSpaceRelease(colorSpace);
    return image;
}

char *pinclip_core_vision_ocr_bgra(
    const unsigned char *data, size_t len, size_t width, size_t height, char **out_error
) {
    @autoreleasepool {
        CGImageRef image = vision_image_from_bgra(data, len, width, height, 2400);
        if (!image) {
            if (out_error) *out_error = strdup("Failed to create Vision OCR image");
            return NULL;
        }
        char *result = recognize_vision_text(image, out_error);
        CGImageRelease(image);
        return result;
    }
}

char *pinclip_core_vision_faces_bgra(
    const unsigned char *data, size_t len, size_t width, size_t height, char **out_error
) {
    @autoreleasepool {
        CGImageRef image = vision_image_from_bgra(data, len, width, height, 1600);
        if (!image) {
            if (out_error) *out_error = strdup("Failed to create Vision face image");
            return NULL;
        }
        char *result = recognize_vision_faces(image, out_error);
        CGImageRelease(image);
        return result;
    }
}

char *pinclip_core_read_clipboard_files(void) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        NSDictionary *options = @{ NSPasteboardURLReadingFileURLsOnlyKey: @YES };
        NSArray *urls = [pb readObjectsForClasses:@[[NSURL class]] options:options];
        NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:MIN(urls.count, 64)];
        NSUInteger expectedCount = MIN(urls.count, 64);
        for (id obj in urls) {
            if (![obj isKindOfClass:[NSURL class]]) continue;
            NSURL *url = (NSURL *)obj;
            if (!url.isFileURL) continue;
            NSString *path = url.isFileReferenceURL ? url.filePathURL.path : url.path;
            if (!path.isAbsolutePath) continue;
            [paths addObject:path];
            if (paths.count >= 64) break;
        }

        // A protected Finder reference may not resolve, but Finder can also supply the original paths.
        id legacy = [pb propertyListForType:@"NSFilenamesPboardType"];
        if ([legacy isKindOfClass:[NSArray class]]) {
            NSArray *entries = (NSArray *)legacy;
            NSUInteger legacyCount = MIN(entries.count, 64);
            if (legacyCount > paths.count && legacyCount >= expectedCount) {
                NSMutableArray<NSString *> *legacyPaths = [NSMutableArray arrayWithCapacity:legacyCount];
                for (NSUInteger i = 0; i < legacyCount; i++) {
                    id path = entries[i];
                    if (![path isKindOfClass:[NSString class]] || ![(NSString *)path isAbsolutePath]) break;
                    [legacyPaths addObject:path];
                }
                if (legacyPaths.count == legacyCount) paths = legacyPaths;
            }
        }
        if (paths.count < expectedCount) return NULL;
        if (paths.count == 0) {
            return NULL;
        }
        NSString *joined = [paths componentsJoinedByString:@"\n"];
        const char *utf8 = [joined UTF8String];
        return utf8 ? strdup(utf8) : NULL;
    }
}

int pinclip_core_write_clipboard_files(const char *paths_utf8, int64_t *change_count) {
    if (!paths_utf8 || paths_utf8[0] == '\0' || !change_count) {
        return 0;
    }
    @autoreleasepool {
        NSString *raw = [NSString stringWithUTF8String:paths_utf8];
        if (!raw || raw.length == 0) {
            return 0;
        }
        NSArray<NSString *> *lines = [raw componentsSeparatedByString:@"\n"];
        NSMutableArray<NSPasteboardItem *> *items = [NSMutableArray arrayWithCapacity:lines.count];
        NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:lines.count];
        NSFileManager *fileManager = [NSFileManager defaultManager];
        for (NSString *line in lines) {
            if (line.length == 0) continue;
            if (!line.isAbsolutePath) return -1;
            NSError *error = nil;
            if (![fileManager attributesOfItemAtPath:line error:&error]) {
                for (NSError *failure = error; failure; failure = failure.userInfo[NSUnderlyingErrorKey]) {
                    if (([failure.domain isEqualToString:NSCocoaErrorDomain] && failure.code == NSFileReadNoPermissionError)
                        || ([failure.domain isEqualToString:NSPOSIXErrorDomain] && (failure.code == EACCES || failure.code == EPERM))) {
                        return -2;
                    }
                }
                return -1;
            }
            NSURL *url = [NSURL fileURLWithPath:line];
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            if (![item setString:url.absoluteString forType:NSPasteboardTypeFileURL]) return 0;

            // Finder's file operation flavor points to a stable file reference.
            NSURL *reference = url.fileReferenceURL;
            if (reference) {
                [item setString:reference.absoluteString forType:@"com.apple.finder.node"];
            }
            [items addObject:item];
            [paths addObject:line];
        }
        if (items.count == 0) return 0;
        // Expose the full selection as a filename list for file receivers using the legacy flavor.
        if (![items.firstObject setPropertyList:paths forType:@"NSFilenamesPboardType"]) return 0;

        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        if (![pb writeObjects:items]) return 0;
        *change_count = pb.changeCount;
        return 1;
    }
}
