# HotCards

在 iPhone 上直接替换 Apple Wallet 卡面、锁屏密码键盘主题和 PosterBoard 壁纸。文件访问来自 hotd0g 沙盒逃逸，不需要配对记录，也不需要回环 VPN。

## 组成

- **hotd0g**：Simon Münch（lostfnm）公开的沙盒逃逸，适用于 iOS 15.0 至 27.3 (RC)。它通过 `siriactionsd` 的 `com.apple.siri.VoiceShortcuts.xpc` 服务解析调用方提供的书签，取得沙盒扩展，从而读写 `/private/var/mobile/Containers`、`/private/var/mobile/Media`、`/private/var/mobile/Library`。
- **三项功能**：移植自 [AirCard-iOS](https://github.com/Mak5er/AirCard-iOS)（MIT），把原来依赖 Airlift 漏洞、配对文件和 LocalDevVPN 的文件操作换成 hotd0g 授权。

## 功能

### 钱包卡面

- “Scan Cards”读取 `/private/var/mobile/Library/Passes/Cards`，列出设备上每一张支付卡，并读取卡面文件作为缩略图。
- 为单张卡或所有选中的卡指定照片，裁剪后写入 `cardBackgroundCombined@3x.png`、`@2x.png`、PDF 等卡面文件，并让 `.cache`、`.pkcache` 里的缓存失效。
- “从文件选择…”支持导入无需密码即可打开的单页 PDF。单卡和批量导入都会跳过裁剪，三个 PDF 卡面文件保留原始字节。预览和 PNG 会居中铺满卡面，超出部分会被裁掉。
- 写完后需要强制关闭钱包应用才能看到新卡面。Apple Card 使用动态渲染，无法替换静态卡面。

### 密码键盘主题

- 实时预览，支持整张海报切片和单个圆形按键两种方式。
- 写入 `/private/var/mobile/Library/Caches/TelephonyUI-10`（可选 `-9`、`-8`），包含多语言副标题和粗体变体。
- 可以导入和导出 `.passthm` 文件。

### PosterBoard 壁纸

- 导入 `.tendies` 文件，解析描述符并生成预览。
- 找到 `com.apple.PosterBoard` 的数据容器，把壁纸写入设备上已有的每个结构版本目录。
- iOS 26 及以上写入扩展的 `configurations` 目录，补上三个实例配置文件，并在数据存储的 SQLite 数据库里登记为用户壁纸，最后写入的一张成为当前选中的壁纸。iOS 26 起 PosterBoard 刷新扩展时会清空 `descriptors` 目录里的外来文件。
- iOS 25 及以下写入扩展的 `descriptors` 目录。
- “Remove Duplicate Descriptors”删除早期版本写入的第二份描述符。同一个 UUID 出现两次时，PosterBoard 载入数据存储时会在 `+[PFPosterCollection postersByUUID:]` 里崩溃，壁纸选择界面打不开。
- 写完后用 NeoSpring 触发 respring。

### 访问

- “Run Access Check”连接 Siri Shortcuts 服务，授权应用用到的目录，并列出内容。整个过程只有读取。
- iOS 找不到 FileProvider 载体时，用“Choose Carrier Folder…”在“在我的 iPhone”下选一个文件夹。

## 本地化

应用基于英文构建，同时提供 `zh-Hans`（简体中文）和 `zh-Hant`（繁体中文）l10n。如有需求可以新增新的本地化来提交 PR。

## 构建

需要 macOS、Xcode 26 以上和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

工程本身不带签名团队，签名时通过 `DEVELOPMENT_TEAM` 传入你自己的团队 ID。

```bash
xcodegen generate
xcodebuild -project HotCards.xcodeproj -scheme HotCards \
  -destination 'generic/platform=iOS' -derivedDataPath build/DerivedData-device \
  DEVELOPMENT_TEAM=XXXXXXXXXX build
```

导出 IPA：

```bash
./build-ipa.sh                              # 未签名：build/HotCards-unsigned.ipa
DEVELOPMENT_TEAM=XXXXXXXXXX ./build-ipa.sh  # 用该团队的证书签名：build/HotCards.ipa
```

## 安装

发布用的 IPA 是未签名的，安装前需要用你自己的证书签名：

- **SideStore / AltStore**：在设备上用你的 Apple ID 签名并安装，免费账号每 7 天需要刷新一次。
- **Sideloadly / Apple Configurator / Xcode**：在电脑上用开发者证书签名后安装。
- **TrollStore**：在它支持的系统版本上可以直接安装。

签名时 `application-identifier` 要与安装后的 bundle ID 一致，多数签名工具会自动处理，不要只改其中一个。hotd0g 不需要任何特殊权限，WQFiles 的说明里用免费证书测试通过。

安装后打开应用，进入“访问”标签页，点“运行访问检查”。

## 测试

```bash
xcodebuild -project HotCards.xcodeproj -scheme HotCards \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO test
```

单元测试覆盖 PDF 卡面无损导入与格式切换、书签改写、`.passthm` 打包与读取、图像切片、`.tendies` 解析、重复描述符检测、数据库登记。

## 验证情况

- 模拟器（iPhone 17，iOS 27.2）：61 个单元测试全部通过。
- 真机（iPhone 17，iOS 27.2.1）：连接 Siri Shortcuts 服务成功，自动找到 FileProvider 载体，授权了 `Library/Passes/Cards`、`Library`、`Containers/Data/Application`、`Media`；自动找到 PosterBoard 容器，写入壁纸后 PosterBoard 没有崩溃，壁纸选择界面可以打开。

## 许可证

本工程以 GPL-3.0-or-later 发布，见 [LICENSE](LICENSE)；版权声明与上游项目署名见 [NOTICE](NOTICE)。

- `app/Hotdog/` 派生自 hotd0g 的公开验证程序和 [WQFiles](https://github.com/kolbicz/WQFiles) 的 `WQHotdog.m`，两者均为 GPL-3.0-or-later。
- 其余移植自 AirCard-iOS 的文件沿用其 MIT 许可，见 [LICENSE-AirCard-iOS](LICENSE-AirCard-iOS)。
- 压缩包读写使用 [ZIPFoundation](https://github.com/weichsel/ZIPFoundation)（MIT）。
- respring 使用 [NeoSpring](https://github.com/rooootdev/neospring) 的 WebKit 方法。
