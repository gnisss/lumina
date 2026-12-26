use std::sync::{Arc, Mutex};

use anyhow::{Context, Result, ensure};
use lumina_core::LuminaLibrary;
use lumina_core::models::{AssetMetadata, MediaKind, SearchFilter};
use lumina_core::storage::{LibraryStorage, validate_asset_id};
use serde::Deserialize;
use serde_json::{Value, json};

use super::page::{MAX_ITEMS, Page};
use super::{clip, public_error};
use crate::lock;

#[derive(Deserialize, Default, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Detail {
    Id,
    #[default]
    Summary,
    Full,
}

#[derive(Deserialize, Default, PartialEq, Clone, Copy)]
#[serde(rename_all = "snake_case")]
enum Media {
    #[default]
    None,
    Original,
    Thumbnail,
    Sprite,
    All,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct Options {
    detail: Detail,
    fields: Option<Vec<String>>,
    media: Media,
}

impl Options {
    fn id_only(&self) -> bool {
        self.fields
            .as_ref()
            .map_or(self.detail == Detail::Id, |fields| {
                fields.iter().all(|f| f == "id")
            })
    }

    fn project(&self, meta: &AssetMetadata) -> Result<Value> {
        if self.id_only() {
            return Ok(json!({"id":meta.id}));
        }
        if let Some(fields) = &self.fields {
            let mut all = serde_json::to_value(meta)?;
            let mut result = json!({"id":meta.id});
            for key in fields {
                if key == "favorite" {
                    result[key] = json!(meta.favorite);
                } else if key == "external_owner" {
                    result[key] = json!(meta.external_owner);
                } else if result.get(key).is_none() {
                    result[key] = all
                        .get_mut(key)
                        .with_context(|| format!("未知素材字段 {}", clip(key, 48)))?
                        .take();
                }
            }
            return Ok(result);
        }
        if self.detail == Detail::Full {
            return Ok(serde_json::to_value(meta)?);
        }
        let mut out = json!({"id":meta.id,"kind":meta.kind,"filename":meta.filename});
        if !meta.tags.is_empty() {
            out["tags"] = json!(
                meta.tags
                    .iter()
                    .take(4)
                    .map(|tag| clip(tag, 32))
                    .collect::<Vec<_>>()
            );
        }
        if !meta.ai_caption.trim().is_empty() {
            out["ai_caption"] = json!(clip(meta.ai_caption.trim(), 60));
        }
        if meta.kind == MediaKind::Video {
            if meta.width != 0 && meta.height != 0 {
                out["width"] = json!(meta.width);
                out["height"] = json!(meta.height);
            }
            if let Some(ms) = meta.duration_ms {
                out["duration_ms"] = json!(ms);
            }
        }
        Ok(out)
    }
}

pub(super) fn search(args: &Value, lib: &Arc<Mutex<LuminaLibrary>>) -> Result<Value> {
    let page = Page::new(args, 10)?;
    let options: Options = serde_json::from_value(args.clone())?;
    ensure!(
        options.media == Media::None,
        "请通过 get_asset 获取文件路径"
    );
    let mut filter: SearchFilter =
        serde_json::from_value(args.clone()).context("检索条件格式有误")?;
    filter.limit = Some(page.limit + 1);
    let mut guard = lock(lib);
    guard.refresh_if_changed()?;
    if options.id_only() {
        let ids = guard.index.query_ids(&filter)?;
        drop(guard);
        return page.list("items", ids, |id| Ok(json!({"id":id})));
    }
    let rows = guard.search(&filter)?;
    drop(guard);
    page.list("items", rows, |meta| options.project(&meta))
}

pub(super) fn get(args: &Value, lib: &Arc<Mutex<LuminaLibrary>>) -> Result<Value> {
    let raw = args["asset_id"].as_str().context("请提供素材链接或 ID")?;
    let ids: Vec<_> = raw
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.strip_prefix("lumina://asset/").unwrap_or(s))
        .take(MAX_ITEMS + 1)
        .collect();
    ensure!(
        (1..=MAX_ITEMS).contains(&ids.len()),
        "请提供 1–500 条素材链接或 ID"
    );
    for id in &ids {
        validate_asset_id(id)?;
    }
    let options: Options = serde_json::from_value(args.clone())?;
    let mut page = Page::new(args, 10)?;
    // Bound expensive cold-cache video work separately from text-only reads.
    if matches!(options.media, Media::Thumbnail | Media::Sprite | Media::All) {
        page.limit = page.limit.min(10);
    }
    let mut guard = lock(lib);
    guard.refresh_if_changed()?;
    let storage = guard.storage.clone();
    let mut rows = Vec::new();
    for id in ids.iter().skip(page.offset).take(page.limit + 1) {
        let item = if rows.len() == page.limit {
            Ok(Value::Null)
        } else if options.id_only() {
            if guard.index.has_asset(id)? {
                Ok(json!({"id":id}))
            } else {
                Err(anyhow::anyhow!("当前库找不到该素材"))
            }
        } else {
            guard
                .index
                .indexed_asset(id)?
                .filter(|m| m.id == *id)
                .context("当前库找不到该素材")
                .and_then(|meta| options.project(&meta))
        };
        rows.push((*id, item));
    }
    drop(guard);
    let read = |id: &str, item: Result<Value>| -> Result<Value> {
        let mut out = json!({"metadata":item?});
        if options.media != Media::None {
            add_paths(&storage, id, options.media, &mut out)?;
        }
        Ok(out)
    };
    if ids.len() == 1 && page.offset == 0 {
        let (id, item) = rows.pop().context("无效的素材链接")?;
        return page.single(read(id, item)?);
    }
    page.list("items", rows, |(id, item)| {
        Ok(read(id, item).unwrap_or_else(|e| json!({"asset_id":id,"error":public_error(&e)})))
    })
}

fn add_paths(storage: &LibraryStorage, id: &str, media: Media, out: &mut Value) -> Result<()> {
    // Never derive a filesystem read from a cached filename or external path.
    let meta = storage.read_metadata(id)?;
    let thumbnail = storage.thumbnail_path(id);
    let sprite = storage.sprite_path(id);
    let file = matches!(media, Media::Original | Media::All);
    let thumb = matches!(media, Media::Thumbnail | Media::All);
    let video = matches!(media, Media::Sprite | Media::All) && meta.kind == MediaKind::Video;
    let mut need_thumb = thumb && !thumbnail.is_file();
    let mut need_sprite = video && !sprite.is_file();
    if file || need_thumb || need_sprite {
        let original = storage.verified_original(&meta)?;
        if file {
            out["file_exists"] = json!(original.try_exists()?);
            out["file_path"] = json!(original);
        }
        if need_thumb {
            need_thumb = crate::http_api::cache_preview(storage, &meta, &original, false).is_err();
        }
        if need_sprite {
            need_sprite = crate::http_api::cache_preview(storage, &meta, &original, true).is_err();
        }
    }
    if thumb {
        out["thumbnail_path"] = json!((!need_thumb).then_some(thumbnail));
    }
    if media == Media::Sprite || media == Media::All {
        out["sprite_path"] = json!((video && !need_sprite).then_some(sprite));
    }
    if need_thumb || need_sprite {
        out["preview_error"] = json!("预览生成失败，请检查原件可用性");
    }
    Ok(())
}
