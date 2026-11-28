#define _POSIX_C_SOURCE 200809L
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif

#include "discord_net.h"

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach/mach.h>
#endif

#include <curl/curl.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/ssl.h>
#include <zlib.h>

#define DN_MAX_DEFLATE 4
#define DN_CONNECT_MS 10000
#define DN_WRITE_MS 5000
#define DN_TLS_CHUNK (16 * 1024)
#define DN_ZLIB_CHUNK (64 * 1024)
#define DN_MAX_PENDING (64 * 1024 * 1024)
#define DN_MAX_INFLATE_BYTES (64 * 1024 * 1024)
#define DN_MAX_HTTP_BODY (32 * 1024 * 1024)
#define DN_MAX_HTTP_HEADERS (256 * 1024)

#define DN_SLOT_BITS 8
#define DN_SLOT_MASK ((1 << DN_SLOT_BITS) - 1)
#define DN_MAX_GENERATION (INT32_MAX >> DN_SLOT_BITS)

_Static_assert(DN_MAX_CONNS <= DN_SLOT_MASK + 1 && DN_MAX_INFLATE <= DN_SLOT_MASK + 1 &&
               DN_MAX_WAKEUPS <= DN_SLOT_MASK + 1, "handle slot must fit in 8 bits");

static int32_t dn_make_handle(int32_t slot, uint32_t generation)
{
    return (int32_t)((generation << DN_SLOT_BITS) | (uint32_t)slot);
}

static bool dn_handle_matches(int32_t handle, uint32_t generation)
{
    return handle > 0 && (uint32_t)handle >> DN_SLOT_BITS == generation;
}

static bool dn_valid_bytes(sl_u8 slice)
{
    return slice.len >= 0 && (uint64_t)slice.len <= SIZE_MAX &&
           (slice.len == 0 || slice.data != NULL);
}

static int dn_nonblocking_cloexec(int fd)
{
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0)
        return -1;

    flags = fcntl(fd, F_GETFD);
    if (flags < 0 || fcntl(fd, F_SETFD, flags | FD_CLOEXEC) < 0)
        return -1;
    return 0;
}

static int64_t dn_monotonic_ms(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0)
        return -1;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static int64_t dn_deadline(int timeout_ms)
{
    int64_t now = dn_monotonic_ms();
    return now < 0 ? -1 : now + timeout_ms;
}

static int dn_remaining_ms(int64_t deadline)
{
    int64_t now = dn_monotonic_ms();
    if (now < 0)
        return -1;
    return now >= deadline ? 0 : (int)(deadline - now);
}

static int dn_poll_fds(struct pollfd *fds, nfds_t count, int timeout_ms)
{
    int64_t deadline = timeout_ms > 0 ? dn_deadline(timeout_ms) : 0;
    if (deadline < 0)
        return -1;

    for (;;) {
        int ready = poll(fds, count, timeout_ms);
        if (ready >= 0 || errno != EINTR)
            return ready;
        if (timeout_ms > 0) {
            timeout_ms = dn_remaining_ms(deadline);
            if (timeout_ms <= 0)
                return timeout_ms;
        }
    }
}

static int dn_wait_fd(int fd, short events, int64_t deadline)
{
    int remaining = dn_remaining_ms(deadline);
    if (remaining <= 0)
        return remaining;

    struct pollfd pfd = { .fd = fd, .events = events };
    return dn_poll_fds(&pfd, 1, remaining);
}

static int dn_dup_poll_fd(int fd)
{
    int duplicate;
    do {
        duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    } while (duplicate < 0 && errno == EINTR);
    return duplicate;
}

/* ---- TLS stream -------------------------------------------------------- */

typedef struct {
    pthread_mutex_t io_mutex;
    SSL *ssl;
    int fd;
    uint32_t generation;
    uint8_t *pending;
    int32_t pending_len;
    bool read_ended;
    bool read_wants_write;
    bool broken;
} dn_tls_slot;

static dn_tls_slot dn_conns[DN_MAX_CONNS];
static pthread_mutex_t dn_conns_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t dn_tls_once = PTHREAD_ONCE_INIT;
static SSL_CTX *dn_tls_ctx;

static void dn_tls_init_once(void)
{
#ifdef __linux__
    if (signal(SIGPIPE, SIG_IGN) == SIG_ERR)
        return;
#endif

    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (ctx == NULL)
        return;
    if (SSL_CTX_set_default_verify_paths(ctx) != 1) {
        SSL_CTX_free(ctx);
        return;
    }
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    /* Discord serves TLS 1.2+; refuse downgrades to anything older. */
    if (SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) != 1) {
        SSL_CTX_free(ctx);
        return;
    }

    for (int i = 0; i < DN_MAX_CONNS; ++i) {
        if (pthread_mutex_init(&dn_conns[i].io_mutex, NULL) != 0) {
            for (int j = 0; j < i; ++j)
                pthread_mutex_destroy(&dn_conns[j].io_mutex);
            SSL_CTX_free(ctx);
            return;
        }
    }
    dn_tls_ctx = ctx;
}

/* A slot lock keeps its SSL object alive and serializes operations on it.
   The pool lock protects slot publication and lookup. */
static dn_tls_slot *dn_tls_lock_slot(int32_t handle)
{
    int32_t index = handle & DN_SLOT_MASK;
    if (handle <= 0 || index >= DN_MAX_CONNS)
        return NULL;
    pthread_once(&dn_tls_once, dn_tls_init_once);
    if (dn_tls_ctx == NULL)
        return NULL;

    dn_tls_slot *slot = &dn_conns[index];
    pthread_mutex_lock(&slot->io_mutex);
    pthread_mutex_lock(&dn_conns_mutex);
    bool in_use = slot->ssl != NULL && dn_handle_matches(handle, slot->generation);
    pthread_mutex_unlock(&dn_conns_mutex);
    if (!in_use) {
        pthread_mutex_unlock(&slot->io_mutex);
        return NULL;
    }
    return slot;
}

static int dn_tcp_connect(const struct addrinfo *addresses)
{
    int result = DN_ERR_CONNECT;
    for (const struct addrinfo *addr = addresses; addr != NULL; addr = addr->ai_next) {
        int fd = socket(addr->ai_family, addr->ai_socktype, addr->ai_protocol);
        if (fd < 0)
            continue;

        int enabled = 1;
        if (dn_nonblocking_cloexec(fd) < 0 ||
#ifdef __APPLE__
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) < 0 ||
#endif
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &enabled, sizeof(enabled)) < 0) {
            close(fd);
            continue;
        }

        int connected = connect(fd, addr->ai_addr, addr->ai_addrlen);
        if (connected < 0 && (errno == EINPROGRESS || errno == EINTR)) {
            int64_t deadline = dn_deadline(DN_CONNECT_MS);
            int ready = deadline < 0 ? -1 : dn_wait_fd(fd, POLLOUT, deadline);
            if (ready == 0)
                result = DN_ERR_TIMEOUT;
            if (ready > 0) {
                int socket_error;
                socklen_t len = sizeof(socket_error);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &socket_error, &len) == 0 &&
                    socket_error == 0)
                    connected = 0;
            }
        }
        if (connected == 0)
            return fd;
        close(fd);
    }
    return result;
}

static short dn_ssl_wait_events(int ssl_error)
{
    if (ssl_error == SSL_ERROR_WANT_READ)
        return POLLIN;
    if (ssl_error == SSL_ERROR_WANT_WRITE)
        return POLLOUT;
    return 0;
}

static int dn_tls_handshake(SSL *ssl, int fd)
{
    int64_t deadline = dn_deadline(DN_CONNECT_MS);
    if (deadline < 0)
        return DN_ERR_IO;

    for (;;) {
        ERR_clear_error();
        errno = 0;
        int result = SSL_connect(ssl);
        if (result == 1)
            return SSL_get_verify_result(ssl) == X509_V_OK ? 0 : DN_ERR_VERIFY;

        int saved_errno = errno;
        int error = SSL_get_error(ssl, result);
        if (error == SSL_ERROR_SYSCALL && saved_errno == EINTR) {
            int remaining = dn_remaining_ms(deadline);
            if (remaining <= 0)
                return remaining == 0 ? DN_ERR_TIMEOUT : DN_ERR_IO;
            continue;
        }
        short events = dn_ssl_wait_events(error);
        if (events == 0)
            return SSL_get_verify_result(ssl) == X509_V_OK ? DN_ERR_TLS : DN_ERR_VERIFY;

        int ready = dn_wait_fd(fd, events, deadline);
        if (ready <= 0)
            return ready == 0 ? DN_ERR_TIMEOUT : DN_ERR_IO;
    }
}

static int dn_tls_set_hostname(SSL *ssl, const char *hostname)
{
    if (SSL_set_tlsext_host_name(ssl, hostname) != 1)
        return 0;

    /* Keep the same hostname verification API on OpenSSL 1.1 through 4.x. */
#if OPENSSL_VERSION_NUMBER >= 0x40000000L && (defined(__GNUC__) || defined(__clang__))
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
#endif
    return SSL_set1_host(ssl, hostname);
#if OPENSSL_VERSION_NUMBER >= 0x40000000L && (defined(__GNUC__) || defined(__clang__))
#pragma GCC diagnostic pop
#endif
}

int32_t dn_tls_connect(sl_u8 host, uint16_t port)
{
    char hostname[256];
    if (!dn_valid_bytes(host) || host.len == 0 || host.len >= (int64_t)sizeof(hostname) ||
        memchr(host.data, '\0', (size_t)host.len) != NULL)
        return DN_ERR_ARGS;
    memcpy(hostname, host.data, (size_t)host.len);
    hostname[host.len] = '\0';

    pthread_once(&dn_tls_once, dn_tls_init_once);
    if (dn_tls_ctx == NULL)
        return DN_ERR_TLS;

    char service[6];
    snprintf(service, sizeof(service), "%u", (unsigned)port);
    struct addrinfo hints = {
        .ai_family = AF_UNSPEC,
        .ai_socktype = SOCK_STREAM,
        .ai_protocol = IPPROTO_TCP,
        .ai_flags = AI_NUMERICSERV,
    };
    struct addrinfo *addresses;
    if (getaddrinfo(hostname, service, &hints, &addresses) != 0)
        return DN_ERR_DNS;

    int fd = dn_tcp_connect(addresses);
    freeaddrinfo(addresses);
    if (fd < 0)
        return fd;

    int result = DN_ERR_TLS;
    SSL *ssl = SSL_new(dn_tls_ctx);
    if (ssl != NULL && SSL_set_fd(ssl, fd) == 1 && dn_tls_set_hostname(ssl, hostname) == 1) {
        result = dn_tls_handshake(ssl, fd);
        if (result == 0) {
            pthread_mutex_lock(&dn_conns_mutex);
            for (int32_t i = 0; i < DN_MAX_CONNS; ++i) {
                dn_tls_slot *slot = &dn_conns[i];
                /* Retire exhausted slots so a stale handle can never become valid. */
                if (slot->ssl == NULL && slot->generation < DN_MAX_GENERATION) {
                    slot->fd = fd;
                    slot->ssl = ssl;
                    int32_t handle = dn_make_handle(i, ++slot->generation);
                    pthread_mutex_unlock(&dn_conns_mutex);
                    return handle;
                }
            }
            pthread_mutex_unlock(&dn_conns_mutex);
            result = DN_ERR_FULL;
        }
    }

    SSL_free(ssl);
    close(fd);
    return result;
}

int32_t dn_tls_read(int32_t handle, gs_rref out, int32_t max_bytes)
{
    if (max_bytes < 0)
        return -1;
    dn_tls_slot *slot = dn_tls_lock_slot(handle);
    if (slot == NULL)
        return -1;
    if (slot->broken) {
        pthread_mutex_unlock(&slot->io_mutex);
        return -1;
    }

    int32_t total = slot->pending_len;
    if (total > 0) {
        gs_bld_append(out, slot->pending, total);
        free(slot->pending);
        slot->pending = NULL;
        slot->pending_len = 0;
    }
    int32_t remaining = max_bytes < INT32_MAX - total ? max_bytes : INT32_MAX - total;
    uint8_t buffer[DN_TLS_CHUNK];
    while (remaining > 0 && !slot->read_ended) {
        int chunk = remaining;
        if (chunk > DN_TLS_CHUNK)
            chunk = DN_TLS_CHUNK;

        ERR_clear_error();
        errno = 0;
        int got = SSL_read(slot->ssl, buffer, chunk);
        if (got <= 0) {
            int saved_errno = errno;
            int error = SSL_get_error(slot->ssl, got);
            if (error == SSL_ERROR_SYSCALL && saved_errno == EINTR)
                continue;
            short events = dn_ssl_wait_events(error);
            slot->read_wants_write = events == POLLOUT;
            slot->read_ended = events == 0;
            break;
        }
        slot->read_wants_write = false;
        gs_bld_append(out, buffer, got);
        total += got;
        remaining -= got;
    }

    if (total == 0 && max_bytes > 0 && slot->read_ended)
        total = -1;
    pthread_mutex_unlock(&slot->io_mutex);
    return total;
}

int32_t dn_tls_unread(int32_t handle, sl_u8 data)
{
    if (!dn_valid_bytes(data) || data.len > DN_MAX_PENDING)
        return DN_ERR_ARGS;
    dn_tls_slot *slot = dn_tls_lock_slot(handle);
    if (slot == NULL)
        return DN_ERR_ARGS;

    int32_t result = (int32_t)data.len;
    if (slot->broken || data.len > DN_MAX_PENDING - slot->pending_len) {
        result = DN_ERR_ARGS;
    } else if (data.len > 0) {
        size_t len = (size_t)data.len;
        uint8_t *pending = realloc(slot->pending, len + (size_t)slot->pending_len);
        if (pending == NULL) {
            result = DN_ERR_FULL;
        } else {
            memmove(pending + len, pending, (size_t)slot->pending_len);
            memcpy(pending, data.data, len);
            slot->pending = pending;
            slot->pending_len += result;
        }
    }
    pthread_mutex_unlock(&slot->io_mutex);
    return result;
}

int32_t dn_tls_write(int32_t handle, sl_u8 data)
{
    dn_tls_slot *slot = dn_tls_lock_slot(handle);
    if (slot == NULL)
        return -1;
    if (slot->broken) {
        pthread_mutex_unlock(&slot->io_mutex);
        return -1;
    }

    int32_t total = 0;
    if (dn_valid_bytes(data) && data.len <= INT32_MAX) {
        int64_t deadline = dn_deadline(DN_WRITE_MS);
        while (total < data.len) {
            if (deadline < 0 || dn_remaining_ms(deadline) <= 0)
                break;

            int chunk = (int)(data.len - total);
            if (chunk > DN_TLS_CHUNK)
                chunk = DN_TLS_CHUNK;

            ERR_clear_error();
            errno = 0;
            int written = SSL_write(slot->ssl, data.data + total, chunk);
            if (written > 0) {
                total += written;
                continue;
            }

            int saved_errno = errno;
            int error = SSL_get_error(slot->ssl, written);
            if (error == SSL_ERROR_SYSCALL && saved_errno == EINTR)
                continue;
            short events = dn_ssl_wait_events(error);
            if (events == 0 || dn_wait_fd(slot->fd, events, deadline) <= 0)
                break;
        }
    } else {
        total = -1;
    }

    if (total < 0 || total != data.len) {
        slot->broken = true;
        /* Wake polls already waiting on this socket. */
        shutdown(slot->fd, SHUT_RDWR);
        total = -1;
    }

    pthread_mutex_unlock(&slot->io_mutex);
    return total;
}

void dn_tls_close(int32_t handle)
{
    dn_tls_slot *slot = dn_tls_lock_slot(handle);
    if (slot == NULL)
        return;

    pthread_mutex_lock(&dn_conns_mutex);
    SSL *ssl = slot->ssl;
    int fd = slot->fd;
    free(slot->pending);
    slot->pending = NULL;
    slot->pending_len = 0;
    slot->read_ended = false;
    slot->read_wants_write = false;
    slot->broken = false;
    slot->ssl = NULL;
    pthread_mutex_unlock(&dn_conns_mutex);

    SSL_free(ssl);
    /* Wake polls that are holding a duplicate of this descriptor. */
    shutdown(fd, SHUT_RDWR);
    close(fd);
    pthread_mutex_unlock(&slot->io_mutex);
}

/* ---- Wakeup pipe and polling ------------------------------------------ */

typedef struct {
    bool in_use;
    uint32_t generation;
    int read_fd;
    int write_fd;
} dn_wakeup_slot;

static dn_wakeup_slot dn_wakeups[DN_MAX_WAKEUPS];
static pthread_mutex_t dn_wakeups_mutex = PTHREAD_MUTEX_INITIALIZER;

/* Called with dn_wakeups_mutex held. */
static dn_wakeup_slot *dn_wakeup_lookup(int32_t id)
{
    int32_t index = id & DN_SLOT_MASK;
    if (index >= DN_MAX_WAKEUPS)
        return NULL;
    dn_wakeup_slot *slot = &dn_wakeups[index];
    return slot->in_use && dn_handle_matches(id, slot->generation) ? slot : NULL;
}

int32_t dn_wakeup_create(void)
{
    pthread_mutex_lock(&dn_wakeups_mutex);
    int32_t id;
    for (id = 0; id < DN_MAX_WAKEUPS; ++id) {
        if (!dn_wakeups[id].in_use && dn_wakeups[id].generation < DN_MAX_GENERATION)
            break;
    }

    int32_t result = DN_ERR_FULL;
    int fds[2];
    if (id < DN_MAX_WAKEUPS) {
        result = DN_ERR_IO;
        if (pipe(fds) == 0) {
            if (dn_nonblocking_cloexec(fds[0]) == 0 && dn_nonblocking_cloexec(fds[1]) == 0) {
                dn_wakeup_slot *slot = &dn_wakeups[id];
                slot->in_use = true;
                slot->read_fd = fds[0];
                slot->write_fd = fds[1];
                result = dn_make_handle(id, ++slot->generation);
            } else {
                close(fds[0]);
                close(fds[1]);
            }
        }
    }
    pthread_mutex_unlock(&dn_wakeups_mutex);
    return result;
}

void dn_wakeup_signal(int32_t id)
{
    pthread_mutex_lock(&dn_wakeups_mutex);
    dn_wakeup_slot *slot = dn_wakeup_lookup(id);
    if (slot != NULL) {
        const uint8_t byte = 1;
        while (write(slot->write_fd, &byte, 1) < 0 && errno == EINTR) {
        }
    }
    pthread_mutex_unlock(&dn_wakeups_mutex);
}

void dn_wakeup_drain(int32_t id)
{
    pthread_mutex_lock(&dn_wakeups_mutex);
    dn_wakeup_slot *slot = dn_wakeup_lookup(id);
    if (slot != NULL) {
        uint8_t buffer[256];
        ssize_t count;
        do {
            count = read(slot->read_fd, buffer, sizeof(buffer));
        } while (count > 0 || (count < 0 && errno == EINTR));
    }
    pthread_mutex_unlock(&dn_wakeups_mutex);
}

void dn_wakeup_close(int32_t id)
{
    pthread_mutex_lock(&dn_wakeups_mutex);
    dn_wakeup_slot *slot = dn_wakeup_lookup(id);
    if (slot != NULL) {
        close(slot->write_fd);
        close(slot->read_fd);
        slot->in_use = false;
    }
    pthread_mutex_unlock(&dn_wakeups_mutex);
}

static int dn_poll_wakeup_fd(int32_t id)
{
    pthread_mutex_lock(&dn_wakeups_mutex);
    dn_wakeup_slot *slot = dn_wakeup_lookup(id);
    int fd = slot == NULL ? DN_ERR_ARGS : dn_dup_poll_fd(slot->read_fd);
    if (slot != NULL && fd < 0)
        fd = DN_ERR_IO;
    pthread_mutex_unlock(&dn_wakeups_mutex);
    return fd;
}

static int32_t dn_tls_poll_events(sl_i32 handles, int32_t wakeup_id, int32_t timeout_ms,
                                  sl_i32 out_events, bool poll_writes)
{
    /* The count must fit below the wakeup flag, even for repeated handles. */
    if (handles.len < 0 || handles.len >= DN_EV_WAKEUP || out_events.len < handles.len ||
        (handles.len != 0 && (handles.data == NULL || out_events.data == NULL)))
        return DN_ERR_ARGS;

    struct pollfd fds[DN_MAX_CONNS + 1];
    int32_t slot_events[DN_MAX_CONNS] = {0};
    int32_t slot_handles[DN_MAX_CONNS] = {0};
    int32_t fd_slots[DN_MAX_CONNS];
    nfds_t count = 0;
    int32_t result;

    for (int64_t i = 0; i < handles.len; ++i) {
        int32_t handle = handles.data[i];
        int32_t index = handle & DN_SLOT_MASK;
        if (handle <= 0 || index >= DN_MAX_CONNS) {
            timeout_ms = 0;
            continue;
        }
        if (slot_handles[index] == handle)
            continue;

        /* Another generation of this slot may also be present in handles. */
        dn_tls_slot *slot = slot_handles[index] == 0 ? dn_tls_lock_slot(handle) : NULL;
        if (slot == NULL) {
            timeout_ms = 0;
            continue;
        }
        slot_handles[index] = handle;

        if (slot->broken || slot->read_ended) {
            slot_events[index] = DN_EV_ERROR;
            timeout_ms = 0;
            pthread_mutex_unlock(&slot->io_mutex);
            continue;
        }
        bool read_wants_write = slot->read_wants_write;
        if (!read_wants_write && SSL_pending(slot->ssl) > 0) {
            slot_events[index] = DN_EV_READ;
            timeout_ms = 0;
        }
        /* Duplicates keep descriptor numbers valid without locking during poll. */
        int fd = dn_dup_poll_fd(slot->fd);
        pthread_mutex_unlock(&slot->io_mutex);
        if (fd < 0) {
            result = DN_ERR_IO;
            goto done;
        }
        fd_slots[count] = index;
        short interests = read_wants_write ? POLLOUT : POLLIN;
        if (poll_writes)
            interests |= POLLOUT;
        fds[count++] = (struct pollfd){ .fd = fd, .events = interests };
    }

    nfds_t tls_count = count;
    if (wakeup_id >= 0) {
        int fd = dn_poll_wakeup_fd(wakeup_id);
        if (fd < 0) {
            result = fd;
            goto done;
        }
        fds[count++] = (struct pollfd){ .fd = fd, .events = POLLIN };
    }

    int ready = dn_poll_fds(fds, count, timeout_ms);
    if (ready < 0) {
        result = DN_ERR_IO;
        goto done;
    }

    for (nfds_t i = 0; i < tls_count; ++i) {
        int32_t index = fd_slots[i];
        int32_t *events = &slot_events[index];
        dn_tls_slot *slot = dn_tls_lock_slot(slot_handles[index]);
        if (slot == NULL) {
            *events = DN_EV_ERROR;
            continue;
        }
        short revents = ready > 0 ? fds[i].revents : 0;
        if (slot->broken || slot->read_ended) {
            *events = DN_EV_ERROR;
        } else {
            if (slot->read_wants_write)
                *events &= ~DN_EV_READ;
            if (revents & (slot->read_wants_write ? POLLOUT : POLLIN))
                *events |= DN_EV_READ;
            if (poll_writes && (revents & POLLOUT))
                *events |= DN_EV_WRITE;
            if (revents & (POLLERR | POLLHUP | POLLNVAL))
                *events |= DN_EV_ERROR;
        }
        pthread_mutex_unlock(&slot->io_mutex);
    }

    result = 0;
    for (int64_t i = 0; i < handles.len; ++i) {
        int32_t handle = handles.data[i];
        int32_t index = handle & DN_SLOT_MASK;
        int32_t events = handle > 0 && index < DN_MAX_CONNS && slot_handles[index] == handle
            ? slot_events[index] : DN_EV_ERROR;
        out_events.data[i] = events;
        if (events != 0)
            ++result;
    }
    if (ready > 0 && count > tls_count && (fds[tls_count].revents & POLLIN)) {
        pthread_mutex_lock(&dn_wakeups_mutex);
        if (dn_wakeup_lookup(wakeup_id) != NULL)
            result |= DN_EV_WAKEUP;
        pthread_mutex_unlock(&dn_wakeups_mutex);
    }

done:
    for (nfds_t i = 0; i < count; ++i)
        close(fds[i].fd);
    return result;
}

int32_t dn_tls_poll(sl_i32 handles, int32_t wakeup_id, int32_t timeout_ms, sl_i32 out_events)
{
    return dn_tls_poll_events(handles, wakeup_id, timeout_ms, out_events, true);
}

int32_t dn_tls_poll_read(sl_i32 handles, int32_t wakeup_id, int32_t timeout_ms, sl_i32 out_events)
{
    return dn_tls_poll_events(handles, wakeup_id, timeout_ms, out_events, false);
}

/* ---- HTTP client ------------------------------------------------------- */

static pthread_mutex_t dn_http_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t dn_http_once = PTHREAD_ONCE_INIT;
static CURL *dn_http_easy;
static CURLcode dn_http_init_error;

static void dn_http_init_once(void)
{
    dn_http_init_error = curl_global_init(CURL_GLOBAL_DEFAULT);
    if (dn_http_init_error == CURLE_OK) {
        dn_http_easy = curl_easy_init();
        if (dn_http_easy == NULL) {
            dn_http_init_error = CURLE_FAILED_INIT;
            curl_global_cleanup();
        }
    }
}

static char *dn_copy_bytes(sl_u8 slice)
{
    char *copy = malloc((size_t)slice.len + 1);
    if (copy != NULL) {
        if (slice.len > 0)
            memcpy(copy, slice.data, (size_t)slice.len);
        copy[slice.len] = '\0';
    }
    return copy;
}

typedef struct {
    gs_rref builder;
    size_t limit;
    size_t received;
    bool too_big;
    bool rewind_on_status;
    uint8_t *start_top;
    int64_t start_len;
} dn_http_output;

static size_t dn_curl_append(char *data, size_t size, size_t count, void *userdata)
{
    dn_http_output *output = userdata;
    if (size != 0 && count > (output->limit - output->received) / size) {
        output->too_big = true;
        return 0;
    }
    size_t bytes = size * count;
    if (output->rewind_on_status && bytes >= 5 && memcmp(data, "HTTP/", 5) == 0) {
        output->builder.hdr->len = output->start_len;
        output->builder.stk->top = output->start_top;
    }
    gs_bld_append(output->builder, data, (int64_t)bytes);
    output->received += bytes;
    return bytes;
}

static CURLcode dn_curl_headers(char *line, struct curl_slist **headers)
{
    while (*line != '\0') {
        char *end = strchr(line, '\n');
        if (end == NULL)
            end = line + strlen(line);
        char *next = *end == '\n' ? end + 1 : end;
        if (end > line && end[-1] == '\r')
            --end;
        *end = '\0';

        if (*line != '\0') {
            struct curl_slist *added = curl_slist_append(*headers, line);
            if (added == NULL)
                return CURLE_OUT_OF_MEMORY;
            *headers = added;
        }
        line = next;
    }
    return CURLE_OK;
}

static CURLcode dn_curl_request(CURL *easy, const char *method, const char *url,
                                struct curl_slist *headers, const char *body,
                                curl_off_t body_len, dn_http_output *headers_out,
                                dn_http_output *body_out,
                                long *status)
{
#define DN_CURL_SET(option, value) do {                          \
    CURLcode error = curl_easy_setopt(easy, (option), (value));  \
    if (error != CURLE_OK)                                     \
        return error;                                          \
} while (0)

    DN_CURL_SET(CURLOPT_URL, url);
    DN_CURL_SET(CURLOPT_CUSTOMREQUEST, method);
    DN_CURL_SET(CURLOPT_HTTPHEADER, headers);
    DN_CURL_SET(CURLOPT_HEADERFUNCTION, dn_curl_append);
    DN_CURL_SET(CURLOPT_HEADERDATA, headers_out);
    DN_CURL_SET(CURLOPT_WRITEFUNCTION, dn_curl_append);
    DN_CURL_SET(CURLOPT_WRITEDATA, body_out);
    DN_CURL_SET(CURLOPT_TIMEOUT, 30L);
    DN_CURL_SET(CURLOPT_NOSIGNAL, 1L);
    DN_CURL_SET(CURLOPT_ACCEPT_ENCODING, (char *)NULL);
    (void)curl_easy_setopt(easy, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_2TLS);

    if (body_len > 0 || strcmp(method, "POST") == 0 || strcmp(method, "PUT") == 0 ||
        strcmp(method, "PATCH") == 0) {
        DN_CURL_SET(CURLOPT_POSTFIELDSIZE_LARGE, body_len);
        DN_CURL_SET(CURLOPT_POSTFIELDS, body);
    } else if (strcmp(method, "HEAD") == 0) {
        DN_CURL_SET(CURLOPT_NOBODY, 1L);
    }

#undef DN_CURL_SET

    CURLcode error = curl_easy_perform(easy);
    if (error != CURLE_OK)
        return error;
    return curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, status);
}

int32_t dn_http_request(sl_u8 method, sl_u8 url, sl_u8 headers_raw, sl_u8 body,
                        gs_rref resp_headers_out, gs_rref resp_body_out)
{
    const sl_u8 inputs[] = { method, url, headers_raw, body };
    for (size_t i = 0; i < sizeof(inputs) / sizeof(inputs[0]); ++i) {
        if (!dn_valid_bytes(inputs[i]) || (uint64_t)inputs[i].len == SIZE_MAX)
            return -CURLE_BAD_FUNCTION_ARGUMENT;
    }
    if (method.len == 0 || url.len == 0 ||
        memchr(method.data, '\0', (size_t)method.len) != NULL ||
        memchr(url.data, '\0', (size_t)url.len) != NULL ||
        (headers_raw.len > 0 && memchr(headers_raw.data, '\0', (size_t)headers_raw.len) != NULL))
        return -CURLE_BAD_FUNCTION_ARGUMENT;

    char *method_copy = dn_copy_bytes(method);
    char *url_copy = dn_copy_bytes(url);
    char *headers_copy = dn_copy_bytes(headers_raw);
    char *body_copy = dn_copy_bytes(body);
    struct curl_slist *headers = NULL;
    long status = 0;
    CURLcode error = CURLE_OUT_OF_MEMORY;
    dn_http_output header_output = { .builder = resp_headers_out, .limit = DN_MAX_HTTP_HEADERS,
                                     .rewind_on_status = true };
    dn_http_output body_output = { .builder = resp_body_out, .limit = DN_MAX_HTTP_BODY };

    if (method_copy != NULL && url_copy != NULL && headers_copy != NULL && body_copy != NULL) {
        error = dn_curl_headers(headers_copy, &headers);
        if (error == CURLE_OK) {
            pthread_mutex_lock(&dn_http_mutex);
            pthread_once(&dn_http_once, dn_http_init_once);
            error = dn_http_init_error;
            if (error == CURLE_OK) {
                header_output.start_len = resp_headers_out.hdr->len;
                header_output.start_top = resp_headers_out.stk->top;
                error = dn_curl_request(dn_http_easy, method_copy, url_copy, headers, body_copy,
                                        (curl_off_t)body.len, &header_output, &body_output,
                                        &status);
                /* Clear per-request pointers and options while retaining connections. */
                curl_easy_reset(dn_http_easy);
            }
            pthread_mutex_unlock(&dn_http_mutex);
        }
    }

    curl_slist_free_all(headers);
    free(body_copy);
    free(headers_copy);
    free(url_copy);
    free(method_copy);
    if (header_output.too_big || body_output.too_big)
        return -1000 - CURLE_WRITE_ERROR;
    return error == CURLE_OK ? (int32_t)status : -(int32_t)error;
}

/* ---- zlib streams ------------------------------------------------------ */

typedef struct {
    bool in_use;
    uint32_t generation;
    z_stream stream;
    uint8_t *input;
    size_t used;
    size_t capacity;
} dn_inflate_slot;

typedef struct {
    bool in_use;
    z_stream stream;
} dn_deflate_slot;

static dn_inflate_slot dn_inflaters[DN_MAX_INFLATE];
static pthread_mutex_t dn_inflaters_mutex = PTHREAD_MUTEX_INITIALIZER;
static dn_deflate_slot dn_deflaters[DN_MAX_DEFLATE];
static pthread_mutex_t dn_deflaters_mutex = PTHREAD_MUTEX_INITIALIZER;

/* Called with dn_inflaters_mutex held. */
static dn_inflate_slot *dn_inflate_lookup(int32_t handle)
{
    int32_t index = handle & DN_SLOT_MASK;
    if (index >= DN_MAX_INFLATE)
        return NULL;
    dn_inflate_slot *slot = &dn_inflaters[index];
    return slot->in_use && dn_handle_matches(handle, slot->generation) ? slot : NULL;
}

int32_t dn_inflate_init(void)
{
    pthread_mutex_lock(&dn_inflaters_mutex);
    int32_t result = DN_ERR_FULL;
    for (int32_t i = 0; i < DN_MAX_INFLATE; ++i) {
        dn_inflate_slot *slot = &dn_inflaters[i];
        if (slot->in_use || slot->generation == DN_MAX_GENERATION)
            continue;

        slot->stream = (z_stream){0};
        if (inflateInit(&slot->stream) == Z_OK) {
            slot->in_use = true;
            result = dn_make_handle(i, ++slot->generation);
        } else {
            result = DN_ERR_ZLIB;
        }
        break;
    }
    pthread_mutex_unlock(&dn_inflaters_mutex);
    return result;
}

static void dn_inflate_reset_slot(dn_inflate_slot *slot)
{
    inflateReset(&slot->stream);
    slot->used = 0;
}

static int32_t dn_inflate_buffer(dn_inflate_slot *slot, sl_u8 data)
{
    size_t bytes = (size_t)data.len;
    if (bytes == 0)
        return 0;
    if (bytes > DN_MAX_INFLATE_BYTES - slot->used) {
        dn_inflate_reset_slot(slot);
        return DN_ERR_TOO_BIG;
    }
    size_t needed = slot->used + bytes;
    if (needed > slot->capacity) {
        /* Powers of two, with needed bounded by the power-of-two cap. */
        size_t capacity = slot->capacity == 0 ? 4096 : slot->capacity;
        while (capacity < needed)
            capacity *= 2;
        uint8_t *input = realloc(slot->input, capacity);
        if (input == NULL)
            return DN_ERR_ZLIB;
        slot->input = input;
        slot->capacity = capacity;
    }
    memcpy(slot->input + slot->used, data.data, bytes);
    slot->used = needed;
    return 0;
}

static int32_t dn_inflate_message(dn_inflate_slot *slot, gs_rref out)
{
    uint8_t buffer[DN_ZLIB_CHUNK];
    z_stream *stream = &slot->stream;
    size_t offset = 0;
    int32_t total = 0;
    stream->avail_in = 0;

    for (;;) {
        if (stream->avail_in == 0 && offset < slot->used) {
            size_t remaining = slot->used - offset;
            uInt chunk = remaining > UINT_MAX ? UINT_MAX : (uInt)remaining;
            stream->next_in = slot->input + offset;
            stream->avail_in = chunk;
            offset += chunk;
        }

        stream->next_out = buffer;
        stream->avail_out = sizeof(buffer);
        uInt input_before = stream->avail_in;
        int result = inflate(stream, Z_SYNC_FLUSH);
        uInt produced = sizeof(buffer) - stream->avail_out;
        bool input_done = stream->avail_in == 0 && offset == slot->used;

        if (result == Z_BUF_ERROR && input_done && produced == 0)
            return total;
        if (produced > (uint32_t)(DN_MAX_INFLATE_BYTES - total))
            return DN_ERR_TOO_BIG;
        if (result != Z_OK || (produced == 0 && stream->avail_in == input_before))
            return DN_ERR_ZLIB;

        gs_bld_append(out, buffer, produced);
        total += (int32_t)produced;
        if (input_done && stream->avail_out != 0)
            return total;
    }
}

int32_t dn_inflate_push(int32_t handle, sl_u8 in_data, gs_rref out)
{
    static const uint8_t suffix[] = {0x00, 0x00, 0xff, 0xff};
    if (!dn_valid_bytes(in_data))
        return DN_ERR_ARGS;

    pthread_mutex_lock(&dn_inflaters_mutex);
    dn_inflate_slot *slot = dn_inflate_lookup(handle);
    int32_t result = DN_ERR_ARGS;
    if (slot != NULL) {
        result = dn_inflate_buffer(slot, in_data);
        if (result == 0 && slot->used >= sizeof(suffix) &&
            memcmp(slot->input + slot->used - sizeof(suffix), suffix, sizeof(suffix)) == 0) {
            int64_t start_len = out.hdr->len;
            uint8_t *start_top = out.stk->top;
            result = dn_inflate_message(slot, out);
            slot->used = 0;
            if (result == DN_ERR_TOO_BIG) {
                dn_inflate_reset_slot(slot);
                out.hdr->len = start_len;
                out.stk->top = start_top;
            }
        }
    }
    pthread_mutex_unlock(&dn_inflaters_mutex);
    return result;
}

/* Buffers one non-final WebSocket fragment without checking for the flush
   suffix: a fragment may end in 00 00 FF FF without ending the message. */
int32_t dn_inflate_feed(int32_t handle, sl_u8 in_data)
{
    if (!dn_valid_bytes(in_data))
        return DN_ERR_ARGS;
    pthread_mutex_lock(&dn_inflaters_mutex);
    dn_inflate_slot *slot = dn_inflate_lookup(handle);
    int32_t result = slot != NULL ? dn_inflate_buffer(slot, in_data) : DN_ERR_ARGS;
    pthread_mutex_unlock(&dn_inflaters_mutex);
    return result;
}

void dn_inflate_reset(int32_t handle)
{
    pthread_mutex_lock(&dn_inflaters_mutex);
    dn_inflate_slot *slot = dn_inflate_lookup(handle);
    if (slot != NULL)
        dn_inflate_reset_slot(slot);
    pthread_mutex_unlock(&dn_inflaters_mutex);
}

void dn_inflate_free(int32_t handle)
{
    pthread_mutex_lock(&dn_inflaters_mutex);
    dn_inflate_slot *slot = dn_inflate_lookup(handle);
    if (slot != NULL) {
        inflateEnd(&slot->stream);
        free(slot->input);
        *slot = (dn_inflate_slot){ .generation = slot->generation };
    }
    pthread_mutex_unlock(&dn_inflaters_mutex);
}

static int32_t dn_deflate_message(z_stream *stream, sl_u8 data, gs_rref out)
{
    uint8_t buffer[DN_ZLIB_CHUNK];
    size_t offset = 0;
    size_t length = (size_t)data.len;
    int32_t total = 0;
    stream->avail_in = 0;
    stream->next_in = Z_NULL;

    for (;;) {
        if (stream->avail_in == 0 && offset < length) {
            size_t remaining = length - offset;
            uInt chunk = remaining > UINT_MAX ? UINT_MAX : (uInt)remaining;
            stream->next_in = data.data + offset;
            stream->avail_in = chunk;
            offset += chunk;
        }

        int flush = offset == length ? Z_SYNC_FLUSH : Z_NO_FLUSH;
        stream->next_out = buffer;
        stream->avail_out = sizeof(buffer);
        int result = deflate(stream, flush);
        uInt produced = sizeof(buffer) - stream->avail_out;

        if (result == Z_BUF_ERROR && flush == Z_SYNC_FLUSH && stream->avail_in == 0) {
            if (total == 0 && length == 0) {
                /* zlib suppresses a repeated flush without input. The previous
                   flush ended on a byte boundary, where an empty block fits. */
                const uint8_t empty_block[] = {0x00, 0x00, 0x00, 0xff, 0xff};
                gs_bld_append(out, empty_block, sizeof(empty_block));
                return sizeof(empty_block);
            }
            return total > 0 ? total : DN_ERR_ZLIB;
        }
        if (result != Z_OK || produced > (uint32_t)(INT32_MAX - total))
            return DN_ERR_ZLIB;

        gs_bld_append(out, buffer, produced);
        total += (int32_t)produced;
        if (flush == Z_SYNC_FLUSH && stream->avail_in == 0 && stream->avail_out != 0)
            return total;
    }
}

int32_t dn_deflate_sync(int32_t slot, sl_u8 data, gs_rref out)
{
    if (slot < 0 || slot >= DN_MAX_DEFLATE || !dn_valid_bytes(data))
        return DN_ERR_ARGS;

    pthread_mutex_lock(&dn_deflaters_mutex);
    dn_deflate_slot *deflater = &dn_deflaters[slot];
    if (!deflater->in_use) {
        deflater->stream = (z_stream){0};
        deflater->in_use = deflateInit(&deflater->stream, Z_DEFAULT_COMPRESSION) == Z_OK;
    }
    int32_t result = deflater->in_use ? dn_deflate_message(&deflater->stream, data, out) : DN_ERR_ZLIB;
    pthread_mutex_unlock(&dn_deflaters_mutex);
    return result;
}

void dn_deflate_reset(int32_t slot)
{
    if (slot < 0 || slot >= DN_MAX_DEFLATE)
        return;

    pthread_mutex_lock(&dn_deflaters_mutex);
    dn_deflate_slot *deflater = &dn_deflaters[slot];
    if (deflater->in_use)
        deflateReset(&deflater->stream);
    pthread_mutex_unlock(&dn_deflaters_mutex);
}

/* ---- Misc -------------------------------------------------------------- */

bool dn_is_macos(void)
{
#ifdef __APPLE__
    return true;
#else
    return false;
#endif
}

int32_t dn_sha1(sl_u8 data, sl_u8 out_20)
{
    enum { digest_size = 20 };
    if (!dn_valid_bytes(data) || !dn_valid_bytes(out_20) || out_20.len < digest_size)
        return -1;

    uint8_t digest[digest_size];
    unsigned int length = 0;
    const void *input = data.len == 0 ? (const void *)"" : data.data;
    if (EVP_Digest(input, (size_t)data.len, digest, &length, EVP_sha1(), NULL) != 1 ||
        length != digest_size)
        return -1;
    memcpy(out_20.data, digest, digest_size);
    return digest_size;
}

int64_t dn_rss_bytes(void)
{
#ifdef __APPLE__
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
        return DN_ERR_IO;
    return (int64_t)info.resident_size;
#elif defined(__linux__)
    FILE *statm = fopen("/proc/self/statm", "r");
    if (statm == NULL)
        return DN_ERR_IO;
    uint64_t total_pages, resident_pages;
    int fields = fscanf(statm, "%" SCNu64 " %" SCNu64, &total_pages, &resident_pages);
    fclose(statm);

    long page_size = sysconf(_SC_PAGESIZE);
    if (fields != 2 || page_size <= 0 || resident_pages > (uint64_t)INT64_MAX / (uint64_t)page_size)
        return DN_ERR_IO;
    return (int64_t)resident_pages * page_size;
#else
    return DN_ERR_IO;
#endif
}

int64_t dn_peak_rss_bytes(void)
{
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0)
        return DN_ERR_IO;
#ifdef __linux__
    return (int64_t)usage.ru_maxrss * 1024;
#else
    return (int64_t)usage.ru_maxrss;
#endif
}
