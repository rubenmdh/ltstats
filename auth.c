/*
This file is part of LTstats <https://ltstats.de>, licensed under the GPLv3.

Admin authentication:
 - the browser sends SHA-256(password) over TLS; the server only stores PBKDF2(that, random salt) in the file "auth"
 - a successful login creates a random session token; only its hash is kept, in memory shared between the processes
 - repeated failures lock out the client address (X-Forwarded-For, set by the reverse proxy) for increasing periods
*/

#include <sys/random.h>
#include "BearSSL/inc/bearssl.h"

#define AUTH_FILE "auth"
#define EXEC_FILE "exec.json"
#define PBKDF2_ITERATIONS 120000
#define MAX_SESSIONS 32
#define MAX_LIMITS 64
#define FREE_ATTEMPTS 5

typedef struct {
    uint8 token_hash[32];
    int64 expires;
} session_t;

typedef struct {
    uint32 key;
    uint32 failures;
    int64 locked_until;
    int64 last_attempt;
} login_limit_t;

typedef struct {
    uint8 lock;
    session_t sessions[MAX_SESSIONS];
    login_limit_t limits[MAX_LIMITS];
} auth_shared_t;

auth_shared_t *auth_shared;

static void auth_lock(void) {
    for (uint16 i = 0; __atomic_exchange_n(&auth_shared->lock, 1, __ATOMIC_ACQUIRE) && i < 1000; ++i) // a killed child must not deadlock the others
        usleep(100);
}

static void auth_unlock(void) {
    __atomic_store_n(&auth_shared->lock, 0, __ATOMIC_RELEASE);
}

static void to_hex(const uint8 *in, size_t len, char *out) {
    for (size_t i = 0; i < len; ++i) {
        out[2 * i] = "0123456789abcdef"[in[i] >> 4];
        out[2 * i + 1] = "0123456789abcdef"[in[i] & 15];
    }
    out[2 * len] = '\0';
}

static bool from_hex(const char *in, size_t len, uint8 *out) {
    for (size_t i = 0; i < 2 * len; ++i) {
        char c = tolower(in[i]);
        uint8 v;
        if (c >= '0' && c <= '9')
            v = c - '0';
        else if (c >= 'a' && c <= 'f')
            v = c - 'a' + 10;
        else
            return false;
        out[i / 2] = i % 2 ? (out[i / 2] | v) : (v << 4);
    }
    return true;
}

static bool is_hex_string(const char *s, size_t len) {
    for (size_t i = 0; i < len; ++i)
        if (!isxdigit(s[i]))
            return false;
    return true;
}

static bool equal_constant_time(const uint8 *a, const uint8 *b, size_t len) {
    uint8 diff = 0;
    for (size_t i = 0; i < len; ++i)
        diff |= a[i] ^ b[i];
    return !diff;
}

static void sha256(const void *data, size_t len, uint8 out[32]) {
    br_sha256_context ctx;
    br_sha256_init(&ctx);
    br_sha256_update(&ctx, data, len);
    br_sha256_out(&ctx, out);
}

static void pbkdf2_sha256(const char *password, size_t password_len, const uint8 *salt, size_t salt_len, uint32 iterations, uint8 out[32]) {
    br_hmac_key_context key;
    br_hmac_context hmac;
    uint8 u[32], block[4] = { 0, 0, 0, 1 };
    br_hmac_key_init(&key, &br_sha256_vtable, password, password_len);
    br_hmac_init(&hmac, &key, 0);
    br_hmac_update(&hmac, salt, salt_len);
    br_hmac_update(&hmac, block, sizeof(block));
    br_hmac_out(&hmac, u);
    memcpy(out, u, 32);
    for (uint32 i = 1; i < iterations; ++i) {
        br_hmac_init(&hmac, &key, 0);
        br_hmac_update(&hmac, u, 32);
        br_hmac_out(&hmac, u);
        for (uint8 y = 0; y < 32; ++y)
            out[y] ^= u[y];
    }
}

bool write_file_atomic(const char *name, const void *data, size_t len) {
    char tmp_name[128];
    size_t name_len = strlen(name), written = 0;
    if (name_len + sizeof(".new") > sizeof(tmp_name))
        return false;
    memcpy(tmp_name, name, name_len);
    memcpy(tmp_name + name_len, ".new", sizeof(".new"));
    int fd = open(tmp_name, O_WRONLY | O_TRUNC | O_CREAT, S_IRUSR | S_IWUSR);
    if (fd == -1)
        return false;
    ssize_t tmp;
    while (written < len && (tmp = write(fd, (const char *)data + written, len - written)) > 0)
        written += tmp;
    close(fd);
    return written == len && !rename(tmp_name, name);
}

bool auth_store(const char *password_hash) { // password_hash: 64 hex characters
    uint8 salt[16], derived[32];
    if (getrandom(salt, sizeof(salt), 0) != sizeof(salt))
        return false;
    pbkdf2_sha256(password_hash, 64, salt, sizeof(salt), PBKDF2_ITERATIONS, derived);
    char line[128], salt_hex[33], derived_hex[65];
    to_hex(salt, sizeof(salt), salt_hex);
    to_hex(derived, sizeof(derived), derived_hex);
    int len = snprintf(line, sizeof(line), "%u %s %s\n", PBKDF2_ITERATIONS, salt_hex, derived_hex);
    return write_file_atomic(AUTH_FILE, line, len);
}

bool auth_verify(const char *password_hash) {
    char line[128];
    int fd = open(AUTH_FILE, O_RDONLY);
    if (fd == -1)
        return false;
    ssize_t len = read(fd, line, sizeof(line) - 1);
    close(fd);
    if (len <= 0)
        return false;
    line[len] = '\0';
    char *ptr;
    uint32 iterations = strtoul(line, &ptr, 10);
    uint8 salt[16], expected[32], derived[32];
    if (!iterations || (len - (ptr - line)) < 1 + 32 + 1 + 64 || *ptr != ' ' || !from_hex(ptr + 1, 16, salt) || ptr[33] != ' ' || !from_hex(ptr + 34, 32, expected))
        return false;
    pbkdf2_sha256(password_hash, 64, salt, sizeof(salt), iterations, derived);
    return equal_constant_time(expected, derived, 32);
}

// Returns the number of seconds the client still has to wait, or 0 if it may try (which already counts as a failure until login_succeeded())
uint32 login_attempt(uint32 key) {
    int64 now = time(NULL);
    uint32 wait = 0;
    auth_lock();
    login_limit_t *entry = NULL, *oldest = auth_shared->limits;
    for (uint8 i = 0; i < MAX_LIMITS; ++i) {
        if (auth_shared->limits[i].key == key) {
            entry = auth_shared->limits + i;
            break;
        }
        if (auth_shared->limits[i].last_attempt < oldest->last_attempt)
            oldest = auth_shared->limits + i;
    }
    if (!entry) {
        entry = oldest;
        memset(entry, 0, sizeof(*entry));
        entry->key = key;
    }
    if (entry->locked_until > now)
        wait = entry->locked_until - now;
    else {
        if (now - entry->last_attempt > 3600)
            entry->failures = 0;
        entry->last_attempt = now;
        if (++entry->failures >= FREE_ATTEMPTS) {
            uint32 shift = entry->failures - FREE_ATTEMPTS;
            entry->locked_until = now + (shift > 6 ? 3600 : 30 << shift);
        }
    }
    auth_unlock();
    return wait;
}

void login_succeeded(uint32 key) {
    auth_lock();
    for (uint8 i = 0; i < MAX_LIMITS; ++i)
        if (auth_shared->limits[i].key == key)
            memset(auth_shared->limits + i, 0, sizeof(login_limit_t));
    auth_unlock();
}

bool session_create(char token[65]) {
    uint8 random[32], hash[32];
    if (getrandom(random, sizeof(random), 0) != sizeof(random))
        return false;
    to_hex(random, sizeof(random), token);
    sha256(token, 64, hash);
    auth_lock();
    session_t *slot = auth_shared->sessions; // reuse the session that expires first
    for (uint8 i = 1; i < MAX_SESSIONS; ++i)
        if (auth_shared->sessions[i].expires < slot->expires)
            slot = auth_shared->sessions + i;
    memcpy(slot->token_hash, hash, 32);
    slot->expires = (int64)time(NULL) + SESSION_LIFETIME;
    auth_unlock();
    return true;
}

static session_t *session_find(const char *token) { // the lock has to be held
    uint8 hash[32];
    sha256(token, 64, hash);
    int64 now = time(NULL);
    for (uint8 i = 0; i < MAX_SESSIONS; ++i)
        if (auth_shared->sessions[i].expires > now && equal_constant_time(auth_shared->sessions[i].token_hash, hash, 32))
            return auth_shared->sessions + i;
    return NULL;
}

bool session_valid(const char *token) {
    auth_lock();
    bool valid = session_find(token) != NULL;
    auth_unlock();
    return valid;
}

void session_destroy(const char *token) {
    auth_lock();
    session_t *session = session_find(token);
    if (session)
        memset(session, 0, sizeof(*session));
    auth_unlock();
}

void session_destroy_all(void) {
    auth_lock();
    memset(auth_shared->sessions, 0, sizeof(auth_shared->sessions));
    auth_unlock();
}

// Secrets and the notification command must neither be readable nor writable through the web interface
bool strip_protected_keys(json_object *root) {
    json_object *notifications, *tmp;
    bool changed = false;
    if (json_object_object_get_ex(root, "hash", &tmp)) {
        json_object_object_del(root, "hash");
        changed = true;
    }
    if (json_object_object_get_ex(root, "notifications", &notifications) && json_object_is_type(notifications, json_type_object) &&
        json_object_object_get_ex(notifications, "exec", &tmp)) {
        json_object_object_del(notifications, "exec");
        changed = true;
    }
    return changed;
}

// Run once at startup: moves "hash" (set by the installer, or by hand to reset the password) and, on the first start, the notification command out of data.json
void migrate_config(void) {
    json_object *root = load_json_file("data.json"), *hash, *notifications, *exec = NULL;
    if (!root || !json_object_is_type(root, json_type_object))
        return;
    if (json_object_object_get_ex(root, "hash", &hash) && json_object_is_type(hash, json_type_string) && json_object_get_string_len(hash) == 64) {
        if (!auth_store(json_object_get_string(hash))) {
            write(2, SLEN("Error: can't write the auth file.\n"));
            _exit(11);
        }
    }
    if (access(EXEC_FILE, F_OK)) {
        if (json_object_object_get_ex(root, "notifications", &notifications) && json_object_is_type(notifications, json_type_object))
            json_object_object_get_ex(notifications, "exec", &exec);
        const char *str = exec && json_object_is_type(exec, json_type_array) ? json_object_to_json_string_ext(exec, JSON_C_TO_STRING_PLAIN | JSON_C_TO_STRING_NOSLASHESCAPE) : "[]";
        write_file_atomic(EXEC_FILE, str, strlen(str));
    }
    if (strip_protected_keys(root)) {
        const char *str = json_object_to_json_string_ext(root, JSON_C_TO_STRING_PLAIN);
        write_file_atomic("data.json", str, strlen(str));
    }
    json_object_put(root);
}
