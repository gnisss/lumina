use std::collections::{BTreeMap, VecDeque};
use std::io::{self, BufRead, Write};
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result, bail};
use chrono::Utc;
use lumina_core::LuminaLibrary;
use lumina_core::models::{AssetPatch, ChangeProposal, SearchFilter};
use lumina_core::storage::validate_asset_id;
use serde_json::{Value, json};
use ulid::Ulid;

use crate::lock;

const MAX_PENDING_PROPOSALS: usize = 200;
const DEFAULT_MCP_SEARCH_LIMIT: usize = 50;
const MAX_MCP_SEARCH_LIMIT: usize = 500;

/// Pending proposals keyed by `proposal_id` with insertion-order eviction.
#[derive(Default)]
struct ProposalStore {
    order: VecDeque<String>,
    items: BTreeMap<String, ChangeProposal>,
}

impl ProposalStore {
    fn insert(&mut self, proposal: ChangeProposal) {
        let id = proposal.proposal_id.clone();
        self.order.push_back(id.clone());
        self.items.insert(id, proposal);
        while self.order.len() > MAX_PENDING_PROPOSALS {
            if let Some(oldest) = self.order.pop_front() {
                self.items.remove(&oldest);
            }
        }
    }

    fn remove(&mut self, id: &str) -> Option<ChangeProposal> {
        let removed = self.items.remove(id)?;
        self.order.retain(|k| k != id);
        Some(removed)
    }

    fn list(&self) -> Vec<&ChangeProposal> {
        self.order
            .iter()
            .filter_map(|id| self.items.get(id))
            .collect()
    }
}

/// Standard MCP (Model Context Protocol) JSON-RPC 2.0 Stdio Server.
/// Compatible with Codex, Antigravity, Claude Desktop, and Cursor.
pub fn run_mcp_stdio(lib: Arc<Mutex<LuminaLibrary>>) -> Result<()> {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    let mut pending = ProposalStore::default();

    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }

        let req: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(err) => {
                let resp = json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": { "code": -32700, "message": format!("Parse error: {err}") }
                });
                writeln!(out, "{resp}")?;
                out.flush()?;
                continue;
            }
        };

        // Notifications have no id and must not receive a response.
        let Some(id) = req.get("id").cloned() else {
            continue;
        };
        let method = req.get("method").and_then(Value::as_str).unwrap_or("");
        let params = req.get("params").cloned().unwrap_or_else(|| json!({}));

        let response = match method {
            "initialize" => json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": { "tools": {} },
                    "serverInfo": {
                        "name": "lumina-mcp",
                        "version": env!("CARGO_PKG_VERSION")
                    }
                }
            }),
            "ping" => json!({ "jsonrpc": "2.0", "id": id, "result": {} }),
            "tools/list" => json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": { "tools": tool_definitions() }
            }),
            "tools/call" => {
                let name = params.get("name").and_then(Value::as_str).unwrap_or("");
                let args = params
                    .get("arguments")
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                match dispatch_tool(name, &args, &lib, &mut pending) {
                    Ok(payload) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{
                                "type": "text",
                                "text": serde_json::to_string_pretty(&payload)?
                            }]
                        }
                    }),
                    Err(err) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "isError": true,
                            "content": [{
                                "type": "text",
                                "text": format!("{err:#}")
                            }]
                        }
                    }),
                }
            }
            _ => json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": -32601, "message": format!("Method not found: {method}") }
            }),
        };

        writeln!(out, "{response}")?;
        out.flush()?;
    }

    Ok(())
}

fn tool_definitions() -> Value {
    json!([
        {
            "name": "search_assets",
            "description": "按自然语言关键词（支持中文分词外子串匹配）、标签、文件夹、媒体类型、主色调、最低评分或未打标状态检索灵感素材库",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": { "type": "string", "description": "搜索关键词（空格分隔多词为 AND）" },
                    "kind": { "type": "string", "enum": ["image", "video", "animated_image", "other"] },
                    "folder": { "type": "string" },
                    "include_tags": { "type": "array", "items": { "type": "string" } },
                    "exclude_tags": { "type": "array", "items": { "type": "string" } },
                    "min_rating": { "type": "integer", "minimum": 0, "maximum": 5 },
                    "hex_color": { "type": "string", "description": "主色调筛选，如 #355C7D" },
                    "min_color_ratio": { "type": "number", "minimum": 0, "maximum": 1 },
                    "untagged": { "type": "boolean", "description": "仅返回尚无标签的素材" },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 500, "default": 50 },
                    "offset": { "type": "integer", "minimum": 0, "default": 0 }
                }
            }
        },
        {
            "name": "get_asset",
            "description": "通过素材 ID 或 Lumina 的复制素材链接获取元数据、原文件路径、缩略图和视频雪碧图路径。支持多行链接。",
            "inputSchema": {
                "type": "object",
                "required": ["asset_id"],
                "properties": {
                    "asset_id": { "type": "string", "description": "素材 ID、lumina://asset/<ID>，或多条链接，每行一条" }
                }
            }
        },
        {
            "name": "list_folders",
            "description": "列出当前素材库所有文件夹（含空文件夹）及素材数量",
            "inputSchema": { "type": "object", "properties": {} }
        },
        {
            "name": "create_folder",
            "description": "新建自定义分类文件夹（持久化保存到 folders.json）",
            "inputSchema": {
                "type": "object",
                "required": ["name"],
                "properties": {
                    "name": { "type": "string", "description": "文件夹名称" }
                }
            }
        },
        {
            "name": "list_tags",
            "description": "列出当前素材库所有标签及使用频次",
            "inputSchema": { "type": "object", "properties": {} }
        },
        {
            "name": "library_info",
            "description": "获取素材库根目录路径、素材总数与撤销栈状态概览",
            "inputSchema": { "type": "object", "properties": {} }
        },
        {
            "name": "rebuild_index",
            "description": "从磁盘 metadata.json 重新构建 SQLite 搜索索引",
            "inputSchema": { "type": "object", "properties": {} }
        },
        {
            "name": "propose_changes",
            "description": "为素材拟定批量打标、归类、备注或画面描述修改计划（不会立即写入，需调用 apply_changes 确认）",
            "inputSchema": {
                "type": "object",
                "required": ["summary", "patches"],
                "properties": {
                    "summary": { "type": "string" },
                    "patches": {
                        "type": "array",
                        "minItems": 1,
                        "items": {
                            "type": "object",
                            "required": ["asset_id"],
                            "properties": {
                                "asset_id": { "type": "string" },
                                "add_tags": { "type": "array", "items": { "type": "string" } },
                                "remove_tags": { "type": "array", "items": { "type": "string" } },
                                "set_folders": { "type": "array", "items": { "type": "string" } },
                                "set_ai_caption": { "type": "string" },
                                "set_notes": { "type": "string" },
                                "set_rating": { "type": "integer", "minimum": 0, "maximum": 5 }
                            }
                        }
                    }
                }
            }
        },
        {
            "name": "list_pending_proposals",
            "description": "查看当前尚未应用的修改计划",
            "inputSchema": { "type": "object", "properties": {} }
        },
        {
            "name": "apply_changes",
            "description": "应用指定 proposal_id 的修改计划并写入撤销栈",
            "inputSchema": {
                "type": "object",
                "required": ["proposal_id"],
                "properties": {
                    "proposal_id": { "type": "string" }
                }
            }
        },
        {
            "name": "undo_changes",
            "description": "撤销最近一次通过 apply_changes 应用的批量修改",
            "inputSchema": { "type": "object", "properties": {} }
        }
    ])
}

fn dispatch_tool(
    name: &str,
    args: &Value,
    lib: &Arc<Mutex<LuminaLibrary>>,
    pending: &mut ProposalStore,
) -> Result<Value> {
    match name {
        "search_assets" => {
            let mut filter: SearchFilter =
                serde_json::from_value(args.clone()).context("invalid search_assets arguments")?;
            filter.limit = Some(
                filter
                    .limit
                    .unwrap_or(DEFAULT_MCP_SEARCH_LIMIT)
                    .clamp(1, MAX_MCP_SEARCH_LIMIT),
            );
            let mut guard = lock(lib);
            guard.refresh_if_changed()?;
            let items = guard.search(&filter)?;
            Ok(json!({ "count": items.len(), "items": items }))
        }
        "get_asset" => {
            let raw = args
                .get("asset_id")
                .and_then(Value::as_str)
                .context("missing asset_id")?;
            let ids: Vec<_> = raw
                .lines()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| s.strip_prefix("lumina://asset/").unwrap_or(s))
                .take(MAX_MCP_SEARCH_LIMIT + 1)
                .collect();
            if ids.is_empty() || ids.len() > MAX_MCP_SEARCH_LIMIT {
                bail!("请提供 1 到 {MAX_MCP_SEARCH_LIMIT} 条素材链接或 ID");
            }
            for id in &ids {
                validate_asset_id(id)?;
            }
            let guard = lock(lib);
            let read = |id: &str| -> Result<Value> {
                let meta = guard.get(id)?;
                let file_path = guard.storage.original_path(&meta);
                let thumb_path = guard.storage.thumbnail_path(id);
                let sprite_path = guard.storage.sprite_path(id);
                Ok(json!({
                    "metadata": meta,
                    "file_path": file_path,
                    "file_exists": file_path.exists(),
                    "thumbnail_path": thumb_path.exists().then_some(thumb_path),
                    "sprite_path": sprite_path.exists().then_some(sprite_path),
                }))
            };
            if ids.len() == 1 {
                return read(ids[0]);
            }
            let items: Vec<_> = ids
                .iter()
                .map(|id| {
                    read(id)
                        .unwrap_or_else(|_| json!({"asset_id":id, "error":"当前库无法读取该素材"}))
                })
                .collect();
            Ok(json!({"count": items.len(), "items": items}))
        }
        "list_folders" => {
            let mut guard = lock(lib);
            guard.refresh_if_changed()?;
            let counts: BTreeMap<String, usize> = guard.list_folders()?.into_iter().collect();
            Ok(json!({ "folders": counts }))
        }
        "create_folder" => {
            let name = args
                .get("name")
                .and_then(Value::as_str)
                .context("missing folder name")?;
            let guard = lock(lib);
            let created = guard.create_folder(name)?;
            let counts: BTreeMap<String, usize> = guard.list_folders()?.into_iter().collect();
            Ok(json!({ "created": created, "folders": counts }))
        }
        "list_tags" => {
            let mut guard = lock(lib);
            guard.refresh_if_changed()?;
            let counts: BTreeMap<String, usize> = guard.index.tag_counts()?.into_iter().collect();
            Ok(json!({ "tags": counts }))
        }
        "library_info" => {
            let mut guard = lock(lib);
            guard.refresh_if_changed()?;
            Ok(json!({
                "library_root": guard.storage.root(),
                "cache_dir": guard.storage.cache_root(),
                "total_assets": guard.index.count()?,
                "can_undo": guard.can_undo(),
                "pending_proposals": pending.items.len(),
            }))
        }
        "rebuild_index" => {
            let mut guard = lock(lib);
            let indexed = guard.rebuild_index()?;
            Ok(json!({ "indexed": indexed }))
        }
        "propose_changes" => {
            let summary = args
                .get("summary")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Agent 批量修改建议")
                .to_string();
            let patches: Vec<AssetPatch> =
                serde_json::from_value(args.get("patches").cloned().context("missing patches")?)
                    .context("invalid patches array")?;
            if patches.is_empty() {
                bail!("patches must not be empty");
            }
            {
                let guard = lock(lib);
                for patch in &patches {
                    validate_asset_id(&patch.asset_id)?;
                    // Fail early if an asset does not exist.
                    let _ = guard.get(&patch.asset_id)?;
                }
            }
            let proposal = ChangeProposal {
                proposal_id: Ulid::new().to_string(),
                source: "mcp-client".to_string(),
                summary,
                created_at: Utc::now(),
                patches,
            };
            pending.insert(proposal.clone());
            Ok(json!({
                "status": "pending_approval",
                "proposal": proposal
            }))
        }
        "list_pending_proposals" => {
            let list = pending.list();
            Ok(json!({ "count": list.len(), "proposals": list }))
        }
        "apply_changes" => {
            let proposal_id = args
                .get("proposal_id")
                .and_then(Value::as_str)
                .context("missing proposal_id")?;
            let proposal = pending
                .remove(proposal_id)
                .with_context(|| format!("unknown proposal_id: {proposal_id}"))?;
            let mut guard = lock(lib);
            match guard.apply_proposal(&proposal) {
                Ok(record) => Ok(json!({ "status": "applied", "undo_record": record })),
                Err(err) => {
                    // Put the proposal back so the caller can retry after fixing the issue.
                    pending.insert(proposal);
                    Err(err)
                }
            }
        }
        "undo_changes" => {
            let mut guard = lock(lib);
            let undone = guard.undo_last()?;
            Ok(json!({ "undone": undone }))
        }
        other => bail!("Unknown tool: {other}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn full_propose_apply_undo_flow() {
        let dir = std::env::temp_dir().join(format!("lumina-mcp-test-{}", Ulid::new()));
        let lib = Arc::new(Mutex::new(LuminaLibrary::open(&dir).unwrap()));
        let asset_id = {
            let guard = lock(&lib);
            let (meta, _) = guard.storage.import_bytes("sample.png", b"data").unwrap();
            guard.index.upsert(&meta).unwrap();
            meta.id
        };

        let mut pending = ProposalStore::default();
        let link = format!("lumina://asset/{asset_id}");
        let mut get =
            |s: &str| dispatch_tool("get_asset", &json!({"asset_id":s}), &lib, &mut pending);
        assert_eq!(get(&link).unwrap(), get(&asset_id).unwrap());
        let batch = get(&format!("{link}\n{link}")).unwrap();
        assert_eq!(batch["items"][1]["metadata"]["id"], asset_id);
        assert!(get("lumina://asset/../../outside").is_err());
        let bad = dispatch_tool(
            "search_assets",
            &json!({ "min_rating": "high" }),
            &lib,
            &mut pending,
        );
        assert!(bad.is_err());

        let proposed = dispatch_tool(
            "propose_changes",
            &json!({
                "summary": "打标签",
                "patches": [{ "asset_id": asset_id, "add_tags": ["测试"] }]
            }),
            &lib,
            &mut pending,
        )
        .unwrap();
        let pid = proposed["proposal"]["proposal_id"]
            .as_str()
            .unwrap()
            .to_string();

        assert_eq!(
            dispatch_tool("list_pending_proposals", &json!({}), &lib, &mut pending).unwrap()["count"],
            1
        );
        dispatch_tool(
            "apply_changes",
            &json!({ "proposal_id": pid }),
            &lib,
            &mut pending,
        )
        .unwrap();
        assert_eq!(
            dispatch_tool("list_tags", &json!({}), &lib, &mut pending).unwrap()["tags"]["测试"],
            1
        );
        assert_eq!(
            dispatch_tool("library_info", &json!({}), &lib, &mut pending).unwrap()["total_assets"],
            1
        );

        let undone = dispatch_tool("undo_changes", &json!({}), &lib, &mut pending).unwrap();
        assert_eq!(undone["undone"], "打标签");
        assert_eq!(
            dispatch_tool("list_tags", &json!({}), &lib, &mut pending).unwrap()["tags"],
            json!({})
        );

        std::fs::remove_dir_all(dir).ok();
    }
}
