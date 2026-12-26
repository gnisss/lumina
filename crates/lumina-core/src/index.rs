use std::path::Path;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use chrono::SecondsFormat;
use rusqlite::{Connection, Transaction, params, params_from_iter, types::Value as SqlValue};

use crate::models::{AssetMetadata, SearchFilter, parse_hex_color};

/// Bump whenever the schema changes. The index is a disposable cache rebuilt from
/// `metadata.json`, so a mismatch simply drops and recreates the tables.
const SCHEMA_VERSION: i64 = 3;
const DEFAULT_LIMIT: usize = 500;
/// Squared RGB distance under which two colors are treated as "the same" (~48 per channel).
const COLOR_MATCH_DIST_SQ: i32 = 48 * 48 * 3;
const DEFAULT_MIN_COLOR_RATIO: f32 = 0.05;

/// Local SQLite metadata index. Free-text search uses lowercase substring matching on a
/// denormalized `search_text` column, which (unlike FTS5's `unicode61` tokenizer) works
/// for Chinese queries such as "黄昏". Tags and folders live in side tables so faceted
/// filters and tag/folder counts are pure SQL.
pub struct LibraryIndex {
    conn: Connection,
}

impl LibraryIndex {
    pub fn open(db_path: &Path) -> Result<Self> {
        let conn = Connection::open(db_path)?;
        Self::init(conn)
    }

    /// In-memory index, handy for tests.
    pub fn open_in_memory() -> Result<Self> {
        Self::init(Connection::open_in_memory()?)
    }

    fn init(conn: Connection) -> Result<Self> {
        // The HTTP server, MCP server and app may share one library: wait instead of failing.
        conn.busy_timeout(Duration::from_secs(5))?;
        conn.execute_batch(
            "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;",
        )?;

        let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version != SCHEMA_VERSION {
            conn.execute_batch(
                r#"
                DROP TABLE IF EXISTS assets_fts;
                DROP TABLE IF EXISTS asset_tags;
                DROP TABLE IF EXISTS asset_folders;
                DROP TABLE IF EXISTS assets;
                DROP TABLE IF EXISTS mcp_checkpoint;
                "#,
            )?;
        }

        conn.execute_batch(&format!(
            r#"
            CREATE TABLE IF NOT EXISTS assets (
                id TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                rating INTEGER NOT NULL DEFAULT 0,
                tag_count INTEGER NOT NULL DEFAULT 0,
                added_at TEXT NOT NULL,
                search_text TEXT NOT NULL,
                metadata_json TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_assets_order ON assets(added_at DESC, id DESC);
            DROP INDEX IF EXISTS idx_assets_added_at;
            CREATE INDEX IF NOT EXISTS idx_assets_kind ON assets(kind);
            CREATE INDEX IF NOT EXISTS idx_assets_hash ON assets(json_extract(metadata_json,'$.content_hash'));
            CREATE INDEX IF NOT EXISTS idx_assets_width ON assets(kind,json_extract(metadata_json,'$.width'));

            CREATE TABLE IF NOT EXISTS asset_tags (
                asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                tag TEXT NOT NULL,
                PRIMARY KEY (asset_id, tag)
            );
            CREATE INDEX IF NOT EXISTS idx_asset_tags_tag ON asset_tags(tag);

            CREATE TABLE IF NOT EXISTS asset_folders (
                asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                folder TEXT NOT NULL,
                PRIMARY KEY (asset_id, folder)
            );
            CREATE INDEX IF NOT EXISTS idx_asset_folders_folder ON asset_folders(folder);

            PRAGMA user_version = {SCHEMA_VERSION};
            "#
        ))?;
        Ok(Self { conn })
    }

    pub fn upsert(&self, meta: &AssetMetadata) -> Result<()> {
        self.with_upserts(std::slice::from_ref(meta), || Ok(()))
    }

    pub(crate) fn with_upserts(
        &self,
        items: &[AssetMetadata],
        persist: impl FnOnce() -> Result<()>,
    ) -> Result<()> {
        let tx = self.conn.unchecked_transaction()?;
        for meta in items {
            upsert_in(&tx, meta)?;
        }
        persist().context("persist source metadata failed")?;
        tx.commit()
            .context("commit SQLite import transaction failed")?;
        Ok(())
    }

    /// Check the source of truth on open without rewriting unchanged rows or facets.
    pub(crate) fn refresh(&self, items: &[AssetMetadata]) -> Result<()> {
        let tx = self.conn.unchecked_transaction()?;
        let mut existing = tx
            .prepare("SELECT id, metadata_json FROM assets")?
            .query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            })?
            .collect::<rusqlite::Result<std::collections::HashMap<_, _>>>()?;
        for meta in items {
            if let Some(json) = existing.remove(&meta.id)
                && json == serde_json::to_string(meta)?
            {
                continue;
            }
            upsert_in(&tx, meta)?;
        }
        for id in existing.keys() {
            tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?
                .execute([id])?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Replaces the whole index with `items` in a single transaction, so assets deleted
    /// on disk also disappear from the index.
    pub fn rebuild(&self, items: &[AssetMetadata]) -> Result<()> {
        let tx = self.conn.unchecked_transaction()?;
        tx.execute_batch("DELETE FROM asset_tags; DELETE FROM asset_folders; DELETE FROM assets;")?;
        for item in items {
            upsert_in(&tx, item)?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn remove(&self, id: &str) -> Result<()> {
        self.conn
            .execute("DELETE FROM assets WHERE id = ?1", params![id])?;
        Ok(())
    }

    pub fn indexed_asset(&self, id: &str) -> Result<Option<AssetMetadata>> {
        use rusqlite::OptionalExtension;
        let text = self
            .conn
            .prepare_cached("SELECT metadata_json FROM assets WHERE id=?1")?
            .query_row([id], |r| r.get::<_, String>(0))
            .optional()?;
        Ok(text.map(|s| serde_json::from_str(&s)).transpose()?)
    }

    pub fn has_asset(&self, id: &str) -> Result<bool> {
        Ok(self
            .conn
            .prepare_cached("SELECT EXISTS(SELECT 1 FROM assets WHERE id=?1)")?
            .query_row([id], |row| row.get(0))?)
    }

    pub(crate) fn checkpoint(&self) -> Result<Option<String>> {
        use rusqlite::OptionalExtension;
        self.conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS mcp_checkpoint (
            slot INTEGER PRIMARY KEY, data TEXT NOT NULL, row_count INTEGER NOT NULL)",
        )?;
        Ok(self
            .conn
            .query_row(
                "SELECT data FROM mcp_checkpoint
            WHERE slot=1 AND row_count=(SELECT COUNT(*) FROM assets)",
                [],
                |r| r.get(0),
            )
            .optional()?)
    }

    pub(crate) fn set_checkpoint(&self, data: Option<&str>) -> Result<()> {
        if let Some(data) = data {
            self.conn.execute(
                "INSERT OR REPLACE INTO mcp_checkpoint
                VALUES(1, ?1, (SELECT COUNT(*) FROM assets))",
                [data],
            )?;
        } else {
            self.conn.execute("DELETE FROM mcp_checkpoint", [])?;
        }
        Ok(())
    }

    pub(crate) fn hash_matches(&self, hash: &str) -> Result<Vec<AssetMetadata>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT metadata_json FROM assets WHERE json_extract(metadata_json,'$.content_hash') IN (?1, '')")?;
        stmt.query_map([hash], |r| r.get::<_, String>(0))?
            .map(|v| Ok(serde_json::from_str(&v?)?))
            .collect()
    }

    pub(crate) fn visual_matches(&self, candidate: &AssetMetadata) -> Result<Vec<String>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT id, json_extract(metadata_json,'$.visual_hash') FROM assets WHERE kind=?1
             AND json_extract(metadata_json,'$.width') BETWEEN ?2 AND ?3
             AND json_extract(metadata_json,'$.height') BETWEEN ?4 AND ?5",
        )?;
        let (w, h) = (candidate.width, candidate.height);
        let hash = u64::from_str_radix(&candidate.visual_hash, 16)?;
        let mut ids = Vec::new();
        for row in stmt.query_map(
            params![
                candidate.kind.as_str(),
                w - w / 20,
                w.saturating_add(w / 20),
                h - h / 20,
                h.saturating_add(h / 20)
            ],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        )? {
            let (id, value) = row?;
            if let Ok(other) = u64::from_str_radix(&value, 16)
                && (other ^ hash).count_ones() <= 4
            {
                ids.push(id);
            }
        }
        Ok(ids)
    }

    pub fn count(&self) -> Result<usize> {
        let n: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))?;
        Ok(n as usize)
    }

    /// `(tag, usage_count)` sorted by count desc, then name.
    pub fn tag_counts(&self) -> Result<Vec<(String, usize)>> {
        self.facet_counts(
            "SELECT tag, COUNT(*) AS c FROM asset_tags GROUP BY tag ORDER BY c DESC, tag",
        )
    }

    pub fn tag_page(
        &self,
        query: &str,
        limit: usize,
        offset: usize,
    ) -> Result<Vec<(String, usize)>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT tag, COUNT(*) AS n FROM asset_tags WHERE ?1='' OR instr(lower(tag),lower(?1)) > 0
             GROUP BY tag ORDER BY n DESC, tag LIMIT ?2 OFFSET ?3")?;
        let rows = stmt.query_map(params![query, limit, offset], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn frequent_tags(&self, limit: u32) -> Result<Vec<String>> {
        let mut stmt = self.conn.prepare(
            "SELECT tag FROM asset_tags WHERE length(tag) BETWEEN 1 AND 24
             GROUP BY tag ORDER BY COUNT(*) DESC, tag LIMIT ?1",
        )?;
        let rows = stmt.query_map([limit], |row| row.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// `(folder, asset_count)` sorted by name.
    pub fn folder_counts(&self) -> Result<Vec<(String, usize)>> {
        self.facet_counts(
            "SELECT folder, COUNT(*) FROM asset_folders GROUP BY folder ORDER BY folder",
        )
    }

    pub(crate) fn has_folder(&self, name: &str) -> Result<bool> {
        Ok(self.conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM asset_folders WHERE folder = ?1)",
            [name],
            |row| row.get(0),
        )?)
    }

    pub(crate) fn folder_asset_ids(&self, name: &str) -> Result<Vec<String>> {
        let mut stmt = self
            .conn
            .prepare("SELECT asset_id FROM asset_folders WHERE folder = ?1")?;
        let rows = stmt.query_map([name], |row| row.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn facet_counts(&self, sql: &str) -> Result<Vec<(String, usize)>> {
        let mut stmt = self.conn.prepare(sql)?;
        let rows = stmt.query_map([], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? as usize))
        })?;
        Ok(rows.collect::<std::result::Result<_, _>>()?)
    }

    pub fn query(&self, filter: &SearchFilter) -> Result<Vec<AssetMetadata>> {
        self.query_rows(filter, false, |_, meta| {
            meta.context("missing asset metadata")
        })
    }

    pub fn query_ids(&self, filter: &SearchFilter) -> Result<Vec<String>> {
        self.query_rows(filter, true, |text, meta| Ok(meta.map_or(text, |m| m.id)))
    }

    fn query_rows<T>(
        &self,
        filter: &SearchFilter,
        ids_only: bool,
        project: impl Fn(String, Option<AssetMetadata>) -> Result<T>,
    ) -> Result<Vec<T>> {
        let mut clauses: Vec<String> = Vec::new();
        let mut args: Vec<SqlValue> = Vec::new();

        if let Some(kind) = &filter.kind {
            clauses.push("kind = ?".into());
            args.push(kind.as_str().to_string().into());
        }
        if let Some(min_rating) = filter.min_rating.filter(|r| *r > 0) {
            clauses.push("rating >= ?".into());
            args.push(i64::from(min_rating).into());
        }
        if filter.untagged {
            clauses.push("tag_count = 0".into());
        }
        // Drive sparse queries from the matching IDs. For broad matches keep
        // the ordered scan so LIMIT can stop before materializing a large list.
        for (table, key, values, exclude) in [
            ("asset_folders", "folder", filter.folder.as_slice(), false),
            ("asset_tags", "tag", filter.include_tags.as_slice(), false),
            ("asset_tags", "tag", filter.exclude_tags.as_slice(), true),
        ] {
            for value in values.iter().map(|s| s.trim()).filter(|s| !s.is_empty()) {
                let sparse = !exclude
                    && !self
                        .conn
                        .prepare_cached(&format!(
                            "SELECT EXISTS(SELECT 1 FROM {table} WHERE {key}=? LIMIT 1 OFFSET ?2)"
                        ))?
                        .query_row(params![value, DEFAULT_LIMIT], |r| r.get::<_, bool>(0))?;
                clauses.push(if sparse {
                    format!("id IN (SELECT asset_id FROM {table} WHERE {key}=?)")
                } else {
                    let op = if exclude { "NOT EXISTS" } else { "EXISTS" };
                    format!("{op} (SELECT 1 FROM {table} WHERE asset_id=assets.id AND {key}=?)")
                });
                args.push(value.to_owned().into());
            }
        }
        if let Some(q) = &filter.query {
            for term in q.to_lowercase().split_whitespace() {
                clauses.push("instr(search_text, ?) > 0".into());
                args.push(term.to_string().into());
            }
        }

        let limit = filter.limit.unwrap_or(DEFAULT_LIMIT);
        let offset = filter.offset.unwrap_or(0);
        let color = match filter
            .hex_color
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(raw) => match parse_hex_color(raw) {
                Some(rgb) => Some(rgb),
                None => bail!("invalid hex_color: {raw:?} (expected #RRGGBB)"),
            },
            None => None,
        };

        if limit == 0 {
            return Ok(Vec::new());
        }
        let fast_ids = ids_only && color.is_none();
        let mut sql = String::from(if fast_ids {
            "SELECT id FROM assets"
        } else {
            "SELECT metadata_json FROM assets"
        });
        if !clauses.is_empty() {
            sql.push_str(" WHERE ");
            sql.push_str(&clauses.join(" AND "));
        }
        sql.push_str(" ORDER BY added_at DESC, id DESC");
        // Color matching needs the decoded swatches, so pagination happens in Rust then.
        if color.is_none() {
            sql.push_str(" LIMIT ? OFFSET ?");
            args.push(i64::try_from(limit)?.into());
            args.push(i64::try_from(offset)?.into());
        }

        let mut stmt = self.conn.prepare_cached(&sql)?;
        let rows = stmt.query_map(params_from_iter(args.iter()), |row| row.get::<_, String>(0))?;

        let mut results = Vec::new();
        let mut skipped = 0usize;
        for row in rows {
            let text = row?;
            if fast_ids {
                results.push(project(text, None)?);
                continue;
            }
            let meta: AssetMetadata = serde_json::from_str(&text)?;
            if let Some(target) = color {
                let min_ratio = filter.min_color_ratio.unwrap_or(DEFAULT_MIN_COLOR_RATIO);
                if !matches_color(&meta, target, min_ratio) {
                    continue;
                }
                if skipped < offset {
                    skipped += 1;
                    continue;
                }
            }
            results.push(project(text, Some(meta))?);
            if results.len() >= limit {
                break;
            }
        }
        Ok(results)
    }
}

fn upsert_in(tx: &Transaction<'_>, meta: &AssetMetadata) -> Result<()> {
    let json = serde_json::to_string(meta)?;
    fn unique(values: &[String]) -> Vec<&str> {
        let mut seen = std::collections::HashSet::new();
        values
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty() && seen.insert(*s))
            .collect()
    }
    let unique_tags = unique(&meta.tags);
    tx.prepare_cached(
        r#"
        INSERT INTO assets (id, kind, rating, tag_count, added_at, search_text, metadata_json)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
        ON CONFLICT(id) DO UPDATE SET
            kind = excluded.kind,
            rating = excluded.rating,
            tag_count = excluded.tag_count,
            added_at = excluded.added_at,
            search_text = excluded.search_text,
            metadata_json = excluded.metadata_json
        "#,
    )?
    .execute(params![
        meta.id,
        meta.kind.as_str(),
        meta.rating,
        unique_tags.len() as i64,
        meta.added_at.to_rfc3339_opts(SecondsFormat::Micros, true),
        meta.search_text(),
        json,
    ])?;

    tx.prepare_cached("DELETE FROM asset_tags WHERE asset_id = ?1")?
        .execute(params![meta.id])?;
    tx.prepare_cached("DELETE FROM asset_folders WHERE asset_id = ?1")?
        .execute(params![meta.id])?;
    {
        let mut tag_stmt =
            tx.prepare_cached("INSERT OR IGNORE INTO asset_tags (asset_id, tag) VALUES (?1, ?2)")?;
        for tag in unique_tags {
            tag_stmt.execute(params![meta.id, tag])?;
        }
        let mut folder_stmt = tx.prepare_cached(
            "INSERT OR IGNORE INTO asset_folders (asset_id, folder) VALUES (?1, ?2)",
        )?;
        for folder in unique(&meta.folders) {
            folder_stmt.execute(params![meta.id, folder])?;
        }
    }
    Ok(())
}

fn matches_color(meta: &AssetMetadata, (tr, tg, tb): (u8, u8, u8), min_ratio: f32) -> bool {
    meta.colors.iter().any(|swatch| {
        if swatch.ratio < min_ratio {
            return false;
        }
        let Some((r, g, b)) = parse_hex_color(&swatch.hex) else {
            return false;
        };
        let dr = i32::from(r) - i32::from(tr);
        let dg = i32::from(g) - i32::from(tg);
        let db = i32::from(b) - i32::from(tb);
        dr * dr + dg * dg + db * db <= COLOR_MATCH_DIST_SQ
    })
}
