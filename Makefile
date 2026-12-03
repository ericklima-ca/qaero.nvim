.PHONY: build build-release test test-go test-lua test-integration test-e2e test-e2e-sqlite test-docker bench clean

build:
	@./scripts/build.sh

build-release:
	@./scripts/build.sh --release

test: test-go test-lua

test-go:
	@cd engine && go test -race -count=1 ./...

test-lua:
	@nvim --headless -u NONE -l tests/lua/run.lua

test-integration:
	@cd engine && go test -race -tags=integration -v -count=1 ./...

test-e2e-sqlite: build
	@nvim --headless -u NONE -l tests/e2e/sqlite_run.lua

test-e2e: build test-e2e-sqlite
	@nvim --headless -u NONE -l tests/e2e/run.lua

test-docker:
	@./scripts/test-docker-pg.sh

bench: build
	@nvim --headless -u NONE -l tests/bench/run.lua

clean:
	@rm -rf bin dist
