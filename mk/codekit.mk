# Link a project against CodeKit (codekit/), the Claude API kit: a fat g3/g4/g5 static
# library. It needs the TLS stack, json-c and libssh2 (ssh/: this file adds it), so
# include those two first:
#
#   include ../mk/ppc.mk
#   include ../mk/tls.mk
#   include ../mk/json.mk
#   include ../mk/codekit.mk     # then: #import "CodeKit.h"
#
# The kit is rebuilt (make -C ../codekit) when its sources change, so a project always
# links the current kit. Programs also need: -framework Foundation -framework AppKit
# -framework ApplicationServices -framework Security ($(CODEKIT_FRAMEWORKS)).
CODEKIT_DIR        := $(TOP)/codekit
CODEKIT_LIB        := $(CODEKIT_DIR)/build/libcodekit.a
CODEKIT_HEADERS    := $(wildcard $(CODEKIT_DIR)/src/*.h)
CODEKIT_FAKE       := $(CODEKIT_DIR)/test/fake-anthropic.py
CODEKIT_FRAMEWORKS := -framework Foundation -framework AppKit -framework ApplicationServices -framework Security
CFLAGS             += -I$(CODEKIT_DIR)/src -I$(TOP)/ssh/dist/include
# first: the kit uses libssh2, curl and json-c, whose archives come after it
LDFLAGS            := $(CODEKIT_LIB) $(TOP)/ssh/dist/lib/libssh2.a $(LDFLAGS)

$(CODEKIT_LIB): $(wildcard $(CODEKIT_DIR)/src/*.[hm]) $(CODEKIT_DIR)/Makefile
	$(MAKE) -C $(CODEKIT_DIR)
