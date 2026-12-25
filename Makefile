.PHONY: rust-build rust-release rust-test rust-clippy run-http run-mcp print-token swift-build run app dmg extension package

LIBRARY ?= ./library
PORT ?= 41590

rust-build:
	cargo build --workspace

rust-release:
	cargo build --workspace --release

rust-test:
	cargo test --workspace

rust-clippy:
	cargo clippy --workspace --all-targets -- -D warnings

run-http:
	cargo run -p lumina-server -- --http --port $(PORT) --library "$(LIBRARY)"

run-mcp:
	cargo run -p lumina-server -- --mcp --library "$(LIBRARY)"

print-token:
	cargo run -q -p lumina-server -- --print-token --library "$(LIBRARY)"

swift-build:
	cd macos && swift build

run:
	cd macos && swift run LuminaApp

app:
	./scripts/package-app.sh

dmg:
	./scripts/package-app.sh --dmg

extension:
	./scripts/package-extension.sh

package: dmg extension

.PHONY: privacy-hooks privacy-check release-draft

privacy-hooks:
	git config --local core.hooksPath "$(CURDIR)/.githooks"
	git rev-list --max-parents=0 HEAD > "$$(git rev-parse --git-common-dir)/info/lumina-root"

privacy-check:
	python3 scripts/privacy.py index
	python3 scripts/privacy.py history

release-draft:
	python3 -B scripts/release.py
