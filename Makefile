# Builds and code signs the audiorec binary. The Info.plist is embedded into
# the binary's __TEXT,__info_plist section by linker flags in Package.swift so
# TCC can attribute permission grants to this binary.
#
# IDENTITY defaults to "-" (ad-hoc signing). Ad-hoc signing produces a new
# signature on every rebuild, so macOS treats each build as a different program
# and re-triggers the permission prompts. Set IDENTITY to a stable certificate
# in your keychain to avoid that:
#   make IDENTITY="Apple Development: Your Name (TEAMID)"

IDENTITY ?= -
BUNDLE_ID := com.jftuga.audiorec
BINARY := .build/release/audiorec

.PHONY: all build sign verify clean

all: build sign verify

build:
	swift build -c release

sign: build
	codesign --force --sign "$(IDENTITY)" --identifier $(BUNDLE_ID) $(BINARY)

verify: sign
	@codesign --display --verbose=2 $(BINARY) 2>&1 | grep -E "^Identifier|^Signature"
	@otool -s __TEXT __info_plist $(BINARY) | head -2
	@echo "OK: $(BINARY)"

clean:
	swift package clean
