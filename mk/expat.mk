# Link a project against expat (expat/), a fat g3/g4/g5 static library (XML parser, MIT).
# Build it first:  make -C ../expat
#
#   include ../mk/ppc.mk
#   include ../mk/expat.mk       # then: #include <expat.h>
EXPAT_DIST    := $(TOP)/expat/dist
EXPAT_LICENSE := $(EXPAT_DIST)/share/licenses/expat-COPYING
CFLAGS        += -I$(EXPAT_DIST)/include
LDFLAGS       += $(EXPAT_DIST)/lib/libexpat.a

$(EXPAT_DIST)/lib/libexpat.a:
	@echo "expat not built: run make -C $(TOP)/expat" >&2; exit 1
