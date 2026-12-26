mod assets;
#[cfg(target_os = "macos")]
pub(crate) mod bridge;
mod page;
#[cfg(test)]
mod tests;

use page::Page;
use std::collections::{BTreeMap, VecDeque};
use std::io::{self, BufRead, Write};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result, bail};
use chrono::Utc;
use lumina_core::models::{AssetPatch, ChangeProposal};
use lumina_core::storage::validate_asset_id;
use lumina_core::{LuminaLibrary, SessionHistory};
use serde_json::{Value, json};
use ulid::Ulid;

use crate::lock;

const MAX_PENDING_PROPOSALS: usize = 200;

/// Pending proposals keyed by `proposal_id` with insertion-order eviction.
#[derive(Default)]
struct ProposalStore {
    history: SessionHistory,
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
}
fn clip(text: &str, length: usize) -> String {
    match text.char_indices().nth(length) {
        Some((end, _)) => format!("{}…", &text[..end]),
        None => text.to_owned(),
    }
}

fn public_error(err: &anyhow::Error) -> String {
    if let Some(io) = err.downcast_ref::<io::Error>() {
        if io.kind() == io::ErrorKind::PermissionDenied {
            return "访问被 macOS 拒绝。请打开 Lumina 并连接同一素材库，确认已允许访问网络宗卷，再重试。".into();
        }
    }
    let message = err.to_string();
    if message.contains("/Volumes/") || message.contains("/Users/") {
        return "素材库读写失败，请检查共享连接、文件和访问权限".into();
    }
    clip(&message, 512)
}

struct Backend {
    root: PathBuf,
    cache: Option<PathBuf>,
    nas: bool,
    #[cfg(target_os = "macos")]
    client: Option<bridge::Client>,
    direct: Option<Arc<Mutex<LuminaLibrary>>>,
    session: ProposalStore,
}

impl Backend {
    fn call(&mut self, name: &str, args: &Value) -> Result<Value> {
        if self.direct.is_none() {
            #[cfg(target_os = "macos")]
            {
                if self.client.is_none() {
                    self.client = bridge::Client::connect(&self.root, self.nas)?;
                }
                if let Some(client) = &mut self.client {
                    match client.call(name, args) {
                        Ok(result) => return result.map_err(anyhow::Error::msg),
                        Err(_) => {
                            // An interrupted write may already be committed. Never replay it.
                            self.client = None;
                            bail!(
                                "Lumina 后台连接已中断，原会话已结束。请核对上次操作，未自动重试。"
                            );
                        }
                    }
                }
            }
            if self.nas {
                anyhow::ensure!(self.cache.is_some(), "NAS 素材库需要独立本机缓存");
                crate::require_share(&self.root)?;
                anyhow::ensure!(
                    self.root.join("assets").try_exists()?,
                    "NAS 目标不是已有的 Lumina 素材库"
                );
            }
            let lib = match &self.cache {
                Some(cache) if self.root.try_exists()? => {
                    LuminaLibrary::open_mcp_cached(self.root.clone(), std::path::absolute(cache)?)?
                }
                Some(cache) => {
                    LuminaLibrary::open_with_cache(&self.root, std::path::absolute(cache)?)?
                }
                None => LuminaLibrary::open(&self.root)?,
            };
            self.direct = Some(Arc::new(Mutex::new(lib)));
        }
        dispatch_tool(
            name,
            args,
            self.direct.as_ref().context("未连接素材库")?,
            &mut self.session,
        )
    }
}

pub fn run_mcp_stdio(root: PathBuf, cache: Option<PathBuf>, nas: bool) -> Result<()> {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    let mut backend = Backend {
        root,
        cache,
        nas,
        direct: None,
        #[cfg(target_os = "macos")]
        client: None,
        session: ProposalStore::default(),
    };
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
        let params = &req["params"];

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
                let empty = json!({});
                let args = params.get("arguments").unwrap_or(&empty);
                match backend.call(name, args) {
                    Ok(payload) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{
                                "type": "text",
                                "text": page::compact(payload)?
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
                                "text": public_error(&err)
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
    let text = json!({"type":"string"});
    let strings = json!({"type":"array","items":text});
    let number = json!({"type":"integer","minimum":0,"maximum":5});
    let mut tools = Vec::new();
    let mut add = |name: &str,
                   description: &str,
                   mut props: Value,
                   required: &[&str],
                   limit: usize| {
        if limit > 0 {
            props["limit"] =
                json!({"type":"integer","minimum":1,"maximum":page::MAX_ITEMS,"default":limit});
            props["offset"] = json!({"type":"integer","minimum":0});
            props["max_bytes"] = json!({"type":"integer","minimum":1024,"maximum":page::MAX_BYTES,"default":page::DEFAULT_BYTES});
        }
        let mut schema = json!({"type":"object","properties":props});
        if !required.is_empty() {
            schema["required"] = json!(required);
        }
        tools.push(json!({"name":name,"description":description,"inputSchema":schema}));
    };
    let detail = json!({"type":"string","enum":["id","summary","full"],"default":"summary"});
    let fields = json!({"type":"array","items":text,"description":"指定元数据字段，始终含 id"});
    add(
        "search_assets",
        "关键词空格分隔取交集。默认摘要，续页传 next_offset 到 offset。",
        json!({
            "query":text,"kind":{"type":"string","enum":["image","video","animated_image","other"]},
            "folder":text,"include_tags":strings,"exclude_tags":strings,"min_rating":number,
            "hex_color":text,"min_color_ratio":{"type":"number","minimum":0,"maximum":1},
            "untagged":{"type":"boolean"},"detail":detail,"fields":fields
        }),
        &[],
        10,
    );
    add(
        "get_asset",
        "素材 ID 或 lumina://asset/ID，每行一条，最多 500 项。按需获取路径，缺预览时生成。",
        json!({
            "asset_id":text,"detail":detail,"fields":fields,
            "media":{"type":"string","enum":["none","original","thumbnail","sprite","all"]}
        }),
        &["asset_id"],
        10,
    );
    add(
        "list_folders",
        "文件夹及数量，含空文件夹",
        json!({"query":text}),
        &[],
        20,
    );
    add(
        "create_folder",
        "新建分类",
        json!({"name":text}),
        &["name"],
        0,
    );
    add(
        "list_tags",
        "按频次列出标签，可筛关键词",
        json!({"query":text}),
        &[],
        20,
    );
    add(
        "library_info",
        "素材数与会话状态",
        json!({"include_paths":{"type":"boolean"}}),
        &[],
        0,
    );
    add("rebuild_index", "从磁盘全量重建索引", json!({}), &[], 0);
    add(
        "propose_changes",
        "仅拟定批量修改，获批准后用 apply_changes 写入",
        json!({
            "summary":text,"patches":{"type":"array","minItems":1,"items":{"type":"object","required":["asset_id"],
            "properties":{"asset_id":text,"add_tags":strings,"remove_tags":strings,"set_folders":strings,
            "set_ai_caption":text,"set_notes":text,"set_rating":number,"set_favorite":{"type":"boolean"}}}}
        }),
        &["summary", "patches"],
        0,
    );
    add(
        "list_pending_proposals",
        "待审批提案。传 proposal_id 和 full 可逐页看修改项",
        json!({
            "proposal_id":text,"detail":{"type":"string","enum":["summary","full"]}
        }),
        &[],
        20,
    );
    add(
        "apply_changes",
        "原子应用已批准提案",
        json!({"proposal_id":text}),
        &["proposal_id"],
        0,
    );
    add(
        "undo_changes",
        "撤销本会话最近一批修改，可指定 batch_id 核对",
        json!({"batch_id":text}),
        &[],
        0,
    );
    Value::Array(tools)
}

fn proposal_info(proposal: &ChangeProposal) -> Value {
    json!({"proposal_id":proposal.proposal_id,"summary":clip(&proposal.summary,80),
        "count":proposal.patches.len()})
}

fn list_proposals(args: &Value, pending: &ProposalStore) -> Result<Value> {
    let page = Page::new(args, 20)?;
    let full = args["detail"] == "full";
    if let Some(id) = args.get("proposal_id") {
        let proposal = pending
            .items
            .get(id.as_str().context("无效的提案编号")?)
            .context("本会话中没有该提案")?;
        if full {
            let mut result = page.list(
                "patches",
                proposal.patches.iter().skip(page.offset),
                |patch| Ok(serde_json::to_value(patch)?),
            )?;
            result["proposal_id"] = json!(proposal.proposal_id);
            return Ok(result);
        }
        return Ok(json!({"proposal":proposal_info(proposal)}));
    }
    page.list(
        "proposals",
        pending
            .order
            .iter()
            .skip(page.offset)
            .filter_map(|id| pending.items.get(id)),
        |p| {
            if full {
                Ok(serde_json::to_value(p)?)
            } else {
                Ok(proposal_info(p))
            }
        },
    )
}

fn dispatch_tool(
    name: &str,
    args: &Value,
    lib: &Arc<Mutex<LuminaLibrary>>,
    pending: &mut ProposalStore,
) -> Result<Value> {
    match name {
        "search_assets" => assets::search(args, lib),
        "get_asset" => assets::get(args, lib),
        "list_folders" | "list_tags" => {
            let page = Page::new(args, 20)?;
            let query = args["query"].as_str().unwrap_or("").trim();
            let mut guard = lock(lib);
            guard.refresh_if_changed()?;
            if name == "list_tags" {
                let tags = guard.index.tag_page(query, page.limit + 1, page.offset)?;
                drop(guard);
                page.counts("tags", tags)
            } else {
                let folders = guard.list_folders()?;
                drop(guard);
                let query = query.to_lowercase();
                page.counts(
                    "folders",
                    folders
                        .into_iter()
                        .filter(|(f, _)| query.is_empty() || f.to_lowercase().contains(&query))
                        .skip(page.offset),
                )
            }
        }
        "create_folder" => {
            let name = args["name"].as_str().context("需要文件夹名称")?;
            Ok(json!({"created":lock(lib).create_folder(name)?}))
        }
        "library_info" => {
            let mut guard = lock(lib);
            guard.refresh_if_changed()?;
            let mut result = json!({"total_assets":guard.index.count()?,
                "can_undo":pending.history.latest().is_some(),"pending_proposals":pending.items.len()});
            if args["include_paths"] == true {
                result["library_root"] = json!(guard.storage.root());
                result["cache_dir"] = json!(guard.storage.cache_root());
            }
            Ok(result)
        }
        "rebuild_index" => Ok(json!({"indexed":lock(lib).rebuild_index()?})),
        "propose_changes" => {
            let summary = args["summary"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Agent 批量修改建议")
                .to_string();
            let patches: Vec<AssetPatch> =
                serde_json::from_value(args["patches"].clone()).context("修改项格式有误")?;
            if patches.is_empty() {
                bail!("请提供修改项");
            }
            let mut guard = lock(lib);
            guard.refresh_if_changed()?;
            let mut failures = Vec::new();
            let mut failed = 0;
            for patch in &patches {
                if validate_asset_id(&patch.asset_id).is_err()
                    || !guard.index.has_asset(&patch.asset_id)?
                    || patch.set_rating.is_some_and(|n| n > 5)
                {
                    failed += 1;
                    if failures.len() < 10 {
                        failures.push(clip(&patch.asset_id, 32));
                    }
                }
            }
            drop(guard);
            if failed > 0 {
                bail!(
                    "修改项无效或素材不存在，未创建提案。失败 {failed} 项，前 10 个 ID 为 {}",
                    failures.join(", ")
                );
            }
            let proposal = ChangeProposal {
                proposal_id: Ulid::new().to_string(),
                source: "mcp-client".into(),
                summary,
                created_at: Utc::now(),
                patches,
            };
            let info = proposal_info(&proposal);
            pending.insert(proposal);
            Ok(json!({"status":"pending_approval","proposal":info}))
        }
        "list_pending_proposals" => list_proposals(args, pending),
        "apply_changes" => {
            let id = args["proposal_id"].as_str().context("缺少提案编号")?;
            let proposal = pending.items.get(id).context("本会话中没有该提案")?;
            let record = pending.history.apply(&mut lock(lib), proposal)?;
            let receipt = json!({"status":"applied","count":record.previous_states.len(),
                "undo_record":{"batch_id":record.batch_id}});
            pending.remove(id);
            Ok(receipt)
        }
        "undo_changes" => {
            let expected = args
                .get("batch_id")
                .map(|id| id.as_str().context("无效的撤销编号"))
                .transpose()?;
            match pending.history.undo(&lock(lib), expected)? {
                Some(record) => Ok(
                    json!({"undone":clip(&record.summary,80),"batch_id":record.batch_id,
                    "count":record.previous_states.len()}),
                ),
                None => Ok(json!({"undone":null,"count":0})),
            }
        }
        other => bail!("未知工具 {}", clip(other, 64)),
    }
}
