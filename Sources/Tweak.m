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
#import <objc/runtime.h>
#import <stdarg.h>
#import <stdio.h>
#import <string.h>
#import <sys/time.h>
#import <time.h>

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

    os_log_with_type(TweakLog(), OS_LOG_TYPE_DEFAULT, "%{public}s", message);
}

// 诊断日志没有历史，监听窗口只能碰运气；把探针的输出追加到 /var/tmp 下的文件，
// 之后再读回来，通知什么时候来都不怕错过。
static void NHFileDiag(const char *format, ...) __attribute__((format(printf, 1, 2)));

static void NHFileDiag(const char *format, ...) {
    char message[1024];
    va_list args;
    va_start(args, format);
    vsnprintf(message, sizeof(message), format, args);
    va_end(args);

    FILE *file = fopen("/var/tmp/shortwave.log", "a");
    if (file == NULL) {
        return;
    }
    struct timeval now;
    gettimeofday(&now, NULL);
    fprintf(file, "%ld.%03ld %s\n", (long)now.tv_sec, (long)(now.tv_usec / 1000), message);
    fclose(file);
}

// 只列键名：抓调用栈或描述整个图案在通知路径上太慢，会让通知显示延迟。
static NSString *NHKeys(CFTypeRef object) {
    if (object == NULL) {
        return @"(null)";
    }
    if (CFGetTypeID(object) != CFDictionaryGetTypeID()) {
        return @"(not a dictionary)";
    }
    CFDictionaryRef dictionary = (CFDictionaryRef)object;
    CFIndex count = CFDictionaryGetCount(dictionary);
    if (count <= 0) {
        return @"{}";
    }
    const void **keys = calloc((size_t)count, sizeof(void *));
    if (keys == NULL) {
        return @"(?)";
    }
    CFDictionaryGetKeysAndValues(dictionary, keys, NULL);
    NSMutableString *summary = [NSMutableString stringWithString:@"{"];
    for (CFIndex index = 0; index < count; index++) {
        char buffer[96] = "";
        if (CFGetTypeID(keys[index]) == CFStringGetTypeID()) {
            CFStringGetCString((CFStringRef)keys[index], buffer, sizeof(buffer), kCFStringEncodingUTF8);
        }
        [summary appendFormat:@"%s%@", buffer, index + 1 < count ? @"," : @""];
    }
    [summary appendString:@"}"];
    free(keys);
    return summary;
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
    NHDiag("PlayWithVibration id=%u looped=%d keys=%s", (unsigned)soundID, (int)looped, NHKeys(pattern).UTF8String);
    NHFileDiag("PlayWithVibration id=%u looped=%d keys=%s", (unsigned)soundID, (int)looped, NHKeys(pattern).UTF8String);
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
    NHDiag("%s(kSystemSoundID_Vibrate)", function);
    NHFileDiag("%s(kSystemSoundID_Vibrate)", function);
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

// WithOptions 的真实调用约定是最后一个参数为 UInt32 flags；之前把它写成
// CFDictionaryRef 虽然 ABI 位宽相同，但会把关键语义误判成指针。
typedef void (*NHPlayWithOptionsProc)(SystemSoundID, void *, void *, void *, UInt32);
static NHPlayWithOptionsProc NHOriginalPlayWithOptions;
static __thread BOOL NHReplacingNotificationSound;
static double NHLastNotificationReplacement;

static double NHNow(void) {
    struct timeval now;
    gettimeofday(&now, NULL);
    return (double)now.tv_sec + (double)now.tv_usec / 1000000.0;
}

static void NHHookedPlayWithOptions(SystemSoundID soundID, void *first, void *second, void *third, UInt32 flags) {
    NHDiag("%s PlayWithOptions id=%u p1=%p p2=%p p3=%p flags=0x%x",
           getprogname(), (unsigned)soundID, first, second, third, (unsigned)flags);
    NHFileDiag("PlayWithOptions id=%u p1=%p p2=%p p3=%p flags=0x%x",
               (unsigned)soundID, first, second, third, (unsigned)flags);

    // 已确认的通知组合：1007 + 0x9。普通系统声音保留提示音，
    // 不再把原来的 alert/vibration flags 交给系统，再补一次短触感。
    if (!NHReplacingNotificationSound && soundID == 1007 && flags == 0x9) {
        double now = NHNow();
        BOOL duplicate = (now - NHLastNotificationReplacement) < 0.20;
        NHLastNotificationReplacement = now;
        NHFileDiag("replace notification id=1007 duplicate=%d", (int)duplicate);
        NHPlayShortTap();
        if (!duplicate && NHOriginalPlaySystemSound != NULL) {
            NHReplacingNotificationSound = YES;
            NHOriginalPlaySystemSound(soundID);
            NHReplacingNotificationSound = NO;
        }
        return;
    }

    if (NHOriginalPlayWithOptions != NULL) {
        NHOriginalPlayWithOptions(soundID, first, second, third, flags);
    }
}

// Objective-C 层探针：ToneLibrary 的 TLAlert 与 CoreHaptics 的引擎是通知
// 触感另外两个可能的入口，这一版只记录有没有被调用。
static void (*NHOriginalAlertPlayWithCompletion)(id, SEL, id);
static void NHHookedAlertPlayWithCompletion(id self, SEL selector, id handler) {
    NHDiag("%s TLAlert playWithCompletionHandler %s", getprogname(),
           object_getClassName(self));
    NHFileDiag("TLAlert playWithCompletionHandler %s", object_getClassName(self));
    if (NHOriginalAlertPlayWithCompletion != NULL) {
        NHOriginalAlertPlayWithCompletion(self, selector, handler);
    }
}

static BOOL (*NHOriginalHapticStart)(id, SEL, NSError **);
static BOOL NHHookedHapticStart(id self, SEL selector, NSError **error) {
    NHDiag("%s CHHapticEngine startAndReturnError", getprogname());
    NHFileDiag("CHHapticEngine startAndReturnError");
    if (NHOriginalHapticStart != NULL) {
        return NHOriginalHapticStart(self, selector, error);
    }
    return NO;
}

static id (*NHOriginalHapticCreatePlayer)(id, SEL, id, NSError **);
static id NHHookedHapticCreatePlayer(id self, SEL selector, id pattern, NSError **error) {
    NHDiag("%s CHHapticEngine createPlayerWithPattern", getprogname());
    NHFileDiag("CHHapticEngine createPlayerWithPattern");
    if (NHOriginalHapticCreatePlayer != NULL) {
        return NHOriginalHapticCreatePlayer(self, selector, pattern, error);
    }
    return nil;
}

static void NHHookMessage(Class cls, SEL selector, IMP replacement, IMP *original, const char *label) {
    if (cls == Nil || selector == NULL || class_getInstanceMethod(cls, selector) == NULL) {
        NHDiag("probe %s: 没有这个方法", label);
        return;
    }
    MSHookMessageEx(cls, selector, replacement, original);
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

    void *withOptions = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSoundWithOptions");
    if (withOptions != NULL) {
        MSHookFunction(withOptions, (void *)NHHookedPlayWithOptions, (void **)&NHOriginalPlayWithOptions);
    }

    Class alertClass = NSClassFromString(@"TLAlert");
    NHHookMessage(alertClass, @selector(playWithCompletionHandler:),
                  (IMP)NHHookedAlertPlayWithCompletion,
                  (IMP *)&NHOriginalAlertPlayWithCompletion, "TLAlert");
    Class hapticClass = NSClassFromString(@"CHHapticEngine");
    NHHookMessage(hapticClass, @selector(startAndReturnError:),
                  (IMP)NHHookedHapticStart,
                  (IMP *)&NHOriginalHapticStart, "CHHapticEngine.start");
    NHHookMessage(hapticClass, @selector(createPlayerWithPattern:error:),
                  (IMP)NHHookedHapticCreatePlayer,
                  (IMP *)&NHOriginalHapticCreatePlayer, "CHHapticEngine.createPlayer");

    // 启动 6 秒后再报一次状态：respring 后 apelin_log_read 的监听窗口能拿到，
    // 用来确认每个 hook 到底装上了没有。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NHDiag("hooks installed: vib=%p ss=%p as=%p ssc=%p asc=%p opts=%p alert=%p haptic=%p",
               NHOriginalPlayWithVibration,
               NHOriginalPlaySystemSound, NHOriginalPlayAlertSound,
               NHOriginalPlaySystemSoundWithCompletion, NHOriginalPlayAlertSoundWithCompletion,
               NHOriginalPlayWithOptions,
               NHOriginalAlertPlayWithCompletion, NHOriginalHapticStart);
        NHFileDiag("loaded %s in %s: vib=%p ss=%p as=%p ssc=%p asc=%p opts=%p alert=%p haptic=%p",
                   APELIN_BUILD_ID, getprogname(),
                   NHOriginalPlayWithVibration,
                   NHOriginalPlaySystemSound, NHOriginalPlayAlertSound,
                   NHOriginalPlaySystemSoundWithCompletion, NHOriginalPlayAlertSoundWithCompletion,
                   NHOriginalPlayWithOptions,
                   NHOriginalAlertPlayWithCompletion, NHOriginalHapticStart);
    });
}