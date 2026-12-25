mod http_api;
mod mcp;

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};

use anyhow::{Context, Result, bail};
use lumina_agent::tagger::AgentConfig;
use lumina_core::LuminaLibrary;
use lumina_core::storage::LibraryStorage;

const DEFAULT_PORT: u16 = 41590;
const TOKEN_FILE: &str = ".lumina/api_token";

const USAGE: &str = "\
lumina-server — Lumina 本地素材库服务

用法:
  lumina-server [--http | --mcp] [--library <dir>] [--cache-dir <dir>] [--port <port>] [--token <token>]

选项:
  --http             启动本机 HTTP API（默认），供 Chrome 插件与脚本调用
  --mcp              以 MCP stdio 模式运行，供 Codex / Antigravity / Cursor / Claude Desktop 调用
  --library <dir>    素材库目录（默认 $LUMINA_LIBRARY 或 ./library）
  --cache-dir <dir>  缓存与索引目录（缩略图/雪碧图/SQLite，默认 $LUMINA_CACHE_DIR 或 <library>/.lumina）
  --nas-settings-root <dir>  使用已挂载的 SMB 素材库，凭据放在本机指定目录，须另设本机缓存
  --port <port>      HTTP 端口（默认 41590）
  --token <token>    HTTP Bearer Token（默认 $LUMINA_API_TOKEN，否则读取/生成 <library>/.lumina/api_token）
  --print-token      打印当前素材库的 API Token 后退出
  -h, --help         显示帮助

环境变量:
  LUMINA_VLM_ENDPOINT / LUMINA_VLM_MODEL / LUMINA_VLM_API_KEY   自动打标所用的视觉模型
  LUMINA_VLM_PROTOCOL                                          openai（OpenAI 兼容）或 gemini（Gemini 原生）
  LUMINA_FFMPEG_DIR                                             ffmpeg / ffprobe 所在目录
";

#[derive(PartialEq)]
enum Mode {
    Http,
    Mcp,
    PrintToken,
}

/// Locks the shared library, recovering from a poisoned mutex instead of panicking:
/// a panic in one request must not take down every later request.
pub fn lock(lib: &Mutex<LuminaLibrary>) -> MutexGuard<'_, LuminaLibrary> {
    lib.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[tokio::main]
async fn main() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let mut mode = Mode::Http;
    let mut library_path = std::env::var("LUMINA_LIBRARY")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from("./library"));
    let mut cache_dir: Option<PathBuf> = std::env::var("LUMINA_CACHE_DIR")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from);
    let mut nas_settings: Option<PathBuf> = None;
    let mut port = DEFAULT_PORT;
    let mut token: Option<String> = std::env::var("LUMINA_API_TOKEN")
        .ok()
        .filter(|t| !t.trim().is_empty());

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--mcp" => mode = Mode::Mcp,
            "--http" => mode = Mode::Http,
            "--print-token" => mode = Mode::PrintToken,
            "--library" => {
                library_path = PathBuf::from(args.next().context("--library 需要一个目录参数")?)
            }
            "--cache-dir" => {
                let raw = args.next().context("--cache-dir 需要一个目录参数")?;
                if !raw.trim().is_empty() {
                    cache_dir = Some(PathBuf::from(raw));
                }
            }
            "--nas-settings-root" => {
                nas_settings = Some(PathBuf::from(args.next().context("缺少 NAS 本机设置目录")?));
            }
            "--port" => {
                let raw = args.next().context("--port 需要一个端口参数")?;
                port = raw.parse().with_context(|| format!("无效端口: {raw}"))?;
            }
            "--token" => token = Some(args.next().context("--token 需要一个参数")?),
            "-h" | "--help" => {
                print!("{USAGE}");
                return Ok(());
            }
            other => {
                eprint!("{USAGE}");
                bail!("未知参数: {other}");
            }
        }
    }

    if nas_settings.is_some() {
        if cache_dir.is_none() {
            bail!("NAS 素材库需要单独的本机缓存");
        }
        require_share(&library_path)?;
    }
    let settings = nas_settings.as_ref().unwrap_or(&library_path);
    if mode == Mode::PrintToken {
        println!("{}", resolve_token(token, settings)?);
        return Ok(());
    }
    let library_path = std::path::absolute(&library_path)?;
    let lib = match cache_dir {
        Some(cache) => LuminaLibrary::open_with_cache(&library_path, std::path::absolute(&cache)?)
            .with_context(|| {
                format!(
                    "无法打开素材库 {} (缓存 {})",
                    library_path.display(),
                    cache.display()
                )
            })?,
        None => LuminaLibrary::open(&library_path)
            .with_context(|| format!("无法打开素材库 {}", library_path.display()))?,
    };
    let storage = lib.storage.clone();

    match mode {
        Mode::PrintToken => unreachable!(),
        Mode::Mcp => {
            eprintln!("lumina-mcp: library {}", storage.root().display());
            let lib = Arc::new(Mutex::new(lib));
            // The MCP loop is blocking stdio; keep it off the async worker threads.
            tokio::task::spawn_blocking(move || mcp::run_mcp_stdio(lib)).await??;
        }
        Mode::Http => {
            let token = resolve_token(token, settings)?;
            let agent_cfg_path = settings.join(".lumina/agent_config.json");
            let agent_config = AgentConfig::load_from_file_or_env(&agent_cfg_path);
            let state = http_api::AppState::new(
                Arc::new(Mutex::new(lib)),
                storage,
                token,
                agent_config,
                agent_cfg_path,
            )?;
            http_api::run_http_server(state, port).await?;
        }
    }
    Ok(())
}

/// Token precedence: `--token` > `$LUMINA_API_TOKEN` > `<library>/.lumina/api_token`
/// (generated with 160 random bits on first run, mode 0600). No well-known default
/// token is ever used, so other local processes or web pages cannot guess it.
fn resolve_token(explicit: Option<String>, library_root: &Path) -> Result<String> {
    if let Some(t) = explicit {
        if t.trim().is_empty() {
            bail!("API Token 不能为空");
        }
        return Ok(t.trim().to_string());
    }
    let path = library_root.join(TOKEN_FILE);
    let _writer = LibraryStorage::lock_root(library_root)?;
    if path.try_exists()? {
        let existing = std::fs::read_to_string(&path)?;
        let existing = existing.trim();
        if !existing.is_empty() {
            return Ok(existing.to_string());
        }
    }
    let generated = format!(
        "lmn_{:020x}{:020x}",
        ulid::Ulid::new().random(),
        ulid::Ulid::new().random()
    );
    lumina_core::storage::atomic_write(&path, generated.as_bytes(), true)?;
    eprintln!("lumina: 已生成新的 API Token 并保存到 {}", path.display());
    Ok(generated)
}

fn require_share(path: &Path) -> Result<()> {
    if !path.is_dir() {
        bail!("NAS 目录未挂载，请先在 Finder 连接共享");
    }
    #[cfg(target_os = "macos")]
    {
        use std::ffi::{CStr, CString};
        use std::os::unix::ffi::OsStrExt;
        let path = CString::new(path.as_os_str().as_bytes())?;
        let mut info = std::mem::MaybeUninit::<libc::statfs>::uninit();
        // statfs fills the structure on success, including the NUL-terminated filesystem name.
        if unsafe { libc::statfs(path.as_ptr(), info.as_mut_ptr()) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        let info = unsafe { info.assume_init() };
        if unsafe { CStr::from_ptr(info.f_fstypename.as_ptr()) }.to_bytes() != b"smbfs" {
            bail!("所选目录不在已挂载的 SMB 共享上");
        }
    }
    Ok(())
}
