use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

use lumina_agent::tagger::{AgentConfig, TagContext, TagMode, propose_tags_for_asset};
use lumina_core::LuminaLibrary;
use lumina_core::models::{ChangeProposal, SearchFilter};
use lumina_core::storage::validate_asset_id;
use serde_json::json;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum LuminaError {
    #[error("Storage error: {msg}")]
    Storage { msg: String },
    #[error("Serialization error: {msg}")]
    Serialization { msg: String },
    #[error("Invalid input: {msg}")]
    InvalidInput { msg: String },
    #[error("Agent error: {msg}")]
    Agent { msg: String },
}

#[derive(uniffi::Object)]
pub struct LuminaEngine {
    lib: Mutex<LuminaLibrary>,
}

fn lock(lib: &Mutex<LuminaLibrary>) -> MutexGuard<'_, LuminaLibrary> {
    lib.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn storage_err(e: impl std::fmt::Display) -> LuminaError {
    LuminaError::Storage { msg: e.to_string() }
}

fn ser_err(e: impl std::fmt::Display) -> LuminaError {
    LuminaError::Serialization { msg: e.to_string() }
}

#[uniffi::export]
impl LuminaEngine {
    #[uniffi::constructor]
    pub fn open(library_path: String) -> Result<Self, LuminaError> {
        let lib = LuminaLibrary::open(PathBuf::from(library_path)).map_err(storage_err)?;
        Ok(Self {
            lib: Mutex::new(lib),
        })
    }

    #[uniffi::constructor]
    pub fn open_with_cache(library_path: String, cache_path: String) -> Result<Self, LuminaError> {
        let lib =
            LuminaLibrary::open_with_cache(PathBuf::from(library_path), PathBuf::from(cache_path))
                .map_err(storage_err)?;
        Ok(Self {
            lib: Mutex::new(lib),
        })
    }

    pub fn import_file(&self, source_path: String) -> Result<String, LuminaError> {
        let path = Path::new(&source_path);
        if !path.is_file() {
            return Err(LuminaError::InvalidInput {
                msg: format!("not a readable file: {source_path}"),
            });
        }
        let storage = lock(&self.lib).storage.clone();
        let mut pending = storage.prepare_file(path).map_err(storage_err)?;
        lumina_media::enrich(&storage, &mut pending.meta, &pending.path);
        if !lumina_media::valid_image_dimensions(&pending.meta) {
            return Err(LuminaError::InvalidInput {
                msg: "图片内容无法解码".into(),
            });
        }
        let meta = pending.commit(&mut lock(&self.lib)).map_err(storage_err)?;
        serde_json::to_string(&meta).map_err(ser_err)
    }

    pub fn get_asset_json(&self, asset_id: String) -> Result<String, LuminaError> {
        validate_asset_id(&asset_id)
            .map_err(|e| LuminaError::InvalidInput { msg: e.to_string() })?;
        let lib = lock(&self.lib);
        let meta = lib.get(&asset_id).map_err(storage_err)?;
        serde_json::to_string(&meta).map_err(ser_err)
    }

    pub fn delete_asset(&self, asset_id: String) -> Result<(), LuminaError> {
        validate_asset_id(&asset_id)
            .map_err(|e| LuminaError::InvalidInput { msg: e.to_string() })?;
        let mut lib = lock(&self.lib);
        lib.delete(&asset_id).map_err(storage_err)
    }

    pub fn thumbnail_path(&self, asset_id: String) -> Result<String, LuminaError> {
        validate_asset_id(&asset_id)
            .map_err(|e| LuminaError::InvalidInput { msg: e.to_string() })?;
        let lib = lock(&self.lib);
        Ok(lib
            .storage
            .thumbnail_path(&asset_id)
            .to_string_lossy()
            .into_owned())
    }

    pub fn original_path(&self, asset_id: String) -> Result<String, LuminaError> {
        validate_asset_id(&asset_id)
            .map_err(|e| LuminaError::InvalidInput { msg: e.to_string() })?;
        let lib = lock(&self.lib);
        let meta = lib.get(&asset_id).map_err(storage_err)?;
        Ok(lib
            .storage
            .original_path(&meta)
            .to_string_lossy()
            .into_owned())
    }

    pub fn search_json(&self, filter_json: String) -> Result<String, LuminaError> {
        let filter: SearchFilter = serde_json::from_str(&filter_json).map_err(ser_err)?;
        let mut lib = lock(&self.lib);
        lib.refresh_if_changed().map_err(storage_err)?;
        let results = lib.search(&filter).map_err(storage_err)?;
        drop(lib);
        serde_json::to_string(&results).map_err(ser_err)
    }

    pub fn stats_json(&self) -> Result<String, LuminaError> {
        let mut lib = lock(&self.lib);
        lib.refresh_if_changed().map_err(storage_err)?;
        let total = lib.index.count().map_err(storage_err)?;
        let folders = lib.list_folders().map_err(storage_err)?;
        let tags = lib.index.tag_counts().map_err(storage_err)?;
        let payload = json!({
            "total_assets": total,
            "folders": folders.into_iter().map(|(name, count)| json!({ "name": name, "count": count })).collect::<Vec<_>>(),
            "tags": tags.into_iter().map(|(name, count)| json!({ "name": name, "count": count })).collect::<Vec<_>>(),
            "can_undo": lib.can_undo(),
        });
        serde_json::to_string(&payload).map_err(ser_err)
    }

    pub fn rebuild_index(&self) -> Result<u64, LuminaError> {
        let mut lib = lock(&self.lib);
        lib.rebuild_index().map(|n| n as u64).map_err(storage_err)
    }

    pub fn propose_tags_json(&self, asset_id: String) -> Result<String, LuminaError> {
        validate_asset_id(&asset_id)
            .map_err(|e| LuminaError::InvalidInput { msg: e.to_string() })?;
        let (asset, storage, context) = {
            let lib = lock(&self.lib);
            let asset = lib.get(&asset_id).map_err(storage_err)?;
            let context =
                TagContext::from_asset(&lib, &asset, TagMode::Suggest).map_err(storage_err)?;
            (asset, lib.storage.clone(), context)
        };
        let cfg = AgentConfig::from_env();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| LuminaError::Agent { msg: e.to_string() })?;
        let proposal = rt
            .block_on(propose_tags_for_asset(&cfg, &asset, &storage, &context))
            .map_err(|e| LuminaError::Agent {
                msg: format!("{e:#}"),
            })?;
        serde_json::to_string(&proposal).map_err(ser_err)
    }

    pub fn apply_proposal_json(&self, proposal_json: String) -> Result<String, LuminaError> {
        let proposal: ChangeProposal = serde_json::from_str(&proposal_json).map_err(ser_err)?;
        let mut lib = lock(&self.lib);
        let record = lib.apply_proposal(&proposal).map_err(storage_err)?;
        serde_json::to_string(&record).map_err(ser_err)
    }

    pub fn undo_last(&self) -> Result<Option<String>, LuminaError> {
        let mut lib = lock(&self.lib);
        lib.undo_last().map_err(storage_err)
    }

    pub fn can_undo(&self) -> bool {
        lock(&self.lib).can_undo()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn two_engines_share_imports_without_duplicating_files() {
        let root = std::env::temp_dir().join(format!("lumina-ffi-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let open = |cache: &str| {
            LuminaEngine::open_with_cache(
                root.join("lib").to_string_lossy().into_owned(),
                root.join(cache).to_string_lossy().into_owned(),
            )
            .unwrap()
        };
        let a = open("a");
        let b = open("b");
        let source = root.join("sample.bmp");
        // A single 24-bit pixel with a padded scanline.
        let mut bmp = [0u8; 58];
        bmp[..2].copy_from_slice(b"BM");
        for (offset, value) in [
            (2, 58),
            (10, 54),
            (14, 40),
            (18, 1),
            (22, 1),
            (26, 1),
            (28, 24),
            (54, 255),
        ] {
            bmp[offset] = value;
        }
        fs::write(&source, bmp).unwrap();
        let import = |engine: &LuminaEngine| {
            let json = engine
                .import_file(source.to_string_lossy().into_owned())
                .unwrap();
            serde_json::from_str::<serde_json::Value>(&json).unwrap()["id"]
                .as_str()
                .unwrap()
                .to_owned()
        };
        let id = import(&a);
        let search = b.search_json("{}".into()).unwrap();
        assert!(search.contains(&id));
        assert_eq!(id, import(&b));
        assert_eq!(fs::read_dir(root.join("lib/assets")).unwrap().count(), 1);
        b.delete_asset(id).unwrap();
        let stats = serde_json::from_str::<serde_json::Value>(&a.stats_json().unwrap()).unwrap();
        assert_eq!(stats["total_assets"], 0);
        assert!(source.exists());
        fs::remove_dir_all(root).unwrap();
    }
}
