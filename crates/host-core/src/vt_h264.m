#import <Accelerate/Accelerate.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

void rd_vt_destroy(VTCompressionSessionRef session) {
    VTCompressionSessionInvalidate(session);
    CFRelease(session);
}

OSStatus rd_vt_create(int32_t width, int32_t height, int32_t fps, int32_t bitrate,
                      int32_t keyframeInterval, bool nv12, VTCompressionSessionRef *result) {
    @autoreleasepool {
        NSMutableDictionary *spec = [NSMutableDictionary dictionary];
        spec[(__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = @YES;
        if (@available(macOS 11.3, *)) {
            spec[(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = @YES;
        }
        NSDictionary *attributes = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(nv12 ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA),
            (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        VTCompressionSessionRef session = NULL;
        OSStatus status = VTCompressionSessionCreate(NULL, width, height, kCMVideoCodecType_H264,
            (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)attributes,
            NULL, NULL, NULL, &session);
        if (status) return status;
        NSDictionary *properties = @{
            (__bridge NSString *)kVTCompressionPropertyKey_RealTime: @YES,
            (__bridge NSString *)kVTCompressionPropertyKey_AllowTemporalCompression: @YES,
            (__bridge NSString *)kVTCompressionPropertyKey_AllowFrameReordering: @NO,
            (__bridge NSString *)kVTCompressionPropertyKey_ProfileLevel: (__bridge NSString *)kVTProfileLevel_H264_Main_AutoLevel,
            (__bridge NSString *)kVTCompressionPropertyKey_AverageBitRate: @(bitrate),
            (__bridge NSString *)kVTCompressionPropertyKey_ExpectedFrameRate: @(fps),
            (__bridge NSString *)kVTCompressionPropertyKey_MaxKeyFrameInterval: @(keyframeInterval)
        };
        status = VTSessionSetProperties(session, (__bridge CFDictionaryRef)properties);
        if (!status) {
            if (@available(macOS 11.0, *)) {
                VTSessionSetProperty(session, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                    kCFBooleanTrue);
            }
            VTSessionSetProperty(session, kVTCompressionPropertyKey_DataRateLimits,
                (__bridge CFArrayRef)@[@(bitrate * 5 / 32), @1]);
        }
        if (!status) status = VTCompressionSessionPrepareToEncodeFrames(session);
        if (status) {
            rd_vt_destroy(session);
            return status;
        }
        *result = session;
        return noErr;
    }
}

static OSStatus copyPixels(CVPixelBufferRef buffer, const uint8_t *rgba,
                           uint32_t width, uint32_t height, bool bgra) {
    CVReturn status = CVPixelBufferLockBaseAddress(buffer, 0);
    if (status) return status;
    vImage_Buffer source = {(void *)rgba, height, width, (size_t)width * 4};
    vImage_Buffer dest = {CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetHeight(buffer),
                          CVPixelBufferGetWidth(buffer), CVPixelBufferGetBytesPerRow(buffer)};
    if (width != dest.width || height != dest.height) {
        status = vImageScale_ARGB8888(&source, &dest, NULL, kvImageNoFlags);
        source = dest;
    }
    if (!status && !bgra) {
        const uint8_t order[] = {2, 1, 0, 3};
        status = vImagePermuteChannels_ARGB8888(&source, &dest, order, kvImageNoFlags);
    } else if (!status && source.data != dest.data) {
        status = vImageCopyBuffer(&source, &dest, 4, kvImageNoFlags);
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return status;
}

static NSData *annexB(CMSampleBufferRef sample, bool *keyframe) {
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    if (!format || !block) return nil;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    *keyframe = !attachments || !CFArrayGetCount(attachments) ||
        !CFDictionaryContainsKey(CFArrayGetValueAtIndex(attachments, 0), kCMSampleAttachmentKey_NotSync);
    const uint8_t prefix[] = {0, 0, 0, 1};
    size_t size = CMBlockBufferGetDataLength(block);
    if (!size) return nil;
    NSMutableData *bytes = [NSMutableData dataWithCapacity:size + 128];
    if (*keyframe) {
        size_t count = 0;
        int lengthSize = 0;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, NULL, NULL,
                &count, &lengthSize) || lengthSize != 4 || count < 2) return nil;
        for (size_t index = 0; index < count; index++) {
            const uint8_t *parameter = NULL;
            size_t length = 0;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, index, &parameter,
                    &length, NULL, NULL)) return nil;
            [bytes appendBytes:prefix length:4];
            [bytes appendBytes:parameter length:length];
        }
    }
    size_t offset = bytes.length;
    [bytes increaseLengthBy:size];
    uint8_t *payload = (uint8_t *)bytes.mutableBytes + offset;
    if (CMBlockBufferCopyDataBytes(block, 0, size, payload)) return nil;
    for (size_t pos = 0; pos < size;) {
        if (size - pos < 4) return nil;
        uint32_t length = 0;
        memcpy(&length, payload + pos, 4);
        length = CFSwapInt32BigToHost(length);
        if (!length || length > size - pos - 4) return nil;
        memcpy(payload + pos, prefix, 4);
        pos += 4 + (size_t)length;
    }
    return bytes;
}

OSStatus rd_vt_encode(VTCompressionSessionRef session, CVPixelBufferRef surface, const uint8_t *pixels,
                      uint32_t width, uint32_t height, bool bgra, int64_t frame,
                      int32_t fps, bool force, bool *keyframe, void **result) {
    @autoreleasepool {
        CVPixelBufferRef buffer = surface;
        OSStatus status = noErr;
        if (surface) {
            if (CVPixelBufferGetWidth(surface) != width || CVPixelBufferGetHeight(surface) != height ||
                CVPixelBufferGetPixelFormatType(surface) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
                return kVTParameterErr;
            }
        } else {
            CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(session);
            if (!pool) return kVTAllocationFailedErr;
            status = CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &buffer);
            if (status) return status;
            status = copyPixels(buffer, pixels, width, height, bgra);
        }
        __block id output = nil;
        __block OSStatus callbackStatus = noErr;
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        if (!status) {
            NSDictionary *options = force ? @{
                (__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES
            } : nil;
            status = VTCompressionSessionEncodeFrameWithOutputHandler(session, buffer,
                CMTimeMake(frame, fps), CMTimeMake(1, fps), (__bridge CFDictionaryRef)options, NULL,
                ^(OSStatus error, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
                    callbackStatus = error;
                    if (!error && !(flags & kVTEncodeInfo_FrameDropped)) output = (__bridge id)sample;
                    dispatch_semaphore_signal(ready);
                });
        }
        if (!surface) CVPixelBufferRelease(buffer);
        if (status) return status;
        if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) {
            return kVTVideoEncoderMalfunctionErr;
        }
        if (callbackStatus) return callbackStatus;
        if (!output) return kVTVideoEncoderMalfunctionErr;
        NSData *data = annexB((__bridge CMSampleBufferRef)output, keyframe);
        if (!data) return kVTVideoEncoderMalfunctionErr;
        *result = (__bridge_retained void *)data;
        return noErr;
    }
}
