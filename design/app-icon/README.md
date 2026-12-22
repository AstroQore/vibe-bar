# Vibe Bar · 主图标研究

**定稿：Cadence。** 应用图标和菜单栏标志都采用 [Cadence](Cadence/README.md)。Pace、Orbit、Fold 作为研究稿保留在本目录，不进入应用。

![四款 macOS 外观与原尺寸样张（半尺寸总览）](overview.png)

## 设计依据

- [Apple HIG · App icons](https://developer.apple.com/design/human-interface-guidelines/app-icons) 和 [Apple Design Resources](https://developer.apple.com/design/resources/) 给 iOS、iPadOS、macOS 同一张 1024 × 1024 正方形分层画布。背景不透明铺满，前景留透明区域，外轮廓和连续圆角交给系统。HIG 对这几个平台要求主体居中、按模板网格检查，未给统一的固定安全边距。这里自行保留至少 180 px 的主体边距，便于缩放。菜单栏是独立模板图，16 和 18 是本次设计画布。
- [WWDC25 · Say hello to the new look of app icons](https://developer.apple.com/videos/play/wwdc2025/220/) 与 [Apple · Icon Composer](https://developer.apple.com/icon-composer/) 展示了 26 起的 Liquid Glass 体系。让材质随环境变化需要分层输入。把同一表面的图形并组，分开的组能独立接收镜面高光、折射、透光和投影。不要把这些效果画进 SVG。这里每组一张前景 SVG，组内可有多个轮廓。默认、深色、透明和着色是四类，后两类各有明暗，共六个变体。透明指系统玻璃外观，仍有基底。单色外观要靠轮廓和明度区分。
- [Xcode · Creating your app icon using Icon Composer](https://developer.apple.com/documentation/xcode/creating-your-app-icon-using-icon-composer) 说明如何从一份源文件生成多平台和旧系统资源。分层是新版设计路径，不能据此推断所有旧位图应用都无法运行。
- 本机 Xcode 27.2 (27B52) 的 MultiPlatform → Resource → Icon Composer Icon 模板提供了包骨架。每个 `.icon` 是目录，`icon.json` 的 `fill.solid` 使用 extended-sRGB，等价的独立底图在包旁的 `background.svg`。前景原件在包内 `Assets/`，按 `groups[].layers[].image-name` 引用。本机实测第一组在最上方。使用共享方形平台、独立光照、specular 和 translucency，由系统生成外观。JSON 键是本机格式观察，Apple 未在上述指南中承诺为稳定的外部 API。
- 原图（Cadence 接入前的 Resources/AppIcon.png，可在 git 历史中查看）把窗口三色按钮、空槽、两重圆角框和四色立柱同时放进一格。高光与厚投影已烘焙，缩小时顶部细节变成杂点，主体容易读成均衡器。新稿把窗口装饰全部拿掉，每套只保留一种读法。

## 导出证据

开发目录 `$(xcode-select -p)/usr/bin/ictool --help` 实际返回 `Unknown argument '--help'.`。改用 Icon Composer.app 自带同名可执行文件，`--version` 返回 short-bundle-version 27.2、bundle-version 143。其帮助列出 --export-image 和 --version，未列独立校验命令。按下面的方法逐张读包验证。build.py 运行时把每条完整命令、标准输出、错误输出与退出码写进本目录的 exports.log，它是派生的运行记录，不入库（.gitignore 已排除）。build.py 通过 `xcode-select -p` 找到当前选定的 Xcode，再取其 `../Applications/Icon Composer.app/Contents/Executables/ictool`，找不到时给出明确错误并退出，不假定 Xcode 的安装位置。

```sh
IC="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
"$IC" Pace/Pace.icon --export-image --output-file Pace/Default.png --platform macOS --rendition Default --width 1024 --height 1024 --scale 1 --design-generation 26
# stdout
{

}
# exit 0
```

每款有 9 张真实 PNG。macOS 四张 1024 px 样图取 Default、Dark、ClearLight、TintedDark（色相参数 0.54、强度 0.65），另有默认 16、32、128、512 px 和 iOS 默认 1024 px。均用 26 代渲染、scale 1，未合成近似外观。未另出 ClearDark、TintedLight 或 iOS 其他外观。总览仅将原图缩放排版，最右列按 128、16、32 实际像素排出。

为控制仓库体积，这些 PNG 导出和全尺寸样张 contact-sheet.png 不入库（本目录 .gitignore 只放行 overview.png），仓库只保留源文件和上面的半尺寸总览。需要时用 Python 3 和 Pillow 依次运行 build.py 和 sheet.py 重新生成：前者重写四款的设计源文件并导出 PNG，后者拼出 contact-sheet.png 和 overview.png。注意 build.py 会覆盖 Cadence 的源文件，Cadence 已进入应用，改动它要同步 Resources/AppIcon.icon 和菜单栏常量（见下方「接入状态」）。

## 候选与选择

|方案|主要信号|16 px 观察|主要风险|
|---|---|---|---|
|[Pace](Pace/README.md)|已用、预测、当前时间|竖标可见|预测段偏淡|
|[Orbit](Orbit/README.md)|周期与速度|开口明显|像测速工具|
|[Cadence](Cadence/README.md)|会话活动频率|高低仍可辨|像音频工具|
|[Fold](Fold/README.md)|首字母|轮廓最强|缺少额度信息|

**选定 Cadence**。研究阶段曾推荐 Pace（与额度条的时间标记呼应），最终由所有者选定 Cadence：五根错峰短柱在 16 px 下高低仍可辨，菜单栏模板能保留同一节奏，暖灰底色也与应用界面的低饱和配色一致。其余三款保留为研究稿，源文件和 README 不删，便于日后比较。

## 接入状态

macOS 与菜单栏已按下面第 1、3 条接入 Cadence，实现说明见 [docs/DESIGN.md](../../docs/DESIGN.md) 的 App icon and menu bar mark 一节：

- 应用图标源包是 [Resources/AppIcon.icon](../../Resources/AppIcon.icon)，[打包脚本](../../Scripts/build_app.sh) 在签名前用 actool 编译出 Assets.car 并合并 CFBundleIconName。回退用的 Resources/AppIcon.icns 和 README 展示用的 Resources/AppIcon.png 由 [render_app_icon.sh](../../Scripts/render_app_icon.sh) 从同一源包渲染。
- 菜单栏标志是 `VibeBarMenuGlyph`（Sources/VibeBarCore/Models/）里的矢量常量，数值与 Cadence/Menu16Template.svg、Menu18Template.svg 一致，由测试校验。
- iOS（第 2 条）未接入。

以下是研究阶段写下的接入步骤，保留作依据。

1. **macOS** 原先 SwiftPM 的 [打包脚本](../../Scripts/build_app.sh) 直接复制 AppIcon.icns，[Info.plist](../../Resources/Info.plist) 使用 CFBundleIconFile。选定后将整包命名为 AppIcon.icon，在打包脚本签名前用 Xcode 的 xcrun actool 编译该包，指定 macosx、应用最低系统版本、--app-icon AppIcon、--compile 指向成品 Contents/Resources 并输出 partial info plist。合并生成的图标键，检查 Assets.car 与回退 icns，避免旧复制步骤覆盖新资源。同步刷新仓库展示 PNG，重签并检查 Dock、Finder 和系统外观。单复制源包不会完成编译。
2. **iOS** 将整包拖入 Xcode 工程，加入应用 target，在 General → App Icons and Launch Screen → App Icon 填 AppIcon（省略扩展名），核对 ASSETCATALOG_COMPILER_APPICON_NAME，清理同名旧图标集冲突。Archive 后验证主屏、设置、旧系统回退和 App Store 校验。
3. **菜单栏** 按布局选择 Menu16Template.svg 或 Menu18Template.svg。黑色实形、透明底，直边和中心基准按整点设计，曲线和斜线保留抗锯齿。收入资源并在 StatusItemController 的静态入口使用 [NSImage.isTemplate](https://developer.apple.com/documentation/appkit/nsimage/istemplate)，保留动态额度显示。实测 1×、2×、选中态与浅深菜单栏。

所有图形均由基础几何绘制。

