# expat (XML parser, MIT) as a fat g3/g4/g5 static library, built with our own rules.
#
#   make          # fetch + build dist/lib/libexpat.a, dist/include/
#   make test     # expat's own test suite (runtests) on every slice
#
# Apps: include ../mk/expat.mk (after mk/ppc.mk), then #include <expat.h>.
include versions.sh
X        := src/expat-$(EXPAT_VERSION)
LIBRARY  := libexpat.a
LIBSRCS  := xcs.c xmlparse.c xmltok.c xmlrole.c random_arc4random.c
SRCS     := $(addprefix $(X)/lib/,$(LIBSRCS))
CFLAGS   := -std=gnu99 -Iconfig -I$(X)/lib -DHAVE_EXPAT_CONFIG_H
WARN     := -Wall -Wno-unused-parameter -Wno-missing-field-initializers
DIST     := dist

all: $(DIST)/lib/$(LIBRARY)

include ../mk/ppc.mk

$(SRCS) $(X)/COPYING: | $(X)/.ppc-patches
$(X)/.ppc-patches: versions.sh fetch.sh $(wildcard patches/expat/*.diff)
	./fetch.sh

$(DIST)/lib/$(LIBRARY): build/$(LIBRARY)
	rm -rf $(DIST); mkdir -p $(DIST)/lib $(DIST)/include $(DIST)/share/licenses
	cp build/$(LIBRARY) $@
	cp $(X)/lib/expat.h $(X)/lib/expat_external.h $(DIST)/include/
	cp $(X)/COPYING $(DIST)/share/licenses/expat-COPYING

# expat's runtests, built per slice against a -DXML_TESTING copy of the library (as upstream does).
TSRCS := acc_tests.c alloc_tests.c basic_tests.c chardata.c common.c dummy.c handlers.c hash_tests.c \
         entities_tests.c memcheck.c minicheck.c misc_tests.c ns_tests.c nsalloc_tests.c props_tests.c \
         runtests.c structdata.c xcs_tests.c
test: $(DIST)/lib/$(LIBRARY)
	@set -e; for c in $(CPUS); do \
	  t=build/$$c/tests; mkdir -p $$t; \
	  $(CC) $(COMMON) $(CPUFLAGS_$$c) -O1 -w $(CFLAGS) -DXML_TESTING -I$(X)/tests -o $$t/runtests \
	    $(SRCS) $(addprefix $(X)/tests/,$(TSRCS)) -lm; \
	  echo "[$$c]"; (cd $(X)/tests && ../../../$$t/runtests) 2>&1 | tail -3; \
	done

clean:
	rm -rf build dist
.PHONY: all test clean
