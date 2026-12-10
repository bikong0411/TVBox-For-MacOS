# TVBox for macOS

原生 SwiftUI 影视客户端，支持 **macOS 13+、Intel 和 Apple Silicon**。内置 VLC，可选用本机 IINA 的 mpv 组件，视频在 TVBox 内播放。

Apple TV 版的源码与安装说明见 [TVBox for tvOS](TVBoxTV/README.md)。

## 安装与使用

从 [Releases](https://github.com/bikong0411/TVBox-For-MacOS/releases) 下载对应芯片的安装包，解压后将 `TVBox.app` 放入“应用程序”。

1. 点击“添加内容源”，导入 TVBox JSON 配置或 M3U / TXT 直播列表。
2. 在“发现”选择点播源和接口，浏览片库或搜索当前源。在“电视直播”独立选择直播源。
3. 在“配置管理”复制、编辑或刷新订阅，也可以调整播放器、界面语言和更新设置。

应用提供 Blender 开放电影预告片供试播，其他内容由用户自行导入。

## 主要功能

- **点播**支持多线路选集、收藏、断点续播和自动下一集。重新打开应用时会先显示最近保存的片库首屏，再刷新片源。海报缩略图可跨重启复用，详情页海报优先加载。切到下一集时可复用已经启动的播放地址解析。
- **直播**可在列表和平铺间切换，支持频道自动分组。多线路直播遇到确认失效的地址会尝试下一条。鼠标移到视频左侧可展开选台栏，移开 3 秒后收起。节目单和回看由直播源提供。
- **搜索与换源**支持当前源搜索和跨源聚合，隐藏已确认失效的资源。播放页的“换源”每批最多查询 10 个接口，找到可用结果后暂停发出新的查询。结果缓存 2 分钟，滚到列表底部或点击“查看更多片源”可继续查询尚未搜索的接口。
- **播放与投屏**支持本地文件、视频直链和公开网页媒体地址识别。双击画面切换全屏，可定位的影片用左右方向键每次跳转 3 秒。局域网内可通过 DLNA 投屏至兼容的安卓电视，或通过 AirPlay 投屏至 Apple TV 和兼容电视。兼容播放及投屏中转会复用同一次播放的网络会话。DLNA 的「电视直连（可合盖）」让电视自行读取兼容的网络片源，Mac 休眠后电视可继续播放。AirPlay 和中转投屏需要 Mac 保持唤醒。
- **网络探测**批量检查订阅与接口，按响应耗时排序并推荐，在源列表显示 `【123ms】`。
- **语言与更新**可跟随系统或选择简体中文、English，重启后生效。支持手动和自动检查更新，Sparkle 会验证正式更新包的签名。

## 兼容范围

| 内容 | 支持情况 |
| --- | --- |
| TVBox JSON / JSON5、`sites` / `lives`、多仓目录 | 支持，点播源与直播源独立管理 |
| type 0 XML / type 1 JSON 接口 | 分类、搜索、详情与选集 |
| type 3 Java / CSP | 内置独立运行时，支持标准 Spider 与本地媒体代理。接口需提供匹配的 `spider` 或 `jar` |
| M3U / TXT 直播 | 分组、台标、多线路、常见请求头 |
| HLS / MP4 / MKV / FLV / MPEG-TS | 由 mpv / VLC 播放，具体取决于编码与连接状态 |

配置中有可搜索的 CSP 接口时，片库首屏显示后会在后台预热搜索运行时。提前进入聚合搜索也会立即开始预热。运行时就绪后空闲 60 秒自动回收。搜索和播放可共用已校验的爬虫组件下载。Intel 使用 ARM 模拟，冷启动可能需要更长时间。在 macOS「控制台」中可按 `CSPStartup` 筛选各阶段的启动耗时。

兼容的夸克网盘和百度网盘线路可在 TVBox 内扫码登录，并在授权成功后继续播放。其他爬虫可通过播放结果中的 `qrcode`、`qrCode` 或 `qr_image` 提供二维码，扫码后可重试播放。

## 本机构建

需要 Swift 6、Xcode Command Line Tools、Python 3.9+ 和 Homebrew。首次构建需联网下载固定校验的依赖与 CSP 运行时输入。

```bash
brew install e2fsprogs pkgconf
python3 scripts/prepare-csp-runtime.py
bash scripts/build-app.sh
```

默认按本机架构构建，输出 `dist/Release/TVBox.app` 和 `dist/TVBox-macOS-*.zip`。指定 Intel 或通用版时，准备运行时和打包的架构需对应。

```bash
# Intel
python3 scripts/prepare-csp-runtime.py --arch x86_64
bash scripts/build-app.sh intel

# Intel + Apple Silicon 通用版
python3 scripts/prepare-csp-runtime.py --arch universal
bash scripts/build-app.sh --universal
```

用 `bash scripts/test.sh` 运行测试，用 `python3 scripts/check-localization.py` 检查中英文资源。历史验证记录见 [VALIDATION.md](VALIDATION.md)。

## GitHub 自动编译与发布

将 `Package.swift` 和隐藏的 `.github` 目录一同提交到仓库根目录。[Build macOS](.github/workflows/main.yml) 会为 Intel 和 Apple Silicon 分别准备 CSP 运行时、运行测试并打包。

- **验证构建**在 **Actions → Build macOS → Run workflow** 手动运行。安装包和 SHA-256 校验文件可从该次运行的 **Artifacts** 下载，保留 14 天。
- **正式发布**先配置仓库的 `SPARKLE_PRIVATE_KEY`，再推送指向目标提交的新 `vX.Y.Z` 标签。工作流按标签设置版本，生成签名更新清单，并将两种架构的 ZIP 发布到 GitHub Releases。密钥配置见 [更新发布说明](UPDATE-RELEASE.md)。

修改工作流后，请在新提交上启动一次手动构建，或为该提交推送新标签。旧运行的 **Re-run** 会继续使用原提交。

## 数据与开源组件

配置、收藏和播放记录保存在本机用户偏好域 `local.tvboxmac`。前台与搜索的 CSP 运行时数据分别位于 `~/Library/Application Support/TVBoxMac/` 下的 `CSPRuntime` 和 `CSPRuntime.search`。

第三方组件、许可证及源码见 [ThirdPartySources](ThirdPartySources/README.md)，CSP 重建说明见 [CSP-Runtime.md](ThirdPartySources/CSP-Runtime.md)。macOS 构建使用 ad hoc 签名。
