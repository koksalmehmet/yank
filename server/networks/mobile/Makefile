# Build the same Go networking runtime into each native app.
ROOT := ../../..
APPLE := $(ROOT)/vendor/Yanknet.xcframework
ANDROID := $(ROOT)/android/app/libs/yanknet.aar
MOBILE := $(shell awk '$$1 == "golang.org/x/mobile" {print $$2}' go.mod)
TOOLS := $(CURDIR)/.tools/$(MOBILE)
SOURCES := $(wildcard *.go ../*/*.go ../*/go.mod ../*/go.sum ../../internal/*/*.go ../../go.mod ../../go.sum)
export PATH := $(TOOLS):$(PATH)

.PHONY: apple android
apple: $(APPLE)/Info.plist
android: $(ANDROID)

$(TOOLS)/gomobile:
	mkdir -p $(TOOLS)
	go build -mod=readonly -o "$(TOOLS)/gobind" golang.org/x/mobile/cmd/gobind
	go build -mod=readonly -o "$(TOOLS)/gomobile" golang.org/x/mobile/cmd/gomobile

$(APPLE)/Info.plist: $(SOURCES) Makefile | $(TOOLS)/gomobile
	mkdir -p $(dir $(APPLE))
	"$(TOOLS)/gomobile" bind -iosversion=17.0 -macosversion=14.0 -target=macos,ios,iossimulator -o $(APPLE) .

# NetBird's Android port references runtime symbols for older Android releases.
$(ANDROID): $(SOURCES) Makefile | $(TOOLS)/gomobile
	mkdir -p $(dir $(ANDROID))
	"$(TOOLS)/gomobile" bind -ldflags='-checklinkname=0' -target=android/arm64 -androidapi=29 -o $(ANDROID) .
