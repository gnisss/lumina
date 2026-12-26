// The popup can disappear mid-transfer. Keep the worker and its bounded, ephemeral
// progress history in the service that owns the destination library.
use super::*;
use reqwest::Url;
use std::{collections::BTreeMap, fs, process::Stdio, time::Instant};
use tokio::io::{AsyncBufReadExt, BufReader};

const MAX_VIDEO: u64 = 2 * 1024 * 1024 * 1024;
type ResponseJson = Result<Json<Value>, (StatusCode, String)>;
#[derive(Default, Clone)]
pub(super) struct Jobs(Arc<Mutex<BTreeMap<String, Job>>>);

struct Job {
    url: String,
    folder: Option<String>,
    finished: Option<Instant>,
    progress: Value,
}

impl Jobs {
    pub(super) fn active_count(&self) -> usize {
        self.0
            .lock()
            .unwrap()
            .values()
            .filter(|job| job.finished.is_none())
            .count()
    }

    fn update(&self, id: &str, progress: Value, done: bool) {
        if let Some(job) = self.0.lock().unwrap().get_mut(id) {
            job.progress = progress;
            job.finished = done.then(Instant::now);
        }
    }
}

#[derive(Deserialize)]
pub(super) struct Request {
    url: String,
    folder: Option<String>,
    auto_tag: Option<bool>,
}

fn digits(value: &str) -> bool {
    !value.is_empty() && value.bytes().all(|c| c.is_ascii_digit())
}

// Only dedicated public video routes. Never pass generic URLs, playlists,
// credentials, custom ports or downloader options from the extension.
fn platform(url: &Url) -> Option<&'static str> {
    if !matches!(url.scheme(), "https" | "http")
        || url.port().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    let host = url.host_str()?;
    let host = host.strip_prefix("www.").unwrap_or(host);
    let path = url.path().trim_matches('/');
    if path.is_empty() && !matches!(host, "douyin.com" | "m.douyin.com") {
        return None;
    }
    let query = |key: &str| url.query_pairs().any(|(k, v)| k == key && !v.is_empty());
    let parts = path.split('/').collect::<Vec<_>>();
    match host {
        "x.com" | "twitter.com" | "mobile.twitter.com" | "mobile.x.com"
            if matches!(
                parse_x_status_page(url),
                Some((_, None | Some(XAttachment::Video(_))))
            ) =>
        {
            Some("X")
        }
        "youtube.com" | "music.youtube.com" | "m.youtube.com"
            if (path == "watch" && query("v"))
                || matches!(&parts[..], ["shorts" | "embed" | "live", _]) =>
        {
            Some("YouTube")
        }
        "youtu.be" if parts.len() == 1 => Some("YouTube"),
        "bilibili.com" | "m.bilibili.com"
            if matches!(&parts[..], ["video", _] | [_, "video", _]) =>
        {
            Some("Bilibili")
        }
        "b23.tv" if parts.len() == 1 => Some("Bilibili"),
        "tiktok.com" | "m.tiktok.com" if matches!(&parts[..], [_, "video", _] | ["t", _]) => {
            Some("TikTok")
        }
        "vm.tiktok.com" | "vt.tiktok.com" if parts.len() == 1 => Some("TikTok"),
        "douyin.com" | "m.douyin.com" | "iesdouyin.com"
            if matches!(&parts[..],
            ["video", id] | ["share", "video", id] if digits(id))
                || url
                    .query_pairs()
                    .any(|(k, v)| k == "modal_id" && digits(&v)) =>
        {
            Some("Douyin")
        }
        "v.douyin.com" if parts.len() == 1 => Some("Douyin"),
        "xiaohongshu.com" | "m.xiaohongshu.com"
            if matches!(&parts[..],
            ["explore", id] | ["discovery", "item", id] | ["user", "profile", _, id]
                if (16..=32).contains(&id.len()) && id.bytes().all(|c| c.is_ascii_hexdigit())) =>
        {
            Some("Xiaohongshu")
        }
        "xhslink.com" if matches!(&parts[..], [_] | ["a" | "o", _]) => Some("Xiaohongshu"),
        "weibo.com" | "weibo.cn" | "m.weibo.cn" | "video.weibo.com" | "h5.video.weibo.com"
            if matches!(&parts[..], [user, id] if (digits(user) || matches!(*user, "detail" | "status")) && !id.is_empty() && id.bytes().all(|c| c.is_ascii_alphanumeric()))
                || matches!(&parts[..], ["tv","show", id] | ["show", id] if id.contains(':') && id.split(':').all(digits))
                || (path == "show" && query("fid")) =>
        {
            Some("Weibo")
        }
        "reddit.com" | "old.reddit.com" | "new.reddit.com" | "m.reddit.com"
            if matches!(&parts[..], ["comments", id, ..] | ["r" | "user", _, "comments" | "s", id, ..]
                if !id.is_empty() && id.bytes().all(|c| c.is_ascii_alphanumeric())) =>
        {
            Some("Reddit")
        }
        "redd.it" if parts.len() == 1 => Some("Reddit"),
        "instagram.com" | "m.instagram.com"
            if matches!(
                &parts[..],
                ["reel" | "reels" | "tv" | "p", _] | [_, "reel" | "reels" | "tv" | "p", _]
            ) =>
        {
            Some("Instagram")
        }
        "facebook.com" | "m.facebook.com" | "web.facebook.com"
            if matches!(
                &parts[..],
                ["reel", _] | [_, "videos", ..] | ["share", "r" | "v", _]
            ) || (matches!(path, "watch" | "video.php") && query("v")) =>
        {
            Some("Facebook")
        }
        "fb.watch" if parts.len() == 1 => Some("Facebook"),
        _ => None,
    }
}

async fn normalize(state: &AppState, mut url: Url, site: &str) -> Result<Url> {
    for _ in 0..=MAX_REDIRECTS {
        if platform(&url) != Some(site) {
            bail!("无效的短链接目标");
        }
        validate_external_url_async(&url).await?;
        if matches!(
            url.host_str(),
            Some(
                "b23.tv"
                    | "vm.tiktok.com"
                    | "vt.tiktok.com"
                    | "fb.watch"
                    | "v.douyin.com"
                    | "xhslink.com"
                    | "www.xhslink.com"
                    | "redd.it"
            )
        ) || (site == "Facebook" && url.path().starts_with("/share/"))
            || (site == "Reddit" && url.path().contains("/s/"))
            || url.path().starts_with("/t/")
        {
            let response = state.http_client.get(url.clone()).send().await?;
            if !response.status().is_redirection() {
                bail!("无法展开短链接");
            }
            url = url.join(
                response
                    .headers()
                    .get(header::LOCATION)
                    .context("missing redirect")?
                    .to_str()?,
            )?;
            continue;
        }
        if site == "Bilibili"
            && let Some((_, id)) = url.path().split_once("/video/")
        {
            url.set_path(&format!("/video/{id}"));
        }
        if site == "Douyin" {
            let id = url
                .query_pairs()
                .find(|(k, v)| k == "modal_id" && digits(v))
                .map(|(_, v)| v.into_owned())
                .or_else(|| {
                    url.path()
                        .trim_end_matches('/')
                        .rsplit('/')
                        .next()
                        .filter(|id| digits(id))
                        .map(str::to_owned)
                })
                .context("无效的抖音作品编号")?;
            url = Url::parse(&format!("https://www.douyin.com/video/{id}"))?;
        }
        if site == "Xiaohongshu" {
            let id = url
                .path()
                .trim_end_matches('/')
                .rsplit('/')
                .next()
                .unwrap_or_default();
            url.set_path(&format!("/explore/{id}"));
            url.set_host(Some("www.xiaohongshu.com"))?;
        }
        url.set_fragment(None);
        return Ok(url);
    }
    bail!("短链接重定向过多")
}

pub(super) async fn start(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<Request>,
) -> ResponseJson {
    check_auth(&headers, &state.token)?;
    check_destination(&headers, &state)?;
    let url = Url::parse(&req.url).map_err(bad_request)?;
    let site = platform(&url)
        .filter(|_| req.url.len() <= 4096)
        .ok_or_else(|| bad_request("不支持的平台视频地址"))?;
    let folder = import_folder(req.folder)?;
    let id = Ulid::new().to_string();
    {
        let mut jobs = state.videos.0.lock().unwrap();
        jobs.retain(|_, job| job.finished.is_none_or(|t| t.elapsed().as_secs() < 3600));
        if let Some((existing, _)) = jobs.iter().find(|(_, job)| {
            job.finished.is_none() && job.url == url.as_str() && job.folder == folder
        }) {
            return Ok(Json(json!({"id":existing})));
        }
        if jobs.values().filter(|job| job.finished.is_none()).count() >= 2 {
            return Err((
                StatusCode::TOO_MANY_REQUESTS,
                "已有两个视频正在采集，请稍后再试".into(),
            ));
        }
        if jobs.len() >= 32
            && let Some(key) = jobs
                .iter()
                .find(|(_, v)| v.finished.is_some())
                .map(|(k, _)| k.clone())
        {
            jobs.remove(&key);
        }
        jobs.insert(
            id.clone(),
            Job {
                url: url.to_string(),
                folder: folder.clone(),
                finished: None,
                progress: json!({"stage":"resolving"}),
            },
        );
    }
    let key = id.clone();
    tokio::spawn(async move {
        let result = run(&state, &key, url, site, folder, req.auto_tag).await;
        let value = match result {
            Ok(data) => json!({"stage":"done","data":data}),
            Err(error) => json!({"stage":"failed","error":error.to_string()}),
        };
        state.videos.update(&key, value, true);
    });
    Ok(Json(json!({"id":id})))
}

pub(super) async fn status(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> ResponseJson {
    check_auth(&headers, &state.token)?;
    check_destination(&headers, &state)?;
    state
        .videos
        .0
        .lock()
        .unwrap()
        .get(&id)
        .map(|job| Json(job.progress.clone()))
        .ok_or_else(|| (StatusCode::NOT_FOUND, "视频任务已过期或服务已重启".into()))
}

struct Scratch(PathBuf);
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

async fn run(
    state: &AppState,
    id: &str,
    source: Url,
    site: &str,
    folder: Option<String>,
    auto_tag: Option<bool>,
) -> Result<IngestResponse> {
    let url = tokio::time::timeout(
        Duration::from_secs(30),
        normalize(state, source.clone(), site),
    )
    .await
    .context("解析视频地址超时")?
    .context("无法展开视频地址，请粘贴原网页完整链接")?;
    // Keep only parameters that identify the work in permanent library metadata.
    let mut source = url.clone();
    let keys = ["v", "p", "fid", "mid", "fbid", "story_fbid"];
    source.set_query(None);
    for (key, value) in url.query_pairs() {
        if keys.contains(&key.as_ref())
            && value
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "_-:".contains(c))
        {
            source.query_pairs_mut().append_pair(&key, &value);
        }
    }
    let dir = std::env::temp_dir().join(format!("lumina-video-{id}"));
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(&dir).context("无法创建视频缓存目录")?;
    let scratch = Scratch(dir);
    let title = download(&url, site, &scratch, &state.videos, id).await?;
    state.videos.update(id, json!({"stage":"importing"}), false);
    let storage = state.storage.clone();
    let lib = state.lib.clone();
    let jobs = state.videos.clone();
    let key = id.to_owned();
    let prepared = tokio::task::spawn_blocking(move || -> Result<_> {
        use std::io::{Read, Write};
        let video = scratch.0.join("video.mp4");
        let size = video.symlink_metadata()?;
        if !size.is_file() || size.len() == 0 || size.len() > MAX_VIDEO {
            bail!("视频为空或超过 2 GiB");
        }
        let hash = lumina_core::storage::sha256_file(&video)?;
        if let Some(meta) = lock(&lib).find_duplicate_by_hash(&hash, None)? {
            return Ok(Err(meta));
        }
        // Probe and create previews from the private local file. The NAS receives
        // one sequential write, with no extra passes for hashing or decoding.
        let mut pending = storage.prepare_empty(&format!("{title}.mp4"))?;
        pending.meta.source_url = Some(source.to_string());
        pending.meta.page_url = Some(source.to_string());
        pending.meta.notes = title;
        pending.meta.content_hash = hash;
        lumina_media::enrich(&storage, &mut pending.meta, &video);
        if pending.meta.width == 0 || pending.meta.height == 0 {
            bail!("视频无法解码");
        }
        let mut src = fs::File::open(video)?;
        let mut dest = fs::OpenOptions::new().write(true).open(&pending.path)?;
        let mut buf = vec![0; 1024 * 1024];
        loop {
            let n = src.read(&mut buf)?;
            if n == 0 {
                break;
            }
            dest.write_all(&buf[..n])?;
            pending.meta.file_size += n as u64;
            jobs.update(
                &key,
                json!({"stage":"saving","bytes":pending.meta.file_size,"total":size.len()}),
                false,
            );
        }
        drop(dest);
        if pending.meta.file_size != size.len() || fs::metadata(&pending.path)?.len() != size.len()
        {
            bail!("视频写入不完整");
        }
        Ok(Ok(pending))
    })
    .await
    .context("视频处理任务异常")?
    .context("视频校验或入库失败，请检查可用空间和素材库连接")?;
    let pending = match prepared {
        Ok(pending) => pending,
        Err(meta) => return Ok(duplicate_response(meta, url.into())),
    };
    finish_import(
        state.clone(),
        pending,
        folder,
        Some(vec![site.into()]),
        auto_tag,
        Some(url.into()),
    )
    .await
    .map(|Json(data)| data)
    .map_err(|_| anyhow::anyhow!("视频写入素材库失败"))
}

// Diagnostics may contain signed media URLs. Only expose fixed messages to clients.
fn download_error(diagnostics: &str) -> &'static str {
    let msg = diagnostics.to_ascii_lowercase();
    let has = |patterns: &[&str]| patterns.iter().any(|p| msg.contains(p));
    if has(&["max-filesize", "larger than", "file is larger"]) {
        "视频超过 2 GiB"
    } else if has(&[
        "http error 429",
        "too many requests",
        "rate limit",
        "rate-limit",
    ]) {
        "视频平台限制了请求频率，请稍后再试（429）"
    } else if has(&[
        "sign in",
        "log in",
        "login",
        "private video",
        "authentication required",
    ]) {
        "平台要求登录或限制访问，请在浏览器中打开原视频"
    } else if has(&["http error 403", "http error 401"]) {
        "视频平台拒绝访问，请打开原页确认视频能播放后重试"
    } else if has(&[
        "http error 404",
        "http error 410",
        "has been removed",
        "has been deleted",
    ]) {
        "视频或下载地址已失效，请重新复制原页链接"
    } else if has(&["timed out", "timeout"]) {
        "连接视频平台超时，请稍后重试"
    } else if has(&[
        "getaddrinfo",
        "name resolution",
        "nodename nor servname",
        "resolve host",
        "network is unreachable",
        "connection refused",
        "connection reset",
    ]) {
        "无法连接视频平台，请检查运行 Lumina 服务的电脑网络"
    } else if has(&["certificate verify failed", "ssl:"]) {
        "视频平台的安全连接失败，请检查网络与系统时间"
    } else if has(&["no space left", "disk full"]) {
        "本机临时空间不足，请清理磁盘后重试"
    } else if has(&["postprocessing:", "ffmpeg exited", "error opening output"]) {
        "视频合并失败，请检查本机空间并更新 Lumina"
    } else if has(&[
        "not a video",
        "no video could be found",
        "no video formats",
        "requested format is not available",
        "video unavailable",
        "is unavailable",
    ]) {
        "该链接没有可用的视频格式，请确认原视频和附件序号"
    } else if has(&[
        "unsupported url",
        "unable to extract",
        "unable to download json",
        "extractor error",
    ]) {
        "解析器无法读取该页面，请在浏览器打开视频原页后重试"
    } else {
        "未取得完整视频，请打开原页播放后重试，或粘贴视频直链"
    }
}

async fn download(url: &Url, site: &str, dir: &Scratch, jobs: &Jobs, id: &str) -> Result<String> {
    use lumina_media::video::resolve_tool;
    let mut cmd = tokio::process::Command::new(resolve_tool("yt-dlp"));
    let sort = if site == "X" {
        "res,proto:https,br"
    } else {
        "res,fps,vcodec:h264,acodec:aac,br"
    };
    let log = fs::File::create(dir.0.join("diagnostics")).context("无法创建视频临时文件")?;
    cmd.current_dir(&dir.0)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::from(log))
        .kill_on_drop(true)
        .args(["--ignore-config", "--no-plugin-dirs", "--no-remote-components", "--no-cache-dir"])
        .args(["--no-playlist", "--playlist-items", "1", "--match-filter", "!is_live & !has_drm"])
        .args(["--use-extractors", "Twitter,Youtube,Facebook,FacebookReel,Instagram,TikTok,BiliBili,Douyin,XiaoHongShu,Weibo,WeiboVideo,Reddit"])
        .args(["--socket-timeout", "15", "--retries", "2", "--fragment-retries", "2"])
        .args(["--abort-on-unavailable-fragments", "--max-filesize", "2G", "--no-simulate"])
        .args(["--no-warnings", "--progress", "--newline", "--progress-delta", "0.3"])
        .args(["--progress-template", "download:P %(progress.downloaded_bytes)s %(progress.total_bytes,progress.total_bytes_estimate)s %(info.format_id)s"])
        .args(["--print", "before_dl:T %(title)j", "--print", "post_process:M %(ext)s", "--print", "after_move:F %(ext)s"])
        .args(["--format", "bv*+ba/b", "-S", sort, "--merge-output-format", "mp4", "--remux-video", "mp4"])
        .args(["-o", "video.%(ext)s"])
        .arg("--ffmpeg-location").arg(resolve_tool("ffmpeg"))
        .args(["--no-js-runtimes", "--js-runtimes"]).arg(format!("deno:{}",resolve_tool("deno").display()))
        .arg("--").arg(url.as_str());
    #[cfg(target_os = "macos")]
    cmd.process_group(0);
    let mut child = cmd
        .spawn()
        .context("无法启动视频解析器，请更新 Lumina App")?;
    let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
    let mut title = site.to_owned();
    let mut ready = false;
    let mut last_track = String::new();
    let mut previous = 0;
    let mut current = 0;
    let task = async {
        while let Some(line) = lines.next_line().await.context("视频进度读取失败")? {
            if let Some(raw) = line.strip_prefix("T ") {
                if let Ok(name) = serde_json::from_str::<String>(raw) {
                    title = name.chars().take(300).collect();
                }
            } else if let Some(raw) = line.strip_prefix("P ") {
                let mut fields = raw.split_whitespace();
                let bytes = fields
                    .next()
                    .and_then(|n| n.parse::<u64>().ok())
                    .unwrap_or(0);
                let total = fields
                    .next()
                    .and_then(|n| n.parse::<f64>().ok())
                    .map(|n| n as u64);
                let track = fields.next().unwrap_or("");
                if track != last_track {
                    previous += current;
                    last_track = track.to_owned();
                }
                current = bytes;
                if previous + current > MAX_VIDEO {
                    bail!("视频超过 2 GiB，已停止下载");
                }
                jobs.update(
                    id,
                    json!({"stage":"downloading","bytes":bytes,"total":total,"previous":previous}),
                    false,
                );
            } else if line.starts_with("M ") {
                jobs.update(id, json!({"stage":"merging"}), false);
            } else if line == "F mp4" {
                ready = true;
            }
        }
        let exit = child.wait().await.context("视频下载中断")?;
        if !exit.success() || !ready {
            let msg = fs::read_to_string(dir.0.join("diagnostics")).unwrap_or_default();
            bail!("{}", download_error(&msg));
        }
        Ok(title)
    };
    let result = tokio::time::timeout(Duration::from_secs(1800), task)
        .await
        .context("视频采集超时，请稍后重试")
        .and_then(|result| result);
    if result.is_err() {
        // The standalone downloader can also be running an FFmpeg child.
        #[cfg(target_os = "macos")]
        if let Some(pid) = child.id() {
            // SAFETY: child has a private process group and has not been reaped.
            unsafe {
                libc::kill(-(pid as i32), libc::SIGKILL);
            }
        }
        let _ = child.kill().await;
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn download_diagnostics_are_actionable_and_private() {
        for (detail, expected) in [
            ("HTTP Error 429: Too Many Requests", "频率"),
            (
                "Unable to download JSON metadata: HTTP Error 403",
                "拒绝访问",
            ),
            ("HTTP Error 404", "已失效"),
            ("Media #2 is not a video", "附件序号"),
            ("Please sign in", "登录"),
            ("Connection timed out", "超时"),
            ("Postprocessing: No space left on device", "空间不足"),
            ("unknown", "未取得完整视频"),
        ] {
            let message = download_error(&format!("{detail} https://example.com/?secret"));
            assert!(message.contains(expected), "{message}");
            assert!(!message.contains("secret"));
        }
    }

    #[test]
    fn only_video_pages_reach_downloader() {
        for raw in [
            "https://x.com/example/status/123/video/2",
            "https://youtu.be/abC",
            "https://www.youtube.com/watch?v=foo&list=bar",
            "https://www.instagram.com/reel/abc/",
            "https://b23.tv/X",
            "https://www.bilibili.com/vi/video/BV123",
            "https://vm.tiktok.com/ab/",
            "https://www.facebook.com/share/v/abc/",
        ] {
            assert!(platform(&Url::parse(raw).unwrap()).is_some(), "{raw}");
        }
        for raw in [
            "https://x.com/example/status/123/photo/1",
            "https://x.com/example/status/123/video/9",
            "http://localhost/watch?v=x",
            "https://www.youtube.com.evil.test/watch?v=x",
            "https://user:pw@youtube.com/watch?v=x",
            "https://youtube.com:8443/watch?v=x",
            "https://www.youtube.com/playlist?list=x",
            "file:///tmp/movie.mp4",
            "https://example.org/video/2",
        ] {
            assert!(platform(&Url::parse(raw).unwrap()).is_none(), "{raw}");
        }
    }
}
