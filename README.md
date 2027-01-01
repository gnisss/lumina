<div align="center">

<img src="docs/showcase/lumina.png" alt="Lumina App 图标" width="96" height="96">

# Lumina

**让 AI 用上你的灵感库**

免费使用 · 个人与团队均可用于商业工作 · macOS 26 及以上 · Apple Silicon

在 Mac 上收藏图片和视频，通过 MCP 让 Codex、Cursor、Antigravity 和 Claude 直接查阅你的设计参考。

[下载安装包](https://github.com/gnisss/lumina/releases) · [产品演示](#-为-ai-参考库打造的完整工作流) · [团队共享](#与团队共享文件夹) · [接入 AI 编程软件](#-一分钟接入-ai-编程软件mcp) · [安装说明](#安装说明) · [问题反馈](https://github.com/gnisss/lumina/issues)

</div>

![Lumina 的 Mac 素材库以瀑布流展示图片和视频，左侧可按文件夹和标签浏览](docs/showcase/01-library.jpg)

## 安装说明

在 [Releases](https://github.com/gnisss/lumina/releases) 的最新正式版下展开 **Assets**，选择所需的附件。旧版安装包已归档。如果页面尚未列出正式版，请等待新版上线。已安装的 Lumina 可以继续使用，无需卸载。

| 设备 | 下载文件 | 安装方法 |
| --- | --- | --- |
| Mac | `Lumina-…-arm64.dmg` | 打开镜像，将 Lumina 拖入「应用程序」。已有用户可在应用内检查更新。 |
| Chrome | `Lumina-Browser-Extension-….zip` | 解压后打开 `chrome://extensions/`，开启开发者模式，点击「加载已解压的扩展程序」，选择包含 `manifest.json` 的目录，在 Lumina 的采集器设置中配对。 |
| Android | `Lumina-Preview-…-arm64.apk` | 在 Android 9 及以上的 ARM64 设备上安装预览端，扫描 Mac 生成的二维码，按只读权限浏览素材。 |

安装 Lumina 只需要对应的安装包。签名和更新清单供客户端自动校验使用。第三方工具源码和构建说明供有需要的用户查阅。GitHub 自动生成的 Source code 压缩包仅包含本页文档、演示图片和许可声明。

## 🎯 为什么需要 Lumina

想让 AI 做出你喜欢的页面，可以直接给它看你收藏的作品。比如，你记得一张暖色的日落山景，想用它的配色做网站。接入 Lumina 后，就能把这个需求直接交给编程助手。

> 从 Lumina 找出带「山脊」和「暖调」标签的参考图，先让我选一张，再用它的配色和明暗层次设计一个山居网站首页。

Mac 原生客户端支持瀑布流浏览、键盘导航和多选批处理。原件可以放在 Mac 或已挂载的 NAS 上。Lumina 在本机缓存缩略图、视频预览和搜索索引，方便你和 AI 从同一个素材库里找参考。

## ✨ 为 AI 参考库打造的完整工作流

### 从网页收集灵感

把图片或视频拖到 Chrome 扩展的悬浮球，或选择「采集当前页」批量收集。扩展支持 Pinterest 图板和 X 帖子等来源，保存素材时会保留原网页链接，方便回访。

![Chrome 采集器可选择目标文件夹、拖入图片或视频、整页采集或粘贴链接](docs/showcase/02-collector.jpg)

### 按颜色找图，复制整套配色

忘了文件名，还可以按主色调、标签和评分筛选。打开「暮色山海」的详情，就能复制整套配色，支持 HEX、RGB、CSS 和 JSON 等格式。

![暮色山海的原图和详情面板，展示主色调、星级、标签和五种颜色的 HEX 色值](docs/showcase/03-color-search.jpg)

### 让编程助手看着参考图做设计

[通过 MCP 接入 Lumina](#-一分钟接入-ai-编程软件mcp) 后，编程助手可以检索素材、读取原图或预览。下图用「暮色山海」演示如何把参考图的配色和山脊层次用在网页上。

![给编程助手的指令，以及以暮色山海为参考的山居网站设计示例](docs/showcase/04-mcp.jpg)

### 让 AI 写描述，你来挑片

通过 OpenAI 兼容接口或 Gemini 原生接口接入视觉模型后，Lumina 可以为图片和完整视频生成中文描述和标签。审片时，用底部胶片条切换素材，在右侧核对描述、调整标签和打星。批量整理前，也可以先请助手列出修改提案，确认后再应用。

![Lumina 深色审片窗口，底部是胶片条，右侧展示星级、主色调、标签和画面描述](docs/showcase/05-review.jpg)

### 把参考图带到手机上

在 Mac 上右键点击文件夹，选择「分享文件夹」→「手机预览」，用 Android 预览端扫码连接。手机端可以只读浏览图片和视频，提前缓存的素材离线也能查看。

![Mac 深色素材库和 Android 预览端并排展示同一组设计素材](docs/showcase/06-android.jpg)

### 与团队共享文件夹

**一个素材库，全团队一起用。** 在 Mac 上右键点击项目文件夹，选择「分享文件夹」，就能创建点对点加密分享链接。给客户发一条仅浏览的链接，给设计团队发一条可编辑的链接。每条链接都能单独设置有效期，也能随时撤销。

![共享素材库演示，左侧为品牌视觉参考文件夹设置 7 天可编辑权限，右侧显示成员正在上传的山景图和排队中的海报](docs/showcase/07-team-sharing.jpg)

成员可以在线浏览、按需缓存或在有下载权限时完整离线，视频支持边下边播。获得编辑权限的成员还可以排队上传素材、修改标签和描述，或从分享方的素材库删除共享素材。同步时，分享方需保持 Lumina 在线并打开对应素材库。

*以上界面使用演示素材，上传进度为模拟数据。山居网站是设计示例，手机画面由 Android 预览端的界面代码渲染。*

## 🤖 一分钟接入 AI 编程软件（MCP）

`lumina-server --mcp` 提供标准 **Model Context Protocol (MCP)** stdio 服务，让各大 AI 编程工具直接拥有检索、读取与安全整理素材库的能力。

### 一键配置（Codex / Antigravity）

将 `Lumina.app` 安装至 `/Applications` 后，运行脚本即可自动写入 `~/.codex/config.toml` 与 `~/.gemini/config/mcp_config.json`：

```bash
bash /Applications/Lumina.app/Contents/Resources/install-mcp.sh --library "你的素材库完整路径"
```

### 手动配置（Cursor / Claude Desktop / 其他 MCP 客户端）

```json
{
  "mcpServers": {
    "lumina": {
      "command": "/Applications/Lumina.app/Contents/MacOS/lumina-server",
      "args": [
        "--mcp",
        "--library",
        "<素材库目录>"
      ]
    }
  }
}
```

请将示例中的路径替换为实际素材库目录。NAS 素材库需要先在 Finder 中挂载。

<details>
<summary>查看 MCP 暴露的工具与安全写入机制</summary>

- **精准检索与读取**：
  - `search_assets`：按关键词、媒体类型、文件夹、包含/排除标签、最低评分、主色调（Hex + 占比）、是否未打标多维筛选，支持分页与摘要/完整字段控制。
  - `get_asset`：按 ID 或 `lumina://asset/ID` 批量获取素材元数据，并按需返回原图、缩略图或视频雪碧图路径。
  - `list_folders` / `list_tags` / `library_info`：查看分类目录、高频词表与素材库状态。
- **可控的安全写入（不盲改你的库）**：
  - `create_folder`：新建分类文件夹。
  - `propose_changes` → `list_pending_proposals` → `apply_changes`：AI 先生成批量修改提案（标签、文件夹、画面描述、备注、评分、收藏），确认后再原子写入。
  - `undo_changes`：随时按会话批次撤销刚刚应用的批量修改。
  - `rebuild_index`：从磁盘全量重建本地索引。

</details>

## 反馈与许可

遇到问题可在 [Issues](https://github.com/gnisss/lumina/issues) 提交使用的版本、系统和复现步骤。截图请先遮住私人素材、分享链接和密钥。

Lumina 采用免费闭源模式。个人和组织可免费用于日常及商业工作。请分享官方下载页面，未经授权请勿修改、转售或向组织外分发软件。详情见[免费软件最终用户许可协议](LICENSE)。

许可按版本区分。此前按 MIT 发布的版本继续适用[原有授权](NOTICE)。随附的第三方组件各自保留原许可，包括 [Tailcat](notices/Tailcat-LICENSE.txt) 和 [ZXing](notices/ZXing-LICENSE.txt)。Mac 安装包内的独立视频工具另附许可及[来源说明](notices/video-tools.txt)。
