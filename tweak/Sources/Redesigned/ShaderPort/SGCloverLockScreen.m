// Adapted from SpyGdev/Clover for Spotifix on 2026-12-15. GPL-3.0, see README.md.
#import "SGCloverHost.h"
#import "Shared/LockScreenLyrics/SGLyricsClip.h"
#import "Shared/LockScreenLyrics/LockScreenLyrics.h"
#import "Shared/Player/NowPlayingExtras.h"
#import "Shared/ShaderPort/SGPortCards.h"
#import "Shared/ShaderPort/SGPortNativeCard.h"
#import "Shared/ShaderPort/SGPortCardMotion.h"
#import "Shared/ShaderPort/SGPortCue.h"
#import "Shared/ShaderPort/SGPortTrace.h"
#import "Shared/Lyrics/KaraokeTiming.h"
#import "Shared/Lyrics/Lyrics.h"
#import <MediaPlayer/MediaPlayer.h>
#import <stdatomic.h>

extern NSNotificationName const SGKaraokeLookupReadyNotification;

static NSString *const owner = @"shaders.companion";
static NSString *const artistOwner = @"shaders.artist";
static NSString *heldArtist, *heldTitle;
static NSNumber *priorChoice;
static SGPortShader *selected;
static NSString *trackURI, *published;
static SGPortNativeCard *nativeCards;
static NSString *cardNamespace;
// Request callbacks run outside the main queue. A new line or track retires the old request.
static atomic_uint_fast64_t artworkRevision;
static UIImage *webImage;
static NSInteger cueDelay;
static NSUInteger timeline;
static UIImage *fallbackCover;
static BOOL hadArtworkSupport, waitingForMovie, triedMovie, readingPoster;
static NSUInteger generation;
static NSUInteger artworkChecks;
static dispatch_source_t cue;
static SGPortCueClock cueClock;
// Clover 0.0.2 per-cue cards. Trace and the cinema and album cards keep their own path.
static NSData *desiredCard;
static NSArray *nativeKey;
static NSString *nativeIdentifier;
static NSArray<SGKaraokeLine *> *titleLines;
static BOOL cueMode;

static void update(void) API_AVAILABLE(ios(26.0));

static void stopCue(void) {
    if (cue) dispatch_source_cancel(cue);
    cue = nil;
}

static void wakeAfter(NSTimeInterval seconds) API_AVAILABLE(ios(26.0)) {
    if (!cue) {
        cue = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(cue, ^{ update(); });
        dispatch_activate(cue);
    }
    dispatch_source_set_timer(cue, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER, NSEC_PER_MSEC * 25);
}

static void clearOffer(void) {
    atomic_fetch_add(&artworkRevision, 1);
    if (published) SGNowPlayingSetExtras(owner, nil, nil);
    published = nil;
    if (heldArtist) {
        SGNowPlayingSetExtras(artistOwner, nil, nil);
        // Retrine removes stale extras by key. Put back the original metadata
        // if that also removed the artist, letting its lyric hook take over.
        MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
        NSDictionary *info = center.nowPlayingInfo;
        if ([heldTitle isEqual:info[MPMediaItemPropertyTitle]] && !info[MPMediaItemPropertyArtist] &&
            [trackURI isEqual:SGURIString(SGPlayerState().track.URI)]) {
            NSMutableDictionary *restored = info.mutableCopy;
            restored[MPMediaItemPropertyArtist] = heldArtist;
            center.nowPlayingInfo = restored;
        }
        heldArtist = heldTitle = nil;
    }
}

// Give Clover ownership only once a movie or card preview is ready. This also
// leaves native artwork available during imports, failed renders and cancellation.
static BOOL takeArtwork(void) {
    if (priorChoice) return NO;
    SGLockArtwork choice = SGLockScreenArtwork();
    priorChoice = @(choice);
    SGSetCloverArtworkActive(YES);
    return YES;
}

static void restoreArtwork(void) {
    if (!priorChoice) return;
    priorChoice = nil;
    SGSetCloverArtworkActive(NO);
}

static BOOL nativeChoiceChanged(void) {
    return priorChoice && priorChoice.integerValue != SGInt(SGKeyLockScreenArtwork, SGLockArtworkOff);
}

static void yieldArtwork(void) API_AVAILABLE(ios(26.0)) {
    restoreArtwork();
    SGShaderPortSetPick(SGShaderPortSpotLockScreen, nil);
    update();
}

// Keep the same scene and light as the movie. The preview can outlive
// a verse, so only the movie is allowed to carry words.
static UIImage *previewImage(UIImage *image, CGSize size, SGLyricsCardOverlay overlay) {
    if (size.width < 1 || size.height < 1 || size.width > 2048 || size.height > 2048) size = image.size;
    if (!overlay && CGSizeEqualToSize(image.size, size)) return image;
    CGFloat scale = MAX(size.width / image.size.width, size.height / image.size.height);
    CGSize filled = CGSizeMake(image.size.width * scale, image.size.height * scale);
    CGRect rect = CGRectMake((size.width - filled.width) * .5, (size.height - filled.height) * .5, filled.width, filled.height);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:rect];
        if (overlay) {
            CGContextTranslateCTM(context.CGContext, rect.origin.x, rect.origin.y);
            CGContextScaleCTM(context.CGContext, scale, scale);
            overlay(context.CGContext, 0);
        }
    }];
}

// A Metal movie or a previously captured web layout already has a poster.
static SGPortCardImageRequest readyImage(UIImage *image) {
    return ^(BOOL (^current)(void), void (^reply)(UIImage *)) {
        reply(current() ? image : nil);
    };
}

static void offer(NSURL *file, SGPortCardImageRequest request, NSString *identifier,
                  NSUInteger round, SGLyricsCardOverlay overlay, SGPortTrace *trace) API_AVAILABLE(ios(26.0)) {
    if (SGCloverPaused() || !file || !request || round != generation || selected != SGShaderPortLockPick() ||
        [published isEqualToString:identifier] || ![trackURI isEqual:SGURIString(SGPlayerState().track.URI)]) return;
    NSString *title = SGPlayerState().track.trackTitle;
    if (!title.length) return;
    if (nativeChoiceChanged()) { yieldArtwork(); return; }
    if (takeArtwork()) {
        // Let observers retire native offers before adding ours.
        uint64_t revision = atomic_load(&artworkRevision);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (revision == atomic_load(&artworkRevision)) offer(file, request, identifier, round, overlay, trace);
        });
        return;
    }
    BOOL card = selected.lockStyle != nil;
    uint64_t revision = atomic_fetch_add(&artworkRevision, 1) + 1;
    BOOL (^current)(void) = ^BOOL{
        return revision == atomic_load(&artworkRevision) && !SGCloverPaused();
    };
    MPMediaItemAnimatedArtwork *art = [[MPMediaItemAnimatedArtwork alloc] initWithArtworkID:identifier
        previewImageRequestHandler:^(CGSize size, void (^done)(UIImage *)) {
            if (!current()) { done(nil); return; }
            request(current, ^(UIImage *image) {
                UIImage *preview = image && current() ? previewImage(image, size, overlay) : nil;
                done(current() ? preview : nil);
            });
        } videoAssetFileURLRequestHandler:^(CGSize size, void (^done)(NSURL *)) {
            if (!current()) { done(nil); return; }
            if (!card) { done(file); return; }
            // No encoding on a preview request. The store serializes duplicate
            // video requests, reuses completed clips and pins the active URL.
            request(current, ^(UIImage *image) {
                if (!image.CGImage || !current()) { done(nil); return; }
                SGMotionMakeCardFile(file, ^BOOL{
                    if (!current()) return NO;
                    if (trace && [trace writeFile:file artwork:image.CGImage motion:overlay current:current]) return YES;
                    if (overlay && current() && SGLyricsClipWriteCardLoop(file, image.CGImage, overlay, current)) return YES;
                    // A still or failed trace must never leave a frozen line.
                    return current() && SGLyricsClipWriteWithLayout(file, image.CGImage, NULL, nil, nil, nil, nil,
                        CGSizeMake(480, 640), SGLyricsClipStill, SGLyricsClipLeft, current);
                }, ^(BOOL ready) {
                    done(ready && current() ? file : nil);
                });
            });
        }];
    // The artist-row hook is installed at launch. Toggling its preference
    // cannot stop it live; use Retrine's title-scoped metadata compositor.
    NSString *artist = SGPlayerState().track.artistName;
    if (!heldArtist && artist.length && SGFlag(SGKeyLockScreenLyrics, NO)) {
        heldArtist = artist;
        heldTitle = title;
        SGNowPlayingSetExtras(artistOwner, @{MPMediaItemPropertyArtist:artist}, title);
    }
    SGNowPlayingSetExtras(owner, @{MPNowPlayingInfoProperty3x4AnimatedArtwork: art}, title);
    published = identifier;
    selected.clipStatus = selected.lockStyle ? @"Card ready" : @"Clip ready";
}

static void resetTrack(SGPortShader *pick, NSString *uri) {
    generation++;
    cueClock = (SGPortCueClock){0};
    stopCue();
    clearOffer();
    restoreArtwork();
    SGShaderPortCancelLockClip();
    SGPortCardsReset();
    SGKaraokeSetCloverLyricDemand(NO);
    selected.clipStatus = nil;
    selected = pick;
    trackURI = uri;
    nativeCards = nil;
    cardNamespace = nil;
    desiredCard = nil;
    nativeKey = nil;
    nativeIdentifier = nil;
    titleLines = nil;
    cueMode = NO;
    artworkChecks = 0;
    webImage = nil;
    fallbackCover = nil;
    hadArtworkSupport = triedMovie = waitingForMovie = readingPoster = NO;
}

static void updateMovie(void) API_AVAILABLE(ios(26.0)) {
    if (published || waitingForMovie || triedMovie) return;
    triedMovie = waitingForMovie = YES;
    NSUInteger round = generation;
    SGShaderPortLockClip(selected, trackURI, ^(NSURL *file) {
        if (round != generation) return;
        if (!file) {
            waitingForMovie = NO;
            restoreArtwork();
            return;
        }
        readingPoster = YES;
        selected.clipStatus = @"Preparing preview…";
        SGMotionPoster(file, ^(UIImage *image) {
            if (round != generation) return;
            readingPoster = waitingForMovie = NO;
            if (!image) {
                selected.clipStatus = @"Preview failed";
                restoreArtwork();
                return;
            }
            offer(file, readyImage(image), [@"shaders-" stringByAppendingString:file.lastPathComponent], round, nil, nil);
        });
    });
}

static UIImage *coverFor(SPTPlayerTrack *track) {
    UIImage *cover = SGRShaderArtworkForURI(trackURI);
    if (cover) return cover;
    if (fallbackCover) return fallbackCover;
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    MPMediaItemArtwork *art = info[MPMediaItemPropertyArtwork];
    // An edition can share the same title and artist with the previous
    // track, and the artist row may itself be showing lyrics.
    NSString *uri = info[MPNowPlayingInfoPropertyExternalContentIdentifier];
    BOOL matches = [uri isKindOfClass:NSString.class] && [uri hasPrefix:@"spotify:"]
        ? [trackURI isEqual:uri]
        : [track.trackTitle isEqual:info[MPMediaItemPropertyTitle]] && [track.artistName isEqual:info[MPMediaItemPropertyArtist]];
    if (matches && [art isKindOfClass:MPMediaItemArtwork.class])
        fallbackCover = [art imageWithSize:CGSizeMake(480, 480)];
    return fallbackCover;
}

static double cueRate(SPTPlayerState *state) {
    if (!state.isPlaying || state.isPaused) return 0;
    double speed = state.playbackSpeed;
    return isfinite(speed) && speed > 0 ? speed : 1;
}

static BOOL canAnimate(SPTPlayerState *state) {
    return cueRate(state) > 0 && SGEnabled(SGKeyShaderPortCardMotion) &&
           !UIAccessibilityIsReduceMotionEnabled() &&
           NSProcessInfo.processInfo.thermalState == NSProcessInfoThermalStateNominal;
}

// Only schedule changes of artwork, never a timer or Now Playing update per
// word. Sampling the clock again on every wake handles seeks and late timers.
static SGPortTrace *traceForState(SPTPlayerState *state, BOOL enabled) API_AVAILABLE(ios(26.0)) {
    SGKaraokeSetCloverLyricDemand(enabled);
    if (!enabled) {
        cueClock = (SGPortCueClock){0};
        stopCue();
        return nil;
    }
    NSString *track = SGKaraokePlayingTrack();
    NSArray<SGKaraokeLine *> *lines = track ? SGKaraokeLinesForTrack(track) : nil;
    if (track && !lines && !SGKaraokeLooking(track)) {
        // The source can be later in this same playback notification.
        NSUInteger round = generation;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (round != generation || !hadArtworkSupport || !selected || selected != SGShaderPortLockPick() || SGCloverPaused() ||
                !canAnimate(SGPlayerState()) || !SGFlag(SGKeyShaderPortCardTrace, NO) ||
                ![track isEqual:SGKaraokePlayingTrack()] ||
                SGKaraokeLooking(track) || SGKaraokeLinesForTrack(track)) return;
            SGKaraokeRequestLyrics(track);
        });
    }
    BOOL estimates = SGFlag(SGKeyLyricsSimulateWords, NO);
    SGKaraokeTiming timing = SGKaraokePublishedTiming(lines);
    if (!lines.count || timing == SGKaraokeTimingNone || (timing == SGKaraokeTimingLine && !estimates)) {
        cueClock = (SGPortCueClock){0};
        stopCue();
        return nil;
    }

    NSInteger position = SGKaraokePositionMs(), delay = SGKaraokeDelayMs();
    double now = CACurrentMediaTime(), rate = cueRate(state);
    if (!cueClock.sampledAt || rate != cueClock.rate || delay != cueDelay ||
        SGPortCueMoved(cueClock, now, position)) {
        // A seek within this very line needs a different movie, even when
        // returning to the same words or resuming after a pause.
        timeline++;
    }
    cueClock = (SGPortCueClock){position, now, rate};
    cueDelay = delay;
    if (position < 0) { stopCue(); return nil; }
    position -= delay;
    NSInteger ignored;
    NSInteger index = SGKaraokePublishedLead(lines, position, &ignored);
    SGKaraokeLine *line = index >= 0 ? lines[index] : nil;
    SGKaraokeLine *next = index + 1 < (NSInteger)lines.count ? lines[index + 1] : nil;
    // A backing voice can keep the current lead through the next start.
    NSInteger handoff = next ? MAX(next.start, line ? SGKaraokeSungEnd(line) : 0) : -1;
    SGPortTrace *trace = [[SGPortTrace alloc] initWithLine:line nextLead:handoff
        clock:(SGPortCueClock){position, now, rate} estimates:estimates];
    double seconds = SGPortTraceWake(position, rate, handoff, trace ? trace.sliceEndMs : -1);
    if (seconds > 0) wakeAfter(MAX(.03, seconds + .005));
    else stopCue();
    return trace;
}

static void prepareNativeCard(SPTPlayerTrack *track, UIImage *cover) {
    if (!nativeCards || nativeCards.cover != cover) {
        nativeCards = [[SGPortNativeCard alloc] initWithStyle:selected.lockStyle cover:cover
                                                        title:track.trackTitle artist:track.artistName
                                                        album:[track.metadata[@"album_title"] description]];
        cardNamespace = NSUUID.UUID.UUIDString;
    }
}

// Snapshot the cue without drawing. A request may come after a seek or a track
// change; the offer's revision guards both the image and the movie.
static void offerNativeCue(SPTPlayerTrack *track, SGKaraokeLine *line, SGKaraokeLine *next, SGKaraokeLine *previous,
                           NSInteger index, NSInteger count) API_AVAILABLE(ios(26.0)) {
    NSString *words = line ? SGKaraokeLineText(line) : nil;
    NSString *translation = line.translation;
    NSString *following = next ? SGKaraokeLineText(next) : nil;
    if (!words.length && !following.length) {
        words = track.trackTitle;
        translation = track.artistName;
    }
    SGPortCardCueText *text = [[SGPortCardCueText alloc]
        initWithLine:words translation:translation next:following previous:previous ? SGKaraokeLineText(previous) : nil
        index:index count:count timeMs:line ? line.start : -1 nextTimeMs:next ? next.start : -1];
    NSArray *key = nativeCards.coverOnly ? @[cardNamespace] :
        @[cardNamespace, text.line ?: @"", text.translation ?: @"", text.next ?: @"", text.previous ?: @"",
          @(index), @(count), @(text.timeMs), @(text.nextTimeMs)];
    if (![nativeKey isEqualToArray:key]) {
        NSData *bytes = [NSJSONSerialization dataWithJSONObject:key options:0 error:nil];
        if (!bytes) return;
        nativeIdentifier = [@"clover-native-" stringByAppendingString:SGPortCardDigest(bytes)];
        nativeKey = key;
    }
    if ([published isEqual:nativeIdentifier]) return;
    SGPortCardImageRequest request = [nativeCards requestForIdentifier:nativeIdentifier cue:text];
    offer(SGMotionMadeFile(nativeIdentifier), request, nativeIdentifier, generation, nil, nil);
}

// Clover 0.0.2: one still per lyric cue, drawn natively or from the imported HTML
// layout. Returns NO for the cinema and album cards, which keep the single
// background per track so motion and Trace can draw over it.
static BOOL updateCueCard(SPTPlayerState *state, BOOL web) API_AVAILABLE(ios(26.0)) {
    UIImage *cover = selected.cinemaPoster ? nil : coverFor(state.track);
    if (!web) {
        prepareNativeCard(state.track, cover);
        if (!nativeCards.usesCueCards) { cueMode = NO; return NO; }
        if (nativeCards.coverOnly) {
            cueMode = YES;
            cueClock = (SGPortCueClock){0};
            stopCue();
            SGKaraokeSetCloverLyricDemand(NO);
            offerNativeCue(state.track, nil, nil, nil, 0, 0);
            return YES;
        }
    }
    cueMode = YES;
    BOOL playing = state.isPlaying && !state.isPaused;
    BOOL foreground = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    // Only exact HTML layouts depend on foreground snapshots.
    if (web && !foreground && !SGPortHasCachedCards()) {
        stopCue();
        selected.clipStatus = @"Waiting for foreground";
        return YES;
    }
    SGKaraokeSetCloverLyricDemand(YES);
    NSString *track = SGKaraokePlayingTrack();
    NSArray<SGKaraokeLine *> *lines = track ? SGKaraokeLinesForTrack(track) : nil;
    if (track && !lines && (foreground || (!web && playing)) && !SGKaraokeLooking(track))
        SGKaraokeRequestLyrics(track);
    BOOL titleOnly = !lines.count || SGKaraokeLinesTiming(lines) == SGKaraokeTimingNone;
    if (titleOnly && !web) {
        cueClock = (SGPortCueClock){0};
        stopCue();
        offerNativeCue(state.track, nil, nil, nil, 0, 0);
        return YES;
    }
    if (titleOnly) {
        if (!titleLines) {
            SGKaraokeWord *word = [SGKaraokeWord new];
            SGKaraokeLine *line = [SGKaraokeLine new];
            word.text = state.track.trackTitle ?: @"";
            line.words = @[word];
            titleLines = @[line];
        }
        lines = titleLines;
        cueClock = (SGPortCueClock){0};
    }
    NSInteger delay = SGKaraokeDelayMs(), raw = SGKaraokePositionMs();
    if (!titleOnly && raw < 0) { cueClock = (SGPortCueClock){0}; stopCue(); return YES; }
    double now = CACurrentMediaTime(), rate = cueRate(state);
    if (!titleOnly) cueClock = (SGPortCueClock){raw, now, rate};
    NSInteger position = raw - delay;
    NSInteger index = titleOnly ? 0 : SGKaraokeLeadLine(lines, position);
    SGKaraokeLine *line = index >= 0 ? lines[index] : nil;
    SGKaraokeLine *next = index + 1 < (NSInteger)lines.count ? lines[index + 1] : nil;
    SGPortCue timing = titleOnly ? (SGPortCue){false, -1}
        : SGPortCueAt(position, line != nil, line ? SGKaraokeSungEnd(line) : 0, next != nil, next.start, SGKaraokeBreakMs);
    if (timing.delayMs > 0 && playing)
        wakeAfter(MAX(.05, (timing.delayMs + 5.) / (1000. * MAX(.5, state.playbackSpeed))));
    else stopCue();
    if (!web) {
        NSInteger previousIndex = timing.resting ? index : index - 1;
        SGKaraokeLine *previous = previousIndex >= 0 ? lines[previousIndex] : nil;
        offerNativeCue(state.track, timing.resting ? nil : line, next, previous, index + 1, lines.count);
        return YES;
    }
    NSData *jpeg = SGPortCueCardFor(selected, lines, cover, index, timing.resting, ^{ update(); });
    if (!jpeg || (published && desiredCard == jpeg)) return YES;
    desiredCard = jpeg;
    NSString *identifier = [@"shaders-still-v1-" stringByAppendingString:SGPortCardDigest(jpeg)];
    if ([published isEqual:identifier]) return YES;
    UIImage *image = [UIImage imageWithData:jpeg];
    if (image.CGImage) offer(SGMotionMadeFile(identifier), readyImage(image), identifier, generation, nil, nil);
    return YES;
}

static void updateCard(SPTPlayerState *state, BOOL supported) API_AVAILABLE(ios(26.0)) {
    BOOL web = SGPortUsesWebLayout(selected);
    // Trace draws over one text-free background, so it keeps the older path and
    // its animation limits. Everything else follows Clover 0.0.2.
    BOOL tracing = supported && canAnimate(state) && SGFlag(SGKeyShaderPortCardTrace, NO);
    if (!tracing && !selected.cinemaPoster && updateCueCard(state, web)) return;
    cueMode = NO;
    UIImage *cover = selected.cinemaPoster ? nil : coverFor(state.track);
    SGPortCardImageRequest request;
    NSString *theme = nil;
    if (web) {
        UIImage *image = SGPortCardFor(selected, cover, ^{ update(); });
        if (image && image != webImage) {
            webImage = image;
            cardNamespace = NSUUID.UUID.UUIDString;
        }
        if (!webImage) {
            stopCue();
            SGKaraokeSetCloverLyricDemand(NO);
            if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive)
                selected.clipStatus = @"Waiting for foreground";
            return;
        }
        request = readyImage(webImage);
    } else {
        if (!nativeCards || nativeCards.cover != cover) {
            prepareNativeCard(state.track, cover);
        }
        theme = nativeCards.motionTheme;
        request = nativeCards.artworkRequest;
    }

    BOOL animate = supported && canAnimate(state);
    SGPortTrace *trace = traceForState(state, animate && SGFlag(SGKeyShaderPortCardTrace, NO));
    BOOL moving = animate && theme.length;
    // Every instrumental break reuses one clean background for this track.
    NSString *identifier = [NSString stringWithFormat:@"clover-card-%@-%d-%lu-%@", cardNamespace,
        moving, (unsigned long)(trace ? timeline : 0), trace.identity ?: @"art"];
    if ([published isEqual:identifier]) return;
    SGLyricsCardOverlay overlay = nil;
    if (moving) {
        CGFloat offset = trace ? (MAX(0, cueClock.positionMs) % SGLyricsCardLoopMs) / (CGFloat)SGLyricsCardLoopMs : 0;
        overlay = ^(CGContextRef context, CGFloat phase) {
            CGFloat t = phase + offset;
            SGPortDrawCardMotion(context, theme.UTF8String, t - floor(t));
        };
    }
    offer(SGMotionMadeFile(identifier), request, identifier, generation, overlay, trace);
}

static void update(void) {
    SGPortShader *pick = SGShaderPortLockPick();
    SPTPlayerState *state = SGPlayerState();
    NSString *uri = SGURIString(state.track.URI);
    if (!pick || SGCloverPaused() || !uri.length || !state.track.trackTitle.length) {
        if (selected) resetTrack(nil, nil);
        restoreArtwork();
        return;
    }
    if (pick != selected || ![uri isEqual:trackURI]) resetTrack(pick, uri);
    if (nativeChoiceChanged()) { yieldArtwork(); return; }
    if (![MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys containsObject:MPNowPlayingInfoProperty3x4AnimatedArtwork]) {
        // iOS can briefly withdraw 3:4 support during system transitions.
        // Keep the same picture, but retire a timed clip before its words
        // can loop through Control Center or a long interruption.
        if (hadArtworkSupport && !published) resetTrack(pick, uri);
        if (published && pick.lockStyle && hadArtworkSupport) updateCard(state, NO);
        hadArtworkSupport = NO;
        pick.clipStatus = @"Waiting for 3:4 artwork support";
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive && artworkChecks++ < 6) wakeAfter(1);
        else stopCue();
        return;
    }
    hadArtworkSupport = YES;
    artworkChecks = 0;
    if (published) pick.clipStatus = pick.lockStyle ? @"Card ready" : @"Clip ready";
    if (pick.lockStyle) updateCard(state, YES);
    else {
        stopCue();
        if (!state.isPlaying || state.isPaused) {
            if (waitingForMovie && !readingPoster) {
                SGShaderPortCancelLockClip();
                waitingForMovie = triedMovie = NO;
            }
            if (!published && !waitingForMovie) pick.clipStatus = @"Waiting for playback";
            return;
        }
        updateMovie();
    }
}

API_AVAILABLE(ios(26.0))
@interface ShaderHostLockObserver : NSObject <SGPlayerStateObserver>
@end
@implementation ShaderHostLockObserver
- (void)playerStateDidReport:(SPTPlayerState *)state {
    // Track, pause and rate changes get their own callback after this report.
    // Only re-arm a timed card if the playhead left its predicted timeline.
    if (!cueClock.sampledAt || ![trackURI isEqual:SGURIString(state.track.URI)] ||
        cueClock.rate != cueRate(state)) return;
    if (SGPortCueMoved(cueClock, CACurrentMediaTime(), SGKaraokePositionMs())) update();
}
- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (selected || SGShaderPortOn()) {
        update();
    }
}
@end

void ShaderHostInstallLockScreen(void) {
    if (@available(iOS 26.0, *)) {
        static ShaderHostLockObserver *observer;
        observer = [ShaderHostLockObserver new];
        SGAddPlayerStateObserver(observer);
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            if (!waitingForMovie || readingPoster) return;
            SGShaderPortCancelLockClip();
            waitingForMovie = NO;
            selected.clipStatus = @"Waiting for foreground";
            restoreArtwork();
        }];
        // An artwork-only fallback has no timer to retry once the lyric source
        // is ready. Restrict lyric wakeups to the card for the current track.
        for (NSString *name in @[SGKaraokeLookupReadyNotification, SGKaraokeLinesKeptNotification,
                                 SGLyricsOffsetsDidChangeNotification, SGLyricsWordTimingDidChangeNotification]) {
            [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (selected.lockStyle && (cueMode || SGFlag(SGKeyShaderPortCardTrace, NO)) &&
                        (!note.object || [note.object isEqual:SGKaraokePlayingTrack()])) update();
                });
            }];
        }
        for (NSString *name in @[SGShaderPortDidChangeNotification, SGShaderPortPaletteReadyNotification,
                                 SGShaderPortRenderFailedNotification, UIApplicationDidBecomeActiveNotification,
                                 UIAccessibilityReduceMotionStatusDidChangeNotification,
                                 NSProcessInfoPowerStateDidChangeNotification, NSProcessInfoThermalStateDidChangeNotification]) {
            [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if ([name isEqual:SGShaderPortDidChangeNotification] && selected &&
                        [note.object isEqual:@(SGShaderPortSpotLockScreen)]) resetTrack(nil, nil);
                    if ([name isEqual:UIApplicationDidBecomeActiveNotification] ||
                        ([name isEqual:SGShaderPortDidChangeNotification] &&
                         [note.object isEqual:@(SGShaderPortSpotLockScreen)])) {
                        artworkChecks = 0;
                        if (!waitingForMovie) triedMovie = NO;
                    }
                    if ([name isEqual:SGShaderPortPaletteReadyNotification] || [name isEqual:UIApplicationDidBecomeActiveNotification] ||
                        [name isEqual:NSProcessInfoPowerStateDidChangeNotification] ||
                        [name isEqual:NSProcessInfoThermalStateDidChangeNotification]) triedMovie = NO;
                    update();
                });
            }];
        }
        [center addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (nativeChoiceChanged()) yieldArtwork();
            });
        }];
        [center addObserverForName:SGNowPlayingInfoDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (waitingForMovie || !SGShaderPortLockPick()) return;
                if (!published || (!hadArtworkSupport && [MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
                    containsObject:MPNowPlayingInfoProperty3x4AnimatedArtwork])) { update(); return; }
                // An artwork-only fallback has no cue timer. Replace it once when
                // matching artwork arrives, ignoring our own metadata writes.
                if (nativeCards && !nativeCards.cover && !selected.cinemaPoster &&
                    [trackURI isEqual:SGURIString(SGPlayerState().track.URI)] && coverFor(SGPlayerState().track)) update();
            });
        }];
        update();
    }
}
