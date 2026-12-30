/* Bounded slotless physical streaming.
 * PostgreSQL 19 sends at most sixteen 8-KiB WAL pages in each message. */
enum { wal_payload_limit = 16 * 8192, wal_frame_limit = 25 + wal_payload_limit };

static int local_frame(unsigned char *tag, unsigned char *data, size_t limit, size_t *n)
{
    unsigned char bytes[5];
    if (!read_exact(bytes, sizeof(bytes))) return 0;
    uint32_t length = number(bytes + 1);
    if (length < 4 || length - 4 > limit) return 0;
    *tag = bytes[0];
    *n = length - 4;
    return read_exact(data, *n);
}

static uint64_t position(const unsigned char *bytes)
{
    return ((uint64_t)number(bytes) << 32) | number(bytes + 4);
}

static int start_command(const unsigned char *body, size_t n, const char *timeline,
                         uint64_t flush, uint64_t *start)
{
    static const char prefix[] = "START_REPLICATION ";
    static const char separator[] = " TIMELINE ";
    if (n <= sizeof(prefix) || body[n - 1] || memchr(body, 0, n - 1) ||
        memcmp(body, prefix, sizeof(prefix) - 1)) return 0;
    const unsigned char *point = body + sizeof(prefix) - 1;
    const unsigned char *timeline_sep = memchr(point, ' ', n - sizeof(prefix));
    if (!timeline_sep) return 0;
    size_t suffix = n - (size_t)(timeline_sep - body);
    if (suffix != sizeof(separator) + strlen(timeline) ||
        memcmp(timeline_sep, separator, sizeof(separator) - 1) ||
        strcmp((const char *)timeline_sep + sizeof(separator) - 1, timeline)) return 0;
    return lsn(point, (size_t)(timeline_sep - point), start) && *start > 0 && *start <= flush;
}

static int receive_wal(struct profile_stream *stream, unsigned char *data, size_t n)
{
    while (n) {
        size_t chunk = n < 16384 ? n : 16384;
        if (!profile_receive(stream, data, chunk)) return 0;
        data += chunk;
        n -= chunk;
    }
    return 1;
}

static int refused_copy(const char *stage)
{
    fprintf(stderr, "copy_refused_%s\n", stage);
    return 0;
}

/* SQLSTATE 58P01 means undefined_file. Only independent primary-side
 * evidence can establish which file was missing. Never forward error text. */
static int file_unavailable(const unsigned char *body, size_t n)
{
    int seen = 0;
    for (size_t p = 0; p < n;) {
        unsigned char field = body[p++];
        if (!field) return p == n && seen;
        const unsigned char *end = memchr(body + p, 0, n - p);
        if (!end) return 0;
        size_t length = (size_t)(end - (body + p));
        if (field == 'C') {
            if (seen || length != 5 || memcmp(body + p, "58P01", 5)) return 0;
            seen = 1;
        }
        p += length + 1;
    }
    return 0;
}

/* Remote readability can signal a TLS control record. Check the next
 * PostgreSQL header without blocking local feedback behind that record. */
static int try_remote_header(struct profile_stream *stream, int fd,
                             unsigned char bytes[5], size_t *used)
{
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) return -1;
    size_t got = 0;
    ERR_clear_error();
    int rc = SSL_read_ex(stream->ssl, bytes + *used, 5 - *used, &got);
    int err = rc == 1 ? SSL_ERROR_NONE : SSL_get_error(stream->ssl, rc);
    if (fcntl(fd, F_SETFL, flags) < 0) return -1;
    if (err == SSL_ERROR_WANT_READ) return 0;
    if (err != SSL_ERROR_NONE || !got) return -1;
    *used += got;
    return *used == 5;
}

static int rotation_enabled;
static uint64_t rotation_resume;
static int rotation_exact;
enum {
    rotation_segment = 16 * 1024 * 1024,
    rotation_soft_bytes = 24 * 1024 * 1024,
    rotation_wire_limit = 32 * 1024 * 1024,
    rotation_feedback_limit = 128 * 1024,
    rotation_frames = 4096
};

static int rotation_segment_supported(struct profile_stream *stream)
{
    static const unsigned char command[] = "SHOW wal_segment_size";
    static const unsigned char row[] = {0, 1, 0, 0, 0, 4, '1', '6', 'M', 'B'};
    unsigned char request[5 + sizeof(command)], body[frame_limit], tag;
    size_t n;
    header(request, 'Q', sizeof(command));
    memcpy(request + 5, command, sizeof(command));
    return profile_send(stream, request, sizeof(request)) &&
        frame(stream, &tag, body, &n) && tag == 'T' &&
        frame(stream, &tag, body, &n) && tag == 'D' &&
        n == sizeof(row) && !memcmp(body, row, n) &&
        frame(stream, &tag, body, &n) && tag == 'C' &&
        n == sizeof("SHOW") && !memcmp(body, "SHOW", n) &&
        frame(stream, &tag, body, &n) && tag == 'Z' &&
        n == 1 && body[0] == 'I';
}

/* Probe the current TLS boundary without consuming a PostgreSQL message.
 * A close behind queued valid traffic may only become visible later. */
static int rotation_peer_open(struct profile_stream *stream, int remote)
{
    int flags = fcntl(remote, F_GETFL);
    if (flags < 0 || fcntl(remote, F_SETFL, flags | O_NONBLOCK) < 0) return 0;
    unsigned char probe;
    size_t got = 0;
    ERR_clear_error();
    int rc = SSL_peek_ex(stream->ssl, &probe, sizeof(probe), &got);
    int error = rc == 1 ? SSL_ERROR_NONE : SSL_get_error(stream->ssl, rc);
    if (fcntl(remote, F_SETFL, flags) < 0) return 0;
    return (error == SSL_ERROR_NONE && got == 1 && probe == 'd') || error == SSL_ERROR_WANT_READ;
}

static int copy_wal(struct profile_stream *stream, int remote, uint64_t next)
{
    size_t inbound = 0, outbound = 0, frames = 0, header_bytes = 0;
    unsigned char remote_bytes[5];
    unsigned char delivery[5 + wal_frame_limit];
    unsigned char *data = delivery + 5;
    size_t sent = 0, queued = 0;
    const uint64_t start = next;
    const size_t frame_budget = rotation_enabled ? rotation_frames : 1024;
    const size_t feedback_budget = rotation_enabled ? rotation_feedback_limit : 16384;
    const size_t wire_budget = rotation_enabled ? rotation_wire_limit : 16 * 1024 * 1024;
    int draining = 0;
    for (;;) {
        /* Hold at most one validated upstream frame. A slow local reader
         * can still send feedback while its outstanding frame drains. */
        struct pollfd ready[2] = {
            {STDIN_FILENO, POLLIN | (queued ? POLLOUT : 0), 0},
            {queued && !rotation_enabled ? -1 : remote, queued || draining ? 0 : POLLIN, 0}
        };
        int pending = !draining && !queued && SSL_pending(stream->ssl) > 0;
        int rc;
        do { rc = poll(ready, 2, pending ? 0 : 5000); } while (rc < 0 && errno == EINTR);
        if (rc < 0 || (!pending && rc == 0)) return refused_copy("poll");
        if ((rotation_enabled && (ready[1].revents & (POLLERR | POLLHUP | POLLNVAL))) ||
            (draining && (ready[0].revents & (POLLERR | POLLHUP | POLLNVAL))))
            return refused_copy("closed");
        if (ready[0].revents & POLLIN) {
            unsigned char tag, status[34], bytes[5];
            size_t n;
            if (!local_frame(&tag, status, sizeof(status), &n)) return refused_copy("local_frame");
            if ((tag == 'c' || tag == 'X') && !n) {
                if (draining) return refused_copy("rotation_feedback");
                if (rotation_enabled && (header_bytes || !rotation_peer_open(stream, remote))) return refused_copy("closed");
                return 1;
            }
            /* A new receiver may report inherited local positions before
             * consuming stream bytes. Relay only its defined status shape. */
            int clearing = n == 25 && status[0] == 'h' &&
                !number(status + 9) && !number(status + 17);
            int progress = n == sizeof(status) && status[0] == 'r' && status[33] <= 1;
            if (tag != 'd' || (!clearing && !progress)) return refused_copy("local_status");
            inbound += n + sizeof(bytes);
            if (inbound > feedback_budget || ++frames > frame_budget) return refused_copy(rotation_enabled ? "feedback_budget" : "budget");
            header(bytes, tag, n);
            if (!profile_send(stream, bytes, sizeof(bytes)) || !profile_send(stream, status, n)) return refused_copy("send_status");
            if (draining && !queued && progress && position(status + 1) == next &&
                position(status + 9) == next) {
                if (!rotation_peer_open(stream, remote)) return refused_copy("closed");
                if (printf("%08" PRIX32 "/%08" PRIX32 "\n", (uint32_t)(next >> 32),
                           (uint32_t)next) < 0 || fflush(stdout))
                    return refused_copy("rotation_report");
                fputs("stream_rotation_ready\n", stderr);
                return 2;
            }
        }
        if (ready[0].revents & POLLOUT) {
            int flags = fcntl(STDIN_FILENO, F_GETFL);
            if (flags < 0 || fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK) < 0)
                return refused_copy("deliver");
            ssize_t n = write(STDIN_FILENO, delivery + sent, queued - sent);
            int error = errno;
            if (fcntl(STDIN_FILENO, F_SETFL, flags) < 0) return refused_copy("deliver");
            if (n > 0) {
                sent += (size_t)n;
                if (sent == queued) queued = 0;
            } else if (!n || (error != EINTR && error != EAGAIN && error != EWOULDBLOCK))
                return refused_copy("deliver");
        }
        if (pending || (ready[1].revents & POLLIN)) {
            int read = try_remote_header(stream, remote, remote_bytes, &header_bytes);
            if (read < 0) return refused_copy("remote_header");
            if (!read) {
                if ((ready[0].revents | ready[1].revents) & (POLLERR | POLLHUP | POLLNVAL))
                    return refused_copy("closed");
                continue;
            }
            header_bytes = 0;
            uint32_t length = number(remote_bytes + 1);
            if (remote_bytes[0] == 'E' && length > 4 && length - 4 <= frame_limit &&
                profile_receive(stream, data, length - 4) && file_unavailable(data, length - 4)) {
                fputs("stream_wal_file_unavailable\n", stderr);
                return 0;
            }
            if (remote_bytes[0] != 'd') return refused_copy("remote_header");
            if (length < 5 || length - 4 > wal_frame_limit) return refused_copy("remote_body");
            size_t n = length - 4;
            outbound += n + sizeof(remote_bytes);
            if (outbound > wire_budget || ++frames > frame_budget) return refused_copy(rotation_enabled ? "wire_budget" : "budget");
            if (!receive_wal(stream, data, n)) return refused_copy("remote_body");
            if (data[0] == 'w') {
                if (n <= 25 || position(data + 1) != next || UINT64_MAX - next < n - 25) return refused_copy("position");
                next += n - 25;
                if (next > position(data + 9)) return refused_copy("flush");
                /* Only a durable boundary beyond one complete segment can
                 * guarantee an aligned restart that advances. */
                if (rotation_enabled && next - start >= rotation_soft_bytes) {
                    struct itimerval existing;
                    const struct itimerval drain = {.it_value = {.tv_sec = 3}};
                    if (getitimer(ITIMER_REAL, &existing) < 0 ||
                        (!existing.it_value.tv_sec && !existing.it_value.tv_usec) ||
                        (existing.it_value.tv_sec >= 3 && setitimer(ITIMER_REAL, &drain, NULL) < 0))
                        return refused_copy("rotation_deadline");
                    draining = 1;
                }
            } else if (data[0] != 'k' || n != 18 || data[17] > 1) return refused_copy("keepalive");
            memcpy(delivery, remote_bytes, sizeof(remote_bytes));
            queued = sizeof(remote_bytes) + n;
            sent = 0;
        }
        if ((ready[0].revents | ready[1].revents) & (POLLERR | POLLHUP | POLLNVAL)) return refused_copy("closed");
    }
}

static int stream_wal(struct profile_stream *stream, int remote, const char *system, const char *timeline)
{
    struct transcript login = {0}, identity = {0};
    uint64_t flush, start;
    if (!authenticated(stream, &login) || !identify(stream, system, timeline, &identity, &flush) ||
        (rotation_enabled && !rotation_segment_supported(stream))) {
        fputs("stream_identity_refused\n", stderr);
        return 0;
    }
#if defined(FWPQ_WAL_BOUND_BUNDLE) && defined(FWPQ_WAL_SUPERVISED)
    if (!approve_identity()) {
        fputs("stream_policy_refused\n", stderr);
        return 0;
    }
#endif
    unsigned char tag, command[128], bytes[5], response[frame_limit];
    size_t n;
    if (!write_exact(login.bytes, login.size) ||
        !local_frame(&tag, command, sizeof(command), &n) || tag != 'Q' ||
        n != sizeof("IDENTIFY_SYSTEM") || memcmp(command, "IDENTIFY_SYSTEM", n) ||
        !write_exact(identity.bytes, identity.size)) {
        fputs("stream_identify_request_refused\n", stderr);
        return 0;
    }
    if (!local_frame(&tag, command, sizeof(command), &n) || tag != 'Q' ||
        !start_command(command, n, timeline, flush, &start) ||
        (rotation_enabled && (start % rotation_segment ||
                              (rotation_exact ? start != rotation_resume : start < rotation_resume)))) {
        fputs("stream_start_request_refused\n", stderr);
        return 0;
    }
    unsigned char start_frame[5 + sizeof(command)];
    header(start_frame, 'Q', n);
    memcpy(start_frame + 5, command, n);
#ifdef FWPQ_WAL_SUPERVISED
    if (!within_deadline()) {
        fputs("supervision_deadline_refused\n", stderr);
        return 0;
    }
#endif
    if (!profile_send(stream, start_frame, 5 + n) ||
        !frame(stream, &tag, response, &n) || tag != 'W' || n != 3 ||
        response[0] || response[1] || response[2]) {
        fputs("stream_copy_refused\n", stderr);
        return 0;
    }
    header(bytes, 'W', n);
    if (!write_exact(bytes, sizeof(bytes)) || !write_exact(response, n)) return 0;
    fputs("stream_started\n", stderr);
    alarm(45);
    return copy_wal(stream, remote, start);
}
