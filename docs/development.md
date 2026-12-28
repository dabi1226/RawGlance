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

缩略图缓存分两档。列表使用长边 512 px，缩略图墙各列数共用长边 1536 px。大图可先显示已有缩略图，再按视口读取较高分辨率的预览。磁盘缩略图由 `ThumbnailCache` 用 SQLite 登记。缩略图、视频封面、拍摄摘要和 EXIF 按路径与 `MediaVersion` 区分文件，版本包括大小、修改时间和批量枚举取得的文件标识。缩略图还区分像素档位。网络卷取不到稳定标识时沿用原来的大小和修改时间组合，不为命中缓存额外查询原件。

照片墙按可见项、相邻两排和快速滚动预计落点安排缩略图。网络卷的文件夹拼贴只为可见项和相邻两排采样，邻近采样在交互停稳后进行。本地卷还可在空闲时继续预读静态图和文件夹。解码任务在派发前取得所属卷的读取预算。

展开大图期间，浏览页保留布局和滚动位置，暂停缩略图和拼贴预读。`DetailTransition` 复用现有像素，在照片的可见裁切框与大图间过渡。打开「减弱动态效果」或缺少可用预览时直接切换。切换照片时使用当前目录已记录的实况标识索引，播放前仍会核对文件版本和视频标识。

同一数据库按文件版本保存相机型号、镜头、拍摄日期与可用的时分秒、实况标识和补读状态，不保存整份 EXIF 文本。重新开启磁盘缓存时，不会主动将仅内存期间积累的拍摄信息写回磁盘。

`ThumbnailMemoryBudget` 将缩略图内存预算分为共享池 5/8、缩略图墙 5/16、列表 1/16。文件夹拼贴另有 256 MiB 的预算。目录清单在内存中按最近访问顺序保留最多 64 份、合计约 10 万项，单个超大目录仍保留完整清单。内存紧张时释放历史清单和可再生的图像缓存。目录可浏览的照片数量不受缓存上限限制，回看时已淘汰的缩略图会从磁盘缓存或原件重新读取。

### 删片、预览与文件操作

- `BrowserSession` 维护当前清单及其筛选结果。翻页和大图预读共用可显示项目的索引。已完成的邻图预读按路径、版本、创建时间和像素尺寸复用，异步任务仍按清单代数判断是否可以交付。
- 删除成功后先从内存中移除对应条目并扣减拍摄统计，再核对磁盘目录。连续两次发布间若顺序和路径没变，只更新换了版本的格子或行。选区恢复另行核对文件身份，不能让替换文件继承旧选择。
- [GridFileTransition](../Sources/PhotoBrowser/GridFileTransition.swift) 记录可见格子的显示位置，只有确认移除的项目才生成临时淡出图。连续删除和双击展开要从实际显示位置接续。列表用 AppKit 行动画，大图在新的画面可用后才淡入。目录切换、用户滚动与内存压力会中止照片墙的文件变更动画。
- `MediaDropReceiver` 核对接收窗口、拖动序号、粘贴板代数、目标和操作类型。文件队列按批持有目标目录句柄，跨卷移动在移除源文件前校验已写入的副本。撤销和重做只记成功项，保留未完成项供重试。
- [CacheFile](../Sources/PhotoBrowserCore/CacheFile.swift) 以目录句柄访问缩略图和目录清单，逐层拒绝符号链接。全部清理也必须识别缓存的命名和层级，不能直接递归删除目录。文件夹封面候选按最近使用情况保留至多 2,048 份，每份最多 8 项，和当前完整清单分开管理。

### 触控板输入与显示

- [BrowserController](../Sources/PhotoBrowser/BrowserController.swift) 的主窗口按起始区域分派事件，[BrowserGestures](../Sources/PhotoBrowser/BrowserGestures.swift) 记录滚动、惯性与捏合的归属。列表、侧栏和信息栏由 AppKit 自行滚动。系统快速查看请求走响应链，压力事件只处理系统报告的第二段。
- [PhotoPager](../Sources/PhotoBrowser/PhotoPager.swift) 在适应窗口时只判一次主方向。横滑移动真实内容层，借用已完成的预读或缩略图，确认后才调用单步导航。明确向下时把累计位移交给照片收起流程。普通横滑遵循系统滚动偏好，下拉按手指的物理方向处理。播放器占用画布时取消原图需求，已完成的图像仍可按版本在原缓存预算内复用。
- [ImageCanvas](../Sources/PhotoBrowser/ImageCanvas.swift) 分开保存合法平移量和暂时越界量。用 ImageIO 的原始尺寸与屏幕倍率计算一比一，用解码尺寸说明当前可见的细节。连续捏合结束后才安排分辨率升级。
- [GridMagnification](../Sources/PhotoBrowser/GridMagnification.swift) 用真实格宽决定换档，跨过相邻宽度差的三分之二才更新目标。预览按目标列数围绕可见选中照片或指针附近的照片临时分行。真实文档布局和偏移等松手才更新。缩放起始时区分视口顶部、指针和可见选区。只有真实的可见选中项可以独立跨行归位。空选区和已滚离的选区按屏幕位置匹配格子，手势期间以水平中线对齐，松手保留顶部规则。末行换列按格子位置换图。短暂保留的旧画面受新格子裁切，点击、滚动、再次捏合、失焦和复用时都清除。预览借用版本匹配的在屏图像或内存缓存，从观察位置向外分批提交。显示预览时隐藏原集合。外层只跟随几何变化，跨档时在同一位置交换内层内容，只有换图处交叉淡化 115 毫秒。边缘随裁切量淡出，新列在淡入时松手按显示层透明度衔接。开启「减少动态效果」跳过这些淡化。最终最多重建一次布局，点击按实际显示位置命中。工具栏保留原有过渡。
- [VideoScrubber](../Sources/PhotoBrowser/VideoScrubber.swift) 复用正在显示的 AVPlayer。滑块响应全部直接输入，视频每次只执行一次精确跳转，同时保存最新目标。用可跳转范围和完成回调控制请求，网络卷每秒最多启动约 15 次连续定位。停止移动时也追到最新帧。撤回会恢复起点，切文件时直接作废旧请求。音频仍然在松手时定位。可播放音轨不代表视频轨可解码，打开时分开核对。参见[视频定位回归用例](../Tests/PhotoBrowserTests/RefinementTests.swift)。
- [DetailTransition](../Sources/PhotoBrowser/DetailTransition.swift) 依据起始缩略图的尺寸跟随张开。下拉和捏回先按手指位移或指针位置缩小，确认后才朝目标格移动。松手沿用同一过渡层，由显示链接逐帧更新。短距离回弹可重新接住，系统取消、换文件、换指针目标或失焦后不继承旧进度。[FolderHistorySwipe](../Sources/PhotoBrowser/FolderHistorySwipe.swift) 只在照片墙跟踪系统轻扫，使用原有前进、后退栈，不预扫目标目录。

## 测试与界面验收

在 [Tests/PhotoBrowserTests](../Tests/PhotoBrowserTests) 中选择与改动对应的 XCTest 类。下例检查大图操作范围、目录简介、EXIF 复制和缓存确认流程。

```sh
xcodebuild -project PhotoBrowser.xcodeproj -scheme PhotoBrowser -configuration Debug \
  -only-testing:PhotoBrowserTests/BrowserInteractionTests test
```

需要全量回归时去掉 `-only-testing` 参数。`bash scripts/test.sh` 是独立的 AppKit 检查入口，执行 [Tests/ui.swift](../Tests/ui.swift) 中的断言。按 [AGENTS.md](../AGENTS.md) 的约定，先明确要验证的行为，只运行必要的检查。

自动化检查和静态截图不能证明动画过程正常。验证缩略图墙时，要在真实窗口连续切换比例和列数，观察工具栏下的第一排、选中照片、滚动位置和旧格子残影。还应检查动画中途反向切换和主动滚动后的定位。[LayoutProbe.swift](../Tests/Snapshot/LayoutProbe.swift) 提供离屏截图和布局采样，采样只能反映选定时刻。

验证文件操作时用独立生成的样本，向 `FileOperations` 注入测试回收目录，向 `FileClipboard` 注入私有粘贴板。测试拖出时可在 `startFileDrag` 捕获文件列表，避免将文件交给其他应用。删除动画还要检查同批只成功一部分、补位中双击、快速撤销和新文件写入时的中间画面。
