#import <UIKit/UIKit.h>
#import "SGPortCardDrawing.h"

// MediaPlayer can ask for the same still for both preview and video. Each invocation
// completes on a worker with the image, or nil if cancelled or unable to draw.
typedef void (^SGPortCardImageRequest)(BOOL (^current)(void), void (^reply)(UIImage *));

@interface SGPortNativeCard : NSObject
@property(nonatomic,readonly) UIImage *cover;
// Only built-in designs with a picture have a safe area for animation.
@property(nonatomic,readonly) NSString *motionTheme;
// Clover 0.0.2: designs without a cinema or album picture draw each lyric cue
// natively. Cover-only designs never change within a track.
@property(nonatomic,readonly) BOOL usesCueCards;
@property(nonatomic,readonly) BOOL coverOnly;
- (instancetype)initWithStyle:(NSDictionary *)style cover:(UIImage *)cover;
- (instancetype)initWithStyle:(NSDictionary *)style cover:(UIImage *)cover
                        title:(NSString *)title artist:(NSString *)artist album:(NSString *)album;
- (SGPortCardImageRequest)artworkRequest;
- (SGPortCardImageRequest)requestForIdentifier:(NSString *)identifier cue:(SGPortCardCueText *)cue;
@end
