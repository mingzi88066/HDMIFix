// HDMIFix
// 修复 iOS 连接 HDMI / 外接显示屏后，部分 App（美团、MeloNX 等）整体黑屏的问题。
//
// 原理：
//   接上外接显示后，iOS 会把当前屏幕标记为 "captured"（被捕获），
//   并把外接屏放进 +[UIScreen screens]。
//   不少 App（防录屏保护、模拟器渲染、视频播放器）一旦检测到
//   isCaptured == YES 或 screens.count > 1，就会挂上黑色保护层 /
//   把渲染目标切到外接屏，于是主屏就黑了。
//   本 tweak 在目标 App 进程内把这些判断全部伪装成"单屏、未被捕获"。
//
// 适用：iOS 15.0 ~ 17.x，rootless 越狱（Dopamine 3.x / palera1n rootless）

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <substrate.h>

#pragma mark - 配置

static BOOL gFakeNotCaptured = YES;      // 伪装：屏幕没有被捕获/录屏
static BOOL gHideExternalScreen = YES;   // 伪装：只有一块主屏
static BOOL gDisableExternalPlayback = YES; // 关闭 AVPlayer 外接播放分支

static NSDictionary *HDMILoadConfig(void) {
    NSArray<NSString *> *paths = @[
        @"/var/jb/var/mobile/Library/Preferences/com.mingzi.hdmifix.plist",
        @"/var/mobile/Library/Preferences/com.mingzi.hdmifix.plist",
    ];
    for (NSString *p in paths) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if (d.count) return d;
    }
    return nil;
}

static BOOL HDMIReadFlag(NSDictionary *cfg, NSString *key, BOOL fallback) {
    id v = cfg[key];
    return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : fallback;
}

#pragma mark - 组 1：伪装"未被捕获"

%group NoCapture

%hook UIScreen
- (BOOL)isCaptured { return NO; }
- (id)mirroredScreen { return nil; }
%end

%hook NSNotificationCenter
- (void)postNotificationName:(NSString *)name object:(id)object userInfo:(NSDictionary *)userInfo {
    if ([name isEqualToString:@"UIScreenCapturedDidChangeNotification"]) return;
    %orig;
}
- (void)postNotificationName:(NSString *)name object:(id)object {
    if ([name isEqualToString:@"UIScreenCapturedDidChangeNotification"]) return;
    %orig;
}
%end

%end

#pragma mark - 组 2：伪装"只有一块主屏"

%group NoExternal

%hook UIScreen
+ (NSArray *)screens {
    UIScreen *main = [UIScreen mainScreen];
    return main ? @[ main ] : @[];
}
%end

%hook UIWindow
- (void)setScreen:(UIScreen *)screen {
    UIScreen *main = [UIScreen mainScreen];
    %orig(main ?: screen);
}
%end

%end

#pragma mark - 组 3：关闭 AVPlayer 外接播放

%group AVFix

%hook AVPlayer
- (BOOL)allowsExternalPlayback { return NO; }
- (void)setAllowsExternalPlayback:(BOOL)allows { %orig(NO); }
- (BOOL)isExternalPlaybackActive { return NO; }
- (void)setUsesExternalPlaybackWhileExternalScreenIsActive:(BOOL)v { %orig(NO); }
%end

%end

#pragma mark - 私有方法兜底

static BOOL HDMIAlwaysNO(id self, SEL _cmd) { return NO; }

static void HDMIHookPrivateBool(Class cls, const char *name) {
    if (!cls) return;
    SEL sel = sel_registerName(name);
    if (!class_getInstanceMethod(cls, sel)) return;
    MSHookMessageEx(cls, sel, (IMP)HDMIAlwaysNO, NULL);
}

#pragma mark - 初始化

%ctor {
    @autoreleasepool {
        NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";

        // SpringBoard / 系统壳进程不动，避免影响真正的外接屏输出
        if ([bid isEqualToString:@"com.apple.springboard"] ||
            [bid isEqualToString:@"com.apple.SpringBoard"] ||
            [bid isEqualToString:@"com.apple.backboardd"]) {
            return;
        }

        NSDictionary *cfg = HDMILoadConfig();
        gFakeNotCaptured = HDMIReadFlag(cfg, @"fakeNotCaptured", YES);
        gHideExternalScreen = HDMIReadFlag(cfg, @"hideExternalScreen", YES);
        gDisableExternalPlayback = HDMIReadFlag(cfg, @"disableExternalPlayback", YES);

        if (gFakeNotCaptured) {
            %init(NoCapture);
            // 部分 App 走私有 getter
            HDMIHookPrivateBool(objc_getClass("UIScreen"), "_isCaptured");
            HDMIHookPrivateBool(objc_getClass("UIApplication"), "_isCaptured");
        }

        if (gHideExternalScreen) {
            %init(NoExternal);
        }

        if (gDisableExternalPlayback && objc_getClass("AVPlayer")) {
            %init(AVFix);
        }
    }
}
