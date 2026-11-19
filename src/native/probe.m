#import "tcim_native.h"

// usage: probe ROOT CORPUS
// Runs each case of CORPUS (JSON list) through TCIM's own Pinyin engine on the copied learned dictionary
// and dynamic model in ROOT (learning/, model/; must sit under $TCIM_TASK), with learning enabled as in
// the app, typing into the app $TCIM_APP_CONTEXT names (default com.apple.TextEdit). A case types each
// prefix step and commits its word, then types INPUT in CONTEXT (default: the committed prefix) and
// prints one JSON line: the ranks of EXPECTED and DEMOTE, the top eight candidates,
// pass (mode first: rank 1; contains: any rank; maxRank caps it) and the engine's candidate metadata.
// The engine's reset keeps conversation history, so a corpus of several cases is refused unless every
// case commits its target (selectExpected, a typing stream); `tcim run` gives each case a fresh copy.
//
// Exit: 0 all passed, 11 some failed, 2 usage, 3 paths, 4 engine libraries, 5 engine creation,
// 6 unexpected engine, 7 corpus, 8 input refused, 9 prefix not committable, 10 target not committable,
// 17 no engine environment, 18 word-frequency learning off, 26/27 prefix word lengths, 28 multi-case
// corpus without selectExpected.

@protocol Candidate <NSObject>
- (void *)mecabraCandidate;
@end
@protocol Parent <NSObject>
- (instancetype)initWithScriptType:(NSUInteger)script inputModeName:(NSString *)name withInputController:(id)controller;
- (id)mecabraEngine;
@end
@protocol Controller <NSObject>
+ (id)sharedInstance;
- (void)setMecabraEngine:(void *)engine forInputMethodType:(NSUInteger)type;
- (void)setApplicationContext:(NSString *)context inputMethodType:(NSUInteger)type;
@end
@protocol Engine <NSObject>
- (BOOL)addInput:(NSString *)input;
- (void)analyzeInput;
- (NSArray *)candidates;
- (void)reset;
- (BOOL)commitCandidate:(id)candidate;
- (void *)pinyinEngine;
- (void)setStringContext:(NSString *)context;
- (id)mecabraEnvironment;
- (void)setMecabraEnvironment:(id)environment;
- (BOOL)adjustsWordFrequency;
- (NSUInteger)currentAnalysisOptions;
@end
@protocol Environment <NSObject>
- (void)setLeftDocumentContext:(NSString *)context;
@end

static const NSUInteger PinyinInputMethodType = 4;

// The candidate's surface text: the <...> after "surface=" in its description, else the whole description.
static NSString *surface(id candidate) {
    NSString *description = [candidate description];
    NSRange start = [description rangeOfString:@"surface=<"];
    if (start.location == NSNotFound) return description;
    NSUInteger from = NSMaxRange(start);
    NSRange end = [description rangeOfString:@">" options:0 range:NSMakeRange(from, description.length - from)];
    return end.location == NSNotFound ? description : [description substringWithRange:NSMakeRange(from, end.location - from)];
}

// Types INPUT one character at a time, analysing after each, as the app does.
static void type(id<Engine> engine, NSString *input) {
    for (NSUInteger i = 0; i < input.length; i++) {
        if (![engine addInput:[input substringWithRange:NSMakeRange(i, 1)]]) {
            fprintf(stderr, "addInput failed\n");
            exit(8);
        }
        [engine analyzeInput];
    }
}

static void setContext(id<Engine> engine, NSString *text) {
    [engine setStringContext:text];
    [(id<Environment>)[engine mecabraEnvironment] setLeftDocumentContext:text];
}

static id candidateWithSurface(id<Engine> engine, NSString *word) {
    for (id candidate in [engine candidates]) {
        if ([surface(candidate) isEqual:word]) return candidate;
    }
    return nil;
}

// Appends the committed prefix word to TOKENS split as the engine segmented it; returns 0 or an exit code.
static int appendTokens(NSMutableArray *tokens, id committed, NSString *word, size_t (*wordCount)(void *),
                        size_t (*wordLength)(void *, size_t)) {
    void *candidate = [(id<Candidate>)committed mecabraCandidate];
    NSUInteger offset = 0;
    for (size_t i = 0; i < wordCount(candidate); i++) {
        NSUInteger length = wordLength(candidate, i);
        if (!length || offset + length > word.length) return 26;
        [tokens addObject:[word substringWithRange:NSMakeRange(offset, length)]];
        offset += length;
    }
    return offset == word.length ? 0 : 27;
}

int main(int argc, char **argv) { @autoreleasepool {
    setbuf(stdout, NULL);
    if (argc != 3) return 2;
    NSString *task = TCIMTaskRoot();
    NSString *root = task ? TCIMInside(task, argv[1]) : nil;
    if (!root) return 3;
    for (NSString *relative in @[@"learning/DynamicPhraseLexicon_zh_Hant_pinyin.db", @"model/zh_Hant-dynamic.lm"]) {
        NSString *path = TCIMResolvedPath([root stringByAppendingPathComponent:relative].fileSystemRepresentation);
        if (!path || ![path hasPrefix:[root stringByAppendingString:@"/"]] || ![NSFileManager.defaultManager fileExistsAtPath:path]) return 3;
    }
    NSArray *cases = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[2]]] options:0 error:nil];
    if (![cases isKindOfClass:NSArray.class] || !cases.count) return 7;
    for (NSDictionary *testCase in cases) {
        if (![testCase isKindOfClass:NSDictionary.class]) return 7;
        if (cases.count > 1 && ![testCase[@"selectExpected"] boolValue]) {
            fprintf(stderr, "uncommitted multi-case corpus: use tcim run, or selectExpected for every case\n");
            return 28;
        }
    }

    if (![[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/CoreChineseEngine.framework"] load]) return 4;
    void *library = dlopen("/usr/lib/libmecabra.dylib", RTLD_NOW);
    if (!library) return 4;
    void *(*create)(CFDictionaryRef) = dlsym(library, "MecabraCreate");
    size_t (*wordCount)(void *) = dlsym(library, "MecabraCandidateGetWordCount");
    size_t (*wordLength)(void *, size_t) = dlsym(library, "MecabraCandidateGetWordLengthAtIndex");
    void (*save)(void *) = dlsym(library, "MecabraSaveLearningDictionaries");
    void (*flush)(void *) = dlsym(library, "MecabraFlushDynamicData");
    if (!create || !wordCount || !wordLength || !save || !flush) return 4;
    NSDictionary *options = @{
        TCIMOptionKey(library, "kMecabraCreationInputMethodTypeKey"): @4,
        TCIMOptionKey(library, "kMecabraCreationCustomLearningDictionaryDirectoryKey"): [root stringByAppendingPathComponent:@"learning"],
        TCIMOptionKey(library, "kMecabraCreationCustomDynamicLanguageModelDirectoryKey"): [root stringByAppendingPathComponent:@"model"],
        TCIMOptionKey(library, "kMecabraCreationLearningEnabledKey"): @YES,
        TCIMOptionKey(library, "kMecabraCreationDynamicLanguageModelEnabledKey"): @YES,
        TCIMOptionKey(library, "kMecabraCreationSyncLearningDataKey"): @NO
    };
    void *native = create((__bridge CFDictionaryRef)options);
    if (!native) return 5;

    // Wrap the native engine in TCIM's own Pinyin engine object, as the app does, typing into the app
    // $TCIM_APP_CONTEXT names (a bundle ID; default com.apple.TextEdit).
    NSString *appContext = NSProcessInfo.processInfo.environment[@"TCIM_APP_CONTEXT"] ?: @"com.apple.TextEdit";
    id<Controller> controller = [(Class<Controller>)NSClassFromString(@"CIMMecabraController") sharedInstance];
    [controller setMecabraEngine:native forInputMethodType:PinyinInputMethodType];
    [controller setApplicationContext:appContext inputMethodType:PinyinInputMethodType];
    id<Parent> pinyin = [(id<Parent>)[NSClassFromString(@"CIMPinyinEngine") alloc] initWithScriptType:1
                                                                                     inputModeName:@"com.apple.inputmethod.TCIM.Pinyin"
                                                                               withInputController:nil];
    id<Engine> engine = [pinyin mecabraEngine];
    if ([engine pinyinEngine] != native) return 6;
    fprintf(stderr, "environment=%s adjusts=%d options=%lu\n", NSStringFromClass([[engine mecabraEnvironment] class]).UTF8String ?: "nil",
            [engine adjustsWordFrequency], (unsigned long)[engine currentAnalysisOptions]);
    if (![engine adjustsWordFrequency]) return 18;
    if (![engine mecabraEnvironment]) {
        id environment = [NSClassFromString(@"TIMecabraEnvironment") new];
        if (!environment) return 17;
        [engine setMecabraEnvironment:environment];
    }

    NSUInteger failures = 0;
    for (NSDictionary *testCase in cases) { @autoreleasepool {
        [engine reset];
        NSMutableString *left = [NSMutableString new];
        NSMutableArray *prefixTokens = [NSMutableArray new];
        for (NSDictionary *step in testCase[@"prefixSteps"]) {
            setContext(engine, left);
            type(engine, step[@"input"]);
            id found = candidateWithSurface(engine, step[@"word"]);
            if (!found || ![engine commitCandidate:found]) {
                fprintf(stderr, "prefix failed: %s\n", [step description].UTF8String);
                return 9;
            }
            int status = appendTokens(prefixTokens, found, step[@"word"], wordCount, wordLength);
            if (status) return status;
            [left appendString:step[@"word"]];
            [engine reset];
        }
        if ([engine pinyinEngine] != native) return 6;

        NSString *context = testCase[@"context"] ?: left;
        setContext(engine, context);
        type(engine, testCase[@"input"]);
        NSArray *candidates = [engine candidates];
        NSMutableArray *top = [NSMutableArray new];
        NSInteger expected = 0, demoted = 0;
        id selected = nil;
        NSString *metadata = @"";
        for (NSUInteger i = 0; i < candidates.count; i++) {
            NSString *text = surface(candidates[i]);
            if (i < 8) [top addObject:text];
            if (!expected && [text isEqual:testCase[@"expected"]]) {
                expected = i + 1;
                selected = candidates[i];
                metadata = [candidates[i] description];
            }
            if (!demoted && [text isEqual:testCase[@"demote"]]) demoted = i + 1;
        }
        BOOL pass = [testCase[@"mode"] isEqual:@"contains"] ? expected > 0 : expected == 1;
        if (testCase[@"maxRank"] && expected > [testCase[@"maxRank"] integerValue]) pass = NO;
        if (!pass) failures++;

        NSDictionary *row = @{@"label": testCase[@"label"] ?: @"", @"context": context, @"prefixTokens": prefixTokens,
                              @"input": testCase[@"input"], @"expected": testCase[@"expected"], @"rank": @(expected),
                              @"demotedRank": @(demoted), @"top": top, @"pass": @(pass), @"metadata": metadata,
                              @"leadingMetadata": candidates.count ? [candidates[0] description] : @""};
        NSData *json = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nil];
        fwrite(json.bytes, 1, json.length, stdout);
        puts("");
        if ([testCase[@"selectExpected"] boolValue]) {
            if (!selected || ![engine commitCandidate:selected]) return 10;
            [engine reset];
            save(native);
            flush(native);
        }
    }}
    [engine reset];
    save(native);
    flush(native);
    fprintf(stderr, "cases=%lu failures=%lu native_matches=yes\n", (unsigned long)cases.count, (unsigned long)failures);
    return failures ? 11 : 0;
}}
