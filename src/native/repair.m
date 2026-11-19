#import "tcim_native.h"
#include <math.h>

// usage: repair ROOT dump OUTPUT
//        repair ROOT resolve WORDS.json OUTPUT
//        repair ROOT lower|prefer|support PLAN.json OUTPUT
// PLAN.json: {"word": W, "entries": [{"seq": [TOKEN, ..., W], "count": N}]}; a TOKEN is a word, [ID], <s> or </s>.
//   lower: count 0 (or a floor N >= 0: lower only down to N), sequence ends with word (or word </s>). prefer: floor 1..4096, same ending, <=3 tokens.
//   support: floor 1, <=2 tokens (word ignored).
// ROOT and OUTPUT must sit under $TCIM_TASK ($TCIM_WORKSPACES/tcim-*); never point at live data.
// $TCIM_STATIC_TOKENS, when set, names a JSON object {"word": id} of static token IDs the system model
// must have (exit 21 on a mismatch, 22 if the file is unreadable); their IDs and counts join the report.

static NSString *taskRoot;
static NSString *isolatedPath(const char *path) {
    NSString *resolved = TCIMInside(taskRoot, path);
    if (!resolved) exit(3);
    return resolved;
}

int main(int argc, char **argv) { @autoreleasepool {
    taskRoot = TCIMTaskRoot();
    if (!taskRoot) return 3;
    if (argc < 4) return 2;
    NSString *mode = [NSString stringWithUTF8String:argv[2]];
    BOOL readOnly = [@[@"dump", @"resolve"] containsObject:mode];
    if (![@[@"dump", @"resolve", @"prefer", @"lower", @"support"] containsObject:mode]) return 2;
    if (argc != ([mode isEqual:@"dump"] ? 4 : 5)) return 2;
    NSString *root = isolatedPath(argv[1]);
    NSString *output = isolatedPath(argv[[mode isEqual:@"dump"] ? 3 : 4]);
    NSString *directory = TCIMInside([root stringByAppendingString:@"/"], [root stringByAppendingPathComponent:@"model"].fileSystemRepresentation);
    if (!directory) return 3;
    void *library = dlopen("/System/Library/PrivateFrameworks/LanguageModeling.framework/LanguageModeling", RTLD_NOW);
    if (!library) return 4;
    void *(*create)(CFDictionaryRef) = dlsym(library, "LMLanguageModelCreate");
    CFStringRef (*modelPath)(void *) = dlsym(library, "LMLanguageModelCopyDynamicModelBundlePath");
    uint32_t (*token)(void *, CFStringRef, uint64_t) = dlsym(library, "LMLanguageModelGetTokenIDForString");
    float (*count)(void *, const uint32_t *, size_t) = dlsym(library, "LMLanguageModelGetUsageCount");
    void (*increment)(void *, uint32_t, uint32_t, const uint32_t *, size_t) = dlsym(library, "LMLanguageModelIncrementUsageCount");
    void (*decrement)(void *, uint32_t, uint32_t, const uint32_t *, size_t) = dlsym(library, "LMLanguageModelDecrementUsageCount");
    void (*flush)(void *, BOOL) = dlsym(library, "LMLanguageModelFlushDynamicData");
    void (*dump)(void *, CFURLRef, CFURLRef) = dlsym(library, "LMLanguageModelDumpDynamicData");
    void (*release)(void *) = dlsym(library, "LMLanguageModelRelease");
    if (!create || !modelPath || !token || !count || !increment || !decrement || !flush || !dump || !release) return 4;
    NSDictionary *options = @{
        TCIMOptionKey(library, "kLMLanguageModelLocaleKey"): @"zh_Hant",
        TCIMOptionKey(library, "kLMLanguageModelCustomDynamicResourceDirectoryKey"): directory,
        TCIMOptionKey(library, "kLMLanguageModelAdaptationEnabledKey"): @YES
    };
    void *model = create((__bridge CFDictionaryRef)options);
    if (!model) return 5;
    // realpath, not stringByResolvingSymlinksInPath: that one strips /private, so a workspace under /tmp
    // or the system temporary folder would never match its own resolved root.
    NSString *actualPath = TCIMResolvedPath([CFBridgingRelease(modelPath(model)) fileSystemRepresentation]);
    if (![actualPath hasPrefix:[directory stringByAppendingString:@"/"]]) return 6;
    // Static IDs of the system zh_Hant model, when given; a mismatch means an unexpected model.
    NSDictionary *expectedTokens = @{};
    const char *staticTokens = getenv("TCIM_STATIC_TOKENS");
    if (staticTokens && *staticTokens) {
        NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:staticTokens]];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![parsed isKindOfClass:NSDictionary.class]) return 22;
        for (id word in parsed) {
            if (![word isKindOfClass:NSString.class] || ![parsed[word] isKindOfClass:NSNumber.class]) return 22;
        }
        expectedTokens = parsed;
    }
    for (NSString *word in expectedTokens) {
        if (token(model, (__bridge CFStringRef)word, 0) != [expectedTokens[word] unsignedIntValue]) return 21;
    }
    id input = nil;
    if (![mode isEqual:@"dump"]) {
        NSData *data = [NSData dataWithContentsOfFile:isolatedPath(argv[3])];
        if (!data) return 7;
        input = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    }
    if ([mode isEqual:@"resolve"] && ![input isKindOfClass:NSArray.class]) return 7;
    NSArray *entries = nil;
    uint32_t target = 0;
    if (!readOnly) {
        if (![input isKindOfClass:NSDictionary.class] || ![input[@"entries"] isKindOfClass:NSArray.class]) return 7;
        entries = input[@"entries"];
        if (![mode isEqual:@"support"]) {
            if (![input[@"word"] isKindOfClass:NSString.class]) return 7;
            target = token(model, (__bridge CFStringRef)input[@"word"], 0);
            if (!target) return 9;
        }
    }
    NSUInteger changed = 0;
    for (NSDictionary *entry in entries) {
        if (![entry isKindOfClass:NSDictionary.class]) return 8;
        NSArray *sequence = entry[@"seq"];
        NSNumber *requested = entry[@"count"];
        if (![sequence isKindOfClass:NSArray.class] || sequence.count == 0 || sequence.count > 32 || ![requested isKindOfClass:NSNumber.class]) return 8;
        float goal = requested.floatValue;
        if (!isfinite(goal)) return 8;
        uint32_t tokens[32];
        for (NSUInteger i = 0; i < sequence.count; i++) {
            NSString *word = sequence[i];
            if (![word isKindOfClass:NSString.class]) return 9;
            if ([word isEqual:@"<s>"]) tokens[i] = 1;
            else if ([word isEqual:@"</s>"]) tokens[i] = 2;
            else if ([word hasPrefix:@"["] && [word hasSuffix:@"]"]) {
                NSString *number = [word substringWithRange:NSMakeRange(1, word.length - 2)];
                NSScanner *scanner = [NSScanner scannerWithString:number];
                unsigned long long parsed = 0;
                if (![scanner scanUnsignedLongLong:&parsed] || !scanner.isAtEnd || parsed == 0 || parsed > UINT32_MAX) return 9;
                tokens[i] = (uint32_t)parsed;
            } else tokens[i] = token(model, (__bridge CFStringRef)word, 0);
            if (!tokens[i]) return 9;
        }
        uint32_t last = tokens[sequence.count - 1];
        BOOL lowering = [mode isEqual:@"lower"];
        BOOL supporting = [mode isEqual:@"support"];
        // A sequence targets the word when it ends with it, or with it followed by </s>.
        BOOL endsWithTarget = last == target || (last == 2 && sequence.count > 1 && tokens[sequence.count - 2] == target);
        if (supporting ? goal != 1 || sequence.count > 2
            : lowering ? goal < 0 || !endsWithTarget
            : goal < 1 || goal > 4096 || !endsWithTarget || sequence.count > 3) return 10;
        float original = count(model, tokens, sequence.count);
        NSUInteger attempts = 0;
        while (lowering ? count(model, tokens, sequence.count) > goal : count(model, tokens, sequence.count) + 0.01f < goal) {
            if (++attempts > 10000) return 19;
            float previous = count(model, tokens, sequence.count);
            if (lowering) decrement(model, 0, last, tokens, sequence.count - 1);
            else increment(model, 0, last, tokens, sequence.count - 1);
            float current = count(model, tokens, sequence.count);
            if (lowering ? current >= previous : current <= previous) {fprintf(stderr,"no_progress mode=%s seq=%s previous=%g current=%g\n",mode.UTF8String,sequence.description.UTF8String,previous,current);return 20;}
        }
        if (fabsf(count(model, tokens, sequence.count) - original) > 0.00001f) changed++;
    }
    if (!readOnly) flush(model, YES);
    NSMutableDictionary *ids = [NSMutableDictionary new];
    NSMutableArray *words = [NSMutableArray arrayWithArray:[mode isEqual:@"resolve"] ? input : expectedTokens.allKeys];
    if ([input isKindOfClass:NSDictionary.class] && [input[@"word"] isKindOfClass:NSString.class]) [words addObject:input[@"word"]];
    for (NSString *word in words) {
        if (![word isKindOfClass:NSString.class]) return 9;
        uint32_t identifier = token(model, (__bridge CFStringRef)word, 0);
        if (!identifier && ![mode isEqual:@"resolve"]) return 9;
        ids[word] = @{@"id": @(identifier), @"count": identifier ? @(count(model, &identifier, 1)) : @0};
    }
    if (![NSFileManager.defaultManager createDirectoryAtPath:output withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil]) return 15;
    dump(model, (__bridge CFURLRef)[NSURL fileURLWithPath:output isDirectory:YES], NULL);
    NSData *json = [NSJSONSerialization dataWithJSONObject:ids options:NSJSONWritingSortedKeys error:nil];
    fwrite(json.bytes, 1, json.length, stdout); puts("");
    fprintf(stderr, "mode=%s entries=%lu changed=%lu isolated_model=yes\n", mode.UTF8String, (unsigned long)entries.count, (unsigned long)changed);
    release(model);
    return 0;
}}
