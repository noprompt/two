#define _GNU_SOURCE
#include "standard.h"
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <sys/socket.h>
#include <unistd.h>

typedef enum { UTF8, LATIN1, ASCII, UTF16LE, UTF16BE, RAW, BAD_ENCODING } Encoding;
static const char *const encodings[] = {
    "std/io:utf8", "std/io:latin1", "std/io:ascii", "std/io:utf16le", "std/io:utf16be", "std/io:bytes"
};

typedef struct {
    int fd;
    size_t pos, len;
    unsigned char data[65536];
    uint32_t *pushed;
    size_t count, capacity;
} Reader;

typedef struct {
    Reader *reader;
    FILE *output;
    int listener;
    bool process, closed;
    Encoding encoding;
} Stream;

static const char stdin_token;

static void *make_stdin(void) {
    return calloc(1, sizeof(Reader));
}

static void release_stdin(void *data) {
    Reader *reader = data;
    free(reader->pushed);
    free(reader);
}

static int close_stream(Stream *s) {
    if (s->closed) return 0;
    if (s->output && fflush(s->output) == EOF) return -1;
    s->closed = true;
    if (s->process) return 0;
    if (s->output) fclose(s->output);
    if (s->reader) close(s->reader->fd);
    if (s->listener >= 0) close(s->listener);
    return 0;
}

static void release_stream(void *data) {
    Stream *s = data;
    if (!s->process && close_stream(s) < 0) {
        if (s->output) fclose(s->output);
        if (s->reader) close(s->reader->fd);
    }
    if (s->reader && !s->process) {
        free(s->reader->pushed);
        free(s->reader);
    }
    free(s);
}

static const two_handle_type stream_type = {"std/io", release_stream};

static two_value make_stream(two_vm *vm, int read_fd, FILE *output, int listener, bool process, Encoding encoding) {
    Stream *s = calloc(1, sizeof(*s));
    if (!s) {
        if (!process) {
            if (read_fd >= 0) close(read_fd);
            if (output) fclose(output);
            if (listener >= 0) close(listener);
        }
        return TWO_NONE;
    }
    *s = (Stream){.output = output, .listener = listener, .process = process, .encoding = encoding};
    if (read_fd >= 0) {
        s->reader = process ? two_native_state(vm, &stdin_token, make_stdin, release_stdin) : calloc(1, sizeof(*s->reader));
        if (!s->reader) {
            if (!process) close(read_fd);
            release_stream(s);
            return TWO_NONE;
        }
        s->reader->fd = read_fd;
    }
    return two_handle(vm, &stream_type, s);
}

static Stream *handle(two_vm *vm, two_value input) {
    return input == TWO_NONE ? NULL : two_handle_data(vm, input, &stream_type);
}

static Stream *stream(two_vm *vm, two_value input) {
    Stream *s = handle(vm, input);
    return s && !s->closed && s->listener < 0 ? s : NULL;
}

static Encoding encoding(two_vm *vm, two_value input) {
    for (size_t i = 0; i < COUNT(encodings); i++) {
        if (input == two_sym(vm, encodings[i])) return (Encoding)i;
    }
    return BAD_ENCODING;
}

static bool wait_readable(two_out *out, int fd) {
    if (!two_has_other_jobs(out)) return false;
    struct pollfd check = {.fd = fd, .events = POLLIN};
    if (poll(&check, 1, 0) > 0) return false;
    two_wait_readable(out, fd);
    return true;
}

static bool wait_reader(two_out *out, Reader *r) {
    return !r->count && r->pos == r->len && wait_readable(out, r->fd);
}

static void io_error(two_vm *vm, two_out *out, const char *why) {
    problem(vm, out, "std/io:error", why);
}

static void io_ok(two_vm *vm, two_out *out) {
    tag(vm, out, "std/io:ok");
}

static void process_stream(two_vm *vm, two_out *out, int fd, FILE *file, Encoding enc) {
    tagged(vm, out, "std/io:ok", make_stream(vm, fd, file, -1, true, enc));
}

WORD(io_stdin) { (void)input; process_stream(vm, out, STDIN_FILENO, NULL, UTF8); }
WORD(io_stdout) { (void)input; process_stream(vm, out, -1, stdout, UTF8); }
WORD(io_stderr) { (void)input; process_stream(vm, out, -1, stderr, UTF8); }

WORD(io_open) {
    if (!list_of(vm, input, 2) && !list_of(vm, input, 3)) {
        io_error(vm, out, "!open expects [mode name] or [mode name encoding]");
        return;
    }
    Encoding enc = UTF8;
    if (two_len(vm, input) == 3) {
        two_value option = two_at(vm, input, 2);
        enc = encoding(vm, option);
        if (enc == BAD_ENCODING) {
            char *option_text = formatted(vm, option);
            char *message = NULL;
            if (option_text &&
                asprintf(&message, "unknown encoding %s; the encodings are std/io:bytes std/io:utf8 std/io:latin1 std/io:ascii std/io:utf16le std/io:utf16be", option_text) >= 0) {
                io_error(vm, out, message);
                free(message);
            } else two_answer(out, TWO_NONE);
            free(option_text);
            return;
        }
    }
    two_value mode = two_at(vm, input, 0), name = two_at(vm, input, 1);
    bool read_mode = mode == two_sym(vm, "std/io:read");
    bool write_mode = mode == two_sym(vm, "std/io:write");
    bool append_mode = mode == two_sym(vm, "std/io:append");
    if (read_mode && name == two_sym(vm, "std/io:stdin")) process_stream(vm, out, STDIN_FILENO, NULL, enc);
    else if (write_mode && name == two_sym(vm, "std/io:stdout")) process_stream(vm, out, -1, stdout, enc);
    else if (write_mode && name == two_sym(vm, "std/io:stderr")) process_stream(vm, out, -1, stderr, enc);
    else if (kind(vm, name, TWO_STR) && (read_mode || write_mode || append_mode)) {
        char *path = text(vm, name, NULL);
        if (!path) { two_answer(out, TWO_NONE); return; }
        FILE *file = NULL;
        int fd = -1;
        if (read_mode) fd = open(path, O_RDONLY | O_CLOEXEC);
        else if (write_mode) file = fopen(path, "wbe");
        else {
            int append = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
            if (append >= 0) {
                file = fdopen(append, "ab");
                if (!file) close(append);
            }
        }
        if (fd < 0 && !file) path_problem(vm, out, "std/io:error", path, strerror(errno));
        else tagged(vm, out, "std/io:ok", make_stream(vm, fd, file, -1, false, enc));
        free(path);
    } else io_error(vm, out, "!open expects [mode name] or [mode name encoding], with mode std/io:read, std/io:write or std/io:append");
}

enum { INPUT_END = -1, INPUT_ERROR = -2, INVALID = -3 };

static int read_byte(Reader *r) {
    if (r->pos == r->len) {
        ssize_t n;
        do n = read(r->fd, r->data, sizeof(r->data)); while (n < 0 && errno == EINTR);
        if (n <= 0) return n == 0 ? INPUT_END : INPUT_ERROR;
        r->pos = 0;
        r->len = (size_t)n;
    }
    return r->data[r->pos++];
}

static int utf16_unit(Reader *r, Encoding enc, bool first) {
    int a = read_byte(r);
    if (a < 0) return a == INPUT_END && !first ? INVALID : a;
    int b = read_byte(r);
    if (b < 0) return b == INPUT_END ? INVALID : b;
    return enc == UTF16LE ? a | (b << 8) : (a << 8) | b;
}

static int read_character(Reader *r, Encoding enc) {
    if (r->count) return (int)r->pushed[--r->count];
    if (enc == UTF16LE || enc == UTF16BE) {
        int a = utf16_unit(r, enc, true);
        if (a < 0xd800 || a > 0xdfff) return a;
        if (a >= 0xdc00) return INVALID;
        int b = utf16_unit(r, enc, false);
        if (b < 0) return b;
        if (b < 0xdc00 || b > 0xdfff) return INVALID;
        return 0x10000 + ((a - 0xd800) << 10) + b - 0xdc00;
    }
    int ch = read_byte(r);
    if (enc == ASCII) return ch <= 127 ? ch : INVALID;
    if (ch < 128 || enc != UTF8) return ch;
    int rest;
    if ((ch & 0xe0) == 0xc0) { rest = 1; ch &= 0x1f; }
    else if ((ch & 0xf0) == 0xe0) { rest = 2; ch &= 0x0f; }
    else if ((ch & 0xf8) == 0xf0) { rest = 3; ch &= 0x07; }
    else return INVALID;
    while (rest-- > 0) {
        int b = read_byte(r);
        if (b < 0) return b;
        if ((b & 0xc0) != 0x80) return INVALID;
        ch = (ch << 6) | (b & 0x3f);
    }
    return ch > 0x10ffff || (ch >= 0xd800 && ch <= 0xdfff) ? INVALID : ch;
}

static size_t encode_utf8(unsigned char *s, unsigned ch) {
    if (ch < 0x80) { s[0] = ch; return 1; }
    size_t n = ch < 0x800 ? 2 : ch < 0x10000 ? 3 : 4;
    for (size_t i = n - 1; i > 0; i--) {
        s[i] = 0x80 | (ch & 0x3f);
        ch >>= 6;
    }
    s[0] = (0xf0 << (4 - n)) | ch;
    return n;
}

static unsigned next_utf8(const unsigned char *s, size_t *pos) {
    unsigned ch = s[(*pos)++];
    if (ch < 0x80) return ch;
    int rest = ch < 0xe0 ? 1 : ch < 0xf0 ? 2 : 3;
    ch &= (1u << (6 - rest)) - 1;
    while (rest-- > 0) ch = (ch << 6) | (s[(*pos)++] & 0x3f);
    return ch;
}

WORD(io_read) {
    Stream *s = stream(vm, input);
    if (!s) { io_error(vm, out, "!read expects a handle"); return; }
    if (!s->reader) { io_error(vm, out, "this handle is not open for reading"); return; }
    if (wait_reader(out, s->reader)) return;
    int ch = read_character(s->reader, s->encoding);
    if (ch == INPUT_END) tag(vm, out, "std/io:end");
    else if (ch == INPUT_ERROR) io_error(vm, out, strerror(errno));
    else if (ch == INVALID) {
        io_error(vm, out, s->encoding == ASCII ? "the input is not ASCII" :
                          s->encoding == UTF8 ? "the input is not valid UTF-8" : "the input is not valid UTF-16");
    } else {
        unsigned char bytes[4];
        if (s->encoding == RAW) {
            bytes[0] = (unsigned char)ch;
            tagged(vm, out, "std/io:ok", two_bytes(vm, bytes, 1));
        } else {
            size_t n = encode_utf8(bytes, (unsigned)ch);
            tagged(vm, out, "std/io:ok", two_str(vm, (const char *)bytes, n));
        }
    }
}

WORD(io_unread) {
    if (!list_of(vm, input, 2)) { io_error(vm, out, "!unread expects [handle character]"); return; }
    Stream *s = stream(vm, two_at(vm, input, 0));
    two_value item = two_at(vm, input, 1);
    const uint8_t *bytes;
    size_t n;
    unsigned ch;
    if (two_get_bytes(vm, item, &bytes, &n) && n == 1) {
        if (!s || !s->reader || s->encoding != RAW) {
            io_error(vm, out, "!unread expects a handle open for reading bytes, and a byte");
            return;
        }
        ch = bytes[0];
    } else if (kind(vm, item, TWO_STR)) {
        unsigned char utf8[4];
        n = two_str_utf8(vm, item, (char *)utf8, sizeof(utf8));
        size_t pos = 0;
        if (!n || n > sizeof(utf8)) { io_error(vm, out, "!unread expects [handle character]"); return; }
        ch = next_utf8(utf8, &pos);
        if (pos != n) { io_error(vm, out, "!unread expects [handle character]"); return; }
        if (!s || !s->reader || s->encoding == RAW) {
            io_error(vm, out, "!unread expects a handle open for reading text, and a character");
            return;
        }
    } else { io_error(vm, out, "!unread expects [handle character]"); return; }
    Reader *r = s->reader;
    if (r->count == r->capacity) {
        size_t capacity = r->capacity ? r->capacity * 2 : 8;
        uint32_t *pushed = realloc(r->pushed, capacity * sizeof(*pushed));
        if (!pushed) { two_answer(out, TWO_NONE); return; }
        r->pushed = pushed;
        r->capacity = capacity;
    }
    r->pushed[r->count++] = ch;
    io_ok(vm, out);
}

WORD(io_read_bytes) {
    int64_t count;
    if (!list_of(vm, input, 2) || !two_get_int64(vm, two_at(vm, input, 1), &count) || count <= 0 || count > 0x3fffffff) {
        io_error(vm, out, "!read-bytes expects [handle count], with a count of at least 1");
        return;
    }
    Stream *s = stream(vm, two_at(vm, input, 0));
    if (!s) { io_error(vm, out, "!read-bytes expects [handle count]"); return; }
    if (!s->reader || s->encoding != RAW) {
        io_error(vm, out, "!read-bytes expects a handle opened for reading with std/io:bytes");
        return;
    }
    if (wait_reader(out, s->reader)) return;
    char *buffer = NULL;
    size_t n = 0;
    FILE *data = open_memstream(&buffer, &n);
    if (!data) { two_answer(out, TWO_NONE); return; }
    int ch = 0;
    bool ok = true;
    while (count-- > 0 && (ch = read_character(s->reader, RAW)) >= 0) {
        if (fputc(ch, data) == EOF) { ok = false; break; }
    }
    if (fclose(data) == EOF) ok = false;
    if (!ok) two_answer(out, TWO_NONE);
    else if (ch == INPUT_ERROR) io_error(vm, out, strerror(errno));
    else if (n == 0) tag(vm, out, "std/io:end");
    else tagged(vm, out, "std/io:ok", two_bytes(vm, buffer, n));
    free(buffer);
}

static void write_result(two_vm *vm, two_out *out, FILE *file, const void *bytes, size_t n) {
    if (fwrite(bytes, 1, n, file) != n) io_error(vm, out, strerror(errno));
    else io_ok(vm, out);
}

static void put_unit(unsigned char *bytes, size_t *n, unsigned code, Encoding enc) {
    bytes[(*n)++] = enc == UTF16LE ? code & 255 : code >> 8;
    bytes[(*n)++] = enc == UTF16LE ? code >> 8 : code & 255;
}

WORD(io_write) {
    if (!list_of(vm, input, 2)) { io_error(vm, out, "!write expects [handle string]"); return; }
    two_value item = two_at(vm, input, 1);
    bool raw = kind(vm, item, TWO_BYTES);
    if (!raw && !kind(vm, item, TWO_STR)) { io_error(vm, out, "!write expects [handle string]"); return; }
    Stream *s = stream(vm, two_at(vm, input, 0));
    if (!s || !s->output) { io_error(vm, out, "!write expects a handle open for writing"); return; }
    if (raw && s->encoding != RAW) { io_error(vm, out, "bytes are written to a handle opened with std/io:bytes"); return; }
    if (!raw && s->encoding == RAW) {
        io_error(vm, out, "text is written to a handle with a text encoding; this one was opened with std/io:bytes");
        return;
    }
    size_t n;
    const uint8_t *bytes;
    if (raw) {
        two_get_bytes(vm, item, &bytes, &n);
        write_result(vm, out, s->output, bytes, n);
        return;
    }
    unsigned char *utf8 = (unsigned char *)text(vm, item, &n);
    if (!utf8) { two_answer(out, TWO_NONE); return; }
    if (s->encoding == UTF8) {
        write_result(vm, out, s->output, utf8, n);
        free(utf8);
        return;
    }
    unsigned char *encoded = malloc(n * 2 + 1);
    if (!encoded) { free(utf8); two_answer(out, TWO_NONE); return; }
    size_t used = 0;
    for (size_t pos = 0; pos < n;) {
        size_t start = pos;
        unsigned ch = next_utf8(utf8, &pos);
        if (s->encoding == LATIN1 || s->encoding == ASCII) {
            if (ch > (s->encoding == LATIN1 ? 255u : 127u)) {
                two_value character = two_str(vm, (const char *)utf8 + start, pos - start);
                char *quote = character ? formatted(vm, character) : NULL;
                char *message = NULL;
                if (quote && asprintf(&message, "%s cannot be written in %s", quote, encodings[s->encoding]) >= 0) {
                    io_error(vm, out, message);
                    free(message);
                } else two_answer(out, TWO_NONE);
                free(quote);
                if (character) two_release(vm, character);
                free(encoded);
                free(utf8);
                return;
            }
            encoded[used++] = (unsigned char)ch;
        } else if (ch < 0x10000) put_unit(encoded, &used, ch, s->encoding);
        else {
            ch -= 0x10000;
            put_unit(encoded, &used, 0xd800 | (ch >> 10), s->encoding);
            put_unit(encoded, &used, 0xdc00 | (ch & 0x3ff), s->encoding);
        }
    }
    write_result(vm, out, s->output, encoded, used);
    free(encoded);
    free(utf8);
}

WORD(io_flush) {
    Stream *s = stream(vm, input);
    if (!s) io_error(vm, out, "!flush expects a handle");
    else if (s->output && fflush(s->output) == EOF) io_error(vm, out, strerror(errno));
    else io_ok(vm, out);
}

WORD(io_close) {
    if (!kind(vm, input, TWO_HANDLE)) { io_error(vm, out, "!close expects a handle"); return; }
    Stream *s = handle(vm, input);
    if (s && close_stream(s) < 0) io_error(vm, out, strerror(errno));
    else io_ok(vm, out);
}

WORD(io_print) {
    size_t n = two_format(vm, input, NULL, 0);
    char *buffer = malloc(n + 1);
    if (!buffer) { two_answer(out, TWO_NONE); return; }
    two_format(vm, input, buffer, n);
    fwrite(buffer, 1, n, stdout);
    fputc('\n', stdout);
    fflush(stdout);
    free(buffer);
    two_answer(out, two_retain(vm, input));
}

static void net_error(two_vm *vm, two_out *out, const char *why) {
    problem(vm, out, "std/net:error", why);
}

static two_value connected(two_vm *vm, int fd, Encoding enc) {
    // Keep the buffered writer's lifetime separate from the buffered reader.
    int write_fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    FILE *output = write_fd >= 0 ? fdopen(write_fd, "wb") : NULL;
    if (!output) {
        int saved = errno;
        close(fd);
        if (write_fd >= 0) close(write_fd);
        errno = saved;
        return TWO_NONE;
    }
    signal(SIGPIPE, SIG_IGN);
    return make_stream(vm, fd, output, -1, false, enc);
}

static struct addrinfo *addresses(const char *host, int64_t port) {
    struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM};
    struct addrinfo *result;
    char service[6];
    snprintf(service, sizeof(service), "%d", (int)port);
    return getaddrinfo(host, service, &hints, &result) == 0 ? result : NULL;
}

WORD(net_connect) {
    int64_t port;
    if (!kind(vm, input, TWO_LIST) || two_len(vm, input) < 2 ||
        !kind(vm, two_at(vm, input, 0), TWO_STR) || !kind(vm, two_at(vm, input, 1), TWO_INT)) {
        net_error(vm, out, "!connect expects [host port] or [host port encoding]");
        return;
    }
    size_t n = two_len(vm, input);
    Encoding enc = n == 2 ? UTF8 : n == 3 ? encoding(vm, two_at(vm, input, 2)) : BAD_ENCODING;
    if (enc == BAD_ENCODING || !two_get_int64(vm, two_at(vm, input, 1), &port) || port < 0 || port > 65535) {
        net_error(vm, out, "!connect expects [host port] or [host port encoding], with a port from 0 to 65535");
        return;
    }
    char *host = text(vm, two_at(vm, input, 0), NULL);
    if (!host) { two_answer(out, TWO_NONE); return; }
    struct addrinfo *all = addresses(host, port);
    free(host);
    if (!all) { net_error(vm, out, "unknown host"); return; }
    int fd = -1, last = 0;
    for (struct addrinfo *a = all; a; a = a->ai_next) {
        fd = socket(a->ai_family, a->ai_socktype | SOCK_CLOEXEC, a->ai_protocol);
        if (fd < 0) { last = errno; break; }
        if (connect(fd, a->ai_addr, a->ai_addrlen) == 0) break;
        last = errno;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(all);
    if (fd < 0) net_error(vm, out, last ? strerror(last) : "could not connect");
    else tagged(vm, out, "std/net:ok", connected(vm, fd, enc));
}

WORD(net_listen) {
    int64_t port;
    if (!list_of(vm, input, 2) ||
        !kind(vm, two_at(vm, input, 0), TWO_STR) || !kind(vm, two_at(vm, input, 1), TWO_INT)) {
        net_error(vm, out, "!listen expects [host port]");
        return;
    }
    if (!two_get_int64(vm, two_at(vm, input, 1), &port) || port < 0 || port > 65535) {
        net_error(vm, out, "!listen expects a port from 0 to 65535");
        return;
    }
    char *host = text(vm, two_at(vm, input, 0), NULL);
    if (!host) { two_answer(out, TWO_NONE); return; }
    struct addrinfo *address = addresses(host, port);
    free(host);
    if (!address) { net_error(vm, out, "unknown host"); return; }
    int fd = socket(address->ai_family, address->ai_socktype | SOCK_CLOEXEC, address->ai_protocol);
    int reuse = 1;
    bool ok = fd >= 0 && setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse)) == 0
           && bind(fd, address->ai_addr, address->ai_addrlen) == 0 && listen(fd, 64) == 0;
    int saved = errno;
    freeaddrinfo(address);
    struct sockaddr_in local;
    socklen_t length = sizeof(local);
    if (!ok || getsockname(fd, (struct sockaddr *)&local, &length) < 0) {
        net_error(vm, out, strerror(ok ? errno : saved));
        if (fd >= 0) close(fd);
        return;
    }
    two_value items[] = {two_sym(vm, "std/net:ok"), make_stream(vm, -1, NULL, fd, false, UTF8),
                         two_int(vm, ntohs(local.sin_port))};
    list_answer(vm, out, items, COUNT(items));
}

WORD(net_accept) {
    two_value target = input;
    Encoding enc = UTF8;
    if (kind(vm, input, TWO_LIST)) {
        size_t n = two_len(vm, input);
        target = n ? two_at(vm, input, 0) : TWO_NONE;
        enc = n == 1 ? UTF8 : n == 2 ? encoding(vm, two_at(vm, input, 1)) : BAD_ENCODING;
    }
    Stream *s = handle(vm, target);
    if (!s || s->closed || s->listener < 0 || enc == BAD_ENCODING) {
        net_error(vm, out, "!accept expects a listener, or [listener encoding]");
        return;
    }
    if (wait_readable(out, s->listener)) return;
    fflush(NULL);
    struct sockaddr_storage peer;
    socklen_t length = sizeof(peer);
    int fd = accept4(s->listener, (struct sockaddr *)&peer, &length, SOCK_CLOEXEC);
    if (fd < 0) { net_error(vm, out, strerror(errno)); return; }
    char address[NI_MAXHOST], service[NI_MAXSERV], name[NI_MAXHOST + NI_MAXSERV + 1];
    if (getnameinfo((struct sockaddr *)&peer, length, address, sizeof(address), service, sizeof(service),
                    NI_NUMERICHOST | NI_NUMERICSERV) != 0) {
        close(fd);
        net_error(vm, out, "unknown host");
        return;
    }
    snprintf(name, sizeof(name), "%s:%s", address, service);
    two_value items[] = {two_sym(vm, "std/net:ok"), connected(vm, fd, enc), string(vm, name)};
    list_answer(vm, out, items, COUNT(items));
}

int two_std_io(two_registry *registry) {
    static const two_word io[] = {
        {"!open", io_open}, {"!stdin", io_stdin}, {"!stdout", io_stdout}, {"!stderr", io_stderr},
        {"!read", io_read}, {"!unread", io_unread}, {"!write", io_write}, {"!read-bytes", io_read_bytes},
        {"!flush", io_flush}, {"!close", io_close}, {"!print", io_print}
    };
    static const two_word net[] = {
        {"!connect", net_connect}, {"!listen", net_listen}, {"!accept", net_accept}
    };
    return two_register_module(registry, "std/io", io, COUNT(io))
        || two_register_module(registry, "std/net", net, COUNT(net));
}
