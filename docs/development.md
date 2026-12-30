# RawGlance 开发说明

[回到项目首页](../README.md) · [使用指南](guide.md) · [性能实测](performance.md) · [同名替换验收](#同名替换验收)

## 从源码构建

安装提供 macOS 27 SDK 的 Xcode 后，在终端运行以下命令。脚本以 arm64 为目标编译，输出到 `dist/RawGlance.app`。

```sh
git clone https://github.com/dabi1226/RawGlance.git
cd RawGlance
bash scripts/build-app.sh
open "dist/RawGlance.app"
```

构建脚本默认跳过强制注册和 Spotlight 导入。需要在本机登记该构建时，可在命令前加 `RAWGLANCE_REGISTER_BUILD=1`。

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

缩略图有两档。列表目标长边为 512 px，照片墙各列数共用长边最多 1,536 px 的缩略图。列表先用共享内存，再按同一路径和清单版本查照片墙的磁盘图，后台按需缩小，不另写一套列表小图。固定大小的行图标已有可用预览时，不为补原图尺寸再次打开源文件。改列数会重建可见格子，仍会优先使用内存中的像素。共享池对相同路径和版本保留清晰度更高的条目。大图可先显示已有缩略图，再按视口读取较高分辨率的预览。

磁盘缩略图由 `ThumbnailCache` 用 SQLite 登记。缩略图、视频封面、拍摄摘要和 EXIF 按路径与 `MediaVersion` 区分文件，版本包括大小、修改时间和批量枚举取得的文件标识。缩略图还区分像素档位。网络目录枚举不请求文件标识，主要依赖大小和修改时间。选区身份和缩略图版本的核对规则有区别，见[同名替换验收](#同名替换验收)。

侧边栏、打开面板和拖放可能传回桥接自 `NSURL` 的地址。对这种地址调用 `standardizedFileURL` 可能同步触发 `stat`。界面比较和缓存键使用 [BrowsingPath](../Sources/PhotoBrowserCore/BrowsingPath.swift) 仅按路径处理，已知目录显式指定目录类型。路径栏输入的解析、真实目录校验、版本核对和文件操作保留在后台。路径字符串不能替代写入前的文件身份和符号链接检查。

排查慢盘滚动时，从侧边栏进入挂载卷，趁封面加载拖动滚动条，并对照主线程调用栈和显示层。直接用字符串创建 URL 可能绕过问题，自动化可参考[桥接路径回归测试](../Tests/PhotoBrowserTests/BrowsingPathTests.swift)。所有卷的窗口标题都只设置文字，避免绑定 `representedURL` 后 AppKit 在用户悬停前就同步枚举目录。右键菜单和简介的「打开方式」也要在后台查询，再核对接收结果的菜单或窗口。

简介的 [FolderSize](../Sources/PhotoBrowserCore/FolderSize.swift) 在后台逐个目录遍历，复用 `MediaEnumerator` 的批量属性解析，单次缓冲区 64 KiB。只保留待访问的目录和累计值，不生成缩略图、不读文件正文、不写浏览缓存。普通文件按目录项的逻辑长度累加，硬链接按各自的文件名计入。无权访问的分支标记为不完整，传输错误停止整次统计。网络卷首次统计需用户触发。

关窗、停止或更换目标时，`FileInfoWindowController` 取消旧操作，并按操作身份核对进度和结果。枚举在打开目录和请求下一批前检查取消，系统调用返回后再次检查。每次统计串行执行，本地和网络各自最多允许两个操作在途，供新目标绕过一次尚未返回的旧调用。测试取消时要核对旧路径的实际目录打开和批量读取次数。系统仍可能为在途请求收取数据，不能仅用窗口消失或流量降为零判断取消是否生效。

照片墙按可见项、相邻两排和快速滚动预计落点安排缩略图。网络卷的文件夹拼贴只把可见文件夹排入前台，交互停稳后从相邻区域中最多挑两个预热。每张候选优先使用版本匹配的缓存或内嵌图。大格子停稳后，只有拼贴用的整组普通图片合计不超过 2 MiB 才会安排拼贴清晰度升级。本地卷还可在空闲时继续预读静态图和文件夹。解码任务在派发前取得所属卷的读取预算。

列表按表头下方的实际行安排读取，部分露出的行仍在前台。网络卷上快速跳过互不重叠的区域，只把新的源文件打开推迟 55 毫秒。内存命中和两个独立的本机磁盘查询名额不受这段等待影响。停止滚动 150 毫秒后才恢复相邻行，并且屏内仍有图片要补时不启动屏外原件。重新显示列表先更新需求，再恢复调度。

网络列表通常同时处理两个原件。内存压力正常时，旧视口的请求尚未返回可临时多用一个名额。单次任务超过 250 毫秒时，可再为其他可见行增加至多两个名额，合计最多五个。优先给普通照片留位置，屏内只剩 RAW 等较慢的文件时允许它们用满空位。慢读仍在原线程等待系统返回，同一个请求不会因此重复发起。取消后丢弃过期结果，暂停或重置清单时取消待执行的调度。多个请求一起阻塞时仍可能等待。

提取共享上的 RAW 内嵌预览时，通过 `F_RDAHEAD` 仅关闭本次打开的文件描述符的系统顺序预读，避免读完文件头后继续传输无用的传感器数据。系统不接受该提示时仍按原流程读取。读取 TIFF 目录时仅取预览与拍摄摘要需要的字段。若主目录在文件头，另一个索引位于最后 4 KiB 内，可在剩余预算内一次取到文件末尾，复用这些字节取条目与字符串。应用安排的相邻照片预读保持独立。评估弱网时需要对照 SMB 接收字节、解码器的逻辑读取量、可见格子显示出图片的时间和主线程响应，不能把解码器计数直接当作网络流量。

展开大图期间，浏览页保留布局和滚动位置，暂停缩略图和拼贴预读。`DetailTransition` 复用现有像素，在照片的可见裁切框与大图间过渡。打开「减弱动态效果」或缺少可用预览时直接切换。切换照片时使用当前目录已记录的实况标识索引，播放前仍会核对文件版本和视频标识。

网络卷大图由 `PreviewDecoder` 按 ImageIO 所需范围读取，每次最多 128 KiB。退回照片墙、翻页或切换目录会撤销旧读取许可。已经进入文件系统的调用需要等待系统返回，此后不再为旧任务请求下一块。当前大图就绪前不启动相邻原片读取，实际读取耗时达到 1 秒后暂停网络大图预读，直到下一次快速读完大图。已有的缩略图和版本匹配的预览仍可复用。

网络读取失败由 `BrowserSession` 在当前目录合并处理。目录重新核对成功后，照片墙、列表和大图按各自的最新需求重试。普通解码失败最多补一次，明确的临时 I/O 错误最多补八次，间隔逐步延长到 30 秒。共享卸载时清空旧清单并停止向挂载点提交文件操作。除了系统挂载通知，等待恢复时也通过 `getfsstat(MNT_NOWAIT)` 检查内核缓存的挂载表，不代用户登录或改变网络配置。切换目录或关闭窗口会取消等待。正常浏览时不轮询。

[ThumbnailCache](../Sources/PhotoBrowserCore/ThumbnailCache.swift) 在 SQLite 查询队列之外回收图像文件。每批至多 64 条，在短事务内按键、路径或摘要版本确认并删除记录，提交后才更新容量。文件移除后事务失败时，缺失可由下次查询修复。目录快照与文件夹样本使用二进制属性列表，仍能读取旧文件。

同一数据库按文件版本保存相机型号、镜头、拍摄日期与可用的时分秒、实况标识和补读状态，不保存整份 EXIF 文本。重新开启磁盘缓存时，不会主动将仅内存期间积累的拍摄信息写回磁盘。

`ThumbnailMemoryBudget` 将缩略图内存预算分为共享池 5/8、缩略图墙 5/16、列表 1/16。文件夹拼贴另有 256 MiB 的预算。目录清单在内存中按最近访问顺序保留最多 64 份、合计约 10 万项，单个超大目录仍保留完整清单。内存紧张时释放历史清单和可再生的图像缓存。目录可浏览的照片数量不受缓存上限限制，回看时已淘汰的缩略图会从磁盘缓存或原件重新读取。

### 预览预算和解码边界

用户可见的[预览上限](guide.md#容量与预览上限)来自 [MediaLimits](../Sources/PhotoBrowserCore/MediaLimits.swift)。先按文件描述符确认类型和实际长度，再核对每条边与像素积。文件名后缀和清单记录都不能单独决定是否安全。限制预览不移除目录条目。

- 普通图片先读一小段。JPEG 的帧头、PNG 的 IHDR 可以提早识别超大尺寸。系统解码器有时只问属性就会申请读完整个文件，所以普通路径复用已读前缀。RAW 直接查内嵌图，未命中才允许在预算内尝试原片。
- [ImageIntegrity](../Sources/PhotoBrowserCore/ImageIntegrity.swift) 检查 PNG 结尾、BMP 声明的长度、HEIC 与 AVIF 等容器的外层区块范围，以及 JPEG 主图扫描的结束标记。JPEG 可以带尾部数据，EXIF 里的小图结束标记不能代替主图。检查用于识别明确的截断情况，无法判断全部内容是否完整。损坏的缩略图缓存按未命中处理。
- [ARW 大图](../Sources/PhotoBrowserCore/PreviewDecoder.swift) 在打开文件时记录格式。辅助进程只接收已打开的描述符和格式枚举。针对 TIFF 文件头的 ARW 补充 ImageIO 类型提示。遇到可核实的全尺寸 JPEG，先比对 EXIF 输出尺寸、传感器数据范围、JPEG 位置和实际尺寸，再解码并按方向旋转。没有对应布局时保留系统解码路径。验收时检查高清帧实际尺寸和错误提示，不能仅凭已有缩略图判断成功。
- [ImageDecodeWorker](../Sources/PhotoBrowserCore/ImageDecodeWorker.swift) 对 RAW 原片回退、TIFF、超过 32 MiB 的原片和识别为超过 6,400 万像素的主图启用辅助进程。生产入口在创建 NSApplication 前调用 `ImageDecodeWorker.prepare()`。需要验证隔离的独立可执行测试入口也要先调用它。辅助进程只接收打开的只读描述符。父进程校验结果的行跨度、尺寸和字节数，不在主线程等待读取。常规图像、内嵌预览和 DNG 局部仍有进程内解码。通过同步解码上下文把当前大图和可见缩略图的优先级传给子进程。用户等待的工作用 userInitiated，预读和外部元数据工具用 utility。参见 [Apple 的工作优先级建议](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/EnergyGuide-iOS/PrioritizeWorkWithQoS.html)。
- 辅助进程分开限制缩略图和当前大图并发。8 GiB 及以下机型最多同时执行一个缩略图任务和一个大图任务，其他机型最多两个缩略图和一个大图。每个子进程按约 30 毫秒间隔检查自身内存，分别以 1,152 MiB 和 2 GiB 为退出阈值。采样间隔内仍可能超出。主程序、缓存和系统播放器的用量另计。
- 网络卷的普通文件解码器按单次读取任务分配 32 MiB 缩略图预算或 512 MiB 大图预算。RAW 索引、内嵌图、封面、元数据等请求另计。慢速 DNG、RW2、ORF、SRW、TIFF 和视频等任务同处一个共享时，普通可见照片优先保有一个调度位置。内存压力严重时缩减并发。
- [DNGDetail](../Sources/PhotoBrowserCore/DNGDetail.swift) 只为符合条件的超高像素 DNG 1.7 文件构造局部。要求方向正立、无裁切、三通道 16 位 LinearRaw 与有效的 JPEG XL 分块和索引。缩放到一比一倍率的 45% 以上并停稳 220 毫秒后，按视口中心确定区域。最多 96 块、16 MiB 压缩数据、约 800 万像素，8 GiB 及以下机型减为约 400 万像素。保留色彩信息，只在内存中重建供系统读取的局部。交付时核对文件版本、清单、操作和区域。
- [StripTIFF](../Sources/PhotoBrowserCore/StripTIFF.swift) 处理可确认的连续无压缩 8/16 位 RGB TIFF。按颜色配置和方向缩小，局部分段最多 8 MiB。单行输出跨越多段时先分段缩小再合并。网络卷缩略图最多取 128 行和 6 MiB 像素，详情最多取 768 行和 64 MiB，另读目录和配置。取样仅供判断构图。
- 适应窗口请求超过 4,096 像素时，[PreviewPipeline](../Sources/PhotoBrowserCore/PreviewPipeline.swift) 先让当前大图完成，再预读长边至多 3,072 像素的本地邻图。当用户翻页时，先交付已有清晰度，再按当前目标补图。网络卷有足够预算且实际读取较快时，只预读一个相邻原片。内存压力升高时停止预读，保留当前图像。立即收起再展开，可在 450 毫秒内复用一份同文件、同版本的过渡画面。
- 信息栏和简介先复用画布或共享缓存。ExifTool 自动读取、主动重读和按批补读分别限制在 12、30、60 秒，主输出最多 8 MiB。切换文件时取消该信息栏的请求。没有 ExifTool 时，用户发起的拍摄信息补读会优先查文件头与索引，系统回退单次上限 32 MiB。PNG 的 eXIf 可能在 IDAT 之后，按块跳过像素并校验标签。参见 [PNG 规范](https://www.w3.org/TR/png-3/#eXIf)。

### 目录、选区与文件操作

- 单层达到 2,048 项后，排序和筛选通过后台队列计算。连续输入文件名等待 120 毫秒后处理最新内容。发布前核对清单、排序与筛选条件。保留计算期间较新的选择和滚动。部分清单从提交回调结束后计时，大批次还要求数量增长，避免反复排序同一批文件。
- [DirectoryWatcher](../Sources/PhotoBrowser/DirectoryWatcher.swift) 忽略 FSEvents 的历史结束标志和无关的隐藏写入。保留丢事件、改名、可见性可能改变等需要核对的情形。外部更新按版本差异刷新目录摘要，只有变化的拍摄条目需要补读。

- `BrowserSession` 维护当前清单及其筛选结果。翻页和大图预读共用可显示项目的索引。已完成的邻图预读按路径、版本、创建时间和像素尺寸复用，异步任务仍按清单代数判断是否可以交付。
- 删除成功后先从内存中移除对应条目并扣减拍摄统计，再核对磁盘目录。连续两次发布间若顺序和路径没变，只更新换了版本的格子或行。选区恢复另行核对文件身份，不能让替换文件继承旧选择。
- [BrowserSession](../Sources/PhotoBrowser/BrowserSession.swift) 在同一目录的完整清单之间按当前排序合并比较，旧行号用于删除，新行号用于插入和局部更新。普通比较在枚举队列进行，拍摄信息筛选按实时目录中的可见结果核对。初次打开、部分清单、目录不可用、排序或筛选切换都不触发文件增删动画。只有应用内确认成功的移除才会接续选片。
- [GridFileTransition](../Sources/PhotoBrowser/GridFileTransition.swift) 记录可见格子的显示位置，只有确认移除的项目才生成临时淡出图。连续删除和双击展开要从实际显示位置接续。批量跨行时沿行边缘淡出、淡入，切换目录、滚动或缩放会中断过渡。装入新格子后先处理滚动条带来的宽度变化，避免下一帧布局提前结束动画。原可见图片只按相同路径和文件版本在本轮复用。
- 单批最多为 100 个变化项执行动画。更大的批次直接更新，列表小幅增减时复用可见行。列表用同一批行号执行系统插入、删除和局部刷新，更新后同步滚动区域的文档高度。验收时检查新增行的实际位移、最后一行能否滚到以及选区是否仍属于原文件。内存紧张或开启「减弱动态效果」时直接更新。大图在新的画面可用后才淡入。
- `MediaDropReceiver` 核对接收窗口、拖动序号、粘贴板代数、目标和操作类型。无效落点会撤销放置许可，保留本次拖动的 URL 索引。松手重新核对落点和来源。菜单只查询剪贴板声明的类型。文件队列按批持有目标目录句柄，跨卷移动在移除源文件前校验已写入的副本。撤销和重做只记成功项，保留未完成项供重试。
- 普通文件拷贝按已打开的目标目录选择提交方式。通过目录描述符调用 `fstatfs` 和 `fgetattrlist`，按目录复用结果。仅在识别为 SMB 且读到的卷能力未明确声明支持 `VOL_CAP_INT_RENAME_EXCL` 时，使用 `openat` 配合 `O_CREAT | O_EXCL | O_NOFOLLOW` 直接创建新文件，不截断已有文件。写入期间文件名可见。部分共享关闭写句柄时会重置文件时间，所以先关闭，再通过目录句柄以只读方式重新打开并核对设备、文件标识、创建时间和长度，最后尝试恢复修改时间。完成和清理都要核对文件身份与版本，不能仅凭路径删除。其他卷保留临时文件与排他改名。移动、重命名、废纸篓与放回路径不启用这项兼容处理。
- [CacheFile](../Sources/PhotoBrowserCore/CacheFile.swift) 以目录句柄访问缩略图和目录清单，逐层拒绝符号链接。全部清理也必须识别缓存的命名和层级，不能直接递归删除目录。文件夹封面候选按最近使用情况保留至多 2,048 份，每份最多 8 项，和当前完整清单分开管理。

### 独立 SSH 图库

- [SSHLibrary](../Sources/PhotoBrowserCore/SSHLibrary.swift) 保存本机 UUID、名称、主机与根目录。浏览器内部使用带 UUID 的专用 URL，展示和拷贝时才生成 SSH 路径。切换主机或根目录会换标识并停止旧连接。图库 URL 不能转成本地文件路径，也不接受由外部应用传入的图库地址。
- [SSHLibraryReader](../Sources/PhotoBrowserCore/SSHLibraryReader.swift) 只处理已注册的图库 URL。普通文件 URL 即使来自网络卷，也只走挂载路径，不发起 SSH 连接。首批最多 96 项，之后每批最多 512 项，按请求编号投递。单目录最多 50 万项、64 MiB 记录。目录出现并发变更时最多重读一次，未完成清单不落盘。
- [SSHLibraryChannel](../Sources/PhotoBrowserCore/SSHLibraryChannel.swift) 经系统 SSH 启动随包提供的 [SSHLibraryHelper.py](../Sources/PhotoBrowserCore/Resources/SSHLibraryHelper.py)。远端用 Python 3.8 及以上版本的标准库处理命令。主机作为独立参数传递，根目录和相对路径经标准输入发送。握手传递根目录，之后按请求编号列目录、抽样、取预览或分段读取原件。取消后继续接收并丢弃迟到的响应。
- 每个活跃图库复用自己的登录会话，最多三条在途请求。远端从已打开的根目录逐级使用只读句柄，拒绝跟随符号链接。原件按不超过 2 MiB 的块传输，每段读取均核对大小、修改时间和文件标识。现有 RAW 解析器可通过同一接口读取所需区间。需要可寻址文件的解码器和 ExifTool 可共享同版本的临时副本。副本目录持有独占锁，最后一个使用者返回或进程正常退出时移除。下一次读取完整原件前，仅清理有本应用标记、可获得锁且通过类型检查的异常退出残留。
- 浏览器通过 SSH 重连，不依赖系统挂载通知。文件操作、菜单、拖放、剪贴板和外部打开入口各自检查来源。[SSHLibraryTests](../Tests/PhotoBrowserTests/SSHLibraryTests.swift) 用临时素材和同一份 Python 助手验证缓存隔离、路径边界、取消、重连、大图及只读限制。[SSHLibraryChannelTests](../Tests/PhotoBrowserTests/SSHLibraryChannelTests.swift) 检查路径校验、版本变更、乱序回包、RAW 方向和运行环境提示。真实 NAS 验收时可只对测试进程禁用对应挂载路径，保留用户已挂载的共享。

### SSH 文件整理与原件导出

- 每个图库可以单独授予整理权限。不存在授权时默认只读。授权绑定验证过的图库根目录设备号、文件编号和独立标识，变更端点不沿用授权。浏览通道的操作集只有列目录、取预览和按区间读取。导出由 [SSHExport](../Sources/PhotoBrowserCore/SSHExport.swift) 分块写入本机临时文件，独占发布，拖出使用 [SSHDrag](../Sources/PhotoBrowser/SSHDrag.swift) 提供文件承诺。
- [SSHOrganization](../Sources/PhotoBrowserCore/SSHOrganization.swift) 按选区保存文件和父目录身份。同一图库中的一批变更使用独立 [SSHOrganizer.py](../Sources/PhotoBrowserCore/Resources/SSHOrganizer.py) 进程。远程文件名走有长度上限的结构化请求。准备阶段核实来源和目标，复制时分段暂存。提交前复核身份和权限，发布使用 Linux renameat2 的 RENAME_NOREPLACE 或 macOS renameatx_np 的 RENAME_EXCL。无法安全操作时拒绝覆盖或跨卷移动。丢失提交回复时只重连核实，不重复提交。
- 废纸篓在图库根目录下按随机标识隔离原件并记录原路径和版本。仅为应用新建的私有目录设置权限，遇到不受信任的现成目录时拒绝写入。放回前核实原父目录和待恢复项目。撤销拷贝文件夹时还要检查其子项。[SSHFileActions](../Sources/PhotoBrowser/SSHFileActions.swift) 复用现有文件任务队列，按成功项维护每图库独立历史。
- [SSHOrganizationTests](../Tests/PhotoBrowserTests/SSHOrganizationTests.swift) 在本机临时目录检查权限、同名冲突、符号链接、复制取消、目录交换、断线核实、剪贴板与恢复。本次 NAS 验收仅将单独创建的测试目录配置为可整理的图库，使用真实照片的独立副本。

### SSH 视频按需读取

- [VideoAssetSource](../Sources/PhotoBrowserCore/VideoAssetSource.swift) 管理 AVURLAsset 与资源加载代理的生命周期。本机文件与系统挂载路径保留直接读取。SSH 视频使用私有资源地址，不向系统播放器暴露 NAS 路径，禁止容器引用其他文件。封面、时长和播放器均使用这套来源，视频不进入照片临时副本流程。
- 代理在串行队列上处理区间、取消和缓存，实际 SSH 读取在独立队列进行。播放器每块 512 KiB，最多保留 48 MiB，可随内存压力降至 8 MiB 或 1 MiB。每个封面来源每块 256 KiB，最多保留 1 MiB。这个上限只约束应用内的分块缓存。读取时继续核对目录清单中的文件标识、大小和修改时间，取消后到达的结果不交给下一次定位。
- 远端视频复用 [VideoPosterStore](../Sources/PhotoBrowserCore/VideoPoster.swift) 和 [VideoScrubber](../Sources/PhotoBrowser/VideoScrubber.swift)。[SSHVideoTests](../Tests/PhotoBrowserTests/SSHVideoTests.swift) 覆盖大偏移、版本替换、封面和时长、真实解码帧、拖动后恢复播放以及移除图库时撤销未完成的定位。实机检查应禁用测试进程的 SMB 路径访问，分别记录生成封面、开播、暂停、定位和撤销后的读取范围。

### 触控板输入与显示

- [BrowserController](../Sources/PhotoBrowser/BrowserController.swift) 的主窗口按起始区域分派事件，[BrowserGestures](../Sources/PhotoBrowser/BrowserGestures.swift) 记录滚动、惯性与捏合的归属。列表、侧栏和信息栏由 AppKit 自行滚动。系统快速查看请求走响应链，压力事件只处理系统报告的第二段。
- [PhotoPager](../Sources/PhotoBrowser/PhotoPager.swift) 在适应窗口时只判一次主方向。横滑移动真实内容层，借用已完成的预读或缩略图，确认后才调用单步导航。明确向下时把累计位移交给照片收起流程。普通横滑遵循系统滚动偏好，下拉按手指的物理方向处理。播放器占用画布时取消原图需求，已完成的图像仍可按版本在原缓存预算内复用。
- [ImageCanvas](../Sources/PhotoBrowser/ImageCanvas.swift) 分开保存合法平移量和暂时越界量。用 ImageIO 的原始尺寸与屏幕倍率计算一比一，用解码尺寸说明当前可见的细节。连续捏合结束后才安排分辨率升级。
- [GridMagnification](../Sources/PhotoBrowser/GridMagnification.swift) 用真实格宽决定换档，跨过相邻宽度差的三分之二才更新目标。预览按目标列数围绕可见选中照片或指针附近的照片临时分行。真实文档布局和偏移等松手才更新。缩放起始时区分视口顶部、指针和可见选区。只有真实的可见选中项可以独立跨行归位。空选区和已滚离的选区按屏幕位置匹配格子，手势期间以水平中线对齐，松手保留顶部规则。末行换列按格子位置换图。短暂保留的旧画面受新格子裁切，点击、滚动、再次捏合、失焦和复用时都清除。预览借用版本匹配的在屏图像或内存缓存，从观察位置向外分批提交。显示预览时隐藏原集合。外层只跟随几何变化，跨档时在同一位置交换内层内容，只有换图处交叉淡化 115 毫秒。边缘随裁切量淡出，新列在淡入时松手按显示层透明度衔接。开启「减少动态效果」跳过这些淡化。最终最多重建一次布局，点击按实际显示位置命中。工具栏保留原有过渡。
- [VideoScrubber](../Sources/PhotoBrowser/VideoScrubber.swift) 复用正在显示的 AVPlayer。同一时刻只保留一个在途请求和最新目标。网络卷移动中允许前后 160 毫秒误差，连续定位最多约 15 次/秒。本地长边至少 3,840 像素或时长达到 30 秒时允许前后 80 毫秒误差。停稳 160 毫秒或松手后精确定位。按可跳转范围和实际回调退避。撤回会恢复起点，切文件时直接作废旧请求。音频仍然在松手时定位。切换文件后等待 90 毫秒再准备播放器，切走时取消加载。可播放音轨不代表视频轨可解码，打开时分开核对。视频轨的自然尺寸、编码尺寸和变换后尺寸都要过关。参见[视频定位回归用例](../Tests/PhotoBrowserTests/RefinementTests.swift)。
- [DetailTransition](../Sources/PhotoBrowser/DetailTransition.swift) 依据起始缩略图的尺寸跟随张开。下拉和捏回先按手指位移或指针位置缩小，确认后才朝目标格移动。松手沿用同一过渡层，由显示链接逐帧更新。短距离回弹可重新接住，系统取消、换文件、换指针目标或失焦后不继承旧进度。[FolderHistorySwipe](../Sources/PhotoBrowser/FolderHistorySwipe.swift) 只在照片墙跟踪系统轻扫，使用原有前进、后退栈，不预扫目标目录。

## 测试与界面验收

### 同名替换验收

遇到「文件换了，界面还没变」，先分清变化通知、目录清单、文件版本和操作对象四个环节。用户可以直接参考[刷新步骤](guide.md#看到旧图时怎么刷新)。

| 环节 | 当前实现 | 排查依据 |
| --- | --- | --- |
| 有没有收到变化 | [DirectoryWatcher](../Sources/PhotoBrowser/DirectoryWatcher.swift) 合并当前目录直接子项的事件。扫描中收到事件会安排后续重扫。有应用内文件写入时，等写入结束再处理。 | [LiveRefreshTests](../Tests/PhotoBrowserTests/LiveRefreshTests.swift) 覆盖直接子项、深层改动、扫描中连发事件和原地编辑。 |
| 有没有拿到新清单 | 普通重访可以复用 30 秒内的清单。切回应用会尝试绕过保鲜期验证，网络盘 5 秒内不反复触发。这条路径按卷和目录修改时间核对，本地和外置盘还抽查文件名顺序靠前的最多 8 个文件。收到有效变更事件或手动重扫会跳过清单。 | 区分 [BrowserController](../Sources/PhotoBrowser/BrowserController.swift) 的 `applicationActivated`、[BrowserSession](../Sources/PhotoBrowser/BrowserSession.swift) 的 `directoryDidChange` 和 `reloadFromDisk`，以及 [DirectoryIndexCache](../Sources/PhotoBrowserCore/DirectoryIndexCache.swift) 的 `listing`。 |
| 旧缩略图能否复用 | [MediaEnumerator](../Sources/PhotoBrowserCore/MediaEnumerator.swift) 在本地或移动卷请求文件标识。相同路径、字节数、修改时间和可用标识可能仍命中同一缓存。浏览时不逐个比较原片内容。 | [ThumbnailCacheTests](../Tests/PhotoBrowserTests/ThumbnailCacheTests.swift) 分别检查同大小同时间的文件替换，以及没有文件标识的网络版本。 |
| 操作会落到谁身上 | 对同一路径，`SelectionSnapshot.sameIdentity` 还比较是否为文件夹及创建时间。双方都有文件标识时比较标识，否则比较大小及修改时间。失去当前文件的选择后，大图回到浏览页。刷新后的选区、当前画面和执行写入前的身份核对要分别检查。 | [SelectionBehaviorTests](../Tests/PhotoBrowserTests/SelectionBehaviorTests.swift) 和 [FileIntegrityTests](../Tests/PhotoBrowserTests/FileIntegrityTests.swift) 检查同名替换、操作目标和文件变动保护。 |

**最小手动复现**　在隔离目录里准备两张颜色不同、编码后字节数相同的测试 JPEG，用独立进程写入。保留原始属性记录，检查缩略图、展开画面、选择和删除目标，无需实际删除任何文件。

1. 把第二张图以临时文件形式写好，设成与第一张相同的修改时间，再原子替换。核实本地标识发生变化，观察是否自动换图、取消旧选择。再在大图打开时验证返回浏览页。
2. 在原文件上改写数据并改变修改时间。确认文件标识和创建时间不变，观察保留选区时的大图是否更新。
3. 在同一文件上改写，保留大小和修改时间，核实所有用于判断版本的属性。分别看自动更新、重新读取文件夹、确认重建缓存后三个结果。当前已知限制是前两步可能仍显示旧图。重建后仍有错图应继续追查。
4. 若验证其他设备写入 SMB，另记这台 Mac 是否收到事件、目录时间是否变化、重新枚举时拿到的文件属性。用本地样本切换网络枚举选项，只能验证缺少文件标识时的判断，不能代替两台设备实测。

### 怎样记录性能

给出版本、机型、内存、系统、存储位置、样本数量与格式、缓存状态和计时起止点。报告首批清单、完整清单、首张可见和当前屏幕补齐时分别计时。主线程调度间隔和后台工作总耗时分列。记录真实网络数据时，另测同一共享的连续读取和空闲流量，注明合并会话内的其他程序可能造成干扰。模拟网络策略、应用请求字节和真实 SMB 收包分别标注。

发布数据时把[支持范围](guide.md#容量与预览上限)和[带条件的实测数据](performance.md)分开。用户观察到的已知错误要保留在[已知问题](../README.md#已知问题)，附上复现条件和处理办法。新版本改变行为后同步检查首页、用户指南及对应测试，历史测量保留当时的版本与方法。

### 定向回归

大图与损坏文件的测试优先参考 [MediaLimitTests](../Tests/PhotoBrowserTests/MediaLimitTests.swift)，覆盖文件大小、窄图、方向、局部索引、内存预算和辅助进程返回值。再用隔离应用测实际进程、像素和主线程响应。

在 [Tests/PhotoBrowserTests](../Tests/PhotoBrowserTests) 中选择与改动对应的 XCTest 类。下例检查大图操作范围、目录简介、EXIF 复制和缓存确认流程。

```sh
xcodebuild -project PhotoBrowser.xcodeproj -scheme PhotoBrowser -configuration Debug \
  -only-testing:PhotoBrowserTests/BrowserInteractionTests test
```

XCTest 宿主和独立界面测试使用进程独立的缓存目录、偏好域与应用剪贴板。需要真实相机素材时，在测试进程环境中设置 `RAWGLANCE_CAMERA_SAMPLES`（含 JPG、DNG，照片墙样本超过 100 项）和 `RAWGLANCE_TAIL_DNG_SAMPLES`（尾部 IFD 的 DNG），两者均使用绝对路径。未指定时跳过对应实拍用例。

需要全量回归时去掉 `-only-testing` 参数。`bash scripts/test.sh` 是独立的 AppKit 检查入口，执行 [Tests/ui.swift](../Tests/ui.swift) 中的断言。按 [AGENTS.md](../AGENTS.md) 的约定，先明确要验证的行为，只运行必要的检查。

自动化检查和静态截图不能证明动画过程正常。验证缩略图墙时，要在真实窗口连续切换比例和列数，观察工具栏下的第一排、选中照片、滚动位置和旧格子残影。还应检查动画中途反向切换和主动滚动后的定位。[LayoutProbe.swift](../Tests/Snapshot/LayoutProbe.swift) 提供离屏截图和布局采样，采样只能反映选定时刻。

验证文件操作时用独立生成的样本，向 `FileOperations` 注入测试回收目录，向 `FileClipboard` 注入私有粘贴板。测试拖出时可在 `startFileDrag` 捕获文件列表，避免将文件交给其他应用。删除动画还要检查同批只成功一部分、补位中双击、快速撤销和新文件写入时的中间画面。
