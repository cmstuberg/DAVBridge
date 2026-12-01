# Link a project against libppcdav (dav/), the CalDAV/CardDAV library (board e55), fat g3/g4/g5.
# Build it first:  make -C ../dav   (which needs ../tls/build.sh and make -C ../expat)
#
#   include ../mk/ppc.mk
#   include ../mk/ppcdav.mk      # brings the TLS stack and expat too
PPCDAV_DIR := $(TOP)/dav
CFLAGS     += -I$(PPCDAV_DIR)/include
LDFLAGS    += $(PPCDAV_DIR)/build/libppcdav.a
include $(TOP)/mk/tls.mk
include $(TOP)/mk/expat.mk

$(PPCDAV_DIR)/build/libppcdav.a:
	@echo "libppcdav not built: run make -C $(PPCDAV_DIR)" >&2; exit 1
