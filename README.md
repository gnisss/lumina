# Lumina — macOS 原生灵感收集 App（Rust 核心 + SwiftUI Liquid Glass + MCP + Chrome 插件）

[下载最新版](https://github.com/gnisss/lumina/releases/latest) · [安装和更新](#下载和安装发布包) · [采集器配对](#安装和更新浏览器采集器)

首次使用请下载 Apple Silicon 版 DMG，应用内已包含浏览器采集器。已安装 Lumina 的用户可在应用菜单中选择「检查更新…」。

面向 macOS 26/27 打造的本地优先灵感与素材管理工具，功能架构对标 SOOTY：

- **Rust 核心引擎（`crates/`）**：
  - `lumina-core`：透明文件夹存储（`assets/<ULID>/原文件 + metadata.json`，自动记录 `source_url` 与采集时页面 `page_url`）、支持独立自定义缓存目录（`--cache-dir` / `$LUMINA_CACHE_DIR`）、ULID 校验与文件名消毒、SQLite 索引（支持中文子串与 URL 多词 AND 检索、未打标筛选、标签/文件夹分面计数、主色调匹配、分页）及原子可撤销的 `ChangeProposal` 栈。
  - `lumina-media`：图片缩略图（RGBA 自动白底合成，HEIC/PSD/RAW/SVG 在 macOS 回退 `sips`）、主色调与像素占比提取、基于 `ffprobe` / `ffmpeg` 的视频元数据探测、关键帧与全片均匀悬停预览雪碧图生成（关闭 stdin/stdout 防止污染 MCP 流）。
  - **lumina-agent** 支持 OpenAI 兼容和 Gemini 原生两种协议。可在 App 设置里选择，或用 LUMINA_VLM_PROTOCOL（openai / gemini）、LUMINA_VLM_ENDPOINT、LUMINA_VLM_MODEL 和 LUMINA_VLM_API_KEY 指定。旧配置 open_ai 继续有效，旧版 Ollama 地址按同一主机的 OpenAI 兼容接口解析。
  - 自动打标和手动建议向所选模型发送图片预览图或完整视频原件，以及该素材已有标签（最多 32 个）和库内常用标签（最多 96 个），用于复用词表、减少同义重复和生成可检索的画面描述。浏览器采集只补标签和空缺描述。App 的「Agent 建议」可新增标签、删除明确提出移除的视觉标签，并补充空缺的画面描述。保留已有描述、分类和模型未提及的标签。
  - `lumina-server`：
    - `--mcp`：标准 JSON-RPC 2.0 **MCP Stdio Server**（`search_assets`、`get_asset`、`list_folders`、`create_folder`、`list_tags`、`library_info`、`rebuild_index`、`propose_changes`、`list_pending_proposals`、`apply_changes`、`undo_changes`）。
    - `--http`：默认监听本机 `127.0.0.1:41590` 的 Bearer Token 认证 API（`/api/v1/health`、`/api/v1/stats`、`/api/v1/search`、`/api/v1/assets/{id}` GET/PATCH/DELETE、`/api/v1/assets/{id}/thumbnail`、`/api/v1/assets/{id}/file`、`/api/v1/assets/{id}/auto-tag`（只生成建议）、`/api/v1/assets/{id}/agent-tag`（直接写入）、`/api/v1/ingest`、`/api/v1/import`、`/api/v1/undo`）。首次启动自动在 `<library>/.lumina/api_token` 生成 160-bit 随机 Token（权限 `0600`），可用 `--print-token` 查看。
  - `lumina-ffi`：通过 UniFFI 将 Rust 核心引擎导出为原生 Swift API（含 `import_file`、`search_json`、`stats_json`、`propose_tags_json`、`apply_proposal_json`、`undo_last`、`delete_asset`）。
- **macOS 原生外壳（`macos/`）**：
  - SwiftUI + Liquid Glass，内建 **常驻菜单栏图标与后台服务托管**（`MenuBarExtra` + `ServerManager`）：自动查找并拉起 `lumina-server --http`、自动读取 `.lumina/api_token`、关闭主窗口后继续驻留菜单栏响应 Chrome 插件采集，并支持一键开启/关闭 `launchd` 开机自启（`~/Library/LaunchAgents/com.lumina.server.plist`）与复制 API Token。
  - 原比例瀑布流、单击详情浮窗、双击审片和底部缩略图条、主色调一键多格式复制与筛选、缩略图异步缓存、拖放导入、评分/标签/备注编辑、Agent 单张及批量自动写回、删除确认与 `⌘⌥Z` 撤销。
  - 注：编译 SwiftUI Liquid Glass 宏需要安装 **Xcode 26+** 并将 `xcode-select` 指向 Xcode。
- **Google Chrome 采集插件（`browser-extension/`，Manifest V3）**：
  - 分类文件夹由 App 管理。侧边栏右键或选中分类后按 Delete，确认后只删除分类，保留素材及其其他分类。插件默认不归类，只能选择已有文件夹。目标被删除或改名后，采集照常保存，自动打标只写标签与描述。
  - 扩展申请 HTTP 和 HTTPS 网站访问权限，用于扫描网页和读取待采集的媒体。配对使用 Chromium 本机消息通道（`nativeMessaging`），由 App 校验采集器目录并为对应扩展 ID 授权。自动配对按需读取凭据，固定连接的手动凭据保留在 `chrome.storage.local`。
  - **最高分辨率优先采集**：共用 `src/media_candidates.js` 规则库，按分辨率降序生成候选列表并由服务端逐个回退校验，深度适配 **Pinterest**（`/originals/` 并自动探测 `.png/.jpg/.webp`）、**X / Twitter**（`name=orig`、旧版 `:large` 与原尺寸头像）、**Behance**（`/source/`）、**ArtStation**（`/4k/`）、**Dribbble / Unsplash / 花瓣 / 小红书 / 微博 / Pixiv / Shopify / WordPress** 及 **Next.js `/_next/image`** 反代解包；同时优先读取 `<a href>` 直链、`data-original` / `data-full-src` 等属性与 `<picture><source srcset>`。
  - 同时记录素材直链/原帖 `source_url` 与采集时页面 `page_url`；支持右键保存、拖拽到顶部玻璃条保存（提示实际保存的原图宽高）、以及弹窗并发扫描（阈值 160px，兼容 Pinterest `236x` 瀑布流卡片）与旧标签页按需注入。

## 快速开始

1. **编译与测试 Rust 后端**：
   ```bash
   make rust-test
   make rust-clippy
   make rust-release
   ```
2. **可选，单独运行调试服务并获取 API Token**：
   ```bash
   make run-http
   make print-token
   ```
3. **接入 Codex / Antigravity / Cursor（MCP）**：参考根目录 `mcp-config.example.json`，将 `lumina-server --mcp --library <素材库目录> --cache-dir <缓存目录>` 添加到对应客户端的 MCP 配置中。Antigravity 的全局配置文件是 `~/.gemini/config/mcp_config.json`，配置完成后重启 Antigravity，或在「Additional Options (…) → MCP Servers」中重新加载。使用已安装的 App 时，`command` 填写 `/Applications/Lumina.app/Contents/MacOS/lumina-server`。
   - 不需要拿源码仓库安装。已安装的 Lumina.app 会内置 MCP 安装器，先在 Finder 挂载 NAS，再让 Codex 或 Antigravity 执行 `bash /Applications/Lumina.app/Contents/Resources/install-mcp.sh`。安装器需要 Python 3.11 及以上，较早版本需要 tomli。安装前会验证两份配置并保留仅当前用户可读写的首次备份。脚本会在已挂载卷的根目录及其下一级目录中查找同时包含 `assets/` 和 `.lumina/` 的素材库。找到唯一的库后，脚本会写入两个客户端的配置，并为本机创建独立缓存。存在多个库或目录更深时，请指定完整路径，例如 `bash /Applications/Lumina.app/Contents/Resources/install-mcp.sh --library "<已挂载的素材库目录>"`。
4. **加载 Chrome 插件**：打开 `chrome://extensions`，开启「开发者模式」，点击「加载已解压的扩展程序」，选择本仓库中的 `browser-extension` 目录，使用打包后的 App 时，在「设置 → 采集器 → 更多连接方式」授权同版本的源码目录后配对。独立调试服务可在「手动连接其他服务」填写 `make print-token` 输出的 Token 验证。
5. **运行 macOS App**（需 Xcode 26+）：
   ```bash
   make run
   ```
   打开后点击侧栏左下角的「Lumina」，在「素材库」中选择目录即可。端口和本机凭据由 App 自动管理。

## Agent 检索与整理（0.2.12 起）

升级后重新加载 Lumina MCP，或重启 Codex 和 Antigravity。原来的启动命令和素材库配置可沿用。macOS 上，MCP 优先通过同用户、本机同一可执行文件的专用连接，复用相同目录和连接模式的后台服务。无需给 Agent 填写采集器的凭据。没有运行后台服务时，MCP 在首次工具调用时直接打开素材库。有本机缓存目录时，独立索引按库隔离，根据变更日志续读。首次连接、旧库缺日志或缓存失配时会重新扫描。若系统拒绝访问，请打开 Lumina 并确认同一 NAS 已连接，检查「系统设置 → 隐私与安全性 → 文件与文件夹 → Lumina → 网络宗卷」。

| 想做什么 | 调用方式 |
| --- | --- |
| 找素材 | `search_assets` 默认返回 10 条摘要，每项最多 4 个标签和 60 字描述，视频附已知尺寸、时长。用 `detail: "id"` 仅取编号。 |
| 阅读指定内容 | `get_asset` 接受单个 ID 或最多 500 行链接。可用 `fields: ["ai_caption","tags"]` 精确选字段，始终保留 ID。搜索也支持选字段。需要完整元数据时用 `detail: "full"`，其中可能包含来源和外部路径。 |
| 取文件、缩略图或视频预览图 | 给 `get_asset` 加 `media`，取值为 `original`、`thumbnail`、`sprite` 或 `all`。返回路径，缺少预览时按需生成，每页最多处理 10 项预览。工具不会把媒体内容编码进文本。 |
| 查看标签和分类 | `list_tags` 按频次降序，`list_folders` 含空分类，均支持 `query`，每页默认 20 项。查看库路径时使用 `library_info` 的 `include_paths: true`。 |
| 批量整理 | `propose_changes` 只生成提案。用 `list_pending_proposals` 加 `proposal_id` 和 `detail: "full"` 分页查看修改项。批准后用 `apply_changes` 整批写入。可用回执中 `undo_record.batch_id` 调用 `undo_changes` 撤销本会话最近一批。提案和撤销记录仅保留在各自会话中。 |

列表可设 `limit`（1–500）和 `offset`。当 `has_more` 为真，保持其他参数不变，将 `next_offset` 作为下一页的 `offset`。默认每页按 12 KiB 紧凑 JSON 文本控制返回量，`max_bytes` 可设为 1024–131072，以 UTF-8 字节计。单条过长时缩减字段或提高预算。直接修改磁盘上的元数据可能不会更新变更日志，此时可用 `rebuild_index` 重新扫描。

## 下载和安装发布包

GitHub 仓库的 **[Releases](https://github.com/gnisss/lumina/releases/latest)** 页面提供可直接下载的 macOS 安装包和浏览器插件压缩包。源码仓库中的 `dist/` 只用于本地构建，不会把构建产物混入源码提交。

### 安装 macOS App

1. 在 Releases 下载目标版本的 `Lumina-<版本号>-arm64.dmg` 安装包。本地构建产物位于 `dist/`。
2. 双击打开 DMG，将 `Lumina.app` 拖到「应用程序」文件夹。
3. 从「应用程序」启动 Lumina。首次启动如果 macOS 提示无法验证开发者，请在 Finder 中右键 `Lumina.app`，选择「打开」，再确认打开。
4. 点击侧栏左下角的「Lumina」，在「素材库」中选择「本机」「NAS · SMB」或「远程服务」。顶部显示当前生效的库。选择本机或 NAS 时无需填写端口或凭据。

当前发布包面向 Apple Silicon（arm64）。该包未使用 Apple Developer ID 签名和公证，因此首次启动可能需要手动选择「打开」。

### 在 Lumina 内更新

从 0.2.5 起，Lumina 直接检查公开的 GitHub Releases，无需 GitHub 账号、令牌或 GitHub CLI。旧版保存的 GitHub 令牌不会被读取，可在「软件更新」中手动移除本机副本。软件更新独立于素材库和采集器连接。

1. 使用 0.2.4 或更早版本且未配置 GitHub 访问时，请先从 [Releases](https://github.com/gnisss/lumina/releases/latest) 手动安装一次 0.2.5 或更高版本。已配置访问的 0.2.1–0.2.4 可在 App 内直接更新。
2. Lumina 在启动时及运行期间每 15 分钟检查一次正式版，忽略普通提交、草稿、预发布版本和旧版本。点击主窗口提醒中的「更新并重启」，也可以通过应用菜单「检查更新…」查看更新说明、手动检查或关闭自动检查。更新前请完成导入、迁移、识别及后台视频采集。
3. Lumina 下载并验证 DMG 和发布签名，替换当前 App，重启由该 App 托管的本机服务并重新打开窗口。安装目录需可写。从已安装的 0.2.6 向后升级时，更新助手还会核对本机服务版本和库目录。启动验证失败会尝试回滚，无法安全退出新版时会保留旧版并显示恢复位置。远程库离线不会阻止客户端更新。通过「采集器」设置关联的本机插件目录随 App 更新，其他设备上的服务需独立更新。

#### 开发与发布前的隐私检查

新克隆的开发目录请运行 `make privacy-hooks`，并为此仓库设置自己的 GitHub 隐私邮箱。提交时检查暂存快照、作者和提交说明，推送时检查待推送的提交历史和根提交。可将本机禁止公开的字符串逐行写入 Git 公共目录下的 `info/lumina-private`，此文件不入库。运行 `make privacy-check` 可主动检查。

打包脚本会检查 DMG 和插件 ZIP。发布预检使用内置公钥验签，并逐文件比对插件 ZIP 和当前源码。发布请使用 `make release-draft`，它会在上传前检查源码历史、更新清单及四个附件，并核对草稿中的附件摘要。检查在本机执行。其他克隆需要单独启用钩子，网页直接上传不会执行本地检查。规则扫描无法识别所有敏感内容。

#### 发布可自动安装的版本

在发布 Mac 上同步调整 `Cargo.toml` 和 `scripts/package-app.sh` 中的版本号并递增构建号，执行 `make package`。发布机有对应的本地 Ed25519 私钥时，会额外生成 `.dmg.sig`。签名覆盖 DMG 的 SHA-256 摘要。私钥应单独安全备份，永远不要放入仓库、App 或共享素材库。普通开发机无需私钥即可构建手动安装包。

打包时可设置 `LUMINA_RELEASE_NOTES_FILE` 指向发布说明文本。签名成功后会同时生成公开更新清单。推送当前提交和对应的 `v主版本.次版本.修订号` 标签，运行 `make release-draft`，核对成功后再将草稿发布为最新正式版。缺失或无效的签名会阻止自动安装。私钥须与已安装客户端中的 `macos/Resources/UpdatePublicKey.txt` 配对。独立分支首次建立自己的签名体系时可执行 `swift scripts/sign-update.swift --init` 并将输出的公钥写入该文件。已有客户端不会自动信任新密钥。

### 安装和更新浏览器采集器

**首次安装**只需下载 Mac App。打开 Lumina 的「设置 → 采集器 → 显示内置采集器」，Finder 会选中本机的 Lumina Collector 文件夹。打开 Dia 或 Chrome 的扩展管理页（Chrome 可输入 `chrome://extensions`），开启并保持「开发者模式」，拖入选中的文件夹，或用「加载已解压的扩展程序」选择它。不要移动或删除这个文件夹。

**连接素材库**时，打开 Lumina，在浏览器弹窗「连接设置」中点「与 Lumina 配对」。采集器会跟随 App 切库，每个库分别记住默认分类。如果在采集中切换库，请重新打开弹窗核对目标。已配对但暂时无法获取目标时，采集暂停。升级前已连接到同一地址且凭据匹配的插件会自动配对。

**固定连接**可在「手动连接其他服务」中填写地址和凭据，也可粘贴 App「设置 → 采集器 → 更多连接方式 → 复制手动连接」得到的内容。只有验证成功后才改用固定连接。此模式不会跟随 App 切库，点「与 Lumina 配对」可以恢复跟随。

**已经从 ZIP 安装**的用户只需在「设置 → 采集器 → 更新已有插件」选择浏览器原来加载的本机目录一次。确认更新后，旧版若无更新按钮，请到扩展管理页对 Lumina 点一次「重新加载」。保留原目录，不用卸载或重复装。此操作会把自动同步目标切换到刚选的目录。首次替换会在同级隐藏目录保留一份原插件副本。

**日常更新**只更新 Lumina。App 启动后会将内置新版同步到关联目录。等采集完成，在浏览器弹窗点「更新采集器」，再刷新原来打开的网页。若浏览器已加载新版，按钮不会出现。可在 App 中「立即同步」重试或「停止同步」保留现有文件。源码开发者仍可直接加载仓库的 browser-extension，修改后在浏览器重新加载，App 不会覆盖源码。自动配对只允许与内置采集器内容一致的目录。

分类和自动标签开关会即时保存，采集器只使用已有分类。整页采集时请保持弹窗打开。「停止」会让已提交的素材完成处理，可单独重试明确失败的项目。标为「待核对」的项目请先到 App 中确认，避免重复提交。

### 从链接采集（App 0.2.11、采集器 0.2.10 起）

- **App** 先在侧栏选好文件夹，再点顶部「＋」旁的链接图标，或按 ⌘L。粘贴单条作品链接、完整分享文案、图片或视频直链，点「采集」。不选文件夹时可在「全部素材」中查看。面板内可开启采集后自动打标签，初始关闭。任务结束后会显示新增、重复和失败数量，失败时可重新打开面板修改原文。
- **浏览器** 在「分享链接或文案」中粘贴同样的内容，也可在单条作品页点「采集当前页」。帖子解析优先使用已打开的原页，必要时会临时打开后台标签页。普通网页仍使用原有的高清素材扫描。读取图集和保存网页素材期间请保持插件弹窗打开。
- **平台** 识别抖音、小红书、快手、微博、B 站、TikTok、Instagram、X / Twitter、Reddit、YouTube、Facebook 的单条作品链接。网页提供可用媒体时，按附件分别保存图片、视频和 Live 图的动态视频，优先高清版本。X 的 `/photo/N` 和 `/video/N` 只取指定附件。快手使用原页解析。短链接展开失败时，可粘贴浏览器地址栏中的完整作品链接。
- **App 与浏览器配合** 从 App 0.2.12 和采集器 0.2.11 起，在采集器弹窗点「更新采集器」或在扩展管理页重新加载，确认已与 Lumina 配对并跟随 App。浏览器运行时，App 能通过已配对的采集器读取对应作品页、下载附件并保存到 App 当前选定的分类。需要登录时先在该浏览器里打开作品。只传递请求所需的链接、附件地址和采集选项，不导出浏览器 Cookie。未配对或浏览器未运行时，App 使用独立的临时网页会话。若提交后未收到确认，请先检查素材库。
- **限制**地区、页面加载情况、公开画质和平台访问限制都会影响可获取的内容。图库中相同文件会跳过。直接采集的单个网页文件上限为 100 MiB。
- **后台视频** 支持的单视频任务由当前 Lumina 服务下载并按需合并音视频轨，单条上限 2 GiB，最多同时处理两条，下载阶段最长 30 分钟。提交后可关闭插件弹窗，再次打开可查看最近一次视频任务的进度。请保持服务运行。

服务提供需要 Token 的 `POST /api/v1/videos` 和 `GET /api/v1/videos/{id}`。任务进度仅存在服务内存中，重启后不恢复。使用远程服务时，请将服务端和客户端同步更新。

Apple Silicon 发行包内置 yt-dlp、FFmpeg、FFprobe 和 Deno。首次执行 `make package` 时，`scripts/bundle-video-tools.sh` 下载指定版本并校验 SHA-256，缓存位于 `.build/video-tools/`。工具与许可说明位于 App 的 `Contents/Resources/video-tools/`。直接运行源码时可使用 Homebrew 安装的工具，或用 `LUMINA_FFMPEG_DIR` 指定工具目录。

## 浏览和整理

- 单击卡片，在素材旁查看详情。按 Esc 或点击浮窗外即可收起详情，点击其他卡片可直接切换素材。双击卡片进入审片，使用底部缩略图条或左右方向键切换，点击右上角的 ⓘ 可收起或展开详情。
- 点击详情中的心形按钮收藏或取消收藏。「我的收藏」随素材库保存，独立于评分、分类和标签。共享同一素材库的电脑建议都升级到 0.2.9 或更高版本，避免旧版编辑时丢失收藏状态。
- 点击右上角的四格按钮调整缩略图大小。浏览和审片可分别切换深浅外观，右键点击太阳或月亮按钮可恢复跟随系统。
- 在网格上方搜索，或按 ⌘F 定位搜索框，回车预览第一项。「清空筛选」保留当前侧边栏位置。单击网格后可用方向键移动，按住 Shift 扩选，空格或回车预览，Esc 退出预览。视频预览时空格播放或暂停。
- 右键单个素材或选中的任一素材，选择「复制素材」，即可在 Finder 等支持文件粘贴的应用中粘贴原件。远程原件先下载到此 Mac 的缓存，文件就绪后再更新剪贴板。
- 选择「复制素材链接」，每项得到一行 `lumina://asset/<ID>`。链接不带路径或访问凭据。在安装了 Lumina 的 Mac 上打开，可定位到当前库的对应素材。将链接粘贴给连接同一素材库的 Agent，MCP 的 `get_asset` 支持直接将单条或多行链接传给 `asset_id`，每次最多 500 项。旧版 MCP 可逐项传入链接末尾的 ID。
- 按住 ⌘ 点选多项，或按住 Shift 连选。点击 ⓘ 查看共同分类、文件大小和外部引用。单选时「迁移到素材库」位于详情浮窗底部，多选时位于网格下方。按 ⌘S 保存当前备注。未保存的草稿在切换素材时保留，切换库或退出时清除。若已同步到另一份备注，保存前会提示核对。
- 任务进度和操作结果以浮窗显示。点击搜索框旁的任务图标或按 ⌘J 打开「任务与操作」，可查看当前库本次会话最近 20 条操作记录、展开失败原因或重试未完成的 Agent 建议。

## 导入、迁移与刷新

- 选中分类后拖入 Finder 文件，或将文件直接拖到侧栏的分类上，会保存原位置的引用。使用「导入素材」或连接远程服务时会复制文件。批量导入可在当前项完成后停止，已保存的项目会保留。重复素材保留原分类，提示被筛选隐藏时可点击「查看素材」。
- 外部引用未迁移前，另一台 Mac 可能看不到原件。请在来源 Mac 选中一项或多项并点击「迁移到素材库」。新版会核对文件内容和入库回执，确认来源设备、原件身份及内容后再将原件移到废纸篓。旧记录缺少来源标识时会保留原件。两端建议同步升级。
- 浏览器和其他客户端的变更约每两秒检查一次。新版服务优先返回变动项，日志中断、服务重启或变更过多时重新获取完整列表。点击刷新或按 ⌘R 可手动刷新。若索引异常，右键刷新按钮选择「重新扫描并重建索引」，仅适用于本机托管的库。

## 连接 NAS 和远程素材库

- 点击侧栏左下角的「Lumina」，在「素材库」中选择「NAS · SMB」。已在 Finder 挂载的共享可直接「选择目录」。尚未挂载时输入 `smb://nas.local/共享名`，点击「连接 NAS」，由 macOS 完成登录，然后选目录。
- 「验证连接」在所选目录创建独立的临时文件夹，检查读写、文件锁、重命名和删除，完成后清理。「使用此素材库」会启动本机服务并打开该目录。共享需处于挂载状态，掉线后请重新挂载再连接。可以保存多组连接，切回「本机」可用原本的库。移除连接不会删除共享上的素材。
- NAS 使用 Lumina 的目录结构，已有 Lumina 库直接读取，普通共享中的散图需手动导入，切换不会迁移旧库。索引和缩略图在本机缓存目录，Token 和模型配置在本机应用支持目录按连接隔离。新 NAS 连接自动生成独立的本机服务凭据，旧连接沿用已有配置。切换到 NAS 后原本机目录保留，当前素材读写使用所选 NAS 目录。「高级设置」可调整本机端口、缓存及后台服务。建议同一时间由一台 Mac 托管同一个 SMB 库。
- 「远程服务」供已有 Lumina HTTP 服务使用。可填 `http://nas.local:41590` 或 `https://nas.example.com/lumina` 等最终地址和该库的 Token。支持代理前缀，可带末尾 `/api/v1`。验证会读取服务信息、分类和一小页素材，不覆盖当前连接。远程导入需服务端支持 `POST /api/v1/upload`。本机服务默认只监听回环地址，已配对采集器会跟随 App 连接远程服务。
- 「Agent 模型」的「验证连接」只检查模型列表接口及所填模型是否在列表中，不发起推理。
- 工具栏「排序和筛选」可选名称、添加时间、修改时间、评分、文件大小及升降序。默认按添加时间降序，自动记住上次选择。

## Agent 建议

手动使用「Agent 建议」或在浏览器开启「Agent 自动打标签」时，Lumina 会将**完整视频原件（含原有音轨）**发送给当前配置的模型。Lumina 不为识别抽帧，也不会在识别失败时改发封面。图片仍发送预览图。只想保存素材时，可在采集器中关闭自动打标签。

新的视频描述通常用三到五句中文，交代主体、背景、光线和色调，按时间顺序描述关键动作、互动和结尾变化。场景较静时会侧重空间、材质和光影。已有描述和分类会保留。

OpenAI 兼容接口需要支持 `video_url` 和内嵌视频数据。Gemini 使用 `inlineData`，直连 Google 时较大的视频先通过 Files API 上传，识别结束后请求删除临时文件。具体格式、大小、时长及视频内部处理方式取决于所选模型和服务。读取或识别失败时不写入标签或描述。使用远程 Lumina 服务时，需同时更新服务端。

单选时在详情浮窗的「标签」旁点击「Agent 建议」，也可右键点击素材。多选时使用网格下方的操作栏，也可右键点击已选素材。右键未选中的素材只处理该项。最多同时识别两项，每项完成后立即写回。如分析过程中标签、描述或分类被其他操作修改，则跳过该素材。连续写入的同一批次可用 `⌘⌥Z` 一次撤销，如中途穿插了手动编辑，则按实际写入顺序分步撤销。

从 0.2.13 起，图片识别遇到临时网络中断会自动重试。模型短时限流时，整批暂停发送新请求，倒计时结束后降低请求频率。额度用尽、等待过长或持续限流时，未完成项会留待手动重试。完整视频不会自动重发。点击「停止」后，已提交的请求会继续完成。

在结果浮窗或「任务与操作」（⌘J）中点击「重试失败项」，无需重新多选。已成功和无需修改的素材会跳过。待重试清单只保存素材 ID，按素材库分开存放在当前 Mac，重启后可手动继续。使用独立的远程 Lumina 服务时，请将服务端一并更新至 0.2.13 或更高版本。
