use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::OnceLock;

use anyhow::{Context, Result, bail};
use serde::Deserialize;

/// Basic stream information gathered through `ffprobe`.
#[derive(Debug, Clone, Default)]
pub struct VideoProbe {
    pub width: u32,
    pub height: u32,
    pub duration_ms: Option<u64>,
    pub fps: Option<f32>,
}

/// Resolves an ffmpeg-family binary: `$LUMINA_FFMPEG_DIR/<name>`, then bundled tools, then Homebrew
/// (Apple Silicon + Intel) locations, then plain `$PATH` lookup.
pub fn resolve_tool(name: &str) -> PathBuf {
    if let Ok(dir) = std::env::var("LUMINA_FFMPEG_DIR") {
        let candidate = Path::new(&dir).join(name);
        if candidate.exists() {
            return candidate;
        }
    }
    if let Some(path) = std::env::current_exe()
        .ok()
        .and_then(|exe| {
            Some(
                exe.parent()?
                    .parent()?
                    .join("Resources/video-tools")
                    .join(name),
            )
        })
        .filter(|path| path.is_file())
    {
        return path;
    }
    for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
        let candidate = Path::new(dir).join(name);
        if candidate.exists() {
            return candidate;
        }
    }
    PathBuf::from(name)
}

fn ffmpeg_bin() -> &'static Path {
    static BIN: OnceLock<PathBuf> = OnceLock::new();
    BIN.get_or_init(|| resolve_tool("ffmpeg"))
}

fn ffprobe_bin() -> &'static Path {
    static BIN: OnceLock<PathBuf> = OnceLock::new();
    BIN.get_or_init(|| resolve_tool("ffprobe"))
}

/// Builds a quiet, non-interactive ffmpeg command.
///
/// `stdin` is detached on purpose: in `--mcp` mode the server's stdin carries JSON-RPC,
/// and an inheriting ffmpeg would swallow protocol messages. stdout is discarded so it
/// can never corrupt the MCP stream either.
fn ffmpeg() -> Command {
    let mut cmd = Command::new(ffmpeg_bin());
    cmd.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-y"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    cmd
}

fn run(mut cmd: Command, what: &str) -> Result<()> {
    let output = cmd
        .output()
        .with_context(|| format!("failed to spawn {what}"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        bail!("{what} failed ({}): {}", output.status, stderr.trim());
    }
    Ok(())
}

#[derive(Deserialize)]
struct ProbeOutput {
    #[serde(default)]
    streams: Vec<ProbeStream>,
    format: Option<ProbeFormat>,
}

#[derive(Deserialize)]
struct ProbeStream {
    width: Option<u32>,
    height: Option<u32>,
    avg_frame_rate: Option<String>,
    r_frame_rate: Option<String>,
    duration: Option<String>,
    #[serde(default)]
    side_data_list: Vec<SideData>,
}

#[derive(Deserialize)]
struct SideData {
    rotation: Option<i32>,
}

#[derive(Deserialize)]
struct ProbeFormat {
    duration: Option<String>,
}

fn parse_rate(rate: &str) -> Option<f32> {
    let (num, den) = rate.split_once('/').unwrap_or((rate, "1"));
    let num: f32 = num.parse().ok()?;
    let den: f32 = den.parse().ok()?;
    (den > 0.0 && num > 0.0)
        .then(|| num / den)
        .filter(|rate| rate.is_finite() && *rate > 0.0)
}

/// Reads dimensions, duration and frame rate of the first video stream.
pub fn probe(video_path: &Path) -> Result<VideoProbe> {
    let output = Command::new(ffprobe_bin())
        .args([
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,avg_frame_rate,r_frame_rate,duration:stream_side_data=rotation:format=duration",
            "-of",
            "json",
        ])
        .arg(video_path)
        .stdin(Stdio::null())
        .stderr(Stdio::piped())
        .output()
        .context("failed to spawn ffprobe")?;
    if !output.status.success() {
        bail!(
            "ffprobe failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }

    let parsed: ProbeOutput =
        serde_json::from_slice(&output.stdout).context("invalid ffprobe output")?;
    let stream = parsed
        .streams
        .into_iter()
        .next()
        .context("no video stream found")?;
    let duration_secs = stream
        .duration
        .as_deref()
        .and_then(|d| d.parse::<f64>().ok())
        .or_else(|| {
            parsed
                .format
                .and_then(|f| f.duration)
                .and_then(|d| d.parse::<f64>().ok())
        })
        .filter(|d| d.is_finite() && *d > 0.0);

    let (mut width, mut height) = (stream.width.unwrap_or(0), stream.height.unwrap_or(0));
    if stream
        .side_data_list
        .iter()
        .any(|s| s.rotation.is_some_and(|r| r.rem_euclid(180) == 90))
    {
        std::mem::swap(&mut width, &mut height);
    }
    Ok(VideoProbe {
        width,
        height,
        duration_ms: duration_secs.map(|d| (d * 1000.0).round() as u64),
        fps: stream
            .avg_frame_rate
            .as_deref()
            .and_then(parse_rate)
            .or_else(|| stream.r_frame_rate.as_deref().and_then(parse_rate)),
    })
}

/// Generates an `N x 1` horizontal sprite sheet with frames spread evenly across the
/// whole clip, for smooth hover-scrubbing.
pub fn generate_scrub_sprite(
    video_path: &Path,
    output_jpg: &Path,
    frames: u32,
    duration_ms: Option<u64>,
) -> Result<()> {
    let frames = frames.clamp(4, 24);
    // Sample rate chosen so `frames` samples cover the full duration (fallback: 1 frame / 2 s).
    let fps = match duration_ms {
        Some(ms) if ms > 0 => f64::from(frames) / (ms as f64 / 1000.0),
        _ => 0.5,
    };
    let filter = format!("fps={fps:.6},scale=320:-2,tile={frames}x1");

    let mut cmd = ffmpeg();
    cmd.arg("-i")
        .arg(video_path)
        .args(["-frames:v", "1", "-vf", &filter, "-q:v", "4"])
        .arg(output_jpg);
    run(cmd, "ffmpeg sprite generation")
}

/// Extracts a single representative keyframe for thumbnail + VLM Agent tagging.
/// Seeks to ~10% of the clip (max 1 s) so very short clips still yield a frame.
pub fn extract_keyframe(
    video_path: &Path,
    output_jpg: &Path,
    duration_ms: Option<u64>,
) -> Result<()> {
    let seek_secs = duration_ms
        .map(|ms| (ms as f64 / 1000.0 * 0.1).min(1.0))
        .unwrap_or(0.0);

    let attempt = |seek: f64| {
        let mut cmd = ffmpeg();
        cmd.args(["-ss", &format!("{seek:.3}")])
            .arg("-i")
            .arg(video_path)
            .args([
                "-frames:v",
                "1",
                "-vf",
                "scale='min(960,iw)':-2",
                "-q:v",
                "3",
            ])
            .arg(output_jpg);
        run(cmd, "ffmpeg keyframe extraction")
    };

    attempt(seek_secs)?;
    // ffmpeg may "succeed" without writing a frame when seeking past the end.
    if !output_jpg.exists() && seek_secs > 0.0 {
        attempt(0.0)?;
    }
    if !output_jpg.exists() {
        bail!("ffmpeg produced no keyframe for {}", video_path.display());
    }
    Ok(())
}

/// Downloads an HLS/DASH manifest and remuxes its first video into a local MP4.
/// The caller is responsible for validating the URL and enforcing the output limit.
pub fn remux_url_to_mp4(input_url: &str, output_path: &Path, referer: Option<&str>) -> Result<()> {
    let mut cmd = ffmpeg();
    cmd.args([
        "-rw_timeout",
        "60000000",
        // Never allow ffmpeg to open local files or data URLs while importing
        // a remote playlist. Only network protocols needed by HLS/DASH remain.
        "-protocol_whitelist",
        "http,https,tcp,tls,crypto",
    ]);
    if let Some(referer) =
        referer.filter(|value| value.starts_with("http://") || value.starts_with("https://"))
    {
        cmd.args(["-headers", &format!("Referer: {referer}\r\n")]);
    }
    cmd.args([
        "-i",
        input_url,
        "-map",
        "0:v:0?",
        "-map",
        "0:a?",
        "-c",
        "copy",
        "-movflags",
        "+faststart",
        "-fs",
        "100M",
    ])
    .arg(output_path);
    run(cmd, "ffmpeg stream import")
}

#[cfg(test)]
mod tests {
    use super::parse_rate;

    #[test]
    fn parses_frame_rates() {
        assert_eq!(parse_rate("30/1"), Some(30.0));
        assert!((parse_rate("30000/1001").unwrap() - 29.97).abs() < 0.01);
        assert_eq!(parse_rate("0/0"), None);
    }
}
