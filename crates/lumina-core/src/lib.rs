pub mod index;
pub mod models;
pub mod storage;
pub mod vector;

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::PathBuf;

use anyhow::{Result, bail};
use chrono::Utc;
use ulid::Ulid;

use crate::index::LibraryIndex;
use crate::models::{AssetMetadata, AssetPatch, ChangeProposal, SearchFilter, UndoRecord};
use crate::storage::{LibrarySourceSignature, LibraryStorage, SourceChange, sha256_file};
use crate::vector::VectorIndex;

/// Upper bound of in-memory undo history (oldest entries are dropped first).
const MAX_UNDO_DEPTH: usize = 100;

/// Hash the completed upload without blocking the library's HTTP mutex.
pub struct VerifiedMigration {
    path: PathBuf,
    size: u64,
    hash: String,
    modified: std::time::SystemTime,
}

impl VerifiedMigration {
    pub fn read(path: &std::path::Path) -> Result<Self> {
        let metadata = path.symlink_metadata()?;
        if !metadata.is_file() || path.extension() != Some("migration".as_ref()) {
            bail!("无效的迁移暂存文件");
        }
        Ok(Self {
            path: path.into(),
            size: metadata.len(),
            hash: sha256_file(path)?,
            modified: metadata.modified()?,
        })
    }
}

pub struct LuminaLibrary {
    pub storage: LibraryStorage,
    pub index: LibraryIndex,
    pub vectors: VectorIndex,
    undo_stack: Vec<UndoFrame>,
    source_signature: LibrarySourceSignature,
    change_cursor: u64,
    generation: Ulid,
    checkpoint_key: Option<String>,
}

#[derive(serde::Serialize, serde::Deserialize)]
struct Checkpoint {
    library: String,
    signature: LibrarySourceSignature,
    anchor: [u8; 28],
}

struct UndoFrame {
    agent_batch: Option<String>,
    record: UndoRecord,
    applied: Vec<AssetMetadata>,
}

/// Each connected MCP client owns its history, even when sharing the App's index.
#[derive(Default)]
pub struct SessionHistory(Vec<UndoFrame>);

impl SessionHistory {
    pub fn latest(&self) -> Option<&UndoRecord> {
        self.0.last().map(|f| &f.record)
    }

    pub fn apply(
        &mut self,
        lib: &mut LuminaLibrary,
        proposal: &ChangeProposal,
    ) -> Result<&UndoRecord> {
        let frame = lib.commit_changes(proposal, false)?;
        push_frame(&mut self.0, frame);
        Ok(&self.0.last().expect("just pushed").record)
    }

    pub fn undo(
        &mut self,
        lib: &LuminaLibrary,
        expected: Option<&str>,
    ) -> Result<Option<UndoRecord>> {
        if expected.is_some() && self.latest().map(|r| r.batch_id.as_str()) != expected {
            bail!("撤销编号与本会话最近一次修改不符");
        }
        if let Some(frame) = self.0.last() {
            lib.restore_frame(frame)?;
        }
        Ok(self.0.pop().map(|f| f.record))
    }
}

fn push_frame(stack: &mut Vec<UndoFrame>, frame: UndoFrame) {
    stack.push(frame);
    if stack.len() > MAX_UNDO_DEPTH {
        stack.drain(..stack.len() - MAX_UNDO_DEPTH);
    }
}

impl LuminaLibrary {
    pub fn open(root: impl Into<PathBuf>) -> Result<Self> {
        let storage = LibraryStorage::open(root)?;
        Self::from_storage(storage)
    }

    pub fn open_with_cache(
        root: impl Into<PathBuf>,
        cache_root: impl Into<PathBuf>,
    ) -> Result<Self> {
        let storage = LibraryStorage::open_with_cache(root, cache_root)?;
        Self::from_storage(storage)
    }

    fn from_storage(storage: LibraryStorage) -> Result<Self> {
        Self::load(storage, None)
    }

    /// Standalone MCP only. Keep this disposable index separate from the App
    /// and from any other library configured to use the same cache directory.
    pub fn open_mcp_cached(root: PathBuf, cache: PathBuf) -> Result<Self> {
        use sha2::{Digest, Sha256};
        let canonical = root.canonicalize()?;
        let key = format!(
            "{:x}",
            Sha256::digest(canonical.as_os_str().as_encoded_bytes())
        );
        let storage = LibraryStorage::open_with_cache(root, cache.join(format!("mcp-{key}")))?;
        Self::load(storage, Some(key))
    }

    fn load(storage: LibraryStorage, checkpoint_key: Option<String>) -> Result<Self> {
        let _writer = storage.lock_writes()?;
        let index = LibraryIndex::open(&storage.db_path())?;
        let saved = if let Some(key) = &checkpoint_key {
            let now = storage.source_signature()?;
            index
                .checkpoint()?
                .and_then(|s| serde_json::from_str::<Checkpoint>(&s).ok())
                .filter(|c| {
                    c.library == *key
                        && c.signature.changes_size >= 28
                        && c.signature.changes_size % 28 == 0
                        && c.signature.changes_size <= now.changes_size
                        && storage.journal_anchor(c.signature.changes_size).ok() == Some(c.anchor)
                })
        } else {
            None
        };
        let mut library = Self {
            storage,
            index,
            vectors: VectorIndex::default(),
            undo_stack: Vec::new(),
            source_signature: LibrarySourceSignature::default(),
            change_cursor: 0,
            generation: Ulid::new(),
            checkpoint_key,
        };
        if let Some(saved) = saved {
            library.source_signature = saved.signature;
            library.change_cursor = saved.signature.changes_size;
            if library.storage.source_signature()? == saved.signature {
                return Ok(library);
            }
            library.refresh_locked(false)?;
        } else {
            if library.checkpoint_key.is_some() {
                library.index.set_checkpoint(None)?;
            }
            let items = library.storage.scan_all_metadata()?;
            library.index.refresh(&items)?;
            library.source_signature = library.storage.source_signature()?;
            library.change_cursor = library.source_signature.changes_size;
        }
        library.save_checkpoint()?;
        Ok(library)
    }

    fn save_checkpoint(&self) -> Result<()> {
        let Some(key) = &self.checkpoint_key else {
            return Ok(());
        };
        if self.change_cursor < 28
            || !self.change_cursor.is_multiple_of(28)
            || self.change_cursor != self.source_signature.changes_size
        {
            return self.index.set_checkpoint(None);
        }
        let Ok(anchor) = self.storage.journal_anchor(self.change_cursor) else {
            return self.index.set_checkpoint(None);
        };
        self.index
            .set_checkpoint(Some(&serde_json::to_string(&Checkpoint {
                library: key.clone(),
                signature: self.source_signature,
                anchor,
            })?))
    }

    /// Rebuilds the SQLite cache from `metadata.json` files (the source of truth).
    pub fn rebuild_index(&mut self) -> Result<usize> {
        let _writer = self.storage.lock_writes()?;
        let items = self.storage.scan_all_metadata()?;
        self.index.rebuild(&items)?;
        self.source_signature = self.storage.source_signature()?;
        self.change_cursor = self.storage.changes_len()?;
        self.generation = Ulid::new();
        self.save_checkpoint()?;
        Ok(items.len())
    }

    /// Refreshes the in-memory SQLite index when another process has changed
    /// the source library on disk. Published changes use the shared log and
    /// only reread affected metadata. Older or externally edited libraries
    /// fall back to a complete scan.
    pub fn refresh_if_changed(&mut self) -> Result<bool> {
        let before = self.storage.source_signature()?;
        if before == self.source_signature {
            return Ok(false);
        }
        let _writer = self.storage.lock_writes()?;
        let changed = self.refresh_locked(false)?;
        self.save_checkpoint()?;
        Ok(changed)
    }

    // Import preparation itself creates an unpublished directory. While publishing,
    // only replay committed records, never rescan the entire share for this directory.
    fn refresh_locked(&mut self, publishing: bool) -> Result<bool> {
        let before = self.storage.source_signature()?;
        let asset_source_changed = before.assets_modified_ns
            != self.source_signature.assets_modified_ns
            || before.assets_size != self.source_signature.assets_size;
        let log_source_changed = before.changes_modified_ns
            != self.source_signature.changes_modified_ns
            || before.changes_size != self.source_signature.changes_size;
        let (next_cursor, changes, complete) =
            self.storage.read_changes_from(self.change_cursor)?;
        let reset = !complete
            || next_cursor < self.change_cursor
            || (log_source_changed && changes.is_empty());
        if !reset && !changes.is_empty() {
            self.apply_source_changes(&changes)?;
            self.change_cursor = next_cursor;
            self.source_signature = before;
            return Ok(true);
        }
        if !reset && (publishing || !asset_source_changed) {
            if !publishing {
                self.source_signature = before;
            }
            return Ok(false);
        }
        let items = self.storage.scan_all_metadata()?;
        let after = self.storage.source_signature()?;
        if before.changes_size != after.changes_size
            || before.changes_modified_ns != after.changes_modified_ns
        {
            bail!("共享库正在变化，请重试");
        }
        self.index.refresh(&items)?;
        self.source_signature = after;
        self.change_cursor = self.storage.changes_len()?;
        self.generation = Ulid::new();
        Ok(true)
    }

    pub fn revision(&self) -> String {
        format!("{}-{}", self.generation, self.change_cursor)
    }

    pub fn indexed_signature(&self) -> LibrarySourceSignature {
        self.source_signature
    }

    /// Never merge a delta from another server process, a rebuilt index, or a
    /// truncated journal. Fall back to the paginated snapshot in these cases.
    pub fn changed_ids(&self, since: &str) -> Result<Option<HashSet<String>>> {
        let Some((epoch, cursor)) = since.split_once('-') else {
            return Ok(None);
        };
        let Ok(cursor) = cursor.parse::<u64>() else {
            return Ok(None);
        };
        if epoch != self.generation.to_string()
            || cursor > self.change_cursor
            || self.change_cursor - cursor > 28 * 500
        {
            return Ok(None);
        }
        if cursor == self.change_cursor {
            return Ok(Some(HashSet::new()));
        }
        let _writer = self.storage.lock_writes()?;
        let (end, changes, complete) = self.storage.read_changes_from(cursor)?;
        if !complete || end != self.change_cursor || (end - cursor) != 28 * changes.len() as u64 {
            return Ok(None);
        }
        Ok(Some(changes.into_iter().map(|c| c.id).collect()))
    }

    fn apply_source_changes(&mut self, changes: &[SourceChange]) -> Result<()> {
        let mut latest = HashMap::new();
        for change in changes {
            latest.insert(change.id.as_str(), change.operation);
        }
        let mut updates = Vec::new();
        for id in latest.keys() {
            // Records describe an intent. A failed rename or crash can leave the
            // previous version in place, so always resolve from the source.
            if self.storage.metadata_path(id).try_exists()? {
                updates.push(self.storage.read_metadata(id)?);
            } else {
                self.index.remove(id)?;
                self.vectors.remove(id);
                self.storage.clear_previews(id);
            }
        }
        if !updates.is_empty() {
            self.index.with_upserts(&updates, || Ok(()))?;
        }
        Ok(())
    }

    pub fn search(&self, filter: &SearchFilter) -> Result<Vec<AssetMetadata>> {
        self.index.query(filter)
    }

    pub fn get(&self, id: &str) -> Result<AssetMetadata> {
        self.storage.read_metadata(id)
    }

    pub fn find_duplicate_by_hash(
        &self,
        hash: &str,
        exclude_id: Option<&str>,
    ) -> Result<Option<AssetMetadata>> {
        if hash.is_empty() {
            return Ok(None);
        }
        for item in self.index.hash_matches(hash)? {
            if exclude_id == Some(&item.id) {
                continue;
            }
            let Ok(meta) = self.get(&item.id) else {
                continue;
            };
            let path = self.storage.original_path(&meta);
            if !path.is_file() {
                continue;
            }
            if meta.external_path.is_some() || meta.content_hash.is_empty() {
                if sha256_file(&path).is_ok_and(|v| v == hash) {
                    return Ok(Some(meta));
                }
            } else if meta.content_hash == hash && fs::metadata(path)?.len() == meta.file_size {
                return Ok(Some(meta));
            }
        }
        Ok(None)
    }

    pub fn find_duplicate_for_import(
        &self,
        candidate: &AssetMetadata,
    ) -> Result<Option<AssetMetadata>> {
        if let Some(existing) = self.find_duplicate_by_hash(&candidate.content_hash, None)? {
            return Ok(Some(existing));
        }
        // A single frame cannot identify an animation. Flat art and low-information
        // hashes are also ambiguous, so require byte equality for these.
        let Ok(hash) = u64::from_str_radix(&candidate.visual_hash, 16) else {
            return Ok(None);
        };
        if candidate.kind != models::MediaKind::Image
            || !(8..=56).contains(&hash.count_ones())
            || candidate.colors.len() < 2
            || candidate.width == 0
            || candidate.height == 0
        {
            return Ok(None);
        }
        for id in self.index.visual_matches(candidate)? {
            let Ok(existing) = self.get(&id) else {
                continue;
            };
            if existing.id == candidate.id
                || existing.width < candidate.width
                || existing.height < candidate.height
                || existing.colors.len() < 2
            {
                continue;
            }
            let similar = |a: &AssetMetadata, b: &AssetMetadata| {
                a.colors.iter().filter(|c| c.ratio >= 0.05).all(|c| {
                    let Some(rgb) = models::parse_hex_color(&c.hex) else {
                        return false;
                    };
                    b.colors.iter().any(|d| {
                        (d.ratio - c.ratio).abs() < 0.08
                            && models::parse_hex_color(&d.hex).is_some_and(|other| {
                                rgb.0.abs_diff(other.0) <= 14
                                    && rgb.1.abs_diff(other.1) <= 14
                                    && rgb.2.abs_diff(other.2) <= 14
                            })
                    })
                })
            };
            let path = self.storage.original_path(&existing);
            if similar(candidate, &existing)
                && similar(&existing, candidate)
                && path.is_file()
                && (existing.external_path.is_none()
                    || sha256_file(&path).is_ok_and(|v| v == existing.content_hash))
            {
                return Ok(Some(existing));
            }
        }
        Ok(None)
    }

    pub fn migrate_external(&mut self, id: &str) -> Result<AssetMetadata> {
        let current = self.get(id)?;
        let source = PathBuf::from(
            current
                .external_path
                .as_ref()
                .ok_or_else(|| anyhow::anyhow!("已迁入素材库，请刷新"))?,
        );
        if current.external_owner.is_some() {
            bail!("请在来源设备迁移");
        }
        let staged = self
            .storage
            .asset_dir(id)
            .join(format!(".{}.migration", Ulid::new()));
        let result = (|| {
            fs::copy(&source, &staged)?;
            // Legacy references have no device identity. Only the owning
            // desktop client can retire a source after checking the receipt.
            let verified = VerifiedMigration::read(&staged)?;
            self.migrate_staged(id, verified, None)
        })();
        let _ = fs::remove_file(staged);
        result
    }

    /// The desktop client stages a stream in the asset directory. Verify the
    /// bytes on disk before taking the writer lock and rechecking ownership.
    pub fn migrate_staged(
        &mut self,
        id: &str,
        verified: VerifiedMigration,
        owner: Option<&str>,
    ) -> Result<AssetMetadata> {
        storage::validate_asset_id(id)?;
        let VerifiedMigration {
            path: staged,
            size,
            hash,
            modified,
        } = verified;
        let _writer = self.storage.lock_writes()?;
        let disk = staged.symlink_metadata()?;
        if staged.parent() != Some(self.storage.asset_dir(id).as_path())
            || !disk.is_file()
            || disk.len() != size
            || disk.modified()? != modified
        {
            bail!("无效或已变化的迁移暂存文件");
        }
        let current = self.get(id)?;
        if current.external_path.is_none() {
            bail!("已由其他窗口迁入，请刷新素材库");
        }
        if current.external_owner.is_some() && current.external_owner.as_deref() != owner {
            bail!("请在来源设备迁移");
        }
        if size == 0 || size != current.file_size || hash != current.content_hash {
            bail!("原文件已变化或传输不完整，已保留原文件");
        }
        let dest = self.storage.asset_dir(id).join(&current.filename);
        if dest.try_exists()? {
            // A prior process may have stopped between the two renames.
            if sha256_file(&dest)? != hash {
                bail!("库内存在不同的同名文件，已停止迁移");
            }
        } else {
            fs::rename(staged, &dest)?;
        }
        let mut next = current.clone();
        next.external_path = None;
        next.external_owner = None;
        next.modified_at = Utc::now();
        self.persist_batch(&[current], std::slice::from_ref(&next), None)?;
        Ok(next)
    }

    /// Persists metadata to disk and refreshes the index entry.
    pub fn save(&self, meta: &AssetMetadata) -> Result<()> {
        let _writer = self.storage.lock_writes()?;
        let original = self.get(&meta.id)?;
        self.persist_batch(&[original], std::slice::from_ref(meta), None)
    }

    // Stage the SQL changes before touching disk. If a write or COMMIT fails,
    // restore every JSON file already replaced, including the last one.
    fn persist_batch(
        &self,
        originals: &[AssetMetadata],
        updated: &[AssetMetadata],
        folders: Option<(&[String], &[String])>,
    ) -> Result<()> {
        let mut written = 0;
        let mut folders_written = false;
        let result = self.index.with_upserts(updated, || {
            for meta in updated {
                self.storage.write_metadata(meta)?;
                written += 1;
            }
            if let Some((_, next)) = folders {
                self.storage.write_folders(next)?;
                folders_written = true;
            }
            Ok(())
        });
        if let Err(err) = result {
            let mut failures = Vec::new();
            for prev in &originals[..written] {
                if let Err(e) = self.storage.write_metadata(prev) {
                    failures.push(format!("{}: {e:#}", prev.id));
                }
            }
            if folders_written
                && let Some((previous, _)) = folders
                && let Err(e) = self.storage.write_folders(previous)
            {
                failures.push(format!("folders.json: {e:#}"));
            }
            if !failures.is_empty() {
                bail!("{err:#}; rollback incomplete: {}", failures.join(", "));
            }
            return Err(err);
        }
        Ok(())
    }

    pub fn delete(&mut self, id: &str) -> Result<()> {
        let _writer = self.storage.lock_writes()?;
        let meta = self.get(id)?;
        self.index.remove(id)?;
        if let Err(err) = self.storage.delete_asset(id) {
            self.index.upsert(&meta)?;
            return Err(err);
        }
        self.vectors.remove(id);
        self.storage.clear_previews(id);
        for frame in &mut self.undo_stack {
            frame.record.previous_states.retain(|m| m.id != id);
            frame.applied.retain(|m| m.id != id);
        }
        self.undo_stack.retain(|frame| !frame.applied.is_empty());
        Ok(())
    }

    /// Returns every known folder (both user-created empty folders in `folders.json`
    /// and folders referenced by indexed assets) with their asset counts, sorted by name.
    pub fn list_folders(&self) -> Result<Vec<(String, usize)>> {
        let mut counts: std::collections::BTreeMap<String, usize> =
            std::collections::BTreeMap::new();
        for name in self.storage.read_folders()? {
            let trimmed = name.trim();
            if !trimmed.is_empty() {
                counts.entry(trimmed.to_string()).or_insert(0);
            }
        }
        for (name, count) in self.index.folder_counts()? {
            counts.insert(name, count);
        }
        Ok(counts.into_iter().collect())
    }

    /// Persists a new (possibly empty) folder name in `folders.json`.
    pub fn create_folder(&self, raw_name: &str) -> Result<String> {
        let name = validate_folder_name(raw_name)?;
        let _writer = self.storage.lock_writes()?;
        let mut folders = self.storage.read_folders()?;
        if !folders.iter().any(|f| f == &name) {
            folders.push(name.clone());
            folders.sort();
            self.storage.write_folders(&folders)?;
        }
        Ok(name)
    }

    /// Renames a folder across `folders.json` and every asset assigned to it.
    pub fn rename_folder(&mut self, old_raw: &str, new_raw: &str) -> Result<usize> {
        let old_name = old_raw.trim().to_owned();
        let new_name = validate_folder_name(new_raw)?;
        if old_name == new_name {
            return Ok(0);
        }

        self.change_folder(old_name, Some(new_name))
    }

    /// Removes only the category, leaving original media in place.
    pub fn delete_folder(&mut self, raw_name: &str) -> Result<usize> {
        self.change_folder(raw_name.trim().to_owned(), None)
    }

    fn change_folder(&mut self, old: String, new: Option<String>) -> Result<usize> {
        // Legacy names are metadata keys, never paths. Allow removing them even
        // when they predate the validation rules for new names.
        if old.is_empty() {
            bail!("folder name must not be empty");
        }
        let _writer = self.storage.lock_writes()?;
        self.refresh_locked(false)?;
        let previous = self.storage.read_folders()?;
        let mut next = previous.clone();
        next.retain(|f| f.trim() != old);
        let existed = next.len() != previous.len();
        if let Some(name) = &new
            && !next.contains(name)
        {
            next.push(name.clone());
            next.sort();
        }
        let affected = self.index.folder_asset_ids(&old)?;
        if affected.is_empty() && !existed {
            bail!("unknown folder: {old}");
        }
        let mut originals = Vec::with_capacity(affected.len());
        let mut updated = Vec::with_capacity(affected.len());
        for id in affected {
            let mut meta = self.get(&id)?;
            originals.push(meta.clone());
            change_membership(&mut meta.folders, &old, new.as_deref());
            meta.modified_at = Utc::now();
            updated.push(meta);
        }
        self.persist_batch(&originals, &updated, Some((&previous, &next)))?;
        // An unrelated later undo must never recreate a deleted/renamed folder.
        for frame in &mut self.undo_stack {
            for state in frame
                .record
                .previous_states
                .iter_mut()
                .chain(&mut frame.applied)
            {
                change_membership(&mut state.folders, &old, new.as_deref());
            }
        }
        Ok(updated.len())
    }

    pub fn can_undo(&self) -> bool {
        !self.undo_stack.is_empty()
    }

    /// Applies an approved Agent ChangeProposal and pushes a snapshot to the undo stack.
    ///
    /// All targeted assets are loaded and validated before anything is written; if a
    /// write fails midway, already-written assets are rolled back, so a proposal is
    /// applied either completely or not at all.
    pub fn apply_proposal(&mut self, proposal: &ChangeProposal) -> Result<UndoRecord> {
        self.apply_changes(proposal, false)
    }

    /// Background suggestions may fill missing information, never overwrite manual choices.
    pub fn apply_auto_tags(&mut self, proposal: &ChangeProposal) -> Result<UndoRecord> {
        self.apply_changes(proposal, true)
    }

    fn apply_changes(&mut self, proposal: &ChangeProposal, automatic: bool) -> Result<UndoRecord> {
        let frame = self.commit_changes(proposal, automatic)?;
        let record = frame.record.clone();
        push_frame(&mut self.undo_stack, frame);
        Ok(record)
    }

    fn commit_changes(&mut self, proposal: &ChangeProposal, automatic: bool) -> Result<UndoFrame> {
        if proposal.patches.is_empty() {
            bail!("proposal {} contains no patches", proposal.proposal_id);
        }

        // Phase 1: load every target once (duplicate asset ids are merged in order).
        let _writer = self.storage.lock_writes()?;
        if proposal
            .patches
            .iter()
            .any(|p| p.add_existing_folder.is_some())
        {
            self.refresh_locked(false)?;
        }
        let mut positions = HashMap::new();
        let mut originals: Vec<AssetMetadata> = Vec::new();
        let mut updated: Vec<AssetMetadata> = Vec::new();
        for patch in &proposal.patches {
            let pos = match positions.get(&patch.asset_id).copied() {
                Some(pos) => pos,
                None => {
                    let meta = self.storage.read_metadata(&patch.asset_id)?;
                    positions.insert(patch.asset_id.clone(), updated.len());
                    originals.push(meta.clone());
                    updated.push(meta);
                    updated.len() - 1
                }
            };
            let meta = &mut updated[pos];
            if automatic {
                let mut suggestion = patch.clone();
                suggestion.set_folders = None;
                suggestion.remove_tags.clear();
                if !meta.ai_caption.is_empty() {
                    suggestion.set_ai_caption = None;
                }
                apply_patch(meta, &suggestion)?;
            } else {
                self.apply_with_folder(meta, patch)?;
            }
        }

        self.persist_batch(&originals, &updated, None)?;

        let record = UndoRecord {
            batch_id: Ulid::new().to_string(),
            summary: proposal.summary.clone(),
            applied_at: Utc::now(),
            previous_states: originals,
        };
        Ok(UndoFrame {
            record,
            applied: updated,
            agent_batch: None,
        })
    }

    fn apply_with_folder(&self, meta: &mut AssetMetadata, patch: &AssetPatch) -> Result<()> {
        apply_patch(meta, patch)?;
        if let Some(name) = &patch.add_existing_folder
            && !name.trim().is_empty()
            && !meta.folders.contains(name)
            && (self.index.has_folder(name)? || self.storage.read_folders()?.contains(name))
        {
            meta.folders.push(name.clone());
        }
        Ok(())
    }

    /// Apply one completed inference without overwriting edits made while the model was running.
    pub fn apply_recognition(
        &mut self,
        before: &AssetMetadata,
        patch: &AssetPatch,
        batch: &str,
    ) -> Result<(AssetMetadata, bool)> {
        let _writer = self.storage.lock_writes()?;
        let current = self.get(&patch.asset_id)?;
        if before.id != current.id
            || before.tags != current.tags
            || before.folders != current.folders
            || before.ai_caption != current.ai_caption
        {
            bail!("识别期间标签、分类或描述已更改，已跳过该素材");
        }
        let mut next = current.clone();
        self.apply_with_folder(&mut next, patch)?;
        if current.tags == next.tags
            && current.ai_caption == next.ai_caption
            && current.folders == next.folders
        {
            return Ok((current, false));
        }
        self.persist_batch(
            std::slice::from_ref(&current),
            std::slice::from_ref(&next),
            None,
        )?;
        // Only coalesce consecutive writes. A manual edit must remain a separate undo step.
        if let Some(last) = self.undo_stack.last_mut()
            && last.agent_batch.as_deref() == Some(batch)
            && !last.applied.iter().any(|item| item.id == next.id)
        {
            last.record.previous_states.push(current);
            last.applied.push(next.clone());
            last.record.summary = format!("Agent 批量整理 {} 项素材", last.applied.len());
        } else {
            let record = UndoRecord {
                batch_id: Ulid::new().to_string(),
                summary: format!("Agent 整理 {}", current.filename),
                applied_at: Utc::now(),
                previous_states: vec![current],
            };
            push_frame(
                &mut self.undo_stack,
                UndoFrame {
                    record,
                    applied: vec![next.clone()],
                    agent_batch: Some(batch.to_owned()),
                },
            );
        }
        Ok((next, true))
    }

    /// Reverts the most recent applied Agent proposal.
    pub fn undo_last(&mut self) -> Result<Option<String>> {
        let Some(frame) = self.undo_stack.last() else {
            return Ok(None);
        };
        self.restore_frame(frame)?;
        Ok(self.undo_stack.pop().map(|frame| frame.record.summary))
    }

    fn restore_frame(&self, frame: &UndoFrame) -> Result<()> {
        let _writer = self.storage.lock_writes()?;
        let mut current = Vec::new();
        let mut restored = Vec::new();
        for (prev, applied) in frame.record.previous_states.iter().zip(&frame.applied) {
            let mut meta = self.get(&prev.id)?;
            current.push(meta.clone());
            // Preserve edits from other clients to fields outside this proposal.
            macro_rules! restore {
                ($field:ident) => {
                    if prev.$field != applied.$field {
                        if meta.$field != applied.$field {
                            bail!(
                                "素材 {} 的 {} 已被其他操作修改，无法撤销",
                                meta.id,
                                stringify!($field)
                            );
                        }
                        meta.$field = prev.$field.clone();
                    }
                };
            }
            restore!(tags);
            restore!(folders);
            restore!(notes);
            restore!(ai_caption);
            restore!(rating);
            restore!(favorite);
            meta.modified_at = Utc::now();
            restored.push(meta);
        }
        self.persist_batch(&current, &restored, None)
    }
}

fn change_membership(folders: &mut Vec<String>, old: &str, new: Option<&str>) {
    if !folders.iter().any(|f| f.trim() == old) {
        return;
    }
    let mut seen = HashSet::new();
    folders.retain_mut(|f| {
        if f.trim() == old {
            let Some(name) = new else { return false };
            *f = name.to_owned();
        }
        seen.insert(f.clone())
    });
}

pub fn validate_folder_name(raw: &str) -> Result<String> {
    let name = raw.trim();
    if name.is_empty() {
        bail!("folder name must not be empty");
    }
    if name.contains(['/', '\\', '\0']) {
        bail!("folder name must not contain path separators");
    }
    if name.chars().count() > 64 {
        bail!("folder name is too long (max 64 characters)");
    }
    Ok(name.to_string())
}

fn normalize_tags(tags: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    tags.iter()
        .map(|t| t.trim().trim_start_matches('#').trim().to_string())
        .filter(|t| !t.is_empty() && seen.insert(t.clone()))
        .collect()
}

fn apply_patch(meta: &mut AssetMetadata, patch: &AssetPatch) -> Result<()> {
    let remove = normalize_tags(&patch.remove_tags);
    meta.tags.retain(|t| !remove.contains(t));
    for tag in normalize_tags(&patch.add_tags) {
        meta.add_tag(&tag);
    }

    if let Some(folders) = &patch.set_folders {
        let mut seen = HashSet::new();
        meta.folders = folders
            .iter()
            .map(|f| validate_folder_name(f))
            .collect::<Result<Vec<_>>>()?
            .into_iter()
            .filter(|f| seen.insert(f.clone()))
            .collect();
    }
    if let Some(caption) = &patch.set_ai_caption {
        meta.ai_caption = caption.trim().to_string();
    }
    if let Some(notes) = &patch.set_notes {
        meta.notes = notes.clone();
    }
    if let Some(favorite) = patch.set_favorite {
        meta.favorite = favorite;
    }
    if let Some(rating) = patch.set_rating {
        meta.rating = rating.min(5);
    }
    meta.modified_at = Utc::now();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::MediaKind;
    use std::fs;

    fn temp_library() -> (LuminaLibrary, PathBuf) {
        let dir = std::env::temp_dir().join(format!("lumina-test-{}", Ulid::new()));
        let lib = LuminaLibrary::open(&dir).unwrap();
        (lib, dir)
    }

    fn import(lib: &LuminaLibrary, name: &str, tags: &[&str], folder: &str) -> AssetMetadata {
        let (mut meta, _) = lib.storage.import_bytes(name, b"fake").unwrap();
        meta.tags = tags.iter().map(|s| s.to_string()).collect();
        if !folder.is_empty() {
            meta.folders = vec![folder.to_string()];
        }
        lib.save(&meta).unwrap();
        meta
    }

    #[test]
    fn legacy_external_import_deduplicates_and_keeps_unowned_source() {
        let (mut lib, dir) = temp_library();
        let source = dir.join("outside.jpg");
        fs::write(&source, b"same bytes").unwrap();
        let pending = lib.storage.prepare_external_file(&source).unwrap();
        let external = pending.commit(&mut lib).unwrap();
        assert_eq!(
            lib.storage.original_path(&external),
            source.canonicalize().unwrap()
        );
        assert!(source.exists());
        assert_eq!(
            lib.find_duplicate_by_hash(&external.content_hash, None)
                .unwrap()
                .unwrap()
                .id,
            external.id
        );

        let duplicate = lib
            .storage
            .prepare_bytes("copy.jpg", b"same bytes")
            .unwrap();
        assert_eq!(duplicate.meta.content_hash, external.content_hash);
        assert_eq!(
            lib.find_duplicate_by_hash(&duplicate.meta.content_hash, None)
                .unwrap()
                .unwrap()
                .id,
            external.id
        );
        drop(duplicate);

        let migrated = lib.migrate_external(&external.id).unwrap();
        assert!(migrated.external_path.is_none());
        assert_eq!(fs::read(&source).unwrap(), b"same bytes");
        assert!(lib.storage.original_path(&migrated).exists());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn journal_failure_keeps_original_and_tags() {
        let (mut lib, dir) = temp_library();
        let original = import(&lib, "kept.jpg", &["original"], "");
        let log = lib.storage.changes_path();
        fs::remove_file(&log).unwrap();
        fs::create_dir(&log).unwrap();
        let mut edited = original.clone();
        edited.tags.clear();
        assert!(lib.save(&edited).is_err());
        assert!(lib.delete(&original.id).is_err());
        assert_eq!(lib.get(&original.id).unwrap().tags, original.tags);
        assert_eq!(
            lib.index.indexed_asset(&original.id).unwrap().unwrap().tags,
            original.tags
        );
        assert_eq!(
            fs::read(lib.storage.original_path(&original)).unwrap(),
            b"fake"
        );
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn independent_caches_deduplicate_and_recover_truncated_journal() {
        let (mut a, dir) = temp_library();
        let mut b = LuminaLibrary::open_with_cache(&dir, dir.join("second")).unwrap();
        let start = b.revision();
        let first = a.storage.prepare_bytes("first.png", b"same").unwrap();
        let second = b.storage.prepare_bytes("second.png", b"same").unwrap();
        let item = first.commit_unique(&mut a, false, Some("art")).unwrap().0;
        let (duplicate, created) = second.commit_unique(&mut b, false, None).unwrap();
        assert!(!created);
        assert_eq!(duplicate.id, item.id);
        assert!(b.changed_ids(&start).unwrap().unwrap().contains(&item.id));
        assert_eq!(b.delete_folder("art").unwrap(), 1);
        let other = a.storage.prepare_bytes("new.png", b"different").unwrap();
        assert!(
            other
                .commit_clip(&mut a, Some("art"))
                .unwrap()
                .folders
                .is_empty()
        );
        b.refresh_if_changed().unwrap();
        let previous = b.revision();
        fs::write(a.storage.changes_path(), b"").unwrap();
        a.storage.import_bytes("added.png", b"another").unwrap();
        b.refresh_if_changed().unwrap();
        assert_eq!(b.index.count().unwrap(), 3);
        assert!(b.changed_ids(&previous).unwrap().is_none());
        a.delete(&item.id).unwrap();
        let retry = b.storage.prepare_bytes("retry.png", b"same").unwrap();
        assert!(retry.commit_unique(&mut b, false, None).unwrap().1);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn staged_migration_checks_owner_content_and_stale_windows() {
        let (mut lib, dir) = temp_library();
        let source = dir.join("original.png");
        fs::write(&source, b"abcd").unwrap();
        let mut pending = lib.storage.prepare_external_file(&source).unwrap();
        pending.meta.external_owner = Some("first".into());
        let id = pending.commit(&mut lib).unwrap().id;
        let stage = lib.storage.asset_dir(&id).join(".test.migration");
        let mut run = |owner: &str, data: &[u8]| {
            fs::write(&stage, data).unwrap();
            lib.migrate_staged(&id, VerifiedMigration::read(&stage).unwrap(), Some(owner))
        };
        assert!(run("other", b"abcd").is_err());
        assert!(run("first", b"wxyz").is_err());
        let migrated = run("first", b"abcd").unwrap();
        fs::write(&source, b"replacement").unwrap();
        assert!(run("first", b"abcd").is_err());
        assert_eq!(fs::read(&source).unwrap(), b"replacement");
        assert_eq!(
            fs::read(lib.storage.original_path(&migrated)).unwrap(),
            b"abcd"
        );
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn sparse_and_common_facets_preserve_order_pagination_and_updates() {
        let index = LibraryIndex::open_in_memory().unwrap();
        let mut items: Vec<AssetMetadata> = (0..600)
            .map(|i| {
                serde_json::from_value(serde_json::json!({
                    "id": format!("{i:03}"), "filename": "a.jpg", "kind": "image",
                    "tags": ["common", if i % 10 == 0 { "rare" } else { "other" }],
                    "folders": [if i % 20 == 0 { "album" } else { "all" }],
                    "added_at": "2025-01-01T00:00:00Z", "modified_at": "2025-01-01T00:00:00Z"
                }))
                .unwrap()
            })
            .collect();
        index.rebuild(&items).unwrap();
        let ids = |f: &SearchFilter| {
            index
                .query(f)
                .unwrap()
                .into_iter()
                .map(|m| m.id)
                .collect::<Vec<_>>()
        };
        let mut filter = SearchFilter {
            include_tags: vec!["common".into()],
            limit: Some(2),
            offset: Some(1),
            ..Default::default()
        };
        assert_eq!(ids(&filter), ["598", "597"]);
        filter.include_tags.push("rare".into());
        filter.folder = Some("album".into());
        assert_eq!(ids(&filter), ["560", "540"]);
        items[560].tags.push("hidden".into());
        index.upsert(&items[560]).unwrap();
        filter.exclude_tags.push("hidden".into());
        index.remove("540").unwrap();
        assert_eq!(ids(&filter), ["520", "500"]);
    }

    #[test]
    fn search_filters_apply_before_limit_and_support_cjk() {
        let (lib, dir) = temp_library();
        let a = import(&lib, "dusk.jpg", &["海边黄昏", "摄影"], "氛围光影");
        for i in 0..20 {
            import(&lib, &format!("noise-{i}.png"), &["噪声"], "其他");
        }

        // The matching asset is the oldest; a limit-then-filter implementation would miss it.
        let hits = lib
            .search(&SearchFilter {
                query: Some("黄昏".into()),
                limit: Some(5),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].id, a.id);

        let by_folder = lib
            .search(&SearchFilter {
                folder: Some("氛围光影".into()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(by_folder.len(), 1);

        let excluded = lib
            .search(&SearchFilter {
                exclude_tags: vec!["噪声".into()],
                ..Default::default()
            })
            .unwrap();
        assert_eq!(excluded.len(), 1);

        let images = lib
            .search(&SearchFilter {
                kind: Some(MediaKind::Image),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(images.len(), 21);

        let tags = lib.index.tag_counts().unwrap();
        assert_eq!(tags[0], ("噪声".to_string(), 20));

        // Pagination offset works after filtering.
        let page2 = lib
            .search(&SearchFilter {
                include_tags: vec!["噪声".into()],
                limit: Some(5),
                offset: Some(18),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(page2.len(), 2);

        // Untagged inbox + duplicate tag dedup in index.
        let untagged = import(&lib, "raw.png", &[], "");
        let inbox = lib
            .search(&SearchFilter {
                untagged: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(inbox.len(), 1);
        assert_eq!(inbox[0].id, untagged.id);

        // Color matching & invalid hex rejection.
        let mut colored = untagged;
        colored.colors = vec![crate::models::ColorSwatch {
            hex: "#355C7D".into(),
            ratio: 0.42,
        }];
        lib.save(&colored).unwrap();
        let color_hits = lib
            .search(&SearchFilter {
                hex_color: Some("#365E80".into()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(color_hits.len(), 1);
        assert_eq!(color_hits[0].id, colored.id);
        assert!(
            lib.search(&SearchFilter {
                hex_color: Some("not-a-color".into()),
                ..Default::default()
            })
            .is_err()
        );

        fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn reopen_detects_external_edits_and_deletions() {
        let (lib, dir) = temp_library();
        let mut a = import(&lib, "a.jpg", &["old"], "A");
        let b = import(&lib, "b.jpg", &["remove"], "A");
        a.tags = vec!["new".into()];
        lib.storage.write_metadata(&a).unwrap();
        lib.storage.delete_asset(&b.id).unwrap();
        let reopened = LuminaLibrary::open(&dir).unwrap();
        assert_eq!(reopened.index.tag_counts().unwrap(), [("new".into(), 1)]);
        assert_eq!(reopened.index.count().unwrap(), 1);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn rebuild_drops_assets_deleted_on_disk() {
        let (mut lib, dir) = temp_library();
        let a = import(&lib, "a.jpg", &[], "");
        import(&lib, "b.jpg", &[], "");
        fs::remove_dir_all(lib.storage.asset_dir(&a.id)).unwrap();
        assert_eq!(lib.rebuild_index().unwrap(), 1);
        assert_eq!(lib.index.count().unwrap(), 1);
        fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn supports_separate_cache_directory_and_page_url() {
        let base = std::env::temp_dir().join(format!("lumina-cache-test-{}", Ulid::new()));
        let lib_dir = base.join("media");
        let cache_dir = base.join("cache");
        let lib = LuminaLibrary::open_with_cache(&lib_dir, &cache_dir).unwrap();

        let (mut meta, _) = lib.storage.import_bytes("clip.png", b"data").unwrap();
        meta.source_url = Some("https://www.pinterest.com/pin/123456/".into());
        meta.page_url = Some("https://www.pinterest.com/search/pins/?q=glass".into());
        lib.save(&meta).unwrap();

        assert!(cache_dir.join("index.sqlite3").exists());
        assert!(lib.storage.thumbnail_path(&meta.id).starts_with(&cache_dir));
        assert!(lib.storage.sprite_path(&meta.id).starts_with(&cache_dir));
        assert!(!lib_dir.join(".lumina/index.sqlite3").exists());

        let hits = lib
            .search(&SearchFilter {
                query: Some("pinterest.com/search".into()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(
            hits[0].page_url.as_deref(),
            Some("https://www.pinterest.com/search/pins/?q=glass")
        );
        fs::remove_dir_all(base).ok();
    }

    #[test]
    fn refresh_if_changed_detects_assets_added_by_another_process() {
        let base = std::env::temp_dir().join(format!("lumina-shared-test-{}", Ulid::new()));
        let library_dir = base.join("library");
        let a_cache = base.join("a-cache");
        let b_cache = base.join("b-cache");
        let mut lib_a = LuminaLibrary::open_with_cache(&library_dir, &a_cache).unwrap();
        let first = import(&lib_a, "first.jpg", &[], "");

        let mut lib_b = LuminaLibrary::open_with_cache(&library_dir, &b_cache).unwrap();
        assert_eq!(lib_b.index.count().unwrap(), 1);

        let second = import(&lib_a, "second.jpg", &[], "");
        assert_eq!(lib_b.index.count().unwrap(), 1);
        assert!(lib_b.refresh_if_changed().unwrap());
        assert_eq!(lib_b.index.count().unwrap(), 2);

        let mut changed = lib_a.get(&first.id).unwrap();
        changed.tags = vec!["同步更新".into()];
        lib_a.save(&changed).unwrap();
        assert!(lib_b.refresh_if_changed().unwrap());
        assert_eq!(lib_b.get(&first.id).unwrap().tags, vec!["同步更新"]);

        lib_a.delete(&second.id).unwrap();
        assert!(lib_b.refresh_if_changed().unwrap());
        assert_eq!(lib_b.index.count().unwrap(), 1);

        fs::remove_dir_all(base).ok();
    }

    #[test]
    fn creates_renames_and_deletes_folders_without_losing_assets() {
        let (mut lib, dir) = temp_library();
        assert_eq!(lib.create_folder("海报设计").unwrap(), "海报设计");
        assert_eq!(lib.list_folders().unwrap(), vec![("海报设计".into(), 0)]);

        let a = import(&lib, "poster.png", &[], "海报设计");
        assert_eq!(lib.list_folders().unwrap(), vec![("海报设计".into(), 1)]);

        assert_eq!(lib.rename_folder("海报设计", "品牌海报").unwrap(), 1);
        assert_eq!(lib.get(&a.id).unwrap().folders, vec!["品牌海报"]);
        assert_eq!(lib.list_folders().unwrap(), vec![("品牌海报".into(), 1)]);

        assert_eq!(lib.delete_folder("品牌海报").unwrap(), 1);
        assert!(lib.get(&a.id).unwrap().folders.is_empty());
        assert!(lib.list_folders().unwrap().is_empty());
        assert!(lib.create_folder("a/b").is_err());
        fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn clips_use_only_existing_folders_and_never_restore_a_deleted_one() {
        let (mut lib, dir) = temp_library();
        let storage = lib.storage.clone();
        let stage = || {
            storage
                .prepare_bytes("clip.png", Ulid::new().to_string().as_bytes())
                .unwrap()
        };
        let empty = stage().commit_clip(&mut lib, Some("网页采集")).unwrap();
        assert!(empty.folders.is_empty());
        lib.create_folder("海报").unwrap();
        let clip = storage
            .prepare_bytes("clip.png", b"original")
            .unwrap()
            .commit_clip(&mut lib, Some("海报"))
            .unwrap();
        assert_eq!(clip.folders, ["海报"]);
        let downloading = stage();
        let mut edited = clip.clone();
        edited.folders.push("其他".into());
        edited.tags.push("室内".into());
        edited.notes = "记录".into();
        lib.save(&edited).unwrap();
        assert_eq!(lib.delete_folder("海报").unwrap(), 1);
        let late = downloading.commit_clip(&mut lib, Some("海报")).unwrap();
        assert!(late.folders.is_empty());
        let saved = lib.get(&clip.id).unwrap();
        assert_eq!(saved.folders, ["其他"]);
        assert_eq!(saved.tags, ["室内"]);
        assert_eq!(saved.notes, "记录");
        assert_eq!(
            fs::read(lib.storage.original_path(&saved)).unwrap(),
            b"original"
        );
        let pending = lib.storage.prepare_bytes("second.png", b"second").unwrap();
        assert_eq!(
            pending.commit_clip(&mut lib, Some("其他")).unwrap().folders,
            ["其他"]
        );
        lib.rebuild_index().unwrap();
        assert_eq!(lib.list_folders().unwrap(), [("其他".into(), 2)]);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn sidebar_can_remove_legacy_and_empty_categories() {
        let (mut lib, dir) = temp_library();
        lib.storage.write_folders(&[" 空分类 ".into()]).unwrap();
        let asset = import(&lib, "test.jpg", &[], " 旧/分类 ");
        assert!(lib.delete_folder(" ").is_err());
        assert_eq!(lib.delete_folder("空分类").unwrap(), 0);
        assert_eq!(lib.delete_folder("旧/分类").unwrap(), 1);
        assert!(lib.get(&asset.id).unwrap().folders.is_empty());
        assert!(lib.list_folders().unwrap().is_empty());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn staged_import_is_invisible_until_commit_and_auto_tags_preserve_folder() {
        let (mut lib, dir) = temp_library();
        let abandoned = lib.storage.prepare_bytes("a.png", b"data").unwrap();
        let abandoned_path = abandoned.path.clone();
        drop(abandoned);
        assert!(!abandoned_path.exists());
        let mut pending = lib.storage.prepare_bytes("b.png", b"data").unwrap();
        pending.meta.folders = vec!["指定".into()];
        assert_eq!(lib.rebuild_index().unwrap(), 0);
        let meta = pending.commit(&mut lib).unwrap();
        assert_eq!(lib.index.count().unwrap(), 1);
        lib.apply_auto_tags(&ChangeProposal {
            proposal_id: "auto".into(),
            summary: "tag".into(),
            source: "test".into(),
            created_at: Utc::now(),
            patches: vec![AssetPatch {
                asset_id: meta.id.clone(),
                add_tags: vec!["新".into()],
                set_folders: Some(vec!["建议".into()]),
                ..Default::default()
            }],
        })
        .unwrap();
        let updated = lib.get(&meta.id).unwrap();
        assert_eq!(updated.folders, ["指定"]);
        assert_eq!(updated.tags, ["新"]);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn recognition_undo_groups_distinct_assets_and_skips_stale_results() {
        let (mut lib, dir) = temp_library();
        let a = import(&lib, "a.jpg", &["旧"], "A");
        let b = import(&lib, "b.jpg", &["旧"], "A");
        let patch = |asset: &AssetMetadata| AssetPatch {
            asset_id: asset.id.clone(),
            remove_tags: vec!["旧".into()],
            ..Default::default()
        };
        for item in [&a, &b] {
            let (saved, changed) = lib.apply_recognition(item, &patch(item), "batch").unwrap();
            assert!(changed && saved.tags.is_empty());
            assert!(lib.apply_recognition(item, &patch(item), "batch").is_err());
            assert!(
                !lib.apply_recognition(&saved, &patch(item), "batch")
                    .unwrap()
                    .1
            );
        }
        lib.undo_last().unwrap();
        assert_eq!(lib.get(&a.id).unwrap().tags, ["旧"]);
        assert_eq!(lib.get(&b.id).unwrap().tags, ["旧"]);
        assert!(!lib.can_undo());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn failed_batch_restores_disk_and_index() {
        let (lib, dir) = temp_library();
        let original = import(&lib, "a.jpg", &["old"], "A");
        let mut changed = original.clone();
        changed.tags = vec!["new".into()];
        let mut missing = changed.clone();
        missing.id = Ulid::new().to_string();
        let before = [original.clone(), missing.clone()];
        assert!(
            lib.persist_batch(&before, &[changed, missing], None)
                .is_err()
        );
        assert_eq!(lib.get(&original.id).unwrap().tags, ["old"]);
        assert_eq!(lib.index.tag_counts().unwrap(), [("old".into(), 1)]);
        assert_eq!(lib.index.count().unwrap(), 1);
        fs::write(lib.storage.folders_path(), "broken").unwrap();
        assert!(lib.create_folder("B").is_err());
        assert_eq!(
            fs::read_to_string(lib.storage.folders_path()).unwrap(),
            "broken"
        );
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn undo_preserves_other_clients_edits_and_skips_deleted_assets() {
        let (mut lib, dir) = temp_library();
        lib.create_folder("A").unwrap();
        let a = import(&lib, "a.jpg", &[], "A");
        let b = import(&lib, "b.jpg", &[], "A");
        let proposal = ChangeProposal {
            proposal_id: "edit".into(),
            source: "test".into(),
            summary: "classify".into(),
            created_at: Utc::now(),
            patches: [&a, &b]
                .into_iter()
                .map(|m| AssetPatch {
                    asset_id: m.id.clone(),
                    set_folders: Some(vec!["#B".into()]),
                    ..Default::default()
                })
                .collect(),
        };
        lib.apply_proposal(&proposal).unwrap();
        assert_eq!(lib.get(&a.id).unwrap().folders, ["#B"]);
        lib.rename_folder("A", "C").unwrap();
        let other = LuminaLibrary::open(&dir).unwrap();
        let mut edited = other.get(&a.id).unwrap();
        edited.notes = "preserve".into();
        other.save(&edited).unwrap();
        lib.delete(&b.id).unwrap();
        lib.undo_last().unwrap();
        let restored = lib.get(&a.id).unwrap();
        assert_eq!(restored.notes, "preserve");
        assert_eq!(restored.folders, ["C"]);
        assert!(lib.get(&b.id).is_err());
        assert!(!lib.can_undo());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn proposal_is_atomic_and_undoable() {
        let (mut lib, dir) = temp_library();
        let a = import(&lib, "a.jpg", &["旧"], "");

        let bad = ChangeProposal {
            proposal_id: "p1".into(),
            source: "test".into(),
            summary: "bad".into(),
            created_at: Utc::now(),
            patches: vec![
                AssetPatch {
                    asset_id: a.id.clone(),
                    add_tags: vec!["新".into()],
                    ..Default::default()
                },
                AssetPatch {
                    asset_id: Ulid::new().to_string(),
                    ..Default::default()
                },
            ],
        };
        assert!(lib.apply_proposal(&bad).is_err());
        assert_eq!(lib.get(&a.id).unwrap().tags, vec!["旧"]);
        assert!(!lib.can_undo());

        let good = ChangeProposal {
            patches: vec![
                AssetPatch {
                    asset_id: a.id.clone(),
                    add_tags: vec![" 新 ".into(), "#新".into()],
                    remove_tags: vec!["旧".into()],
                    set_rating: Some(9),
                    set_favorite: Some(true),
                    ..Default::default()
                },
                AssetPatch {
                    asset_id: a.id.clone(),
                    add_tags: vec!["再加".into()],
                    ..Default::default()
                },
            ],
            ..bad
        };
        lib.apply_proposal(&good).unwrap();
        let after = lib.get(&a.id).unwrap();
        assert_eq!(after.tags, vec!["新", "再加"]);
        assert_eq!(after.rating, 5);
        assert!(after.favorite);

        assert_eq!(lib.undo_last().unwrap().as_deref(), Some("bad"));
        assert!(!lib.get(&a.id).unwrap().favorite);
        assert_eq!(lib.get(&a.id).unwrap().tags, vec!["旧"]);
        assert_eq!(lib.undo_last().unwrap(), None);
        fs::remove_dir_all(dir).ok();
    }
}
