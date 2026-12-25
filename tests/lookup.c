#include <netdb.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifndef __APPLE__
#include <dlfcn.h>
#endif

/* Loaded before the C library, so that a name lookup can be made to take as
   long as a test wants: one of "slow.test" waits for the file that
   LOOKUP_GATE names, and gives 127.0.0.1. */

typedef int lookup(const char *, const char *, const struct addrinfo *, struct addrinfo **);

static int slow_lookup(lookup *real, const char *host, const char *service,
                       const struct addrinfo *hints, struct addrinfo **result)
{
    if (host && strcmp(host, "slow.test") == 0) {
        while (access(getenv("LOOKUP_GATE"), F_OK) != 0)
            usleep(2000);
        host = "127.0.0.1";
    }
    return real(host, service, hints, result);
}

#ifdef __APPLE__
static int replacement(const char *host, const char *service, const struct addrinfo *hints,
                       struct addrinfo **result)
{
    return slow_lookup(getaddrinfo, host, service, hints, result);
}

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void *replacement, *original;
} interpose = {(const void *)replacement, (const void *)getaddrinfo};
#else
int getaddrinfo(const char *host, const char *service, const struct addrinfo *hints,
                struct addrinfo **result)
{
    return slow_lookup((lookup *)dlsym(RTLD_NEXT, "getaddrinfo"), host, service, hints, result);
}
#endif
