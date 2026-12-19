#import "SGPortNativeCard.h"
#import "SGShaderPort.h"
#import "SGPortCardArt.h"
#import "SGPortEditions.h"
#import "Shared/LockScreenLyrics/SGLyricsClip.h"

// One worker across track changes. All drawing and cached state stay on this queue.
static dispatch_queue_t cardQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("spotifyglass.clover.card",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return queue;
}

// The lower third of each 3:4 frame is composed for type. Flatten the
// photograph and its contrast ramp once on the worker, outside the cue loop.
static UIGraphicsImageRenderer *cinemaRenderer(CGSize size) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    format.opaque = YES;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    return [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
}

static UIImage *cinemaBackground(NSDictionary *style, CGSize size) {
    NSURL *url = style[@"poster"];
    BOOL bright = [style[@"bright"] boolValue];
    UIImage *photo = [UIImage imageWithContentsOfFile:url.path];
    if (!photo.CGImage) return nil;
    return [cinemaRenderer(size) imageWithActions:^(UIGraphicsImageRendererContext *context) {
        // Frame the subjects above the original scene's new foreground.
        CGFloat lift = [style[@"lift"] doubleValue];
        [UIColor.blackColor setFill];
        UIRectFill((CGRect){CGPointZero, size});
        [photo drawInRect:CGRectMake(0, -lift, size.width, size.height)];
        // Only deepen the gradient on posters with highlights behind
        // wrapped lyrics. Leave the focal point above the text clear.
        const CGFloat stops[] = { .465, .620, .695, .845, 1 };
        const CGFloat colors[] = { 0,0,0,0, 0,0,0,bright ? .61 : .43,
            0,0,0,bright ? .69 : .49, 0,0,0,.73, 0,0,0,.81 };
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef shade = CGGradientCreateWithColorComponents(space, colors, stops, 5);
        CGContextDrawLinearGradient(context.CGContext, shade, CGPointZero, CGPointMake(0, size.height), 0);
        CGGradientRelease(shade);
        CGColorSpaceRelease(space);
    }];
}

// Album layouts share the same cached 480 x 640 canvas as Cinema. Build
// the sleeve, grooves and optical slices once when the cover arrives.
static void drawSleeve(CGContextRef ctx, UIImage *cover, CGRect box) {
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 9), 19, [UIColor colorWithWhite:0 alpha:.52].CGColor);
    [cover drawInRect:box];
    CGContextRestoreGState(ctx);
    CGContextSetRGBStrokeColor(ctx, 1, 1, 1, .19);
    CGContextStrokeRectWithWidth(ctx, CGRectInset(box, .5, .5), 1);
}

static void drawRecord(CGContextRef ctx, UIImage *cover) {
    CGPoint spindle = CGPointMake(294, 228);
    CGRect disc = CGRectMake(137, 71, 314, 314);
    CGContextSaveGState(ctx);
    CGContextSetRGBFillColor(ctx, .043, .043, .055, 1);
    CGContextFillEllipseInRect(ctx, disc);
    CGContextSetRGBStrokeColor(ctx, .82, .85, 1, .17);
    CGContextSetLineWidth(ctx, .8);
    for (CGFloat r = 62; r < 157; r += 2.45) {
        CGContextStrokeEllipseInRect(ctx, CGRectMake(spindle.x - r, spindle.y - r, 2*r, 2*r));
    }
    // Paired radial reflections, with narrow highlights over a broad sheen.
    for (int i = 0; i < 2; ++i) {
        CGFloat angle = i ? .85 : -.86;
        for (int j = 1; j <= 24; ++j) {
            CGFloat halfAngle = .00084 * j * j;
            CGContextMoveToPoint(ctx, spindle.x, spindle.y);
            CGContextAddArc(ctx, spindle.x, spindle.y, 156, angle-halfAngle, angle+halfAngle, 0);
            CGContextSetRGBFillColor(ctx, .84, .9, 1, .017);
            CGContextFillPath(ctx);
        }
    }
    CGContextAddEllipseInRect(ctx, CGRectInset(disc, 100, 100));
    CGContextClip(ctx);
    [cover drawInRect:CGRectInset(disc, 100, 100)];
    CGContextRestoreGState(ctx);
    drawSleeve(ctx, cover, CGRectMake(29, 92, 272, 272));
}

static UIImage *albumBackground(NSString *layout, UIImage *cover, CGSize size) {
    if (SGPortIsEdition(layout)) return SGPortEditionBackground(layout, cover, size);
    CGImageRef base = SGLyricsClipDimmedArtwork(cover.CGImage, size);
    if (!base) return nil;
    UIImage *image = [cinemaRenderer(size) imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef ctx = context.CGContext;
        [[UIImage imageWithCGImage:base] drawAtPoint:CGPointZero];
        CGContextSetRGBFillColor(ctx, .02, .02, .04, .35);
        CGContextFillRect(ctx, (CGRect){CGPointZero, size});
        if ([layout isEqual:@"Listening Room"]) {
            drawRecord(ctx, cover);
        } else if ([layout isEqual:@"Atmospheres"]) {
            // A full-bleed photograph dissolves into the album's own colours.
            CGContextSaveGState(ctx);
            CGContextClipToRect(ctx, CGRectMake(0, 0, size.width, size.width));
            CGContextBeginTransparencyLayer(ctx, NULL);
            [cover drawInRect:CGRectMake(0, 0, size.width, size.width)];
            CGContextSetBlendMode(ctx, kCGBlendModeDestinationIn);
            const CGFloat stops[] = {0, .46, .66, .84, 1};
            const CGFloat fade[] = {0,0,0,1, 0,0,0,1, 0,0,0,.71, 0,0,0,.11, 0,0,0,0};
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            CGGradientRef gradient = CGGradientCreateWithColorComponents(space, fade, stops, 5);
            CGContextDrawLinearGradient(ctx, gradient, CGPointZero, CGPointMake(0, size.width), 0);
            CGGradientRelease(gradient);
            CGColorSpaceRelease(space);
            CGContextEndTransparencyLayer(ctx);
            CGContextRestoreGState(ctx);
        } else if ([layout isEqual:@"Typography"]) {
            drawSleeve(ctx, cover, CGRectMake(28, 73, 126, 126));
            CGContextSetRGBFillColor(ctx, 1, 1, 1, .42);
            CGContextFillRect(ctx, CGRectMake(28, 215, 424, 1));
        } else if ([layout isEqual:@"Visualizers"]) {
            // Refract the edges through vertical glass flutes. Keep the
            // original cover legible in the middle, without inventing levels.
            for (int i = 0; i < 24; ++i) {
                CGFloat h = 96 + 218 * sin((i + .5) * M_PI / 24);
                CGContextSaveGState(ctx);
                CGRect flute = CGRectMake(i * 20, 228 - h/2, 19, h);
                CGContextClipToRect(ctx, flute);
                [cover drawInRect:CGRectMake(i * 20 - (23 - i) * 30, 228 - h/2, 720, h)
                        blendMode:kCGBlendModeNormal alpha:.76];
                CGContextSetRGBFillColor(ctx, 1, 1, 1, .18);
                CGContextFillRect(ctx, CGRectMake(flute.origin.x, flute.origin.y, 1, h));
                CGContextRestoreGState(ctx);
            }
            drawSleeve(ctx, cover, CGRectMake(115, 103, 250, 250));
        } else {
            drawSleeve(ctx, cover, CGRectMake(85, 73, 310, 310));
        }
    }];
    CGImageRelease(base);
    return image;
}

// One picture per track and design. Never burn a lyric into a preview:
// the system can hold that image indefinitely, even during playback.
@implementation SGPortNativeCard {
    NSDictionary *_style;
    UIImage *_art;
    SGPortCardDrawing *_drawing;
}

- (instancetype)initWithStyle:(NSDictionary *)style cover:(UIImage *)cover {
    return [self initWithStyle:style cover:cover title:nil artist:nil album:nil];
}

- (instancetype)initWithStyle:(NSDictionary *)style cover:(UIImage *)cover
                        title:(NSString *)title artist:(NSString *)artist album:(NSString *)album {
    if ((self = [super init])) {
        _cover = cover;
        if ([style[@"poster"] isKindOfClass:NSURL.class] || (!style[@"css"] && style[@"album"])) {
            _style = [style copy];
            return self;
        }
        // Clover 0.0.2 drawing, for every design that has no cinema or album picture.
        _drawing = [[SGPortCardDrawing alloc] initWithStyleID:style[@"id"] cover:^CGImageRef{
            // Most covers already have upright CGImage backing. Normalize
            // other orientations once on the worker, only when requested.
            UIImage *upright = cover;
            if (cover && (cover.imageOrientation != UIImageOrientationUp || !cover.CGImage) &&
                cover.size.width > 0 && cover.size.height > 0) {
                CGFloat factor = MIN(1,640/MAX(cover.size.width,cover.size.height));
                CGSize size = CGSizeMake(MAX(1,round(cover.size.width*factor)),MAX(1,round(cover.size.height*factor)));
                UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
                format.scale = 1;
                format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
                UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
                upright = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
                    [cover drawInRect:(CGRect){CGPointZero,size}];
                }];
            }
            return upright.CGImage ? CGImageRetain(upright.CGImage) : NULL;
        } title:title artist:artist album:album fontsURL:SGShaderPortFontsRoot()];
    }
    return self;
}

- (BOOL)usesCueCards { return _drawing != nil; }
- (BOOL)coverOnly { return _drawing.coverOnly; }

- (SGPortCardImageRequest)requestForIdentifier:(NSString *)identifier cue:(SGPortCardCueText *)cue {
    __weak SGPortCardDrawing *weak = _drawing;
    return ^(BOOL (^current)(void), void (^reply)(UIImage *)) {
        SGPortCardDrawing *drawing = weak;
        if (!drawing) { reply(nil); return; }
        [drawing requestCue:cue identifier:identifier current:current reply:^(CGImageRef image) {
            reply(image ? [UIImage imageWithCGImage:image] : nil);
        }];
    };
}

- (NSString *)motionTheme {
    return _style[@"theme"] ?: (_cover.CGImage ? _style[@"album"] : nil);
}

- (UIImage *)drawArtwork {
    CGSize size = CGSizeMake(480, 640);
    UIImage *background = nil;
    if (_style[@"poster"]) background = cinemaBackground(_style, size);
    else if (_style && _cover.CGImage) background = albumBackground(_style[@"album"], _cover, size);
    if (!background) {
        CGImageRef cover = _cover.CGImage;
        CGImageRef base = cover ? SGLyricsClipDimmedArtwork(cover, size) : SGLyricsClipBackdrop(NULL, size);
        if (!base) return nil;
        background = [UIImage imageWithCGImage:base];
        CGImageRelease(base);
    }
    NSString *theme = self.motionTheme;
    if (!theme.length) return background;
    return [cinemaRenderer(size) imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [background drawAtPoint:CGPointZero];
        SGPortDrawCardArt(context.CGContext, theme.UTF8String, (unsigned)theme.hash);
    }];
}

- (SGPortCardImageRequest)artworkRequest {
    return ^(BOOL (^current)(void), void (^reply)(UIImage *)) {
        dispatch_async(cardQueue(), ^{
            @autoreleasepool {
                if (!self->_art && current()) self->_art = [self drawArtwork];
                reply(current() ? self->_art : nil);
            }
        });
    };
}
@end
