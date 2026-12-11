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

// 一次“短促有力”的触感。用系统自带的触感音 1520（pop，强）而不是 UIImpactFeedbackGenerator：
// 后者在 SpringBoard 这种非前台宿主里常常哑掉；1520 走的是 AudioServices，
// 只要 SpringBoard 能放声音就一定能振，并且是单次、几十毫秒的短触感。
// 1519 是同族的 peek（更弱），需要更轻时再换。
static const SystemSoundID NHShortTapSoundID = 1520;

static void (*NHOriginalPlaySystemSound)(SystemSoundID);

static void NHPlayShortTap(void) {
    if (NHOriginalPlaySystemSound != NULL) {
        NHOriginalPlaySystemSound(NHShortTapSoundID);
    } else {
        AudioServicesPlaySystemSound(NHShortTapSoundID);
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

// 反汇编确认的调用约定：AudioServicesPlaySystemSoundWithOptions(x0 = soundID,
// x1 = 选项字典 CFDictionaryRef（可为 NULL）, x2 = 第三参数，恒为 0)。
// AudioServicesPlaySystemSound / PlayAlertSound 都尾跳到 WithOptions(id, NULL, NULL)；
// 通知走的正是 WithOptions(1007, NULL, NULL)，此时 options 为 NULL，系统用 1007 号音
// 自带的默认振动（就是那段长振）。private 的 AudioServicesPlaySystemSoundWithVibration
// 只是把 (userInfo, pattern) 填进选项字典再调 WithOptions，所以只要给通知换上一份
// “单脉冲”振动图案，声音照常播放、默认长振被替换掉。
//
// 振动图案是遗留格式（AudioToolbox 里 verifyLegacyPattern 的报错可证）：
// VibePattern 必须是 bool / Float32 交替对（开/关 + 时长秒），Intensity 为强度。
typedef void (*NHPlayWithOptionsProc)(SystemSoundID, void *, void *);
static NHPlayWithOptionsProc NHOriginalPlayWithOptions;
static __thread BOOL NHReplacingNotificationSound;
static double NHLastNotificationReplacement;

static double NHNow(void) {
    struct timeval now;
    gettimeofday(&now, NULL);
    return (double)now.tv_sec + (double)now.tv_usec / 1000000.0;
}

// 一次短促有力的单脉冲：先振 80ms，再静 40ms，图案停在“关”的状态，不会循环。
static NSDictionary *NHShortVibrationPattern(void) {
    return @{
        @"VibePattern": @[ @YES, @0.08, @NO, @0.04 ],
        @"Intensity": @1.0,
    };
}

static void NHHookedPlayWithOptions(SystemSoundID soundID, void *options, void *second) {
    // 我们主动调用 WithVibration 时，它内部会再次进入 WithOptions，直接放行避免递归。
    if (NHReplacingNotificationSound) {
        if (NHOriginalPlayWithOptions != NULL) {
            NHOriginalPlayWithOptions(soundID, options, second);
        }
        return;
    }

    NHDiag("%s PlayWithOptions id=%u opt=%p arg2=%p", getprogname(),
           (unsigned)soundID, options, second);

    // 通知：1007 号声音，且没有携带选项字典（就是普通播放、会带默认长振）。
    if (soundID == 1007 && options == NULL) {
        NSDictionary *pattern = NHShortVibrationPattern();
        if (NHOriginalPlayWithVibration != NULL) {
            // 声音照常播放；系统给这颗音配的默认长振动被这份图案顶掉（本机实测：
            // 声音在，振动没了——正好当作“抑制默认振动”的手段）。
            NHReplacingNotificationSound = YES;
            NHOriginalPlayWithVibration(soundID, nil, (__bridge CFDictionaryRef)pattern);
            NHReplacingNotificationSound = NO;
        } else if (NHOriginalPlayWithOptions != NULL) {
            NHOriginalPlayWithOptions(soundID, options, second);
        }
        // 一次通知会连着发两次 1007（相隔约 15ms），两条都要照常放声音，
        // 所以只对“补一次短触感”限频，不能直接丢掉整条调用。
        double now = NHNow();
        if ((now - NHLastNotificationReplacement) >= 0.30) {
            NHLastNotificationReplacement = now;
            NHPlayShortTap();
        }
        return;
    }

    if (NHOriginalPlayWithOptions != NULL) {
        NHOriginalPlayWithOptions(soundID, options, second);
    }
}

// Objective-C 层探针：ToneLibrary 的 TLAlert 与 CoreHaptics 的引擎是通知
// 触感另外两个可能的入口，这一版只记录有没有被调用。
static void (*NHOriginalAlertPlayWithCompletion)(id, SEL, id);
static void NHHookedAlertPlayWithCompletion(id self, SEL selector, id handler) {
    NHDiag("%s TLAlert playWithCompletionHandler %s", getprogname(),
           object_getClassName(self));
    if (NHOriginalAlertPlayWithCompletion != NULL) {
        NHOriginalAlertPlayWithCompletion(self, selector, handler);
    }
}

static BOOL (*NHOriginalHapticStart)(id, SEL, NSError **);
static BOOL NHHookedHapticStart(id self, SEL selector, NSError **error) {
    NHDiag("%s CHHapticEngine startAndReturnError", getprogname());
    if (NHOriginalHapticStart != NULL) {
        return NHOriginalHapticStart(self, selector, error);
    }
    return NO;
}

static id (*NHOriginalHapticCreatePlayer)(id, SEL, id, NSError **);
static id NHHookedHapticCreatePlayer(id self, SEL selector, id pattern, NSError **error) {
    NHDiag("%s CHHapticEngine createPlayerWithPattern", getprogname());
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
    });
}