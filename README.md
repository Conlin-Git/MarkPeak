# MarkPeak

轻量的 macOS Markdown 阅读与编辑器。

- 可设为 `.md` 默认打开方式（首次启动会询问，也可在「MarkPeak」菜单中设置）
- 打开即渲染为排版好的 HTML：代码高亮、表格、任务列表、本地图片
- 带格式复制（⇧⌘C）：粘贴到公众号、Notion、Word、邮件等保持排版；有选中内容时只复制选中部分
- 导出 PDF（⇧⌘E，A4 分页）/ HTML（⌥⌘E，自包含，本地图片内嵌）/ 打印（⌘P）
- 深色 / 浅色：工具栏一键切换，或「显示 › 外观」选择跟随系统
- 检查更新：启动时每天自动检查一次，也可在「MarkPeak › 检查更新…」手动检查；有新版本时下载、校验后原位替换并重新打开
- 预览 ⌘1 · 分栏 ⌘2（编辑区滚动时预览同步）· 编辑 ⌘3；⌘+ / ⌘- 缩放

## 构建

```bash
./scripts/build.sh            # 生成 .build/app.noindex/MarkPeak.app
./scripts/build.sh --install  # 安装到 ~/Applications 并向系统注册
swift scripts/make-icon.swift Resources/AppIcon.icns  # 重新生成图标
./scripts/release.sh          # 发布 GitHub Release（版本号取 Info.plist，需先提交并推送）
```

检查更新读取 Info.plist 的 `MarkPeakUpdateRepository`（默认 `Conlin-Git/MarkPeak`）的最新 Release，安装包为 `MarkPeak-<版本>.zip`。

渲染依赖 markdown-it 14.3.2 与 highlight.js 11.11.1（已打包在 `Resources/web/`）。
