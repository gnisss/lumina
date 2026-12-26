use std::time::Duration;

use anyhow::{Context, Result, bail};
use base64::{Engine, engine::general_purpose::STANDARD};
use bytes::Bytes;
use futures_util::stream;
use http_body::Frame;
use http_body_util::StreamBody;
use lumina_core::{models::AssetMetadata, storage::LibraryStorage};
use reqwest::{Client, RequestBuilder, Url, header};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::{fs::File, io::AsyncReadExt};
use ulid::Ulid;

use super::{AgentConfig, VlmProtocol, http_client, request_body, send_request};

// Leave space for base64 expansion, the prompt and the JSON envelope.
const GEMINI_INLINE_BYTES: u64 = 14_000_000;
const CHUNK_BYTES: u64 = 192 * 1024; // whole triples, padding only at EOF

struct Video {
    file: File,
    size: u64,
    mime: &'static str,
}

impl Video {
    async fn open(storage: &LibraryStorage, asset: &AssetMetadata) -> Result<Self> {
        let ext = if asset.ext.is_empty() {
            asset.filename.rsplit_once('.').map_or("", |(_, ext)| ext)
        } else {
            &asset.ext
        };
        let mime = match ext.to_ascii_lowercase().as_str() {
            "mp4" | "m4v" => "video/mp4",
            "mov" => "video/quicktime",
            "webm" => "video/webm",
            "mkv" => "video/x-matroska",
            "avi" => "video/x-msvideo",
            "mpeg" | "mpg" => "video/mpeg",
            "ts" | "m2ts" => "video/mp2t",
            _ => bail!("无法识别原视频格式，未发送给模型"),
        };
        let storage = storage.clone();
        let meta = asset.clone();
        let path = tokio::task::spawn_blocking(move || storage.verified_original(&meta))
            .await?
            .map_err(|_| anyhow::anyhow!("外部视频原件已变化或不可用，请在来源设备核对"))?;
        let file = File::open(path)
            .await
            .context("无法打开原视频，请检查原件和素材库连接")?;
        let info = file.metadata().await.context("无法读取原视频信息")?;
        let size = info.len();
        if !info.is_file() || size == 0 || (asset.file_size != 0 && asset.file_size != size) {
            bail!("原视频为空或大小已变化，请核对素材原件");
        }
        Ok(Self { file, size, mime })
    }

    // A single HTTP request carries every original byte. For inline data, stream
    // base64 between two JSON fragments instead of building multiple GB-sized strings.
    fn attach(self, request: RequestBuilder, envelope: Option<(&str, &str)>) -> RequestBuilder {
        let inline = envelope.is_some();
        let (prefix, suffix) = envelope.unwrap_or_default();
        let length = if inline {
            self.size.div_ceil(3) * 4 + (prefix.len() + suffix.len()) as u64
        } else {
            self.size
        };
        let state = (self.file, self.size, prefix.to_owned(), suffix.to_owned());
        let chunks =
            stream::try_unfold(state, move |(mut file, left, prefix, suffix)| async move {
                if left == 0 {
                    return Ok::<_, std::io::Error>(None);
                }
                let n = left.min(CHUNK_BYTES);
                let mut buf = vec![0; n as usize];
                file.read_exact(&mut buf).await?;
                let bytes = if inline {
                    let mut encoded = prefix;
                    STANDARD.encode_string(&buf, &mut encoded);
                    if left == n {
                        encoded.push_str(&suffix);
                    }
                    Bytes::from(encoded)
                } else {
                    Bytes::from(buf)
                };
                Ok(Some((
                    Frame::data(bytes),
                    (file, left - n, String::new(), suffix),
                )))
            });
        request
            .header(header::CONTENT_LENGTH, length)
            .header(
                header::CONTENT_TYPE,
                if inline {
                    "application/json"
                } else {
                    self.mime
                },
            )
            .body(reqwest::Body::wrap(StreamBody::new(chunks)))
    }
}

pub(super) async fn analyze(
    config: &AgentConfig,
    storage: &LibraryStorage,
    asset: &AssetMetadata,
    prompt: &str,
) -> Result<Value> {
    let video = Video::open(storage, asset).await?;
    let client = http_client(config.timeout_secs.max(600))?;
    let endpoint = Url::parse(&config.chat_endpoint()).context("模型接口地址无效")?;

    // Only use Google's Files API when the user actually selected that service.
    // Private gateways receive inline video at their configured endpoint.
    if config.protocol == VlmProtocol::Gemini
        && endpoint.scheme() == "https"
        && endpoint.host_str() == Some("generativelanguage.googleapis.com")
        && video.size > GEMINI_INLINE_BYTES
    {
        return analyze_uploaded(config, &client, endpoint, video, prompt).await;
    }

    // Serialize user-controlled fields with serde before inserting the stream.
    let marker = Ulid::new().to_string();
    let media = match config.protocol {
        VlmProtocol::Gemini => json!({"inlineData": {"mimeType": video.mime, "data": marker}}),
        VlmProtocol::OpenAi => json!({
            "type": "video_url",
            "video_url": {"url": format!("data:{};base64,{marker}", video.mime)}
        }),
    };
    let body = request_body(config, prompt, media).to_string();
    let envelope = body.split_once(&marker).context("无法生成视频请求")?;
    let request = video.attach(client.post(endpoint), Some(envelope));
    send_request(config, request, true).await
}

#[derive(Deserialize)]
struct GeminiFile {
    name: String,
    #[serde(default)]
    state: String,
    #[serde(default)]
    uri: String,
}

#[derive(Deserialize)]
struct UploadResponse {
    file: GeminiFile,
}

async fn files_request(request: RequestBuilder) -> Result<reqwest::Response> {
    let response = request
        .send()
        .await
        .map_err(reqwest::Error::without_url)
        .context("无法连接 Gemini 视频文件接口")?;
    if response.status() == reqwest::StatusCode::TOO_MANY_REQUESTS {
        return Err(super::RateLimit::read(response).await.into());
    }
    if !response.status().is_success() {
        bail!("Gemini 视频文件请求失败（HTTP {}）", response.status());
    }
    Ok(response)
}

async fn analyze_uploaded(
    config: &AgentConfig,
    client: &Client,
    endpoint: Url,
    video: Video,
    prompt: &str,
) -> Result<Value> {
    let mut start = endpoint.clone();
    start.set_path("/upload/v1beta/files");
    let request = client
        .post(start)
        .timeout(Duration::from_secs(30))
        .header("X-Goog-Upload-Protocol", "resumable")
        .header("X-Goog-Upload-Command", "start")
        .header("X-Goog-Upload-Header-Content-Length", video.size)
        .header("X-Goog-Upload-Header-Content-Type", video.mime)
        .json(&json!({"file": {"displayName": "Lumina"}}));
    let response = files_request(config.authorize(request)?).await?;
    let upload = response
        .headers()
        .get("X-Goog-Upload-URL")
        .and_then(|value| value.to_str().ok())
        .and_then(|url| Url::parse(url).ok())
        .context("Gemini 未返回视频上传地址")?;
    if upload.origin() != endpoint.origin() {
        bail!("Gemini 视频上传地址与模型接口来源不一致，已停止上传");
    }
    let mime = video.mime;
    let request = client
        .post(upload)
        .header("X-Goog-Upload-Offset", "0")
        .header("X-Goog-Upload-Command", "upload, finalize");
    let mut file = files_request(video.attach(request, None))
        .await?
        .json::<UploadResponse>()
        .await
        .map_err(reqwest::Error::without_url)?
        .file;
    let id = file
        .name
        .strip_prefix("files/")
        .filter(|id| {
            !id.is_empty()
                && id
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
        })
        .context("Gemini 返回的视频文件标识无效")?;
    let mut resource = endpoint.clone();
    resource.set_path(&format!("/v1beta/files/{id}"));

    // Delete the remote temporary file on both inference and processing errors.
    let result = async {
        let ready = async {
            loop {
                match file.state.as_str() {
                    "ACTIVE" if !file.uri.is_empty() => return Ok::<_, anyhow::Error>(()),
                    "PROCESSING" | "" | "STATE_UNSPECIFIED" => (),
                    _ => bail!("Gemini 未能处理原视频，请检查视频格式或时长"),
                }
                tokio::time::sleep(Duration::from_secs(2)).await;
                let query = client
                    .get(resource.clone())
                    .timeout(Duration::from_secs(30));
                file = files_request(config.authorize(query)?)
                    .await?
                    .json::<GeminiFile>()
                    .await
                    .map_err(reqwest::Error::without_url)?;
            }
        };
        tokio::time::timeout(Duration::from_secs(300), ready)
            .await
            .context("Gemini 处理视频超时")??;
        let media = json!({"fileData": {"mimeType": mime, "fileUri": file.uri}});
        let request = client
            .post(endpoint)
            .json(&request_body(config, prompt, media));
        send_request(config, request, true).await
    }
    .await;
    let cleanup = client.delete(resource).timeout(Duration::from_secs(15));
    if files_request(config.authorize(cleanup)?).await.is_err() {
        eprintln!("lumina: Gemini 临时视频清理请求失败");
    }
    result
}
