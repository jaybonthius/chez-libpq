SCHEME ?= scheme
CAP ?=
TEST_DIR ?= ../chez-test
LEVEL ?= 2
OBJ := build/o$(LEVEL)
DEPENDENCIES := $(TEST_DIR)/build/obj/src
LIBDIRS := src::$(OBJ)/src:tests/lib::$(OBJ)/tests/lib:$(DEPENDENCIES)
PYTHON ?= python3

# The tests run against a server of their own, of this major version, from
# the first of ten ports.
SERVER ?= 19
PORT ?= 7431
PG_BIN ?= $(abspath build/servers/$(SERVER)/bin)
TESTS := $(sort $(wildcard tests/*-test.sps))

DARWIN := $(filter Darwin,$(shell uname -s))
comma := ,
SHA256 := $(if $(DARWIN),shasum -a 256,sha256sum)

MACHINE := $(subst arm64,aarch64,$(shell uname -m))
PLATFORM := $(MACHINE)-$(if $(DARWIN),apple-darwin,unknown-linux-gnu)
PGBOUNCER ?= $(abspath build/pgbouncer-$(PGBOUNCER_RELEASE)/pgbouncer)
PGBOUNCER_RELEASE := 1.26.2
PGBOUNCER_SHA256 := bc3c7241160cda1648d34a89bea317b2a0be5db0a276b4232b4a880d603956d7
LIBEVENT_RELEASE := 2.1.12-stable
LIBEVENT_SHA256 := 92e6de1be9ec176428fd2367677e61ceffc2ee1cb119035037a27d346b0403bb
LOOKUP_LIBRARY := build/tests/lookup.$(if $(DARWIN),dylib,so)
PRELOAD := $(if $(DARWIN),DYLD_INSERT_LIBRARIES,LD_PRELOAD)=$(abspath $(LOOKUP_LIBRARY))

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

# PostgreSQL has a file for each function that some system lacks, and its
# configure takes those that the configuration does not say the system has;
# so does this.
MISSING_FUNCTIONS := $(shell $(CC) -E -dM src/libpq/pg_config.h | awk '\
  $$3 == 1 { has[$$2] } \
  END { count = split("explicit_bzero getpeereid inet_aton mkdtemp strlcat strlcpy strsep timingsafe_bcmp", names, " "); \
        for (i = 1; i <= count; i++) \
          if (!(("HAVE_" toupper(names[i])) in has) && !(("HAVE_DECL_" toupper(names[i])) in has)) print names[i] }')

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
  $(addprefix src/port/,chklocale.c inet_net_ntop.c noblock.c pg_strong_random.c pgstrcasecmp.c \
    snprintf.c strerror.c $(MISSING_FUNCTIONS:%=%.c))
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

.PHONY: deps build libpq test run-tests differential bench check-release clean \
  $(TESTS:%=run/%) $(TESTS:%=beside-server/%)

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
	echo '$(RELEASE_SHA256)  build/postgresql.tar.bz2' | $(SHA256) -c -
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

WITH_SERVER = $(CAP) env PG_BIN='$(PG_BIN)' PGBOUNCER='$(PGBOUNCER)' PYTHON='$(PYTHON)' tests/with-server.sh $(PORT)

TEST_TOOLS := $(PG_BIN)/postgres $(PGBOUNCER) $(LOOKUP_LIBRARY)

test: build $(TEST_TOOLS)
	$(WITH_SERVER) $(PYTHON) tests/watch.py $(MAKE) --no-print-directory run-tests

run-tests: $(TESTS:%=beside-server/%)

$(TESTS:%=run/%): run/%: build $(TEST_TOOLS)
	$(WITH_SERVER) $(PYTHON) tests/watch.py $(MAKE) --no-print-directory beside-server/$*

$(TESTS:%=beside-server/%): beside-server/%:
	@echo '$*'
	@err=$$(mktemp); \
	$(if $(filter %/lookup-test.sps,$*),$(PRELOAD)) \
	  $(SCHEME) --libdirs '$(LIBDIRS)' --program ./$(OBJ)/$(*:.sps=.so) 2> $$err; \
	status=$$?; cat $$err >&2; \
	if [ $$status -ne 0 ] || [ -s $$err ]; then rm -f $$err; echo "FAIL $*" >&2; exit 1; fi; \
	rm -f $$err

$(LOOKUP_LIBRARY): tests/lookup.c
	@mkdir -p $(dir $@)
	$(CC) $(if $(DARWIN),-dynamiclib,-shared -fPIC) -o $@ $< $(if $(DARWIN),,-ldl)

# Ready-made servers, of the versions that servers.sha256 names.
$(abspath build/servers)/%/bin/postgres:
	@mkdir -p build/servers
	cd build/servers && line=$$(grep -- '-$*\..*-$(PLATFORM)\.tar\.gz$$' ../../tests/servers.sha256) && \
	  file=$${line##* } && version=$${file#postgresql-} && version=$${version%-$(PLATFORM).tar.gz} && \
	  curl -fsSLO https://github.com/theseus-rs/postgresql-binaries/releases/download/$$version/$$file && \
	  echo "$$line" | $(SHA256) -c - && tar -xzf $$file && rm -rf $* $$file && mv $${file%.tar.gz} $*

# Built here because Homebrew builds its own from source on an Intel Mac,
# with a Haskell compiler for its manual, which takes hours.
$(abspath build/pgbouncer-$(PGBOUNCER_RELEASE)/pgbouncer):
	@mkdir -p build
	cd build && \
	  curl -fsSL -o libevent.tar.gz https://github.com/libevent/libevent/releases/download/release-$(LIBEVENT_RELEASE)/libevent-$(LIBEVENT_RELEASE).tar.gz && \
	  curl -fsSL -o pgbouncer.tar.gz https://www.pgbouncer.org/downloads/files/$(PGBOUNCER_RELEASE)/pgbouncer-$(PGBOUNCER_RELEASE).tar.gz && \
	  echo '$(LIBEVENT_SHA256)  libevent.tar.gz' | $(SHA256) -c - && \
	  echo '$(PGBOUNCER_SHA256)  pgbouncer.tar.gz' | $(SHA256) -c - && \
	  tar -xzf libevent.tar.gz && tar -xzf pgbouncer.tar.gz && rm libevent.tar.gz pgbouncer.tar.gz
	cd build/libevent-$(LIBEVENT_RELEASE) && \
	  { ./configure --disable-shared --disable-openssl --disable-samples --disable-libevent-regress --prefix='$(abspath build/libevent)' && \
	    $(MAKE) install; } > build.log 2>&1 || { cat build.log; exit 1; }
	cd build/pgbouncer-$(PGBOUNCER_RELEASE) && \
	  { ./configure --without-cares $(if $(OPENSSL_PREFIX),--with-openssl='$(OPENSSL_PREFIX)') \
	      LIBEVENT_CFLAGS='-I$(abspath build/libevent/include)' LIBEVENT_LIBS='$(abspath build/libevent/lib/libevent.a)' && \
	    $(MAKE) pgbouncer; } > build.log 2>&1 || { cat build.log; exit 1; }

# pgx is a client that shares no code with libpq.
differential: build $(PG_BIN)/postgres
	@mkdir -p build/differential
	cd tests/differential/pgx && $(CAP) go build -o $(abspath build/differential/pgx) .
	$(WITH_SERVER) env PGX=build/differential/pgx \
	  DRIVER="$(SCHEME) -q --libdirs $(LIBDIRS) --program $(OBJ)/tests/differential/driver.so" \
	  $(PYTHON) tests/differential/run.py

# Each level runs in a process of its own, as optimize-level applies to the
# libraries a process compiles.
bench: $(PG_BIN)/postgres
	$(MAKE) build LEVEL=2
	$(MAKE) build LEVEL=3
	$(WITH_SERVER) bench/run.sh '$(SCHEME)' '$(DEPENDENCIES)'

# libpq's security fixes come only with new releases.
check-release:
	@newest=$$(curl -fsSL https://www.postgresql.org/versions.json | $(PYTHON) -c \
	  'import json, sys; print(*("%s.%s" % (v["major"], v["latestMinor"]) for v in json.load(sys.stdin) if v["current"]))') && \
	echo "built from $(RELEASE), newest release $$newest" && test "$$newest" = '$(RELEASE)'

clean:
	rm -rf build
