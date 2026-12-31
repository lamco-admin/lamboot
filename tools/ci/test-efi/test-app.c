/*
 * A UEFI program for the start scenarios: It gives the firmware something OVMF
 * doesn't have (a display's EDID, an EFI System Resource Table, a keyboard
 * layout) and then starts \EFI\LamBoot\lambootx64.efi from the same disk.
 * build.py compiles it, x86_64 only and without any UEFI headers.
 *
 *   -DEDID_WIDTH=W -DEDID_HEIGHT=H   EFI_EDID_ACTIVE_PROTOCOL on each GOP
 *   -DESRT_FAILED                    an ESRT whose last firmware update failed
 *   -DKEYBOARD_LAYOUT                a de-DE HII keyboard layout
 *   -DDRIVER                         none of that: A driver that only loads
 */
#include <stddef.h>
#include <stdint.h>

#define API __attribute__((ms_abi))

typedef uint64_t status_t;
typedef void *handle_t;
typedef struct {
    uint32_t a;
    uint16_t b, c;
    uint8_t d[8];
} guid_t;

/* Only the members used here are typed; the rest keep their places. */
struct boot_services {
    char header[24];
    void *tpl[2];
    void *pages[3];
    status_t(API *allocate_pool)(int type, size_t size, void **out);
    void *free_pool;
    void *events[6];
    status_t(API *install_protocol)(handle_t *handle, const guid_t *, int type, void *interface);
    void *reinstall_protocol, *uninstall_protocol;
    status_t(API *handle_protocol)(handle_t, const guid_t *, void **);
    void *reserved, *register_notify, *locate_handle, *locate_device_path;
    status_t(API *install_table)(const guid_t *, void *table);
    status_t(API *load_image)(uint8_t boot_policy, handle_t parent, void *path, void *buffer, size_t size,
                              handle_t *image);
    status_t(API *start_image)(handle_t, size_t *, uint16_t **);
    void *exit, *unload_image, *exit_boot_services;
    void *misc[3];
    void *connect[2];
    void *open_protocol[3];
    void *protocols_per_handle;
    status_t(API *locate_handle_buffer)(int search, const guid_t *, void *, size_t *count, handle_t **);
    status_t(API *locate_protocol)(const guid_t *, void *, void **);
};

struct text_output {
    void *reset;
    status_t(API *output_string)(struct text_output *, const uint16_t *);
};

struct system_table {
    char header[24];
    uint16_t *vendor;
    uint32_t revision;
    handle_t console_in_handle;
    void *console_in;
    handle_t console_out_handle;
    struct text_output *out;
    handle_t stderr_handle;
    void *stderr_out;
    void *runtime;
    struct boot_services *boot;
};

static struct system_table *st;

void *memset(void *to, int value, size_t n) {
    for (volatile uint8_t *p = to; n; n--) *p++ = (uint8_t)value;
    return to;
}

void *memcpy(void *to, const void *from, size_t n) {
    volatile uint8_t *d = to;
    const uint8_t *s = from;
    while (n--) *d++ = *s++;
    return to;
}

#ifndef DRIVER
static void say(const uint16_t *text) { st->out->output_string(st->out, text); }

static void *allocate(size_t size) {
    void *p = 0;
    /* EfiBootServicesData, which the kernel also accepts for an ESRT */
    st->boot->allocate_pool(4, size, &p);
    if (p) memset(p, 0, size);
    return p;
}

static __attribute__((unused)) void put32(uint8_t *at, uint32_t value) {
    for (int i = 0; i < 4; i++) at[i] = (uint8_t)(value >> (8 * i));
}

#ifdef EDID_WIDTH
static void install_edid(void) {
    static const guid_t gop = {0x9042a9de, 0x23dc, 0x4a38, {0x96, 0xfb, 0x7a, 0xde, 0xd0, 0x80, 0x51, 0x6a}};
    static const guid_t active = {0xbd8c1056, 0x9f36, 0x44ec, {0x92, 0xa8, 0xa6, 0x33, 0x7f, 0x81, 0x79, 0x86}};
    struct {
        uint32_t size;
        uint8_t *edid;
    } *protocol = allocate(16);
    uint8_t *e = allocate(128);
    for (int i = 1; i < 7; i++) e[i] = 0xff;
    e[18] = 1;
    e[19] = 4;
    /* The first detailed timing: a pixel clock, then the active size */
    e[54] = 0x30;
    e[55] = 0x2a;
    e[56] = EDID_WIDTH & 0xff;
    e[58] = (EDID_WIDTH >> 8) << 4;
    e[59] = EDID_HEIGHT & 0xff;
    e[61] = (EDID_HEIGHT >> 8) << 4;
    uint8_t sum = 0;
    for (int i = 0; i < 127; i++) sum += e[i];
    e[127] = (uint8_t)(0 - sum);
    protocol->size = 128;
    protocol->edid = e;

    size_t count = 0;
    handle_t *handles = 0;
    if (st->boot->locate_handle_buffer(2, &gop, 0, &count, &handles)) return;
    for (size_t i = 0; i < count; i++) {
        handle_t handle = handles[i];
        if (!st->boot->install_protocol(&handle, &active, 0, protocol)) say(u"LBTEST: EDID installed\r\n");
    }
}
#endif

#ifdef ESRT_FAILED
static void install_esrt(void) {
    static const guid_t esrt = {0xb122a263, 0x3661, 0x4f68, {0x99, 0x29, 0x78, 0xf8, 0xb0, 0xd6, 0x21, 0x80}};
    uint8_t *table = allocate(16 + 40);
    put32(table, 1);     /* FwResourceCount */
    put32(table + 4, 1); /* FwResourceCountMax */
    put32(table + 8, 1); /* FwResourceVersion, 64 bits */
    uint8_t *entry = table + 16;
    entry[0] = 0x4c;          /* FwClass, any GUID */
    put32(entry + 16, 1);     /* FwType: system firmware */
    put32(entry + 20, 1);     /* FwVersion */
    put32(entry + 32, 2);     /* LastAttemptVersion */
    put32(entry + 36, 1);     /* LastAttemptStatus: unsuccessful */
    if (!st->boot->install_table(&esrt, table)) say(u"LBTEST: ESRT installed\r\n");
}
#endif

#ifdef KEYBOARD_LAYOUT
struct hii_database {
    status_t(API *new_package_list)(struct hii_database *, const void *list, handle_t driver, void **handle);
    void *remove, *update, *list, *export, *notify, *unnotify, *find_layouts, *get_layout;
    status_t(API *set_layout)(struct hii_database *, const guid_t *);
};

static void install_keyboard_layout(void) {
    static const guid_t database = {0xef9fc172, 0xa1b2, 0x4693, {0xb3, 0x27, 0x6d, 0x32, 0xfc, 0x41, 0x60, 0x42}};
    static const guid_t layout = {0x7b0c4f1a, 0x1d52, 0x4a7e, {0x9a, 0x11, 0x3c, 0x5e, 0x2f, 0x6b, 0x8d, 0x01}};
    static const uint16_t description[] = u"de-DE German";
    struct hii_database *hii = 0;
    if (st->boot->locate_protocol(&database, 0, (void **)&hii)) return;

    /* EFI_HII_KEYBOARD_LAYOUT without key descriptors, then its description */
    size_t layout_size = 23 + 2 + sizeof(description);
    size_t package_size = 4 + 2 + layout_size;
    size_t list_size = 20 + package_size + 4;
    uint8_t *list = allocate(list_size);
    memcpy(list, &layout, 16);
    put32(list + 16, (uint32_t)list_size);
    uint8_t *package = list + 20;
    put32(package, (uint32_t)package_size | (0x09u << 24));
    package[4] = 1; /* LayoutCount */
    uint8_t *l = package + 6;
    l[0] = (uint8_t)layout_size;
    memcpy(l + 2, &layout, 16);
    put32(l + 18, 23); /* LayoutDescriptorStringOffset */
    l[23] = 1;         /* DescriptionCount */
    memcpy(l + 25, description, sizeof(description));
    put32(package + package_size, 4 | (0xdfu << 24)); /* End of the package list */

    void *handle = 0;
    if (!hii->new_package_list(hii, list, 0, &handle) && !hii->set_layout(hii, &layout))
        say(u"LBTEST: keyboard layout installed\r\n");
}
#endif

static status_t start_lamboot(handle_t image) {
    static const guid_t loaded_image = {0x5b1b31a1, 0x9562, 0x11d2, {0x8e, 0x3f, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b}};
    static const guid_t device_path = {0x09576e91, 0x6d3f, 0x11d2, {0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b}};
    static const uint16_t file[] = u"\\EFI\\LamBoot\\lambootx64.efi";
    struct {
        uint32_t revision;
        handle_t parent;
        void *system;
        handle_t device;
    } *own = 0;
    uint8_t *disk = 0;
    if (st->boot->handle_protocol(image, &loaded_image, (void **)&own)) return 1;
    if (st->boot->handle_protocol(own->device, &device_path, (void **)&disk)) return 2;

    size_t length = 0;
    while (disk[length] != 0x7f) length += disk[length + 2] | (disk[length + 3] << 8);
    uint8_t *path = allocate(length + 4 + sizeof(file) + 4);
    memcpy(path, disk, length);
    uint8_t *node = path + length;
    node[0] = 4; /* Media, file path */
    node[1] = 4;
    node[2] = 4 + sizeof(file);
    memcpy(node + 4, file, sizeof(file));
    uint8_t *end = node + 4 + sizeof(file);
    end[0] = 0x7f;
    end[1] = 0xff;
    end[2] = 4;

    handle_t next = 0;
    status_t status = st->boot->load_image(0, image, path, 0, 0, &next);
    if (status) return status;
    return st->boot->start_image(next, 0, 0);
}
#endif

__attribute__((section(".text.entry"), used)) API status_t efi_main(handle_t image, struct system_table *table) {
    st = table;
#ifdef DRIVER
    (void)image;
    return 0;
#else
#ifdef EDID_WIDTH
    install_edid();
#endif
#ifdef ESRT_FAILED
    install_esrt();
#endif
#ifdef KEYBOARD_LAYOUT
    install_keyboard_layout();
#endif
    status_t status = start_lamboot(image);
    say(u"LBTEST: LamBoot didn't start\r\n");
    return status;
#endif
}
