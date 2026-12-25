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
        let meta = pending.commit(&lock(&self.lib)).map_err(storage_err)?;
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
        let lib = lock(&self.lib);
        let results = lib.search(&filter).map_err(storage_err)?;
        serde_json::to_string(&results).map_err(ser_err)
    }

    pub fn stats_json(&self) -> Result<String, LuminaError> {
        let lib = lock(&self.lib);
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
        let (thumb_path, context) = {
            let lib = lock(&self.lib);
            (
                lib.storage.thumbnail_path(&asset_id),
                TagContext::for_asset(&lib, &asset_id, TagMode::Suggest).map_err(storage_err)?,
            )
        };
        if !thumb_path.exists() {
            return Err(LuminaError::Storage {
                msg: format!("thumbnail not found for asset {asset_id}"),
            });
        }
        let cfg = AgentConfig::from_env();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| LuminaError::Agent { msg: e.to_string() })?;
        let proposal = rt
            .block_on(propose_tags_for_asset(
                &cfg,
                &asset_id,
                &thumb_path,
                &context,
            ))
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
