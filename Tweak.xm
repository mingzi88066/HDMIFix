// HDMIFix 1.2.0
// 修复 iOS 连接 HDMI / 外接显示屏后，部分 App（美团、MeloNX 等）主屏黑屏。
//
// 两类成因：
//  A. 防录屏型（美团）：isCaptured == YES → 挂黑遮罩
//  B. 专属外接屏型（MeloNX）：声明 UIWindowSceneSessionRoleExternalDisplay，
//     系统给 App 另开 external scene，App 把唯一的 Metal 视图搬到那块屏，
//     主屏 showView 被置 false，于是手机黑、显示器有画面。
//
// 1.2.0 重点：
//  1) 拦截 -application:configurationForConnectingSceneSession:options:，
//     对 external role 返回不带 delegate 的配置 —— 这是 UIKit 创建 scene 前
//     唯一的可控入口，比替换 delegate 方法更早、更可靠。
//  2) 强化 Swift delegate 扫描（%ctor / didFinishLaunching / 延迟补扫）。
//  3) 注入自检：首次启动弹窗 + 写日志文件，直接看出 hook 是否命中。
//
// 适用：iOS 15.0 ~ 17.x，rootless 越狱

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <string.h>
#import <stdlib.h>
#import <stdarg.h>

#pragma mark - 配置

static BOOL gFakeNotCaptured = YES;
static BOOL gHideExternalScreen = YES;
static BOOL gBlockExternalScene = YES;
static BOOL gDisableExternalPlayback = YES;
static BOOL gShowSelfCheck = YES;

static int gSceneDelegateHits = 0;
static BOOL gSceneConfigInstalled = NO;
static char gHitClassNames[1024] = {0};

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

#pragma mark - 日志

static void HDMILogv(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSLog(@"[HDMIFix] %@", msg);

    static NSString *logPath = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = @"/var/jb/var/mobile/Library/Logs";
        if (![[NSFileManager defaultManager] fileExistsAtPath:dir]) {
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil];
        }
        logPath = [dir stringByAppendingPathComponent:@"HDMIFix.log"];
    });
    if (!logPath) return;

    @synchronized (logPath) {
        NSData *line = [[msg stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (fh) {
            @try { [fh seekToEndOfFile]; [fh writeData:line]; }
            @catch (NSException *e) { }
            [fh closeFile];
        } else {
            [line writeToFile:logPath atomically:YES];
        }
    }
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

#pragma mark - 3.1 拦截 scene 配置（核心）

static UISceneConfiguration *(*gOrigSceneConfig)(id, SEL, UIApplication *, UISceneSession *, UISceneConnectionOptions *);

static UISceneConfiguration *HDMIConfigFromInfoPlist(NSString *role) {
    NSDictionary *manifest = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIApplicationSceneManifest"];
    NSDictionary *cfgs = [manifest isKindOfClass:[NSDictionary class]] ? manifest[@"UISceneConfigurations"] : nil;
    id entryList = [cfgs isKindOfClass:[NSDictionary class]] ? cfgs[role] : nil;
    NSDictionary *entry = nil;
    if ([entryList isKindOfClass:[NSArray class]] && [(NSArray *)entryList count] > 0) {
        entry = [(NSArray *)entryList firstObject];
    }

    NSString *name = [entry isKindOfClass:[NSDictionary class]] ? entry[@"UISceneConfigurationName"] : nil;
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc]
                                 initWithName:name.length ? name : role
                                    sessionRole:role];

    NSString *clsName = [entry isKindOfClass:[NSDictionary class]] ? entry[@"UISceneDelegateClassName"] : nil;
    if (clsName.length) {
        Class cls = NSClassFromString(clsName);
        if (cls) cfg.delegateClass = cls;
    }
    return cfg;
}

static UISceneConfiguration *HDMISceneConfigForSession(id self, SEL _cmd,
                                                       UIApplication *app,
                                                       UISceneSession *session,
                                                       UISceneConnectionOptions *opts) {
    NSString *role = session.role ?: @"";

    if ([role hasPrefix:@"UIWindowSceneSessionRoleExternalDisplay"]) {
        HDMILogv(@"intercept scene config: role=%@ -> blocked (no delegate)", role);
        UISceneConfiguration *cfg = [[UISceneConfiguration alloc]
                                     initWithName:@"HDMIFixBlocked"
                                        sessionRole:role];
        // 不给 delegate，UIKit 就没有对象去建 external window，
        // MeloNX 的 Air.shared.connected 会一直是 false，主屏保持渲染。
        return cfg;
    }

    if (gOrigSceneConfig) {
        return gOrigSceneConfig(self, _cmd, app, session, opts);
    }
    return HDMIConfigFromInfoPlist(role);
}

// 找到当前 App 的 AppDelegate 类（Swift 类名形如 "MeloNX.AppDelegate"）
static Class HDMIFindAppDelegateClass(void) {
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return Nil;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return Nil;
    count = objc_getClassList(classes, count);

    NSString *exe = [[NSBundle mainBundle] executablePath].lastPathComponent;
    NSString *prefix = exe.length ? [exe stringByAppendingString:@"."] : nil;

    Class found = Nil;
    Class fallback = Nil;
    for (int i = 0; i < count; i++) {
        // Swift 类在 runtime 里的 class_getName 是 mangled 名
        // （_TtC6MeloNX11AppDelegate），必须用 NSStringFromClass 拿可读名。
        NSString *full = NSStringFromClass(classes[i]);
        if (![full containsString:@"AppDelegate"]) continue;
        if (prefix && [full hasPrefix:prefix]) { found = classes[i]; break; }
        if (!fallback && class_conformsToProtocol(classes[i], @protocol(UIApplicationDelegate))) {
            fallback = classes[i];
        }
    }
    free(classes);
    return found ?: fallback;
}

static void HDMIInstallSceneConfigInterceptor(void) {
    if (gSceneConfigInstalled) return;
    Class cls = HDMIFindAppDelegateClass();
    if (!cls) {
        // AppDelegate 可能还没注册，稍后再试
        return;
    }

    SEL sel = @selector(application:configurationForConnectingSceneSession:options:);
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        gOrigSceneConfig = (UISceneConfiguration *(*)(id, SEL, UIApplication *,
                                                       UISceneSession *,
                                                       UISceneConnectionOptions *))
                           method_getImplementation(m);
        method_setImplementation(m, (IMP)HDMISceneConfigForSession);
        HDMILogv(@"scene config interceptor: swizzled on %s", class_getName(cls));
    } else {
        gOrigSceneConfig = NULL;
        class_addMethod(cls, sel, (IMP)HDMISceneConfigForSession, "@@:@@@");
        HDMILogv(@"scene config interceptor: added to %s", class_getName(cls));
    }
    gSceneConfigInstalled = YES;
}

#pragma mark - 3.2 让 external delegate 空转（兜底）

static void HDMINoopSceneConnect(id self, SEL _cmd, UIScene *scene,
                                 UISceneSession *session, UISceneConnectionOptions *options) {
    HDMILogv(@"blocked scene delegate: %@ role=%@",
             NSStringFromClass(object_getClass(self)), session.role);
}

static void HDMIDisableExternalSceneDelegates(void) {
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;

    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return;
    count = objc_getClassList(classes, count);

    SEL sel = @selector(scene:willConnectToSession:options:);
    static Class sPatched[64];
    static int sPatchedCount = 0;

    for (int i = 0; i < count; i++) {
        Class cls = classes[i];
        // 同样用可读类名判断，Swift 类才是 "MeloNX.ExternalDisplaySceneDelegate"
        NSString *full = NSStringFromClass(cls);
        if (!full.length) continue;
        if (![full containsString:@"ExternalDisplay"] &&
            ![full containsString:@"ExternalScene"] &&
            ![full containsString:@"Airplay"] &&
            ![full containsString:@"AirPlay"]) continue;

        BOOL already = NO;
        for (int k = 0; k < sPatchedCount; k++) {
            if (sPatched[k] == cls) { already = YES; break; }
        }
        if (already) continue;

        Method m = class_getInstanceMethod(cls, sel);
        if (!m) continue;

        method_setImplementation(m, (IMP)HDMINoopSceneConnect);
        if (sPatchedCount < 64) sPatched[sPatchedCount++] = cls;
        gSceneDelegateHits++;

        const char *name = [full UTF8String];
        if (name && strlen(gHitClassNames) < sizeof(gHitClassNames) - 128) {
            strncat(gHitClassNames, name, sizeof(gHitClassNames) - strlen(gHitClassNames) - 2);
            strncat(gHitClassNames, ",", sizeof(gHitClassNames) - strlen(gHitClassNames) - 2);
        }
        HDMILogv(@"patched scene delegate: %@", full);
    }

    free(classes);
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

#pragma mark - 自检

static void HDMIShowSelfCheck(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIApplication *app = [UIApplication sharedApplication];
        UIWindow *keyWin = nil;
        NSMutableString *sceneDesc = [NSMutableString string];
        int sceneCount = 0;
        for (UIScene *s in app.connectedScenes) {
            sceneCount++;
            [sceneDesc appendFormat:@"%@ ", s.session.role ?: @"?"];
            if ([s isKindOfClass:[UIWindowScene class]] && !keyWin) {
                for (UIWindow *w in ((UIWindowScene *)s).windows) {
                    if (w.isKeyWindow) { keyWin = w; break; }
                }
            }
        }
        if (!keyWin) {
            for (UIScene *s in app.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    keyWin = ((UIWindowScene *)s).windows.firstObject;
                    if (keyWin) break;
                }
            }
        }
        UIViewController *vc = keyWin.rootViewController;
        if (!vc) return;
        while (vc.presentedViewController) vc = vc.presentedViewController;

        NSString *msg = [NSString stringWithFormat:
                         @"进程: %@\n"
                         @"bundle: %@\n"
                         @"scene 配置拦截: %@\n"
                         @"外部 delegate 替换: %d 个\n"
                         @"%@"
                         @"当前 scene(%d): %@",
                         [[NSBundle mainBundle] executablePath].lastPathComponent ?: @"?",
                         [NSBundle mainBundle].bundleIdentifier ?: @"?",
                         gSceneConfigInstalled ? @"已安装" : @"未安装",
                         gSceneDelegateHits,
                         gSceneDelegateHits ? [NSString stringWithFormat:@"命中: %s\n", gHitClassNames] : @"命中: (无)\n",
                         sceneCount,
                         sceneDesc.length ? sceneDesc : @"(空)"];

        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"HDMIFix 1.2.0 已注入"
                                                                  message:msg
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:ac animated:YES completion:nil];
    });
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
        gShowSelfCheck = HDMIReadFlag(cfg, @"showSelfCheck", YES);

        HDMILogv(@"loaded into %@ (%@)", [[NSBundle mainBundle] executablePath].lastPathComponent, bid);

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

            HDMIInstallSceneConfigInterceptor();
            HDMIDisableExternalSceneDelegates();

            [[NSNotificationCenter defaultCenter]
             addObserverForName:UIApplicationDidFinishLaunchingNotification
                         object:nil
                          queue:nil
                     usingBlock:^(NSNotification *note) {
                HDMIInstallSceneConfigInterceptor();
                HDMIDisableExternalSceneDelegates();
                // Swift 类/场景可能更晚，再补两枪
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    HDMIInstallSceneConfigInterceptor();
                    HDMIDisableExternalSceneDelegates();
                });
            }];

            if (gShowSelfCheck) {
                HDMIShowSelfCheck();
            }
        }

        if (gDisableExternalPlayback && objc_getClass("AVPlayer")) {
            %init(AVFix);
        }
    }
}
