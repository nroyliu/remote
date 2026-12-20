#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

API_AVAILABLE(macos(12.3))
@interface RDDisplayOutput : NSObject <SCStreamOutput, SCStreamDelegate> {
    NSCondition *_condition;
    id _latest;
    BOOL _fresh;
    BOOL _stopped;
}
@property(nonatomic, strong) SCStream *stream;
- (int)nextFrame:(CVPixelBufferRef *)result timeout:(uint32_t)timeout repeat:(bool)repeat;
@end

@implementation RDDisplayOutput
- (instancetype)init {
    self = [super init];
    if (self) _condition = [NSCondition new];
    return self;
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    [_condition lock];
    _stopped = YES;
    [_condition signal];
    [_condition unlock];
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample
        ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) return;
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
    NSNumber *status = [attachments.firstObject objectForKey:SCStreamFrameInfoStatus];
    if (status && status.integerValue != SCFrameStatusComplete &&
        status.integerValue != SCFrameStatusStarted) return;
    CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
    if (!buffer || CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) return;
    [_condition lock];
    _latest = (__bridge id)buffer;
    _fresh = YES;
    [_condition signal];
    [_condition unlock];
}

- (int)nextFrame:(CVPixelBufferRef *)result timeout:(uint32_t)timeout repeat:(bool)repeat {
    [_condition lock];
    if (!_fresh && !_stopped && !(repeat && _latest)) {
        [_condition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:timeout / 1000.0]];
    }
    int status = 0;
    if (_stopped) {
        status = -1;
    } else if (_fresh || (repeat && _latest)) {
        *result = CVPixelBufferRetain((__bridge CVPixelBufferRef)_latest);
        _fresh = NO;
        status = 1;
    }
    [_condition unlock];
    return status;
}
@end

void *rd_sck_start(uint32_t displayID, uint32_t width, uint32_t height, int32_t fps, bool captureCursor) {
    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            dispatch_semaphore_t ready = dispatch_semaphore_create(0);
            __block SCDisplay *target = nil;
            [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
                completionHandler:^(SCShareableContent *content, NSError *error) {
                    if (error) {
                        dispatch_semaphore_signal(ready);
                        return;
                    }
                    for (SCDisplay *display in content.displays) {
                        if (display.displayID == displayID) {
                            target = display;
                            break;
                        }
                    }
                    dispatch_semaphore_signal(ready);
                }];
            if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) || !target) return NULL;
            SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
            SCStreamConfiguration *config = [SCStreamConfiguration new];
            config.width = width;
            config.height = height;
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
            config.minimumFrameInterval = CMTimeMake(1, fps);
            config.showsCursor = captureCursor;
            config.queueDepth = 5;
            RDDisplayOutput *output = [RDDisplayOutput new];
            SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:output];
            dispatch_queue_t queue = dispatch_queue_create("RemoteDesk.NV12", DISPATCH_QUEUE_SERIAL);
            if (![stream addStreamOutput:output type:SCStreamOutputTypeScreen sampleHandlerQueue:queue error:nil]) return NULL;
            output.stream = stream;
            [stream startCaptureWithCompletionHandler:^(NSError *error) {
                if (error) [output stream:stream didStopWithError:error];
            }];
            return (__bridge_retained void *)output;
        }
    }
    return NULL;
}

int rd_sck_next(void *handle, uint32_t timeout, bool repeat, CVPixelBufferRef *result) {
    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            return [(__bridge RDDisplayOutput *)handle nextFrame:result timeout:timeout repeat:repeat];
        }
    }
    return -1;
}

void rd_sck_destroy(void *handle) {
    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            RDDisplayOutput *output = (__bridge_transfer RDDisplayOutput *)handle;
            [output.stream stopCaptureWithCompletionHandler:nil];
            output.stream = nil;
        }
    }
}
