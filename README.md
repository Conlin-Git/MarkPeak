# MarkPeak

轻量的 macOS Markdown 阅读与编辑器。

- ⇧⌘O 显示或收起文档大纲，⌘R 刷新本地图片。预览时点击图片放大，导出菜单可查看字数和预计阅读时间。
- 保存文稿后，粘贴或拖入单张图片会写入同级 assets 目录（单张最多 25 MB）。源码支持列表续行、Tab 缩进和 ⇧Tab 取消缩进。
- 展开源码后用 ⌘F 查找和替换，可选区分大小写或正则。导航最多收集 5,001 处，全部替换覆盖完整源码，替换内容按普通文本处理。
- 阅读模式按需离线加载 KaTeX 0.16.47 和 Mermaid 11.17.2（MIT，许可随 Resources/web/math 分发）。编辑时保留公式和图表源码。

- 可设为 `.md` 默认打开方式（首次启动会询问，也可在「MarkPeak」菜单中设置）
- 打开即渲染为排版好的 HTML：代码高亮、表格、任务列表、本地图片
- 带格式复制（⇧⌘C）：粘贴到公众号、Notion、Word、邮件等保持排版；有选中内容时只复制选中部分
- 导出 PDF（⇧⌘E，A4 分页）/ HTML（⌥⌘E，自包含，本地图片内嵌）/ 打印（⌘P）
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

## 构建

```bash
./scripts/build.sh            # 生成 .build/app.noindex/MarkPeak.app
./scripts/build.sh --install  # 安装到 /Applications 并向系统注册
swift scripts/make-icon.swift Resources/AppIcon.icns  # 重新生成图标
./scripts/release.sh package  # 本地打包并验签
```

检查更新读取 Info.plist 的 `MarkPeakUpdateRepository`（默认 `Conlin-Git/MarkPeak`）的最新 Release，安装包为 `MarkPeak-<版本>.zip`。

渲染依赖 markdown-it 14.3.2 与 highlight.js 11.11.1（已打包在 `Resources/web/`）。

## 签名与发版

构建正式应用需要本项目的品牌证书和私钥。签名指纹、仓库与产物路径见 [release.conf](scripts/release.conf)。证书缺失时构建停止。请保留 Bundle ID 和签名身份，避免影响已有系统授权。自签名无法替代 Apple 公证。

请把 Sparkle 的 `generate_keys` 和 `sign_update` 放在 `~/Library/Developer/Sparkle/bin`，或设置 `SPARKLE_BIN`。脚本使用钥匙串中的更新密钥，为每个安装包生成同名 `.sig`。应用内下载会在使用安装包前验证 Ed25519 签名。发布前递增版本号和构建号。

```bash
./scripts/release.sh package   # 只在本地构建、打包并验签
./scripts/release.sh verify    # 复验本地产物
./scripts/release.sh publish   # 提交并推送后，重新打包并创建 GitHub Release
```

音羽 2.1.0 起由宿主统一更新私有副本。发布时需在同级目录准备 Misaka 仓库及匹配的适配补丁，或用 OTOHA_PROJECT 指定仓库路径。Otoha- 开头的签名附件仅供音羽使用。
