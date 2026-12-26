pub mod color;
pub mod video;

use std::path::Path;
use std::process::{Command, Stdio};

use anyhow::{Context, Result};
use image::{DynamicImage, ImageDecoder, ImageFormat, ImageReader, Rgb, RgbImage};
use lumina_core::models::{AssetMetadata, MediaKind};
use lumina_core::storage::LibraryStorage;

const THUMB_MAX: u32 = 640;
pub const SPRITE_FRAMES: u32 = 10;
const TOP_COLORS: usize = 5;

fn decode_oriented(path: &Path) -> Result<DynamicImage> {
    let mut decoder = ImageReader::open(path)?
        .with_guessed_format()?
        .into_decoder()?;
    image::Limits::default().reserve(decoder.total_bytes())?;
    let orientation = decoder
        .orientation()
        .unwrap_or(image::metadata::Orientation::NoTransforms);
    let mut img = DynamicImage::from_decoder(decoder)?;
    img.apply_orientation(orientation);
    Ok(img)
}

/// Other formats may require a platform decoder unavailable on this host.
pub fn valid_image_dimensions(meta: &AssetMetadata) -> bool {
    !matches!(
        meta.ext.as_str(),
        "png" | "jpg" | "jpeg" | "gif" | "webp" | "bmp" | "tiff" | "tif"
    ) || (meta.width != 0 && meta.height != 0)
}

/// A cold client needs just the preview. Do not re-probe, cluster colors or
/// generate a full sprite when the source metadata already exists.
pub fn preview(source: &Path, meta: &AssetMetadata, out: &Path) -> Result<()> {
    match meta.kind {
        MediaKind::Video => video::extract_keyframe(source, out, meta.duration_ms),
        MediaKind::Image | MediaKind::AnimatedImage => match decode_oriented(source) {
            Ok(img) => save_jpeg_thumbnail(&img, out),
            Err(_) => sips_thumbnail(source, out).map(|_| ()),
        },
        _ => anyhow::bail!("不支持的预览格式"),
    }
}

/// Enriches a newly imported asset with dimensions, thumbnail, dominant colors, or video
/// metadata + scrub sprite. Never fails hard: every step is best-effort and problems are
/// returned as human-readable warnings so a single bad file cannot block an import.
pub fn process_asset(
    meta: &mut AssetMetadata,
    file_path: &Path,
    thumb_path: &Path,
    sprite_path: &Path,
) -> Vec<String> {
    let mut warnings = Vec::new();
    match meta.kind {
        MediaKind::Image | MediaKind::AnimatedImage => match decode_oriented(file_path) {
            Ok(img) => {
                meta.width = img.width();
                meta.height = img.height();
                meta.visual_hash = visual_hash(&img);
                if let Err(e) = save_jpeg_thumbnail(&img, thumb_path) {
                    warnings.push(format!("thumbnail: {e:#}"));
                }
                meta.colors = color::dominant_colors(&img, TOP_COLORS);
            }
            // HEIC / PSD / RAW / SVG are not decodable by the `image` crate; on macOS
            // fall back to the system `sips` tool (ImageIO), which handles all of them.
            Err(decode_err) => match sips_thumbnail(file_path, thumb_path) {
                Ok((w, h)) => {
                    meta.width = w;
                    meta.height = h;
                    analyze_preview(meta, thumb_path);
                }
                Err(sips_err) => warnings.push(format!("decode: {decode_err}; sips: {sips_err:#}")),
            },
        },
        MediaKind::Video => {
            match video::probe(file_path) {
                Ok(p) => {
                    meta.width = p.width;
                    meta.height = p.height;
                    meta.duration_ms = p.duration_ms;
                    meta.fps = p.fps;
                }
                Err(e) => warnings.push(format!("probe: {e:#}")),
            }
            if let Err(e) = video::extract_keyframe(file_path, thumb_path, meta.duration_ms) {
                warnings.push(format!("keyframe: {e:#}"));
            }
            if let Err(e) = video::generate_scrub_sprite(
                file_path,
                sprite_path,
                SPRITE_FRAMES,
                meta.duration_ms,
            ) {
                warnings.push(format!("sprite: {e:#}"));
            }
            analyze_preview(meta, thumb_path);
        }
        MediaKind::Other => {}
    }
    warnings
}

fn analyze_preview(meta: &mut AssetMetadata, path: &Path) {
    if let Ok(img) = image::open(path) {
        meta.colors = color::dominant_colors(&img, TOP_COLORS);
        meta.visual_hash = visual_hash(&img);
    }
}

/// Computes a compact average hash. It is intentionally dimension-independent
/// and tolerant of JPEG/WebP recompression while remaining conservative enough
/// for simple graphic assets.
fn visual_hash(img: &DynamicImage) -> String {
    let gray = img.thumbnail_exact(8, 8).to_luma8();
    let sum: u32 = gray.pixels().map(|p| u32::from(p[0])).sum();
    let average = sum / 64;
    let mut hash = 0u64;
    for (index, pixel) in gray.pixels().enumerate() {
        if u32::from(pixel[0]) >= average {
            hash |= 1u64 << index;
        }
    }
    format!("{hash:016x}")
}

/// Runs [`process_asset`] for a freshly imported asset and persists its metadata.
/// Warnings are logged to stderr (never stdout, which carries MCP JSON-RPC).
pub fn enrich_and_save(
    storage: &LibraryStorage,
    meta: &mut AssetMetadata,
    file_path: &Path,
) -> Result<()> {
    enrich(storage, meta, file_path);
    storage.write_metadata(meta)
}

pub fn enrich(storage: &LibraryStorage, meta: &mut AssetMetadata, file_path: &Path) {
    let thumb = storage.thumbnail_path(&meta.id);
    let sprite = storage.sprite_path(&meta.id);
    for warning in process_asset(meta, file_path, &thumb, &sprite) {
        eprintln!("lumina: {} ({}): {warning}", meta.filename, meta.id);
    }
}

/// Copies a local file into the library, extracts media info and writes `metadata.json`.
/// The caller is responsible for updating the search index.
pub fn import_path(storage: &LibraryStorage, source: &Path) -> Result<AssetMetadata> {
    let (mut meta, dest) = storage.import_file(source)?;
    enrich_and_save(storage, &mut meta, &dest)?;
    Ok(meta)
}

/// JPEG has no alpha channel: composite transparent images onto white instead of the
/// encoder rejecting RGBA (or turning transparent areas black).
fn save_jpeg_thumbnail(img: &DynamicImage, thumb_path: &Path) -> Result<()> {
    let resized;
    let thumb = if img.width() > THUMB_MAX || img.height() > THUMB_MAX {
        resized = img.thumbnail(THUMB_MAX, THUMB_MAX);
        &resized
    } else {
        img
    };
    let rgb: RgbImage = if thumb.color().has_alpha() {
        let rgba = thumb.to_rgba8();
        RgbImage::from_fn(rgba.width(), rgba.height(), |x, y| {
            let [r, g, b, a] = rgba.get_pixel(x, y).0;
            let a = u16::from(a);
            let blend = |c: u8| ((u16::from(c) * a + 255 * (255 - a)) / 255) as u8;
            Rgb([blend(r), blend(g), blend(b)])
        })
    } else {
        thumb.to_rgb8()
    };
    rgb.save_with_format(thumb_path, ImageFormat::Jpeg)
        .with_context(|| format!("failed to write {}", thumb_path.display()))
}

/// macOS-only fallback via `sips`: writes a JPEG thumbnail and returns original dimensions.
fn sips_thumbnail(file_path: &Path, thumb_path: &Path) -> Result<(u32, u32)> {
    if !cfg!(target_os = "macos") {
        anyhow::bail!("sips is only available on macOS");
    }
    let info = Command::new("/usr/bin/sips")
        .args(["-g", "pixelWidth", "-g", "pixelHeight"])
        .arg(file_path)
        .stdin(Stdio::null())
        .output()
        .context("failed to spawn sips")?;
    let text = String::from_utf8_lossy(&info.stdout);
    let read = |key: &str| {
        text.lines()
            .find_map(|l| l.trim().strip_prefix(key))
            .and_then(|v| v.trim().parse::<u32>().ok())
    };
    let (Some(w), Some(h)) = (read("pixelWidth:"), read("pixelHeight:")) else {
        anyhow::bail!("sips could not read dimensions");
    };

    let status = Command::new("/usr/bin/sips")
        .args(["-s", "format", "jpeg", "-Z", &THUMB_MAX.to_string()])
        .arg(file_path)
        .arg("--out")
        .arg(thumb_path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .context("failed to spawn sips")?;
    if !status.success() || !thumb_path.exists() {
        anyhow::bail!("sips thumbnail conversion failed");
    }
    Ok((w, h))
}
