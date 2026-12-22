<p align="center"><img src="SelfRead/Assets.xcassets/AppIcon.appiconset/icon.png" width="128" alt="阅己图标"></p>

<h1 align="center">阅己 SelfRead</h1>

<p align="center">给自己用的 iOS 看书 App：多书源、离线、听书，没有广告。</p>

## 功能

- **多书源搜索**：同时搜索所有书源，同一本书自动合并，不分简繁。
- **随时换源**：在详情页或阅读中切换书源，从对应的章节和段落接着读。
- **三种阅读方式**：上下滚动、左右平移、仿真翻页，可调字体、字号、行距、段距、主题和亮度。
- **听书**：后台播放、锁屏控制、语速、音色和定时关闭。
- **自动阅读**：自动滚动或定时翻页，点一下暂停。
- **离线下载**：中断后接着下，检查到更新时自动缓存新章节。
- **书内全文搜索**：在已下载的章节里找人名、找伏笔。
- **屏蔽词**：自动清洗正文里的广告，也可以自己添加屏蔽词，只影响显示。
- **书架**：在读、养肥、看完三个分组，多种排序，更新提醒和阅读统计。
- **简繁转换**：一键切换简体和原文。

## 环境要求

- iOS 27 及以上
- Xcode 27.2 及以上
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.49 及以上（只在修改 `project.yml` 后需要）

## 构建

```bash
cp Config/Local.example.xcconfig Config/Local.xcconfig   # 填写自己的 Bundle ID 和团队 ID
open SelfRead.xcodeproj
```

选择自己的设备，运行 `SelfRead` 即可。

运行单元测试：

```bash
xcodebuild -project SelfRead.xcodeproj -scheme SelfRead \
  -destination "platform=iOS,id=<设备 UDID>" -derivedDataPath build test
```

## 工程结构

| 目录 | 内容 |
|---|---|
| `SelfRead/App` | 入口与依赖容器 |
| `SelfRead/Engine` | 网络请求与网站验证 |
| `SelfRead/Sources` | 书源框架、聚合搜索、换源匹配、解析模板 |
| `SelfRead/Data` | 书架、缓存、下载、正文清洗、阅读统计 |
| `SelfRead/Views` | 界面 |
| `design/icon` | 图标的 Metal 渲染源文件 |

更详细的设计说明和踩过的坑见 [CLAUDE.md](CLAUDE.md)。

## 新增书源

1. 在 `SelfRead/Sources/` 下新建目录，实现 `BookSource` 协议：列表、搜索、详情、目录、正文。
2. 网页结构与现有模板相同时，只需填写 `JieqiTemplate` 的配置；差别较大时自己写解析。
3. 把它加入 `SourceRegistry.builtIn`，缓存、下载、清洗、搜索合并和换源就会自动生效。
4. 补上页面样本和解析测试。

## 说明

App 本身不提供书籍内容，阅读和离线缓存的内容均来自第三方网站，版权归原作者和网站所有。请遵守相关网站的使用条款，支持正版。

## 许可证

代码以 [MIT](LICENSE) 许可证发布。`SelfReadTests/Fixtures` 中的网页样本仅用于解析测试，其中的正文和简介已换成自编文字；网页本身的版权归原网站所有，不在 MIT 授权范围内。
