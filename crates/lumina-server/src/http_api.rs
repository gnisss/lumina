use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use axum::body::Body;
use axum::extract::{DefaultBodyLimit, Path, Query, State};
use axum::http::header::{self, CONTENT_TYPE};
use axum::http::{HeaderMap, HeaderValue, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use lumina_agent::tagger::{
    AgentConfig, TagContext, TagMode, VlmProtocol, fetch_available_models, propose_tags_for_asset,
};
use lumina_core::LuminaLibrary;
use lumina_core::models::{AssetMetadata, AssetPatch, ChangeProposal, MediaKind, SearchFilter};
use lumina_core::storage::{LibraryStorage, PendingImport, validate_asset_id};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tower_http::cors::{AllowOrigin, CorsLayer};
use ulid::Ulid;

use crate::lock;

mod video_jobs;

/// Maximum downloaded asset size from a single web clip (100 MiB).
const MAX_DOWNLOAD_BYTES: usize = 100 * 1024 * 1024;
/// Maximum JSON request body size (2 MiB).
const MAX_JSON_BODY_BYTES: usize = 2 * 1024 * 1024;
/// Maximum HTTP redirect hops allowed when fetching a clipped media URL.
const MAX_REDIRECTS: usize = 5;
const X_GRAPHQL_URL: &str = "https://api.x.com/graphql/4Siu98E55GquhG52zHdY5w/TweetDetail";
const X_GRAPHQL_FALLBACK_URL: &str =
    "https://api.twitter.com/graphql/4Siu98E55GquhG52zHdY5w/TweetDetail";
const X_TWEET_FEATURES: &str = r#"{"rweb_video_screen_enabled":false,"payments_enabled":false,"rweb_xchat_enabled":false,"profile_label_improvements_pcf_label_in_post_enabled":true,"rweb_tipjar_consumption_enabled":true,"verified_phone_label_enabled":false,"creator_subscriptions_tweet_preview_api_enabled":true,"responsive_web_graphql_timeline_navigation_enabled":true,"responsive_web_graphql_skip_user_profile_image_extensions_enabled":false,"premium_content_api_read_enabled":false,"communities_web_enable_tweet_community_results_fetch":true,"c9s_tweet_anatomy_moderator_badge_enabled":true,"responsive_web_grok_analyze_button_fetch_trends_enabled":false,"responsive_web_jetfuel_frame":true,"responsive_web_grok_share_attachment_enabled":true,"articles_preview_enabled":true,"responsive_web_edit_tweet_api_enabled":true,"graphql_is_translatable_rweb_tweet_is_translatable_enabled":true,"view_counts_everywhere_api_enabled":true,"longform_notetweets_consumption_enabled":true,"responsive_web_twitter_article_tweet_consumption_enabled":true,"responsive_web_grok_image_annotation_enabled":true,"responsive_web_grok_imagine_annotation_enabled":true,"responsive_web_community_notes_enabled":false}"#;
const X_FIELD_TOGGLES: &str = r#"{"withArticleRichContentState":true,"withArticlePlainText":false,"withGrokAnalyze":false,"withDisallowedReplyControls":false}"#;

#[derive(Clone)]
pub struct AppState {
    pub lib: Arc<Mutex<LuminaLibrary>>,
    pub storage: LibraryStorage,
    pub token: String,
    x_bearer_token: Option<String>,
    pub agent_config: Arc<RwLock<AgentConfig>>,
    pub agent_config_path: PathBuf,
    /// Shared HTTP client (reuses TLS sessions and connection pools).
    pub http_client: reqwest::Client,
    videos: video_jobs::Jobs,
    tagging_slots: Arc<tokio::sync::Semaphore>,
}

impl AppState {
    pub fn new(
        lib: Arc<Mutex<LuminaLibrary>>,
        storage: LibraryStorage,
        token: String,
        agent_config: AgentConfig,
        agent_config_path: PathBuf,
    ) -> Result<Self> {
        let http_client = build_safe_http_client()?;
        let x_bearer_token = std::env::var("LUMINA_X_BEARER_TOKEN")
            .ok()
            .or_else(|| std::fs::read_to_string(storage.root().join(".lumina/x_bearer_token")).ok())
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());
        Ok(Self {
            lib,
            storage,
            token,
            x_bearer_token,
            agent_config: Arc::new(RwLock::new(agent_config)),
            agent_config_path,
            http_client,
            videos: Default::default(),
            tagging_slots: Arc::new(tokio::sync::Semaphore::new(2)),
        })
    }

    pub fn current_agent_config(&self) -> AgentConfig {
        self.agent_config
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }
}

fn build_safe_http_client() -> Result<reqwest::Client> {
    Ok(reqwest::Client::builder()
        .user_agent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36")
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(60))
        // Redirects are followed manually in download_media_candidate so every
        // hop can be checked after DNS resolution. Reqwest's redirect callback
        // cannot perform an async DNS check.
        .redirect(reqwest::redirect::Policy::none())
        .build()?)
}

#[derive(Debug, Deserialize)]
pub struct SearchParams {
    pub q: Option<String>,
    pub folder: Option<String>,
    pub tag: Option<String>,
    pub kind: Option<String>,
    pub min_rating: Option<u8>,
    pub hex_color: Option<String>,
    pub min_color_ratio: Option<f32>,
    pub untagged: Option<bool>,
    pub limit: Option<usize>,
    pub offset: Option<usize>,
}

#[derive(Debug, Deserialize)]
pub struct IngestRequest {
    pub media_url: String,
    /// Optional ordered candidate URLs (highest resolution first). The server tries
    /// `[media_url, ...candidate_urls]` and persists the first valid high-res media.
    pub candidate_urls: Option<Vec<String>>,
    pub source_url: Option<String>,
    pub page_url: Option<String>,
    pub page_title: Option<String>,
    pub notes: Option<String>,
    pub folder: Option<String>,
    pub tags: Option<Vec<String>>,
    pub site: Option<String>,
    pub auto_tag: Option<bool>,
}

#[derive(Debug, Serialize)]
pub struct IngestResponse {
    pub id: String,
    pub filename: String,
    pub status: String,
    pub auto_tagging: bool,
    pub width: u32,
    pub height: u32,
    pub resolved_media_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duplicate_of: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct LocalImportRequest {
    pub path: String,
    pub folder: Option<String>,
    pub tags: Option<Vec<String>>,
    pub notes: Option<String>,
    pub auto_tag: Option<bool>,
    #[serde(default)]
    pub preserve_original: bool,
    pub external_owner: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct FolderRequest {
    pub name: String,
}

#[derive(Debug, Deserialize)]
pub struct RenameFolderRequest {
    pub old_name: String,
    pub new_name: String,
}

#[derive(Debug, Deserialize)]
pub struct AgentConfigUpdateRequest {
    pub endpoint: String,
    pub model: String,
    pub protocol: Option<VlmProtocol>,
    pub api_key: Option<String>,
    pub clear_api_key: Option<bool>,
    pub timeout_secs: Option<u64>,
}

#[derive(Debug, Deserialize, Default)]
#[serde(default)]
pub struct AgentModelsRequest {
    pub endpoint: Option<String>,
    pub protocol: Option<VlmProtocol>,
    pub api_key: Option<String>,
    pub clear_api_key: Option<bool>,
}

pub async fn run_http_server(state: AppState, port: u16, _nas: bool) -> Result<()> {
    // Only allow browser extension origins and localhost callers rather than `*`.
    let cors = CorsLayer::new()
        .allow_origin(AllowOrigin::predicate(|origin: &HeaderValue, _| {
            let Ok(s) = origin.to_str() else {
                return false;
            };
            if s.starts_with("chrome-extension://") {
                return true;
            }
            reqwest::Url::parse(s).ok().is_some_and(|u| {
                u.scheme() == "http" && matches!(u.host_str(), Some("127.0.0.1" | "localhost"))
            })
        }))
        .allow_methods([
            Method::GET,
            Method::POST,
            Method::PATCH,
            Method::DELETE,
            Method::OPTIONS,
        ])
        .allow_headers([
            header::AUTHORIZATION,
            header::CONTENT_TYPE,
            header::HeaderName::from_static("x-lumina-library"),
        ]);

    #[cfg(target_os = "macos")]
    let bridge_lib = state.lib.clone();
    let app = Router::new()
        .route("/api/v1/health", get(health))
        .route("/api/v1/reindex", post(reindex))
        .route("/api/v1/stats", get(stats))
        .route(
            "/api/v1/agent/config",
            get(get_agent_config).post(update_agent_config),
        )
        .route("/api/v1/agent/models", post(list_agent_models))
        .route("/api/v1/folders", get(list_folders).post(create_folder))
        .route("/api/v1/folders/rename", post(rename_folder))
        .route("/api/v1/folders/delete", post(delete_folder))
        .route("/api/v1/search", get(search))
        .route(
            "/api/v1/assets/{id}",
            get(get_asset).patch(patch_asset).delete(delete_asset),
        )
        .route("/api/v1/assets/{id}/migrate", post(migrate_asset))
        .route("/api/v1/assets/{id}/thumbnail", get(get_thumbnail))
        .route("/api/v1/assets/{id}/file", get(get_file))
        .route("/api/v1/assets/{id}/auto-tag", post(trigger_auto_tag))
        .route("/api/v1/assets/{id}/agent-tag", post(recognize_asset))
        .route("/api/v1/ingest", post(ingest))
        .route("/api/v1/videos", post(video_jobs::start))
        .route("/api/v1/videos/{id}", get(video_jobs::status))
        .route("/api/v1/import", post(import_local))
        .route("/api/v1/upload", post(upload_file))
        .route("/api/v1/undo", post(undo_last))
        .layer(DefaultBodyLimit::max(MAX_JSON_BODY_BYTES))
        .layer(cors)
        .with_state(state);

    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let listener = tokio::net::TcpListener::bind(addr).await?;
    #[cfg(target_os = "macos")]
    {
        let root = lock(&bridge_lib).storage.root().to_path_buf();
        if let Err(err) = crate::mcp::bridge::listen(bridge_lib, &root, _nas) {
            eprintln!("Lumina MCP 本机服务未启用: {err}");
        }
    }
    eprintln!("Lumina local HTTP API listening on http://{addr}");
    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal())
        .await?;
    Ok(())
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sig) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            sig.recv().await;
        } else {
            std::future::pending::<()>().await;
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();
    tokio::select! {
        () = ctrl_c => {}
        () = terminate => {}
    }
    eprintln!("lumina-server: shutting down");
}

/// Constant-time string comparison to avoid timing side-channels on the Bearer token.
fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn check_auth(headers: &HeaderMap, expected: &str) -> Result<(), (StatusCode, String)> {
    if expected.is_empty() {
        return Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            "Server token is not configured".to_string(),
        ));
    }
    let auth = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let Some(provided) = auth.strip_prefix("Bearer ") else {
        return Err((
            StatusCode::UNAUTHORIZED,
            "Invalid or missing Bearer token".to_string(),
        ));
    };
    if constant_time_eq(provided.as_bytes(), expected.as_bytes()) {
        Ok(())
    } else {
        Err((
            StatusCode::UNAUTHORIZED,
            "Invalid or missing Bearer token".to_string(),
        ))
    }
}

// A paired collector may have an unfinished job when the same port starts
// serving another library. Reject stale destinations before touching storage.
fn check_destination(headers: &HeaderMap, state: &AppState) -> Result<(), (StatusCode, String)> {
    if let Some(expected) = headers.get("x-lumina-library") {
        let root = state.storage.root().to_string_lossy();
        let current = format!("{:x}", Sha256::digest(root.as_bytes()));
        if expected.as_bytes() != current.as_bytes() {
            return Err((
                StatusCode::CONFLICT,
                "素材库已切换，请重新打开采集器".into(),
            ));
        }
    }
    Ok(())
}

#[derive(Deserialize)]
struct HealthQuery {
    since: Option<String>,
    signature: Option<String>,
}

async fn health(
    State(state): State<AppState>,
    Query(query): Query<HealthQuery>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    check_destination(&headers, &state)?;
    if !state.storage.assets_root().is_dir() {
        return Err((
            StatusCode::SERVICE_UNAVAILABLE,
            "素材库已断开，请重新挂载共享目录".into(),
        ));
    }
    let mut guard = lock(&state.lib);
    guard.refresh_if_changed().map_err(internal_error)?;
    let total = guard.index.count().map_err(internal_error)?;
    let source = guard.indexed_signature();
    let signature_input = format!(
        "{}:{}:{}:{}:{}:{}",
        source.assets_modified_ns,
        source.assets_size,
        source.changes_modified_ns,
        source.changes_size,
        source.folders_modified_ns,
        source.folders_size
    );
    let library_signature = format!("{:x}", Sha256::digest(signature_input.as_bytes()));
    let revision = guard.revision();
    let mut delta = None;
    if let Some(since) = query.since
        && (since != revision || query.signature.as_ref() != Some(&library_signature))
        && let Some(ids) = guard.changed_ids(&since).map_err(internal_error)?
    {
        let mut items = Vec::new();
        let mut removed = Vec::new();
        for id in ids {
            if let Some(item) = guard.index.indexed_asset(&id).map_err(internal_error)? {
                items.push(item);
            } else {
                removed.push(id);
            }
        }
        delta = Some(
            json!({"items":items,"removed":removed,"folders":facet_list(guard.list_folders().map_err(internal_error)?)}),
        );
    }
    Ok(Json(json!({
        "revision": revision,
        "delta": delta,
        "ok": true,
        "service": "lumina-server",
        "version": env!("CARGO_PKG_VERSION"),
        "total_assets": total,
        "active_video_jobs": state.videos.active_count(),
        "library_signature": library_signature,
        "library_root": state.storage.root(),
        "cache_dir": state.storage.cache_root(),
        "vlm_model": state.current_agent_config().model,
    })))
}

async fn reindex(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    let lib = state.lib.clone();
    let indexed = tokio::task::spawn_blocking(move || {
        let mut guard = lock(&lib);
        guard.rebuild_index().map_err(internal_error)
    })
    .await
    .map_err(internal_error)??;
    Ok(Json(json!({ "indexed": indexed })))
}

fn agent_config_response(cfg: &AgentConfig) -> Value {
    let masked = cfg.masked_api_key();
    json!({
        "endpoint": cfg.endpoint,
        "model": cfg.model,
        "protocol": cfg.protocol,
        "timeout_secs": cfg.timeout_secs,
        "has_api_key": masked.is_some(),
        "api_key_masked": masked.unwrap_or_default(),
        "chat_endpoint": cfg.chat_endpoint(),
        "models_endpoint": cfg.models_endpoint(),
    })
}

fn same_origin(a: &str, b: &str) -> bool {
    let (Ok(ua), Ok(ub)) = (reqwest::Url::parse(a), reqwest::Url::parse(b)) else {
        return false;
    };
    ua.origin() == ub.origin()
}

// Testing a connection and saving it must apply the same credential policy.
fn agent_options(
    existing: &AgentConfig,
    endpoint: &str,
    protocol: Option<VlmProtocol>,
    key: Option<&str>,
    clear: Option<bool>,
) -> (Option<String>, VlmProtocol) {
    let api_key = if clear == Some(true) {
        None
    } else if let Some(key) = key.map(str::trim).filter(|s| !s.is_empty()) {
        Some(key.to_owned())
    } else if same_origin(endpoint, &existing.endpoint) {
        existing.api_key.clone()
    } else {
        None
    };
    let protocol = protocol.unwrap_or_else(|| {
        if endpoint == existing.endpoint {
            existing.protocol
        } else {
            AgentConfig::infer_protocol(endpoint)
        }
    });
    (api_key, protocol)
}

async fn get_agent_config(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    Ok(Json(agent_config_response(&state.current_agent_config())))
}

async fn update_agent_config(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<AgentConfigUpdateRequest>,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    let endpoint = req.endpoint.trim().to_string();
    let parsed = reqwest::Url::parse(&endpoint).map_err(|e| {
        (
            StatusCode::BAD_REQUEST,
            format!("Invalid endpoint URL: {e}"),
        )
    })?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err((
            StatusCode::BAD_REQUEST,
            "Endpoint URL must use http or https".to_string(),
        ));
    }

    if req.model.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, "模型名称不能为空".into()));
    }
    let mut config = state
        .agent_config
        .write()
        .unwrap_or_else(|e| e.into_inner());
    let existing = &*config;
    let (api_key, protocol) = agent_options(
        existing,
        &endpoint,
        req.protocol,
        req.api_key.as_deref(),
        req.clear_api_key,
    );
    let next = AgentConfig {
        endpoint,
        model: req.model.trim().to_string(),
        api_key,
        protocol,
        timeout_secs: req.timeout_secs.unwrap_or(existing.timeout_secs).max(5),
    };
    next.save_to_file(&state.agent_config_path)
        .map_err(internal_error)?;
    *config = next.clone();

    Ok(Json(agent_config_response(&next)))
}

async fn list_agent_models(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<AgentModelsRequest>,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    let existing = state.current_agent_config();
    let endpoint = req
        .endpoint
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| existing.endpoint.clone());

    let (api_key, protocol) = agent_options(
        &existing,
        &endpoint,
        req.protocol,
        req.api_key.as_deref(),
        req.clear_api_key,
    );
    let probe_cfg = AgentConfig {
        endpoint,
        model: existing.model,
        api_key,
        protocol,
        timeout_secs: 20,
    };

    let models = fetch_available_models(&probe_cfg)
        .await
        .map_err(|e| (StatusCode::BAD_GATEWAY, format!("{e:#}")))?;
    Ok(Json(json!({
        "count": models.len(),
        "models": models,
        "protocol": probe_cfg.protocol,
        "models_endpoint": probe_cfg.models_endpoint(),
    })))
}

async fn stats(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    let mut guard = lock(&state.lib);
    guard.refresh_if_changed().map_err(internal_error)?;
    let mut result = folder_response(&guard)?;
    result["total_assets"] = json!(guard.index.count().map_err(internal_error)?);
    result["tags"] = facet_list(guard.index.tag_counts().map_err(internal_error)?);
    result["can_undo"] = json!(guard.can_undo());
    Ok(Json(result))
}

fn facet_list(entries: Vec<(String, usize)>) -> Value {
    Value::Array(
        entries
            .into_iter()
            .map(|(name, count)| json!({ "name": name, "count": count }))
            .collect(),
    )
}

fn folder_response(lib: &LuminaLibrary) -> Result<Value, (StatusCode, String)> {
    Ok(json!({ "folders": facet_list(lib.list_folders().map_err(internal_error)?) }))
}

async fn list_folders(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    check_destination(&headers, &state)?;
    let mut guard = lock(&state.lib);
    guard.refresh_if_changed().map_err(internal_error)?;
    Ok(Json(folder_response(&guard)?))
}

// Older extension builds still expose a "create folder" command.
fn check_folder_write(headers: &HeaderMap, token: &str) -> Result<(), (StatusCode, String)> {
    check_auth(headers, token)?;
    if headers
        .get(header::ORIGIN)
        .is_some_and(|v| v.as_bytes().starts_with(b"chrome-extension://"))
    {
        return Err((StatusCode::FORBIDDEN, "请在 Lumina 中管理分类文件夹".into()));
    }
    Ok(())
}

async fn create_folder(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<FolderRequest>,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_folder_write(&headers, &state.token)?;
    let guard = lock(&state.lib);
    let name = guard.create_folder(&req.name).map_err(bad_request)?;
    let mut result = folder_response(&guard)?;
    result["created"] = json!(name);
    Ok(Json(result))
}

async fn rename_folder(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<RenameFolderRequest>,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_folder_write(&headers, &state.token)?;
    change_folder(state, req.old_name, Some(req.new_name)).await
}

async fn delete_folder(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<FolderRequest>,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_folder_write(&headers, &state.token)?;
    change_folder(state, req.name, None).await
}

async fn change_folder(
    state: AppState,
    old: String,
    new: Option<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    tokio::task::spawn_blocking(move || {
        let mut guard = lock(&state.lib);
        let updated = match new {
            Some(name) => guard.rename_folder(&old, &name),
            None => guard.delete_folder(&old),
        }
        .map_err(bad_request)?;
        let mut result = folder_response(&guard)?;
        result["updated_assets"] = json!(updated);
        Ok(Json(result))
    })
    .await
    .map_err(internal_error)?
}

#[derive(Serialize)]
struct SearchResponse {
    count: usize,
    items: Vec<AssetMetadata>,
}

// Preserve the exact JSON numbers previously produced by json! (including
// color ratios near rounding thresholds) without building a second JSON tree.
struct SearchFormat;

impl serde_json::ser::Formatter for SearchFormat {
    fn write_f32<W: ?Sized + std::io::Write>(
        &mut self,
        writer: &mut W,
        value: f32,
    ) -> std::io::Result<()> {
        self.write_f64(writer, f64::from(value))
    }
}

async fn search(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(params): Query<SearchParams>,
) -> Result<Response, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    let kind = match params
        .kind
        .as_deref()
        .map(str::trim)
        .filter(|k| !k.is_empty())
    {
        None => None,
        Some("image") => Some(MediaKind::Image),
        Some("video") => Some(MediaKind::Video),
        Some("animated_image") => Some(MediaKind::AnimatedImage),
        Some("other") => Some(MediaKind::Other),
        Some(other) => {
            return Err((
                StatusCode::BAD_REQUEST,
                format!("Invalid kind: {other} (expected image, video, animated_image, or other)"),
            ));
        }
    };
    let min_color_ratio = params.min_color_ratio.map(|r| r.clamp(0.0, 1.0));
    let filter = SearchFilter {
        query: params.q,
        folder: params.folder,
        include_tags: params.tag.into_iter().collect(),
        kind,
        min_rating: params.min_rating,
        hex_color: params.hex_color,
        min_color_ratio,
        untagged: params.untagged.unwrap_or(false),
        limit: Some(params.limit.unwrap_or(100).clamp(1, 1000)),
        offset: params.offset,
        ..Default::default()
    };
    let mut guard = lock(&state.lib);
    guard.refresh_if_changed().map_err(internal_error)?;
    let items = guard.search(&filter).map_err(bad_request)?;
    drop(guard);
    let mut bytes = Vec::with_capacity(items.len() * 512);
    SearchResponse {
        count: items.len(),
        items,
    }
    .serialize(&mut serde_json::Serializer::with_formatter(
        &mut bytes,
        SearchFormat,
    ))
    .map_err(internal_error)?;
    Ok(([(CONTENT_TYPE, "application/json")], bytes).into_response())
}

async fn get_asset(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Json<AssetMetadata>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    validate_asset_id(&id).map_err(bad_request)?;
    let guard = lock(&state.lib);
    let meta = guard
        .get(&id)
        .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?;
    Ok(Json(meta))
}

async fn patch_asset(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    Json(mut patch): Json<AssetPatch>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if patch.set_folders.is_some() || patch.add_existing_folder.is_some() {
        check_folder_write(&headers, &state.token)?;
    } else {
        check_auth(&headers, &state.token)?;
    }
    validate_asset_id(&id).map_err(bad_request)?;
    patch.asset_id = id;
    let proposal = ChangeProposal {
        proposal_id: Ulid::new().to_string(),
        source: "http-api".to_string(),
        summary: format!("更新素材 {}", patch.asset_id),
        created_at: chrono::Utc::now(),
        patches: vec![patch],
    };
    let mut guard = lock(&state.lib);
    let record = guard.apply_proposal(&proposal).map_err(bad_request)?;
    let updated = guard
        .get(&proposal.patches[0].asset_id)
        .map_err(internal_error)?;
    Ok(Json(
        json!({ "asset": updated, "undo_batch_id": record.batch_id }),
    ))
}

async fn delete_asset(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    validate_asset_id(&id).map_err(bad_request)?;
    let mut guard = lock(&state.lib);
    if guard.get(&id).is_err() {
        return Err((StatusCode::NOT_FOUND, format!("Asset not found: {id}")));
    }
    guard.delete(&id).map_err(internal_error)?;
    Ok(Json(json!({ "deleted": true, "id": id })))
}

struct StagedFile(PathBuf);
impl Drop for StagedFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

#[derive(Deserialize)]
struct MigrationRequest {
    owner: Option<String>,
}

async fn migrate_asset(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    Query(request): Query<MigrationRequest>,
    body: Body,
) -> Result<Json<Value>, (StatusCode, String)> {
    use futures_util::StreamExt;
    use tokio::io::AsyncWriteExt;
    check_folder_write(&headers, &state.token)?;
    validate_asset_id(&id).map_err(bad_request)?;
    let meta = state.storage.read_metadata(&id).map_err(bad_request)?;
    let conflict = |message: &str| (StatusCode::CONFLICT, message.to_string());
    if meta.external_path.is_none() {
        return Err(conflict("素材已迁入，请刷新"));
    }
    if meta.external_owner.is_some() && meta.external_owner != request.owner {
        return Err(conflict("请在来源设备迁移"));
    }
    let mut stream = body.into_data_stream();
    let first = stream.next().await.transpose().map_err(bad_request)?;
    let lib = state.lib.clone();
    let asset = if let Some(first) = first {
        if request.owner.as_deref().is_none_or(str::is_empty) {
            return Err(conflict("请使用新版客户端在原件所在设备迁移"));
        }
        let stage = StagedFile(
            state
                .storage
                .asset_dir(&id)
                .join(format!(".{}.migration", Ulid::new())),
        );
        let mut file = tokio::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&stage.0)
            .await
            .map_err(internal_error)?;
        let mut total = 0u64;
        let mut chunk = Some(first);
        while let Some(bytes) = chunk {
            total += bytes.len() as u64;
            if total > meta.file_size {
                return Err(conflict("原文件大小已变化，已停止迁移"));
            }
            file.write_all(&bytes).await.map_err(internal_error)?;
            chunk = stream.next().await.transpose().map_err(bad_request)?;
        }
        file.flush().await.map_err(internal_error)?;
        drop(file);
        if total != meta.file_size {
            return Err(conflict("迁移文件不完整"));
        }
        tokio::task::spawn_blocking(move || {
            let verified = lumina_core::VerifiedMigration::read(&stage.0)?;
            lock(&lib).migrate_staged(&id, verified, request.owner.as_deref())
        })
        .await
    } else {
        tokio::task::spawn_blocking(move || lock(&lib).migrate_external(&id)).await
    }
    .map_err(internal_error)?
    .map_err(|e| conflict(&e.to_string()))?;
    Ok(Json(
        json!({"asset":asset,"migrated":true,"verified_hash":asset.content_hash}),
    ))
}

async fn get_thumbnail(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Response, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    validate_asset_id(&id).map_err(bad_request)?;
    let path = ensure_thumbnail(&state, &id).await?;
    serve_local_file(&path, "image/jpeg").await
}

// A library on SMB can be opened on a Mac with a completely empty local cache.
async fn ensure_thumbnail(state: &AppState, id: &str) -> Result<PathBuf, (StatusCode, String)> {
    let path = state.storage.thumbnail_path(id);
    if !state.storage.metadata_path(id).is_file() {
        state.storage.clear_previews(id);
        return Err((StatusCode::NOT_FOUND, "素材不存在".into()));
    }
    if !path.exists() {
        let storage = state.storage.clone();
        let id = id.to_owned();
        tokio::task::spawn_blocking(move || {
            if let Ok(meta) = storage.read_metadata(&id) {
                let Ok(original) = storage.verified_original(&meta) else {
                    return;
                };
                let _ = cache_preview(&storage, &meta, &original, false);
            }
        })
        .await
        .map_err(internal_error)?;
    }
    Ok(path)
}

pub(crate) fn cache_preview(
    storage: &LibraryStorage,
    meta: &AssetMetadata,
    original: &std::path::Path,
    sprite: bool,
) -> Result<PathBuf> {
    let target = if sprite {
        storage.sprite_path(&meta.id)
    } else {
        storage.thumbnail_path(&meta.id)
    };
    if !target.is_file() {
        let temporary = StagedFile(target.with_file_name(format!(".{}.jpg", Ulid::new())));
        if sprite {
            lumina_media::video::generate_scrub_sprite(
                original,
                &temporary.0,
                lumina_media::SPRITE_FRAMES,
                meta.duration_ms,
            )?;
        } else {
            lumina_media::preview(original, meta, &temporary.0)?;
        }
        anyhow::ensure!(storage.metadata_path(&meta.id).is_file(), "素材已移除");
        std::fs::rename(&temporary.0, &target)?;
    }
    Ok(target)
}

async fn get_file(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Response, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    validate_asset_id(&id).map_err(bad_request)?;
    let meta = {
        let guard = lock(&state.lib);
        guard
            .get(&id)
            .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?
    };
    let mime = mime_for_ext(&meta.ext);
    let storage = state.storage.clone();
    let path = tokio::task::spawn_blocking(move || storage.verified_original(&meta))
        .await
        .map_err(internal_error)?
        .map_err(|_| (StatusCode::NOT_FOUND, "请在来源设备核对外部原件".into()))?;
    serve_local_file(&path, mime).await
}

async fn serve_local_file(
    path: &std::path::Path,
    content_type: &str,
) -> Result<Response, (StatusCode, String)> {
    use tokio::io::AsyncReadExt;
    let file = tokio::fs::File::open(path)
        .await
        .map_err(|_| (StatusCode::NOT_FOUND, "File not found".to_string()))?;
    let size = file.metadata().await.map_err(internal_error)?.len();
    let stream = futures_util::stream::try_unfold(file.take(size), |mut reader| async move {
        let mut chunk = Vec::with_capacity(64 * 1024);
        let n = reader.read_buf(&mut chunk).await?;
        Ok::<_, std::io::Error>((n != 0).then_some((chunk, reader)))
    });
    let mut headers = HeaderMap::new();
    headers.insert(header::CONTENT_LENGTH, HeaderValue::from(size));
    headers.insert(
        CONTENT_TYPE,
        HeaderValue::from_str(content_type)
            .unwrap_or(HeaderValue::from_static("application/octet-stream")),
    );
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    // Prevent script execution if a clipped SVG or unexpected file is opened directly.
    headers.insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static("sandbox; default-src 'none'"),
    );
    if content_type == "image/svg+xml" || content_type == "application/octet-stream" {
        headers.insert(
            header::CONTENT_DISPOSITION,
            HeaderValue::from_static("attachment"),
        );
    }
    Ok((headers, Body::from_stream(stream)).into_response())
}

async fn undo_last(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    let mut guard = lock(&state.lib);
    let undone = guard.undo_last().map_err(internal_error)?;
    Ok(Json(json!({ "undone": undone })))
}

async fn trigger_auto_tag(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    let (_, proposal) =
        analyze_asset(&state, &id, TagMode::Suggest, &state.current_agent_config()).await?;
    Ok(Json(json!({ "proposal": proposal })))
}

#[derive(Deserialize)]
struct RecognitionRequest {
    batch_id: String,
}

async fn recognize_asset(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    Json(request): Json<RecognitionRequest>,
) -> Result<Json<Value>, (StatusCode, String)> {
    check_folder_write(&headers, &state.token)?;
    check_destination(&headers, &state)?;
    if request.batch_id.trim().is_empty() || request.batch_id.len() > 64 {
        return Err(bad_request("无效的批次标识"));
    }
    for attempt in 0..3 {
        let (before, proposal) =
            analyze_asset(&state, &id, TagMode::Suggest, &state.current_agent_config()).await?;
        let mut patch = proposal
            .patches
            .first()
            .cloned()
            .ok_or_else(|| bad_request("识别结果为空"))?;
        // Agent 建议只更新标签和描述，永远保留用户现有的分类文件夹。
        patch.set_folders = None;
        patch.add_existing_folder = None;
        let apply_result = {
            let mut lib = lock(&state.lib);
            lib.apply_recognition(&before, &patch, &request.batch_id)
        };
        match apply_result {
            Ok((asset, changed)) => return Ok(Json(json!({ "asset": asset, "changed": changed }))),
            Err(err)
                if before.kind != MediaKind::Video
                    && attempt < 2
                    && err.to_string().contains("识别期间标签、分类或描述已更改") =>
            {
                // Automatic tagging or another client may have completed while the
                // model was thinking. Re-read the asset and apply a fresh proposal.
                tokio::time::sleep(Duration::from_secs((attempt + 1) as u64)).await;
            }
            Err(err) => return Err((StatusCode::CONFLICT, err.to_string())),
        }
    }
    Err((StatusCode::CONFLICT, "识别结果已被其他修改覆盖".to_string()))
}

async fn analyze_asset(
    state: &AppState,
    id: &str,
    mode: TagMode,
    config: &AgentConfig,
) -> Result<(AssetMetadata, ChangeProposal), (StatusCode, String)> {
    validate_asset_id(id).map_err(bad_request)?;
    let _permit = state
        .tagging_slots
        .acquire()
        .await
        .map_err(internal_error)?;
    let (before, context) = {
        let lib = lock(&state.lib);
        let before = lib.get(id).map_err(bad_request)?;
        let context = TagContext::from_asset(&lib, &before, mode).map_err(internal_error)?;
        (before, context)
    };
    let video = before.kind == MediaKind::Video;
    if !video && !ensure_thumbnail(state, id).await?.is_file() {
        return Err((StatusCode::NOT_FOUND, "素材缺少可识别的预览图".to_string()));
    }
    // Do not resubmit an entire video after a timeout or a concurrent edit.
    for attempt in 0..3 {
        match propose_tags_for_asset(config, &before, &state.storage, &context).await {
            Ok(proposal) => return Ok((before, proposal)),
            Err(error) if error.is::<lumina_agent::tagger::RateLimit>() => {
                // The client pauses the entire batch, including items not yet submitted.
                let limit = error
                    .downcast_ref::<lumina_agent::tagger::RateLimit>()
                    .unwrap();
                return Err((StatusCode::TOO_MANY_REQUESTS, json!(limit).to_string()));
            }
            Err(error) if !video && attempt < 2 && retryable_agent_error(&error) => {
                tokio::time::sleep(Duration::from_secs((attempt + 1) as u64 * 2)).await;
            }
            Err(error) => {
                let detail = format!("{error:#}");
                let code = if retryable_agent_error(&error) {
                    StatusCode::SERVICE_UNAVAILABLE
                } else {
                    StatusCode::UNPROCESSABLE_ENTITY
                };
                return Err((code, detail));
            }
        }
    }
    Err((StatusCode::BAD_GATEWAY, "Agent 识别重试失败".into()))
}

fn retryable_agent_error(error: &anyhow::Error) -> bool {
    let lower = format!("{error:#}").to_ascii_lowercase();
    if error.is::<lumina_agent::tagger::RateLimit>() || lower.contains("certificate") {
        return false;
    }
    if let Some(e) = error.downcast_ref::<reqwest::Error>()
        && (e.is_connect() || e.is_timeout() || e.is_body())
    {
        return true;
    }
    lower.contains("http 408")
        || lower.contains("http 409")
        || lower.contains("http 425")
        || (500..=599).any(|code| lower.contains(&format!("http {code}")))
        || lower.contains("timed out")
        || lower.contains("timeout")
        || lower.contains("connection reset")
        || lower.contains("tls handshake eof")
        || lower.contains("temporarily unavailable")
}

fn bad_request(error: impl std::fmt::Display) -> (StatusCode, String) {
    (StatusCode::BAD_REQUEST, error.to_string())
}

fn internal_error(error: impl std::fmt::Display) -> (StatusCode, String) {
    (StatusCode::INTERNAL_SERVER_ERROR, format!("{error:#}"))
}

fn import_folder(folder: Option<String>) -> Result<Option<String>, (StatusCode, String)> {
    folder
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .map(lumina_core::validate_folder_name)
        .transpose()
        .map_err(bad_request)
}

#[derive(Deserialize)]
struct UploadQuery {
    filename: String,
    folder: Option<String>,
    source_url: Option<String>,
    page_url: Option<String>,
    page_title: Option<String>,
    notes: Option<String>,
    site: Option<String>,
    auto_tag: Option<bool>,
    resolved_media_url: Option<String>,
}

// Local paths from a remote client have no meaning on this machine. Stream the bytes
// into an unpublished asset and let PendingImport discard interrupted transfers.
async fn upload_file(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<UploadQuery>,
    body: Body,
) -> Result<Json<IngestResponse>, (StatusCode, String)> {
    use futures_util::StreamExt;
    use tokio::io::AsyncWriteExt;
    // Browser uploads must go through commit_clip, which only accepts existing
    // folders. Never let a blank URL turn a clip into an unrestricted import.
    let resolved = query
        .resolved_media_url
        .as_deref()
        .map(str::trim)
        .filter(|url| !url.is_empty())
        .map(str::to_owned);
    if let Some(raw) = &resolved {
        check_auth(&headers, &state.token)?;
        let url = reqwest::Url::parse(raw).map_err(bad_request)?;
        validate_external_url(&url).map_err(bad_request)?;
    } else {
        check_folder_write(&headers, &state.token)?;
    }
    check_destination(&headers, &state)?;
    let storage = state.storage.clone();
    let mut pending = storage
        .prepare_empty(&query.filename)
        .map_err(internal_error)?;
    if pending.meta.kind == MediaKind::Other {
        return Err(bad_request("请选择图片或视频文件"));
    }
    // The placeholder file was created exactly once by storage::prepare_empty.
    // Reopen it without truncate or append flags because SMB servers differ in
    // how they implement those modes. The file is still empty at this point.
    let mut file = tokio::fs::OpenOptions::new()
        .write(true)
        .open(&pending.path)
        .await
        .with_context(|| format!("failed to reopen upload {}", pending.path.display()))
        .map_err(internal_error)?;
    let mut chunks = body.into_data_stream();
    let mut prefix = Vec::new();
    while let Some(chunk) = chunks.next().await {
        let bytes = chunk.map_err(bad_request)?;
        if resolved.is_some() {
            if pending.meta.file_size + bytes.len() as u64 > MAX_DOWNLOAD_BYTES as u64 {
                return Err((StatusCode::PAYLOAD_TOO_LARGE, "网页素材超过 100 MiB".into()));
            }
            prefix.extend_from_slice(&bytes[..bytes.len().min(4096 - prefix.len())]);
        }
        file.write_all(&bytes).await.map_err(internal_error)?;
        pending.meta.file_size += bytes.len() as u64;
    }
    // Await the final background write before the decoder opens the file.
    file.flush().await.map_err(internal_error)?;
    drop(file);
    if pending.meta.file_size == 0 {
        return Err(bad_request("文件为空"));
    }
    if resolved.is_some() {
        let mime = headers
            .get(CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("");
        let ext =
            media_extension(&prefix, mime).ok_or_else(|| bad_request("网页未返回图片或视频"))?;
        if lumina_core::storage::classify_extension(ext) != pending.meta.kind {
            return Err(bad_request("网页素材类型与文件不符"));
        }
    }
    let pending = tokio::task::spawn_blocking(move || {
        lumina_media::enrich(&storage, &mut pending.meta, &pending.path);
        pending
    })
    .await
    .map_err(internal_error)?;
    let clean = |value: Option<String>| {
        value
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
    };
    let source = clean(query.source_url);
    let page = clean(query.page_url);
    let mut pending = pending;
    pending.meta.source_url = source.clone().or_else(|| resolved.clone());
    pending.meta.page_url = page.or(source);
    pending.meta.notes = clean(query.notes)
        .or_else(|| clean(query.page_title))
        .unwrap_or_default();
    let tags = query.site.into_iter().collect();
    let folder = import_folder(query.folder)?;
    finish_import(state, pending, folder, Some(tags), query.auto_tag, resolved).await
}

async fn import_local(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<LocalImportRequest>,
) -> Result<Json<IngestResponse>, (StatusCode, String)> {
    check_folder_write(&headers, &state.token)?;
    let source = std::path::PathBuf::from(&req.path);
    if !source.is_file() {
        return Err((
            StatusCode::BAD_REQUEST,
            format!("Not a readable file: {}", req.path),
        ));
    }

    let storage = state.storage.clone();
    let folder = import_folder(req.folder)?;
    let preserve_original = req.preserve_original;
    let mut pending = tokio::task::spawn_blocking(move || -> Result<_> {
        let source_in_library = source
            .canonicalize()
            .ok()
            .is_some_and(|path| path.starts_with(storage.root()));
        let mut pending = if preserve_original && !source_in_library {
            storage.prepare_external_file(&source)?
        } else {
            storage.prepare_file(&source)?
        };
        lumina_media::enrich(&storage, &mut pending.meta, &pending.path);
        Ok(pending)
    })
    .await
    .map_err(internal_error)?
    .map_err(internal_error)?;
    if pending.meta.external_path.is_some() {
        pending.meta.external_owner = req
            .external_owner
            .filter(|s| !s.is_empty() && s.len() <= 64);
    }
    pending.meta.notes = req.notes.unwrap_or_default();
    finish_import(state, pending, folder, req.tags, req.auto_tag, None).await
}

fn duplicate_response(existing: AssetMetadata, resolved_media_url: String) -> IngestResponse {
    IngestResponse {
        id: existing.id.clone(),
        filename: existing.filename,
        status: "duplicate".to_string(),
        auto_tagging: false,
        width: existing.width,
        height: existing.height,
        resolved_media_url,
        duplicate_of: Some(existing.id),
    }
}

async fn finish_import(
    state: AppState,
    mut pending: PendingImport,
    folder: Option<String>,
    tags: Option<Vec<String>>,
    auto_tag: Option<bool>,
    resolved_media_url: Option<String>,
) -> Result<Json<IngestResponse>, (StatusCode, String)> {
    if !lumina_media::valid_image_dimensions(&pending.meta) {
        return Err(bad_request("图片内容无法解码，请拖入原文件或图片地址"));
    }
    let web_clip = resolved_media_url.is_some();
    for tag in tags.into_iter().flatten() {
        pending.meta.add_tag(&tag);
    }
    let lib = state.lib.clone();
    let (meta, published) = tokio::task::spawn_blocking(move || {
        if pending.meta.content_hash.is_empty() {
            pending.refresh_content_hash()?;
        }
        pending.commit_unique(&mut lock(&lib), web_clip, folder.as_deref())
    })
    .await
    .map_err(internal_error)?
    .map_err(internal_error)?;
    if !published {
        return Ok(Json(duplicate_response(
            meta,
            resolved_media_url.unwrap_or_default(),
        )));
    }
    let auto_tagging = auto_tag.unwrap_or(false)
        && (meta.kind == MediaKind::Video || state.storage.thumbnail_path(&meta.id).is_file());
    if auto_tagging {
        spawn_auto_tag(&state, meta.id.clone());
    }
    Ok(Json(IngestResponse {
        id: meta.id,
        filename: meta.filename,
        status: "imported".to_string(),
        auto_tagging,
        width: meta.width,
        height: meta.height,
        resolved_media_url: resolved_media_url.unwrap_or_default(),
        duplicate_of: None,
    }))
}

const MAX_CANDIDATE_URLS: usize = 10;

fn looks_like_page_candidate(url: &reqwest::Url) -> bool {
    let path = url.path().to_ascii_lowercase();
    let has_media_extension = [
        ".jpg", ".jpeg", ".png", ".webp", ".avif", ".gif", ".bmp", ".tif", ".tiff", ".svg", ".mp4",
        ".m4v", ".mov", ".webm", ".mkv", ".avi", ".m3u8", ".mpd", ".ts",
    ]
    .iter()
    .any(|ext| path.ends_with(ext));
    if has_media_extension {
        return false;
    }
    let format = url
        .query_pairs()
        .find(|(key, _)| matches!(key.as_ref(), "format" | "fm" | "filetype"))
        .map(|(_, value)| value.to_ascii_lowercase());
    if format.is_some_and(|value| {
        matches!(
            value.as_str(),
            "jpg"
                | "jpeg"
                | "png"
                | "webp"
                | "avif"
                | "gif"
                | "bmp"
                | "tif"
                | "tiff"
                | "svg"
                | "mp4"
                | "m4v"
                | "mov"
                | "webm"
                | "mkv"
                | "avi"
                | "m3u8"
                | "mpd"
                | "ts"
        )
    }) {
        return false;
    }
    let host = url.host_str().unwrap_or_default().to_ascii_lowercase();
    let known_media_host = host.ends_with("pinimg.com")
        || host.ends_with("twimg.com")
        || host == "images.unsplash.com"
        || host.ends_with("huabanimg.com")
        || host.ends_with("xhscdn.com")
        || host.ends_with("sinaimg.cn")
        || host.ends_with("pximg.net")
        || host.ends_with("cloudinary.com")
        || host.ends_with("imgix.net")
        || host.ends_with("googleusercontent.com");
    // Public media endpoints on these CDNs often end in /video/ or /play/.
    let post_cdn = [
        "douyinvod.com",
        "douyinpic.com",
        "byteimg.com",
        "bytecdn.cn",
        "amemv.com",
        "aweme.snssdk.com",
        "kwai.net",
        "kwai.com",
        "kwaicdn.com",
        "kuaishouzt.com",
        "ksyuncdn.com",
        "gifshow.com",
        "ksapisrv.com",
        "ks-cdn.com",
        "ksord.com",
        "ks-cdn.cn",
        "yximgs.com",
        "yxixy.com",
        "weibocdn.com",
        "tiktokcdn.com",
        "tiktokv.com",
        "tiktokcdn-us.com",
        "ibytedtos.com",
        "fbcdn.net",
        "cdninstagram.com",
        "redd.it",
        "xhscdn.net",
    ]
    .iter()
    .any(|domain| host == *domain || host.ends_with(&format!(".{domain}")));
    if known_media_host || post_cdn {
        return false;
    }
    let page_segment = path.split('/').any(|segment| {
        matches!(
            segment,
            "pin"
                | "post"
                | "status"
                | "article"
                | "articles"
                | "search"
                | "explore"
                | "profile"
                | "profiles"
                | "user"
                | "users"
                | "question"
                | "questions"
                | "video"
                | "videos"
                | "watch"
                | "reel"
                | "reels"
                | "shorts"
                | "thread"
                | "threads"
        )
    });
    page_segment || path == "/" || path.ends_with('/')
}

#[derive(Debug, PartialEq)]
enum XAttachment {
    Photo(usize),
    Video(usize),
}

fn parse_x_status_page(url: &reqwest::Url) -> Option<(String, Option<XAttachment>)> {
    let host = url.host_str()?.to_ascii_lowercase();
    if !(host == "x.com"
        || host.ends_with(".x.com")
        || host == "twitter.com"
        || host.ends_with(".twitter.com"))
    {
        return None;
    }
    let segments: Vec<&str> = url.path_segments()?.collect();
    let status_index = segments
        .iter()
        .position(|segment| segment.eq_ignore_ascii_case("status"))?;
    let status_id = segments
        .get(status_index + 1)?
        .parse::<u64>()
        .ok()?
        .to_string();
    let suffix = &segments[status_index + 2..];
    let attachment = match suffix.strip_suffix(&[""]).unwrap_or(suffix) {
        [] => None,
        [kind, number] => {
            let index = number.parse::<usize>().ok()?.checked_sub(1)?;
            if index >= 4 {
                return None;
            }
            match kind.to_ascii_lowercase().as_str() {
                "photo" => Some(XAttachment::Photo(index)),
                "video" => Some(XAttachment::Video(index)),
                _ => return None,
            }
        }
        _ => return None,
    };
    Some((status_id, attachment))
}

async fn request_x_guest_token(state: &AppState) -> Result<String, (StatusCode, String)> {
    let Some(bearer) = state.x_bearer_token.as_deref() else {
        return Err((
            StatusCode::SERVICE_UNAVAILABLE,
            "未配置 X 采集凭据，请设置 LUMINA_X_BEARER_TOKEN 或 .lumina/x_bearer_token".into(),
        ));
    };
    let mut last_error = String::new();
    for endpoint in [
        "https://api.x.com/1.1/guest/activate.json",
        "https://api.twitter.com/1.1/guest/activate.json",
    ] {
        let response = match state
            .http_client
            .post(endpoint)
            .header("authorization", bearer)
            .header("x-twitter-client-language", "en")
            .header("x-twitter-active-user", "yes")
            .header("accept-language", "en")
            .send()
            .await
        {
            Ok(response) => response,
            Err(error) => {
                last_error = format!("{endpoint}: {error}");
                continue;
            }
        };
        if !response.status().is_success() {
            last_error = format!("{endpoint}: HTTP {}", response.status());
            continue;
        }
        let payload: Value = response.json().await.map_err(|error| {
            (
                StatusCode::BAD_GATEWAY,
                format!("X 访客接口响应无效: {error}"),
            )
        })?;
        if let Some(token) = payload.get("guest_token").and_then(Value::as_str) {
            return Ok(token.to_owned());
        }
        last_error = format!("{endpoint}: 未返回访客令牌");
    }
    Err((
        StatusCode::BAD_GATEWAY,
        format!("X 访客接口不可用（已尝试 api.x.com 和 api.twitter.com）: {last_error}"),
    ))
}

async fn request_x_tweet(
    state: &AppState,
    status_id: &str,
    guest_token: &str,
) -> Result<reqwest::Response, (StatusCode, String)> {
    let Some(bearer) = state.x_bearer_token.as_deref() else {
        return Err((
            StatusCode::SERVICE_UNAVAILABLE,
            "未配置 X 采集凭据，请设置 LUMINA_X_BEARER_TOKEN 或 .lumina/x_bearer_token".into(),
        ));
    };
    let variables = json!({
        "focalTweetId": status_id,
        "with_rux_injections": false,
        "rankingMode": "Relevance",
        "includePromotedContent": true,
        "withCommunity": true,
        "withQuickPromoteEligibilityTweetFields": true,
        "withBirdwatchNotes": true,
        "withVoice": true,
    })
    .to_string();
    let mut last_error = String::new();
    for endpoint in [X_GRAPHQL_URL, X_GRAPHQL_FALLBACK_URL] {
        let mut url = reqwest::Url::parse(endpoint)
            .map_err(|error| (StatusCode::INTERNAL_SERVER_ERROR, error.to_string()))?;
        url.query_pairs_mut()
            .append_pair("variables", &variables)
            .append_pair("features", X_TWEET_FEATURES)
            .append_pair("fieldToggles", X_FIELD_TOGGLES);
        let response = match state
            .http_client
            .get(url)
            .header("authorization", bearer)
            .header("x-guest-token", guest_token)
            .header("x-twitter-client-language", "en")
            .header("x-twitter-active-user", "yes")
            .header("accept-language", "en")
            .send()
            .await
        {
            Ok(response) => response,
            Err(error) => {
                last_error = format!("{endpoint}: {error}");
                continue;
            }
        };
        if response.status().is_success() {
            return Ok(response);
        }
        last_error = format!("{endpoint}: HTTP {}", response.status());
    }
    Err((
        StatusCode::BAD_GATEWAY,
        format!("X 帖子接口不可用（已尝试 api.x.com 和 api.twitter.com）: {last_error}"),
    ))
}

async fn resolve_x_status_candidates(
    state: &AppState,
    page_url: &reqwest::Url,
) -> Result<Vec<reqwest::Url>, (StatusCode, String)> {
    let Some((status_id, attachment)) = parse_x_status_page(page_url) else {
        return Err((
            StatusCode::BAD_REQUEST,
            "不是可识别的 X 帖子地址".to_string(),
        ));
    };
    let mut guest_token = request_x_guest_token(state).await?;
    let mut response = request_x_tweet(state, &status_id, &guest_token).await?;
    if matches!(
        response.status(),
        StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN | StatusCode::TOO_MANY_REQUESTS
    ) {
        guest_token = request_x_guest_token(state).await?;
        response = request_x_tweet(state, &status_id, &guest_token).await?;
    }
    if !response.status().is_success() {
        return Err((
            StatusCode::BAD_GATEWAY,
            format!("X 帖子接口返回 HTTP {}", response.status()),
        ));
    }
    let payload: Value = response
        .json()
        .await
        .map_err(|error| (StatusCode::BAD_GATEWAY, format!("X 帖子响应无效: {error}")))?;
    let entries = payload
        .pointer("/data/threaded_conversation_with_injections_v2/instructions")
        .and_then(Value::as_array)
        .and_then(|items| {
            items
                .iter()
                .find(|item| item.get("type").and_then(Value::as_str) == Some("TimelineAddEntries"))
        })
        .and_then(|item| item.get("entries"))
        .and_then(Value::as_array);
    let media = entries
        .and_then(|items| {
            items.iter().find(|item| {
                item.get("entryId").and_then(Value::as_str) == Some(&format!("tweet-{status_id}"))
            })
        })
        .and_then(|item| item.pointer("/content/itemContent/tweet_results/result"))
        .map(|result| {
            if result.get("__typename").and_then(Value::as_str)
                == Some("TweetWithVisibilityResults")
            {
                result.get("tweet").unwrap_or(result)
            } else {
                result
            }
        })
        .and_then(|result| {
            result
                .pointer("/legacy/extended_entities/media")
                .or_else(|| result.pointer("/legacy/entities/media"))
        })
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    let selected = media.into_iter().enumerate().filter_map(|(index, item)| {
        let kind = item.get("type")?.as_str()?;
        let key = match kind {
            "photo" => XAttachment::Photo(index),
            "video" | "animated_gif" => XAttachment::Video(index),
            _ => return None,
        };
        attachment
            .as_ref()
            .is_none_or(|target| target == &key)
            .then_some(item)
    });
    let mut candidates = Vec::new();
    for item in selected {
        if item.get("type").and_then(Value::as_str) == Some("photo") {
            if let Some(raw) = item.get("media_url_https").and_then(Value::as_str) {
                let mut image = reqwest::Url::parse(raw).map_err(|error| {
                    (StatusCode::BAD_GATEWAY, format!("X 图片地址无效: {error}"))
                })?;
                image.set_query(Some("name=orig"));
                candidates.push(image);
            }
            continue;
        }
        let best = item
            .pointer("/video_info/variants")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|variant| {
                let url = variant.get("url").and_then(Value::as_str)?;
                let content_type = variant
                    .get("content_type")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                if content_type != "video/mp4" && !url.to_ascii_lowercase().contains(".mp4") {
                    return None;
                }
                Some((
                    variant.get("bitrate").and_then(Value::as_u64).unwrap_or(0),
                    url,
                ))
            })
            .max_by_key(|(bitrate, _)| *bitrate)
            .map(|(_, url)| url);
        if let Some(raw) = best {
            candidates.push(
                reqwest::Url::parse(raw).map_err(|error| {
                    (StatusCode::BAD_GATEWAY, format!("X 视频地址无效: {error}"))
                })?,
            );
        }
    }
    if candidates.is_empty() {
        return Err((
            StatusCode::BAD_GATEWAY,
            "X 帖子没有返回可下载的图片或视频，可能受限或已删除".to_string(),
        ));
    }
    Ok(candidates)
}

async fn download_media_candidate(
    state: &AppState,
    url: &reqwest::Url,
    referer: Option<&str>,
) -> Result<(std::path::PathBuf, Vec<u8>, String), (StatusCode, String)> {
    let mut current = url.clone();
    let mut response = None;
    for _ in 0..=MAX_REDIRECTS {
        validate_external_url_async(&current)
            .await
            .map_err(bad_request)?;
        let mut fetch_req = state
            .http_client
            .get(current.clone())
            .header(header::ACCEPT, "image/*,video/*,*/*;q=0.8");
        if let Some(referer) = referer
            && let Ok(r_url) = reqwest::Url::parse(referer)
            && matches!(r_url.scheme(), "http" | "https")
        {
            fetch_req = fetch_req.header(header::REFERER, r_url.as_str());
        }
        let candidate = fetch_req
            .send()
            .await
            .map_err(|e| (StatusCode::BAD_GATEWAY, format!("Download failed: {e}")))?;
        if candidate.status().is_redirection() {
            let Some(location) = candidate.headers().get(header::LOCATION) else {
                return Err((StatusCode::BAD_GATEWAY, "上游重定向缺少 Location".into()));
            };
            let location = location
                .to_str()
                .map_err(|_| (StatusCode::BAD_GATEWAY, "上游重定向地址无效".to_string()))?;
            current = current
                .join(location)
                .map_err(|e| (StatusCode::BAD_GATEWAY, format!("上游重定向地址无效: {e}")))?;
            continue;
        }
        response = Some(
            candidate
                .error_for_status()
                .map_err(|e| (StatusCode::BAD_GATEWAY, format!("Upstream error: {e}")))?,
        );
        break;
    }
    let mut response = response.ok_or((
        StatusCode::BAD_GATEWAY,
        "上游重定向次数超过限制".to_string(),
    ))?;

    if let Some(len) = response.content_length()
        && len > MAX_DOWNLOAD_BYTES as u64
    {
        return Err((
            StatusCode::PAYLOAD_TOO_LARGE,
            format!(
                "Remote file exceeds {} MiB limit",
                MAX_DOWNLOAD_BYTES / 1024 / 1024
            ),
        ));
    }

    let content_type = response
        .headers()
        .get(CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_string();

    if content_type.to_ascii_lowercase().starts_with("text/html") {
        return Err((
            StatusCode::BAD_GATEWAY,
            "Upstream returned HTML instead of media".to_string(),
        ));
    }

    let suffix = url
        .path_segments()
        .and_then(|mut segments| segments.next_back())
        .and_then(|name| name.rsplit_once('.').map(|(_, ext)| ext))
        .filter(|ext| ext.len() <= 8 && ext.chars().all(|c| c.is_ascii_alphanumeric()))
        .unwrap_or("bin");
    let path = std::env::temp_dir().join(format!("lumina-download-{}.{}", Ulid::new(), suffix));
    let mut file = tokio::fs::File::create(&path).await.map_err(|e| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("Create staging file failed: {e}"),
        )
    })?;
    let mut prefix = Vec::with_capacity(4096);
    let mut total = 0usize;
    loop {
        let chunk = match response.chunk().await {
            Ok(Some(chunk)) => chunk,
            Ok(None) => break,
            Err(error) => {
                let _ = tokio::fs::remove_file(&path).await;
                return Err((
                    StatusCode::BAD_GATEWAY,
                    format!("Read body failed: {error}"),
                ));
            }
        };
        if total + chunk.len() > MAX_DOWNLOAD_BYTES {
            let _ = tokio::fs::remove_file(&path).await;
            return Err((
                StatusCode::PAYLOAD_TOO_LARGE,
                format!(
                    "Remote file exceeds {} MiB limit",
                    MAX_DOWNLOAD_BYTES / 1024 / 1024
                ),
            ));
        }
        if prefix.len() < 4096 {
            let take = (4096 - prefix.len()).min(chunk.len());
            prefix.extend_from_slice(&chunk[..take]);
        }
        if let Err(error) = tokio::io::AsyncWriteExt::write_all(&mut file, &chunk).await {
            let _ = tokio::fs::remove_file(&path).await;
            return Err((
                StatusCode::BAD_GATEWAY,
                format!("Write staging file failed: {error}"),
            ));
        }
        total += chunk.len();
    }
    if let Err(error) = tokio::io::AsyncWriteExt::flush(&mut file).await {
        let _ = tokio::fs::remove_file(&path).await;
        return Err((
            StatusCode::BAD_GATEWAY,
            format!("Flush staging file failed: {error}"),
        ));
    }
    drop(file);
    if total == 0 {
        let _ = tokio::fs::remove_file(&path).await;
        return Err((
            StatusCode::BAD_GATEWAY,
            "Upstream returned empty body".to_string(),
        ));
    }
    Ok((path, prefix, content_type))
}

fn looks_like_stream_playlist(url: &reqwest::Url, bytes: &[u8], content_type: &str) -> bool {
    let path = url.path().to_ascii_lowercase();
    if path.ends_with(".m3u8") || path.ends_with(".mpd") {
        return true;
    }
    let content_type = content_type.to_ascii_lowercase();
    if content_type.contains("mpegurl") || content_type.contains("dash+xml") {
        return true;
    }
    let text = String::from_utf8_lossy(&bytes[..bytes.len().min(4096)]);
    let trimmed = text.trim_start_matches('\u{feff}').trim_start();
    trimmed.starts_with("#EXTM3U")
        || trimmed.starts_with("<MPD")
        || trimmed.starts_with("<?xml") && trimmed.contains("<MPD")
}

async fn convert_stream_candidate(
    url: &reqwest::Url,
    referer: Option<&str>,
) -> Result<Vec<u8>, (StatusCode, String)> {
    validate_external_url_async(url)
        .await
        .map_err(bad_request)?;
    let input_url = url.to_string();
    let referer = referer.map(str::to_owned);
    let output_path = std::env::temp_dir().join(format!("lumina-stream-{}.mp4", Ulid::new()));
    let worker_path = output_path.clone();
    let result = tokio::time::timeout(
        Duration::from_secs(120),
        tokio::task::spawn_blocking(move || -> Result<Vec<u8>> {
            let result = (|| {
                lumina_media::video::remux_url_to_mp4(
                    &input_url,
                    &worker_path,
                    referer.as_deref(),
                )?;
                let size = std::fs::metadata(&worker_path)?.len();
                if size == 0 || size > MAX_DOWNLOAD_BYTES as u64 {
                    bail!(
                        "converted stream exceeds {} MiB limit",
                        MAX_DOWNLOAD_BYTES / 1024 / 1024
                    );
                }
                Ok(std::fs::read(&worker_path)?)
            })();
            let _ = std::fs::remove_file(&worker_path);
            result
        }),
    )
    .await
    .map_err(|_| (StatusCode::GATEWAY_TIMEOUT, "流媒体转换超时".to_string()))?
    .map_err(internal_error)?
    .map_err(|e| (StatusCode::BAD_GATEWAY, format!("流媒体转换失败: {e:#}")))?;
    Ok(result)
}

fn build_candidate_urls(
    primary: &str,
    extras: Option<&[String]>,
) -> Result<Vec<reqwest::Url>, (StatusCode, String)> {
    let mut raw: Vec<&str> = Vec::with_capacity(1 + extras.map_or(0, |e| e.len()));
    raw.push(primary);
    if let Some(extras) = extras {
        for item in extras {
            raw.push(item.as_str());
        }
    }

    let mut urls: Vec<reqwest::Url> = Vec::new();
    let mut seen: Vec<String> = Vec::new();
    let mut first_err: Option<(StatusCode, String)> = None;
    for candidate in raw {
        let trimmed = candidate.trim();
        if trimmed.is_empty() {
            continue;
        }
        match reqwest::Url::parse(trimmed) {
            Ok(u) => {
                if looks_like_page_candidate(&u) {
                    continue;
                }
                let s = u.to_string();
                if !seen.contains(&s) {
                    seen.push(s);
                    urls.push(u);
                }
            }
            Err(e) => {
                first_err
                    .get_or_insert((StatusCode::BAD_REQUEST, format!("Invalid media_url: {e}")));
            }
        }
        if urls.len() >= MAX_CANDIDATE_URLS {
            break;
        }
    }
    if urls.is_empty() {
        return Err(first_err.unwrap_or((
            StatusCode::BAD_REQUEST,
            "No valid media_url provided".to_string(),
        )));
    }
    Ok(urls)
}

/// Receives a media asset clipped from the Chrome extension (Pinterest, X, or any website),
/// tries ordered highest-resolution candidates with SSRF validation, downloads up to 100 MiB,
/// processes thumbnails & dominant colors off the async runtime, and persists `metadata.json`.
async fn ingest(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<IngestRequest>,
) -> Result<Json<IngestResponse>, (StatusCode, String)> {
    check_auth(&headers, &state.token)?;
    check_destination(&headers, &state)?;

    let candidates = match build_candidate_urls(&req.media_url, req.candidate_urls.as_deref()) {
        Ok(candidates) => candidates,
        Err(original_error) => {
            let page_url = req
                .media_url
                .parse::<reqwest::Url>()
                .ok()
                .filter(|url| parse_x_status_page(url).is_some());
            if let Some(page_url) = page_url {
                resolve_x_status_candidates(&state, &page_url).await?
            } else {
                return Err(original_error);
            }
        }
    };
    let referer = req.source_url.as_deref().or(req.page_url.as_deref());

    let mut last_err = (
        StatusCode::BAD_GATEWAY,
        "All candidate URLs failed".to_string(),
    );
    let mut prepared = None;
    let mut best_pixels = 0u64;
    let mut best_bytes = 0usize;
    for candidate in &candidates {
        let (staging_path, mut prefix, mut content_type) =
            match download_media_candidate(&state, candidate, referer).await {
                Ok(response) => response,
                Err(err) => {
                    last_err = err;
                    continue;
                }
            };
        let mut converted_bytes = None;
        if media_extension(&prefix, &content_type).is_none()
            && looks_like_stream_playlist(candidate, &prefix, &content_type)
        {
            let _ = tokio::fs::remove_file(&staging_path).await;
            match convert_stream_candidate(candidate, referer).await {
                Ok(converted) => {
                    prefix = converted[..converted.len().min(4096)].to_vec();
                    converted_bytes = Some(converted);
                    content_type = "video/mp4".to_string();
                }
                Err(err) => {
                    last_err = err;
                    continue;
                }
            }
        }
        let Some(ext) = media_extension(&prefix, &content_type) else {
            let _ = tokio::fs::remove_file(&staging_path).await;
            last_err = (StatusCode::BAD_GATEWAY, "Unsupported media response".into());
            continue;
        };
        let preferred_name = derive_filename(candidate, ext);
        let storage = state.storage.clone();
        let pending = tokio::task::spawn_blocking(move || -> Result<_> {
            let mut pending = if let Some(bytes) = converted_bytes {
                let _ = std::fs::remove_file(&staging_path);
                storage.prepare_bytes(&preferred_name, &bytes)?
            } else {
                let stage = StagedFile(staging_path);
                storage.prepare_named_file(&stage.0, &preferred_name)?
            };
            lumina_media::enrich(&storage, &mut pending.meta, &pending.path);
            Ok(pending)
        })
        .await
        .map_err(internal_error)?
        .map_err(internal_error)?;
        if matches!(ext, "png" | "jpg" | "gif" | "webp" | "bmp" | "tiff")
            && (pending.meta.width == 0 || pending.meta.height == 0)
        {
            last_err = (StatusCode::BAD_GATEWAY, "Image could not be decoded".into());
            continue;
        }
        let pixels = u64::from(pending.meta.width).saturating_mul(u64::from(pending.meta.height));
        let is_image = matches!(
            pending.meta.kind,
            MediaKind::Image | MediaKind::AnimatedImage
        );
        let better = prepared.is_none()
            || (is_image
                && (pixels > best_pixels
                    || (pixels == best_pixels && pending.meta.file_size as usize > best_bytes)));
        if better {
            best_pixels = pixels;
            best_bytes = pending.meta.file_size as usize;
            prepared = Some((candidate.to_string(), pending));
        }
        // Videos and stream conversions do not expose a reliable candidate
        // resolution without decoding every stream. Keep the first valid one.
        if !is_image {
            break;
        }
    }
    let (resolved_media_url, mut pending) = prepared.ok_or(last_err)?;
    let clean = |value: Option<String>| {
        value
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
    };
    let source = clean(req.source_url);
    let page = clean(req.page_url);
    pending.meta.source_url = source
        .clone()
        .or_else(|| page.clone())
        .or_else(|| Some(resolved_media_url.clone()));
    pending.meta.page_url = page.or(source);
    pending.meta.notes = clean(req.notes)
        .or_else(|| clean(req.page_title))
        .unwrap_or_default();
    let mut tags = req.tags.unwrap_or_default();
    tags.extend(req.site);
    finish_import(
        state,
        pending,
        req.folder,
        Some(tags),
        req.auto_tag,
        Some(resolved_media_url),
    )
    .await
}

fn spawn_auto_tag(state: &AppState, asset_id: String) {
    let config = state.current_agent_config();
    let state = state.clone();
    tokio::spawn(async move {
        match analyze_asset(&state, &asset_id, TagMode::Automatic, &config).await {
            Ok((_, proposal)) => {
                if let Err(err) = lock(&state.lib).apply_auto_tags(&proposal) {
                    eprintln!("lumina: auto-tag apply failed for {asset_id}: {err:#}");
                }
            }
            Err((_, detail)) => eprintln!("lumina: auto-tag failed for {asset_id}: {detail}"),
        }
    });
}

/// Rejects non-HTTP(S) schemes and loopback / private / link-local hosts (basic SSRF guard).
/// Note: DNS rebinding is still mitigated by validating every redirect hop, and hostnames
/// pointing directly to local aliases like `localhost` or `.local` are rejected upfront.
fn validate_external_url(url: &reqwest::Url) -> Result<()> {
    match url.scheme() {
        "http" | "https" => {}
        other => bail!("unsupported URL scheme: {other}"),
    }
    let Some(host) = url.host_str() else {
        bail!("URL has no host");
    };
    let lower = host.to_ascii_lowercase();
    if lower == "localhost"
        || lower.ends_with(".localhost")
        || lower.ends_with(".local")
        || lower == "metadata.google.internal"
    {
        bail!("refusing to fetch local host: {host}");
    }
    if let Ok(ip) = host.trim_matches(['[', ']']).parse::<IpAddr>()
        && is_private_ip(ip)
    {
        bail!("refusing to fetch private or loopback address: {ip}");
    }
    Ok(())
}

/// Extends [`validate_external_url`] with DNS resolution so domains that resolve to
/// private/loopback/link-local addresses (e.g. `127.0.0.1.nip.io`) are also rejected.
async fn validate_external_url_async(url: &reqwest::Url) -> Result<()> {
    validate_external_url(url)?;
    let Some(host) = url.host_str() else {
        bail!("URL has no host");
    };
    if host.trim_matches(['[', ']']).parse::<IpAddr>().is_ok() {
        return Ok(());
    }
    let port = url.port_or_known_default().unwrap_or(80);
    if let Ok(addrs) = tokio::net::lookup_host((host, port)).await {
        for addr in addrs {
            if is_private_ip(addr.ip()) {
                bail!(
                    "refusing to fetch host resolving to private address: {host} -> {}",
                    addr.ip()
                );
            }
        }
    }
    Ok(())
}

fn is_private_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || v4.is_unspecified()
                || v4.is_broadcast()
                || v4.is_multicast()
                // Carrier-grade NAT 100.64.0.0/10
                || (v4.octets()[0] == 100 && (64..=127).contains(&v4.octets()[1]))
        }
        IpAddr::V6(v6) => {
            v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                // Unique local fc00::/7 or link-local fe80::/10
                || (v6.segments()[0] & 0xfe00) == 0xfc00
                || (v6.segments()[0] & 0xffc0) == 0xfe80
                || v6.to_ipv4_mapped().is_some_and(|v4| is_private_ip(IpAddr::V4(v4)))
        }
    }
}

fn media_extension(bytes: &[u8], content_type: &str) -> Option<&'static str> {
    let content_type = content_type.to_ascii_lowercase();
    // 1. Magic bytes (most reliable when CDNs omit or lie about headers).
    if bytes.starts_with(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]) {
        return Some("png");
    }
    if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return Some("jpg");
    }
    if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        return Some("gif");
    }
    if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        return Some("webp");
    }
    if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
        let brand = &bytes[8..12];
        if brand == b"avif" || brand == b"avis" {
            return Some("avif");
        }
        if brand == b"heic" || brand == b"heix" || brand == b"mif1" || brand == b"msf1" {
            return Some("heic");
        }
        if brand == b"qt  " {
            return Some("mov");
        }
        return Some("mp4");
    }
    if bytes.starts_with(&[0x1A, 0x45, 0xDF, 0xA3]) {
        return Some(if content_type.contains("matroska") {
            "mkv"
        } else {
            "webm"
        });
    }

    if bytes.starts_with(b"BM") {
        return Some("bmp");
    }
    if bytes.starts_with(b"II*\0") || bytes.starts_with(b"MM\0*") {
        return Some("tiff");
    }
    if bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"AVI ") {
        return Some("avi");
    }
    if content_type.starts_with("video/mp2t") && bytes.len() >= 188 && bytes[0] == 0x47 {
        return Some("ts");
    }
    let prefix = String::from_utf8_lossy(&bytes[..bytes.len().min(4096)]);
    let text = prefix.trim_start_matches('\u{feff}').trim_start();
    if text.starts_with("<svg")
        || ((text.starts_with("<?xml")
            || text.starts_with("<!--")
            || text.starts_with("<!DOCTYPE svg"))
            && text.contains("<svg"))
    {
        return Some("svg");
    }
    None
}

fn derive_filename(url: &reqwest::Url, ext: &str) -> String {
    let raw_seg = url
        .path_segments()
        .and_then(|mut s| s.next_back())
        .filter(|s| !s.is_empty())
        .unwrap_or("clip");
    let stem = raw_seg.rsplit_once('.').map(|(s, _)| s).unwrap_or(raw_seg);
    let stem = if stem.is_empty() { "clip" } else { stem };
    format!("{stem}.{ext}")
}

fn mime_for_ext(ext: &str) -> &'static str {
    match ext.to_ascii_lowercase().as_str() {
        "jpg" | "jpeg" => "image/jpeg",
        "png" => "image/png",
        "webp" => "image/webp",
        "gif" => "image/gif",
        "avif" => "image/avif",
        "heic" | "heif" => "image/heic",
        "tiff" | "tif" => "image/tiff",
        "bmp" => "image/bmp",
        "svg" => "image/svg+xml",
        "mp4" | "m4v" => "video/mp4",
        "mov" => "video/quicktime",
        "webm" => "video/webm",
        "mkv" => "video/x-matroska",
        "avi" => "video/x-msvideo",
        "mpeg" => "video/mpeg",
        "ts" => "video/mp2t",
        _ => "application/octet-stream",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn x_links_preserve_attachment_type_and_position() {
        let parse = |suffix: &str| {
            let url =
                reqwest::Url::parse(&format!("https://x.com/photo/status/123{suffix}")).unwrap();
            parse_x_status_page(&url)
        };
        assert_eq!(
            parse("/video/2?s=20").unwrap().1,
            Some(XAttachment::Video(1))
        );
        assert_eq!(parse("/photo/1/").unwrap().1, Some(XAttachment::Photo(0)));
        assert_eq!(parse("").unwrap().1, None);
        assert_eq!(parse("/video/0"), None);
        assert_eq!(parse("/photo/"), None);
    }

    #[tokio::test]
    async fn extension_can_upload_clips_but_cannot_create_folders_or_import_local_files() {
        let root = std::env::temp_dir().join(format!("lumina-upload-{}", Ulid::new()));
        let lib = LuminaLibrary::open(&root).unwrap();
        let storage = lib.storage.clone();
        let state = AppState::new(
            Arc::new(Mutex::new(lib)),
            storage,
            "test".into(),
            AgentConfig::default(),
            root.join("config.json"),
        )
        .unwrap();
        let mut headers = HeaderMap::new();
        headers.insert(
            header::ORIGIN,
            HeaderValue::from_static("chrome-extension://test"),
        );
        headers.insert(
            header::AUTHORIZATION,
            HeaderValue::from_static("Bearer test"),
        );
        let mut stale = headers.clone();
        stale.insert(
            "x-lumina-library",
            HeaderValue::from_static("previous-root"),
        );
        let rejected = upload_file(
            State(state.clone()),
            stale,
            Query(serde_json::from_value(json!({"filename":"stale.png", "resolved_media_url":"https://example.org/stale.png"})).unwrap()),
            Body::empty(),
        )
        .await;
        assert!(matches!(rejected, Err((StatusCode::CONFLICT, _))));
        assert_eq!(lock(&state.lib).index.count().unwrap(), 0);
        let upload = |url: &str| {
            let query = serde_json::from_value(json!({
                "filename": "image.svg", "folder": "undeclared", "resolved_media_url": url
            }))
            .unwrap();
            let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"/>"#;
            upload_file(
                State(state.clone()),
                headers.clone(),
                Query(query),
                Body::from(svg),
            )
        };
        assert!(matches!(upload(" ").await, Err((StatusCode::FORBIDDEN, _))));
        let result = upload("https://example.org/image.svg").await.unwrap().0;
        assert!(lock(&state.lib).get(&result.id).unwrap().folders.is_empty());
        assert!(state.storage.read_folders().unwrap().is_empty());
        drop(state);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn auto_tagging_a_clip_preserves_tags_and_caption_without_creating_a_category() {
        let root = std::env::temp_dir().join(format!("lumina-clip-{}", Ulid::new()));
        let lib = LuminaLibrary::open(&root).unwrap();
        let png = &[
            137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 2, 0, 0, 0, 2,
            8, 2, 0, 0, 0, 253, 212, 154, 115, 0, 0, 0, 16, 73, 68, 65, 84, 120, 156, 99, 252, 207,
            0, 2, 76, 96, 146, 1, 0, 13, 29, 1, 3, 130, 201, 113, 255, 0, 0, 0, 0, 73, 69, 78, 68,
            174, 66, 96, 130,
        ];
        let mut pending = lib.storage.prepare_bytes("test.png", png).unwrap();
        lumina_media::enrich(&lib.storage, &mut pending.meta, &pending.path);

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let config = AgentConfig {
            endpoint: format!("http://{}/v1", listener.local_addr().unwrap()),
            ..AgentConfig::default()
        };
        let agent = tokio::spawn(async move {
            let app = Router::new().route("/v1/chat/completions", post(|Json(body): Json<Value>| async move {
                let prompt = body["messages"][0]["content"][0]["text"].as_str().unwrap();
                assert!(prompt.contains("站点") && !prompt.contains("folder"));
                let output = json!({"tags":["日落"], "remove_tags":["站点"], "caption":"远山", "folder":"自动创建"});
                Json(json!({"choices":[{"message":{"content":output.to_string()}}]}))
            }));
            axum::serve(listener, app).await.unwrap();
        });
        let storage = lib.storage.clone();
        let state = AppState::new(
            Arc::new(Mutex::new(lib)),
            storage,
            "test".into(),
            config,
            root.join("config.json"),
        )
        .unwrap();
        let Json(saved) = finish_import(
            state.clone(),
            pending,
            Some("已删除".into()),
            Some(vec!["站点".into()]),
            Some(true),
            Some("https://example.org/test.jpg".into()),
        )
        .await
        .unwrap();
        assert!(saved.auto_tagging);
        tokio::time::timeout(Duration::from_secs(5), async {
            while !lock(&state.lib).can_undo() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        let asset = lock(&state.lib).get(&saved.id).unwrap();
        assert_eq!(asset.tags, ["站点", "日落"]);
        assert_eq!(asset.ai_caption, "远山");
        assert!(asset.folders.is_empty());
        assert!(lock(&state.lib).list_folders().unwrap().is_empty());
        agent.abort();
        drop(state);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn model_throttle_reaches_batch_without_resubmitting_the_asset() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let root = std::env::temp_dir().join(format!("lumina-limit-{}", Ulid::new()));
        let mut lib = LuminaLibrary::open(&root).unwrap();
        let asset = lib
            .storage
            .prepare_bytes("asset.jpg", b"test")
            .unwrap()
            .commit(&mut lib)
            .unwrap();
        std::fs::write(lib.storage.thumbnail_path(&asset.id), b"preview").unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let config = AgentConfig {
            endpoint: format!("http://{}/v1", listener.local_addr().unwrap()),
            ..Default::default()
        };
        let count = Arc::new(AtomicUsize::new(0));
        let calls = count.clone();
        let agent = tokio::spawn(async move {
            let app = Router::new().route("/v1/chat/completions", post(move || {
                calls.fetch_add(1, Ordering::SeqCst);
                async {
                    (StatusCode::TOO_MANY_REQUESTS, [(header::RETRY_AFTER, "18")],
                     Json(json!({"error":{"message":"You exceeded your current quota, check billing.",
                         "details":[{"retryDelay":"5s"}]}})))
                }
            }));
            axum::serve(listener, app).await.unwrap();
        });
        let storage = lib.storage.clone();
        let state = AppState::new(
            Arc::new(Mutex::new(lib)),
            storage,
            "test".into(),
            config,
            root.join("config.json"),
        )
        .unwrap();
        let mut headers = HeaderMap::new();
        headers.insert(
            header::AUTHORIZATION,
            HeaderValue::from_static("Bearer test"),
        );
        let (status, detail) = recognize_asset(
            State(state.clone()),
            headers,
            Path(asset.id.clone()),
            Json(RecognitionRequest {
                batch_id: "batch".into(),
            }),
        )
        .await
        .unwrap_err();
        assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);
        let body: Value = serde_json::from_str(&detail).unwrap();
        assert_eq!(body["retry_after_secs"], 18);
        assert!(!detail.contains("billing"));
        assert_eq!(count.load(Ordering::SeqCst), 1);
        assert!(!lock(&state.lib).can_undo());
        assert!(retryable_agent_error(&anyhow::anyhow!(
            "client error (Connect): tls handshake eof"
        )));
        assert!(!retryable_agent_error(&anyhow::anyhow!(
            "invalid certificate"
        )));
        agent.abort();
        drop(state);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn recognition_writes_deletions_directly_and_no_change_does_not_consume_undo() {
        let root = std::env::temp_dir().join(format!("lumina-review-{}", Ulid::new()));
        let mut lib = LuminaLibrary::open(&root).unwrap();
        let mut pending = lib.storage.prepare_bytes("asset.jpg", b"original").unwrap();
        pending.meta.tags = vec!["Pinterest".into(), "白天".into()];
        let asset = pending.commit(&mut lib).unwrap();
        std::fs::write(lib.storage.thumbnail_path(&asset.id), b"preview").unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let config = AgentConfig {
            endpoint: format!("http://{}/v1", listener.local_addr().unwrap()),
            ..Default::default()
        };
        let agent = tokio::spawn(async move {
            let app = Router::new().route(
                "/v1/chat/completions",
                post(|Json(body): Json<Value>| async move {
                    let prompt = body["messages"][0]["content"][0]["text"].as_str().unwrap();
                    assert!(prompt.contains("remove_tags") && !prompt.contains("folder"));
                    let output = if prompt.contains("白天") {
                        json!({"remove_tags":["白天", "Pinterest"], "folder":"新建"})
                    } else {
                        json!({"tags":[], "remove_tags":[]})
                    };
                    Json(json!({"choices":[{"message":{"content":output.to_string()}}]}))
                }),
            );
            axum::serve(listener, app).await.unwrap();
        });
        let storage = lib.storage.clone();
        let state = AppState::new(
            Arc::new(Mutex::new(lib)),
            storage,
            "test".into(),
            config,
            root.join("config.json"),
        )
        .unwrap();
        let mut headers = HeaderMap::new();
        headers.insert(
            header::AUTHORIZATION,
            HeaderValue::from_static("Bearer test"),
        );
        for expected in [true, false] {
            let Json(result) = recognize_asset(
                State(state.clone()),
                headers.clone(),
                Path(asset.id.clone()),
                Json(RecognitionRequest {
                    batch_id: "test".into(),
                }),
            )
            .await
            .unwrap();
            assert_eq!(result["changed"], expected);
            assert_eq!(result["asset"]["tags"], json!(["Pinterest"]));
            assert_eq!(result["asset"]["folders"], json!([]));
        }
        assert!(lock(&state.lib).undo_last().unwrap().is_some());
        assert_eq!(lock(&state.lib).get(&asset.id).unwrap().tags, asset.tags);
        assert!(!lock(&state.lib).can_undo());
        agent.abort();
        drop(state);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn gemini_lists_models_and_agent_suggestion_preserves_folder() {
        let root = std::env::temp_dir().join(format!("lumina-gemini-{}", Ulid::new()));
        let mut lib = LuminaLibrary::open(&root).unwrap();
        let mut pending = lib.storage.prepare_bytes("test.jpg", b"original").unwrap();
        pending.meta.notes = "private notes".into();
        pending.meta.ai_caption = "已有画面描述".into();
        pending
            .meta
            .tags
            .extend(["暖调".into(), "白天".into(), "Pinterest".into()]);
        pending.meta.folders.push("原分类".into());
        let item = pending.commit(&mut lib).unwrap();
        let thumb = lib.storage.thumbnail_path(&item.id);
        std::fs::write(&thumb, b"preview").unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let config = AgentConfig {
            endpoint: format!("http://{}", listener.local_addr().unwrap()),
            model: "models/example".into(),
            protocol: VlmProtocol::Gemini,
            api_key: Some("test-key".into()),
            ..Default::default()
        };
        let agent = tokio::spawn(async move {
            let app = Router::new()
                .route("/v1beta/models", get(|headers: HeaderMap, Query(q): Query<std::collections::HashMap<String, String>>| async move {
                    assert_eq!(headers["x-goog-api-key"], "test-key");
                    if q.contains_key("pageToken") {
                        assert_eq!(q["pageToken"], "next+a");
                        Json(json!({"models":[{"name":"models/example","supportedGenerationMethods":["generateContent"]}]}))
                    } else {
                        Json(json!({"models":[{"name":"models/embed","supportedGenerationMethods":["embedContent"]}],
                                    "nextPageToken":"next+a"}))
                    }
                }))
                .route("/v1beta/models/example:generateContent", post(|headers: HeaderMap, Json(body): Json<Value>| async move {
                    assert_eq!(headers["x-goog-api-key"], "test-key");
                    assert!(!headers.contains_key("authorization"));
                    let parts = &body["contents"][0]["parts"];
                    let prompt = parts[0]["text"].as_str().unwrap();
                    assert!(prompt.contains("暖调") && prompt.contains("remove_tags"));
                    assert!(!prompt.contains("folder"));
                    assert!(prompt.contains("不要重复生成"));
                    assert!(!prompt.contains("private notes") && !prompt.contains("原分类"));
                    assert_eq!(parts[1]["inlineData"]["mimeType"], "image/jpeg");
                    assert_eq!(parts[1]["inlineData"]["data"], "cHJldmlldw==");
                    assert_eq!(body["generationConfig"]["responseMimeType"], "application/json");
                    let result = json!({"tags":["暖色调","逆光"],"remove_tags":["白天","Pinterest","未知"],"folder":"日落","caption":"落日照亮远山。"});
                    Json(json!({"candidates":[{"content":{"parts":[
                        {"thought":true, "text":"ignore"}, {"text":result.to_string()}
                    ]}}]}))
                }));
            axum::serve(listener, app).await.unwrap();
        });
        assert_eq!(fetch_available_models(&config).await.unwrap(), ["example"]);
        let ctx = TagContext::for_asset(&lib, &item.id, TagMode::Suggest).unwrap();
        let proposal = propose_tags_for_asset(&config, &item, &lib.storage, &ctx)
            .await
            .unwrap();
        assert_eq!(proposal.patches[0].add_tags, ["逆光"]);
        assert_eq!(proposal.patches[0].remove_tags, ["白天"]);
        assert_eq!(proposal.patches[0].add_existing_folder, None);
        assert_eq!(proposal.patches[0].set_ai_caption, None);
        lib.apply_proposal(&proposal).unwrap();
        assert_eq!(lib.get(&item.id).unwrap().folders, ["原分类"]);
        assert_eq!(lib.get(&item.id).unwrap().ai_caption, "已有画面描述");
        lib.undo_last().unwrap();
        lib.apply_proposal(&proposal).unwrap();
        assert_eq!(lib.get(&item.id).unwrap().folders, ["原分类"]);
        agent.abort();
        drop(lib);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn blocks_ssrf_targets() {
        for bad in [
            "http://127.0.0.1:8080/a.png",
            "http://localhost/secret",
            "http://10.0.0.1/x",
            "http://192.168.1.5/x",
            "http://169.254.169.254/latest/meta-data",
            "http://[::1]/x",
            "file:///etc/passwd",
        ] {
            let u = reqwest::Url::parse(bad).unwrap();
            assert!(
                validate_external_url(&u).is_err(),
                "expected block for {bad}"
            );
        }
        let ok = reqwest::Url::parse("https://i.pinimg.com/originals/ab/cd/ef.jpg").unwrap();
        assert!(validate_external_url(&ok).is_ok());
    }

    #[test]
    fn requires_media_content_before_accepting_a_candidate() {
        let u =
            reqwest::Url::parse("https://pbs.twimg.com/media/AbCd?format=webp&name=orig").unwrap();
        assert_eq!(media_extension(b"not a picture", "image/jpeg"), None);
        assert_eq!(
            media_extension(b"<svg viewBox='0 0 20 20'></svg>", "image/svg+xml"),
            Some("svg")
        );
        assert_eq!(
            media_extension(b"\x89PNG\r\n\x1a\n", "application/octet-stream"),
            Some("png")
        );
        assert_eq!(media_extension(&[0x47; 188], "video/mp2t"), Some("ts"));
        assert!(!looks_like_page_candidate(
            &reqwest::Url::parse("https://cdn.example.com/video/clip.mp4").unwrap()
        ));
        assert_eq!(derive_filename(&u, "webp"), "AbCd.webp");
    }

    #[test]
    fn dedupes_and_caps_candidates() {
        let extras = vec![
            "https://i.pinimg.com/originals/a.jpg".into(),
            "https://i.pinimg.com/originals/a.png".into(),
            "not-a-url".into(),
        ];
        let urls =
            build_candidate_urls("https://i.pinimg.com/originals/a.jpg", Some(&extras)).unwrap();
        assert_eq!(urls.len(), 2);
        assert_eq!(urls[0].as_str(), "https://i.pinimg.com/originals/a.jpg");
        assert_eq!(urls[1].as_str(), "https://i.pinimg.com/originals/a.png");
        assert!(build_candidate_urls("bad", None).is_err());
    }

    #[test]
    fn filters_obvious_page_candidates_but_keeps_extensionless_cdns() {
        let extras = vec![
            "https://www.example.com/article/123".to_string(),
            "https://images.unsplash.com/photo-123?w=1200".to_string(),
            "https://cdn.example.com/image?id=42".to_string(),
        ];
        let urls = build_candidate_urls(&extras[0], Some(&extras)).unwrap();
        let values = urls.iter().map(ToString::to_string).collect::<Vec<_>>();
        assert!(!values.iter().any(|value| value.contains("/article/")));
        assert!(
            values
                .iter()
                .any(|value| value.contains("images.unsplash.com"))
        );
        assert!(
            values
                .iter()
                .any(|value| value.contains("cdn.example.com/image"))
        );
    }

    #[test]
    fn model_probe_and_save_only_reuse_keys_on_the_same_origin() {
        let config = AgentConfig {
            endpoint: "https://example.org/v1".into(),
            api_key: Some("saved".into()),
            ..Default::default()
        };
        let key =
            |endpoint, supplied, clear| agent_options(&config, endpoint, None, supplied, clear).0;
        assert_eq!(key("https://example.org/new", None, None), config.api_key);
        assert_eq!(key("https://example.org:8443", None, None), None);
        assert_eq!(
            key("https://example.com", Some(" new "), None).as_deref(),
            Some("new")
        );
        assert_eq!(key(&config.endpoint, Some("new"), Some(true)), None);
    }

    #[test]
    fn auth_check_constant_time() {
        assert!(constant_time_eq(b"secret", b"secret"));
        assert!(!constant_time_eq(b"secret", b"secreT"));
        assert!(!constant_time_eq(b"secret", b"short"));
    }
}
