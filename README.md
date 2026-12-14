# HotCards

在 iPhone 上直接替换 Apple Wallet 卡面、锁屏密码键盘主题和 PosterBoard 壁纸。文件访问来自 hotd0g 沙盒逃逸，不需要配对记录，也不需要回环 VPN。

## 组成

- **hotd0g**：Simon Münch（lostfnm）公开的沙盒逃逸，适用于 iOS 15.0 至 27.3 (RC)。它通过 `siriactionsd` 的 `com.apple.siri.VoiceShortcuts.xpc` 服务解析调用方提供的书签，取得沙盒扩展，从而读写 `/private/var/mobile/Containers`、`/private/var/mobile/Media`、`/private/var/mobile/Library`。
- **三项功能**：移植自 [AirCard-iOS](https://github.com/Mak5er/AirCard-iOS)（MIT），把原来依赖 Airlift 漏洞、配对文件和 LocalDevVPN 的文件操作换成 hotd0g 授权。

## 署名

HotCards 由 [NaiveTomcat](https://naivetomcat.cn) 编写，© 2026 NaiveTomcat，以 GPL-3.0-or-later 发布。上游项目的作者与许可见 [NOTICE](NOTICE)。

## 图标

`app/HotCards.icon` 是 Icon Composer 的分层图标（iOS 26 的 Liquid Glass 格式），由 `icon.json` 和 `Assets/` 里的 SVG 图层组成。构建时 `actool` 把它编译进 `Assets.car`，系统按浅色、深色、着色、透明四种外观渲染，低于 iOS 26 的系统使用构建时自动生成的平面图标。

图层从后到前：

1. **Card pane**：半透明的卡片玻璃面板，深色外观下换成深灰。
2. **Card details**：卡片的白色描边、磁条、芯片和号码线。
3. **Hot dog**：热狗，位于最上层。

预览各外观：

```bash
IC="/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
"$IC" app/HotCards.icon --export-image --output-file build/hotcards.png \
  --platform iOS --rendition Default --width 1024 --height 1024 --scale 1
```

外观名称为 `Default`、`Dark`、`TintedLight`、`TintedDark`、`ClearLight`、`ClearDark`。

## 功能

### 钱包卡面

- “Scan Cards”读取 `/private/var/mobile/Library/Passes/Cards`，列出设备上每一张支付卡，并读取卡面文件作为缩略图。
- 为单张卡或所有选中的卡指定照片，裁剪后写入 `cardBackgroundCombined@3x.png`、`@2x.png`、PDF 等卡面文件，并让 `.cache`、`.pkcache` 里的缓存失效。
- 写完后需要强制关闭钱包应用才能看到新卡面。Apple Card 使用动态渲染，无法替换静态卡面。

### 密码键盘主题

- 实时预览，支持整张海报切片和单个圆形按键两种方式。
- 写入 `/private/var/mobile/Library/Caches/TelephonyUI-10`（可选 `-9`、`-8`），包含多语言副标题和粗体变体。
- 可以导入和导出 `.passthm` 文件。

### PosterBoard 壁纸

- 导入 `.tendies` 文件，解析描述符并生成预览。
- 找到 `com.apple.PosterBoard` 的数据容器，把描述符写入设备上已有的每个结构版本目录。
- 写完后用 NeoSpring 触发 respring。

### 访问

- “Run Access Check”连接 Siri Shortcuts 服务，授权应用用到的目录，并列出内容。整个过程只有读取。
- iOS 找不到 FileProvider 载体时，用“Choose Carrier Folder…”在“在我的 iPhone”下选一个文件夹。

## 本地化

英文是源语言，简体中文译文在字符串目录 [app/Localizable.xcstrings](app/Localizable.xcstrings) 里，键就是英文原文。SwiftUI 里的字面量会自动查表；进度日志、提示和错误信息通过 `app/Core/Localization.swift` 的 `localized(...)` 查表，带参数的消息把格式符写在键里（整数用 `%lld`，字符串用 `%@`）。`app/zh-Hans.lproj/InfoPlist.strings` 翻译应用名和文档类型名称。要加一种语言，在 Xcode 里打开字符串目录添加即可。

## 构建

需要 macOS、Xcode 26 以上和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```bash
xcodegen generate
xcodebuild -project HotCards.xcodeproj -scheme HotCards \
  -destination 'generic/platform=iOS' -derivedDataPath build/DerivedData-device build
```

工程在 `project.yml` 里固定了签名团队 `BTQCLGS649`，Xcode 会选用 OU 为 `BTQCLGS649` 的 Apple Development 证书。

导出 IPA：

```bash
./build-ipa.sh
```

产物是 `build/HotCards.ipa`。

安装到设备：

```bash
xcrun devicectl device install app --device <UDID> \
  build/DerivedData-device/Build/Products/Debug-iphoneos/HotCards.app
```

## 测试

```bash
xcodebuild -project HotCards.xcodeproj -scheme HotCards \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO test
```

29 个单元测试覆盖书签改写、`.passthm` 打包与读取、图像切片、`.tendies` 解析。

## 验证情况

- 模拟器（iPhone 17，iOS 27.0）：29 个单元测试全部通过。
- 真机（iPhone 17，iOS 27.2.1）：连接 Siri Shortcuts 服务成功，自动找到 FileProvider 载体，授权了 `Library/Passes/Cards`、`Library`、`Containers/Data/Application`、`Media`。

## 许可证

本工程以 GPL-3.0-or-later 发布，见 [LICENSE](LICENSE)；版权声明与上游项目署名见 [NOTICE](NOTICE)。

- `app/Hotdog/` 派生自 hotd0g 的公开验证程序和 [WQFiles](https://github.com/kolbicz/WQFiles) 的 `WQHotdog.m`，两者均为 GPL-3.0-or-later。
- 其余移植自 AirCard-iOS 的文件沿用其 MIT 许可，见 [LICENSE-AirCard-iOS](LICENSE-AirCard-iOS)。
- 压缩包读写使用 [ZIPFoundation](https://github.com/weichsel/ZIPFoundation)（MIT）。
- respring 使用 [NeoSpring](https://github.com/rooootdev/neospring) 的 WebKit 方法。
