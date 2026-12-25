// SPDX-License-Identifier: GPL-3.0-only
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

struct pw_stream;
struct pw_properties;
struct spa_pod;

static void mark(const char *path, const char *text) {
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (fd < 0 || write(fd, text, strlen(text)) != (ssize_t)strlen(text)) _exit(90);
    close(fd);
}

void *dlopen(const char *name, int flags) {
    void *(*real)(const char *, int) = dlsym(RTLD_NEXT, "dlopen");
    const char *block = getenv("PAPER_TEST_BLOCK_LIBRARY");
    if (block && name && strstr(name, "libpipewire-0.3.so.0")) {
        mark(block, name);
        mark(block, "\n");
        return NULL;
    }
    return real(name, flags);
}

int pw_stream_connect(struct pw_stream *stream, int direction, uint32_t id,
                      unsigned flags, const struct spa_pod **params, uint32_t count) {
    const char *called = getenv("PAPER_TEST_CONNECT_CALLED");
    if (called) mark(called, "pw_stream_connect\n");
    void *lib = dlopen(getenv("PAPER_TEST_REAL_LIBRARY"), RTLD_LAZY | RTLD_NOLOAD);
    if (!lib) _exit(91);
    int (*real)(struct pw_stream *, int, uint32_t, unsigned, const struct spa_pod **, uint32_t) = dlsym(lib, "pw_stream_connect");
    if (!real) _exit(92);
    const char *entered = getenv("PAPER_TEST_ENTERED");
    if (!entered) {
        int result = real(stream, direction, id, flags, params, count);
        dlclose(lib);
        return result;
    }
    const struct pw_properties *(*props)(struct pw_stream *) = dlsym(lib, "pw_stream_get_properties");
    const char *(*get)(const struct pw_properties *, const char *) = dlsym(lib, "pw_properties_get");
    static int intercepted;
    if (!props || !get) _exit(92);
    if (!intercepted++) {
        const char *serial = get(props(stream), "target.object");
        if (!serial) _exit(93);
        mark(entered, serial);
        const char *release = getenv("PAPER_TEST_RELEASE");
        for (unsigned i = 0; access(release, F_OK) < 0; ++i) {
            if (i == 1600) _exit(94);
            nanosleep(&(struct timespec){.tv_nsec = 10000000}, NULL);
        }
    }
    int result = real(stream, direction, id, flags, params, count);
    if (intercepted == 1) {
        char status[32];
        snprintf(status, sizeof status, "%d", result);
        mark(getenv("PAPER_TEST_RETURNED"), status);
    }
    dlclose(lib);
    return result;
}
