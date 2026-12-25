use std::fs;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use anyhow::{Context, Result, bail};
use chrono::Utc;
use sha2::{Digest, Sha256};
use ulid::Ulid;

use crate::models::{AssetMetadata, MediaKind};

/// Plain-folder library storage inspired by SOOTY:
/// `<library_root>/assets/<ULID>/<original_filename>`
/// `<library_root>/assets/<ULID>/metadata.json`
/// Disposable caches (SQLite index, thumbnails, sprites) live under `cache_root`
/// (defaulting to `<library_root>/.lumina`, optionally pointed at a separate drive).
/// Deleting caches never loses user metadata.
#[derive(Debug, Clone)]
pub struct LibraryStorage {
    root: PathBuf,
    cache_root: PathBuf,
}

/// A cheap fingerprint of the source folders used to detect changes made by
/// another Lumina process on the same NAS library without rescanning metadata
/// on every request.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct LibrarySourceSignature {
    pub assets_modified_ns: u128,
    pub assets_size: u64,
    pub changes_modified_ns: u128,
    pub changes_size: u64,
    pub folders_modified_ns: u128,
    pub folders_size: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SourceChange {
    pub operation: char,
    pub id: String,
}

/// An original under preparation is invisible to scans until metadata is published.
pub struct PendingImport {
    storage: LibraryStorage,
    id: String,
    pub meta: AssetMetadata,
    pub path: PathBuf,
    published: bool,
}

impl PendingImport {
    fn publish(
        mut self,
        lib: Option<&crate::LuminaLibrary>,
        clip_folder: Option<&str>,
    ) -> Result<(AssetMetadata, PathBuf)> {
        let _writer = self
            .storage
            .lock_writes()
            .context("failed to acquire import write lock")?;
        if self.meta.id != self.id || self.storage.original_path(&self.meta) != self.path {
            bail!("import identity changed during processing");
        }
        if let Some(lib) = lib {
            if self.storage.root != lib.storage.root
                || self.storage.cache_root != lib.storage.cache_root
            {
                bail!("cannot publish an import to another library");
            }
            // Recheck under the same lock as publication. A folder can disappear during download.
            if let Some(name) = clip_folder.map(str::trim).filter(|f| !f.is_empty())
                && (lib.index.has_folder(name)?
                    || self
                        .storage
                        .read_folders()?
                        .iter()
                        .any(|f| f.trim() == name))
            {
                self.meta.folders.push(name.to_owned());
            }
            lib.index
                .with_upserts(std::slice::from_ref(&self.meta), || {
                    self.storage.write_metadata(&self.meta)
                })
                .context("failed to update index during import")?;
            lib.update_duplicate_hash(&self.meta);
        } else {
            self.storage
                .write_metadata(&self.meta)
                .context("failed to write import metadata")?;
        }
        self.published = true;
        Ok((self.meta.clone(), self.path.clone()))
    }

    pub fn commit(self, lib: &crate::LuminaLibrary) -> Result<AssetMetadata> {
        Ok(self.publish(Some(lib), None)?.0)
    }

    pub fn commit_clip(
        mut self,
        lib: &crate::LuminaLibrary,
        folder: Option<&str>,
    ) -> Result<AssetMetadata> {
        self.meta.folders.clear();
        Ok(self.publish(Some(lib), folder)?.0)
    }

    /// Recomputes the byte hash after callers have streamed data into `path`.
    pub fn refresh_content_hash(&mut self) -> Result<()> {
        self.meta.file_size = fs::metadata(&self.path)?.len();
        self.meta.content_hash = sha256_file(&self.path)?;
        Ok(())
    }
}

impl Drop for PendingImport {
    fn drop(&mut self) {
        if !self.published
            && let Err(e) = self.storage.delete_asset(&self.id)
        {
            eprintln!("lumina: failed to discard import {}: {e:#}", self.id);
        }
    }
}

const METADATA_FILE: &str = "metadata.json";
const FOLDERS_FILE: &str = "folders.json";
const CHANGES_FILE: &str = ".lumina/source-changes.log";
const MAX_FILENAME_BYTES: usize = 180;

/// Use a unique sibling so concurrent writes cannot share a partial file or
/// collide with an imported file named "metadata.json.tmp".
pub fn atomic_write(path: &Path, bytes: &[u8], private: bool) -> Result<()> {
    let tmp = path.with_file_name(format!(".{}.tmp", Ulid::new()));
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    if private {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options
        .open(&tmp)
        .with_context(|| format!("failed to create {}", tmp.display()))?;
    let written = file.write_all(bytes);
    drop(file); // SMB shares can refuse rename while a writer is still open.
    let result = written.and_then(|_| match fs::rename(&tmp, path) {
        Ok(()) => Ok(()),
        Err(rename_error)
            if rename_error.kind() == std::io::ErrorKind::Unsupported
                || rename_error.raw_os_error() == Some(45) =>
        {
            // Some SMB servers reject rename(2) even for files in the same
            // directory. Preserve the safe local path first, then fall back to
            // a closed-file copy so uploads and metadata writes still work.
            // SMB commonly rejects replacing an existing destination. Remove
            // the old metadata file, then perform a same-directory rename.
            // If that server also rejects rename, copy the closed file as a
            // final fallback.
            let _ = fs::remove_file(path);
            match fs::rename(&tmp, path) {
                Ok(()) => Ok(()),
                Err(_) => fs::copy(&tmp, path).map(|_| ()),
            }
        }
        Err(error) => Err(error),
    });
    let cleanup = fs::remove_file(&tmp);
    if result.is_err() {
        let _ = cleanup;
    }
    result.with_context(|| format!("failed to replace {}", path.display()))
}

impl LibraryStorage {
    /// Serialize read-modify-write sequences across HTTP, MCP and FFI processes.
    pub fn lock_writes(&self) -> Result<fs::File> {
        Self::lock_root(&self.root)
    }

    pub fn lock_root(root: &Path) -> Result<fs::File> {
        fs::create_dir_all(root.join(".lumina"))?;
        let file = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(root.join(".lumina/library.lock"))?;
        match file.lock() {
            Ok(()) => {}
            Err(error)
                if error.kind() == std::io::ErrorKind::Unsupported
                    || error.raw_os_error() == Some(45) =>
            {
                // A few SMB servers expose the lock file but do not implement
                // byte-range locks. The caller still owns the file handle, and
                // the server process is single-writer in this configuration.
            }
            Err(error) => return Err(error.into()),
        }
        Ok(file)
    }

    pub fn open(root: impl Into<PathBuf>) -> Result<Self> {
        let root = root.into();
        let cache_root = root.join(".lumina");
        Self::open_with_cache(root, cache_root)
    }

    pub fn open_with_cache(
        root: impl Into<PathBuf>,
        cache_root: impl Into<PathBuf>,
    ) -> Result<Self> {
        let root = root.into();
        let cache_root = cache_root.into();
        for dir in [
            root.join("assets"),
            root.join(".lumina"),
            cache_root.join("thumbs"),
            cache_root.join("sprites"),
        ] {
            fs::create_dir_all(&dir)
                .with_context(|| format!("failed to create {}", dir.display()))?;
        }
        Ok(Self { root, cache_root })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn cache_root(&self) -> &Path {
        &self.cache_root
    }

    pub fn db_path(&self) -> PathBuf {
        self.cache_root.join("index.sqlite3")
    }

    pub fn assets_root(&self) -> PathBuf {
        self.root.join("assets")
    }

    /// Directory of a single asset. Callers that accept ids from the outside world
    /// (MCP, HTTP, FFI) must go through [`validate_asset_id`] first — the storage
    /// methods below do this for you.
    pub fn asset_dir(&self, id: &str) -> PathBuf {
        self.assets_root().join(id)
    }

    pub fn metadata_path(&self, id: &str) -> PathBuf {
        self.asset_dir(id).join(METADATA_FILE)
    }

    pub fn thumbnail_path(&self, id: &str) -> PathBuf {
        self.cache_root.join("thumbs").join(format!("{id}.jpg"))
    }

    pub fn sprite_path(&self, id: &str) -> PathBuf {
        self.cache_root.join("sprites").join(format!("{id}.jpg"))
    }

    /// Plain JSON file holding user-created folders (including empty ones) right
    /// alongside `assets/` so deleting caches never loses folder structure.
    pub fn folders_path(&self) -> PathBuf {
        self.root.join(FOLDERS_FILE)
    }

    pub fn changes_path(&self) -> PathBuf {
        self.root.join(CHANGES_FILE)
    }

    /// Returns a low-cost source fingerprint without enumerating the NAS.
    pub fn source_signature(&self) -> Result<LibrarySourceSignature> {
        let assets = self.assets_root();
        let assets_meta = fs::metadata(&assets)?;
        let assets_modified_ns = assets_meta
            .modified()
            .ok()
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map_or(0, |duration| duration.as_nanos());
        let assets_size = assets_meta.len();

        let (changes_modified_ns, changes_size) = match fs::metadata(self.changes_path()) {
            Ok(meta) => (
                meta.modified()
                    .ok()
                    .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
                    .map_or(0, |duration| duration.as_nanos()),
                meta.len(),
            ),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => (0, 0),
            Err(error) => return Err(error.into()),
        };

        let (folders_modified_ns, folders_size) = match fs::metadata(self.folders_path()) {
            Ok(meta) => (
                meta.modified()
                    .ok()
                    .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
                    .map_or(0, |duration| duration.as_nanos()),
                meta.len(),
            ),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => (0, 0),
            Err(error) => return Err(error.into()),
        };

        Ok(LibrarySourceSignature {
            assets_modified_ns,
            assets_size,
            changes_modified_ns,
            changes_size,
            folders_modified_ns,
            folders_size,
        })
    }

    pub fn changes_len(&self) -> Result<u64> {
        match fs::metadata(self.changes_path()) {
            Ok(meta) => Ok(meta.len()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(0),
            Err(error) => Err(error.into()),
        }
    }

    /// Reads complete change-log records from `offset`. A partial final line is
    /// left for the next request so a reader never consumes half a publication.
    pub fn read_changes_from(&self, offset: u64) -> Result<(u64, Vec<SourceChange>, bool)> {
        let path = self.changes_path();
        if !path.try_exists()? {
            return Ok((0, Vec::new(), true));
        }
        let mut file = fs::File::open(path)?;
        let len = file.metadata()?.len();
        if offset > len {
            return Ok((0, Vec::new(), false));
        }
        file.seek(SeekFrom::Start(offset))?;
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)?;
        let complete = bytes.last().is_none_or(|byte| *byte == b'\n');
        if !complete {
            if let Some(last_newline) = bytes.iter().rposition(|byte| *byte == b'\n') {
                bytes.truncate(last_newline + 1);
            } else {
                bytes.clear();
            }
        }
        let next = offset + bytes.len() as u64;
        let mut changes = Vec::new();
        for line in bytes
            .split(|byte| *byte == b'\n')
            .filter(|line| !line.is_empty())
        {
            let Some((operation, id)) = line.split_first() else {
                continue;
            };
            let Ok(id) = std::str::from_utf8(id) else {
                continue;
            };
            if (*operation == b'u' || *operation == b'd')
                && !id.is_empty()
                && crate::storage::validate_asset_id(id).is_ok()
            {
                changes.push(SourceChange {
                    operation: *operation as char,
                    id: id.to_owned(),
                });
            }
        }
        Ok((next, changes, complete))
    }

    fn append_change(&self, operation: char, id: &str) -> Result<()> {
        let path = self.changes_path();
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut file = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(path)?;
        file.seek(SeekFrom::End(0))?;
        writeln!(file, "{operation}{id}")?;
        Ok(())
    }

    pub fn read_folders(&self) -> Result<Vec<String>> {
        let path = self.folders_path();
        if !path.try_exists()? {
            return Ok(Vec::new());
        }
        let raw = fs::read_to_string(&path)
            .with_context(|| format!("failed to read {}", path.display()))?;
        let parsed: Vec<String> = serde_json::from_str(&raw)
            .with_context(|| format!("corrupt folders file: {}", path.display()))?;
        Ok(parsed)
    }

    pub fn write_folders(&self, folders: &[String]) -> Result<()> {
        let path = self.folders_path();
        atomic_write(&path, &serde_json::to_vec_pretty(folders)?, false)
    }

    /// Absolute path of the original media file for an asset.
    pub fn original_path(&self, meta: &AssetMetadata) -> PathBuf {
        meta.external_path
            .as_deref()
            .map(PathBuf::from)
            .unwrap_or_else(|| self.asset_dir(&meta.id).join(&meta.filename))
    }

    /// Imports an external file by copying it into `<library>/assets/<ULID>/`
    /// alongside a human-readable `metadata.json`.
    pub fn import_file(&self, source_path: &Path) -> Result<(AssetMetadata, PathBuf)> {
        self.prepare_file(source_path)?.publish(None, None)
    }

    pub fn prepare_file(&self, source_path: &Path) -> Result<PendingImport> {
        let filename = source_path
            .file_name()
            .and_then(|n| n.to_str())
            .context("invalid source filename")?
            .to_string();
        self.import_with(&filename, |dest| {
            // `fs::copy` can use the macOS copyfile path, which a number of
            // SMB servers reject with `EPERM` even though ordinary reads and
            // writes are allowed. Open the destination once and copy bytes
            // through a regular file handle, matching the HTTP upload path.
            let mut source = fs::File::open(source_path)
                .with_context(|| format!("failed to open source file {}", source_path.display()))?;
            let mut destination = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(dest)
                .with_context(|| format!("failed to create destination {}", dest.display()))?;
            std::io::copy(&mut source, &mut destination).with_context(|| {
                format!(
                    "failed to copy {} to {}",
                    source_path.display(),
                    dest.display()
                )
            })?;
            Ok(())
        })
    }

    /// Imports in-memory bytes (e.g. downloaded by the HTTP ingest endpoint) under
    /// a preferred filename, avoiding a round-trip through the temp directory.
    pub fn import_bytes(
        &self,
        preferred_filename: &str,
        bytes: &[u8],
    ) -> Result<(AssetMetadata, PathBuf)> {
        self.prepare_bytes(preferred_filename, bytes)?
            .publish(None, None)
    }

    pub fn prepare_bytes(&self, preferred_filename: &str, bytes: &[u8]) -> Result<PendingImport> {
        self.import_with(preferred_filename, |dest| {
            atomic_write(dest, bytes, false)
                .with_context(|| format!("failed to write {}", dest.display()))
        })
    }

    /// Allocates an unpublished asset and creates its original file once.
    /// Streaming callers use this to avoid reopening an SMB file with truncate
    /// or append semantics, both of which vary across NAS implementations.
    pub fn prepare_empty(&self, preferred_filename: &str) -> Result<PendingImport> {
        let id = Ulid::new().to_string();
        let filename = sanitize_filename(preferred_filename);
        let ext = Path::new(&filename)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_lowercase();
        let kind = classify_extension(&ext);
        let dir = self.asset_dir(&id);
        fs::create_dir(&dir)?;
        let dest = dir.join(&filename);
        let result = (|| -> Result<AssetMetadata> {
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&dest)
                .with_context(|| format!("failed to create {}", dest.display()))?;
            let now = Utc::now();
            Ok(AssetMetadata {
                id: id.clone(),
                filename: filename.clone(),
                ext,
                kind,
                width: 0,
                height: 0,
                file_size: 0,
                content_hash: String::new(),
                visual_hash: String::new(),
                external_path: None,
                duration_ms: None,
                fps: None,
                tags: Vec::new(),
                folders: Vec::new(),
                rating: 0,
                notes: String::new(),
                source_url: None,
                page_url: None,
                ocr_text: String::new(),
                ai_caption: String::new(),
                colors: Vec::new(),
                added_at: now,
                modified_at: now,
            })
        })();
        match result {
            Ok(meta) => Ok(PendingImport {
                storage: self.clone(),
                id,
                meta,
                path: dest,
                published: false,
            }),
            Err(err) => {
                let _ = fs::remove_dir_all(&dir);
                Err(err)
            }
        }
    }

    fn import_with(
        &self,
        preferred_filename: &str,
        write: impl FnOnce(&Path) -> Result<()>,
    ) -> Result<PendingImport> {
        let id = Ulid::new().to_string();
        let filename = sanitize_filename(preferred_filename);
        let ext = Path::new(&filename)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_lowercase();
        let kind = classify_extension(&ext);

        let dir = self.asset_dir(&id);
        fs::create_dir(&dir)?;
        let dest = dir.join(&filename);

        let result = (|| -> Result<AssetMetadata> {
            write(&dest)?;
            let file_size = fs::metadata(&dest)?.len();
            let now = Utc::now();
            let meta = AssetMetadata {
                id: id.clone(),
                filename: filename.clone(),
                ext,
                kind,
                width: 0,
                height: 0,
                file_size,
                content_hash: sha256_file(&dest)?,
                visual_hash: String::new(),
                external_path: None,
                duration_ms: None,
                fps: None,
                tags: Vec::new(),
                folders: Vec::new(),
                rating: 0,
                notes: String::new(),
                source_url: None,
                page_url: None,
                ocr_text: String::new(),
                ai_caption: String::new(),
                colors: Vec::new(),
                added_at: now,
                modified_at: now,
            };
            Ok(meta)
        })();

        match result {
            Ok(meta) => Ok(PendingImport {
                storage: self.clone(),
                id,
                meta,
                path: dest,
                published: false,
            }),
            Err(err) => {
                // Never leave half-imported, metadata-less folders behind.
                let _ = fs::remove_dir_all(&dir);
                Err(err)
            }
        }
    }

    /// Creates a metadata-only import that keeps the original file at its current
    /// location. The file is never removed when the library asset is deleted.
    pub fn prepare_external_file(&self, source_path: &Path) -> Result<PendingImport> {
        let source_path = source_path
            .canonicalize()
            .with_context(|| format!("failed to resolve {}", source_path.display()))?;
        let filename = source_path
            .file_name()
            .and_then(|n| n.to_str())
            .context("invalid source filename")?
            .to_string();
        let id = Ulid::new().to_string();
        let filename = sanitize_filename(&filename);
        let ext = Path::new(&filename)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_lowercase();
        let kind = classify_extension(&ext);
        let dir = self.asset_dir(&id);
        fs::create_dir(&dir)?;
        let now = Utc::now();
        let result = (|| -> Result<AssetMetadata> {
            let file_size = fs::metadata(&source_path)?.len();
            Ok(AssetMetadata {
                id: id.clone(),
                filename,
                ext,
                kind,
                width: 0,
                height: 0,
                file_size,
                content_hash: sha256_file(&source_path)?,
                visual_hash: String::new(),
                external_path: Some(source_path.to_string_lossy().into_owned()),
                duration_ms: None,
                fps: None,
                tags: Vec::new(),
                folders: Vec::new(),
                rating: 0,
                notes: String::new(),
                source_url: None,
                page_url: None,
                ocr_text: String::new(),
                ai_caption: String::new(),
                colors: Vec::new(),
                added_at: now,
                modified_at: now,
            })
        })();
        match result {
            Ok(meta) => Ok(PendingImport {
                storage: self.clone(),
                id,
                path: source_path,
                meta,
                published: false,
            }),
            Err(err) => {
                let _ = fs::remove_dir_all(&dir);
                Err(err)
            }
        }
    }

    /// Atomically persists metadata (write to temp file, then rename).
    pub fn write_metadata(&self, meta: &AssetMetadata) -> Result<()> {
        validate_asset_id(&meta.id)?;
        let path = self.metadata_path(&meta.id);
        atomic_write(&path, &serde_json::to_vec_pretty(meta)?, false)?;
        self.append_change('u', &meta.id)
    }

    pub fn read_metadata(&self, id: &str) -> Result<AssetMetadata> {
        validate_asset_id(id)?;
        let path = self.metadata_path(id);
        let content =
            fs::read_to_string(&path).with_context(|| format!("asset not found: {id}"))?;
        let meta: AssetMetadata = serde_json::from_str(&content)
            .with_context(|| format!("corrupt metadata: {}", path.display()))?;
        if meta.id != id
            || meta.filename.is_empty()
            || Path::new(&meta.filename).file_name() != Some(meta.filename.as_ref())
            || meta.filename.eq_ignore_ascii_case(METADATA_FILE)
        {
            bail!("inconsistent asset identity in {}", path.display());
        }
        Ok(meta)
    }

    /// Removes an asset folder together with its cached thumbnail / sprite.
    pub fn delete_asset(&self, id: &str) -> Result<()> {
        validate_asset_id(id)?;
        let dir = self.asset_dir(id);
        if dir.exists() {
            fs::remove_dir_all(&dir)
                .with_context(|| format!("failed to delete {}", dir.display()))?;
        }
        let _ = fs::remove_file(self.thumbnail_path(id));
        let _ = fs::remove_file(self.sprite_path(id));
        self.append_change('d', id)?;
        Ok(())
    }

    /// Scans all `<ULID>/metadata.json` files on disk so the SQLite index can be rebuilt anytime.
    /// Unreadable or corrupt entries are reported on stderr and skipped.
    pub fn scan_all_metadata(&self) -> Result<Vec<AssetMetadata>> {
        let mut items = Vec::new();
        let assets_dir = self.assets_root();
        if !assets_dir.exists() {
            return Ok(items);
        }

        for entry in fs::read_dir(&assets_dir)? {
            let entry = entry?;
            if !entry.file_type()?.is_dir() {
                continue;
            }
            let meta_path = entry.path().join(METADATA_FILE);
            if !meta_path.exists() {
                continue;
            }
            match self.read_metadata(&entry.file_name().to_string_lossy()) {
                Ok(meta) => items.push(meta),
                Err(err) => eprintln!("lumina: skipping {}: {err}", meta_path.display()),
            }
        }
        Ok(items)
    }
}

/// Asset ids are ULIDs (26 Crockford base32 chars). Rejecting anything else prevents
/// path traversal such as `../../etc` from MCP / HTTP / FFI callers.
pub fn validate_asset_id(id: &str) -> Result<()> {
    if id.len() == 26 && Ulid::from_string(id).is_ok() {
        Ok(())
    } else {
        bail!("invalid asset id: {id:?}")
    }
}

/// Strips path separators / control characters and bounds the length so any
/// user- or web-supplied name is safe to use as a single path segment.
pub fn sanitize_filename(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .map(|c| match c {
            '/' | '\\' | ':' | '\0' => '_',
            c if c.is_control() => '_',
            c => c,
        })
        .collect();
    let cleaned = cleaned.trim().trim_start_matches('.').trim();
    let mut name = if cleaned.is_empty() || cleaned.eq_ignore_ascii_case(METADATA_FILE) {
        "untitled".to_string()
    } else {
        cleaned.to_string()
    };

    if name.len() > MAX_FILENAME_BYTES {
        let path = Path::new(&name);
        let ext = path
            .extension()
            .and_then(|e| e.to_str())
            .filter(|e| e.len() <= 10)
            .map(|e| format!(".{e}"))
            .unwrap_or_default();
        let mut stem: String = String::new();
        for c in name.chars() {
            if stem.len() + c.len_utf8() + ext.len() > MAX_FILENAME_BYTES {
                break;
            }
            stem.push(c);
        }
        name = format!("{stem}{ext}");
    }
    name
}

pub fn classify_extension(ext: &str) -> MediaKind {
    match ext.to_ascii_lowercase().as_str() {
        "jpg" | "jpeg" | "png" | "heic" | "heif" | "webp" | "avif" | "tiff" | "tif" | "bmp"
        | "svg" | "psd" | "dng" | "arw" | "cr2" | "cr3" | "nef" | "raf" => MediaKind::Image,
        "gif" | "apng" => MediaKind::AnimatedImage,
        "mp4" | "mov" | "mkv" | "webm" | "avi" | "m4v" | "mpeg" | "mpg" | "ts" | "m2ts" => {
            MediaKind::Video
        }
        _ => MediaKind::Other,
    }
}

pub fn sha256_file(path: &Path) -> Result<String> {
    let mut file =
        fs::File::open(path).with_context(|| format!("failed to open {}", path.display()))?;
    let mut hasher = Sha256::new();
    std::io::copy(&mut file, &mut hasher)
        .with_context(|| format!("failed to hash {}", path.display()))?;
    Ok(format!("{:x}", hasher.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_traversal_ids() {
        assert!(validate_asset_id("../../etc/passwd").is_err());
        assert!(validate_asset_id("").is_err());
        assert!(validate_asset_id(&Ulid::new().to_string()).is_ok());
    }

    #[test]
    fn imported_original_survives_metadata_updates_and_invalid_identity_is_skipped() {
        let root = std::env::temp_dir().join(Ulid::new().to_string());
        let storage = LibraryStorage::open(&root).unwrap();
        let (mut meta, original) = storage
            .import_bytes("metadata.json.tmp", b"original")
            .unwrap();
        storage.write_metadata(&meta).unwrap();
        assert_eq!(fs::read(original).unwrap(), b"original");
        let id = meta.id.clone();
        meta.id = Ulid::new().to_string();
        fs::write(
            storage.metadata_path(&id),
            serde_json::to_vec(&meta).unwrap(),
        )
        .unwrap();
        assert!(storage.read_metadata(&id).is_err());
        assert!(storage.scan_all_metadata().unwrap().is_empty());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn sanitizes_filenames() {
        assert_eq!(sanitize_filename("../a/b.png"), "_a_b.png");
        assert_eq!(sanitize_filename("   "), "untitled");
        assert_eq!(sanitize_filename("metadata.json"), "untitled");
        assert_eq!(sanitize_filename("METADATA.JSON"), "untitled");
        assert_eq!(sanitize_filename(".hidden.png"), "hidden.png");
        assert_eq!(sanitize_filename(".."), "untitled");
        let long = format!("{}.jpg", "图".repeat(200));
        let out = sanitize_filename(&long);
        assert!(out.len() <= MAX_FILENAME_BYTES);
        assert!(out.ends_with(".jpg"));
    }
}
