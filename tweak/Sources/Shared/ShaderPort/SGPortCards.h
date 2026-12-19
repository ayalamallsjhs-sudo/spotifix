#import "SGShaderPort.h"
@class SGKaraokeLine;

// Main queue. One text-free snapshot of an imported design per track.
UIImage *SGPortCardFor(SGPortShader *pick, UIImage *cover, void (^refresh)(void));
// Main queue. Clover 0.0.2: compressed artwork for one lyric cue of an imported
// design, prepared in the foreground. Nil until ready; refresh runs when it is.
NSData *SGPortCueCardFor(SGPortShader *pick, NSArray<SGKaraokeLine *> *lines, UIImage *cover,
                         NSInteger index, BOOL resting, void (^refresh)(void));
BOOL SGPortHasCachedCards(void);
void SGPortCardsReset(void);
