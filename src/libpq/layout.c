#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <openssl/x509_vfy.h>
#include <poll.h>
#include <sys/socket.h>
#include "postgres_fe.h"
#include "libpq-fe.h"
#include "libpq-int.h"
#include "mb/pg_wchar.h"

/* PostgreSQL's port.h names its own versions of these. */
#undef printf
#undef snprintf

static const char *names[80];
static char definitions[8192];
static size_t count, used;

static void define(const char *name, const char *format, long long value)
{
    names[count++] = name;
    used += (size_t)snprintf(definitions + used, sizeof definitions - used,
                             "    (define %s ", name);
    used += (size_t)snprintf(definitions + used, sizeof definitions - used, format, value);
    used += (size_t)snprintf(definitions + used, sizeof definitions - used, ")\n");
}

#define CONSTANT(name, value) define(name, "%lld", (long long)(value))
/* The binding reads each field with a fixed width; the assertion stops the
   build when libpq changes a field's width. */
#define FIELD(name, type, member, width)                                       \
    do {                                                                       \
        _Static_assert(sizeof(((type *)0)->member) == (width), name);          \
        CONSTANT(name, offsetof(type, member));                                \
    } while (0)

int main(void)
{
    names[count++] = "libpq-shared-object";
    used += (size_t)snprintf(definitions, sizeof definitions,
                             "    (define libpq-shared-object \"%s\")\n", LIBPQ_SHARED_OBJECT);
    CONSTANT("rtld-now", RTLD_NOW);
    CONSTANT("rtld-local", RTLD_LOCAL);
    CONSTANT("pollin", POLLIN);
    CONSTANT("pollout", POLLOUT);
    CONSTANT("pollfd-size", sizeof(struct pollfd));
    FIELD("pollfd-fd", struct pollfd, fd, 4);
    FIELD("pollfd-events", struct pollfd, events, 2);
    CONSTANT("eintr", EINTR);
    CONSTANT("int-max", INT_MAX);
    CONSTANT("f-setfd", F_SETFD);
    CONSTANT("fd-cloexec", FD_CLOEXEC);
    CONSTANT("f-dupfd-cloexec", F_DUPFD_CLOEXEC);
    CONSTANT("shut-rdwr", SHUT_RDWR);
    CONSTANT("x509-v-ok", X509_V_OK);

    CONSTANT("connection-ok", CONNECTION_OK);
    CONSTANT("connection-bad", CONNECTION_BAD);
    CONSTANT("connection-needed", CONNECTION_NEEDED);
    CONSTANT("polling-failed", PGRES_POLLING_FAILED);
    CONSTANT("polling-reading", PGRES_POLLING_READING);
    CONSTANT("polling-writing", PGRES_POLLING_WRITING);
    CONSTANT("polling-ok", PGRES_POLLING_OK);
    CONSTANT("result-empty-query", PGRES_EMPTY_QUERY);
    CONSTANT("result-command-ok", PGRES_COMMAND_OK);
    CONSTANT("result-tuples-ok", PGRES_TUPLES_OK);
    CONSTANT("result-tuples-chunk", PGRES_TUPLES_CHUNK);
    CONSTANT("result-copy-out", PGRES_COPY_OUT);
    CONSTANT("result-copy-in", PGRES_COPY_IN);
    CONSTANT("result-copy-both", PGRES_COPY_BOTH);
    CONSTANT("transaction-idle", PQTRANS_IDLE);
    CONSTANT("transaction-active", PQTRANS_ACTIVE);
    CONSTANT("transaction-open", PQTRANS_INTRANS);
    CONSTANT("transaction-failed", PQTRANS_INERROR);
    CONSTANT("encoding-utf8", PG_UTF8);
    CONSTANT("encoding-none", PG_SQL_ASCII);

    /* Fields of libpq's own connection structure, for what its interface
       leaves out. */
    FIELD("conn-status", PGconn, status, 4);
    FIELD("conn-try-next-address", PGconn, try_next_addr, 1);
    FIELD("conn-host-index", PGconn, whichhost, 4);
    FIELD("conn-address-index", PGconn, whichaddr, 4);
    FIELD("conn-connect-timeout", PGconn, connect_timeout, 8);
    FIELD("conn-sqlstate", PGconn, last_sqlstate, 6);
    CONSTANT("conn-error-message", offsetof(PGconn, errorMessage));

    CONSTANT("option-size", sizeof(PQconninfoOption));
    FIELD("option-keyword", PQconninfoOption, keyword, 8);
    FIELD("option-value", PQconninfoOption, val, 8);
    FIELD("option-display", PQconninfoOption, dispchar, 8);
    FIELD("notify-channel", PGnotify, relname, 8);
    FIELD("notify-process", PGnotify, be_pid, 4);
    FIELD("notify-payload", PGnotify, extra, 8);

    printf("(library (libpq layout)\n  (export");
    for (size_t i = 0; i != count; ++i)
        printf("%s%s", i % 4 == 0 ? "\n    " : " ", names[i]);
    printf(")\n  (import (chezscheme))\n%s  )\n", definitions);
    return 0;
}
