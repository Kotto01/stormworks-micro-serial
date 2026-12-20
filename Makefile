# SCS-8 development tasks
PYTHON ?= python3
LUA    ?= lua
LUAJIT ?= luajit

.PHONY: all vectors test crosscheck smoke bundle clean

all: vectors test crosscheck

# Regenerate the canonical vector set from the Python reference.
vectors:
	$(PYTHON) tools/gen_vectors.py

# Full offline conformance: Python + Lua suites on every engine.
test: vectors
	$(PYTHON) tests/test_scs8.py
	$(LUA) tests/test_scs8.lua
	$(LUAJIT) tests/test_scs8.lua
	$(LUA) tests/test_binding.lua
	$(LUAJIT) tests/test_binding.lua

# Cross-language check: Lua engines vs canonical vectors, byte-for-byte.
crosscheck: vectors
	$(PYTHON) python/crosscheck.py

# Build the paste-ready single-file bundles for in-game use.
bundle:
	mkdir -p dist
	$(PYTHON) tools/make_bundle.py examples/node.lua > dist/node.lua
	$(PYTHON) tools/make_bundle.py examples/hub.lua  > dist/hub.lua
	$(LUAJIT) -bl dist/node.lua > /dev/null
	$(LUAJIT) -bl dist/hub.lua  > /dev/null
	@echo "bundles written to dist/"

# End-to-end smoke test of the bundled node+hub examples.
smoke: bundle
	$(LUA) tests/test_examples.lua
	$(LUAJIT) tests/test_examples.lua

clean:
	rm -rf dist tests/results_lua.json tests/results_luajit.json