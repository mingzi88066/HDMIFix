// HDMIFix
// 修复 iOS 连接 HDMI / 外接显示屏后，部分 App（美团、MeloNX 等）主屏黑屏的问题。
//
// 有两类完全不同的成因，本 tweak 两路都管：
//
//  A. 防录屏型（美团这类）：
//     接上外接屏后 UIScreen.isCaptured == YES，App 以为自己正在被录制，
//     挂上黑色保护层。
//     → 伪装 isCaptured / 屏蔽 capturedDidChange 通知。
//
//  B. 专属外接屏型（MeloNX 这类模拟器 / 播放器）：
//     App 在 Info.plist 里声明了
//       UIWindowSceneSessionRoleExternalDisplay
//       UIWindowSceneSessionRoleExternalDisplayNonInteractive
//     系统就会为它创建一个独立的 external UIWindowScene，App 把游戏画面
//     渲染到那块屏上，手机主 scene 只剩黑底。
//     → 让 external scene 的 delegate 不接管（不建 window），
//       并让 connectedScenes / UIScreen.screens 都看不到外接屏。
//
// 适用：iOS 15.0 ~ 17.x，rootless 越狱（Dopamine 3.x / palera1n rootless）

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <substrate.h>
#import <string.h>
#import <stdlib.h>

#pragma mark - 配置

static BOOL gFakeNotCaptured = YES;         // 伪装：屏幕没有被捕获/录屏
static BOOL gHideExternalScreen = YES;      // 伪装：只有一块主屏
static BOOL gBlockExternalScene = YES;      // 不让 external scene 接管画面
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

#pragma mark - 组 3：隔离 external scene

%group SceneFix

%hook UIApplication
- (NSSet *)connectedScenes {
    NSSet *all = %orig;
    NSMutableSet *filtered = [NSMutableSet setWithCapacity:all.count];
    for (UIScene *scene in all) {
        NSString *role = scene.session.role;
        if (role && [role hasPrefix:@"UIWindowSceneSessionRoleExternalDisplay"]) continue;
        [filtered addObject:scene];
    }
    return filtered;
}
%end

%end

static void HDMINoopSceneConnect(id self, SEL _cmd, UIScene *scene,
                                 UISceneSession *session, UISceneConnectionOptions *options) {
    NSLog(@"[HDMIFix] blocked external scene delegate: %@",
          NSStringFromClass(object_getClass(self)));
}

// 把名字里带 ExternalDisplay / ExternalScene 的 scene delegate 全部改成空实现，
// 让它不去构建那个"专属外接屏画面"。
static void HDMIDisableExternalSceneDelegates(void) {
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;

    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return;
    count = objc_getClassList(classes, count);

    SEL sel = @selector(scene:willConnectToSession:options:);
    int hit = 0;

    for (int i = 0; i < count; i++) {
        Class cls = classes[i];
        const char *name = class_getName(cls);
        if (!name) continue;
        if (!strstr(name, "ExternalDisplay") && !strstr(name, "ExternalScene")) continue;

        Method m = class_getInstanceMethod(cls, sel);
        if (!m) continue;

        method_setImplementation(m, (IMP)HDMINoopSceneConnect);
        hit++;
        NSLog(@"[HDMIFix] patched scene delegate: %s", name);
    }

    free(classes);
    if (hit) NSLog(@"[HDMIFix] patched %d external scene delegate(s)", hit);
}

#pragma mark - 组 4：关闭 AVPlayer 外接播放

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

        if ([bid isEqualToString:@"com.apple.springboard"] ||
            [bid isEqualToString:@"com.apple.SpringBoard"] ||
            [bid isEqualToString:@"com.apple.backboardd"]) {
            return;
        }

        NSDictionary *cfg = HDMILoadConfig();
        gFakeNotCaptured = HDMIReadFlag(cfg, @"fakeNotCaptured", YES);
        gHideExternalScreen = HDMIReadFlag(cfg, @"hideExternalScreen", YES);
        gBlockExternalScene = HDMIReadFlag(cfg, @"blockExternalScene", YES);
        gDisableExternalPlayback = HDMIReadFlag(cfg, @"disableExternalPlayback", YES);

        if (gFakeNotCaptured) {
            %init(NoCapture);
            HDMIHookPrivateBool(objc_getClass("UIScreen"), "_isCaptured");
            HDMIHookPrivateBool(objc_getClass("UIApplication"), "_isCaptured");
        }

        if (gHideExternalScreen) {
            %init(NoExternal);
        }

        if (gBlockExternalScene) {
            %init(SceneFix);
            HDMIDisableExternalSceneDelegates();
            // Swift 的 delegate 类可能稍后才注册，启动完成时再扫一遍
            [[NSNotificationCenter defaultCenter]
             addObserverForName:UIApplicationDidFinishLaunchingNotification
                         object:nil
                          queue:nil
                     usingBlock:^(NSNotification *note) {
                HDMIDisableExternalSceneDelegates();
            }];
        }

        if (gDisableExternalPlayback && objc_getClass("AVPlayer")) {
            %init(AVFix);
        }
    }
}
