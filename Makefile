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
PLIST := Resources/Info.plist

.PHONY: all build strip sign verify check-version test clean

all: build strip sign verify

build:
	swift build -c release

test:
	swift test

# Halves the binary, 1.9 MB to 1.0 MB, by dropping local symbols. This must run
# before signing: strip rewrites the file and would invalidate a signature
# already applied, which is exactly what it warns about.
#
# -x rather than a full strip. The two are within 6 KB of each other once the
# release tarball is compressed, but -x keeps the global symbols, so a crash
# report from a user still names functions. Full debug info remains in
# .build/release/audiorec.dSYM either way.
strip: build
	strip -x $(BINARY)

sign: strip
	codesign --force --sign "$(IDENTITY)" --identifier $(BUNDLE_ID) $(BINARY)

# The version lives in two places that cannot reference each other: the Swift
# constant in AppVersion.swift and CFBundleShortVersionString in the plist that
# gets embedded into the binary. Compare them rather than trusting them.
# --version prints "audiorec v<version>" and then the repository URL on a second
# line, so take the first line only and strip its prefix.
check-version: build
	@plist_version=$$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" $(PLIST)); \
	binary_version=$$($(BINARY) --version | head -1); \
	binary_version=$${binary_version#audiorec v}; \
	if [ "$$plist_version" != "$$binary_version" ]; then \
		echo "version mismatch: $(PLIST) says $$plist_version, $(BINARY) reports $$binary_version" >&2; \
		exit 1; \
	fi; \
	echo "Version: $$binary_version"

verify: sign check-version
	@codesign --display --verbose=2 $(BINARY) 2>&1 | grep -E "^Identifier|^Signature"
	@otool -s __TEXT __info_plist $(BINARY) | head -2
	@echo "OK: $(BINARY)"

clean:
	swift package clean
