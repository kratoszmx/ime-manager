#import <Foundation/Foundation.h>
#import <Carbon/Carbon.h>

// usage: select_input_source --current | SOURCE_ID
// --current prints "current source=ID mode=MODE" (mode <none> for sources without modes); SOURCE_ID
// selects that exact Text Input Source, then prints the same line.
// Exit: 0, 2 usage, 3 no such source, 4 selection refused.

static void show(void) {
    TISInputSourceRef current = TISCopyCurrentKeyboardInputSource();
    CFStringRef source = TISGetInputSourceProperty(current, kTISPropertyInputSourceID);
    CFStringRef mode = TISGetInputSourceProperty(current, kTISPropertyInputModeID);
    printf("current source=%s mode=%s\n", [(__bridge NSString *)source UTF8String], mode ? [(__bridge NSString *)mode UTF8String] : "<none>");
    CFRelease(current);
}

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc != 2) return 2;
    if (!strcmp(argv[1], "--current")) {
        show();
        return 0;
    }
    NSString *identifier = [NSString stringWithUTF8String:argv[1]];
    CFArrayRef sources = TISCreateInputSourceList((__bridge CFDictionaryRef)@{(__bridge NSString *)kTISPropertyInputSourceID: identifier}, false);
    if (!sources || !CFArrayGetCount(sources)) return 3;
    OSStatus status = TISSelectInputSource((TISInputSourceRef)CFArrayGetValueAtIndex(sources, 0));
    CFRelease(sources);
    show();
    return status == noErr ? 0 : 4;
}}
