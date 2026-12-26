use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MediaKind {
    Image,
    Video,
    AnimatedImage,
    Other,
}

impl MediaKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            MediaKind::Image => "image",
            MediaKind::Video => "video",
            MediaKind::AnimatedImage => "animated_image",
            MediaKind::Other => "other",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ColorSwatch {
    pub hex: String,
    /// 0.0..=1.0 ratio of pixels matching this cluster
    pub ratio: f32,
}

/// Persisted as `<library>/assets/<ULID>/metadata.json`.
///
/// Every non-identity field carries `#[serde(default)]` so metadata written by older
/// (or newer, trimmed-down) versions keeps loading instead of silently disappearing
/// from the index.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AssetMetadata {
    pub id: String,
    pub filename: String,
    #[serde(default)]
    pub ext: String,
    pub kind: MediaKind,
    #[serde(default)]
    pub width: u32,
    #[serde(default)]
    pub height: u32,
    #[serde(default)]
    pub file_size: u64,
    /// SHA-256 of the original media bytes, used for import-time deduplication.
    #[serde(default)]
    pub content_hash: String,
    /// Perceptual 8x8 average hash used to catch re-encoded copies of images.
    #[serde(default)]
    pub visual_hash: String,
    /// Absolute path of media kept outside the library until explicitly migrated.
    #[serde(default)]
    pub external_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub external_owner: Option<String>,
    #[serde(default)]
    pub duration_ms: Option<u64>,
    #[serde(default)]
    pub fps: Option<f32>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub folders: Vec<String>,
    #[serde(default)]
    pub rating: u8,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub favorite: bool,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub source_url: Option<String>,
    /// Exact browser page URL at the time the asset was clipped (kept even when
    /// `source_url` resolves to a specific pin/tweet permalink).
    #[serde(default)]
    pub page_url: Option<String>,
    #[serde(default)]
    pub ocr_text: String,
    #[serde(default)]
    pub ai_caption: String,
    #[serde(default)]
    pub colors: Vec<ColorSwatch>,
    pub added_at: DateTime<Utc>,
    pub modified_at: DateTime<Utc>,
}

impl AssetMetadata {
    /// Adds a tag if it is non-empty (after trimming) and not already present.
    pub fn add_tag(&mut self, tag: &str) {
        let tag = tag.trim();
        if !tag.is_empty() && !self.tags.iter().any(|t| t == tag) {
            self.tags.push(tag.to_string());
        }
    }

    /// Lowercased haystack used for free-text matching (works for CJK, unlike FTS5 unicode61).
    pub fn search_text(&self) -> String {
        format!(
            "{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}",
            self.filename,
            self.tags.join(" "),
            self.folders.join(" "),
            self.notes,
            self.ocr_text,
            self.ai_caption,
            self.source_url.as_deref().unwrap_or(""),
            self.page_url.as_deref().unwrap_or("")
        )
        .to_lowercase()
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct SearchFilter {
    /// Free-text query. Whitespace-separated terms are AND-ed and matched as case-insensitive
    /// substrings against filename, tags, folders, notes, OCR text and AI caption.
    pub query: Option<String>,
    pub kind: Option<MediaKind>,
    pub include_tags: Vec<String>,
    pub exclude_tags: Vec<String>,
    pub folder: Option<String>,
    pub min_rating: Option<u8>,
    /// `#RRGGBB`; matches assets that contain a perceptually close dominant color.
    pub hex_color: Option<String>,
    /// Minimum pixel coverage (0.0..=1.0) of the matched color. Defaults to 0.05.
    pub min_color_ratio: Option<f32>,
    /// Only assets without any tag (the "待整理" inbox).
    pub untagged: bool,
    pub limit: Option<usize>,
    pub offset: Option<usize>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct AssetPatch {
    pub asset_id: String,
    pub add_tags: Vec<String>,
    pub remove_tags: Vec<String>,
    pub set_folders: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub add_existing_folder: Option<String>,
    pub set_ai_caption: Option<String>,
    pub set_rating: Option<u8>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub set_favorite: Option<bool>,
    pub set_notes: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChangeProposal {
    pub proposal_id: String,
    pub source: String,
    pub summary: String,
    pub created_at: DateTime<Utc>,
    pub patches: Vec<AssetPatch>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UndoRecord {
    pub batch_id: String,
    pub summary: String,
    pub applied_at: DateTime<Utc>,
    pub previous_states: Vec<AssetMetadata>,
}

/// Parses `#RRGGBB` / `RRGGBB` into an RGB triple.
pub fn parse_hex_color(hex: &str) -> Option<(u8, u8, u8)> {
    let s = hex.trim().trim_start_matches('#');
    if s.len() != 6 || !s.is_ascii() {
        return None;
    }
    let r = u8::from_str_radix(&s[0..2], 16).ok()?;
    let g = u8::from_str_radix(&s[2..4], 16).ok()?;
    let b = u8::from_str_radix(&s[4..6], 16).ok()?;
    Some((r, g, b))
}
