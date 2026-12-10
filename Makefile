# The release pipeline, one target per step, in the order they run.
#
#   make vendor      fetch, verify and unpack the TeX Live tree -> vendor/ (network, 5 GB)
#   make test        every check that runs without Docker or network
#   make sha256      rebuild the SHA-256 wasm module and embed it in kpse-resolve.cjs (needs Rust)
#   make fontlist    generate xetexfontlist.txt with otfinfo  -> $(DIST)/xetexfontlist.txt
#   make luanames    generate luaotfload-names.lua, the LuaTeX font database (needs the
#                    luatex-wasm image)                        -> $(DIST)/luaotfload-names.lua
#   make bundles     pack the vendored texmf tree, plus the
#                    font list, into per-package bundles       -> wasm-build/dist/bundles
#   make format      dump the pdfTeX, XeTeX and LuaTeX formats from
#                    the tree                                  -> wasm-build/dist/{pdftex,xetex,luatex}.fmt
#   make inventory   what the linker put in every engine    -> receipts/LINK-INVENTORY.*.json
#   make source      the corresponding-source archive        -> dist-source/
#   make publish-source TAG=engines-2026.1
#                    tag HEAD, create a GitHub Release, upload the archive; prints its URL
#   make stage SOURCE_URL=https://github.com/.../releases/download/<tag>/<archive>
#                    assemble staged/ and run the gate; prints the manifest SHA-256
#   make release [TAG=engines-2026.1]   (default: engines-YYYY.MM.DD)
#                    test, source, publish-source, stage, and annotate the release
#                    with the manifest hash — the whole chain, refusing early on a
#                    dirty tree or an existing tag; ends by printing the next
#                    steps rather than running them
#   make mirror      build the mirror LibrePaper serves from staged/       -> mirror/
#                    (MANIFEST_SHA256=<digest> pins a reviewed hash instead)
#
# Publishing mirror/ happens from ../librepaper: tools/assets/mirror publish.
#
# `make engines` builds every engine into wasm-build/dist with Docker;
# `make rebuild` does that and then regenerates all the data and receipts.

TEXMF_DIST  ?= vendor/texlive-2026/texlive-20260301-texmf/texmf-dist
TEXMF_VAR   ?= vendor/texlive-2026/texmf-var
DIST        ?= wasm-build/dist
BUNDLES     ?= $(DIST)/bundles
STAGED      ?= staged
SOURCE_OUT  ?= dist-source
IMAGE       ?= librepaper-pdftex-wasm
FAMILIES    ?= pdftex bibtex bibtex8 biber makeindex xetex luatex dvipdfm
MIRROR      ?= mirror
TEXMF_ARGS   = --texmf $(TEXMF_DIST) --texmf $(TEXMF_VAR)
TEXLIVE_REF  = $(shell cat wasm-build/texlive-source-2026.ref)
DOCKER_RUN   = docker run --rm --platform linux/amd64 -v $(abspath $(DIST)):/dist
DOCKER_BUILD = docker buildx build --platform linux/amd64 --load

.PHONY: help vendor sha256 test fontlist luanames bundles format inventory source publish-source stage check release release-tagged clean-staged mirror engines rebuild

BIBER_IMAGE ?= librepaper-biber-wasm-experimental
BIBER_OUT ?= $(DIST)
.DEFAULT_GOAL := help
.PHONY: biber-vendor-check biber-build biber-smoke biber-browser-check

biber-vendor-check:  ## Verify the pinned TeXlyre Biber source snapshot
	node tools/check-biber-vendor.mjs

biber-build: biber-vendor-check  ## Build and smoke Biber WASM with Docker (network required)
	docker build -f wasm-build/Dockerfile.biber -t $(BIBER_IMAGE) .
	mkdir -p "$(BIBER_OUT)"
	docker run --rm -v "$(abspath $(BIBER_OUT)):/out" $(BIBER_IMAGE)

biber-smoke:  ## Run the Node smoke check on existing Biber artifacts
	node wasm-build/biber-smoke.cjs "$(BIBER_OUT)"

biber-browser-check:  ## Exercise pdfTeX and Biber in Chromium (needs built engines, bundles, pdftotext)
	node wasm-build/biber-browser-check.mjs $(BIBER_CHECK_ARGS)

help:  ## List targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | sed 's/:.*## /  /'

vendor:  ## Fetch, verify (signature and hash) and unpack the TeX Live tree, then generate the font map
	tools/vendor-texlive.sh

test:  ## Unit tests, pin check, and the resolver test
	node tools/check-biber-vendor.mjs
	node tools/check-pins.mjs
	node tools/stage-release.test.mjs
	node tools/build-bundles.test.mjs
	node tools/build-mirror.test.mjs
	node tools/latexml-release.test.mjs
	node tools/link-inventory-latexml.test.mjs
	node tools/link-inventory-relative.test.mjs
	node wasm-build/latexml-worker.test.cjs
	node wasm-build/retain.test.cjs
	node wasm-build/write-latexml-receipt.test.mjs
	node wasm-build/kpse-resolve.test.cjs
	node wasm-build/bundle-mode.test.cjs

sha256:  ## Rebuild the SHA-256 wasm module and embed it in wasm-build/kpse-resolve.cjs
	node tools/build-sha256.mjs

fontlist:  ## Generate xetexfontlist.txt (otfinfo over every OpenType/TrueType font)
	node tools/xetex-fontlist.mjs $(TEXMF_ARGS) --out $(DIST)/xetexfontlist.txt

luanames:  ## Generate luaotfload-names.lua, the LuaTeX font-names database (needs the luatex-wasm image)
	node tools/luaotfload-names.mjs --texmf $(TEXMF_DIST) --out $(DIST)/luaotfload-names.lua

bundles: fontlist luanames  ## Pack the texmf tree, plus the font list, into per-package bundles, with a receipt
	node tools/build-bundles.mjs $(TEXMF_ARGS) --out $(BUNDLES) \
	  --evidence receipts/BUNDLE-RECEIPT.texlive-2026.json \
	  --extra tex/xetex/fontlist/xetexfontlist.txt=$(DIST)/xetexfontlist.txt \
	  --extra tex/luatex/luaotfload-names/luaotfload-names.lua=$(DIST)/luaotfload-names.lua
	node tools/prune-bundles.mjs --dir $(BUNDLES)

format:  ## Dump the pdfTeX, XeTeX and LuaTeX formats, smoke them, and check the bundle path resolves the same pdfTeX inputs
	node tools/build-format.mjs $(TEXMF_ARGS) --out $(DIST)/pdftex.fmt \
	  --evidence receipts/FORMAT-RECEIPT.pdftex-2026.json --smoke
	node tools/build-format.mjs $(TEXMF_ARGS) --bundles $(BUNDLES) --out /dev/null \
	  --expect-inputs receipts/FORMAT-RECEIPT.pdftex-2026.json --smoke
	node tools/build-format.mjs $(TEXMF_ARGS) --engine xetex --out $(DIST)/xetex.fmt \
	  --evidence receipts/FORMAT-RECEIPT.xetex-2026.json --smoke-both
	node tools/build-format.mjs $(TEXMF_ARGS) --engine luatex --luaotfload-names $(DIST)/luaotfload-names.lua --out $(DIST)/luatex.fmt --evidence receipts/FORMAT-RECEIPT.luatex-2026.json --smoke-both

inventory:  ## Link inventories for every built family
	@for f in $(FAMILIES); do \
	  node tools/link-inventory.mjs --family $$f --dist $(DIST) --quiet \
	    --out receipts/LINK-INVENTORY.$$f.json || exit 1; done

engines:  ## Build every engine into $(DIST) with Docker (about two hours cold)
	$(DOCKER_BUILD) --build-arg TEXLIVE_REF=$(TEXLIVE_REF) -t $(IMAGE) wasm-build/
	$(DOCKER_RUN) $(IMAGE)
	@for e in makeindex bibtex8; do \
	  $(DOCKER_BUILD) --build-arg TEXLIVE_REF=$(TEXLIVE_REF) -f wasm-build/Dockerfile.$$e -t librepaper-$$e-wasm wasm-build/ && \
	  $(DOCKER_RUN) librepaper-$$e-wasm || exit 1; done
	TEXLIVE_YEAR=2026 bash wasm-build/build-xetex-fromsource.sh $(DIST)
	TEXLIVE_YEAR=2026 bash wasm-build/build-luatex-fromsource.sh $(DIST)
	bash wasm-build/build-icu-data.sh
	$(DOCKER_BUILD) -f wasm-build/Dockerfile.latexml -t librepaper-latexml-wasm .
	$(DOCKER_RUN) -e LATEXML_DIST_DIR=/dist librepaper-latexml-wasm
	node tools/check-pins.mjs

rebuild: engines biber-build vendor test bundles format inventory  ## Everything before make release: engines, Biber, data, receipts
	@echo "rebuilt; commit what changed under receipts/, then: make release"

source:  ## The corresponding-source archive and its receipt; refuses a dirty build tree
	node tools/build-corresponding-source.mjs --dist $(DIST) --image $(IMAGE) --out $(SOURCE_OUT)/

publish-source:  ## Tag HEAD and upload the archive to a GitHub Release (needs TAG=)
	@test -n "$(TAG)" || { echo "usage: make publish-source TAG=engines-2026.1"; exit 2; }
	tools/release.sh publish-source "$(TAG)" "$(SOURCE_OUT)"

stage:  ## Assemble the release directory and run the gate (needs SOURCE_URL=)
	@test -n "$(SOURCE_URL)" || { echo "usage: make stage SOURCE_URL=https://.../source.tar.xz"; exit 2; }
	node tools/stage-release.mjs --dist $(DIST) --bundles $(BUNDLES) --out $(STAGED) --source-url "$(SOURCE_URL)"

check:  ## Re-run the gate on an existing staged directory
	node tools/check-release.mjs --dir $(STAGED)

release:  ## The whole chain: test, source, publish, stage, annotate (TAG= defaults to engines-YYYY.MM.DD)
	@$(MAKE) --no-print-directory release-tagged TAG="$(or $(TAG),$$(tools/release.sh next-tag))"

release-tagged:  # the chain itself, with TAG fixed once so it cannot drift mid-run
	@test -n "$(TAG)" || { echo "usage: make release [TAG=engines-YYYY.MM.DD]"; exit 2; }
	tools/release.sh preflight "$(TAG)"
	$(MAKE) test
	$(MAKE) inventory
	$(MAKE) source
	tools/release.sh commit-receipt
	$(MAKE) publish-source TAG=$(TAG)
	$(MAKE) stage SOURCE_URL="$$(tools/release.sh source-url "$(TAG)" "$(SOURCE_OUT)")"
	tools/release.sh annotate "$(TAG)" "$(STAGED)"
	@# Publishing the mirror is deliberate, not automatic: review the staged
	@# manifest, then run these yourself.
	@HASH=$$(sha256sum $(STAGED)/MANIFEST.json | cut -d' ' -f1); \
	echo ""; \
	echo "Staged and annotated. Review $(STAGED)/MANIFEST.json, then:"; \
	echo "  make mirror        # staged manifest $$HASH"; \
	echo "  then from ../librepaper: tools/assets/mirror publish, and pin it (docs/dev/asset-mirrors.md)"

clean-staged:  ## Remove the staged directory
	rm -rf $(STAGED)

mirror:  ## Build the one-release static mirror (mirror/<id>/) LibrePaper serves from staged/ (MANIFEST_SHA256= to pin a reviewed hash)
	@test -f $(STAGED)/MANIFEST.json || { echo "no $(STAGED)/MANIFEST.json; run make release (or make stage SOURCE_URL=<url>) first"; exit 2; }
	@# The hash is read from the staged manifest when not given: this repository
	@# staged it, so there is no second party whose review the hash would carry.
	@HASH="$(MANIFEST_SHA256)"; [ -n "$$HASH" ] || HASH=$$(sha256sum $(STAGED)/MANIFEST.json | cut -d' ' -f1); \
	echo "mirror: staged manifest $$HASH becomes mirror/$$HASH/ (mirror/ is emptied first)"; \
	node tools/build-mirror.mjs --staged $(STAGED) --sha256 "$$HASH" --out $(MIRROR)
	node tools/check-mirror.mjs $(MIRROR)
