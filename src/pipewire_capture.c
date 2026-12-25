// SPDX-License-Identifier: GPL-3.0-only
// Single-connection capture adapted from PaperPipes (GPL-3.0-only).
#define _GNU_SOURCE
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

typedef int (*rank_fn)(void *, const char *, const char *, const char *);
typedef int (*stop_fn)(void *);
typedef void (*target_fn)(void *, uint64_t);
typedef void (*pcm_fn)(void *, const uint8_t *, size_t);

const char *paper_pw_routing_override(void) {
    // PipeWire 1.6 stream.c tests presence, not length, for these two
    // variables: an empty NODE still overwrites the selected target.
    if (getenv("PIPEWIRE_NODE")) return "PIPEWIRE_NODE";
    if (getenv("PIPEWIRE_AUTOCONNECT")) return "PIPEWIRE_AUTOCONNECT";
    const char *props = getenv("PIPEWIRE_PROPS");
    if (props && *props) return "PIPEWIRE_PROPS";
    // QUANTUM, LATENCY and RATE set timing properties, not routing.
    return NULL;
}

#ifdef __linux__
#include <dlfcn.h>
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <pipewire/pipewire.h>
#include <pipewire/extensions/metadata.h>
#include <spa/param/audio/format-utils.h>
#include <spa/utils/json.h>

enum capture_mode { CAPTURE_APP, CAPTURE_SINK, CAPTURE_MIC };
extern int paper_pw_prefer(int rank, uint64_t serial, int old_rank, uint64_t old_serial);

#define SONAME "libpipewire-0.3.so.0"
#define SYMBOLS(X) \
    X(pw_init) X(pw_deinit) X(pw_main_loop_new) X(pw_main_loop_get_loop) \
    X(pw_main_loop_destroy) X(pw_context_new) X(pw_context_destroy) \
    X(pw_context_connect) X(pw_core_disconnect) X(pw_proxy_destroy) \
    X(pw_properties_new) X(pw_stream_new) X(pw_stream_add_listener) \
    X(pw_stream_connect) X(pw_stream_destroy) X(pw_stream_dequeue_buffer) \
    X(pw_stream_queue_buffer)

struct api {
#define FIELD(name) __typeof__(&name) name;
    SYMBOLS(FIELD)
#undef FIELD
};

static void *open_library(void) {
    void *lib = dlopen(SONAME, RTLD_LAZY | RTLD_LOCAL);
    if (lib) return lib;
    // The standalone package has no store reference to PipeWire. Find the
    // same installation as the first executable pw-record on PATH.
    const char *path = getenv("PATH");
    if (!path) path = "/usr/local/bin:/usr/bin:/bin";
    for (;;) {
        const char *end = strchr(path, ':');
        size_t n = end ? (size_t)(end - path) : strlen(path);
        char file[PATH_MAX], resolved[PATH_MAX];
        if (n < sizeof file - sizeof "/pw-record") {
            if (n) snprintf(file, sizeof file, "%.*s/pw-record", (int)n, path);
            else memcpy(file, "./pw-record", sizeof "./pw-record");
            if (access(file, X_OK) == 0 && realpath(file, resolved)) {
                char *slash = strrchr(resolved, '/');
                if (slash) {
                    *slash = 0;
                    int len = snprintf(file, sizeof file, "%s/../lib/" SONAME, resolved);
                    if (len > 0 && (size_t)len < sizeof file)
                        return dlopen(file, RTLD_LAZY | RTLD_LOCAL);
                }
                return NULL;
            }
        }
        if (!end) return NULL;
        path = end + 1;
    }
}

struct session;
struct node {
    struct node *next;
    struct session *session;
    struct pw_node *proxy;
    struct spa_hook listener;
    uint64_t serial;
    uint32_t id;
    int rank;
    char *name;
};

struct session {
    const struct api *api;
    void *user;
    rank_fn rank;
    target_fn target;
    pcm_fn pcm;
    struct pw_core *core;
    struct pw_registry *registry;
    struct pw_metadata *metadata;
    struct pw_stream *stream;
    struct spa_hook core_listener, registry_listener, metadata_listener, stream_listener;
    struct node *nodes, *selected;
    const char *routing_override;
    int sync, synced, dead, stream_failed;
    enum capture_mode mode;
    uint32_t metadata_id;
    char default_node[1024];
    int64_t last_pcm;
};

static int64_t monotonic_ms(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) < 0) return 0;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static void core_error(void *data, uint32_t id, int seq, int res, const char *message) {
    (void)seq; (void)message;
    struct session *s = data;
    if (id == PW_ID_CORE || res == -EPIPE || res == -ECONNRESET) s->dead = 1;
}

static void core_done(void *data, uint32_t id, int seq) {
    struct session *s = data;
    if (id != PW_ID_CORE || seq != s->sync) return;
    if (s->synced == 0) {
        // The first fence receives registry globals, the second receives
        // initial properties from the Node bindings made in those callbacks.
        s->synced = 1;
        s->sync = pw_core_sync(s->core, PW_ID_CORE, s->sync);
        if (s->sync < 0) s->dead = 1;
    } else s->synced = 2;
}

static const struct pw_core_events core_events = {
    PW_VERSION_CORE_EVENTS, .done = core_done, .error = core_error,
};

static int eligible(enum capture_mode mode, const char *cls) {
    if (!cls) return 0;
    if (mode == CAPTURE_APP) return !strcmp(cls, "Stream/Output/Audio");
    if (mode == CAPTURE_SINK) return !strcmp(cls, "Audio/Sink");
    return !strcmp(cls, "Audio/Source") || !strcmp(cls, "Audio/Source/Virtual");
}

static int metadata_property(void *data, uint32_t subject, const char *key, const char *type, const char *value) {
    (void)type;
    struct session *s = data;
    if (subject != PW_ID_CORE) return 0;
    const char *expected = s->mode == CAPTURE_SINK ? "default.audio.sink" : "default.audio.source";
    if (key && strcmp(key, expected)) return 0;
    s->default_node[0] = 0;
    if (key && value && spa_json_str_object_find(value, strlen(value), "name", s->default_node, sizeof s->default_node) <= 0)
        s->default_node[0] = 0;
    return 0;
}

static const struct pw_metadata_events metadata_events = {
    PW_VERSION_METADATA_EVENTS, .property = metadata_property,
};

static void node_info(void *data, const struct pw_node_info *info) {
    struct node *n = data;
    if (!(info->change_mask & PW_NODE_CHANGE_MASK_PROPS)) return;
    const struct spa_dict *props = info->props;
    const char *cls = props ? spa_dict_lookup(props, PW_KEY_MEDIA_CLASS) : NULL;
    n->rank = -1;
    free(n->name);
    n->name = NULL;
    if (!eligible(n->session->mode, cls)) return;
    if (n->session->mode != CAPTURE_APP) {
        const char *name = spa_dict_lookup(props, PW_KEY_NODE_NAME);
        if (name) n->name = strdup(name);
        return;
    }
    n->rank = n->session->rank(n->session->user,
        spa_dict_lookup(props, PW_KEY_APP_NAME),
        spa_dict_lookup(props, PW_KEY_APP_PROCESS_BINARY),
        spa_dict_lookup(props, PW_KEY_NODE_NAME));
}

static const struct pw_node_events node_events = { PW_VERSION_NODE_EVENTS, .info = node_info };

static void global(void *data, uint32_t id, uint32_t permissions, const char *type,
                   uint32_t version, const struct spa_dict *props) {
    (void)permissions;
    struct session *s = data;
    if (!props) return;
    if (s->mode != CAPTURE_APP && !s->metadata && !strcmp(type, PW_TYPE_INTERFACE_Metadata)) {
        const char *name = spa_dict_lookup(props, PW_KEY_METADATA_NAME);
        if (!name || strcmp(name, "default")) return;
        s->metadata = pw_registry_bind(s->registry, id, type, SPA_MIN(version, PW_VERSION_METADATA), 0);
        s->metadata_id = id;
        if (s->metadata && pw_metadata_add_listener(s->metadata, &s->metadata_listener, &metadata_events, s) < 0) {
            s->api->pw_proxy_destroy((struct pw_proxy *)s->metadata);
            s->metadata = NULL;
        }
        return;
    }
    if (strcmp(type, PW_TYPE_INTERFACE_Node)) return;
    const char *cls = spa_dict_lookup(props, PW_KEY_MEDIA_CLASS);
    if (!eligible(s->mode, cls)) return;
    const char *serial = spa_dict_lookup(props, PW_KEY_OBJECT_SERIAL);
    if (!serial || !*serial || serial[strspn(serial, "0123456789")]) return;
    errno = 0;
    uint64_t number = strtoull(serial, NULL, 10);
    if (!number || errno) return;
    struct node *n = calloc(1, sizeof *n);
    if (!n) return;
    n->session = s;
    n->serial = number;
    n->id = id;
    n->rank = -1;
    n->proxy = pw_registry_bind(s->registry, id, type, SPA_MIN(version, PW_VERSION_NODE), 0);
    if (!n->proxy || pw_node_add_listener(n->proxy, &n->listener, &node_events, n) < 0) {
        if (n->proxy) s->api->pw_proxy_destroy((struct pw_proxy *)n->proxy);
        free(n);
        return;
    }
    n->next = s->nodes;
    s->nodes = n;
}

static void drop_stream(struct session *s) {
    if (s->stream) {
        spa_hook_remove(&s->stream_listener);
        s->api->pw_stream_destroy(s->stream);
        s->stream = NULL;
        s->target(s->user, 0);
    }
    s->selected = NULL;
    s->stream_failed = 0;
    s->last_pcm = 0;
}

static void drop_metadata(struct session *s) {
    if (!s->metadata) return;
    spa_hook_remove(&s->metadata_listener);
    s->api->pw_proxy_destroy((struct pw_proxy *)s->metadata);
    s->metadata = NULL;
    s->default_node[0] = 0;
}

static void global_remove(void *data, uint32_t id) {
    struct session *s = data;
    if (s->metadata && s->metadata_id == id) drop_metadata(s);
    for (struct node **p = &s->nodes; *p; p = &(*p)->next) {
        struct node *n = *p;
        if (n->id != id) continue;
        if (s->selected == n) drop_stream(s);
        *p = n->next;
        spa_hook_remove(&n->listener);
        s->api->pw_proxy_destroy((struct pw_proxy *)n->proxy);
        free(n->name);
        free(n);
        return;
    }
}

static const struct pw_registry_events registry_events = {
    PW_VERSION_REGISTRY_EVENTS, .global = global, .global_remove = global_remove,
};

static int node_rank(const struct session *s, const struct node *n) {
    if (s->mode == CAPTURE_APP) return n->rank;
    return s->default_node[0] && n->name && !strcmp(n->name, s->default_node) ? 0 : -1;
}

static void state_changed(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
    (void)error;
    struct session *s = data;
    if (state == PW_STREAM_STATE_ERROR || (old != PW_STREAM_STATE_UNCONNECTED && state == PW_STREAM_STATE_UNCONNECTED))
        s->stream_failed = 1;
}

static void process(void *data) {
    struct session *s = data;
    struct pw_buffer *b;
    for (unsigned i = 0; i < 32 && s->stream && (b = s->api->pw_stream_dequeue_buffer(s->stream)); ++i) {
        if (!s->dead && !s->stream_failed && s->selected && node_rank(s, s->selected) >= 0 && b->buffer && b->buffer->n_datas == 1) {
            const struct spa_data *d = &b->buffer->datas[0];
            if (d->chunk && (d->chunk->flags & SPA_CHUNK_FLAG_EMPTY)) {
                s->pcm(s->user, NULL, 0);
                s->last_pcm = 0;
            } else if (d->data && d->chunk && d->maxsize && !(d->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED)) {
                uint32_t offset = d->chunk->offset % d->maxsize;
                uint32_t size = SPA_MIN(d->chunk->size, d->maxsize);
                if (size && size % 4 == 0 && size <= d->maxsize - offset) {
                    s->pcm(s->user, (const uint8_t *)d->data + offset, size);
                    s->last_pcm = monotonic_ms();
                }
            }
        }
        s->api->pw_stream_queue_buffer(s->stream, b);
    }
}

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS, .state_changed = state_changed, .process = process,
};

static int attach(struct session *s, struct node *n) {
    s->routing_override = paper_pw_routing_override();
    if (s->routing_override) return -EPERM;
    char serial[32];
    snprintf(serial, sizeof serial, "%" PRIu64, n->serial);
    struct pw_properties *props = s->api->pw_properties_new(
        PW_KEY_NODE_NAME, s->mode == CAPTURE_APP ? "paper-app-capture" : "paperx-device-capture", PW_KEY_MEDIA_TYPE, "Audio",
        PW_KEY_MEDIA_CATEGORY, "Capture", PW_KEY_TARGET_OBJECT, serial,
        "node.dont-fallback", "true", "node.dont-move", "true",
        PW_KEY_NODE_DONT_RECONNECT, "true", PW_KEY_STREAM_CAPTURE_SINK, s->mode == CAPTURE_SINK ? "true" : "false", NULL);
    if (!props) return -ENOMEM;
    // Never open another connection here, even if this one just died.
    s->stream = s->api->pw_stream_new(s->core, "PaperX beat FX capture", props);
    if (!s->stream) return -ENOMEM;
    s->selected = n;
    s->api->pw_stream_add_listener(s->stream, &s->stream_listener, &stream_events, s);
    uint8_t buffer[1024];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(buffer, sizeof buffer);
    const struct spa_pod *param = spa_format_audio_raw_build(&builder, SPA_PARAM_EnumFormat,
        &SPA_AUDIO_INFO_RAW_INIT(.format = SPA_AUDIO_FORMAT_S16_LE, .rate = 48000, .channels = 2,
            .position = { SPA_AUDIO_CHANNEL_FL, SPA_AUDIO_CHANNEL_FR }));
    if (!param) return -EINVAL;
    int result = s->api->pw_stream_connect(s->stream, PW_DIRECTION_INPUT, PW_ID_ANY,
        PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_DONT_RECONNECT,
        &param, 1);
    if (result >= 0) s->target(s->user, n->serial);
    return result;
}

static void run_connection(struct session *s, stop_fn stop) {
    struct pw_main_loop *main_loop = s->api->pw_main_loop_new(NULL);
    if (!main_loop) return;
    struct pw_loop *loop = s->api->pw_main_loop_get_loop(main_loop);
    struct pw_context *ctx = s->api->pw_context_new(loop, NULL, 0);
    if (!ctx) goto loop_out;
    s->core = s->api->pw_context_connect(ctx, NULL, 0);
    if (!s->core) goto context_out;
    if (pw_core_add_listener(s->core, &s->core_listener, &core_events, s) < 0)
        goto core_out;
    s->registry = pw_core_get_registry(s->core, PW_VERSION_REGISTRY, 0);
    if (!s->registry || pw_registry_add_listener(s->registry, &s->registry_listener, &registry_events, s) < 0)
        goto registry_out;
    s->sync = pw_core_sync(s->core, PW_ID_CORE, 0);
    if (s->sync < 0) goto registry_out;
    int64_t deadline = monotonic_ms() + 2000;
    pw_loop_enter(loop);
    while (!stop(s->user) && !s->dead && !s->stream_failed) {
        int rc = pw_loop_iterate(loop, 50);
        if (rc < 0 && rc != -EINTR) break;
        if (s->dead || s->stream_failed || stop(s->user)) break;
        if (s->synced < 2) {
            if (monotonic_ms() >= deadline) break;
            continue;
        }
        struct node *best = NULL;
        int best_rank = -1;
        for (struct node *n = s->nodes; n; n = n->next) {
            int rank = node_rank(s, n);
            if (paper_pw_prefer(rank, n->serial, best_rank, best ? best->serial : 0)) {
                best = n;
                best_rank = rank;
            }
        }
        if (best != s->selected) {
            drop_stream(s);
            if (best && attach(s, best) < 0) break;
        }
        if (s->last_pcm && monotonic_ms() - s->last_pcm >= 500) {
            s->last_pcm = 0;
            s->pcm(s->user, NULL, 0);
        }
    }
    pw_loop_leave(loop);
    drop_stream(s);
    while (s->nodes) global_remove(s, s->nodes->id);
    drop_metadata(s);
registry_out:
    if (s->registry) {
        spa_hook_remove(&s->registry_listener);
        s->api->pw_proxy_destroy((struct pw_proxy *)s->registry);
    }
    spa_hook_remove(&s->core_listener);
core_out:
    s->api->pw_core_disconnect(s->core);
context_out:
    s->api->pw_context_destroy(ctx);
loop_out:
    s->api->pw_main_loop_destroy(main_loop);
}

int paper_pw_run(void *user, int mode, rank_fn rank, stop_fn stop, target_fn target, pcm_fn pcm,
                 const char **routing_override) {
    *routing_override = paper_pw_routing_override();
    if (*routing_override) return -EPERM;
    void *lib = open_library();
    if (!lib) return -ENOENT;
    struct api api;
    // Honor normal ELF symbol interposition for an already resident API.
#define LOAD(name) do { \
        api.name = dlsym(RTLD_DEFAULT, #name); \
        if (!api.name) api.name = dlsym(lib, #name); \
        if (!api.name) { dlclose(lib); return -ENOSYS; } \
    } while (0);
    SYMBOLS(LOAD)
#undef LOAD
    api.pw_init(NULL, NULL);
    while (!stop(user)) {
        struct session s = { .api = &api, .user = user, .rank = rank, .target = target, .pcm = pcm, .mode = mode };
        run_connection(&s, stop);
        if (s.routing_override) {
            *routing_override = s.routing_override;
            break;
        }
        // Cap shutdown wait while avoiding a busy reconnect when the socket
        // is unavailable or WirePlumber refuses the requested stream.
        int64_t until = monotonic_ms() + 500;
        while (!stop(user) && monotonic_ms() < until) {
            struct timespec delay = {.tv_nsec = 25000000};
            nanosleep(&delay, NULL);
        }
    }
    api.pw_deinit();
    dlclose(lib);
    return *routing_override ? -EPERM : 0;
}
#else
int paper_pw_run(void *user, int mode, rank_fn rank, stop_fn stop, target_fn target, pcm_fn pcm,
                 const char **routing_override) {
    (void)user; (void)mode; (void)rank; (void)stop; (void)target; (void)pcm;
    *routing_override = paper_pw_routing_override();
    return -1;
}
#endif
