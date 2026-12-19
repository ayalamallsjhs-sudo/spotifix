// Adapted from SpyGdev/Clover for Spotifix on 2026-12-15. GPL-3.0, see README.md.
// The library loads bundled shaders and local imports.
// Plain Foundation; no Metal here, so the settings page can list files the engine never compiled.
#import "SGShaderPort.h"
#import "Core/SGCore.h"
#import "Core/SGFileHash.h"
#import <CommonCrypto/CommonDigest.h>

@implementation SGPortShaderParam
@end
@implementation SGPortShader
- (BOOL)usesSceneVideo {
    return self.spot == SGShaderPortSpotPlayer && self.workshop && [self.manifest[@"sceneClip"] isEqual:@YES];
}
@end
@implementation SGShaderPortFeed
@end

static NSArray<SGPortShader *> *sg_library;
static NSSet<NSString *> *sg_retired;
NSNotificationName const SGShaderPortDidChangeNotification = @"SGShaderPortDidChange";
NSNotificationName const SGShaderPortPaletteReadyNotification = @"SGShaderPortPaletteReady";
NSNotificationName const SGShaderPortArtworkReadyNotification = @"SGShaderPortArtworkReady";

BOOL SGShaderPortOn(void) {
    return SGFlag(SGKeyShaderPort, NO);
}

SGPortShader *SGShaderPortLockPick(void) {
    if (@available(iOS 26.0, *)) {
        SGPortShader *pick = SGShaderPortOn() ? SGShaderPortPick(SGShaderPortSpotLockScreen) : nil;
        // Keep the checkmark on Match Player even as the active card changes.
        if ([pick.identifier isEqual:@"builtin:match"]) {
            SGPortShader *player = SGShaderPortPick(SGShaderPortSpotPlayer);
            NSString *target = nil;
            if (player.cinemaPoster) target = [@"cinema:" stringByAppendingString:player.identifier];
            else if (player.builtInPrism) target = player.identifier;
            else if (player.collection.length) target = [@"album:" stringByAppendingString:player.collection];
            // Return a stable library object. Pending artwork requests check
            // identity before publishing after a track or style change.
            if (target) for (SGPortShader *card in SGShaderPortLibrary()) {
                if (card.spot == SGShaderPortSpotLockScreen && !card.problem &&
                    [card.identifier isEqual:target]) return card;
            }
        }
        return pick;
    }
    return nil;
}

NSString *SGPortCardDigest(NSData *data) {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *result = [NSMutableString stringWithCapacity:2 * sizeof(digest)];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [result appendFormat:@"%02x", digest[i]];
    return result;
}

BOOL SGPortUsesWebLayout(SGPortShader *pick) {
    NSString *css = pick.lockStyle[@"css"];
    return [css isKindOfClass:NSString.class] && css.length && pick.webLayoutPreference.length &&
        SGFlag(pick.webLayoutPreference, NO);
}

void SGShaderPortChanged(void) {
    [NSNotificationCenter.defaultCenter postNotificationName:SGShaderPortDidChangeNotification object:nil];
}

static NSString *const currentFolder = @"CloverShaders";
static NSString *const legacyFolder = @"ChromaShaders";

static NSURL *localRoot(NSString *name) {
    static NSURL *documents;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        documents = [NSURL fileURLWithPath:paths.firstObject isDirectory:YES];
    });
    return [documents URLByAppendingPathComponent:name isDirectory:YES];
}

NSString *SGShaderPortImportDir(void) {
    NSString *dir = localRoot(currentFolder).path;
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&error])
        SGLog(@"shader port: cannot create import folder: %@", error);
    return dir;
}

static NSArray<NSURL *> *shaderRoots(void) {
    NSMutableOrderedSet *roots = [NSMutableOrderedSet orderedSet];
    NSURL *resources = SGResourceBundle().resourceURL;
    NSURL *app = NSBundle.mainBundle.resourceURL;
    NSArray *names = @[legacyFolder, currentFolder];
    for (NSString *name in names) {
        if (resources) [roots addObject:[resources URLByAppendingPathComponent:name isDirectory:YES].URLByResolvingSymlinksInPath];
        if (app) [roots addObject:[app URLByAppendingPathComponent:name isDirectory:YES].URLByResolvingSymlinksInPath];
    }
    for (NSString *name in names) [roots addObject:localRoot(name)];
    return roots.array;
}

// The Fonts folder that card drawing reads family files from, e.g. Fonts/syne/Syne.ttf.
NSURL *SGShaderPortFontsRoot(void) {
    for (NSURL *root in shaderRoots()) {
        NSURL *fonts = [root URLByAppendingPathComponent:@"Fonts" isDirectory:YES];
        BOOL directory = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:fonts.path isDirectory:&directory] && directory) return fonts;
    }
    return nil;
}

NSArray<NSURL *> *SGShaderPortFontFiles(void) {
    NSMutableDictionary *files = [NSMutableDictionary dictionary];
    for (NSURL *root in shaderRoots()) {
        NSURL *fonts = [root URLByAppendingPathComponent:@"Fonts" isDirectory:YES];
        for (NSURL *url in [NSFileManager.defaultManager enumeratorAtURL:fonts includingPropertiesForKeys:nil
            options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil]) {
            if ([@[@"ttf", @"otf"] containsObject:url.pathExtension.lowercaseString])
                files[url.lastPathComponent.lowercaseString] = url;
        }
    }
    return files.allValues;
}

static SGShaderPortSpot spotOfFolder(NSString *folder) {
    if ([folder isEqualToString:@"Player"]) return SGShaderPortSpotPlayer;
    if ([folder isEqualToString:@"TabBar"]) return SGShaderPortSpotTabBar;
    if ([folder isEqualToString:@"Lyrics"]) return SGShaderPortSpotLyrics;
    if ([folder isEqualToString:@"LockScreen"]) return SGShaderPortSpotLockScreen;
    return SGShaderPortSpotPlayer;
}

// A number out of the sidecar's dict, tolerating NSNumbers and strings alike.
static float sidecarFloat(NSDictionary *dict, NSString *key, float fallback) {
    id value = dict[key];
    float result = [value respondsToSelector:@selector(doubleValue)] ? (float)[value doubleValue] : fallback;
    return isfinite(result) ? result : fallback;
}

// The sidecar's params, read tolerantly: anything that is not a dict with an id is skipped.
static NSArray<SGPortShaderParam *> *paramsFromArray(NSArray *array) {
    NSMutableArray<SGPortShaderParam *> *params = [NSMutableArray array];
    NSUInteger next = 0;
    for (NSDictionary *dict in array) {
        if (![dict isKindOfClass:[NSDictionary class]]) continue;
        NSString *identifier = [dict[@"id"] ?: dict[@"identifier"] description];
        if (identifier.length == 0 || identifier.length > 128 || params.count >= 32) continue;
        SGPortShaderParam *param = [[SGPortShaderParam alloc] init];
        param.identifier = identifier;
        param.label = [dict[@"label"] description] ?: identifier;
        param.slot = [dict[@"slot"] respondsToSelector:@selector(integerValue)] ? [dict[@"slot"] integerValue] : next;
        param.color = [dict[@"type"] isEqual:@"color"];
        param.toggle = [dict[@"type"] isEqual:@"toggle"];
        if (param.slot > (param.color ? 29 : 31)) continue;
        next = param.slot + (param.color ? 3 : 1);
        param.minimum = sidecarFloat(dict, @"min", sidecarFloat(dict, @"minimum", 0));
        param.maximum = sidecarFloat(dict, @"max", sidecarFloat(dict, @"maximum", 1));
        param.step = sidecarFloat(dict, @"step", 0.01);
        param.value = sidecarFloat(dict, @"default", sidecarFloat(dict, @"defaultValue", (param.minimum + param.maximum) / 2));
        if (param.color) {
            unsigned rgb = 0;
            NSString *hex = [[dict[@"default"] description] stringByReplacingOccurrencesOfString:@"#" withString:@""];
            if (hex.length == 6) [[NSScanner scannerWithString:hex] scanHexInt:&rgb];
            param.value = rgb;
            param.maximum = 0xffffff;
        }
        NSArray *options = dict[@"options"];
        if ([options isKindOfClass:[NSArray class]]) {
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (id option in options) [names addObject:[option description]];
            param.options = names;
            if (names.count) param.maximum = names.count-1;
            if ([dict[@"default"] isKindOfClass:NSString.class] && [names containsObject:dict[@"default"]])
                param.value = [names indexOfObject:dict[@"default"]];
            if (!dict[@"default"] && !dict[@"defaultValue"]) param.value = param.minimum;
        }
        if (param.color || param.toggle || param.options.count) param.minimum = 0;
        if (param.toggle) param.maximum = 1;
        if (param.minimum > param.maximum) continue;
        param.value = fminf(param.maximum, fmaxf(param.minimum, param.value));
        param.initial = param.value;
        [params addObject:param];
    }
    return params;
}

SGPortShader *SGShaderPortRead(NSURL *url, SGShaderPortSpot folderSpot) {
    NSError *error = nil;
    BOOL package = [url.pathExtension.lowercaseString isEqual:@"json"];
    NSString *source = package ? nil : [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:&error];
    NSString *stem = url.lastPathComponent.stringByDeletingPathExtension;
    if (!package && source.length == 0) {
        SGPortShader *broken = [[SGPortShader alloc] init];
        broken.identifier = [@"file:" stringByAppendingString:stem];
        broken.name = stem;
        broken.spot = folderSpot;
        broken.problem = error.localizedDescription ?: @"The file could not be read.";
        return broken;
    }

    SGPortShader *shader = [[SGPortShader alloc] init];
    shader.identifier = [@"file:" stringByAppendingString:stem];
    shader.name = stem;
    shader.spot = folderSpot;
    shader.source = source;

    // The sidecar, next to the file: <stem>.json. It is JSON, so it has to go through
    // NSJSONSerialization — dictionaryWithContentsOfURL: is a property-list reader and returns nil.
    NSURL *sidecar = [url.URLByDeletingLastPathComponent URLByAppendingPathComponent:[stem stringByAppendingString:@".json"]];
    NSDictionary *meta = nil;
    NSData *metaData = [NSData dataWithContentsOfURL:package ? url : sidecar];
    if (metaData) {
        id parsed = [NSJSONSerialization JSONObjectWithData:metaData options:0 error:NULL];
        if ([parsed isKindOfClass:[NSDictionary class]]) meta = parsed;
        else shader.problem = @"Invalid JSON sidecar.";
    }
    NSDictionary *body = [meta[@"shader"] isKindOfClass:NSDictionary.class] ? meta[@"shader"] : meta;
    if (package) {
        NSDictionary *style = meta[@"style"];
        if ([style isKindOfClass:NSDictionary.class]) {
            shader.spot = SGShaderPortSpotLockScreen;
            if (![style[@"engine"] isEqual:@1] || ![style[@"id"] isKindOfClass:NSString.class] || ![style[@"id"] length] ||
                ![style[@"css"] isKindOfClass:NSString.class] || ![style[@"css"] length] ||
                [style[@"css"] containsString:@"<"] || [style[@"css"] length] > 131072 ||
                ([style[@"template"] isKindOfClass:NSString.class] && [style[@"template"] length] > 32768)) {
                shader.problem = @"Invalid or unsupported Lock Screen style.";
                return shader;
            }
            shader.identifier = [@"style:" stringByAppendingString:style[@"id"]];
            shader.name = [style[@"name"] description] ?: stem;
            shader.lockStyle = style;
            // A replacement file can reuse a style ID. Require a fresh opt-in if its contents change.
            shader.webLayoutPreference = [@"spotifyglass.shaderport.lockscreen.web." stringByAppendingString:SGDataSHA256(metaData)];
            return shader;
        }
        if (![body[@"msl"] isKindOfClass:NSString.class]) {
            if (!meta || meta[@"shader"] || body[@"msl"] || body[@"manifest"]) {
                shader.problem = @"Invalid package or missing generated Metal source.";
                return shader;
            }
            return nil; // ordinary .metal sidecar
        }
        source = shader.source = body[@"msl"];
        shader.workshop = YES;
        if ([body[@"id"] isKindOfClass:NSString.class] && [body[@"id"] length])
            shader.identifier = [@"workshop:" stringByAppendingString:body[@"id"]];
        meta = [body[@"manifest"] isKindOfClass:NSDictionary.class] ? body[@"manifest"] : body;
        if ([body[@"name"] isKindOfClass:NSString.class]) shader.name = body[@"name"];
    }
    shader.manifest = meta;
    shader.scale = fminf(1, fmaxf(.2, sidecarFloat(meta, @"scale", 1)));
    shader.fps = fminf(120, fmaxf(1, sidecarFloat(meta, @"fps", 60)));
    shader.backgroundScale = fminf(1, fmaxf(.125, sidecarFloat(meta, @"backgroundScale", 1)));
    shader.linePass = [source containsString:@"chromaLineVertex"] && [source containsString:@"chromaLineFragment"];
    NSDictionary *passes = [body[@"passes"] isKindOfClass:NSDictionary.class] ? body[@"passes"] : nil;
    shader.backgroundPass = shader.linePass && sidecarFloat(passes, @"background", [source containsString:@"chromaBackgroundVertex"]) != 0;
    if (meta) {
        NSString *name = [meta[@"name"] description];
        if (name.length) shader.name = name;
        NSString *kind = [[meta[@"kind"] description] lowercaseString];
        if ([kind isEqualToString:@"player"]) shader.spot = SGShaderPortSpotPlayer;
        else if ([kind isEqual:@"bar"] || [kind isEqualToString:@"tabbar"] || [kind isEqualToString:@"tab_bar"]) shader.spot = SGShaderPortSpotTabBar;
        else if ([kind isEqualToString:@"lyrics"] || [kind isEqualToString:@"lyric"]) shader.spot = SGShaderPortSpotLyrics;
        else if ([kind isEqualToString:@"lockscreen"] || [kind isEqualToString:@"lock_screen"]) shader.spot = SGShaderPortSpotLockScreen;
        else if (kind.length) shader.problem = @"Unknown shader kind.";
        id params = meta[@"params"];
        if ([params isKindOfClass:[NSArray class]]) shader.params = paramsFromArray(params);
    }
    if (shader.linePass) shader.spot = SGShaderPortSpotLyrics;
    if (sidecarFloat(meta, @"contract", 1) != 1) shader.problem = @"Unsupported shader contract.";
    if ([meta[@"images"] isKindOfClass:NSArray.class]) {
        NSMutableDictionary *files = [NSMutableDictionary dictionary];
        NSMutableArray *missing = [NSMutableArray array];
        NSURL *folder = url.URLByDeletingLastPathComponent;
        for (NSDictionary *image in meta[@"images"]) {
            if (![image isKindOfClass:NSDictionary.class]) continue;
            NSString *file = image[@"file"];
            NSNumber *slot = image[@"slot"];
            if (![file isKindOfClass:NSString.class] || !file.length || ![file.lastPathComponent isEqual:file] ||
                [file hasPrefix:@"."] || ![slot isKindOfClass:NSNumber.class] || slot.unsignedIntegerValue >= 4) {
                shader.problem = @"Invalid image slot or filename.";
                break;
            }
            NSString *packageID = [body[@"id"] description];
            if (![packageID.lastPathComponent isEqual:packageID] || [packageID hasPrefix:@"."]) packageID = stem;
            NSMutableArray *roots = [NSMutableArray arrayWithObject:folder];
#if TARGET_OS_IOS
            // Prefer the assets packaged alongside this version of the scene.
            for (NSString *name in @[currentFolder, legacyFolder])
                [roots addObject:[localRoot(name) URLByAppendingPathComponent:@"Player" isDirectory:YES]];
#endif
            for (NSURL *base in roots) {
                for (NSString *dir in @[packageID,stem,@""]) {
                    NSURL *candidate = [[base URLByAppendingPathComponent:dir] URLByAppendingPathComponent:file];
                    if ([candidate checkResourceIsReachableAndReturnError:nil]) { files[slot] = candidate; break; }
                }
                if (files[slot]) break;
            }
            if (!files[slot]) [missing addObject:file];
        }
        shader.imageFiles = files;
        if (missing.count) shader.problem = [@"Missing images: " stringByAppendingString:[missing componentsJoinedByString:@", "]];
    }
    for (SGPortShaderParam *p in shader.params) {
        p.preference = [NSString stringWithFormat:@"spotifyglass.shaderport.param.%ld.%@.%@", (long)shader.spot, shader.identifier, p.identifier];
        NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:p.preference];
        if ([saved isKindOfClass:NSNumber.class]) p.value = fminf(p.maximum, fmaxf(p.minimum, saved.floatValue));
    }

    // A shader with no entry point is kept but marked, so the picker can say why it will not run.
    if (![source containsString:@"fragment"]) shader.problem = @"No fragment function in the file.";
    else if (![source containsString:@"vertex"]) shader.problem = @"No vertex function in the file (the shader must bring its own).";
    return shader;
}

// Two refracting glass bands. Both phases close at six seconds, so the
// silent Lock Screen movie loops and stays reusable across track changes.
static SGPortShader *prism(SGShaderPortSpot spot) {
    SGPortShader *shader = [SGPortShader new];
    shader.builtInPrism = YES;
    shader.name = @"Prism";
    shader.fps = 30;
    shader.scale = 0.75;
    shader.identifier = @"builtin:prism";
    shader.spot = spot;
    shader.source =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct Uniforms { float time, aspect, bass; };\n"
         "struct Out { float4 position [[position]]; float2 uv; };\n"
         "vertex Out port_vertex(uint i [[vertex_id]]) {\n"
         "    float2 p = float2((i << 1) & 2, i & 2);\n"
         "    return { float4(p * 2 - 1, 0, 1), p };\n"
         "}\n"
         "float gleam(float d) { return 1.0f / (1.0f + d*d); }\n"
         "float3 glassArc(float2 p, float t, float fold, float pulse) {\n"
         "    float2 q = float2(.81f*p.x + .585f*p.y, .81f*p.y - .585f*p.x);\n"
         "    q.y += fold * (.11f*sin(t + q.x*3.1f) - .12f*q.x);\n"
         "    q *= float2(1.04f, 1.83f + fold*.25f*cos(t));\n"
         "    float radius = length(q);\n"
         "    float2 n = q / max(.001f, radius);\n"
         "    float u = n.x * cos(t) + n.y * sin(t);\n"
         "    float v = n.x*n.y;\n"
         "    float edge = radius - (.494f + fold * .105f*v + .012f*pulse);\n"
         "    float wall = .035f + .19f*(.5f + v) + .044f*u;\n"
         "    float inner = edge + wall;\n"
         "    float split = .002f + .013f*u*u;\n"
         "    float3 cold = float3(.028f,.42f,1.1f);\n"
         "    float3 hot = float3(1.28f,.265f,.054f);\n"
         "    float3 tint = mix(cold, hot, smoothstep(-.58f,.55f,fold*n.x + u*.52f));\n"
         "    float3 fringe = cold*gleam(108.f*(edge - split)) + hot*gleam(117.f*(edge + split));\n"
         "    float spec = gleam(4.8f*(u-.21f)) + .6f*gleam(7.f*(u+.82f));\n"
         "    float shell = smoothstep(-.025f,.0f,inner)*(1.f-smoothstep(-.005f,.02f,edge));\n"
         "    float light = shell*(.07f+.6f*spec) + .34f*gleam(14.f*edge) + .25f*gleam(23.f*inner);\n"
         "    float3 ray = tint*(light + .68f*gleam(122.f*inner)) + .45f*fringe;\n"
         "    ray += (tint + .52f) * (.9f*gleam(184.f*edge) + .48f*gleam(160.f*(inner-.018f)))*(.22f+spec);\n"
         "    float lens = inner - wall*(.54f + .39f*fold*n.y);\n"
         "    float3 iris = mix(float3(.36f,.09f,1.f),float3(.02f,.95f,1.f),.5f+.5f*n.x);\n"
         "    ray += iris * shell * (.24f + spec) * (gleam(142.f*lens)+.35f*gleam(98.f*(lens+.015f)));\n"
         "    ray += (tint+.48f)*2.75f*gleam(240.f*edge)*gleam(9.f*(u+.82f));\n"
         "    return ray * (.28f+.68f*spec+.25f*(1.f-n.y*n.y));\n"
         "}\n"
         "fragment float4 port_fragment(Out in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {\n"
         "    float t = u.time * 1.04719755f;\n"
         "    float2 p = in.uv - float2(.5f, .506f);\n"
         "    float aspect = clamp(u.aspect,.4f,4.f);\n"
         "    p *= float2(max(1.f,aspect), max(1.f,1.f/aspect));\n"
         "    if (aspect > 1.35f) p *= float2(1.08f/aspect,.31f);\n"
         "    float beat = clamp(u.bass, 0.f, 1.f);\n"
         "    float3 light = glassArc(p,t,1.f,beat) + .67f*glassArc(p*1.19f,-t+.92f,-1.f,beat);\n"
         "    light *= 1.25f + .25f*beat;\n"
         "    float3 rgb = float3(.012f,.015f,.035f) + light / (.68f * light + .91f);\n"
         "    return float4(rgb, .84f);\n"
         "}\n";
    return shader;
}

NSString *SGShaderPortCollectionTitle(NSString *folder) {
    if ([folder isEqual:@"Messages"]) return SGL(@"settings.lockscreen.lyrics_layout.choice.messages", @"Messages");
    if ([folder isEqual:@"Newspaper"]) return SGL(@"settings.clover.newspaper", @"Newspaper");
    if ([folder isEqual:@"Duotone"]) return SGL(@"settings.clover.duotone", @"Duotone");
    if ([folder isEqual:@"Sci-Fi"]) return SGL(@"settings.clover.scifi", @"Sci-Fi");
    if ([folder isEqual:@"After Dark"]) return SGL(@"settings.clover.after_dark", @"After Dark");
    if ([folder isEqual:@"Drama & Suspense"]) return SGL(@"settings.clover.drama", @"Drama & Suspense");
    if ([folder isEqual:@"Animation"]) return SGL(@"settings.clover.animation", @"Animation");
    if ([folder isEqual:@"Listening Room"]) return SGL(@"settings.clover.listening_room", @"Listening Room");
    if ([folder isEqual:@"Atmospheres"]) return SGL(@"settings.clover.atmospheres", @"Atmospheres");
    if ([folder isEqual:@"Typography"]) return SGL(@"settings.clover.typography", @"Typography");
    if ([folder isEqual:@"Visualizers"]) return SGL(@"settings.clover.visualizers", @"Visualizers");
    return folder;
}

static SGPortShader *lyricsCard(void) {
    SGPortShader *card = [SGPortShader new];
    card.name = SGL(@"settings.clover.card", @"Synced lyrics card");
    card.identifier = @"builtin:lyrics";
    card.spot = SGShaderPortSpotLockScreen;
    card.lockStyle = @{@"album":@"Sleeve", @"font":@"AvenirNext-Bold", @"align":@"center"};
    return card;
}

static SGPortShader *albumCard(NSString *collection, NSString *font, NSString *align) {
    SGPortShader *card = lyricsCard();
    card.name = SGShaderPortCollectionTitle(collection);
    card.identifier = [@"album:" stringByAppendingString:collection];
    card.collection = SGL(@"settings.clover.card", @"Synced lyrics card");
    card.lockStyle = @{@"album":collection, @"font":font, @"align":align};
    return card;
}

static NSArray<NSURL *> *contents(NSURL *folder) {
    NSError *error = nil;
    NSArray *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folder includingPropertiesForKeys:nil
        options:NSDirectoryEnumerationSkipsHiddenFiles error:&error];
    if (!items) SGLog(@"shader port: cannot scan %@: %@", folder.lastPathComponent, error);
    return items;
}

static void collect(NSURL *folder, BOOL root, NSString *bundleFolder, NSSet<NSString *> *oldStyles,
                    NSMutableDictionary<NSString *, SGPortShader *> *byID) {
    if (!folder || ![NSFileManager.defaultManager fileExistsAtPath:folder.path]) return;
    for (NSURL *item in [contents(folder) sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent compare:b.lastPathComponent];
    }]) {
        if (item.hasDirectoryPath) {
            if (root && ![item.lastPathComponent isEqual:@"Fonts"]) collect(item, NO, bundleFolder, oldStyles, byID);
            continue;
        }
        NSString *ext = item.pathExtension.lowercaseString;
        if (![ext isEqual:@"metal"] && ![ext isEqual:@"json"]) continue;
        if ([ext isEqual:@"json"] && [NSFileManager.defaultManager fileExistsAtPath:
            [item.URLByDeletingPathExtension URLByAppendingPathExtension:@"metal"].path]) continue;
        SGPortShader *shader = SGShaderPortRead(item, root ? SGShaderPortSpotPlayer : spotOfFolder(folder.lastPathComponent));
        if (!shader) continue;
        // An app upgrade can leave old packaged CSS cards beside the new
        // resources. Never apply this filter to a user's Documents folder.
        if (shader.lockStyle && [oldStyles containsObject:shader.identifier]) continue;
        NSString *key = [NSString stringWithFormat:@"%ld:%@", (long)shader.spot, shader.identifier];
        // Existing Workshop imports keep their settings and update the bundled
        // entry in place. Never list the same scene twice or lose its grouping.
        SGPortShader *previous = byID[key];
        if (previous && !previous.problem && shader.problem) continue;
        // An older manual import shouldn't hide a revised bundled scene.
        // Unversioned effects still follow the ordinary local override rule.
        if (previous.film && !previous.problem && sidecarFloat(previous.manifest, @"revision", 0) >
            sidecarFloat(shader.manifest, @"revision", 0)) continue;
        BOOL cinema = [bundleFolder isEqual:legacyFolder] && !root && shader.spot == SGShaderPortSpotPlayer;
        BOOL workshop = [bundleFolder isEqual:currentFolder] && shader.spot == SGShaderPortSpotPlayer;
        shader.collection = cinema ? folder.lastPathComponent : workshop ? @"Workshop" : previous.collection;
        if (shader.spot == SGShaderPortSpotLyrics) {
            if ([bundleFolder isEqual:@"SpotifixLyrics"]) {
                shader.collection = @"Spotifix";
                shader.bundledLyricVisualiser = YES;
            }
            else if ([bundleFolder isEqual:currentFolder]) shader.collection = @"Workshop";
        }
        if (shader.lockStyle && !bundleFolder) shader.collection = nil;
        shader.film = cinema ? item.lastPathComponent.stringByDeletingPathExtension : previous.film;
        byID[key] = shader;
    }
}

// The catalog and its poster paths come exclusively from the resource bundle.
// Resolve after collecting imports so a newer copy keeps the same card.
static void addCinemaCards(NSMutableArray<SGPortShader *> *library, NSURL *folder, NSDictionary *catalog) {
    NSMutableSet *retired = [NSMutableSet setWithArray:catalog[@"retired"] ?: @[]];
    for (SGPortShader *player in library.copy) {
        // An imported copy always takes precedence over a retired stock choice.
        if (!player.problem &&
            ((player.spot == SGShaderPortSpotPlayer && [player.identifier hasPrefix:@"workshop:"]) ||
             (player.spot == SGShaderPortSpotLockScreen && [player.identifier hasPrefix:@"style:"])))
            [retired removeObject:player.identifier];
        if (player.spot != SGShaderPortSpotPlayer) continue;
        if ([player.collection isEqual:@"Workshop"])
            player.collection = catalog[@"workshop"][player.identifier] ?: player.collection;
        if (!player.film) continue;
        NSMutableDictionary *style = [catalog[@"cinema"][player.identifier] mutableCopy];
        NSString *file = style[@"poster"];
        if (!file.length) continue;
        NSURL *poster = [folder URLByAppendingPathComponent:file];
        if (![poster checkResourceIsReachableAndReturnError:nil]) continue;
        player.cinemaPoster = poster;
        style[@"poster"] = poster;
        SGPortShader *card = lyricsCard();
        card.identifier = [@"cinema:" stringByAppendingString:player.identifier];
        card.collection = player.collection;
        card.name = player.name;
        card.film = player.film;
        card.cinemaPoster = poster;
        card.lockStyle = style;
        [library addObject:card];
    }
    sg_retired = retired.copy;
}

static void scan(void) {
    NSMutableDictionary *byID = [NSMutableDictionary dictionary];
    NSURL *resources = SGResourceBundle().resourceURL.URLByResolvingSymlinksInPath;
    NSURL *folder = [resources URLByAppendingPathComponent:@"CinemaCards" isDirectory:YES];
    NSData *data = [NSData dataWithContentsOfURL:[folder URLByAppendingPathComponent:@"catalog.json"]];
    NSDictionary *catalog = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![catalog isKindOfClass:NSDictionary.class]) catalog = @{};
    NSDictionary *editions = catalog[@"editions"];
    NSMutableSet *oldStyles = [NSMutableSet setWithArray:catalog[@"retired"] ?: @[]];
    // Reuse the original selection IDs. A valid manual import with that ID
    // can still replace the native edition below.
    for (NSString *identifier in editions) {
        NSDictionary *style = editions[identifier];
        SGPortShader *card = lyricsCard();
        card.identifier = identifier;
        card.name = SGShaderPortCollectionTitle(style[@"album"]);
        card.collection = SGL(@"settings.clover.classics", @"Classics");
        card.lockStyle = style;
        byID[[NSString stringWithFormat:@"%ld:%@", (long)card.spot, identifier]] = card;
        [oldStyles addObject:identifier];
    }
    collect([resources URLByAppendingPathComponent:@"SpotifixLyrics" isDirectory:YES],
            YES, @"SpotifixLyrics", nil, byID);
    for (NSURL *root in shaderRoots()) {
        BOOL bundled = [root.URLByDeletingLastPathComponent.path isEqual:resources.path];
        BOOL local = [root.path isEqual:localRoot(root.lastPathComponent).path];
        collect(root, YES, bundled ? root.lastPathComponent : nil, local ? nil : oldStyles, byID);
    }
    NSMutableArray<SGPortShader *> *library = [byID.allValues mutableCopy];
    addCinemaCards(library, folder, catalog);
    [library addObjectsFromArray:@[albumCard(@"Listening Room", @"AvenirNext-Bold", @"left"),
                                   albumCard(@"Atmospheres", @"Georgia-Bold", @"center"),
                                   albumCard(@"Typography", @"HelveticaNeue-Bold", @"left"),
                                   albumCard(@"Visualizers", @"AvenirNext-DemiBold", @"center")]];
    [library sortUsingComparator:^NSComparisonResult(SGPortShader *a, SGPortShader *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
    SGLog(@"shader port: %lu library effects", (unsigned long)library.count);
    SGPortShader *match = lyricsCard();
    match.name = SGL(@"settings.clover.match", @"Match Player");
    match.identifier = @"builtin:match";
    sg_library = [@[prism(SGShaderPortSpotPlayer), prism(SGShaderPortSpotTabBar),
                    prism(SGShaderPortSpotLyrics), match, lyricsCard(), prism(SGShaderPortSpotLockScreen)] arrayByAddingObjectsFromArray:library];
}

void SGShaderPortReloadLibrary(void) {
    scan();
    SGShaderPortChanged();
}

NSArray<SGPortShader *> *SGShaderPortLibrary(void) {
    if (!sg_library) scan();
    return sg_library ?: @[];
}

NSArray<SGPortShader *> *SGShaderPortShadersForSpot(SGShaderPortSpot spot) {
    return [SGShaderPortLibrary() filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"spot == %ld AND problem == NIL", (long)spot]];
}

// The picks are read straight from the defaults each time: the settings page writes them live.
static NSString *pickKey(SGShaderPortSpot spot) {
    switch (spot) {
        case SGShaderPortSpotPlayer: return SGKeyShaderPortPlayer;
        case SGShaderPortSpotTabBar: return SGKeyShaderPortTabBar;
        case SGShaderPortSpotLyrics: return SGKeyShaderPortLyrics;
        case SGShaderPortSpotLockScreen: return SGKeyShaderPortLockScreen;
    }
}

NSString *SGShaderPortPickIdentifier(SGShaderPortSpot spot) {
    NSString *picked = SGString(pickKey(spot));
    if (!picked.length) return @"off";
    if ((spot == SGShaderPortSpotPlayer && [picked hasPrefix:@"workshop:"]) ||
        (spot == SGShaderPortSpotLockScreen && [picked hasPrefix:@"style:"])) {
        if (!sg_library) scan();
        if ([sg_retired containsObject:picked])
            return spot == SGShaderPortSpotLockScreen ? @"builtin:lyrics" : @"off";
    }
    return picked;
}

SGPortShader *SGShaderPortPick(SGShaderPortSpot spot) {
    NSString *picked = SGShaderPortPickIdentifier(spot);
    if ([picked isEqualToString:@"off"]) return nil;
    for (SGPortShader *shader in SGShaderPortLibrary())
        if (shader.spot == spot && !shader.problem && [shader.identifier isEqualToString:picked]) return shader;
    return nil;
}

NSString *SGShaderPortPickName(SGShaderPortSpot spot) {
    NSString *picked = SGShaderPortPickIdentifier(spot);
    if ([picked isEqualToString:@"off"]) return SGL(@"common.off", @"Off");
    for (SGPortShader *shader in SGShaderPortLibrary())
        if (shader.spot == spot && [shader.identifier isEqualToString:picked]) return shader.name;
    return [picked stringByAppendingString:@" (missing)"];
}

void SGShaderPortSetPick(SGShaderPortSpot spot, NSString *identifier) {
    // Compare against storage, so explicitly selecting a fallback also
    // replaces a retired ID if it is imported again later.
    NSString *key = pickKey(spot);
    NSString *saved = SGString(key);
    if (![(saved.length ? saved : @"off") isEqual:(identifier.length ? identifier : @"off")]) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        if (identifier.length) [defaults setObject:identifier forKey:key];
        else [defaults removeObjectForKey:key];
        SGPrefsChanged();
    }
    // Retapping a selection can also repair a host that missed a previous layout.
    [NSNotificationCenter.defaultCenter postNotificationName:SGShaderPortDidChangeNotification object:@(spot)];
}
