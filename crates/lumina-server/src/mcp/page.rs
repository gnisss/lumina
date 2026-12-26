//! Bound the UTF-8 size of the compact JSON sent as MCP text, not the
//! transport envelope. This is deterministic across clients and tokenizers.
use anyhow::{Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};

pub const DEFAULT_BYTES: usize = 12 * 1024;
pub const MAX_BYTES: usize = 128 * 1024;
pub const MAX_ITEMS: usize = 500;

#[derive(Deserialize)]
pub struct Page {
    pub offset: usize,
    pub limit: usize,
    pub max_bytes: usize,
}

impl Page {
    pub fn new(args: &Value, default_limit: usize) -> Result<Self> {
        let page: Self = serde_json::from_value(json!({
            "offset": args.get("offset").cloned().unwrap_or(json!(0)),
            "limit": args.get("limit").cloned().unwrap_or(json!(default_limit)),
            "max_bytes": args.get("max_bytes").cloned().unwrap_or(json!(DEFAULT_BYTES)),
        }))?;
        ensure!(
            (1..=MAX_ITEMS).contains(&page.limit) && page.offset <= i64::MAX as usize,
            "limit 需为 1–500，offset 需为非负整数"
        );
        ensure!(
            (1024..=MAX_BYTES).contains(&page.max_bytes),
            "max_bytes 需为 1024–131072"
        );
        Ok(page)
    }

    pub fn single(&self, item: Value) -> Result<Value> {
        let bytes = serde_json::to_vec(&item)?.len();
        ensure!(
            bytes <= self.max_bytes,
            "单项需 {bytes} 字节，请缩减 fields 或调高 max_bytes"
        );
        Ok(item)
    }

    /// Input has already skipped offset. Pull at most one lookahead row and
    /// never invoke expensive media generation for the lookahead.
    pub fn list<T>(
        &self,
        key: &str,
        rows: impl IntoIterator<Item = T>,
        mut render: impl FnMut(T) -> Result<Value>,
    ) -> Result<Value> {
        let mut bytes = 160; // reserve the envelope including next_offset
        let mut values = Vec::new();
        let mut more = false;
        for row in rows {
            if values.len() == self.limit {
                more = true;
                break;
            }
            let item = render(row)?;
            let size = serde_json::to_vec(&item)?.len() + 1;
            if bytes + size > self.max_bytes {
                // Never report an empty page with a cursor pointing to itself.
                ensure!(
                    !values.is_empty(),
                    "第 {} 项超出预算，至少需 {} 字节。请缩减 fields、使用摘要或调高 max_bytes",
                    self.offset + 1,
                    bytes + size
                );
                more = true;
                break;
            }
            bytes += size;
            values.push(item);
        }
        let count = values.len();
        let mut result = json!({"count":count, "has_more":more, (key):values});
        if more {
            result["next_offset"] = json!(self.offset + count);
        }
        Ok(result)
    }

    pub fn counts(
        &self,
        key: &str,
        rows: impl IntoIterator<Item = (String, usize)>,
    ) -> Result<Value> {
        let mut result = self.list(key, rows, |(name, n)| Ok(json!({(name):n})))?;
        let mut counts = serde_json::Map::new();
        for item in result[key].take().as_array_mut().unwrap() {
            counts.append(item.as_object_mut().unwrap());
        }
        result[key] = Value::Object(counts);
        Ok(result)
    }
}

// Keep the traditional {"tags": {name: count}} contract, including the
// frequency ordering that would otherwise be lost in serde_json's BTreeMap.
pub fn compact(mut value: Value) -> Result<String> {
    use serde::ser::{SerializeMap, Serializer};
    let Some(tags) = value.get_mut("tags").and_then(Value::as_object_mut) else {
        return Ok(serde_json::to_string(&value)?);
    };
    let mut entries = std::mem::take(tags).into_iter().collect::<Vec<_>>();
    entries.sort_by_key(|(_, count)| std::cmp::Reverse(count.as_u64()));
    struct Counts(Vec<(String, Value)>);
    impl serde::Serialize for Counts {
        fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
            serializer.collect_map(self.0.iter().map(|(k, v)| (k, v)))
        }
    }
    let mut serializer = serde_json::Serializer::new(Vec::new());
    let mut map = serializer.serialize_map(None)?;
    for (key, item) in value.as_object().unwrap() {
        if key != "tags" {
            map.serialize_entry(key, item)?;
        }
    }
    map.serialize_entry("tags", &Counts(entries))?;
    map.end()?;
    Ok(String::from_utf8(serializer.into_inner())?)
}
