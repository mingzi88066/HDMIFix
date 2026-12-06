# HDMIFix

修复 iOS 连接 HDMI / 外接显示屏后，部分 App（美团、MeloNX 等）**整体黑屏**的问题。

- 适用系统：iOS 15.0 ~ 17.x
- 越狱形态：rootless（Dopamine 3.x / palera1n rootless）
- 包名：`com.mingzi.hdmifix`

---

## 一、为什么会黑屏

接上 HDMI 适配器 / 外接显示后，系统会把当前屏幕标记为 **被捕获（captured）**，并让 `+[UIScreen screens]` 返回两块屏幕。App 侧通常有三种反应，最后都表现成主屏一片黑：

| 触发点 | App 的典型行为 | 结果 |
| --- | --- | --- |
| `UIScreen.isCaptured == YES` | 认为是录屏/投屏中，挂上防录屏黑色保护层 | 整屏黑 |
| `UIScreen.screens.count > 1` | 把渲染目标 / 关键 window 迁到外接屏 | 主屏黑，外接屏可能有画面 |
| `AVPlayer.isExternalPlaybackActive` | 走外接播放分支，主屏只留控制条 | 画面不在手机上 |

美团属于第一类（隐私/支付防录屏保护），MeloNX 这类模拟器/播放器多属于第二、三类。

## 二、做了什么

在**目标 App 进程内**把上述判断全部伪装成「单屏、未被捕获」：

1. `-[UIScreen isCaptured]` → `NO`
2. `-[UIScreen mirroredScreen]` → `nil`
3. 屏蔽 `UIScreenCapturedDidChangeNotification` 通知
4. `+[UIScreen screens]` → 只返回主屏
5. `-[UIWindow setScreen:]` → 强制主屏
6. `-[AVPlayer allowsExternalPlayback]` → `NO`（含 setter 与 `isExternalPlaybackActive`）
7. 兜底 hook 私有的 `-[UIScreen _isCaptured]` / `-[UIApplication _isCaptured]`
8. `-[UIApplication connectedScenes]` 过滤掉 external display 的 scene
9. 把 `*ExternalDisplay*` / `*ExternalScene*` 的 `UIWindowSceneDelegate` 的 `scene:willConnectToSession:options:` 改成空实现

第 8、9 条专治 MeloNX 这类 App：它们在 `Info.plist` 里声明了
`UIWindowSceneSessionRoleExternalDisplay`，接上显示器后系统会另开一个
external scene 并把游戏画面渲染过去，手机那块屏本来就没有内容（不是被遮住）。
拦掉 delegate 之后，App 只能退回单屏渲染路径，画面就回到手机上了。


SpringBoard / backboardd 进程里直接 return，不干扰系统真正的外接屏输出，所以**外接屏本身照常显示画面**。

## 三、安装

把 `packages/` 里的 `.deb` 用 Sileo / Zebra / Filza 安装，然后**杀掉目标 App 重新打开**（tweak 在 App 启动时注入，respring 不是必须的）。

卸载：Sileo 里移除 `HDMIFix`，或

```sh
dpkg -r com.mingzi.hdmifix
```

## 四、可选配置

默认三项全开。想关掉某一项，创建
`/var/jb/var/mobile/Library/Preferences/com.mingzi.hdmifix.plist`：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>fakeNotCaptured</key>      <true/>   <!-- 伪装未被捕获 -->
	<key>hideExternalScreen</key>   <true/>   <!-- 只暴露主屏 -->
	<key>disableExternalPlayback</key> <true/><!-- 关闭 AVPlayer 外接播放 -->
</dict>
</plist>
```

改完杀掉 App 重开即可生效。例如想让某 App 真的能投到外接屏，把 `hideExternalScreen` 设为 `false`。

## 五、关于「IPA」

越狱 tweak 是**注入到别人进程里**的 dylib，本身不是一个 App，所以没有「tweak 的 IPA」这种东西。可选两种形态：

- **deb**（本仓库产物）：Sileo/Zebra 安装，全局生效，推荐。
- **dylib**（`dist/HDMIFix.dylib`）：用 TrollFools / Sideloadly 的 dylib 注入功能，注入到你自己的目标 App IPA 里，只对那个 App 生效。

## 六、自行构建

```sh
export THEOS=$HOME/theos
make package FINALPACKAGE=1
```

或直接 push 到 GitHub，Actions 会自动产出 `HDMIFix-build` artifact（deb + dylib）。
