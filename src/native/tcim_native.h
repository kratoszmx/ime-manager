// Shared by probe.m and repair.m: the workspace guard and the engines' dlsym'd option keys.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <sys/stat.h>

// The resolved $TCIM_TASK plus a trailing slash, or nil unless it is an existing $TCIM_WORKSPACES/tcim-*
// path (tcim sets TCIM_WORKSPACES for every tool it starts; unset means refuse).
static NSString *TCIMTaskRoot(void) {
    const char *task = getenv("TCIM_TASK");
    const char *workspaces = getenv("TCIM_WORKSPACES");
    char resolved[PATH_MAX], base[PATH_MAX];
    if (!task || !workspaces || workspaces[0] != '/' || !realpath(task, resolved)) return nil;
    NSString *prefix = [[NSString stringWithUTF8String:(realpath(workspaces, base) ? base : workspaces)] stringByAppendingPathComponent:@"tcim-"];
    NSString *root = [NSString stringWithUTF8String:resolved];
    return [root hasPrefix:prefix] ? [root stringByAppendingString:@"/"] : nil;
}

// PATH with every symlink resolved, including those in the parents of components that do not exist yet
// (stringByResolvingSymlinksInPath leaves those alone). Nil for a dangling symlink, or for "." or ".."
// after a missing component.
static NSString *TCIMResolvedPath(const char *raw) {
    NSString *path = raw ? [NSString stringWithUTF8String:raw] : nil;
    if (!path.length) return nil;
    if (!path.isAbsolutePath) path = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:path];
    NSMutableArray<NSString *> *missing = [NSMutableArray new];
    char resolved[PATH_MAX];
    struct stat entry;
    while (!realpath(path.fileSystemRepresentation, resolved)) {
        NSString *last = path.lastPathComponent;
        if (errno != ENOENT || lstat(path.fileSystemRepresentation, &entry) == 0 ||
            [last isEqual:@"."] || [last isEqual:@".."]) return nil;
        [missing insertObject:last atIndex:0];
        path = path.stringByDeletingLastPathComponent;
    }
    NSString *result = [NSString stringWithUTF8String:resolved];
    for (NSString *component in missing) result = [result stringByAppendingPathComponent:component];
    return result;
}

// PATH resolved, or nil unless it lies inside ROOT (a TCIMTaskRoot value, with its trailing slash).
static NSString *TCIMInside(NSString *root, const char *path) {
    NSString *resolved = TCIMResolvedPath(path);
    return [resolved hasPrefix:root] ? resolved : nil;
}

// A CFString option key the engine library exports; exits 3 if it is missing.
static id TCIMOptionKey(void *library, const char *name) {
    CFStringRef *value = dlsym(library, name);
    if (!value || !*value) exit(3);
    return (__bridge id)*value;
}
