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
# `make engines` builds the engines into wasm-build/dist with Docker, only those
# whose inputs changed (stamps in $(DIST)/.stamps). Each step also has its own
# target: engine-main (pdfTeX, BibTeX), engine-makeindex, engine-bibtex8,
# engine-xetex (with dvipdfm), engine-luatex, icu-data, engine-latexml.
#   make engines-force   rebuild everything (same as clearing the stamps; make -B engines too)
#   make engines-mark    touch every stamp without building: after verifying an existing
#                        dist matches the receipts, mark it built
# A step whose main output file is missing rebuilds even with a fresh stamp.
# `make rebuild` runs engines and then regenerates all the data and receipts.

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

.PHONY: help vendor sha256 test fontlist luanames bundles format inventory source publish-source stage check release release-tagged clean-staged mirror engines engines-force engines-mark engine-main engine-makeindex engine-bibtex8 engine-xetex engine-luatex icu-data engine-latexml rebuild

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
	@grep -E '^[a-z0-9-]+:.*##' $(MAKEFILE_LIST) | sed 's/:.*## /  /'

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

# One stamp per build step, in $(DIST)/.stamps. A stamp is newer than every
# input of its step when the step is up to date; its recipe is the step's
# original recipe, unchanged, followed by a touch. Each engine-* target first
# drops the stamp if the step's main outputs are gone, so a deleted .wasm
# rebuilds. Inputs are listed generously: a needless rebuild costs time, a
# missed one ships a stale engine.
STAMPS   = $(DIST)/.stamps
ICU_WORK = $(or $(WORK_DIR),/tmp/icu-data)

# Inputs shared by the glue several engines link in or copy out.
GLUE_COMMON = wasm-build/kpse-hook.c wasm-build/library.js wasm-build/kpse-resolve.cjs wasm-build/bundle-mode.js wasm-build/resolver-evidence.js
TL_REF      = $(wildcard wasm-build/texlive-source*)
PATCHES     = $(wildcard wasm-build/patches/*)
PDF_BACKEND = $(shell find wasm-build/pdf-backend wasm-build/sha2 -type f 2>/dev/null)
LATEXML_SRC = $(shell find wasm-build/latexml-wasm -type f -not -path '*/target/*' 2>/dev/null)

STEPS = main makeindex bibtex8 xetex luatex icu latexml

# main image -> pdftex{,-checkpoint}.{js,wasm,map}, pdftex.worker.js, bibtex.{js,wasm,map,worker.js},
#   kpse-resolve.js, bundle-mode.js, pdftex-resolver-evidence.js
$(STAMPS)/main: wasm-build/Dockerfile wasm-build/Makefile wasm-build/build.sh \
  wasm-build/pdftex-worker.js wasm-build/wasm-entry.c wasm-build/trace-hook.c \
  wasm-build/bibtex-entry.c wasm-build/bibtex-worker.js $(GLUE_COMMON) $(TL_REF) $(PATCHES)
	$(DOCKER_BUILD) --build-arg TEXLIVE_REF=$(TEXLIVE_REF) -t $(IMAGE) wasm-build/
	$(DOCKER_RUN) $(IMAGE)
	@mkdir -p $(STAMPS) && touch $@

# makeindex -> makeindex.{js,wasm,worker.js}, kpse-resolve.js, bundle-mode.js
$(STAMPS)/makeindex: wasm-build/Dockerfile.makeindex wasm-build/build-makeindex.sh \
  wasm-build/makeindex-entry.c wasm-build/makeindex-worker.js $(GLUE_COMMON) $(TL_REF)
	$(DOCKER_BUILD) --build-arg TEXLIVE_REF=$(TEXLIVE_REF) -f wasm-build/Dockerfile.makeindex -t librepaper-makeindex-wasm wasm-build/
	$(DOCKER_RUN) librepaper-makeindex-wasm
	@mkdir -p $(STAMPS) && touch $@

# bibtex8 -> bibtex8.{js,wasm,worker.js}, kpse-resolve.js, bundle-mode.js
$(STAMPS)/bibtex8: wasm-build/Dockerfile.bibtex8 wasm-build/build-bibtex8.sh \
  wasm-build/bibtex8-entry.c wasm-build/bibtex8-worker.js $(GLUE_COMMON) $(TL_REF)
	$(DOCKER_BUILD) --build-arg TEXLIVE_REF=$(TEXLIVE_REF) -f wasm-build/Dockerfile.bibtex8 -t librepaper-bibtex8-wasm wasm-build/
	$(DOCKER_RUN) librepaper-bibtex8-wasm
	@mkdir -p $(STAMPS) && touch $@

# xetex (also builds dvipdfm) -> xetex.{js,wasm,map,worker.js}, dvipdfm.{js,wasm,map,worker.js},
#   kpse-resolve.js, bundle-mode.js
$(STAMPS)/xetex: wasm-build/build-xetex-fromsource.sh wasm-build/Dockerfile.xetex wasm-build/build-xetex2.sh \
  wasm-build/build-dvipdfm2.sh wasm-build/xetex-entry.c wasm-build/xetex-worker.js wasm-build/xetex-library.js \
  wasm-build/xetex-dvipdfm-library.js wasm-build/dvipdfm-entry.c wasm-build/dvipdfm-stubs.c \
  wasm-build/dvipdfm-worker.js wasm-build/fontconfig-shim.c wasm-build/fontconfig-shim.h \
  wasm-build/icu-data-loader.c wasm-build/test-xetex-pdf-geometry.mjs wasm-build/build-xetex-pdf-visual-fixture.mjs \
  $(GLUE_COMMON) $(TL_REF) $(PATCHES) $(PDF_BACKEND)
	TEXLIVE_YEAR=2026 bash wasm-build/build-xetex-fromsource.sh $(DIST)
	@mkdir -p $(STAMPS) && touch $@

# luatex -> luatex.{js,wasm,map,worker.js}, luatex-resolver-evidence.js, kpse-resolve.js, bundle-mode.js
$(STAMPS)/luatex: wasm-build/build-luatex-fromsource.sh wasm-build/Dockerfile.luatex wasm-build/build-luatex.sh \
  wasm-build/luatex-entry.c wasm-build/luatex-worker.js wasm-build/luatex-library.js \
  wasm-build/probe-luahbtex-pdf-api.lua wasm-build/generate-pdf-compat-fixtures.mjs $(wildcard wasm-build/luaotfload-names/*) \
  $(GLUE_COMMON) $(TL_REF) $(PATCHES) $(PDF_BACKEND)
	TEXLIVE_YEAR=2026 bash wasm-build/build-luatex-fromsource.sh $(DIST)
	@mkdir -p $(STAMPS) && touch $@

# icu -> $(ICU_WORK)/icudt68l.dat{,.gz}: the script writes to WORK_DIR (default /tmp/icu-data), not $(DIST)
$(STAMPS)/icu: wasm-build/build-icu-data.sh
	bash wasm-build/build-icu-data.sh
	@mkdir -p $(STAMPS) && touch $@

# latexml -> latexml.{js,wasm,map,worker.js,css,SHA256SUMS}, other *.css, kpse-resolve.js, bundle-mode.js,
#   latexml-kernels/, and the LaTeXML receipt. Dockerfile.latexml copies wasm-build/ in wholesale
#   (minus what Dockerfile.latexml.dockerignore drops).
$(STAMPS)/latexml: wasm-build/Dockerfile.latexml wasm-build/Dockerfile.latexml.dockerignore \
  wasm-build/build-latexml.sh wasm-build/build-latexml-kpathsea.sh wasm-build/latexml-source.ref \
  wasm-build/write-latexml-receipt.mjs wasm-build/latexml-kernel-dumps.mjs wasm-build/latexml-worker.js \
  wasm-build/library-latexml.js wasm-build/kpse-resolve.cjs wasm-build/bundle-mode.js $(TL_REF) $(LATEXML_SRC)
	$(DOCKER_BUILD) -f wasm-build/Dockerfile.latexml -t librepaper-latexml-wasm .
	$(DOCKER_RUN) -e LATEXML_DIST_DIR=/dist librepaper-latexml-wasm
	@mkdir -p $(STAMPS) && touch $@

# Main outputs of each step. A step with one missing loses its stamp, so it rebuilds.
OUT_main      = $(DIST)/pdftex.wasm $(DIST)/pdftex-checkpoint.wasm $(DIST)/bibtex.wasm
OUT_makeindex = $(DIST)/makeindex.wasm
OUT_bibtex8   = $(DIST)/bibtex8.wasm
OUT_xetex     = $(DIST)/xetex.wasm $(DIST)/dvipdfm.wasm
OUT_luatex    = $(DIST)/luatex.wasm
OUT_icu       = $(ICU_WORK)/icudt68l.dat.gz
OUT_latexml   = $(DIST)/latexml.wasm $(DIST)/latexml.worker.js

engine-main:      ## Build pdfTeX and BibTeX into DIST if their inputs changed or an output is missing
engine-makeindex: ## Build makeindex into DIST if needed
engine-bibtex8:   ## Build bibtex8 into DIST if needed
engine-xetex:     ## Build XeTeX and dvipdfm into DIST if needed
engine-luatex:    ## Build LuaHBTeX into DIST if needed
icu-data:         ## Build the XeTeX ICU data (icudt68l.dat.gz in WORK_DIR, default /tmp/icu-data) if needed
engine-latexml:   ## Build LaTeXML into DIST if needed
engine-main engine-makeindex engine-bibtex8 engine-xetex engine-luatex icu-data engine-latexml:
	@s=$(patsubst engine-%,%,$(patsubst icu-data,icu,$@)); \
	  case $$s in \
	    main) outs='$(OUT_main)';; makeindex) outs='$(OUT_makeindex)';; bibtex8) outs='$(OUT_bibtex8)';; \
	    xetex) outs='$(OUT_xetex)';; luatex) outs='$(OUT_luatex)';; icu) outs='$(OUT_icu)';; \
	    latexml) outs='$(OUT_latexml)';; esac; \
	  for f in $$outs; do test -f "$$f" || { echo "$$f missing: rebuilding $$s"; rm -f $(STAMPS)/$$s; break; }; done
	@$(MAKE) --no-print-directory $(STAMPS)/$(patsubst engine-%,%,$(patsubst icu-data,icu,$@))

engines: engine-main engine-makeindex engine-bibtex8 engine-xetex engine-luatex icu-data engine-latexml  ## Build the engines whose inputs changed (about two hours cold); each step also has its own engine-* target
	node tools/check-pins.mjs

# The steps share files in $(DIST) (kpse-resolve.js, bundle-mode.js) and the Docker daemon:
# run them one at a time even under -j.
.NOTPARALLEL: engines

engines-force:  ## Rebuild every engine regardless of stamps
	rm -rf $(STAMPS)
	$(MAKE) engines

engines-mark:  ## Mark every step built without building; run after verifying dist matches the receipts
	@mkdir -p $(STAMPS) && for s in $(STEPS); do touch $(STAMPS)/$$s; done
	@echo "marked built: $(STEPS)"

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

# LaTeXML with source ranges is released on its own, apart from the engines and
# the TeX Live bundles: see "LaTeXML for the Visual editor" in docs/build.md.
.PHONY: latexml-visual release-latexml-visual
LATEXML_VISUAL := dist/latexml-visual
latexml-visual:  ## Build LaTeXML for LibrePaper's HTML preview and Visual editor (Docker, about 15 minutes)
	work=$$(mktemp -d) && bash wasm-build/latexml-visual/build.sh "$$work/build" && \
		node wasm-build/latexml-visual/package.mjs "$$work/build/dist" $(LATEXML_VISUAL) && \
		tar --sort=name --owner=0 --group=0 --numeric-owner -cJf $(LATEXML_VISUAL)/latexml-source.tar.xz \
			-C "$$work/build" src latexml-oxide latexml-provenance

release-latexml-visual:  ## Publish dist/latexml-visual (needs TAG=latexml-YYYY.MM.DD, after make latexml-visual)
	@case "$(TAG)" in latexml-20[0-9][0-9].[01][0-9].[0-3][0-9]*) ;; *) echo "usage: make release-latexml-visual TAG=latexml-YYYY.MM.DD"; exit 2;; esac
	@git diff --quiet HEAD || { echo "commit before releasing"; exit 1; }
	cd $(LATEXML_VISUAL) && sha256sum -c SHA256SUMS
	gh release create "$(TAG)" --repo LibrePaper/wasm-latex --title "$(TAG)" --latest=false \
		--notes "LaTeXML for LibrePaper's HTML preview and Visual editor, built from $$(git rev-parse --short HEAD) (wasm-build/latexml-visual). The engines and TeX Live bundles are separate engines-* releases. latexml-source.tar.xz holds the patched sources. Licences and notices are in latexml-glue.json." \
		$(addprefix $(LATEXML_VISUAL)/,latexml.wasm latexml-glue.json SHA256SUMS latexml-source.tar.xz)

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
