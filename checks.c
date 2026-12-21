/*
This file is part of LTstats <https://ltstats.de>, licensed under the GPLv3.

Ping and TCP port checks done by the server itself, in their own process.

data.json: "checks": { ID (32 hex characters): [name, public, "ping"|"tcp", host, port, interval in seconds, failed checks in a row before alerting] }
The results of a check are appended to the file chk_ID (8 bytes per check).

Ping uses unprivileged ICMP sockets, which need net.ipv4.ping_group_range to include the group of the server.
*/

#include <netdb.h>

#define MAX_CHECKS 256
#define CHECK_FAILED UINT32_MAX
#define CHECK_UPTIME_WINDOW (30 * 24 * 60 * 60)

typedef struct PACKED {
    uint32 time;
    uint32 latency_us; // CHECK_FAILED if the target didn't answer
} check_record_t;

typedef struct {
    const char *name, *type, *host;
    bool public;
    uint16 port;
    uint32 interval;
    uint32 fails;
} check_t;

static void check_file(char name[40], const char *id) {
    memcpy(name, "chk_", 4);
    memcpy(name + 4, id, 32);
    name[36] = '\0';
}

static bool is_check_id(const char *id) {
    return strlen(id) == 32 && is_hex_string(id, 32);
}

// check: the array of data.json; everything is validated here
bool parse_check(json_object *array, check_t *check) {
    json_object *item[7];
    if (!json_object_is_type(array, json_type_array) || json_object_array_length(array) != 7)
        return false;
    for (uint8 i = 0; i < 7; ++i)
        item[i] = json_object_array_get_idx(array, i);
    check->name = json_object_get_string(item[0]);
    check->public = json_object_get_boolean(item[1]);
    check->type = json_object_get_string(item[2]);
    check->host = json_object_get_string(item[3]);
    int64 port = json_object_get_int64(item[4]), interval = json_object_get_int64(item[5]), fails = json_object_get_int64(item[6]);
    if (!check->name || !check->type || !check->host || !*check->host || strlen(check->host) > 253 || *check->host == '-' ||
        (strcmp(check->type, "ping") && strcmp(check->type, "tcp")) || (!strcmp(check->type, "tcp") && (port < 1 || port > 65535)))
        return false;
    for (const char *c = check->host; *c; ++c)
        if (!isalnum(*c) && !strchr(".:-_", *c))
            return false;
    check->port = port;
    check->interval = interval < 10 ? 10 : (interval > 86400 ? 86400 : interval);
    check->fails = fails < 1 ? 1 : (fails > 100 ? 100 : fails);
    return true;
}

bool find_check(const char *id, check_t *check) {
    json_object *checks, *array;
    return is_check_id(id) && json_object_object_get_ex(data_json, "checks", &checks) && json_object_is_type(checks, json_type_object) &&
        json_object_object_get_ex(checks, id, &array) && parse_check(array, check);
}

static uint32 elapsed_us(const struct timespec *start) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (now.tv_sec - start->tv_sec) * 1000000 + (now.tv_nsec - start->tv_nsec) / 1000;
}

static uint32 probe_address(const check_t *check, const struct addrinfo *addr, uint16 sequence) {
    bool ping = !strcmp(check->type, "ping");
    int fd = socket(addr->ai_family, (ping ? SOCK_DGRAM : SOCK_STREAM) | SOCK_NONBLOCK, ping ? (addr->ai_family == AF_INET ? IPPROTO_ICMP : IPPROTO_ICMPV6) : IPPROTO_TCP);
    if (fd == -1) {
        if (ping)
            write(2, SLEN("Ping check: can't create an ICMP socket, check net.ipv4.ping_group_range\n"));
        return CHECK_FAILED;
    }
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    uint32 latency = CHECK_FAILED;
    int err = connect(fd, addr->ai_addr, addr->ai_addrlen);
    if (ping && !err) {
        // echo request; identifier and checksum are filled in by the kernel
        uint8 packet[16] = { addr->ai_family == AF_INET ? 8 : 128, 0, 0, 0, 0, 0, sequence >> 8, sequence & 255, 'l', 't', 's', 't', 'a', 't', 's', 0 };
        if (send(fd, packet, sizeof(packet), 0) == sizeof(packet) && sock_ready(fd, true, 4000) &&
            recv(fd, packet, sizeof(packet), 0) >= 8 && packet[0] == (addr->ai_family == AF_INET ? 0 : 129))
            latency = elapsed_us(&start);
    } else if (!ping && (!err || errno == EINPROGRESS) && sock_ready(fd, false, 5000)) {
        int error = 0;
        socklen_t error_len = sizeof(error);
        if (!getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &error_len) && !error)
            latency = elapsed_us(&start);
    }
    close(fd);
    return latency;
}

// up to three attempts, to not report a single lost packet as downtime
static uint32 probe(const check_t *check) {
    struct addrinfo hints, *addresses;
    char port[8];
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = !strcmp(check->type, "ping") ? SOCK_DGRAM : SOCK_STREAM;
    port[itoa(check->port, port)] = '\0';
    if (getaddrinfo(check->host, !strcmp(check->type, "ping") ? NULL : port, &hints, &addresses))
        return CHECK_FAILED;
    uint32 latency = CHECK_FAILED;
    struct addrinfo *addr = addresses;
    for (uint8 attempt = 0; attempt < 3 && latency == CHECK_FAILED; ++attempt) {
        if (attempt)
            sleep(1);
        latency = probe_address(check, addr, attempt);
        addr = addr->ai_next ? addr->ai_next : addresses;
    }
    freeaddrinfo(addresses);
    return latency;
}

// Reads the newest records (at most max), returns how many
uint32 read_check_records(const char *id, check_record_t *records, uint32 max) {
    char name[40];
    check_file(name, id);
    int fd = open(name, O_RDONLY);
    if (fd == -1)
        return 0;
    uint32 total = fd_size(fd) / sizeof(check_record_t), count = total < max ? total : max;
    ssize_t len = pread(fd, records, count * sizeof(check_record_t), (total - count) * sizeof(check_record_t));
    close(fd);
    return len > 0 ? len / sizeof(check_record_t) : 0;
}

typedef struct {
    char id[33];
    pid_t pid;
    uint32 next_run;
    bool alerted;
} check_state_t;

static void evaluate_check(check_state_t *state, const check_t *check, json_object *exec) {
    check_record_t records[100];
    uint32 count = read_check_records(state->id, records, check->fails);
    if (!count || is_muted(state->id))
        return;
    bool last_failed = records[count - 1].latency_us == CHECK_FAILED, all_failed = count == check->fails;
    for (uint32 i = 0; i < count; ++i)
        all_failed = all_failed && records[i].latency_us == CHECK_FAILED;
    if (all_failed && !state->alerted)
        state->alerted = true;
    else if (!last_failed && state->alerted)
        state->alerted = false;
    else
        return;
    if (exec)
        notify(exec, check->name, state->id, "DOWN", state->alerted, (uint64)check->interval * check->fails / 60);
    save_alert_state(state->id, &state->alerted, sizeof(state->alerted));
}

void checks_proc(void) {
    static check_state_t states[MAX_CHECKS], old_states[MAX_CHECKS];
    uint32 states_count = 0, last_id = 0;
    json_object *checks = NULL, *exec = NULL;
    bool load = true;
    for (;; sleep(1)) {
        uint32 id = __atomic_load_n(monitoring_reload, __ATOMIC_RELAXED);
        if (load || id != last_id) {
            last_id = id;
            if (data_json)
                json_object_put(data_json);
            if (exec)
                json_object_put(exec);
            data_json = load_json_file("data.json");
            exec = load_json_file(EXEC_FILE);
            if (exec && !json_object_is_type(exec, json_type_array)) {
                json_object_put(exec);
                exec = NULL;
            }
            load = !data_json;
            if (load)
                continue;
            if (!json_object_object_get_ex(data_json, "checks", &checks) || !json_object_is_type(checks, json_type_object))
                checks = NULL;
            memcpy(old_states, states, sizeof(states));
            uint32 old_count = states_count;
            states_count = 0;
            if (checks) {
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wpedantic"
                json_object_object_foreach(checks, key, val) {
                    check_t check;
                    if (states_count == MAX_CHECKS || !is_check_id(key) || !parse_check(val, &check))
                        continue;
                    check_state_t *state = states + states_count++;
                    memset(state, 0, sizeof(*state));
                    memcpy(state->id, key, 33);
                    load_alert_state(key, &state->alerted, sizeof(state->alerted));
                    for (uint32 i = 0; i < old_count; ++i)
                        if (!strcmp(old_states[i].id, key))
                            *state = old_states[i];
                }
#pragma GCC diagnostic pop
            }
            for (uint32 i = 0; i < old_count; ++i) { // remove the files of deleted checks
                json_object *tmp;
                if (!checks || !json_object_object_get_ex(checks, old_states[i].id, &tmp)) {
                    char name[40];
                    check_file(name, old_states[i].id);
                    unlink(name);
                    alert_state_file(name, old_states[i].id);
                    unlink(name);
                }
            }
        }
        int status;
        pid_t pid;
        while ((pid = waitpid(-1, &status, WNOHANG)) > 0) // also reaps the notification commands
            for (uint32 i = 0; i < states_count; ++i)
                if (states[i].pid == pid) {
                    states[i].pid = 0;
                    check_t check;
                    if (find_check(states[i].id, &check))
                        evaluate_check(states + i, &check, exec);
                }
        uint32 now = time(NULL);
        for (uint32 i = 0; i < states_count; ++i) {
            check_t check;
            if (states[i].pid || states[i].next_run > now || !find_check(states[i].id, &check))
                continue;
            states[i].next_run = now + check.interval;
            if (!(pid = fork())) {
                alarm(30);
                check_record_t record = { .time = now, .latency_us = probe(&check) };
                char name[40];
                check_file(name, states[i].id);
                int fd = open(name, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR);
                if (fd != -1)
                    write(fd, &record, sizeof(record));
                _exit(0);
            }
            states[i].pid = pid > 0 ? pid : 0;
        }
    }
}

// [id, name, up (null: no result yet), latency in ms or null, availability over the last 30 days or null]
json_object *get_check_summary(const char *id, const check_t *check) {
    json_object *ret = json_object_new_array();
    if (!ret)
        return NULL;
    uint32 max = CHECK_UPTIME_WINDOW / check->interval + 1;
    check_record_t *records = malloc(max * sizeof(check_record_t));
    uint32 count = records ? read_check_records(id, records, max) : 0, total = 0, ok = 0, since = time(NULL) - CHECK_UPTIME_WINDOW;
    for (uint32 i = 0; i < count; ++i)
        if (records[i].time >= since)
            ++total, ok += records[i].latency_us != CHECK_FAILED;
    bool up = count && records[count - 1].latency_us != CHECK_FAILED;
    json_object_array_add(ret, json_object_new_string(id));
    json_object_array_add(ret, json_object_new_string(check->name));
    json_object_array_add(ret, count ? json_object_new_boolean(up) : NULL);
    json_object_array_add(ret, up ? json_object_new_double(records[count - 1].latency_us / 1000.0) : NULL);
    json_object_array_add(ret, total ? json_object_new_double(100.0 * ok / total) : NULL);
    free(records);
    return ret;
}

// the history of one check over seconds, ending back * seconds ago, in at most 360 steps
json_object *get_check_history(const char *id, const check_t *check, uint32 seconds, uint32 back, bool admin) {
    json_object *ret = json_object_new_object(), *info = json_object_new_object(), *data = json_object_new_object();
    if (!ret || !info || !data)
        return NULL;
    int64 end = (int64)time(NULL) - (int64)seconds * back, start = end - seconds;
    uint32 step = seconds / 360 > check->interval ? seconds / 360 : check->interval;
    json_object_object_add(info, "name", json_object_new_string(check->name));
    json_object_object_add(info, "type", json_object_new_string(check->type));
    if (admin || check->public) {
        char target[280];
        if (!strcmp(check->type, "tcp"))
            snprintf(target, sizeof(target), "%s port %u", check->host, check->port);
        else
            snprintf(target, sizeof(target), "%s", check->host);
        json_object_object_add(info, "target", json_object_new_string(target));
    }
    char name[40], key[16];
    check_file(name, id);
    int fd = open(name, O_RDONLY);
    check_record_t records[512], last = { 0, CHECK_FAILED };
    uint64 total = 0, ok = 0, window_total = 0, window_ok = 0, sum = 0;
    uint32 first_time = 0, bucket = 0, bucket_count = 0, bucket_ok = 0;
    ssize_t len = 0;
    while (fd != -1 && (len = read(fd, records, sizeof(records))) > 0)
        for (uint32 i = 0; i < len / sizeof(check_record_t); ++i) {
            last = records[i];
            if (!first_time)
                first_time = last.time;
            bool success = last.latency_us != CHECK_FAILED;
            ++total, ok += success;
            if (last.time < start || last.time > end)
                continue;
            ++window_total, window_ok += success;
            if (bucket_count && (last.time - start) / step != bucket) {
                key[itoa(start + bucket * step, key)] = '\0';
                json_object_object_add(data, key, bucket_ok ? json_object_new_double(sum / bucket_ok / 1000.0) : NULL);
                bucket_count = bucket_ok = sum = 0;
            }
            bucket = (last.time - start) / step;
            ++bucket_count;
            if (success)
                ++bucket_ok, sum += last.latency_us;
        }
    if (fd != -1)
        close(fd);
    if (bucket_count) {
        key[itoa(start + bucket * step, key)] = '\0';
        json_object_object_add(data, key, bucket_ok ? json_object_new_double(sum / bucket_ok / 1000.0) : NULL);
    }
    json_object_object_add(info, "up", total ? json_object_new_boolean(last.latency_us != CHECK_FAILED) : NULL);
    json_object_object_add(info, "latency", last.latency_us != CHECK_FAILED ? json_object_new_double(last.latency_us / 1000.0) : NULL);
    json_object_object_add(ret, "check", info);
    json_object_object_add(ret, "data", data);
    if (window_total)
        json_object_object_add(ret, "availability", json_object_new_double(100.0 * window_ok / window_total));
    if (total) {
        json_object *uptime = json_object_new_array();
        json_object_array_add(uptime, json_object_new_double(100.0 * ok / total));
        json_object_array_add(uptime, json_object_new_uint64(first_time));
        json_object_object_add(ret, "uptime", uptime);
    }
    return ret;
}
