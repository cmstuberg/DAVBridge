# libppcdav: CalDAV/CardDAV client library (board e55), fat g3/g4/g5 static library, 10.4+.
#
#   make            build/libppcdav.a
#   make test       unit tests + sign-in tests against a local HTTPS mock, every slice (no network)
#   make safety CONF=... KIND=... [EDITS=1000]   the 1,000-edit data-safety test
#   make live CONF=~/.config/ppc/dav-nextcloud.conf KIND=caldav|carddav   live tests in a temporary collection
#
# Needs: ../tls/build.sh (OpenSSL 3 + curl) and make -C ../expat.
LIBRARY := libppcdav.a
SRCS    := src/util.c src/json.c src/auth.c src/auth_nextcloud.c src/auth_oauth.c src/http.c src/xml.c src/discover.c src/sync.c src/card.c src/mirror.c
CFLAGS  := -Iinclude -Isrc
TOP     := ..

all: build/$(LIBRARY) build/davtool

include ../mk/ppc.mk
include ../mk/tls.mk
include ../mk/expat.mk

$(foreach c,$(CPUS),$(addprefix build/$(c)/,$(OBJNAMES))): $(wildcard include/*.h src/*.h) | $(EXPAT_DIST)/lib/libexpat.a $(TLS_DIST)/lib/libcurl.a

# test programs: one per slice, linked with that slice's library + the TLS stack + expat
build/%/unit: test/unit.c test/unit_card.c build/%/$(LIBRARY)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ test/unit.c build/$*/$(LIBRARY) $(LDFLAGS)
build/%/authtest: test/authtest.c build/%/$(LIBRARY)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)
build/%/davtool: test/davtool.c build/%/$(LIBRARY)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)
build/%/livetest: test/livetest.c build/%/$(LIBRARY)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)
build/%/mirrortest: test/mirrortest.c build/%/$(LIBRARY)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)
build/davtool: $(foreach c,$(CPUS),build/$(c)/davtool)
	lipo -create $^ -output $@
	$(TOP)/tools/check-slices $@
	cp $(TLS_CACERT) build/cacert.pem

test: $(foreach c,$(CPUS),build/$(c)/unit build/$(c)/authtest)
	@set -e; for c in $(CPUS); do build/$$c/unit; build/$$c/authtest; done

CONF ?= $(HOME)/.config/ppc/dav-nextcloud.conf
KIND ?= caldav
live: build/davtool $(foreach c,$(CPUS),build/$(c)/livetest)
	build/davtool -c $(CONF) list $(KIND) > /dev/null
	@set -e; for c in $(CPUS); do PPC_TLS_CAFILE=$(TLS_CACERT) build/$$c/livetest -c $(CONF) $(KIND); done

# the data-safety test (goal: no lost or duplicated items after 1,000 random edits on both sides)
EDITS ?= 1000
safety: build/g5/mirrortest
	PPC_TLS_CAFILE=$(TLS_CACERT) build/g5/mirrortest -c $(CONF) -n $(EDITS) $(KIND)

clean:
	rm -rf build
.PHONY: all test live safety clean
