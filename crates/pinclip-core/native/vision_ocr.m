#import <Foundation/Foundation.h>
#import <Vision/Vision.h>
#import <ImageIO/ImageIO.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>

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
