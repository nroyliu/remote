#import <AppKit/AppKit.h>

@interface RDWindowEntry : NSObject
@property(nonatomic, strong) NSRunningApplication *app;
@property(nonatomic, copy) NSString *title;
@end

@implementation RDWindowEntry
@end

@interface RDWindowList : NSObject
@property(nonatomic) uint32_t nextID;
@property(nonatomic, strong) NSDictionary<NSNumber *, RDWindowEntry *> *windows;
@end

@implementation RDWindowList
@end

static void onMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block();
    else dispatch_sync(dispatch_get_main_queue(), block);
}

static NSBitmapImageRep *trimIcon(NSBitmapImageRep *bitmap) {
    if (!bitmap) return nil;
    NSInteger size = bitmap.pixelsWide;
    NSInteger margin = size / 6;
    for (NSInteger row = 0; row < size && margin > 0; row++) {
        const unsigned char *pixels = bitmap.bitmapData + row * bitmap.bytesPerRow;
        for (NSInteger column = 0; column < size; column++) {
            if (pixels[column * 4 + 3] < 80) continue;
            NSInteger edge = MIN(MIN(column, row), MIN(size - 1 - column, size - 1 - row));
            margin = MIN(margin, edge);
        }
    }
    margin -= 2;
    if (margin <= 0) return bitmap;
    CGRect rect = CGRectInset(CGRectMake(0, 0, size, size), margin, margin);
    CGImageRef cropped = CGImageCreateWithImageInRect(bitmap.CGImage, rect);
    if (!cropped) return bitmap;
    NSBitmapImageRep *result = [[NSBitmapImageRep alloc] initWithCGImage:cropped];
    CGImageRelease(cropped);
    return result ?: bitmap;
}

static NSString *applicationIcon(NSRunningApplication *app) {
    __block NSBitmapImageRep *bitmap;
    onMain(^{
        NSImage *icon = app.processIdentifier == NSProcessInfo.processInfo.processIdentifier
            ? NSApp.applicationIconImage
            : app.icon;
        if (!icon) icon = app.icon;
        if (!icon) return;
        bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:128 pixelsHigh:128
            bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
            bytesPerRow:0 bitsPerPixel:0];
        if (!bitmap) return;
        NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
        if (!context) {
            bitmap = nil;
            return;
        }
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = context;
        context.imageInterpolation = NSImageInterpolationHigh;
        [icon drawInRect:NSMakeRect(0, 0, 128, 128) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
        [NSGraphicsContext restoreGraphicsState];
    });
    NSData *png = [trimIcon(bitmap) representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return [png base64EncodedStringWithOptions:0];
}

static BOOL waitForHidden(NSRunningApplication *app, BOOL hidden) {
    for (int attempt = 0; attempt < 20; attempt++) {
        __block BOOL current = NO;
        __block BOOL terminated = NO;
        onMain(^{
            current = app.hidden;
            terminated = app.terminated;
        });
        if (terminated) return NO;
        if (current == hidden) return YES;
        [NSThread sleepForTimeInterval:0.02];
    }
    __block BOOL current = NO;
    onMain(^{ current = app.hidden; });
    return current == hidden;
}

static BOOL setHidden(NSRunningApplication *app, BOOL hidden) {
    onMain(^{
        if (hidden) [app hide];
        else [app unhide];
    });
    return waitForHidden(app, hidden);
}

static BOOL activateApplication(NSRunningApplication *app) {
    onMain(^{ [app activateWithOptions:0]; });
    for (int attempt = 0; attempt < 20; attempt++) {
        __block BOOL active = NO;
        __block BOOL terminated = NO;
        onMain(^{
            active = app.active;
            terminated = app.terminated;
        });
        if (terminated) return NO;
        if (active) return YES;
        [NSThread sleepForTimeInterval:0.02];
    }
    __block BOOL active = NO;
    onMain(^{ active = app.active; });
    return active;
}

void *rd_taskbar_create(void) {
    return (__bridge_retained void *)[RDWindowList new];
}

void rd_taskbar_clear(void *handle) {
    RDWindowList *bar = (__bridge RDWindowList *)handle;
    bar.windows = nil;
}

void *rd_taskbar_refresh(void *handle) {
    @autoreleasepool {
        RDWindowList *bar = (__bridge RDWindowList *)handle;
        NSMutableDictionary *next = [NSMutableDictionary dictionary];
        NSMutableArray *rows = [NSMutableArray array];
        __block NSArray<NSRunningApplication *> *apps;
        onMain(^{ apps = NSWorkspace.sharedWorkspace.runningApplications; });
        for (NSRunningApplication *app in apps) {
            if (rows.count >= 128) break;
            __block BOOL include = NO;
            __block BOOL hidden = NO;
            __block BOOL active = NO;
            __block NSString *title;
            onMain(^{
                // Never expose RemoteDesk itself. Hiding the host client from
                // its own remote dock makes its local window appear frozen.
                include = app.processIdentifier != NSProcessInfo.processInfo.processIdentifier && app.activationPolicy == NSApplicationActivationPolicyRegular && !app.terminated;
                hidden = app.hidden;
                active = app.active && !hidden;
                title = [app.localizedName copy] ?: @"应用";
            });
            if (!include) continue;

            NSNumber *identifier = nil;
            for (NSNumber *key in bar.windows) {
                RDWindowEntry *old = bar.windows[key];
                if (old.app.processIdentifier == app.processIdentifier) {
                    identifier = key;
                    break;
                }
            }
            NSMutableDictionary *row = [@{
                @"title": title,
                @"active": @(active),
                @"minimized": @(hidden)
            } mutableCopy];
            if (!identifier) {
                identifier = @(++bar.nextID);
                NSString *icon = applicationIcon(app);
                if (icon.length) row[@"icon"] = icon;
            }
            RDWindowEntry *entry = [RDWindowEntry new];
            entry.app = app;
            entry.title = title;
            next[identifier] = entry;
            row[@"id"] = identifier;
            [rows addObject:row];
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:rows options:0 error:nil];
        if (data) bar.windows = next;
        return (__bridge_retained void *)data;
    }
}

int32_t rd_taskbar_toggle(void *handle, uint32_t identifier) {
    @autoreleasepool {
        RDWindowList *bar = (__bridge RDWindowList *)handle;
        RDWindowEntry *entry = bar.windows[@(identifier)];
        if (!entry) return 1;
        __block BOOL hidden = NO;
        __block BOOL active = NO;
        __block BOOL terminated = NO;
        onMain(^{
            NSRunningApplication *app = entry.app;
            if (!app) return;
            hidden = app.hidden;
            active = app.active;
            terminated = app.terminated;
        });
        if (terminated) return 1;
        if (hidden) {
            if (!setHidden(entry.app, NO)) return 3;
            return activateApplication(entry.app) ? 0 : 4;
        }
        if (active) return setHidden(entry.app, YES) ? 0 : 2;
        return activateApplication(entry.app) ? 0 : 4;
    }
}
