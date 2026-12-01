# Link a project against md4c (md4c/), a fat g3/g4/g5 static library.
# Build it first:  make -C ../md4c
#
#   include ../mk/ppc.mk
#   include ../mk/md4c.mk        # then: #include <md4c-html.h>
MD4C_DIST    := $(TOP)/md4c/dist
MD4C_LICENSE := $(MD4C_DIST)/share/licenses/md4c-LICENSE.md
CFLAGS       += -I$(MD4C_DIST)/include
LDFLAGS      += $(MD4C_DIST)/lib/libmd4c.a

$(MD4C_DIST)/lib/libmd4c.a:
	@echo "md4c not built: run make -C $(TOP)/md4c" >&2; exit 1
