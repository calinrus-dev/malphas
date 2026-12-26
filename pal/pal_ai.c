#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif
#if !defined(_WIN32)
  #if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
    #define _DARWIN_C_SOURCE
  #endif
  #define _DEFAULT_SOURCE
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_ai.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if !defined(_WIN32)
  #include <errno.h>
  #include <fcntl.h>
  #include <limits.h>
  #include <poll.h>
  #include <pthread.h>
  #include <signal.h>
  #include <strings.h>
  #include <sys/socket.h>
  #include <sys/stat.h>
  #include <sys/types.h>
  #include <sys/un.h>
  #include <sys/wait.h>
  #include <time.h>
  #include <unistd.h>
  #if defined(__linux__)
    #include <sys/prctl.h>
  #endif
#endif

#define AI_QUEUE_CAP     16u
#define AI_PROMPT_MAX    1024u
#define AI_RESP_MAX      8192u
#define AI_SCENE_CTX_MAX 8192u
#define AI_TOOL_JSON_MAX 4096u
#define AI_IPC_READ_MS   1000
#define AI_KILL_MS       1500 /* what a cancelled provider gets between SIGTERM and SIGKILL */

#if !defined(_WIN32)

#if !defined(MSG_NOSIGNAL)
  #define MSG_NOSIGNAL 0
#endif

struct MalphasAiRuntime {
    pthread_mutex_t      mu;
    pthread_cond_t       cv;
    pthread_cond_t       tool_cv;
    pthread_t            worker_tid;
    pthread_t            ipc_tid;
    int                  worker_started;
    int                  ipc_started;
    int                  shutdown;
    int                  wake_fds[2];
    int                  ipc_listen_fd;
    char                 ipc_path[128];
    char                 workspace_root[512];
    MalphasFileSnapRing* file_ring;

    uint32_t        provider_id;
    char            model[96];
    char            endpoint[256];
    char            key_env[64];
    float           temperature;
    uint32_t        max_tokens;
    uint32_t        auto_approve;

    char            queue[AI_QUEUE_CAP][AI_PROMPT_MAX];
    uint32_t        q_head;
    uint32_t        q_count;
    pid_t           active_child_pid; /* leads its own process group */
    int             cancel_requested;

    MalphasAiStatus status;
    char            response_buf[AI_RESP_MAX];
    char            scene_ctx[AI_SCENE_CTX_MAX];

    uint32_t        next_tool_req_id;
    uint32_t        tool_req_id;
    int             tool_req_pending;
    int             tool_res_ready;
    int32_t         tool_res_ok;
    char            tool_req_json[AI_TOOL_JSON_MAX];
    char            tool_res_json[AI_TOOL_JSON_MAX];

    /* Viewport capture handshake. While cap_pending is set after cap_ready, the requesting thread reads cap_px. */
    int             cap_pending;
    int             cap_ready;
    uint32_t        cap_ticket;
    uint32_t        cap_scope_window;
    const uint8_t*  cap_px;
    uint32_t        cap_w;
    uint32_t        cap_h;
    uint32_t        cap_bgra;
};

static void ai_signal_wake(MalphasAiRuntime* rt) {
    if (!rt || rt->wake_fds[1] < 0) return;
    uint8_t b = 1u;
    ssize_t wr = write(rt->wake_fds[1], &b, 1u);
    (void)wr;
}

static void ai_kill_active_locked(MalphasAiRuntime* rt) {
    rt->cancel_requested = 1;
    if (rt->active_child_pid > 0) (void)kill(-rt->active_child_pid, SIGTERM);
}

static int ai_cancelled(MalphasAiRuntime* rt) {
    pthread_mutex_lock(&rt->mu);
    const int cancelled = rt->cancel_requested || rt->shutdown;
    pthread_mutex_unlock(&rt->mu);
    return cancelled;
}

static int64_t ai_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void ai_set_response_locked(MalphasAiRuntime* rt, const char* text, uint32_t st, uint32_t err) {
    size_t n = text ? strlen(text) : 0u;
    if (n >= AI_RESP_MAX) n = AI_RESP_MAX - 1u;
    if (n > 0u) memcpy(rt->response_buf, text, n);
    rt->response_buf[n] = '\0';
    rt->status.state = st; rt->status.text_len = (uint32_t)n;
    rt->status.error_code = err; rt->status.response_seq += 1u;
    ai_signal_wake(rt);
}

static void timespec_add_ms(struct timespec* ts, uint32_t ms) {
    clock_gettime(CLOCK_REALTIME, ts);
    ts->tv_sec += (time_t)(ms / 1000u);
    ts->tv_nsec += (long)(ms % 1000u) * 1000000L;
    if (ts->tv_nsec >= 1000000000L) { ts->tv_sec += 1; ts->tv_nsec -= 1000000000L; }
}

static int32_t run_child_capture(
    MalphasAiRuntime* rt, char* const argv[],
    const char* stdin_data, size_t stdin_len, char* out_buf, size_t out_cap
) {
    if (!out_buf || out_cap < 2u) return -1;
    out_buf[0] = '\0';
    int in_p[2] = { -1, -1 }, out_p[2] = { -1, -1 };
    if (pipe(out_p) != 0) return -1;
    (void)fcntl(out_p[0], F_SETFD, FD_CLOEXEC); (void)fcntl(out_p[1], F_SETFD, FD_CLOEXEC);
    if (stdin_data) {
        if (pipe(in_p) != 0) { close(out_p[0]); close(out_p[1]); return -1; }
        (void)fcntl(in_p[0], F_SETFD, FD_CLOEXEC); (void)fcntl(in_p[1], F_SETFD, FD_CLOEXEC);
    }
    pid_t pid = fork();
    if (pid < 0) {
        close(out_p[0]); close(out_p[1]);
        if (in_p[0] >= 0) { close(in_p[0]); close(in_p[1]); }
        return -1;
    }
    if (pid == 0) {
        (void)setpgid(0, 0);
#if defined(__linux__)
        (void)prctl(PR_SET_PDEATHSIG, SIGTERM); /* Ctrl-C in the terminal ends the editor, but not this group. */
#endif
        if (in_p[0] >= 0) { dup2(in_p[0], STDIN_FILENO); close(in_p[0]); close(in_p[1]); }
        else { int dn = open("/dev/null", O_RDONLY); if (dn >= 0) { dup2(dn, STDIN_FILENO); close(dn); } }
        dup2(out_p[1], STDOUT_FILENO); dup2(out_p[1], STDERR_FILENO);
        close(out_p[0]); close(out_p[1]);
        execvp(argv[0], argv); _exit(127);
    }
    (void)setpgid(pid, pid); /* here too, because either process may run first */
    close(out_p[1]);
    if (in_p[0] >= 0) close(in_p[0]);
    pthread_mutex_lock(&rt->mu);
    rt->active_child_pid = pid;
    pthread_mutex_unlock(&rt->mu);
    if (ai_cancelled(rt)) (void)kill(-pid, SIGTERM);
    if (in_p[1] >= 0) {
        for (size_t off = 0u; off < stdin_len; ) {
            ssize_t w = write(in_p[1], stdin_data + off, stdin_len - off);
            if (w <= 0) break;
            off += (size_t)w;
        }
        close(in_p[1]);
    }
    /* Until the output closes, which children of the provider may hold open, and the provider exits. */
    struct pollfd pfd = { out_p[0], POLLIN, 0 };
    int64_t kill_at = 0;
    for (size_t total = 0u; ; ) {
        siginfo_t exited = { 0 };
        /* WNOWAIT: once the provider is reaped, another process may take the ID of its group. */
        if (pfd.fd < 0 && (waitid(P_PID, (id_t)pid, &exited, WEXITED | WNOHANG | WNOWAIT) != 0 || exited.si_pid == pid)) break;
        if (poll(&pfd, 1, 20) > 0) {
            char tmp[1024];
            ssize_t n = read(out_p[0], tmp, sizeof(tmp));
            if (n == 0 || (n < 0 && errno != EINTR)) pfd.fd = -1;
            if (n > 0 && total + 1u < out_cap) {
                size_t cp = ((size_t)n < out_cap - 1u - total) ? (size_t)n : (out_cap - 1u - total);
                memcpy(out_buf + total, tmp, cp); total += cp; out_buf[total] = '\0';
            }
        }
        if (!ai_cancelled(rt)) continue;
        if (kill_at == 0) kill_at = ai_now_ms() + AI_KILL_MS;
        if (ai_now_ms() >= kill_at) break;
    }
    close(out_p[0]);
    pthread_mutex_lock(&rt->mu); rt->active_child_pid = 0; pthread_mutex_unlock(&rt->mu);
    if (ai_cancelled(rt)) (void)kill(-pid, SIGKILL);
    int wst = 0;
    while (waitpid(pid, &wst, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(wst) ? (int32_t)WEXITSTATUS(wst) : -2;
}

/* XDG_RUNTIME_DIR, or a directory under /tmp that only this user can enter. */
static int ai_capture_dir(char* out, size_t cap) {
    const char* xdg = getenv("XDG_RUNTIME_DIR");
    if (xdg && xdg[0]) { snprintf(out, cap, "%s", xdg); return 1; }
    snprintf(out, cap, "/tmp/malphas-%u", (unsigned)getuid());
    if (mkdir(out, 0700) != 0 && errno != EEXIST) return 0;
    struct stat st;
    return lstat(out, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == getuid() && (st.st_mode & 0077) == 0;
}

/* Creates the capture file, which keeps its name from other editors and from files a crashed one left behind.
   The name is all digits because clients accept only malphas-vp-<digits>.ppm; the fixed width separates PID and ticket. */
static int ai_capture_reserve_locked(MalphasAiRuntime* rt, const char* dir, char* path, size_t cap) {
    for (;;) {
        snprintf(path, cap, "%s/malphas-vp-%u%010u.ppm", dir, (unsigned)getpid(), ++rt->cap_ticket);
        int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        if (fd >= 0) { close(fd); return 1; }
        if (errno != EEXIST) return 0;
    }
}

/* Agents never read or write .env files, nor write CI workflows or agent settings. Checked on the resolved path. */
static int ai_path_is_protected(const char* workspace_root, const char* req_json, int writing) {
    char rel[256], abs_p[1024], root[PATH_MAX];
    if (!pal_ai_json_find_str(req_json, "path", rel, (uint32_t)sizeof(rel)) ||
        !pal_ai_resolve_workspace_path(workspace_root, rel, abs_p, (uint32_t)sizeof(abs_p)) ||
        !realpath(workspace_root, root)) return 0; /* the tool rejects these itself */
    for (const char* seg = abs_p + strlen(root); *seg; ) {
        seg += strspn(seg, "/");
        const size_t n = strcspn(seg, "/");
        static const char* const names[] = { ".github", ".claude", ".mcp.json" };
        for (size_t i = 0u; writing && i < sizeof(names) / sizeof(names[0]); ++i) {
            if (n == strlen(names[i]) && strncasecmp(seg, names[i], n) == 0) return 1;
        }
        if (n >= 4u && strncasecmp(seg, ".env", 4u) == 0) return 1;
        seg += n;
    }
    return 0;
}

static int32_t dispatch_capture_viewport(
    MalphasAiRuntime* rt, const char* req_json, char* out_res_json, size_t out_cap
) {
    char scope[24];
    uint32_t scope_win = (pal_ai_json_find_str(req_json, "scope", scope, (uint32_t)sizeof(scope)) && strcmp(scope, "window") == 0) ? 1u : 0u;
    uint32_t max_w = 640u;
    (void)pal_ai_json_find_u32(req_json, "max_w", &max_w);
    if (max_w < 64u) max_w = 64u;
    if (max_w > 1920u) max_w = 1920u;

    pthread_mutex_lock(&rt->mu);
    while (rt->cap_pending && !rt->shutdown) {
        struct timespec ts; timespec_add_ms(&ts, 50u);
        (void)pthread_cond_timedwait(&rt->tool_cv, &rt->mu, &ts);
    }
    if (rt->shutdown) { pthread_mutex_unlock(&rt->mu); snprintf(out_res_json, out_cap, "{\"ok\":false,\"error\":\"shutdown\"}"); return -1; }
    char dir[152], path[192];
    if (!ai_capture_dir(dir, sizeof(dir))) {
        pthread_mutex_unlock(&rt->mu);
        snprintf(out_res_json, out_cap, "{\"ok\":false,\"error\":\"no_private_capture_dir\"}");
        return -1;
    }
    if (!ai_capture_reserve_locked(rt, dir, path, sizeof(path))) {
        pthread_mutex_unlock(&rt->mu);
        snprintf(out_res_json, out_cap, "{\"ok\":false,\"error\":\"capture_file_create_failed\"}");
        return -1;
    }
    rt->cap_scope_window = scope_win;
    rt->cap_ready = 0; rt->cap_pending = 1;
    ai_signal_wake(rt);

    /* The readback spans three frames, which take seconds on a software rasterizer. Clients give up after 6 s. */
    struct timespec dl; timespec_add_ms(&dl, 5000u);
    while (!rt->cap_ready && !rt->shutdown) {
        if (pthread_cond_timedwait(&rt->tool_cv, &rt->mu, &dl) == ETIMEDOUT) break;
    }
    const uint8_t* px = rt->cap_ready ? rt->cap_px : NULL;
    const char* err = rt->cap_ready ? "swapchain_capture_failed" : "capture_timeout";
    const uint32_t src_w = rt->cap_w, src_h = rt->cap_h, bgra = rt->cap_bgra;
    pthread_mutex_unlock(&rt->mu);

    uint32_t w = 0u, h = 0u;
    if (px) err = pal_ai_write_reduced_ppm(path, px, src_w, src_h, bgra, max_w, &w, &h) ? NULL : "capture_write_failed";

    pthread_mutex_lock(&rt->mu);
    rt->cap_pending = 0;
    pthread_cond_broadcast(&rt->tool_cv);
    pthread_mutex_unlock(&rt->mu);
    if (err) {
        (void)unlink(path);
        snprintf(out_res_json, out_cap, "{\"ok\":false,\"tool\":\"capture_viewport\",\"error\":\"%s\"}", err);
        return -1;
    }
    char hdr[160];
    snprintf(hdr, sizeof(hdr), "{\"ok\":true,\"tool\":\"capture_viewport\",\"w\":%u,\"h\":%u,\"format\":\"ppm\",\"path\":\"", w, h);
    uint32_t pos = pal_ai_json_append_str(out_res_json, (uint32_t)out_cap, 0u, hdr);
    pos = pal_ai_json_append_escaped(out_res_json, (uint32_t)out_cap, pos, path, (uint32_t)strlen(path));
    (void)pal_ai_json_append_str(out_res_json, (uint32_t)out_cap, pos, "\"}");
    return 0;
}

static int32_t dispatch_editor_tool(
    MalphasAiRuntime* rt, const char* req_json, char* out_res_json, size_t out_cap, uint32_t timeout_ms
) {
    char tname[48] = "";
    (void)pal_ai_json_find_str(req_json, "tool", tname, (uint32_t)sizeof(tname));
    if (strcmp(tname, "capture_viewport") == 0) {
        return dispatch_capture_viewport(rt, req_json, out_res_json, out_cap);
    }
    const int writing = strcmp(tname, "write_file") == 0;
    if ((writing || strcmp(tname, "read_file") == 0) && ai_path_is_protected(rt->workspace_root, req_json, writing)) {
        snprintf(out_res_json, out_cap, "{\"ok\":false,\"error\":\"protected_path\"}");
        return -1;
    }
    pthread_mutex_lock(&rt->mu);
    const uint32_t locked = (rt->auto_approve == 0u) ? 1u : 0u;
    pthread_mutex_unlock(&rt->mu);
    if (pal_ai_exec_workspace_tool_ex(rt->file_ring, rt->workspace_root, req_json, locked, out_res_json, (uint32_t)out_cap)) return 0;

    pthread_mutex_lock(&rt->mu);
    while (rt->tool_req_pending && !rt->shutdown) {
        struct timespec ts; timespec_add_ms(&ts, 50u);
        (void)pthread_cond_timedwait(&rt->tool_cv, &rt->mu, &ts);
    }
    if (rt->shutdown) { pthread_mutex_unlock(&rt->mu); snprintf(out_res_json, out_cap, "{\"ok\":false,\"error\":\"shutdown\"}"); return -1; }
    const uint32_t rid = ++rt->next_tool_req_id;
    rt->tool_req_id = rid; snprintf(rt->tool_req_json, sizeof(rt->tool_req_json), "%s", req_json);
    rt->tool_req_pending = 1; rt->tool_res_ready = 0; rt->status.active_tool_count += 1u;
    ai_signal_wake(rt);

    struct timespec dl; timespec_add_ms(&dl, timeout_ms);
    int timed_out = 0;
    while (!rt->tool_res_ready && !rt->shutdown) {
        if (pthread_cond_timedwait(&rt->tool_cv, &rt->mu, &dl) == ETIMEDOUT) { timed_out = 1; break; }
    }
    int32_t rc = -1;
    if (rt->tool_res_ready && rt->tool_req_id == rid) { snprintf(out_res_json, out_cap, "%s", rt->tool_res_json); rc = rt->tool_res_ok ? 0 : -1; }
    else snprintf(out_res_json, out_cap, "{\"ok\":false,\"error\":\"%s\"}", timed_out ? "editor_tool_timeout" : "cancelled");
    rt->tool_req_pending = 0; rt->tool_res_ready = 0;
    if (rt->status.active_tool_count > 0u) rt->status.active_tool_count -= 1u;
    pthread_cond_broadcast(&rt->tool_cv);
    pthread_mutex_unlock(&rt->mu);
    return rc;
}

#include "pal_ai_http.h"

static void* ai_worker_main(void* arg) {
    MalphasAiRuntime* rt = (MalphasAiRuntime*)arg;
    for (;;) {
        pthread_mutex_lock(&rt->mu);
        while (rt->q_count == 0u && !rt->shutdown) {
            rt->status.state = (rt->status.state == MALPHAS_AI_STATE_ERROR) ? MALPHAS_AI_STATE_ERROR : MALPHAS_AI_STATE_IDLE;
            pthread_cond_wait(&rt->cv, &rt->mu);
        }
        if (rt->shutdown) { pthread_mutex_unlock(&rt->mu); break; }
        char prompt[AI_PROMPT_MAX], model[96], endpoint[256], key_env[64], sctx[AI_SCENE_CTX_MAX];
        strcpy(prompt, rt->queue[rt->q_head]);
        rt->q_head = (rt->q_head + 1u) % AI_QUEUE_CAP;
        rt->q_count -= 1u;
        rt->status.queued_count = rt->q_count;
        rt->status.state = MALPHAS_AI_STATE_THINKING;
        rt->status.error_code = 0u;
        rt->cancel_requested = 0;
        const uint32_t prov = rt->provider_id;
        strcpy(model, rt->model); strcpy(endpoint, rt->endpoint);
        strcpy(key_env, rt->key_env); strcpy(sctx, rt->scene_ctx);
        const float temp = rt->temperature;
        const uint32_t mtok = rt->max_tokens;
        ai_signal_wake(rt);
        pthread_mutex_unlock(&rt->mu);
        ai_run_http_or_cli(rt, prompt, prov, model, endpoint, key_env, temp, mtok, sctx);
    }
    return NULL;
}

static int32_t ai_submit_cb(void* ctx, const char* utf8_ptr, uint32_t byte_len, uint32_t mode) {
    MalphasAiRuntime* rt = (MalphasAiRuntime*)ctx;
    if (!rt) return -1;
    if (mode == MALPHAS_AI_SUBMIT_HOST_OP) {
        if (!utf8_ptr || byte_len == 0u) return -1;
        char req[512], res[1024];
        size_t n = (byte_len < sizeof(req) - 1u) ? (size_t)byte_len : (sizeof(req) - 1u);
        memcpy(req, utf8_ptr, n); req[n] = '\0';
        char tname[48];
        uint32_t host_locked = 1u;
        if (pal_ai_json_find_str(req, "tool", tname, (uint32_t)sizeof(tname)) &&
            (strcmp(tname, "file_rollback") == 0 || strcmp(tname, "approve_write") == 0 || strcmp(tname, "reject_write") == 0)) {
            host_locked = 0u;
        }
        if (pal_ai_exec_workspace_tool_ex(rt->file_ring, rt->workspace_root, req, host_locked, res, (uint32_t)sizeof(res))) {
            pthread_mutex_lock(&rt->mu);
            ai_set_response_locked(rt, res, MALPHAS_AI_STATE_IDLE, 0u);
            pthread_mutex_unlock(&rt->mu);
            return 0;
        }
        return -1;
    }

    pthread_mutex_lock(&rt->mu);
    if (mode == MALPHAS_AI_SUBMIT_CANCEL || mode == MALPHAS_AI_SUBMIT_CLEAR) {
        ai_kill_active_locked(rt);
        if (mode == MALPHAS_AI_SUBMIT_CLEAR) {
            rt->q_head = 0u; rt->q_count = 0u; rt->status.queued_count = 0u;
            rt->response_buf[0] = '\0'; rt->status.text_len = 0u;
        }
        rt->status.state = MALPHAS_AI_STATE_IDLE;
        ai_signal_wake(rt);
        pthread_mutex_unlock(&rt->mu);
        return 0;
    }
    if (!utf8_ptr || byte_len == 0u) { pthread_mutex_unlock(&rt->mu); return -1; }
    size_t n = (byte_len < AI_PROMPT_MAX - 1u) ? (size_t)byte_len : (AI_PROMPT_MAX - 1u);
    if (mode == MALPHAS_AI_SUBMIT_STEER) {
        ai_kill_active_locked(rt);
        rt->q_head = (rt->q_head + AI_QUEUE_CAP - 1u) % AI_QUEUE_CAP;
        memcpy(rt->queue[rt->q_head], utf8_ptr, n);
        rt->queue[rt->q_head][n] = '\0';
        if (rt->q_count < AI_QUEUE_CAP) rt->q_count += 1u;
    } else {
        if (rt->q_count >= AI_QUEUE_CAP) { pthread_mutex_unlock(&rt->mu); return -2; }
        const uint32_t tail = (rt->q_head + rt->q_count) % AI_QUEUE_CAP;
        memcpy(rt->queue[tail], utf8_ptr, n);
        rt->queue[tail][n] = '\0';
        rt->q_count += 1u;
    }
    rt->status.queued_count = rt->q_count;
    pthread_cond_signal(&rt->cv);
    ai_signal_wake(rt);
    pthread_mutex_unlock(&rt->mu);
    return 0;
}

static int32_t ai_config_cb(void* ctx, const char* cfg_json_ptr, uint32_t byte_len, uint32_t flags) {
    (void)flags;
    MalphasAiRuntime* rt = (MalphasAiRuntime*)ctx;
    if (!rt || !cfg_json_ptr || byte_len == 0u) return -1;
    char cfg[1024], tmp[256];
    size_t n = (byte_len < sizeof(cfg) - 1u) ? (size_t)byte_len : (sizeof(cfg) - 1u);
    memcpy(cfg, cfg_json_ptr, n); cfg[n] = '\0';
    pthread_mutex_lock(&rt->mu);
    (void)pal_ai_json_find_u32(cfg, "provider_id", &rt->provider_id);
    rt->status.provider_id = rt->provider_id;
    if (pal_ai_json_find_str(cfg, "model", tmp, (uint32_t)sizeof(tmp)) && tmp[0]) snprintf(rt->model, sizeof(rt->model), "%s", tmp);
    if (pal_ai_json_find_str(cfg, "endpoint", tmp, (uint32_t)sizeof(tmp)) && tmp[0]) snprintf(rt->endpoint, sizeof(rt->endpoint), "%s", tmp);
    if (pal_ai_json_find_str(cfg, "key_env", tmp, (uint32_t)sizeof(tmp))) snprintf(rt->key_env, sizeof(rt->key_env), "%s", tmp);
    (void)pal_ai_json_find_f32(cfg, "temperature", &rt->temperature);
    (void)pal_ai_json_find_u32(cfg, "max_tokens", &rt->max_tokens);
    (void)pal_ai_json_find_u32(cfg, "auto_approve", &rt->auto_approve);
    pthread_mutex_unlock(&rt->mu);
    return 0;
}

static int32_t ai_poll_state_cb(void* ctx, void* out_status, char* out_text_buf, uint32_t text_cap) {
    MalphasAiRuntime* rt = (MalphasAiRuntime*)ctx;
    if (!rt) return -1;
    pthread_mutex_lock(&rt->mu);
    if (out_status) memcpy(out_status, &rt->status, sizeof(MalphasAiStatus));
    if (out_text_buf && text_cap > 0u) {
        size_t n = strlen(rt->response_buf);
        if (n >= (size_t)text_cap) n = (size_t)text_cap - 1u;
        memcpy(out_text_buf, rt->response_buf, n);
        out_text_buf[n] = '\0';
    }
    const int32_t active = (rt->status.state == MALPHAS_AI_STATE_THINKING ||
                            rt->status.state == MALPHAS_AI_STATE_STREAMING ||
                            rt->tool_req_pending || rt->cap_pending) ? 1 : 0;
    pthread_mutex_unlock(&rt->mu);
    return active;
}

static int32_t ai_poll_tool_cb(void* ctx, uint32_t* out_req_id, char* out_json_buf, uint32_t json_cap) {
    MalphasAiRuntime* rt = (MalphasAiRuntime*)ctx;
    if (!rt || !out_req_id || !out_json_buf || json_cap < 4u) return 0;
    pthread_mutex_lock(&rt->mu);
    if (!rt->tool_req_pending || rt->tool_res_ready) { pthread_mutex_unlock(&rt->mu); return 0; }
    *out_req_id = rt->tool_req_id;
    size_t n = strlen(rt->tool_req_json);
    if (n >= (size_t)json_cap) n = (size_t)json_cap - 1u;
    memcpy(out_json_buf, rt->tool_req_json, n); out_json_buf[n] = '\0';
    pthread_mutex_unlock(&rt->mu);
    return 1;
}

static int32_t ai_tool_result_cb(void* ctx, uint32_t req_id, int32_t ok_code, const char* res_json_ptr) {
    MalphasAiRuntime* rt = (MalphasAiRuntime*)ctx;
    if (!rt) return -1;
    pthread_mutex_lock(&rt->mu);
    if (rt->tool_req_pending && rt->tool_req_id == req_id) {
        rt->tool_res_ok = ok_code;
        snprintf(rt->tool_res_json, sizeof(rt->tool_res_json), "%s", res_json_ptr ? res_json_ptr : "{\"ok\":true}");
        rt->tool_res_ready = 1;
        pthread_cond_broadcast(&rt->tool_cv);
    }
    pthread_mutex_unlock(&rt->mu);
    return 0;
}

static int32_t ai_publish_ctx_cb(void* ctx, const char* scene_json_ptr, uint32_t byte_len, uint32_t flags) {
    (void)flags;
    MalphasAiRuntime* rt = (MalphasAiRuntime*)ctx;
    if (!rt || !scene_json_ptr) return -1;
    pthread_mutex_lock(&rt->mu);
    size_t n = (byte_len < AI_SCENE_CTX_MAX - 1u) ? (size_t)byte_len : (AI_SCENE_CTX_MAX - 1u);
    memcpy(rt->scene_ctx, scene_json_ptr, n); rt->scene_ctx[n] = '\0';
    pthread_mutex_unlock(&rt->mu);
    return 0;
}

static int ai_stopping(MalphasAiRuntime* rt) {
    pthread_mutex_lock(&rt->mu);
    const int stop = rt->shutdown;
    pthread_mutex_unlock(&rt->mu);
    return stop;
}

/* One request per client, complete at a newline or EOF within a total deadline. */
static size_t ai_ipc_read_request(MalphasAiRuntime* rt, int cfd, char* req, size_t cap) {
    struct pollfd pfd = { cfd, POLLIN, 0 };
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    size_t len = 0u;
    while (len + 1u < cap && !ai_stopping(rt)) {
        clock_gettime(CLOCK_MONOTONIC, &now);
        if ((now.tv_sec - start.tv_sec) * 1000 + (now.tv_nsec - start.tv_nsec) / 1000000 >= AI_IPC_READ_MS) break;
        if (poll(&pfd, 1, 50) <= 0) continue;
        ssize_t n = read(cfd, req + len, cap - 1u - len);
        if (n < 0) break;
        len += (size_t)n; req[len] = '\0';
        if (n == 0 || memchr(req, '\n', len) != NULL) return len;
    }
    if (len + 1u >= cap) { /* a truncated request can lose keys: refuse it */
        static const char big[] = "{\"ok\":false,\"error\":\"request_too_large\"}\n";
        ssize_t wr = send(cfd, big, sizeof(big) - 1u, MSG_NOSIGNAL);
        (void)wr;
    }
    return 0u;
}

static void ai_ipc_handle_client(MalphasAiRuntime* rt, int cfd) {
    char req[AI_TOOL_JSON_MAX], reply[AI_TOOL_JSON_MAX], action[32], capture[192] = "";
    if (ai_ipc_read_request(rt, cfd, req, sizeof(req)) == 0u) return;

    /* A request that names a tool is a tool call; `action` is then one of its arguments. */
    if (!pal_ai_json_has_top_key(req, "tool") &&
        pal_ai_json_find_str(req, "action", action, (uint32_t)sizeof(action))) {
        if (strcmp(action, "status") == 0) {
            MalphasAiStatus st;
            (void)ai_poll_state_cb(rt, &st, NULL, 0u);
            pthread_mutex_lock(&rt->mu);
            const uint32_t locked = (rt->auto_approve == 0u) ? 1u : 0u;
            pthread_mutex_unlock(&rt->mu);
            snprintf(reply, sizeof(reply),
                     "{\"ok\":true,\"state\":%u,\"queued\":%u,\"tokens\":%u,\"provider_id\":%u,\"writes_locked\":%u,\"ipc\":\"%s\"}\n",
                     st.state, st.queued_count, st.total_tokens, st.provider_id, locked, rt->ipc_path);
        } else if (strcmp(action, "prompt") == 0) {
            char text[AI_PROMPT_MAX], mode_s[16];
            if (pal_ai_json_find_str(req, "text", text, (uint32_t)sizeof(text)) && text[0]) {
                uint32_t m = (pal_ai_json_find_str(req, "mode", mode_s, (uint32_t)sizeof(mode_s)) && strcmp(mode_s, "steer") == 0)
                    ? MALPHAS_AI_SUBMIT_STEER : MALPHAS_AI_SUBMIT_QUEUE;
                snprintf(reply, sizeof(reply), "{\"ok\":%s,\"queued\":true}\n",
                         ai_submit_cb(rt, text, (uint32_t)strlen(text), m) == 0 ? "true" : "false");
            } else {
                snprintf(reply, sizeof(reply), "{\"ok\":false,\"error\":\"missing_text\"}\n");
            }
        } else {
            snprintf(reply, sizeof(reply), "{\"ok\":false,\"error\":\"unknown_action\"}\n");
        }
    } else {
        char res[AI_TOOL_JSON_MAX - 2u];
        const int32_t rc = dispatch_editor_tool(rt, req, res, sizeof(res), 3000u);
        if (rc == 0 && pal_ai_json_find_str(req, "tool", action, (uint32_t)sizeof(action)) &&
            strcmp(action, "capture_viewport") == 0) {
            (void)pal_ai_json_find_str(res, "path", capture, (uint32_t)sizeof(capture));
        }
        snprintf(reply, sizeof(reply), "%s\n", res);
    }
    /* The client deletes a capture it receives. If it hung up, nobody else will. */
    if (send(cfd, reply, strlen(reply), MSG_NOSIGNAL) < 0 && capture[0]) (void)unlink(capture);
}

static void* ai_ipc_main(void* arg) {
    MalphasAiRuntime* rt = (MalphasAiRuntime*)arg;
    for (;;) {
        pthread_mutex_lock(&rt->mu);
        const int stop = rt->shutdown;
        pthread_mutex_unlock(&rt->mu);
        if (stop) break;
        struct pollfd pfd = { rt->ipc_listen_fd, POLLIN, 0 };
        if (poll(&pfd, 1, 150) <= 0) continue;
        int cfd = accept(rt->ipc_listen_fd, NULL, NULL);
        if (cfd < 0) continue;
        (void)fcntl(cfd, F_SETFD, FD_CLOEXEC);
        pthread_mutex_lock(&rt->mu); rt->status.ipc_clients += 1u; pthread_mutex_unlock(&rt->mu);
        ai_ipc_handle_client(rt, cfd);
        close(cfd);
        pthread_mutex_lock(&rt->mu); if (rt->status.ipc_clients > 0u) rt->status.ipc_clients -= 1u; pthread_mutex_unlock(&rt->mu);
    }
    return NULL;
}

uint32_t pal_ai_poll_capture_req(MalphasAiRuntime* rt, uint32_t* out_scope_window) {
    if (!rt) return 0u;
    pthread_mutex_lock(&rt->mu);
    const uint32_t ticket = (rt->cap_pending && !rt->cap_ready) ? rt->cap_ticket : 0u;
    *out_scope_window = rt->cap_scope_window;
    pthread_mutex_unlock(&rt->mu);
    return ticket;
}

void pal_ai_complete_capture(
    MalphasAiRuntime* rt, uint32_t ticket, const uint8_t* px, uint32_t w, uint32_t h, uint32_t bgra
) {
    if (!rt) return;
    pthread_mutex_lock(&rt->mu);
    if (rt->cap_pending && !rt->cap_ready && rt->cap_ticket == ticket) {
        rt->cap_px = px; rt->cap_w = w; rt->cap_h = h; rt->cap_bgra = bgra;
        rt->cap_ready = 1;
        pthread_cond_broadcast(&rt->tool_cv);
    }
    pthread_mutex_unlock(&rt->mu);
}

/* Free when nothing is there, or a socket left behind by a process that no longer listens. */
static int ai_ipc_claim_path(const struct sockaddr_un* addr) {
    struct stat st;
    if (lstat(addr->sun_path, &st) != 0) return errno == ENOENT;
    if (!S_ISSOCK(st.st_mode)) return 0;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return 0;
    (void)fcntl(fd, F_SETFL, O_NONBLOCK);
    const int stale = connect(fd, (const struct sockaddr*)addr, sizeof(*addr)) != 0 && errno == ECONNREFUSED;
    close(fd);
    return stale && unlink(addr->sun_path) == 0;
}

MalphasAiRuntime* pal_ai_create(const char* workspace_root, const char* ipc_path) {
    MalphasAiRuntime* rt = (MalphasAiRuntime*)calloc(1u, sizeof(MalphasAiRuntime));
    if (!rt) return NULL;
    pthread_mutex_init(&rt->mu, NULL);
    pthread_cond_init(&rt->cv, NULL);
    pthread_cond_init(&rt->tool_cv, NULL);
    rt->wake_fds[0] = -1; rt->wake_fds[1] = -1; rt->ipc_listen_fd = -1;
    rt->file_ring = pal_ai_file_ring_create();

    if (workspace_root && workspace_root[0]) snprintf(rt->workspace_root, sizeof(rt->workspace_root), "%s", workspace_root);
    else if (!getcwd(rt->workspace_root, sizeof(rt->workspace_root))) strcpy(rt->workspace_root, ".");
    const char* env_ipc = getenv("MALPHAS_AI_IPC");
    const char* xdg_dir = getenv("XDG_RUNTIME_DIR");
    if (ipc_path && ipc_path[0]) snprintf(rt->ipc_path, sizeof(rt->ipc_path), "%s", ipc_path);
    else if (env_ipc && env_ipc[0]) snprintf(rt->ipc_path, sizeof(rt->ipc_path), "%s", env_ipc);
    else if (xdg_dir && xdg_dir[0]) snprintf(rt->ipc_path, sizeof(rt->ipc_path), "%s/malphas-ai.sock", xdg_dir);
    else snprintf(rt->ipc_path, sizeof(rt->ipc_path), "/tmp/malphas-ai-%u.sock", (unsigned)getuid());

    rt->provider_id = MALPHAS_AI_PROV_OPENROUTER;
    strcpy(rt->model, "anthropic/claude-sonnet-4");
    strcpy(rt->endpoint, "https://openrouter.ai/api/v1/chat/completions");
    strcpy(rt->key_env, "OPENROUTER_API_KEY");
    rt->temperature = 0.2f; rt->max_tokens = 2048u; rt->auto_approve = 0u;

    if (pipe(rt->wake_fds) == 0) {
        (void)fcntl(rt->wake_fds[0], F_SETFL, O_NONBLOCK); (void)fcntl(rt->wake_fds[1], F_SETFL, O_NONBLOCK);
        (void)fcntl(rt->wake_fds[0], F_SETFD, FD_CLOEXEC); (void)fcntl(rt->wake_fds[1], F_SETFD, FD_CLOEXEC);
    }
    if (pthread_create(&rt->worker_tid, NULL, ai_worker_main, rt) == 0) rt->worker_started = 1;

    int sfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sfd >= 0) {
        (void)fcntl(sfd, F_SETFD, FD_CLOEXEC);
        struct sockaddr_un addr;
        memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", rt->ipc_path);
        const int claimed = strlen(rt->ipc_path) < sizeof(addr.sun_path) && ai_ipc_claim_path(&addr);
        mode_t prev_um = umask(0077);
        int brc = claimed ? bind(sfd, (struct sockaddr*)&addr, sizeof(addr)) : -1;
        (void)umask(prev_um);
        if (brc == 0 && listen(sfd, 8) == 0) {
            (void)chmod(rt->ipc_path, 0600);
            rt->ipc_listen_fd = sfd;
            if (pthread_create(&rt->ipc_tid, NULL, ai_ipc_main, rt) == 0) rt->ipc_started = 1;
        } else {
            fprintf(stderr, "warning: assistant IPC disabled, %s is in use or unusable\n", rt->ipc_path);
            close(sfd);
        }
    }
    return rt;
}

void pal_ai_fill_bridge(MalphasAiRuntime* rt, MalphasAiBridgeTable* out_bridge) {
    if (!out_bridge) return;
    memset(out_bridge, 0, sizeof(*out_bridge));
    if (!rt) return;
    out_bridge->ctx = rt; out_bridge->submit_prompt = ai_submit_cb;
    out_bridge->configure = ai_config_cb; out_bridge->poll_state = ai_poll_state_cb;
    out_bridge->poll_tool_req = ai_poll_tool_cb; out_bridge->submit_tool_result = ai_tool_result_cb;
    out_bridge->publish_scene_ctx = ai_publish_ctx_cb;
}

int32_t pal_ai_wake_fd(const MalphasAiRuntime* rt) { return rt ? (int32_t)rt->wake_fds[0] : -1; }

void pal_ai_drain_wake(MalphasAiRuntime* rt) {
    if (!rt || rt->wake_fds[0] < 0) return;
    char tmp[64];
    while (read(rt->wake_fds[0], tmp, sizeof(tmp)) > 0) {}
}

void pal_ai_destroy(MalphasAiRuntime* rt) {
    if (!rt) return;
    pthread_mutex_lock(&rt->mu);
    rt->shutdown = 1; ai_kill_active_locked(rt);
    pthread_cond_broadcast(&rt->cv); pthread_cond_broadcast(&rt->tool_cv);
    pthread_mutex_unlock(&rt->mu);
    if (rt->worker_started) pthread_join(rt->worker_tid, NULL);
    if (rt->ipc_started) pthread_join(rt->ipc_tid, NULL);
    if (rt->ipc_listen_fd >= 0) { close(rt->ipc_listen_fd); (void)unlink(rt->ipc_path); }
    if (rt->wake_fds[0] >= 0) close(rt->wake_fds[0]);
    if (rt->wake_fds[1] >= 0) close(rt->wake_fds[1]);
    pal_ai_file_ring_destroy(rt->file_ring);
    pthread_cond_destroy(&rt->tool_cv); pthread_cond_destroy(&rt->cv); pthread_mutex_destroy(&rt->mu);
    free(rt);
}

#else /* _WIN32 portable stub */

struct MalphasAiRuntime { MalphasAiStatus status; char response_buf[256]; };

static int32_t win_ai_submit(void* ctx, const char* u, uint32_t l, uint32_t m) {
    (void)u; (void)l;
    MalphasAiRuntime* rt = (MalphasAiRuntime*)ctx;
    if (!rt) return -1;
    if (m == MALPHAS_AI_SUBMIT_CANCEL || m == MALPHAS_AI_SUBMIT_CLEAR) {
        rt->status.state = MALPHAS_AI_STATE_IDLE; rt->status.queued_count = 0u; return 0;
    }
    snprintf(rt->response_buf, sizeof(rt->response_buf), "Win32 AI bridge ready.");
    rt->status.text_len = (uint32_t)strlen(rt->response_buf); rt->status.response_seq += 1u; return 0;
}
static int32_t win_ai_cfg(void* c, const char* s, uint32_t l, uint32_t f) { (void)c; (void)s; (void)l; (void)f; return 0; }
static int32_t win_ai_poll(void* ctx, void* st, char* txt, uint32_t cap) {
    MalphasAiRuntime* rt = (MalphasAiRuntime*)ctx;
    if (!rt) return 0;
    if (st) memcpy(st, &rt->status, sizeof(MalphasAiStatus));
    if (txt && cap > 0u) snprintf(txt, (size_t)cap, "%s", rt->response_buf);
    return 0;
}
static int32_t win_ai_ptool(void* c, uint32_t* r, char* b, uint32_t n) { (void)c; (void)r; (void)b; (void)n; return 0; }
static int32_t win_ai_tres(void* c, uint32_t r, int32_t o, const char* s) { (void)c; (void)r; (void)o; (void)s; return 0; }
static int32_t win_ai_pctx(void* c, const char* j, uint32_t l, uint32_t f) { (void)c; (void)j; (void)l; (void)f; return 0; }

uint32_t pal_ai_poll_capture_req(MalphasAiRuntime* r, uint32_t* s) { (void)r; (void)s; return 0u; }
void pal_ai_complete_capture(MalphasAiRuntime* r, uint32_t t, const uint8_t* p, uint32_t w, uint32_t h, uint32_t b) { (void)r; (void)t; (void)p; (void)w; (void)h; (void)b; }
MalphasAiRuntime* pal_ai_create(const char* w, const char* p) { (void)w; (void)p; return (MalphasAiRuntime*)calloc(1u, sizeof(MalphasAiRuntime)); }
void pal_ai_fill_bridge(MalphasAiRuntime* rt, MalphasAiBridgeTable* b) {
    if (!b) return;
    memset(b, 0, sizeof(*b));
    if (!rt) return;
    b->ctx = rt; b->submit_prompt = win_ai_submit; b->configure = win_ai_cfg;
    b->poll_state = win_ai_poll; b->poll_tool_req = win_ai_ptool;
    b->submit_tool_result = win_ai_tres; b->publish_scene_ctx = win_ai_pctx;
}
int32_t pal_ai_wake_fd(const MalphasAiRuntime* rt) { (void)rt; return -1; }
void pal_ai_drain_wake(MalphasAiRuntime* rt) { (void)rt; }
void pal_ai_destroy(MalphasAiRuntime* rt) { free(rt); }

#endif
