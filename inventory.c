/*
This file is part of LTstats <https://ltstats.de>, licensed under the GPLv3.

Inventory (SMART, filesystems, interfaces, temperatures) sent by inventory.sh, one file per monitor (inv_PUBLIC_TOKEN.json).

POST /inventory
    headers: X-Token: private token of the monitor, Content-Length
    body: a JSON object

The admin gets the whole object in /api/data, visitors only the sections shared for the monitor, without serial numbers.
*/

#define INVENTORY_MAX_SIZE (512 * 1024)

static void inventory_file(char name[48], const char *public_token) {
    snprintf(name, 48, "inv_%.32s.json", public_token);
}

void api_inventory_submit(void) {
    uint16 value_len;
    const char *value = find_header("x-token:", &value_len);
    if (!value || value_len != 32 || !is_hex_string(value, 32))
        return;
    monitor_details_t *monitor = get_monitor_details_by_private(value);
    if (!monitor || !(value = find_header("content-length:", &value_len)))
        return;
    uint32 size = strtoul(value, NULL, 10);
    if (!size || size > INVENTORY_MAX_SIZE)
        return;
    char source_ip[46] = { 0 };
    if ((value = find_header("x-forwarded-for:", &value_len))) {
        uint16 start = value_len;
        while (start && value[start - 1] != ',' && value[start - 1] != ' ')
            --start;
        for (uint16 i = start, y = 0; i < value_len && y < sizeof(source_ip) - 1; ++i)
            if (isxdigit(value[i]) || value[i] == '.' || value[i] == ':')
                source_ip[y++] = value[i];
    }
    uint16 body = get_http_body();
    while (!body && len < (int32)sizeof(http_buf) && sock_ready(client, true, 3000)) {
        int tmp = read(client, http_buf + len, sizeof(http_buf) - len);
        if (tmp <= 0)
            return;
        len += tmp;
        body = get_http_body();
    }
    char *buf = malloc(size + 1);
    if (!body || !buf)
        return;
    uint32 received = len - body > (int32)size ? size : (uint32)(len - body);
    memcpy(buf, http_buf + body, received);
    while (received < size && sock_ready(client, true, 3000)) {
        int tmp = read(client, buf + received, size - received);
        if (tmp <= 0)
            break;
        received += tmp;
    }
    if (received != size)
        return;
    buf[size] = '\0';
    json_object *json = json_tokener_parse(buf);
    if (!json || !json_object_is_type(json, json_type_object))
        return;
    json_object_object_add(json, "received", json_object_new_uint64(time(NULL)));
    json_object_object_add(json, "source_ip", json_object_new_string(source_ip));
    const char *str = json_object_to_json_string_ext(json, JSON_C_TO_STRING_PLAIN);
    char name[48];
    inventory_file(name, monitor->public_token);
    if (str && write_file_atomic(name, str, strlen(str)))
        client_write("HTTP/1.1 200\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
}

static void copy_keys(json_object *to, json_object *from, const char *const *keys, uint8 count) {
    json_object *value;
    for (uint8 i = 0; i < count; ++i)
        if (json_object_object_get_ex(from, keys[i], &value))
            json_object_object_add(to, keys[i], json_object_get(value));
}

// an array with only the given keys of each element
static json_object *filter_array(json_object *from, const char *const *keys, uint8 count) {
    json_object *to = json_object_new_array();
    if (to && json_object_is_type(from, json_type_array))
        for (size_t i = 0, len = json_object_array_length(from); i < len; ++i) {
            json_object *element = json_object_array_get_idx(from, i), *filtered;
            if (json_object_is_type(element, json_type_object) && (filtered = json_object_new_object())) {
                copy_keys(filtered, element, keys, count);
                json_object_array_add(to, filtered);
            }
        }
    return to;
}

#define COUNT_OF(a) (sizeof(a) / sizeof(*a))

json_object *get_inventory_json(monitor_details_t *monitor, bool admin) {
    char name[48];
    inventory_file(name, monitor->public_token);
    if ((!admin && !monitor->share_mask) || access(name, R_OK))
        return NULL;
    json_object *all = load_json_file(name), *ret, *value;
    if (!all || !json_object_is_type(all, json_type_object))
        return NULL;
    if (admin)
        return all;
    if (!(ret = json_object_new_object()))
        return NULL;
    uint32 share = monitor->share_mask;
    static const char *const general[] = { "received" }, *const system[] = { "hostname", "os" }, *const sensors[] = { "temps" },
        *const disks[] = { "disks", "pools", "mdstat" }, *const ips[] = { "source_ip" },
        *const smart_keys[] = { "device", "model_name", "smart_status", "power_on_time", "power_cycle_count", "temperature", "rotation_rate", "user_capacity", "ata_smart_attributes", "nvme_smart_health_information_log" },
        *const interface_keys[] = { "ifname", "operstate", "mtu", "address", "addr_info" };
    copy_keys(ret, all, general, COUNT_OF(general));
    if (share & SHARE_SYSTEM)
        copy_keys(ret, all, system, COUNT_OF(system));
    if (share & SHARE_SENSORS)
        copy_keys(ret, all, sensors, COUNT_OF(sensors));
    if (share & SHARE_DISKS)
        copy_keys(ret, all, disks, COUNT_OF(disks));
    if (share & SHARE_IPS)
        copy_keys(ret, all, ips, COUNT_OF(ips));
    if ((share & SHARE_SMART) && json_object_object_get_ex(all, "smart", &value))
        json_object_object_add(ret, "smart", filter_array(value, smart_keys, COUNT_OF(smart_keys)));
    if ((share & SHARE_INTERFACES) && json_object_object_get_ex(all, "interfaces", &value)) // without IPS: no MAC and IP addresses
        json_object_object_add(ret, "interfaces", filter_array(value, interface_keys, share & SHARE_IPS ? COUNT_OF(interface_keys) : 3));
    return ret;
}
