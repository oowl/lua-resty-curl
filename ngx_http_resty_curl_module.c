#include <ngx_config.h>
#include <ngx_core.h>
#include <ngx_http.h>
#include <curl/curl.h>
#include <openssl/err.h>
#include "ngx_http_lua_util.h"
#include "ngx_http_lua_api.h"

#if LIBCURL_VERSION_NUM < 0x074d00
#error libcurl 7.77 or newer is required
#endif

#define DEFAULT_BODY_LIMIT (8 * 1024 * 1024)
#define MAX_LUA_STRING 0x7fffff00

typedef struct {
    char   *bytes;
    size_t  used, capacity, limit;
    unsigned exceeded:1;
} response_buffer_t;

typedef struct {
    ngx_http_request_t     *request;
    ngx_http_lua_co_ctx_t  *co;
    CURL                   *easy;
    struct curl_slist      *headers;
    response_buffer_t       body, head;
    ngx_event_t             done;
    ngx_queue_t             link;
    unsigned                attached:1;
    unsigned                collect_info:1;
    CURLcode                result;
} transfer_t;

static CURLM *multi;
static ngx_event_t deadline;
/* Nginx reads ev->data as a connection when logging timer operations. */
static ngx_connection_t deadline_connection = { .fd = (ngx_socket_t) -1 };
static ngx_queue_t transfers;
static void socket_ready(ngx_event_t *ev);

static size_t
append_bytes(char *ptr, size_t size, size_t count, void *data)
{
    response_buffer_t *b = data;
    size_t n = size * count, capacity;
    char *bytes;

    if (n > b->limit - b->used) {
        b->exceeded = 1;
        return 0;
    }
    if (b->used + n > b->capacity) {
        capacity = ngx_max(b->capacity * 2, ngx_max(4096, b->used + n));
        capacity = ngx_min(capacity, b->limit);
        bytes = realloc(b->bytes, capacity);
        if (bytes == NULL) {
            return 0;
        }
        b->capacity = capacity;
        b->bytes = bytes;
    }
    if (n) {
        ngx_memcpy(b->bytes + b->used, ptr, n);
        b->used += n;
    }
    return n;
}

static void
unwatch(ngx_connection_t *c)
{
    /* The curl fd may still be open. Unregister our duplicate explicitly
     * before closing it, even when the connection is going back in the pool. */
    if (c->read->active) {
        ngx_del_event(c->read, NGX_READ_EVENT, 0);
    }
    if (c->write->active) {
        ngx_del_event(c->write, NGX_WRITE_EVENT, 0);
    }
    ngx_close_connection(c);
}

static ngx_int_t
interest(ngx_event_t *ev, ngx_int_t type, int wanted)
{
    if (wanted && !ev->active) {
        return ngx_add_event(ev, type, NGX_LEVEL_EVENT);
    }
    if (!wanted && ev->active) {
        return ngx_del_event(ev, type, 0);
    }
    return NGX_OK;
}

static int
watch_socket(CURL *easy, curl_socket_t fd, int action, void *data, void *socketp)
{
    ngx_connection_t *c = socketp;
    ngx_socket_t watch_fd;

    if (action == CURL_POLL_REMOVE) {
        if (c) {
            curl_multi_assign(multi, fd, NULL);
            unwatch(c);
        }
        return 0;
    }
    if (c == NULL) {
        /* libcurl can close fd before CURL_POLL_REMOVE. Give nginx a stable
         * descriptor for event registration and retain the original for curl. */
        watch_fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
        if (watch_fd == (ngx_socket_t) -1) {
            ngx_log_error(NGX_LOG_ERR, ngx_cycle->log, ngx_errno,
                          "could not duplicate curl socket %d", fd);
            return -1;
        }
        c = ngx_get_connection(watch_fd, ngx_cycle->log);
        if (c == NULL) {
            ngx_close_socket(watch_fd);
            return -1;
        }
        c->data = (void *) (intptr_t) fd;
        c->read->handler = c->write->handler = socket_ready;
        c->read->log = c->write->log = ngx_cycle->log;
        if (curl_multi_assign(multi, fd, c) != CURLM_OK) {
            unwatch(c);
            return -1;
        }
    }
    if (interest(c->read, NGX_READ_EVENT, action & CURL_POLL_IN) != NGX_OK
        || interest(c->write, NGX_WRITE_EVENT, action & CURL_POLL_OUT) != NGX_OK)
    {
        return -1;
    }
    return 0;
}

static int
set_deadline(CURLM *m, long ms, void *data)
{
    if (deadline.timer_set) {
        ngx_del_timer(&deadline);
    }
    if (ms >= 0) {
        /* A zero timeout is deferred, including during curl_multi_add_handle. */
        ngx_add_timer(&deadline, (ngx_msec_t) ms);
    }
    return 0;
}

static ngx_int_t
open_multi(void)
{
    multi = curl_multi_init();
    if (multi == NULL) {
        return NGX_ERROR;
    }
    if (curl_multi_setopt(multi, CURLMOPT_SOCKETFUNCTION, watch_socket) != CURLM_OK
        || curl_multi_setopt(multi, CURLMOPT_TIMERFUNCTION, set_deadline) != CURLM_OK)
    {
        curl_multi_cleanup(multi);
        multi = NULL;
        return NGX_ERROR;
    }
    return NGX_OK;
}

static void
close_multi(void)
{
    curl_multi_cleanup(multi);
    multi = NULL;
    ERR_clear_error();
    if (deadline.timer_set) {
        ngx_del_timer(&deadline);
    }
}

static void
detach(transfer_t *t)
{
    if (t->attached) {
        curl_multi_remove_handle(multi, t->easy);
        ERR_clear_error();
        t->attached = 0;
    }
}

static void
destroy_transfer(transfer_t *t)
{
    if (t->done.posted) {
        ngx_delete_posted_event((&t->done));
    }
    detach(t);
    curl_easy_cleanup(t->easy);
    ERR_clear_error();
    curl_slist_free_all(t->headers);
    free(t->body.bytes);
    free(t->head.bytes);
    ngx_queue_remove(&t->link);
    ngx_free(t);
}

static void
cancel_wait(void *data)
{
    ngx_http_lua_co_ctx_t *co = data;
    transfer_t *t = co->data;
    co->data = t->request;
    /* Let libcurl close an otherwise idle connection on cancellation. Some
     * backends defer sending the stream reset on a cached connection. */
    if (t->attached) {
        curl_easy_setopt(t->easy, CURLOPT_FORBID_REUSE, 1L);
    }
    destroy_transfer(t);
}

static void
push_http_version(lua_State *L, CURL *easy)
{
    long version = CURL_HTTP_VERSION_NONE;
    curl_easy_getinfo(easy, CURLINFO_HTTP_VERSION, &version);
    switch (version) {
    case CURL_HTTP_VERSION_1_0: lua_pushnumber(L, 1.0); break;
    case CURL_HTTP_VERSION_1_1: lua_pushnumber(L, 1.1); break;
    case CURL_HTTP_VERSION_2_0: lua_pushinteger(L, 2); break;
    case CURL_HTTP_VERSION_3:   lua_pushinteger(L, 3); break;
    default:                    lua_pushnil(L);
    }
}

static void
push_transfer_info(lua_State *L, CURL *easy)
{
    long count, port;
    char *ip;
    curl_off_t us;
    size_t i;
    static const struct { CURLINFO info; const char *name; } times[] = {
        { CURLINFO_NAMELOOKUP_TIME_T, "namelookup_time" },
        { CURLINFO_CONNECT_TIME_T, "connect_time" },
        { CURLINFO_APPCONNECT_TIME_T, "appconnect_time" },
        { CURLINFO_STARTTRANSFER_TIME_T, "starttransfer_time" },
        { CURLINFO_TOTAL_TIME_T, "total_time" }
    };

    lua_createtable(L, 0, 8);
    if (curl_easy_getinfo(easy, CURLINFO_NUM_CONNECTS, &count) == CURLE_OK) {
        lua_pushinteger(L, count);
        lua_setfield(L, -2, "num_connects");
    }
    if (curl_easy_getinfo(easy, CURLINFO_PRIMARY_IP, &ip) == CURLE_OK && ip && *ip) {
        lua_pushstring(L, ip);
        lua_setfield(L, -2, "primary_ip");
    }
    if (curl_easy_getinfo(easy, CURLINFO_PRIMARY_PORT, &port) == CURLE_OK && port > 0) {
        lua_pushinteger(L, port);
        lua_setfield(L, -2, "primary_port");
    }
    for (i = 0; i < sizeof(times) / sizeof(times[0]); i++) {
        if (curl_easy_getinfo(easy, times[i].info, &us) == CURLE_OK) {
            lua_pushnumber(L, (lua_Number) us / 1000000);
            lua_setfield(L, -2, times[i].name);
        }
    }
}

static void
complete(ngx_event_t *ev)
{
    transfer_t *t = ev->data;
    ngx_http_lua_co_ctx_t *co = t->co;
    lua_State *L = ngx_http_lua_get_co_ctx_vm(co);
    long status = 0;
    int n;

    if (t->result == CURLE_OK) {
        curl_easy_getinfo(t->easy, CURLINFO_RESPONSE_CODE, &status);
        lua_pushinteger(L, status);
        lua_pushlstring(L, t->head.bytes ? t->head.bytes : "", t->head.used);
        lua_pushlstring(L, t->body.bytes ? t->body.bytes : "", t->body.used);
        push_http_version(L, t->easy);
        n = 4;
        if (t->collect_info) {
            push_transfer_info(L, t->easy);
            n++;
        }
    } else {
        lua_pushnil(L);
        const char *reason = curl_easy_strerror(t->result);
        if (t->head.exceeded) reason = "response headers exceed 128 KiB";
        if (t->body.exceeded && t->body.limit != DEFAULT_BODY_LIMIT) {
            lua_pushfstring(L, "response body exceeds %d bytes", (int) t->body.limit);
        } else {
            lua_pushstring(L, t->body.exceeded ? "response body exceeds 8 MiB" : reason);
        }
        n = 2;
    }
    co->cleanup = NULL;
    co->data = t->request;
    destroy_transfer(t);
    ngx_http_lua_co_ctx_resume_helper(co, n);
}

static void
drive(curl_socket_t fd, int flags)
{
    int running, remaining;
    CURLMsg *msg;
    transfer_t *t;
    ngx_queue_t *q;
    CURLMcode rc = curl_multi_socket_action(multi, fd, flags, &running);

    /* Nginx and libcurl may share the worker thread's OpenSSL error queue.
     * A failed handshake can leave entries even after libcurl returns. */
    ERR_clear_error();
    if (rc != CURLM_OK) {
        ngx_log_error(NGX_LOG_ERR, ngx_cycle->log, 0,
                      "curl socket action failed: %s", curl_multi_strerror(rc));
        for (q = ngx_queue_head(&transfers); q != ngx_queue_sentinel(&transfers);
             q = ngx_queue_next(q))
        {
            t = ngx_queue_data(q, transfer_t, link);
            if (t->attached) {
                detach(t);
                t->result = CURLE_FAILED_INIT;
                ngx_post_event((&t->done), &ngx_posted_events);
            }
        }
        /* libcurl leaves transfer state uncertain after a multi error. */
        close_multi();
        if (open_multi() != NGX_OK) {
            ngx_log_error(NGX_LOG_ALERT, ngx_cycle->log, 0,
                          "could not restart curl multi handle");
        }
        return;
    }

    while ((msg = curl_multi_info_read(multi, &remaining)) != NULL) {
        if (msg->msg == CURLMSG_DONE) {
            curl_easy_getinfo(msg->easy_handle, CURLINFO_PRIVATE, &t);
            t->result = msg->data.result;
            detach(t);
            ngx_post_event((&t->done), &ngx_posted_events);
        }
    }
}

static void
socket_ready(ngx_event_t *ev)
{
    ngx_connection_t *c = ev->data;
    int flags = ev->write ? CURL_CSELECT_OUT : CURL_CSELECT_IN;
    drive((curl_socket_t) (intptr_t) c->data,
          ev->error ? flags | CURL_CSELECT_ERR : flags);
}

static void
timeout_ready(ngx_event_t *ev)
{
    drive(CURL_SOCKET_TIMEOUT, 0);
}

static int
fail(lua_State *L, const char *reason)
{
    lua_pushnil(L);
    lua_pushstring(L, reason);
    return 2;
}

#define SETOPT(key, value)                                              \
    do {                                                                \
        error = curl_easy_setopt(t->easy, key, value);                  \
        if (error != CURLE_OK) goto failed;                             \
    } while (0)

/* Input is normalized by resty.curl.http. COPYPOSTFIELDS and CURL_BLOB_COPY
 * make the lifetime of a transfer independent of the Lua strings. */
static int
start(lua_State *L)
{
    ngx_http_request_t *r = ngx_http_lua_get_request(L);
    ngx_http_lua_ctx_t *ctx;
    ngx_http_lua_co_ctx_t *co;
    transfer_t *t;
    struct curl_slist *list;
    struct curl_blob blob;
    CURLoption tls_options[] = { CURLOPT_CAINFO_BLOB, CURLOPT_SSLCERT_BLOB,
                                 CURLOPT_SSLKEY_BLOB };
    CURLcode error;
    size_t i, length;
    const char *url = luaL_checkstring(L, 1);
    const char *method = luaL_checkstring(L, 2);
    const char *body = luaL_optlstring(L, 4, NULL, &length);
    long timeout = luaL_checkinteger(L, 5);
    lua_Number requested = luaL_checknumber(L, 6);
    lua_Number limit = luaL_optnumber(L, 12, DEFAULT_BODY_LIMIT);
    long version;

    if (!(limit >= 0 && limit <= MAX_LUA_STRING) || limit != (size_t) limit) {
        return fail(L, "invalid max_response_body_size");
    }
    if (requested == 2) {
        if (!(curl_version_info(CURLVERSION_NOW)->features & CURL_VERSION_HTTP2)) {
            return fail(L, "libcurl lacks HTTP/2 support");
        }
        version = CURL_HTTP_VERSION_2_0;
    } else if (requested == 3) {
#if LIBCURL_VERSION_NUM >= 0x075800
        const curl_version_info_data *info = curl_version_info(CURLVERSION_NOW);
        if (info->version_num < 0x075800 || !(info->features & CURL_VERSION_HTTP3)) {
            return fail(L, "HTTP/3 requires libcurl 7.88 or later with HTTP/3 support");
        }
        version = CURL_HTTP_VERSION_3ONLY;
#else
        return fail(L, "HTTP/3 requires libcurl 7.88 or later with HTTP/3 support");
#endif
    } else {
        version = requested == 1.0 ? CURL_HTTP_VERSION_1_0 : CURL_HTTP_VERSION_1_1;
    }

    luaL_checktype(L, 3, LUA_TTABLE);
    if (r == NULL || multi == NULL) {
        return fail(L, "no active HTTP worker");
    }
    ctx = ngx_http_get_module_ctx(r, ngx_http_lua_module);
    if (ctx == NULL || ctx->cur_co_ctx == NULL || ctx->cur_co_ctx->co != L) {
        return fail(L, "no active ngx_lua coroutine");
    }
    ngx_http_lua_check_context(L, ctx, NGX_HTTP_LUA_CONTEXT_YIELDABLE);
    co = ctx->cur_co_ctx;
    t = ngx_calloc(sizeof(*t), ngx_cycle->log);
    if (t == NULL) {
        return fail(L, "out of memory");
    }
    t->easy = curl_easy_init();
    if (t->easy == NULL) {
        ngx_free(t);
        return fail(L, "could not allocate curl easy handle");
    }
    t->body.limit = (size_t) limit;
    t->collect_info = lua_toboolean(L, 13);
    t->head.limit = 128 * 1024;
    t->done.handler = complete;
    t->done.log = ngx_cycle->log;
    t->done.data = t;
    t->request = r;
    t->co = co;
    ngx_queue_insert_tail(&transfers, &t->link);

    SETOPT(CURLOPT_PRIVATE, t);
    SETOPT(CURLOPT_URL, url);
#if LIBCURL_VERSION_NUM >= 0x075500
    SETOPT(CURLOPT_PROTOCOLS_STR, "http,https");
#else
    SETOPT(CURLOPT_PROTOCOLS, (long) (CURLPROTO_HTTP | CURLPROTO_HTTPS));
#endif
    SETOPT(CURLOPT_PROXY, "");
    SETOPT(CURLOPT_NOSIGNAL, 1L);
    SETOPT(CURLOPT_HTTP_VERSION, version);
    SETOPT(CURLOPT_TIMEOUT_MS, timeout);
    SETOPT(CURLOPT_FORBID_REUSE, (long) !lua_toboolean(L, 7));
    SETOPT(CURLOPT_SSL_VERIFYPEER, (long) lua_toboolean(L, 8));
    SETOPT(CURLOPT_SSL_VERIFYHOST, lua_toboolean(L, 8) ? 2L : 0L);
    for (i = 0; i < 3; i++) {
        if (lua_type(L, 9 + i) == LUA_TSTRING) {
            blob.data = (void *) lua_tolstring(L, 9 + i, &blob.len);
            blob.flags = CURL_BLOB_COPY;
            SETOPT(tls_options[i], &blob);
        }
    }
    SETOPT(CURLOPT_WRITEFUNCTION, append_bytes);
    SETOPT(CURLOPT_WRITEDATA, &t->body);
    SETOPT(CURLOPT_HEADERFUNCTION, append_bytes);
    SETOPT(CURLOPT_HEADERDATA, &t->head);
    if (body != NULL) {
        SETOPT(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t) length);
        SETOPT(CURLOPT_COPYPOSTFIELDS, body);
    }
    SETOPT(CURLOPT_CUSTOMREQUEST, method);
    if (strcmp(method, "HEAD") == 0) {
        SETOPT(CURLOPT_NOBODY, 1L);
    }
    for (i = 1; i <= lua_objlen(L, 3); i++) {
        lua_rawgeti(L, 3, i);
        if (lua_type(L, -1) != LUA_TSTRING) {
            error = CURLE_BAD_FUNCTION_ARGUMENT;
            goto failed;
        }
        list = curl_slist_append(t->headers, lua_tostring(L, -1));
        lua_pop(L, 1);
        if (list == NULL) {
            error = CURLE_OUT_OF_MEMORY;
            goto failed;
        }
        t->headers = list;
    }
    SETOPT(CURLOPT_HTTPHEADER, t->headers);
    if (curl_multi_add_handle(multi, t->easy) != CURLM_OK) {
        error = CURLE_FAILED_INIT;
        goto failed;
    }
    t->attached = 1;
    ngx_http_lua_cleanup_pending_operation(co);
    co->data = t;
    co->cleanup = cancel_wait;
    return lua_yield(L, 0);

failed:
    destroy_transfer(t);
    return fail(L, curl_easy_strerror(error));
}

static int
load(lua_State *L)
{
    lua_pushcfunction(L, start);
    return 1;
}

static ngx_int_t
preload(ngx_conf_t *cf)
{
    return ngx_http_lua_add_package_preload(cf, "resty.curl.native", load);
}

static ngx_int_t
worker_init(ngx_cycle_t *cycle)
{
    if (ngx_process != NGX_PROCESS_WORKER && ngx_process != NGX_PROCESS_SINGLE) {
        return NGX_OK;
    }
    if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK) {
        return NGX_ERROR;
    }
    if (!(curl_version_info(CURLVERSION_NOW)->features & CURL_VERSION_ASYNCHDNS)) {
        ngx_log_error(NGX_LOG_EMERG, cycle->log, 0, "curl client needs AsynchDNS");
        return NGX_ERROR;
    }
    ngx_queue_init(&transfers);
    deadline.handler = timeout_ready;
    deadline.data = &deadline_connection;
    deadline.log = cycle->log;
    return open_multi();
}

static void
worker_exit(ngx_cycle_t *cycle)
{
    transfer_t *t;

    if (multi) {
        while (!ngx_queue_empty(&transfers)) {
            t = ngx_queue_data(ngx_queue_head(&transfers), transfer_t, link);
            t->co->cleanup = NULL;
            t->co->data = t->request;
            destroy_transfer(t);
        }
        close_multi();
        curl_global_cleanup();
    }
}

static ngx_http_module_t context = {
    NULL, preload, NULL, NULL, NULL, NULL, NULL, NULL
};

ngx_module_t ngx_http_resty_curl_module = {
    NGX_MODULE_V1, &context, NULL, NGX_HTTP_MODULE,
    NULL, NULL, worker_init, NULL, NULL, worker_exit, NULL,
    NGX_MODULE_V1_PADDING
};
