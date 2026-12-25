# Lumina — macOS 原生灵感收集 App（Rust 核心 + SwiftUI Liquid Glass + MCP + Chrome 插件）

面向 macOS 26/27 打造的本地优先灵感与素材管理工具，功能架构对标 SOOTY：

- **Rust 核心引擎（`crates/`）**：
  - `lumina-core`：透明文件夹存储（`assets/<ULID>/原文件 + metadata.json`，自动记录 `source_url` 与采集时页面 `page_url`）、支持独立自定义缓存目录（`--cache-dir` / `$LUMINA_CACHE_DIR`）、ULID 校验与文件名消毒、SQLite 索引（支持中文子串与 URL 多词 AND 检索、未打标筛选、标签/文件夹分面计数、主色调匹配、分页）及原子可撤销的 `ChangeProposal` 栈。
  - `lumina-media`：图片缩略图（RGBA 自动白底合成，HEIC/PSD/RAW/SVG 在 macOS 回退 `sips`）、主色调与像素占比提取、基于 `ffprobe` / `ffmpeg` 的视频元数据探测、关键帧与全片均匀悬停预览雪碧图生成（关闭 stdin/stdout 防止污染 MCP 流）。
  - **lumina-agent** 支持 OpenAI 兼容和 Gemini 原生两种协议。可在 App 设置里选择，或用 LUMINA_VLM_PROTOCOL（openai / gemini）、LUMINA_VLM_ENDPOINT、LUMINA_VLM_MODEL 和 LUMINA_VLM_API_KEY 指定。旧配置 open_ai 继续有效，旧版 Ollama 地址按同一主机的 OpenAI 兼容接口解析。
  - 自动打标和手动建议均向所选模型发送预览图、本图已有标签（最多 32 个）和库内常用标签（最多 96 个），用于复用词表、减少同义重复和生成可检索的画面描述。浏览器采集只补标签和空缺描述。App 的「Agent 建议」可新增标签、删除明确提出移除的视觉标签，并补充空缺的画面描述。保留已有描述、分类和模型未提及的标签。
  - `lumina-server`：
    - `--mcp`：标准 JSON-RPC 2.0 **MCP Stdio Server**（`search_assets`、`get_asset`、`list_folders`、`list_tags`、`library_info`、`rebuild_index`、`propose_changes`、`list_pending_proposals`、`apply_changes`、`undo_changes`）。
    - `--http`：本机 `127.0.0.1:41590` Bearer Token 认证 API（`/api/v1/health`、`/api/v1/stats`、`/api/v1/search`、`/api/v1/assets/{id}` GET/PATCH/DELETE、`/api/v1/assets/{id}/thumbnail`、`/api/v1/assets/{id}/file`、`/api/v1/assets/{id}/auto-tag`（只生成建议）、`/api/v1/assets/{id}/agent-tag`（直接写入）、`/api/v1/ingest`、`/api/v1/import`、`/api/v1/undo`）。首次启动自动在 `<library>/.lumina/api_token` 生成 160-bit 随机 Token（权限 `0600`），可用 `--print-token` 查看。
  - `lumina-ffi`：通过 UniFFI 将 Rust 核心引擎导出为原生 Swift API（含 `import_file`、`search_json`、`stats_json`、`propose_tags_json`、`apply_proposal_json`、`undo_last`、`delete_asset`）。
- **macOS 原生外壳（`macos/`）**：
  - SwiftUI + Liquid Glass，内建 **常驻菜单栏图标与后台服务托管**（`MenuBarExtra` + `ServerManager`）：自动查找并拉起 `lumina-server --http`、自动读取 `.lumina/api_token`、关闭主窗口后继续驻留菜单栏响应 Chrome 插件采集，并支持一键开启/关闭 `launchd` 开机自启（`~/Library/LaunchAgents/com.lumina.server.plist`）与复制 API Token。
  - 纯净真比例瀑布流（支持右上角滑块等比缩放列数）、双击大图滚轮缩放预览、主色调一键多格式复制与筛选、缩略图异步缓存、拖放导入、评分/标签/备注编辑、Agent 单张及批量自动写回、删除确认与 `⌘⌥Z` 撤销。
  - 注：编译 SwiftUI Liquid Glass 宏需要安装 **Xcode 26+** 并将 `xcode-select` 指向 Xcode。
- **Google Chrome 采集插件（`browser-extension/`，Manifest V3）**：
  - 分类文件夹由 App 管理。侧边栏右键或选中分类后按 Delete，确认后只删除分类，保留素材及其其他分类。插件默认不归类，只能选择已有文件夹。目标被删除或改名后，采集照常保存，自动打标只写标签与描述。
  - 扩展申请 HTTP 和 HTTPS 网站访问权限，用于扫描网页和读取待采集的媒体。连接 Token 保存在 `chrome.storage.local`。
  - **最高分辨率优先采集**：共用 `src/media_candidates.js` 规则库，按分辨率降序生成候选列表并由服务端逐个回退校验，深度适配 **Pinterest**（`/originals/` 并自动探测 `.png/.jpg/.webp`）、**X / Twitter**（`name=orig`、旧版 `:large` 与原尺寸头像）、**Behance**（`/source/`）、**ArtStation**（`/4k/`）、**Dribbble / Unsplash / 花瓣 / 小红书 / 微博 / Pixiv / Shopify / WordPress** 及 **Next.js `/_next/image`** 反代解包；同时优先读取 `<a href>` 直链、`data-original` / `data-full-src` 等属性与 `<picture><source srcset>`。
  - 同时记录素材直链/原帖 `source_url` 与采集时页面 `page_url`；支持右键保存、拖拽到顶部玻璃条保存（提示实际保存的原图宽高）、以及弹窗并发扫描（阈值 160px，兼容 Pinterest `236x` 瀑布流卡片）与旧标签页按需注入。

## 快速开始

1. **编译与测试 Rust 后端**：
   ```bash
   make rust-test
   make rust-clippy
   make rust-release
   ```
2. **启动本地采集服务并获取 API Token**：
   ```bash
   make run-http
   make print-token
   ```
3. **接入 Codex / Antigravity / Cursor（MCP）**：参考根目录 `mcp-config.example.json`，将 `lumina-server --mcp --library <素材库目录> --cache-dir <缓存目录>` 添加到对应客户端的 MCP 配置中。Antigravity 的全局配置文件是 `~/.gemini/config/mcp_config.json`，配置完成后重启 Antigravity，或在「Additional Options (…) → MCP Servers」中重新加载。使用已安装的 App 时，`command` 填写 `/Applications/Lumina.app/Contents/MacOS/lumina-server`。
   - 不需要拿源码仓库安装。已安装的 Lumina.app 会内置 MCP 安装器，先在 Finder 挂载 NAS，再让 Codex 或 Antigravity 执行 `bash /Applications/Lumina.app/Contents/Resources/install-mcp.sh`。脚本会在已挂载卷的根目录及其下一级目录中查找同时包含 `assets/` 和 `.lumina/` 的素材库。找到唯一的库后，脚本会写入两个客户端的配置，并为本机创建独立缓存。存在多个库或目录更深时，请指定完整路径，例如 `bash /Applications/Lumina.app/Contents/Resources/install-mcp.sh --library "<已挂载的素材库目录>"`。
4. **加载 Chrome 插件**：打开 `chrome://extensions`，开启「开发者模式」，点击「加载已解压的扩展程序」，选择本仓库中的 `browser-extension` 目录，在弹窗中填入 `make print-token` 输出的 Token 并保存。
5. **运行 macOS App**（需 Xcode 26+）：
   ```bash
   make run
   ```
   打开后点击工具栏「连接设置」填入端口与 API Token 即可直连本地素材库。

## 下载和安装发布包

GitHub 仓库的 **[Releases](https://github.com/gnisss/lumina/releases/latest)** 页面提供可直接下载的 macOS 安装包和浏览器插件压缩包。源码仓库中的 `dist/` 只用于本地构建，不会把构建产物混入源码提交。

### 安装 macOS App

1. 在 Releases 下载目标版本的安装包，例如 `Lumina-0.2.5-arm64.dmg`。本地构建产物位于 `dist/`。
2. 双击打开 DMG，将 `Lumina.app` 拖到「应用程序」文件夹。
3. 从「应用程序」启动 Lumina。首次启动如果 macOS 提示无法验证开发者，请在 Finder 中右键 `Lumina.app`，选择「打开」，再确认打开。
4. 在 App 的「连接设置」中选择本机素材库或 NAS 目录。浏览器插件需要 App 正在运行并保持本机采集服务可连接。

当前发布包面向 Apple Silicon（arm64）。该包未使用 Apple Developer ID 签名和公证，因此首次启动可能需要手动选择「打开」。

### 在 Lumina 内更新

从 0.2.5 起，Lumina 直接检查公开的 GitHub Releases，无需 GitHub 账号、令牌或 GitHub CLI。旧版保存的 GitHub 令牌不会被读取，可在「软件更新」中手动移除本机副本。素材库和采集插件仍使用各自的连接设置。

1. 使用 0.2.4 或更早版本且未配置 GitHub 访问时，请先从 [Releases](https://github.com/gnisss/lumina/releases/latest) 手动安装一次 0.2.5 或更高版本。已配置访问的 0.2.1–0.2.4 可在 App 内直接更新。
2. Lumina 在启动时及运行期间每 15 分钟检查一次正式版，忽略普通提交、草稿、预发布版本和旧版本。点击主窗口提醒中的「更新并重启」，也可以通过应用菜单「检查更新…」查看更新说明、手动检查或关闭自动检查。更新前请完成导入、迁移、识别及后台视频采集。
3. Lumina 下载并验证 DMG 和发布签名，替换当前 App，重启由该 App 托管的本机服务并重新打开窗口。安装目录需可写。若新版无法启动或在启动后的前三秒内退出，更新助手会尝试恢复原版本。已单独加载到浏览器的插件和其他设备上的服务需独立更新。

#### 开发与发布前的隐私检查

新克隆的开发目录请运行 `make privacy-hooks`，并为此仓库设置自己的 GitHub 隐私邮箱。提交时检查暂存快照、作者和提交说明，推送时检查待推送的提交历史和根提交。可将本机禁止公开的字符串逐行写入 Git 公共目录下的 `info/lumina-private`，此文件不入库。运行 `make privacy-check` 可主动检查。

打包脚本会检查 DMG 和插件 ZIP。发布请使用 `make release-draft`，它会在上传前检查源码历史、更新清单及四个附件，并核对草稿中的附件摘要。检查在本机执行。其他克隆需要单独启用钩子，网页直接上传不会执行本地检查。规则扫描无法识别所有敏感内容。

#### 发布可自动安装的版本

在发布 Mac 上同步调整 `Cargo.toml` 和 `scripts/package-app.sh` 中的版本号并递增构建号，执行 `make package`。发布机有对应的本地 Ed25519 私钥时，会额外生成 `.dmg.sig`。签名覆盖 DMG 的 SHA-256 摘要。私钥应单独安全备份，永远不要放入仓库、App 或共享素材库。普通开发机无需私钥即可构建手动安装包。

打包时可设置 `LUMINA_RELEASE_NOTES_FILE` 指向发布说明文本。签名成功后会同时生成公开更新清单。推送当前提交和对应的 `v主版本.次版本.修订号` 标签，运行 `make release-draft`，核对成功后再将草稿发布为最新正式版。缺失或无效的签名会阻止自动安装。私钥须与已安装客户端中的 `macos/Resources/UpdatePublicKey.txt` 配对。独立分支首次建立自己的签名体系时可执行 `swift scripts/sign-update.swift --init` 并将输出的公钥写入该文件。已有客户端不会自动信任新密钥。

### 安装浏览器插件

1. 在同一个 Release 下载 `Lumina-Browser-Extension-0.2.3.zip` 并解压。
2. 打开 Chrome 的 `chrome://extensions`，开启右上角「开发者模式」。
3. 点击「加载已解压的扩展程序」，选择解压后的 `Lumina-Browser-Extension-0.2.3` 文件夹。
4. 点击插件的「设置」，填入 Lumina App 显示或 `make print-token` 输出的 API Token，保存连接。
5. 回到需要采集的网页，点击 Lumina 插件图标或使用右键菜单采集素材。

插件不会自动创建分类文件夹。分类由 App 管理，插件只使用已经存在的分类。更新插件时，先用新版文件覆盖原插件目录，再在 `chrome://extensions` 中点击该扩展的「重新加载」，可保留连接设置。

### 采集平台视频（App 和插件 0.2.0 起）

1. 在插件选择已有分类，将 X 的 `/video/N` 地址或 YouTube、Bilibili、TikTok、Instagram、Facebook 的公开视频链接粘贴到「图片或视频地址」，点击「采集」。单次任务只处理单条视频，优先选取可用的最高分辨率，必要时合并音视频轨并封装为 MP4。
2. 解析任务提交后可关闭弹窗，重新打开可查看最近一次任务的进度。下载由连接的 Lumina 服务执行，请保持服务运行。每个视频最大 2 GiB，任务并发上限为 2，下载阶段最长 30 分钟。本机需要预留分轨与合并文件的空间。平台登录要求、地区和公开画质会影响结果。
3. 视频会保留来源链接并检查内容重复。进度查询短暂超时时会重连同一任务。若解析失败，请保持弹窗打开，插件会从已打开的原网页查找唯一可用的视频。X 视频还会按帖子编号和附件序号尝试公开嵌入页及原帖。图片和媒体直链沿用原采集流程，单个网页素材仍限 100 MiB。X 混合帖子和 `/photo/N` 优先使用已打开的帖子，必要时临时打开公开嵌入页，按附件位置匹配。

服务提供需要 Token 的 `POST /api/v1/videos` 和 `GET /api/v1/videos/{id}`。任务进度仅存在服务内存中，重启后不恢复。使用远程服务时，请将服务端也更新至 0.2.3。

Apple Silicon 发行包内置 yt-dlp、FFmpeg、FFprobe 和 Deno。首次执行 `make package` 时，`scripts/bundle-video-tools.sh` 下载指定版本并校验 SHA-256，缓存位于 `.build/video-tools/`。工具与许可说明位于 App 的 `Contents/Resources/video-tools/`。直接运行源码时可使用 Homebrew 安装的工具，或用 `LUMINA_FFMPEG_DIR` 指定工具目录。

## 连接 NAS 和远程素材库

- 打开右上角「已连接」或「连接设置」→「服务与目录」→「NAS · SMB」。已在 Finder 挂载的共享可直接「选择目录」。尚未挂载时输入 `smb://nas.local/共享名`，点击「连接 NAS」，由 macOS 完成登录，然后选目录。
- 「验证连接」在所选目录创建独立的临时文件夹，检查读写、文件锁、重命名和删除，完成后清理。「保存并连接」启动本机服务使用该目录。共享需处于挂载状态，掉线后请重新挂载再连接。可以保存多组连接，切回「本机」可用原本的库。移除连接不会删除共享上的素材。
- NAS 使用 Lumina 的目录结构，已有 Lumina 库直接读取，普通共享中的散图需手动导入，切换不会迁移旧库。索引和缩略图在本机缓存目录，Token 和模型配置在本机应用支持目录按连接隔离。新 NAS 连接沿用本机插件 Token，模型需单独配置。建议同一时间由一台 Mac 托管同一个 SMB 库。
- 「远程服务」供已有 Lumina HTTP 服务使用。可填 `http://nas.local:41590` 或 `https://nas.example.com/lumina` 等最终地址和该库的 Token。支持代理前缀，可带末尾 `/api/v1`。验证会读取服务信息、分类和一小页素材，不覆盖当前连接。远程导入需服务端支持 `POST /api/v1/upload`。本机服务默认只监听回环地址，浏览器插件默认连接本机服务，也可在插件设置中填写远程服务地址和对应的 Token。
- 「Agent 模型」的「验证连接」只检查模型列表接口及所填模型是否在列表中，不发起推理。
- 工具栏「排序」可选名称、添加时间、修改时间、评分、文件大小及升降序。默认按添加时间降序，自动记住上次选择。

## Agent 建议

点工具栏、检查器、多选操作栏或已选素材的右键菜单，即对点击时的选中项逐张识别，无需再确认。右键未选中的素材只处理该项。最多同时识别两张，完成一张就写入一张。失败项可单独重试，如分析过程中标签、描述或分类被其他操作修改，则跳过该素材。连续写入的同一批次可用 `⌘⌥Z` 一次撤销，如中途穿插了手动编辑，则按实际写入顺序分步撤销。远程 Lumina 服务需同步升级以支持 `agent-tag`。
