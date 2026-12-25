SCHEME ?= scheme
CAP ?=
TEST_DIR ?= ../chez-test
LEVEL ?= 2
OBJ := build/o$(LEVEL)
DEPENDENCIES := $(TEST_DIR)/build/obj/src
LIBDIRS := src::$(OBJ)/src:tests/lib::$(OBJ)/tests/lib:$(DEPENDENCIES)
TESTS := $(sort $(wildcard tests/*-test.sps))
PYTHON ?= python3

DARWIN := $(filter Darwin,$(shell uname -s))
comma := ,

# The newest release, which a scheduled job checks. libpq has had security
# fixes in most years.
RELEASE := 19.0
RELEASE_SHA256 := a89fd70efbad6a08c7dbed8d4872e3af30170d9e5ca9dc7906523be95b4e692d
SOURCE := build/postgresql-$(RELEASE)
LIBPQ_BUILD := build/libpq
LIBPQ_LIBRARY := $(LIBPQ_BUILD)/libpq.$(if $(DARWIN),dylib,so)

# On macOS Homebrew's openssl@3 is taken over what pkg-config finds, which
# is OpenSSL 4 whenever both are installed, so that a process has one
# OpenSSL when other libraries in it link openssl@3.
OPENSSL_PREFIX := $(if $(DARWIN),$(wildcard $(shell brew --prefix openssl@3 2>/dev/null)))
OPENSSL_CFLAGS := $(if $(OPENSSL_PREFIX),-I$(OPENSSL_PREFIX)/include,$(shell pkg-config --cflags openssl 2>/dev/null))
OPENSSL_LIBS := $(if $(OPENSSL_PREFIX),-L$(OPENSSL_PREFIX)/lib -lssl -lcrypto,$(or $(shell pkg-config --libs openssl 2>/dev/null),-lssl -lcrypto))

# PostgreSQL's own build needs bison, flex and perl for files that libpq
# does not use, so libpq's files are compiled directly. A file that a new
# release needs is an undefined name at the link.
LIBPQ_FILES := $(addprefix src/interfaces/libpq/,fe-auth.c fe-auth-oauth.c fe-auth-scram.c \
    fe-cancel.c fe-connect.c fe-exec.c fe-lobj.c fe-misc.c fe-print.c fe-protocol3.c \
    fe-secure.c fe-secure-common.c fe-secure-openssl.c fe-trace.c legacy-pqsignal.c \
    libpq-events.c pqexpbuffer.c) \
  $(addprefix src/common/,base64.c cryptohash_openssl.c encnames.c hmac_openssl.c ip.c \
    jsonapi.c link-canary.c md5_common.c pg_prng.c saslprep.c scram-common.c string.c \
    unicode_norm.c wchar.c) \
  $(addprefix src/port/,chklocale.c inet_net_ntop.c pg_strong_random.c pgstrcasecmp.c \
    snprintf.c strerror.c $(if $(DARWIN),,getpeereid.c strlcat.c strlcpy.c timingsafe_bcmp.c))
LIBPQ_OBJECTS := $(LIBPQ_FILES:%.c=$(LIBPQ_BUILD)/%.o)
# JSONAPI_USE_PQEXPBUFFER, which PostgreSQL's own shared libpq is built
# with, keeps running out of memory from ending the process.
LIBPQ_CFLAGS = -std=gnu11 -O2 -fPIC -w -DFRONTEND -D_GNU_SOURCE -DJSONAPI_USE_PQEXPBUFFER \
  -DPG_RELEASE='"$(RELEASE)"' -DPG_VERSION_NUM=$(shell printf '%d%04d' $(subst ., ,$(RELEASE))) \
  -Isrc/libpq -I$(LIBPQ_BUILD) -I$(SOURCE)/src/include -I$(SOURCE)/src/port \
  -I$(SOURCE)/src/interfaces/libpq $(OPENSSL_CFLAGS)
# On Linux a shared library's calls to its own exported functions go
# through the PLT, where another libpq already in the process's global
# scope would answer them; macOS's two-level namespace binds them to the
# library itself.
LIBPQ_LDFLAGS := $(if $(DARWIN),-dynamiclib -exported_symbols_list $(LIBPQ_BUILD)/exports,\
  -shared -Wl$(comma)-Bsymbolic -Wl$(comma)--no-undefined -Wl$(comma)--version-script=$(LIBPQ_BUILD)/exports)

.PHONY: deps build libpq test clean $(TESTS:%=run/%)

deps:
	$(MAKE) -C $(TEST_DIR) SCHEME=$(SCHEME) CAP='$(CAP)' build

# Phony so that Chez, which tracks what each object was built against,
# decides what is stale.
build: libpq
	$(CAP) $(SCHEME) -q --libdirs '$(DEPENDENCIES)' --script build.ss $(LEVEL) $(OBJ)

libpq: build/gen/libpq/layout.sls

$(SOURCE)/COPYRIGHT:
	@mkdir -p build
	curl -fsSL -o build/postgresql.tar.bz2 \
	  https://ftp.postgresql.org/pub/source/v$(RELEASE)/postgresql-$(RELEASE).tar.bz2
	echo '$(RELEASE_SHA256)  build/postgresql.tar.bz2' | $(if $(DARWIN),shasum -a 256,sha256sum) -c -
	rm -rf $(SOURCE)
	tar -xjf build/postgresql.tar.bz2 -C build $(addprefix postgresql-$(RELEASE)/,src/include src/common src/port src/interfaces/libpq COPYRIGHT)
	rm build/postgresql.tar.bz2
	touch $@

$(LIBPQ_FILES:%=$(SOURCE)/%): | $(SOURCE)/COPYRIGHT ;

$(LIBPQ_BUILD)/pg_config_os.h: | $(SOURCE)/COPYRIGHT
	@mkdir -p $(LIBPQ_BUILD)
	cp $(SOURCE)/src/include/port/$(if $(DARWIN),darwin,linux).h $@

$(LIBPQ_OBJECTS): $(LIBPQ_BUILD)/%.o: $(SOURCE)/%.c src/libpq/pg_config.h src/libpq/pg_config_paths.h $(LIBPQ_BUILD)/pg_config_os.h Makefile
	@mkdir -p $(dir $@)
	$(CAP) $(CC) $(LIBPQ_CFLAGS) -c $< -o $@

$(LIBPQ_BUILD)/exports: Makefile | $(SOURCE)/COPYRIGHT
	@mkdir -p $(LIBPQ_BUILD)
	$(if $(DARWIN),awk '/^[^#]/ { print "_" $$1 }',\
	  awk 'BEGIN { print "{ global:" } /^[^#]/ { print $$1 ";" } END { print "local: *; };" }') \
	  $(SOURCE)/src/interfaces/libpq/exports.txt > $@

$(LIBPQ_LIBRARY): $(LIBPQ_OBJECTS) $(LIBPQ_BUILD)/exports
	$(CAP) $(CC) $(LIBPQ_LDFLAGS) -o $@ $(LIBPQ_OBJECTS) $(OPENSSL_LIBS) -lm

build/gen/libpq/layout.sls: src/libpq/layout.c $(LIBPQ_LIBRARY)
	@mkdir -p build/gen/libpq
	$(CC) $(LIBPQ_CFLAGS) -DLIBPQ_SHARED_OBJECT='"$(abspath $(LIBPQ_LIBRARY))"' -o $(LIBPQ_BUILD)/layout src/libpq/layout.c
	$(LIBPQ_BUILD)/layout > $@.new && mv $@.new $@

clean:
	rm -rf build
