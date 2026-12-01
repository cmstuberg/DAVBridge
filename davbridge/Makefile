# davbridge: puts CalDAV/CardDAV accounts into Address Book (and later iCal) on 10.4 / 10.5
# (board e55). Fat g3/g4/g5, ObjC 1, 10.4 SDK; links libppcdav.
#
#   make            build/davbridge
#   make test       mapping tests on every slice (unsaved people only; no address book is changed)
TOP     := ..
PRODUCT := davbridge
SRCS    := src/main.m src/ABMap.m src/ABStore.m src/Bridge.m src/ICMap.m src/CalStore.m
CFLAGS  := -Isrc

all: build/$(PRODUCT) build/cacert.pem

include ../mk/ppc.mk
include ../mk/ppcdav.mk
LDFLAGS += -framework Foundation -framework AddressBook -framework Security -framework SyncServices

$(foreach c,$(CPUS),$(addprefix build/$(c)/,$(OBJNAMES))): $(wildcard src/*.h) | $(PPCDAV_DIR)/build/libppcdav.a

build/%/maptest: test/maptest.m build/%/src/ABMap.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)

build/%/icaltest: test/icaltest.m build/%/src/ICMap.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)

# CalStore end to end with a stand-in iCal (claude/test users; a temporary server calendar)
build/%/caltest: test/caltest.m build/%/src/ICMap.o build/%/src/CalStore.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)

# the calendar data-safety test (claude/test users; a temporary server calendar)
build/%/calfuzz: test/calfuzz.m build/%/src/ICMap.o build/%/src/CalStore.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)

calsafety: build/g5/calfuzz
	PPC_TLS_CAFILE=$(TLS_CACERT) build/g5/calfuzz -c $(CONF) -n $(EDITS)

caltest: build/g5/caltest
	PPC_TLS_CAFILE=$(TLS_CACERT) build/g5/caltest -c $(CONF) test/events

build/%/caldump: test/caldump.m
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ -framework Foundation -framework SyncServices

build/%/caltool: test/caltool.m build/%/src/ICMap.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)

# read-only: every event and to-do of an account through ICMap and back (counts only)
callive: build/g5/caltool
	PPC_TLS_CAFILE=$(TLS_CACERT) build/g5/caltool -c $(CONF)

build/%/maptool: test/maptool.m build/%/src/ABMap.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)

build/%/abtest: test/abtest.m build/%/src/ABMap.o build/%/src/ABStore.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)

# ABStore end to end: EMPTIES the running user's Address Book (claude on the quad only) and
# uses a temporary address book on the server
build/%/abedit: test/abedit.m
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ -framework Foundation -framework AddressBook

build/%/abwipe: test/abwipe.m
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ -framework Foundation -framework AddressBook

abtest: build/g5/abtest build/g5/abedit build/g5/abwipe
	PPC_TLS_CAFILE=$(TLS_CACERT) build/g5/abtest -c $(CONF)

build/%/abfuzz: test/abfuzz.m build/%/src/ABMap.o build/%/src/ABStore.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)

# the data-safety test with Address Book on the Mac side (EMPTIES Address Book: claude only)
EDITS ?= 1000
safety: build/g5/abfuzz
	PPC_TLS_CAFILE=$(TLS_CACERT) build/g5/abfuzz -c $(CONF) -n $(EDITS)

# read-only: every contact of an account through the mapping and back (counts only)
CONF ?= $(HOME)/.config/ppc/dav-nextcloud.conf
maplive: build/g5/maptool
	PPC_TLS_CAFILE=$(TLS_CACERT) build/g5/maptool -c $(CONF)

test: $(foreach c,$(CPUS),build/$(c)/maptest build/$(c)/icaltest)
	@set -e; for c in $(CPUS); do build/$$c/maptest test/cards/*.vcf; build/$$c/icaltest test/events/*.ics; done

PANE_LICENSES := ../tls/src/openssl-*/LICENSE.txt:OpenSSL.txt ../tls/src/curl-*/COPYING:curl.txt \
                 ../tls/src/zlib-*/LICENSE:zlib.txt ../expat/src/expat-*/COPYING:Expat.txt \
                 ../sparkle/src/Sparkle-*/License.txt:Sparkle.txt
# ---- the preference pane: build/DAV Bridge.prefPane (the engine inside, in Resources) ----
PANE_SRCS := pane/DBPane.m pane/DBTask.m pane/DBQR.m
PANE_DIR  := build/pane/DAV Bridge.prefPane
VERSION   := $(shell /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" pane/Info.plist)
build/%/pane/qrcodegen.o: vendor/qrcodegen/qrcodegen.c
	@mkdir -p $(@D)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 -std=c99 -Wall -c -o $@ $<
build/%/DAVBridgePane: $(PANE_SRCS) pane/DBTask.h build/%/pane/qrcodegen.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) -Ipane -Ivendor/qrcodegen -F../sparkle/build -bundle -o $@ $(PANE_SRCS) build/$*/pane/qrcodegen.o \
	  -framework Cocoa -framework PreferencePanes -framework Sparkle
build/DAVBridgePane: $(foreach c,$(CPUS),build/$(c)/DAVBridgePane)
	lipo -create $^ -output $@
	$(TOP)/tools/check-slices $@
pane: build/DAVBridgePane build/$(PRODUCT) build/cacert.pem pane/Info.plist
	rm -rf "$(PANE_DIR)"; mkdir -p "$(PANE_DIR)/Contents/MacOS" "$(PANE_DIR)/Contents/Resources"
	cp pane/Info.plist "$(PANE_DIR)/Contents/"
	cp build/DAVBridgePane "$(PANE_DIR)/Contents/MacOS/DAVBridge"
	cp build/$(PRODUCT) build/cacert.pem "$(PANE_DIR)/Contents/Resources/"
	cp pane/icon/DAVBridge.tiff pane/icon/DAVBridge.icns "$(PANE_DIR)/Contents/Resources/"
	mkdir -p "$(PANE_DIR)/Contents/Frameworks"; ditto ../sparkle/build/Sparkle.framework "$(PANE_DIR)/Contents/Frameworks/Sparkle.framework"
	mkdir -p "$(PANE_DIR)/Contents/Resources/Licenses"
	cp ../LICENSE "$(PANE_DIR)/Contents/Resources/Licenses/DAV Bridge.txt"
	set -e; for l in $(PANE_LICENSES); do cp $${l%%:*} "$(PANE_DIR)/Contents/Resources/Licenses/$${l##*:}"; done
	sed -n '/Copyright (c) Project Nayuki/,/^ \*\//p' vendor/qrcodegen/qrcodegen.h > "$(PANE_DIR)/Contents/Resources/Licenses/QR Code generator.txt"
	@echo "built $(PANE_DIR) $(VERSION)"

# the release zip: build/DAVBridge-<version>.zip with the pane in it
dist: pane
	rm -f build/DAVBridge-$(VERSION).zip
	cd build/pane && ditto -c -k --keepParent "DAV Bridge.prefPane" ../DAVBridge-$(VERSION).zip
	@ls -l build/DAVBridge-$(VERSION).zip

build/cacert.pem: $(TLS_CACERT)
	cp $< $@

# hand test zip for the Cube and the G3
handtest: build/$(PRODUCT) build/cacert.pem
	rm -rf build/ht build/DAVBridge-handtest.zip; mkdir -p build/ht/DAVBridge
	cp build/$(PRODUCT) build/cacert.pem handtest/HANDTEST.txt handtest/common.sh handtest/*.command build/ht/DAVBridge/
	chmod 755 build/ht/DAVBridge/*.command
	cd build/ht && ditto -c -k --keepParent DAVBridge ../DAVBridge-handtest.zip

clean:
	rm -rf build
.PHONY: dist pane all test maplive callive caltest calsafety abtest safety handtest clean
