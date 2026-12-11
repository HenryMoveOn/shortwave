// 一次性探针：直接调用 AudioServicesPlaySystemSoundWithVibration，
// 用 os_log 标记 + AudioToolbox 自身的校验报错，确认振动图案格式在本机是否被接受。
// 只用于本机验证，验证完即删除。
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <os/log.h>
#import <unistd.h>

extern void AudioServicesPlaySystemSoundWithVibration(SystemSoundID inSystemSoundID,
                                                      id inUserInfo,
                                                      CFDictionaryRef inVibrationPattern);

static void probe(const char *tag, NSDictionary *pattern) {
    os_log(OS_LOG_DEFAULT, "VIBPROBE begin %{public}s", tag);
    AudioServicesPlaySystemSoundWithVibration(kSystemSoundID_Vibrate, nil,
                                              (__bridge CFDictionaryRef)pattern);
    usleep(900 * 1000);
    os_log(OS_LOG_DEFAULT, "VIBPROBE end %{public}s", tag);
}

int main(void) {
    @autoreleasepool {
        sleep(5);
        os_log(OS_LOG_DEFAULT, "VIBPROBE start");
        // 1) 系统自带的“振动”声，作为对照：正常应该长振一下。
        probe("baseline-kSystemSoundID_Vibrate", @{ @"VibePattern": @[@YES, @0.5, @NO] });
        // 2) 无效图案（只有浮点），看是否被 AudioToolbox 拒绝。
        probe("invalid-floatonly", @{ @"VibePattern": @[@0.1], @"Intensity": @1.0 });
        // 3) bool/float 交替。
        probe("boolfloat-YES-0.08-NO-0.04",
              @{ @"VibePattern": @[ @YES, @0.08, @NO, @0.04 ], @"Intensity": @1.0 });
        os_log(OS_LOG_DEFAULT, "VIBPROBE done");
    }
    return 0;
}