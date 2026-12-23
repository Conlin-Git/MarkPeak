# AnyPeak

原生轻量的 macOS 万能文件预览编辑器，原名 MarkPeak。一个窗口里用标签页打开 Markdown、代码、PDF、照片、表格、Word、音视频、压缩包和数据文件。

为了让旧版本能继续自动更新，应用文件名、Bundle ID（`com.conlin.MarkPeak`）、签名和安装包名称仍沿用 MarkPeak，访达和界面里显示为 AnyPeak。

## 能打开什么

| 格式 | 能做什么 |
| --- | --- |
| Markdown | 所见即所得与源码双向编辑、简历排版、导出 PDF / Word / HTML / 长图 |
| 文本、代码、配置 | 编辑并保持原编码和换行符、高亮、正则查找替换、JSON 排版与校验。超过 5 MB 只读浏览 |
| PDF | 单页、连续、双页，缩略图、目录、全文查找，深色纸面反色。高亮、下划线、删除线、便签。手写签名和印章（可去白底），固化后不能再被移动。页面旋转、删除、重排、插入、导出，提取全文为 Markdown。加密文件可输入密码并移除密码另存 |
| 照片 | PNG、JPG、HEIC、WebP、GIF、AVIF、TIFF、BMP、PSD、SVG、相机 RAW 和实况照片。←/→ 切换同目录图片，拍摄信息，划选图中文字，一键抠图。裁剪、旋转、拉直、翻转、改尺寸、压缩、转格式。实况照片导出 GIF、视频和静态图。系统不能写 WebP，另存时不提供 |
| 表格 | CSV、TSV 完全可编辑，没改的内容逐字节不变。xlsx、xls 的纯数据表可改单元格，含公式、宏、图表等会丢失的内容时自动只读。冻结标题行、筛选、跨工作表查找、复制为 Markdown 表格、导出 CSV 和 PDF |
| Word | docx 还原版面，目录、查找、打印，一键转为 Markdown（图片存到 `assets/`）。doc、rtf、rtfd 可看可搜 |
| 压缩包 | zip、7z、tar、gz、tgz、bz2、xz、rar。不解压直接看里面的文件，支持 GBK 文件名和加密 zip。可单独拖出或解压 |
| 音视频 | mp4、mov、m4v、mp3、m4a、wav、flac 等。0.5–2 倍速、逐帧、截帧存 PNG、显示分辨率、帧率、编码和码率 |
| 网页、电子书 | html 可在页面和源码之间切换并编辑，webarchive、mhtml 离线显示。epub 有目录、全书查找，记住读到哪里 |
| plist、SQLite、JSON Lines | plist 键值树与 XML。SQLite 只读浏览、排序、筛选、看建表语句、导出 CSV。JSON Lines 树状和表格两种看法，标出坏行 |
| 字体、邮件、日程、名片 | 字形网格与试打，邮件正文和附件，日程与名片卡片 |
| 演示文稿、iWork 等 | 交给系统预览。mkv、webm、avi 等系统播不了的格式提示用其他应用打开 |

- 从访达或侧栏打开的文件合并到同一窗口的标签页，拖出去就成为独立窗口。
- 文件夹侧栏（⌃⌘S）可按「全部、文档、表格、图片、媒体/压缩包」筛选。⇧⌘F 搜索文件名和正文，正文包括代码、PDF、Word 和 PPT。
- 对比两个文件：侧栏里按住 ⌘ 选两个，或右键「与当前文件对比」，也可以把第二个文件拖进窗口的右半边。支持文本、代码、PDF、Word、PPT 和照片。
- ⇧⌘V 预览剪贴板：JSON 自动排版，Base64 自动解码，图片和 PDF 直接打开。
- 设置里可以按格式设为默认打开方式，也可以改回原来的应用。
- 打开的网页、SVG、Word 和电子书都不联网，也不运行文件里的脚本。

## Markdown

- 访达中选中 Markdown 文件按空格即可预览，效果与应用内一致（启动过一次 MarkPeak 后生效）。
- ⌥⌘O 快速打开，⌃⌘O 打开其他文件夹。没有选定文件夹时，侧栏跟随当前文稿所在的位置。
- 设置（⌘,）：6 套主题，正文和代码字体、字号、行距、正文宽度，阅读与写作选项，富文本样式。
- 文稿被其他应用修改后自动刷新并保持阅读位置，有未保存的修改时由你选择保留哪一份。
- 预览支持脚注、`[!NOTE]` 等提示块、`[TOC]`、`==高亮==` 和 YAML 文首信息，编辑时显示源码。
- 专注模式、打字机模式和底部字数在「显示」菜单中开关。再次打开文稿会回到上次阅读的位置。
- ⇧⌘O 显示或收起文档大纲，⌘R 刷新本地图片。预览时点击图片放大，导出菜单可查看字数和预计阅读时间。
- 保存文稿后，粘贴或拖入单张图片会写入同级 assets 目录（单张最多 25 MB）。源码支持列表续行、Tab 缩进和 ⇧Tab 取消缩进。
- 编辑时点选图片可调整：拖四角改大小，拖上方圆点旋转，拖图片本身移到别处（或 ⌥↑ / ⌥↓）；下方工具条可设对齐、文字绕排、宽度和角度，「还原」恢复成 `![]()`。大小写成 `<img width>`，对齐写成 `<p align>`，GitHub、Typora 等也能显示；旋转写在 `style` 里，GitHub 会忽略。
- 展开源码后用 ⌘F 查找和替换，可选区分大小写或正则。导航最多收集 5,001 处，全部替换覆盖完整源码，替换内容按普通文本处理。
- 阅读模式按需离线加载 KaTeX 0.16.47 和 Mermaid 11.17.2（MIT，许可随 Resources/web/math 分发）。编辑时保留公式和图表源码。

- 可设为 `.md` 默认打开方式（首次启动会询问，也可在「MarkPeak」菜单中设置）
- 打开即渲染为排版好的 HTML：代码高亮、表格、任务列表、本地图片
- 带格式复制（⇧⌘C）：粘贴到公众号、Notion、Word、邮件等保持排版；有选中内容时只复制选中部分；右键点工具栏的复制按钮，或在导出菜单里可选 5 种样式
- 导出 PDF（⇧⌘E，可选纸张、页码、目录书签）/ Word / HTML（⌥⌘E，自包含，本地图片内嵌）/ 长图（手机或桌面宽度，太长时分张）/ 打印（⌘P）
- 深色 / 浅色：工具栏一键切换，或「显示 › 外观」选择跟随系统
- 检查更新：默认每天自动检查一次，可关闭，也可在「MarkPeak › 检查更新…」手动检查；有新版本时下载、校验后原位替换并重新打开
- 预览 ⌘1（只读）· 编辑 ⌘2（默认全宽所见即所得，可展开左侧 Markdown 源码双向编辑）；切换时保持当前阅读位置；⌘+ / ⌘- 缩放
- 查找 ⌘F：高亮全部匹配，↩ / ⌘G 下一个，⇧↩ / ⇧⌘G 上一个，Esc 关闭；展开源码面板时查找 Markdown 源码，收起面板或预览时查找渲染结果
- 编辑（⌘2）：右侧直接在排版好的页面上编辑，保存仍是 Markdown（只支持 Markdown 能表达的格式，未改动的内容原样保留），与左侧源码实时同步；新建空白文档默认进入编辑
  - 编辑时默认收起源码面板，可直接全宽书写。格式工具栏最左侧的按钮可展开或收起源码，同一窗口切换模式会保留选择，再展开会恢复原分栏宽度。
  - 工具栏作用于光标所在的一侧：右侧直接改格式，左侧插入对应的 Markdown 语法
  - 顶部格式工具栏，不懂 Markdown 也能用：撤销 / 重做、段落样式（正文、标题 1–6）、粗体、斜体、删除线、行内代码、链接、无序 / 有序 / 任务列表、引用、代码块、表格（插入、增删行列）、分割线、插入图片；按钮随光标位置高亮当前格式
  - 行首输入 `# ` ~ `###### `、`- `、`1. `、`> `、`[ ] ` 转为标题 / 列表 / 引用 / 任务；单独一行 ```` ```lang ```` 或 `---` 回车转为代码块 / 分割线；代码块末尾空行再回车跳出
  - 选中文字时浮出格式工具栏；「格式」菜单：正文 ⌥⌘0、标题 ⌥⌘1–6、粗体 ⌘B、斜体 ⌘I、删除线 ⇧⌘X、行内代码 ⌘E、链接 ⌘K、引用 ⇧⌘.、无序 ⇧⌘8、有序 ⇧⌘7、任务 ⇧⌘9、代码块 ⌥⌘C、分割线、表格
  - 列表中 Tab / ⇧Tab 缩进，表格中 Tab 切换单元格（末格追加一行）；点代码块右上角的语言标签可修改语言；⌘ 点击打开链接；粘贴外部富文本时转为 Markdown 格式

## 写简历

「简历」菜单可从模板新建，或给现有文稿打开「用简历样式排版」。设置保存在文首信息里：

```yaml
---
resume: classic        # classic 经典、modern 简约、serif 宋体
color: "#1F4E8C"       # 主题色
one-page: true         # 智能一页
photo: assets/me.jpg   # 形象照，相对路径
photo-width: 26mm      # 相框宽度，18–40 毫米
photo-shape: circle    # rect 矩形（默认，5:7）、rounded 圆角、square 方形、circle 圆形
photo-side: left       # 放在页头左侧，默认右侧
photo-zoom: 1.5        # 照片在相框里放大 1–5 倍
photo-rotate: -8       # 照片在相框里旋转的角度
photo-position: 50% 30%  # 取景位置，默认居中
job: 前端工程师         # 用于导出文件名「姓名-岗位」
base: 简历.md          # 岗位版本对应的主简历，由「为岗位另存一份」写入
---
```

- 一级标题是姓名，第一个二级标题之前的内容是页头。二到四级标题里最后一个竖线后的文字靠右，如 `### 公司 · 职位 | 2022.03 - 至今`。
- 形象照在简历设置栏的「形象照…」里调整，编辑时也可以点选页面上的照片直接拖动取景、滚动缩放。缩放、旋转和取景只发生在相框里，正文只避让相框的大小；原图不改动，参数写在文首信息里。
- 屏幕上的每张 A4 纸就是 PDF 的一页。列表项不跨页，标题不留在页尾。
- 「投递前检查」不联网，规则见 `Sources/MarkPeak/Engines/Markdown/Resume/ResumeCheck.swift`。

## 源码结构

- `Sources/MarkPeak/App`：应用入口、菜单、设置、更新和音羽托管。
- `Workspace`：格式识别、统一外壳、侧栏、搜索、对比和剪贴板预览。
- `Core`：会话协议、文稿模型、离线网页与文件桥接、未保存修改保护。
- `Engines`：每种格式一个目录，都实现 `ViewerSession`。
- `Resources/web/office`：离线 Office 前端库，许可在 `LICENSES`。

## 构建

```bash
./scripts/build.sh            # 生成 .build/app.noindex/MarkPeak.app
./scripts/build.sh --install  # 安装到 /Applications 并向系统注册
swift scripts/make-icon.swift Resources  # 重新生成图标（AppIcon.icns 和 macOS 26 的分层图标 AppIcon.icon）
./scripts/release.sh package  # 本地打包并验签
```

检查更新读取 Info.plist 的 `MarkPeakUpdateRepository`（默认 `Conlin-Git/MarkPeak`）的最新 Release，安装包为 `MarkPeak-<版本>.zip`。

空格预览是应用内的扩展 `Contents/PlugIns/MarkPeakQuickLook.appex`，源码在 `Sources/MarkPeakQuickLook`，直接使用主应用的 `Resources/web`。它在沙盒中运行，权限见 `Resources/QuickLook/QuickLook.entitlements`。主题与排版设置由 `Sources/MarkPeakStyle` 共用。

渲染依赖 markdown-it 14.3.2 与 highlight.js 11.11.1（已打包在 `Resources/web/`）。

## 签名与发版

构建正式应用需要本项目的品牌证书和私钥。签名指纹、仓库与产物路径见 [release.conf](scripts/release.conf)。证书缺失时构建停止。请保留 Bundle ID 和签名身份，避免影响已有系统授权。自签名无法替代 Apple 公证。

请把 Sparkle 的 `generate_keys` 和 `sign_update` 放在 `~/Library/Developer/Sparkle/bin`，或设置 `SPARKLE_BIN`。脚本使用钥匙串中的更新密钥，为每个安装包生成同名 `.sig`。应用内下载会在使用安装包前验证 Ed25519 签名。发布前递增版本号和构建号。

```bash
./scripts/release.sh package   # 只在本地构建、打包并验签
./scripts/release.sh verify    # 复验本地产物
./scripts/release.sh publish   # 提交并推送后，重新打包并创建 GitHub Release
```

音羽 2.1.0 起由宿主统一更新私有副本。托管版与独立版使用同一份程序，由 `scripts/hosted.sh` 加上音羽标记和设置清单后重新签名，打包时不需要音羽仓库。Otoha- 开头的签名附件仅供音羽使用。

音羽按 [OtohaSettings.json](Resources/OtohaSettings.json) 在自己的窗口里显示设置，托管时的行为见 [HostedMode.swift](Sources/MarkPeak/App/HostedMode.swift)。新增或修改偏好设置时同步改清单，测试会核对键、选项和默认值。字段说明见 MacRelease 的 README。
