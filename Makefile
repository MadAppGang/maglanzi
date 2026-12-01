.DEFAULT_GOAL := help
export MOLANZI_SIGNING_IDENTITY ?= auto

.PHONY: help dev build release dmg notarized-release notarize test check-docs

help:
	@echo "make dev         Build and open the Debug app"
	@echo "make build       Build the Debug app only"
	@echo "make release     Build and sign the Release app and package a DMG"
	@echo "make dmg         Same as make release"
	@echo "make notarized-release  Build with Developer ID, notarize and staple the app and DMG"
	@echo "make notarize NOTARIZE_PATH=path  Notarize and staple one signed .app or .dmg"
	@echo "make test        Run the Swift tests"
	@echo "make check-docs  Check the docs (English only, links, nav)"
	@echo "Signing picks the only certificate automatically; set MOLANZI_SIGNING_IDENTITY=<certificate name> to choose one"

# Launch only after a successful build, so a failed build never opens a stale app.
dev: build
	open "build/Molanzi.app"

build:
	./tools/build-macos.sh

release:
	./tools/build-macos.sh --release
	./tools/package-dmg.sh

dmg: release

# Notarizes with the notarytool keychain profile molanzi-notary unless other credentials are set; see tools/notarize.sh.
notarized-release:
	./tools/release-macos.sh

notarize:
	@test -n "$(NOTARIZE_PATH)" || { echo "Set NOTARIZE_PATH to a signed .app or .dmg" >&2; exit 2; }
	./tools/notarize.sh "$(NOTARIZE_PATH)"

test:
	swift test --package-path native

check-docs:
	python3 tools/check_docs.py
