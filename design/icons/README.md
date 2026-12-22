# Vibe Bar 界面图标

离线打开 [preview.html](preview.html) 查看两种底色。勾选页首复选框可检查常规图标在 16px 下的表现。悬停查看建议用途。[manifest.json](manifest.json) 按展示顺序列出 name、category、zh、en、keywords、usage 和相对路径 file。应用以 name 为稳定键，展示文案由各端本地化。

## 绘制约定

- 常规画布 24 × 24，外沿含描边留 2 单位。轴向中心线通常落在 3 至 21，中心为 (12,12)。圆形可比矩形略大，弧线、斜线和尾部按视觉重量校正。矩形外框常用 rx 2 至 3，内部小块用 1.5。
- 根节点设置 fill="none"、stroke="currentColor"、stroke-width="1.75"、stroke-linecap="round"、stroke-linejoin="round"。节点与局部块可用 fill="currentColor" stroke="none"。描边随画布缩放。仅用 path、circle、rect，避免文本、滤镜、位图与引用。
- 仪表指针表示额度，横向槽表示剩余量，时间用带缺口的圆弧。预测的点线接在实际折线后，终止竖线代表用完。超前与落后对比上方消耗线与下方时间线，短竖线标记时间位置。重置记录在重置弧里加指针。设备沿用同一外壳，双屏以铰链位置区分。
- 首选 20 至 24pt，紧凑场景用 16pt。与 SF Symbols Regular / Medium 并排时在同一行高内比较基线、黑度与留白。普通图片没有符号的自动字重和基线信息，按容器做光学校正。小图标搭配文字或辅助功能标签。

## 各端接入

### SwiftUI、UIKit 与小组件

将所需 SVG 作为单尺度 Image Set 加入目标的 Asset Catalog，开启 Preserve Vector Data，Render As 选 Template Image。小组件需让扩展目标也能访问资源。若导入器无法解析 currentColor，在导入副本中将其解析为纯黑并保留透明度。源文件保持原样。

```swift
Image("quota")
    .renderingMode(.template)
    .resizable().scaledToFit()
    .frame(width: 20, height: 20)
    .foregroundStyle(.primary)
    .accessibilityLabel("额度")

let icon = UIImage(named: "quota")?.withRenderingMode(.alwaysTemplate)
imageView.image = icon
imageView.tintColor = .label
```

### 菜单栏

menubar 下每个语义带 -16、-18 两个尺寸后缀。brand-16、brand-18 是 Vibe Bar 选定的 Cadence 标识：五根高低错落的圆头竖条，几何与 design/app-icon/Cadence 的 Menu16Template.svg、Menu18Template.svg 一致，也是应用在菜单栏绘制的字形。按实际槽位选尺寸，2 单位笔画落在整数轴线上。进度条低、中、高用填充长度编码，环形为固定进度示例，精确数值由宿主提供。避免二次缩放和半点定位。可从每份矢量分别输出 1×、2× 透明 PNG（16/32 或 18/36 像素），按比例加入同名 Image Set。

```swift
if let image = NSImage(named: "brand-18") {
    image.isTemplate = true
    image.size = NSSize(width: 18, height: 18)
    statusItem.button?.image = image
}
```

在浅色、深色、选中、高对比度菜单栏上检查轮廓与负空间，禁用状态交给系统处理。

### Web 与跨平台桌面

内联 SVG，从父元素继承 CSS color。用 CSS 同步设置宽高。外部 img 具有独立颜色上下文，单色场景也可把 SVG 作为 mask，背景用 currentColor。纯装饰图标加 aria-hidden="true"，只有图标的按钮在按钮上提供可访问名称。原生桌面绘图库应在解析 SVG 时提供当前前景色，缓存键包含尺寸、色彩和显示倍率。

## 新增与校验

1. 先按关键词查重。复用既有基本形，限定在一个主形和一个必要的状态提示内。
2. 文件名用小写英文短横线，在对应类别新增 SVG。name 全库唯一，等于去掉扩展名的文件名。在清单相应位置补齐字段。新增类别时同步更新 verify.py 的 categories。
3. 在本目录运行 `python3 verify.py --build` 重建预览，再运行 `python3 verify.py` 只读核对。使用 Python 3.10+，保留断言。脚本检查 XML、允许的图元和属性、尺寸、颜色、文件映射和预览内容。路径语法、光学边界及小尺寸表现另做渲染检查。
4. 打开预览对照两种底色与尺寸，检查断线、过密、偏心、歧义。菜单栏另按原生 1× 和 2× 检查。

## Apple 自定义符号

当前交付普通 SVG。本机未找到 SF Symbols 应用，无法完成模板导入验证，因此未附 sf-symbols 目录。后续从目标版本 SF Symbols 导出官方模板，保留 template-version、基线、字高线和边距参考线，将描边转轮廓并整理闭合路径。先做 Regular-M，在 SF Symbols 中导入并验证，再用 Xcode Symbol Image Set 编译，在 macOS 和 iOS 实机与系统符号并排检查字重、缩放和基线。通过后单独维护模板与校验规则，避免与普通 SVG 的 viewBox 混用。

参考 [Apple Creating custom SF Symbols](https://developer.apple.com/documentation/technologyoverviews/creating-custom-sf-symbols)。
