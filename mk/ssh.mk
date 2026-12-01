# Link a project against libssh2 (ssh/), a fat g3/g4/g5 static library on tls/'s
# OpenSSL 3. Build it first: make -C ../ssh. Include after mk/tls.mk (libssh2 uses its
# libcrypto and libz, which tls.mk puts after this):
#
#   include ../mk/ppc.mk
#   include ../mk/tls.mk
#   include ../mk/ssh.mk          # then: #include <libssh2.h>, <libssh2_sftp.h>
SSH_DIST    := $(TOP)/ssh/dist
SSH_LICENSE := $(SSH_DIST)/share/licenses/libssh2-COPYING
CFLAGS      += -I$(SSH_DIST)/include
LDFLAGS     := $(SSH_DIST)/lib/libssh2.a $(LDFLAGS)

$(SSH_DIST)/lib/libssh2.a:
	@echo "libssh2 not built: run make -C $(TOP)/ssh" >&2; exit 1
