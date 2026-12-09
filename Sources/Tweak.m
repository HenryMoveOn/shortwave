// SPDX-License-Identifier: MIT
//
// 通知短振 — 把系统通知的振动换成一次短促的 Taptic 轻击。
//
// 系统通知的振动（SpringBoard 播放）可能会落到 AudioToolbox 的
// AudioServicesPlaySystemSoundWithVibration 或标准的 kSystemSoundID_Vibrate 路径；
// 这里替换非循环自定义图案，并记录调用栈。通知与来电具体路径仍需设备日志验证。
//
// 带 loop 标记的图案原样放行；实际来电/闹钟是否都带此标记仍待实机日志验证。
#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <os/log.h>
#import <substrate.h>

#import <dlfcn.h>
#import <stdarg.h>
#import <stdio.h>
#import <string.h>
#import <sys/time.h>
#import <time.h>

#define NH_DIAG_PATH "/var/tmp/NotifyHapticDiag.log"

extern void AudioServicesPlaySystemSoundWithVibration(SystemSoundID inSystemSoundID,
                                                      id inUserInfo,
                                                      CFDictionaryRef inVibrationPattern);

static os_log_t TweakLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create(APELIN_PACKAGE_ID, "tweak");
    });
    return log;
}

#pragma mark - 诊断日志（临时，定位通知走哪条路用）

static void NHDiag(const char *format, ...) __attribute__((format(printf, 1, 2)));

static void NHDiag(const char *format, ...) {
    char message[3072];
    va_list args;
    va_start(args, format);
    vsnprintf(message, sizeof(message), format, args);
    va_end(args);

    FILE *file = fopen(NH_DIAG_PATH, "a");
    if (file == NULL) {
        return;
    }
    struct timeval now;
    gettimeofday(&now, NULL);
    struct tm broken;
    time_t seconds = now.tv_sec;
    localtime_r(&seconds, &broken);
    fprintf(file, "%02d:%02d:%02d.%03d %-20s %s\n",
            broken.tm_hour, broken.tm_min, broken.tm_sec, (int)(now.tv_usec / 1000),
            getprogname(), message);
    fclose(file);
}

// 只保留前 14 层，够看出是通知还是来电那条链。
static NSString *NHStack(void) {
    NSArray<NSString *> *symbols = [NSThread callStackSymbols];
    NSUInteger count = MIN(symbols.count, (NSUInteger)14);
    NSMutableString *stack = [NSMutableString string];
    for (NSUInteger index = 1; index < count; index++) {
        [stack appendFormat:@"\n    %@", symbols[index]];
    }
    return stack;
}

static NSString *NHDescribe(CFTypeRef object) {
    if (object == NULL) {
        return @"(null)";
    }
    NSString *description = [(__bridge id)object description];
    if (description.length > 700) {
        description = [[description substringToIndex:700] stringByAppendingString:@"…"];
    }
    return description ?: @"(?)";
}

#pragma mark - 振动图案的识别

// 字典的键都是 CFString；找名称里带 needle 的第一个键。
static CFStringRef NHFindKey(CFDictionaryRef dictionary, const char *needle) {
    if (dictionary == NULL || CFGetTypeID(dictionary) != CFDictionaryGetTypeID()) {
        return NULL;
    }
    CFIndex count = CFDictionaryGetCount(dictionary);
    if (count <= 0) {
        return NULL;
    }
    const void **keys = calloc((size_t)count, sizeof(void *));
    const void **values = calloc((size_t)count, sizeof(void *));
    if (keys == NULL || values == NULL) {
        free(keys);
        free(values);
        return NULL;
    }
    CFDictionaryGetKeysAndValues(dictionary, keys, values);
    CFStringRef found = NULL;
    for (CFIndex index = 0; index < count; index++) {
        if (CFGetTypeID(keys[index]) != CFStringGetTypeID()) {
            continue;
        }
        char buffer[128];
        if (!CFStringGetCString((CFStringRef)keys[index], buffer, sizeof(buffer), kCFStringEncodingUTF8)) {
            continue;
        }
        if (strcasestr(buffer, needle) != NULL) {
            found = (CFStringRef)keys[index];
            break;
        }
    }
    free(keys);
    free(values);
    return found;
}

static BOOL NHIsTruthy(CFTypeRef value) {
    if (value == NULL) {
        return NO;
    }
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        return CFBooleanGetValue((CFBooleanRef)value);
    }
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        int number = 0;
        CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &number);
        return number != 0;
    }
    return NO;
}

// 会一直重复的图案（来电、闹钟）带 loop / Looped 标记，这些不动。
static BOOL NHIsLooped(CFDictionaryRef pattern) {
    CFStringRef loopKey = NHFindKey(pattern, "loop");
    if (loopKey == NULL) {
        return NO;
    }
    CFTypeRef value = CFDictionaryGetValue(pattern, loopKey);
    return NHIsTruthy(value);
}

#pragma mark - 短振

static void NHPlayShortTap(void) {
    static UIImpactFeedbackGenerator *generator;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        generator = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleRigid];
    });
    void (^play)(void) = ^{
        [generator prepare];
        [generator impactOccurred];
    };
    if ([NSThread isMainThread]) {
        play();
    } else {
        dispatch_async(dispatch_get_main_queue(), play);
    }
    NHDiag("  -> 已换成短振");
}

#pragma mark - Hook

static void (*NHOriginalPlayWithVibration)(SystemSoundID, id, CFDictionaryRef);
static void (*NHOriginalPlaySystemSound)(SystemSoundID);
static void (*NHOriginalPlayAlertSound)(SystemSoundID);
static void (*NHOriginalPlaySystemSoundWithCompletion)(SystemSoundID, void (^)(void));
static void (*NHOriginalPlayAlertSoundWithCompletion)(SystemSoundID, void (^)(void));

static void NHHookedPlayWithVibration(SystemSoundID soundID, id userInfo, CFDictionaryRef pattern) {
    BOOL looped = NHIsLooped(pattern);
    NHDiag("PlayWithVibration id=%u looped=%d pattern=%s stack=%s",
           (unsigned)soundID, (int)looped, NHDescribe(pattern).UTF8String, NHStack().UTF8String);
    if (!looped && pattern != NULL) {
        NHPlayShortTap();
        return;
    }
    if (NHOriginalPlayWithVibration != NULL) {
        NHOriginalPlayWithVibration(soundID, userInfo, pattern);
    }
}

// 纯粹播一次振动的调用（kSystemSoundID_Vibrate = 0x0FFF）：这一版只记录，
// 先看清楚通知到底走不走它，再决定要不要替换。
static void NHLoogBareVibration(SystemSoundID soundID, const char *function) {
    if (soundID != kSystemSoundID_Vibrate) {
        return;
    }
    static double lastLogged;
    struct timeval now;
    gettimeofday(&now, NULL);
    double current = (double)now.tv_sec + (double)now.tv_usec / 1000000.0;
    if (current - lastLogged < 0.5) {
        return;
    }
    lastLogged = current;
    NHDiag("%s(kSystemSoundID_Vibrate) stack=%s", function, NHStack().UTF8String);
}

static void NHHookedPlaySystemSound(SystemSoundID soundID) {
    NHLoogBareVibration(soundID, "PlaySystemSound");
    if (NHOriginalPlaySystemSound != NULL) {
        NHOriginalPlaySystemSound(soundID);
    }
}

static void NHHookedPlayAlertSound(SystemSoundID soundID) {
    NHLoogBareVibration(soundID, "PlayAlertSound");
    if (NHOriginalPlayAlertSound != NULL) {
        NHOriginalPlayAlertSound(soundID);
    }
}

static void NHHookedPlaySystemSoundWithCompletion(SystemSoundID soundID, void (^completion)(void)) {
    NHLoogBareVibration(soundID, "PlaySystemSoundWithCompletion");
    if (NHOriginalPlaySystemSoundWithCompletion != NULL) {
        NHOriginalPlaySystemSoundWithCompletion(soundID, completion);
    }
}

static void NHHookedPlayAlertSoundWithCompletion(SystemSoundID soundID, void (^completion)(void)) {
    NHLoogBareVibration(soundID, "PlayAlertSoundWithCompletion");
    if (NHOriginalPlayAlertSoundWithCompletion != NULL) {
        NHOriginalPlayAlertSoundWithCompletion(soundID, completion);
    }
}

__attribute__((constructor)) static void TweakInitialize(void) {
    // Apelin's confirm_loaded looks for this exact marker and build id under
    // the package id's subsystem. Keep the line, and keep it public.
    os_log(TweakLog(), "ApelinLoaded %{public}s in %{public}s", APELIN_BUILD_ID, getprogname());
    NHDiag("=== loaded build %s in %s ===", APELIN_BUILD_ID, getprogname());

    MSHookFunction((void *)AudioServicesPlaySystemSound,
                   (void *)NHHookedPlaySystemSound,
                   (void **)&NHOriginalPlaySystemSound);
    MSHookFunction((void *)AudioServicesPlayAlertSound,
                   (void *)NHHookedPlayAlertSound,
                   (void **)&NHOriginalPlayAlertSound);
    MSHookFunction((void *)AudioServicesPlaySystemSoundWithCompletion,
                   (void *)NHHookedPlaySystemSoundWithCompletion,
                   (void **)&NHOriginalPlaySystemSoundWithCompletion);
    MSHookFunction((void *)AudioServicesPlayAlertSoundWithCompletion,
                   (void *)NHHookedPlayAlertSoundWithCompletion,
                   (void **)&NHOriginalPlayAlertSoundWithCompletion);
    MSHookFunction((void *)AudioServicesPlaySystemSoundWithVibration,
                   (void *)NHHookedPlayWithVibration,
                   (void **)&NHOriginalPlayWithVibration);

    NHDiag("hooks installed: vib=%p ss=%p as=%p ssc=%p asc=%p",
           NHOriginalPlayWithVibration,
           NHOriginalPlaySystemSound, NHOriginalPlayAlertSound,
           NHOriginalPlaySystemSoundWithCompletion, NHOriginalPlayAlertSoundWithCompletion);
}