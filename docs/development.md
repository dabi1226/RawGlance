# RawGlance 开发说明

[回到项目首页](../README.md) · [使用指南](guide.md)

## 从源码构建

安装提供 macOS 27 SDK 的 Xcode 后，在终端运行以下命令。脚本以 arm64 为目标编译，输出到 `dist/RawGlance.app`。

```sh
git clone https://github.com/dabi1226/RawGlance.git
cd RawGlance
bash scripts/build-app.sh
open "dist/RawGlance.app"
```

可直接打开仓库中的 `PhotoBrowser.xcodeproj`。修改 [project.yml](../project.yml) 后，需要用 XcodeGen 重新生成工程。

```sh
brew install xcodegen
xcodegen generate
open PhotoBrowser.xcodeproj
```

## 架构与实现

应用用 Swift 和 AppKit 构建，设置与欢迎页由 SwiftUI 承载。当前行为以代码为准，[早期设计稿](../design/最终设计.md) 仅供了解项目背景。

| 模块 | 主要职责 |
| --- | --- |
| [PhotoBrowserCore](../Sources/PhotoBrowserCore) | `MediaEnumerator` 使用 `getattrlistbulk` 批量读取文件属性。`DirectoryIndexCache` 缓存清单与文件夹样本，网络目录可先显示已有快照，再后台校验。`ThumbnailPipeline` 和 `PreviewPipeline` 调度缩略图和大图读取，优先处理可见项目。 |
| [PhotoBrowser](../Sources/PhotoBrowser) | `BrowserController`、`BrowserShell` 和 `BrowserSession` 管理窗口、工具栏、导航和选择。`DirectoryWatcher` 监听当前目录变化。`MediaGridViewController` 和 `MediaListViewController` 承载浏览视图，`SinglePhotoViewController` 在当前窗口展开选中文件。 |
| 预览与元数据 | `ThumbnailImage` 处理分块读取、内嵌 JPEG、方向及黑边。`RawPreviewExtractor` 解析 TIFF、RAF 和 CR3 等容器。可用时优先提取内嵌预览，缺失时尝试系统解码。`VideoPoster` 提取静帧和时长，`MetadataService`、`MetadataPresenter` 和 `InspectorView` 负责 EXIF 读取、分组与显示。 |
| 筛选与实况 | `PhotoCatalog` 汇总当前目录的拍摄信息，`PhotoMetadataInspector` 负责按需补读。`LivePhotoPlayback` 核对实况标识，优先使用系统实况视图，无法合成时尝试播放已验证的 MOV。 |
| 文件与设置 | `MediaActions` 管理剪贴板及文件操作，`FileInfoWindow` 负责简介和默认打开方式。`SettingsWindow` 和 `SettingsView` 管理偏好、缓存草稿与清理确认。 |

缩略图缓存分两档。列表使用长边 512 px，缩略图墙各列数共用长边 1536 px。大图可先显示已有缩略图，再按视口读取较高分辨率的预览。磁盘缩略图由 `ThumbnailCache` 用 SQLite 登记，缓存键包含文件路径、大小、修改时间和像素档位。

展开大图期间，浏览页保留布局和滚动位置，暂停缩略图和拼贴预读。`DetailTransition` 复用现有像素，在照片的可见裁切框与大图间过渡。打开「减弱动态效果」或缺少可用预览时直接切换。切换照片时使用当前目录已记录的实况标识索引，播放前仍会核对文件版本和视频标识。

同一数据库按文件版本保存相机型号、镜头、拍摄日期与可用的时分秒、实况标识和补读状态，不保存整份 EXIF 文本。重新开启磁盘缓存时，不会主动将仅内存期间积累的拍摄信息写回磁盘。

`ThumbnailMemoryBudget` 将缩略图内存预算分为共享池 5/8、缩略图墙 5/16、列表 1/16。文件夹拼贴另有 256 MiB 的预算。共享池在收到系统内存压力通知时可释放已解码的图像。目录可浏览的照片数量不受缓存上限限制，回看时已淘汰的缩略图会从磁盘缓存或原件重新读取。

## 测试与界面验收

在 [Tests/PhotoBrowserTests](../Tests/PhotoBrowserTests) 中选择与改动对应的 XCTest 类。下例检查大图操作范围、目录简介、EXIF 复制和缓存确认流程。

```sh
xcodebuild -project PhotoBrowser.xcodeproj -scheme PhotoBrowser -configuration Debug \
  -only-testing:PhotoBrowserTests/BrowserInteractionTests test
```

需要全量回归时去掉 `-only-testing` 参数。`bash scripts/test.sh` 是独立的 AppKit 检查入口，执行 [Tests/ui.swift](../Tests/ui.swift) 中的断言。按 [AGENTS.md](../AGENTS.md) 的约定，先明确要验证的行为，只运行必要的检查。

自动化检查和静态截图不能证明动画过程正常。验证缩略图墙时，要在真实窗口连续切换比例和列数，观察工具栏下的第一排、选中照片、滚动位置和旧格子残影。还应检查动画中途反向切换和主动滚动后的定位。[LayoutProbe.swift](../Tests/Snapshot/LayoutProbe.swift) 提供离屏截图和布局采样，采样只能反映选定时刻。
