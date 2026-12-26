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
    let mut get = |s: &str| dispatch_tool("get_asset", &json!({"asset_id":s}), &lib, &mut pending);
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
