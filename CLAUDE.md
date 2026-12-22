# 阅己（SelfRead）

个人看书 iOS App，显示名「阅己」。书源以代码形式接入，可同时使用多个。

> 本仓库公开：README、本文件、`docs/` 和提交说明里不要出现具体书源的名称或网址，也不要写设备 UDID、签名证书等个人信息；这些放在不进 git 的 `CLAUDE.local.md` 和 `Config/Local.xcconfig`。

## 技术栈与约束

- SwiftUI + 少量 UIKit（分页阅读、验证浮层），Swift 5 语言模式，`@Observable`。
- **最低 iOS 27**，不考虑更低版本兼容，可直接使用 iOS 26+ API（Liquid Glass、`Tab`、`ScrollPosition` 等）。
- 工程由 XcodeGen 生成：改 `project.yml` 后执行 `xcodegen generate`；不要手改 `SelfRead.xcodeproj`。工程文件为 JSON 格式 `project.xcproj`（`projectFileFormat: xcproj`），需要 Xcode 27.2 及以上、XcodeGen 2.48 及以上。
- 依赖：SwiftSoup（HTML 解析，SPM）。
- 开发语言为简体中文（`developmentLanguage: zh-Hans`），系统控件文案显示中文。

## 目录结构

```
SelfRead/
  App/          入口、AppModel（依赖容器）、RootView（书架 / 发现 / 搜索三个标签）
  Engine/       SiteClient（URLSession 请求）、WebEngine（Cloudflare 验证）、VerificationOverlay（验证浮层窗口）
  Sources/      数据源框架：BookSource（协议、BookID、SourceRegistry）、BookRepository（编号转换 + 缓存 + 清洗）；每个书源一个子目录
    Templates/  按建站程序分的共用解析模板（JieqiTemplate）
    <书源>/     各书源的 URL 规则、分类、广告规则、模板配置
  Data/         模型、TextCleaner（通用清洗规则）、LibraryStore、DiskCache、ReaderSettings、FontManager
  Views/        Shelf、Discover、Search、Book（详情 / 目录）、Reader（ReaderModel、滚动 / 分页阅读器、菜单）、Common
SelfReadTests/
  Fixtures/     真实网页结构的样本，供解析器测试
```

## 数据源框架

- 界面、下载、阅读器只用 `BookRepository`，不直接接触网站。网站差异全部放在 `BookSource` 实现里，`Sources/<书源>/` 之外不要出现网站专有的网址、选择器或广告词。
- **分层**：请求层（`SiteClient` / `WebEngine`：编码、表单、验证）和仓库层全部共用；模板层按建站程序共用；网站层只写配置和差异。网站之间不互相引用；差异过大的网站直接实现 `BookSource`，不要往模板里加特例。
- **新增网站**：先用 `-debugDump` 在真机抓样本存为 `Fixtures/<网站>-*.html`；能套模板就只写配置。在 `Sources/<网站>/` 实现 `BookSource`，加入 `SourceRegistry.builtIn`，补页面样本和解析测试；样本里的正文、简介、评论和用户信息要先换成自编文字再提交。验证、cookie、封面 Referer 按 `SiteProfile` 自动生效。
- 数据源方法收发网站**原始**编号；App 内其他地方的书号都是全局编号 `BookID`：最早接入的书源沿用原始编号（兼容旧数据，不可改），其他为 `来源.编号`。来源 `id` 发布后不能改。
- **搜索**：`SearchModel` 同时查所有来源，各自加载、失败和翻页；`SearchAggregator` 用 `BookKey`（书名 + 作者归一为简体、去标点）合并同一本书，已在书架的来源优先。
- 搜索只有一个结果时，有的网站会直接跳到详情页，由 `JieqiTemplate.list` 转成一条结果。
- **换源**：`AppModel.switchSource` 先确认新来源的目录和对应章节可读，再替换书架记录（一本书只占一条），进度由 `ChapterMatcher` 按章名、序号、段落文字对应，统计一并转移。入口 `SourceSheet`（详情页与阅读器共用），其他来源由 `SourceFinder` 打开面板时才查找。
- 发现页各网站榜单不同，不合并，用 `AppModel.currentSource`（记住上次选择）切换。调试可用启动参数 `-currentSource <来源 id>`。
- `SiteProfile.browserPaths`：会拒绝原生请求的路径，直接用网页读取。其他路径若验证通过后原生请求仍被拒，`SiteClient` 会在本次运行内自动改用网页。

## 网络架构（重要）

- 站点受 Cloudflare 防护。日常请求走 `SiteClient`（URLSession），HTML 用各数据源的解析器（SwiftSoup）在后台解析。
- 被拦截（403/503 或验证页）时由 `WebEngine` **临时**创建 WKWebView 打开目标页完成验证，必要时弹出浮层让用户点击；通过后把 `cf_clearance` 等 cookie 同步到 `HTTPCookieStorage.shared`，WebView 闲置 30 秒后释放，不常驻；取到内容后立即清空页面。
- 不要给验证用的 WebView 加内容拦截规则：会让 Cloudflare 验证卡住约 60 秒。
- 有的网站搜索另有自己的验证，并限制搜索间隔；间隔由书源内的 `RateGate` 排队。
- `cf_clearance` 与 UA 绑定：WebView 与 URLSession 必须共用 `SiteClient.userAgent`。
- 封面图不受验证保护，但会拒绝默认 CFNetwork UA，由 `CoverLoader` 带浏览器 UA 加载。
- 不接入第三方自动打码 / 验证服务（用户决定）。
- 正文含水印和干扰字符，由 `TextCleaner` 清洗：通用规则在 `TextCleaner`，网站专有规则在数据源的 `CleaningRules`。改规则时同步更新 `TextCleanerTests`，并把 `TextCleaner.baseVersion` 或该网站的 `revision` 加 1（已缓存章节读取时会按新规则重新清洗，无需重新下载）。“……”“？？？”、颜文字、【系统提示】是正文，不能当干扰删除。

## 功能模块速查

| 功能 | 主要代码 |
|---|---|
| 书架更新提醒（红点、下拉刷新、前台 30 分钟自动检查） | `ShelfView.checkUpdates`、`LibraryStore.updateLatest / clearUpdate` |
| 断网提示与恢复后自动重试 | `Engine/NetworkMonitor.swift` |
| 阅读亮度（只在阅读器内生效，离开 / 后台恢复系统亮度） | `ReaderView.brightnessRow` |
| 自动滚动 / 自动翻页（点击暂停） | `ScrollReader.autoScrollSpeed`、`PagedReaderController.setAutoTurn` |
| 离线下载（逐章串行、0.3 秒间隔、仅前台；任务存 `downloads.json`，重启后继续；检查到更新时自动缓存新章节） | `Data/DownloadManager.swift`、`DownloadMenu` |
| 阅读统计（2 分钟无操作停止计时） | `Data/ReadingStats.swift`、`Views/Shelf/StatsView.swift` |
| 屏蔽词（只改显示不改缓存；被屏蔽的段落变成空字符串，**段落序号不变**，否则进度会错位） | `Data/ParagraphFilter.swift`、`Views/Common/BlockRulesView.swift`、`ReaderModel.setBlockRules` |
| 书内全文搜索（只搜已缓存章节） | `Data/ContentSearch.swift`、`Views/Book/CatalogList.swift` |
| 不分简繁的匹配（逐字折叠，UTF-16 长度不变，位置可直接用于原文） | `Data/TextFolder.swift` |
| 书架分组与排序 | `LibraryStore.shelf(group:sort:)`、`ShelfView` |
| 听书（后台音频、锁屏控制、定时关闭） | `Views/Reader/SpeechController.swift`、`ReaderModel.followSpeech` |

## 数据与缓存

- 书架与阅读进度：`Application Support/library.json`（`LibraryStore`，写入有防抖）。
- 章节、目录、详情：书架书籍存 `Application Support` 下的 `AppModel.shelfStore`（不会被系统清理，不进 iCloud 备份）；其他书存 `Caches` 下的 `AppModel.cache`（可能被清理）。两个目录名沿用旧名，改名会丢失已下载内容。加入 / 移出书架时自动迁移（`DiskCache.moveBook`）。
- 阅读统计：`Application Support/stats.json`。
- 阅读时预取后两章；繁简转换与正文清洗在后台线程执行，避免主线程卡顿。
- 冷启动恢复：阅读器打开时把书籍写入 UserDefaults `openReaderBook`，主动关闭时清除；冷启动若仍存在则自动打开并按阅读记录定位（`AppModel.restoreReaderIfNeeded`）。退到后台时立即写入进度。

## 构建、安装与测试

测试在真机上进行，不使用模拟器。以下命令中的 `$DEVICE` 是设备 UDID。

```bash
# 构建
xcodebuild -project SelfRead.xcodeproj -scheme SelfRead -configuration Debug \
  -destination "platform=iOS,id=$DEVICE" -derivedDataPath build build
# 安装并启动
xcrun devicectl device install app --device $DEVICE build/Build/Products/Debug-iphoneos/SelfRead.app
xcrun devicectl device process launch --terminate-existing --device $DEVICE $BUNDLE_ID
# 单元测试（解析器、文本清洗）
xcodebuild -project SelfRead.xcodeproj -scheme SelfRead \
  -destination "platform=iOS,id=$DEVICE" -derivedDataPath build test
```

签名与 Bundle ID：复制 `Config/Local.example.xcconfig` 为 `Config/Local.xcconfig` 后填写。

### 调试启动参数

仅在 Debug 构建或带 `SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUGHOOKS` 的构建中生效：

| 参数 | 作用 |
|---|---|
| `-debugTab discover\|search` | 启动后切到指定标签 |
| `-debugSearch <关键词>` | 配合 `-debugTab search`，直接搜索所有来源 |
| `-debugOpenFirst YES` | 配合 `-debugSearch`，搜索完成后打开第一条结果的详情页；配合 `-debugContentSearch`，跳到最后一条结果 |
| `-debugDump "<网址> <网址>\|<表单>"` | 抓取网页样本到 `Documents/dump/`，用于编写解析器 |
| `-debugSwitchSource <来源>` | 配合 `-debugOpenBook`，打开后自动换到指定来源 |
| `-debugShowSources YES` | 打开阅读器或详情页后弹出书源面板 |
| `-debugOpenBook <书号>` | 直接打开阅读器（会按书籍详情自动修正书名） |
| `-pageMode scroll\|slide\|curl` | 指定翻页模式 |
| `-debugAutoTurn YES` | 分页模式自动前后翻页（验证翻页不崩溃） |
| `-debugAutoScroll YES` | 发现页自动滑动 / 阅读器自动翻屏（性能录制用） |
| `-debugResetSite YES` | 启动时清空网站 cookie 与 WebKit 数据 |
| `-debugForceChallenge YES` | 把首个请求当作被拦截，走一遍 WebView 验证与重试 |
| `-debugForceOverlay YES` | 配合上一项：前 12 秒按“仍需验证”处理，让浮层弹出 |
| `-debugContentSearch <词>` | 打开阅读器后弹出目录并搜索正文 |
| `-debugApplyBlock <文字>` | 打开阅读器 4 秒后临时按整段屏蔽（不保存） |
| `-debugBlock <文字>` | 打开阅读器后弹出屏蔽词编辑 |
| `-debugShowStyle YES` | 打开阅读器后弹出排版面板 |
| `-debugPrepend YES` | 滚动模式启动 3 秒后自动“加载上一章”（验证位置不跳动） |

带控制台输出运行（App 参数前必须加 `--`，否则会被 devicectl 解析；本机没有 `timeout` 命令，用 perl 限时）：

```bash
perl -e 'alarm 40; exec @ARGV' xcrun devicectl device process launch --terminate-existing --console \
  --device $DEVICE $BUNDLE_ID -- -debugOpenBook <书号> -pageMode curl -debugAutoTurn YES
```

### 性能录制

用 Release + `DEBUGHOOKS` 构建后：

```bash
xcrun xctrace record --device $DEVICE --template 'Animation Hitches' --time-limit 35s \
  --output discover.trace --launch -- $BUNDLE_ID -debugTab discover -debugAutoScroll YES
xcrun xctrace symbolicate --input discover.trace --dsym build/Build/Products/Release-iphoneos/SelfRead.app.dSYM
```

已知：真机上可能存在外部辅助功能查询（`axauditd` / 自动化模式等），会占用大量主线程时间，分析时需区分。

### 崩溃日志

```bash
xcrun devicectl device info files --device $DEVICE --domain-type systemCrashLogs | grep SelfRead
xcrun devicectl device copy from --device $DEVICE --domain-type systemCrashLogs --source <文件名> --destination <本地路径>
```

崩溃报告不含异常原因时，用 `--console` 运行复现即可看到 `reason`。

## 已知坑

- iOS 27 双面仿真翻页（`pageCurl` + `isDoubleSided` + 书脊在左）：**无动画** `setViewControllers` 只接受 1 个页面，**带动画**必须传正面 + 纸背 2 个，否则抛 `NSInvalidArgumentException`。见 `PagedReaderController.controllers(for:animated:)`。
- 翻页动画进行中不能重设页面，布局变化需等动画结束后再刷新。
- 列表文案的繁简转换必须在加载时于后台完成，不要在 `body` 里现场转换（滑动会卡）。
- `.task(id:)` 在视图重新出现时也会执行，需自行判断是否真的需要重新加载。
- 分页模式进度**只在用户翻页时更新**；定位 / 重新排版（如状态栏隐藏导致尺寸变化）不得改写进度，否则每次排版都会前移。保存的段落取“本页内第一个开始的段落”，保证 `page(forParagraph:)` 可往返（见 `PageLayoutTests`）。
- 滚动模式恢复位置：LazyVStack 中按估算高度跳转会落在目标附近，需重复 `scrollTo` 直到目标在顶部，期间不记录进度。
- 滚动模式按点滚动（自动滚动、点击翻屏）不要用 `ScrollPosition.scrollTo(y:)`：LazyVStack 估算高度不断变化，其坐标与 `ScrollGeometry.contentOffset` 对不上，实测会倒退或乱跳。改为通过 `ScrollViewResolver` 拿到底层 `UIScrollView` 直接设 `contentOffset`。
- 分页正文不要用 `lineBreakStrategy = .pushOut`：会提前换行，两端对齐后上一行字距被拉得很开。
- 调试日志用 `NSLog`：`print` 写入管道会被缓冲，进程被强制结束时会丢失。
- `UIBackgroundModes` 等无法用 `INFOPLIST_KEY_` 生成的键，写在 `project.yml` 的 `info.properties`（生成 `SelfRead/Info.plist` 并与自动生成项合并）。

## 协作约定

- 界面设计与交互改动：先和用户讨论方案，确认后再实现。
- 代码注释、文档、提交说明使用简体中文；提交格式 `类型: 中文简述`（feat / fix / refactor / docs / test / chore）。
- 只在用户要求时提交；提交前检查 `git diff --cached`。
