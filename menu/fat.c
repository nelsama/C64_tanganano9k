/* fat.c : minimal read-only FAT16 / FAT32 (see fat.h). */
#include <stdint.h>
#include <string.h>
#include "lib/sdcard.h"
#include "fat.h"

uint8_t fat_buf[512];
uint8_t fat_spc;

static uint8_t  fat_cache[512];
static uint32_t cache_lba = 0xFFFFFFFFUL;
static uint8_t  cache_dirty;
static uint32_t fat_lba, root_lba, data_lba, root_clus, fat_size, nclus;
static uint16_t root_secs;
static uint8_t  is32, nfats, clshift;      /* log2(cluster bytes) */
static uint32_t fsinfo_lba;                 /* FAT32 FSInfo sector, 0 = none */

static uint16_t le16(const uint8_t *p) { return p[0] | ((uint16_t)p[1] << 8); }
static uint32_t le32(const uint8_t *p) { return le16(p) | ((uint32_t)le16(p + 2) << 16); }

static uint32_t fat_lba_of(uint32_t clus, uint16_t *off);

/* writes the cached FAT sector back to every FAT copy if it was changed */
uint8_t fat_flush(void)
{
    uint8_t f;
    if (cache_dirty) {
        for (f = 0; f < nfats; ++f)
            if (sd_write_sector(cache_lba + f * fat_size, fat_cache)) return 1;
        cache_dirty = 0;
    }
    return 0;
}

/* FAT entry position of 'clus', its sector loaded in fat_cache; NULL on error */
static uint8_t *fat_entry(uint32_t clus)
{
    uint16_t off;
    uint32_t lba = fat_lba_of(clus, &off);
    if (lba != cache_lba) {
        if (fat_flush() || sd_read_sector(lba, fat_cache)) {
            cache_lba = 0xFFFFFFFFUL;
            return 0;
        }
        cache_lba = lba;
    }
    return fat_cache + off;
}

/* a FAT boot sector: 512 bytes per sector, 1 or 2 FATs, cluster size set */
static uint8_t is_bpb(const uint8_t *b)
{
    return le16(b + 11) == 512 && (b[16] == 1 || b[16] == 2) && b[13] != 0;
}

uint8_t fat_mount(void)
{
    uint32_t part = 0, fatsz;
    uint16_t rootent;

    cache_lba = 0xFFFFFFFFUL;
    cache_dirty = 0;
    if (sd_read_sector(0, fat_buf)) return 1;
    if (fat_buf[510] != 0x55 || fat_buf[511] != 0xAA) return 2;
    if (!is_bpb(fat_buf)) {                     /* MBR: first partition */
        part = le32(fat_buf + 0x1C6);
        if (sd_read_sector(part, fat_buf)) return 1;
        if (!is_bpb(fat_buf)) return 3;
    }
    fat_spc   = fat_buf[13];
    for (clshift = 9; (1 << (clshift - 9)) < fat_spc; ++clshift) ;
    fat_lba   = part + le16(fat_buf + 14);
    rootent   = le16(fat_buf + 17);
    fatsz     = le16(fat_buf + 22);
    if (fatsz == 0) fatsz = le32(fat_buf + 36);
    nfats     = fat_buf[16];
    fat_size  = fatsz;
    root_lba  = fat_lba + nfats * fatsz;
    {                                           /* clusters, for allocation */
        uint32_t tot = le16(fat_buf + 19);
        if (tot == 0) tot = le32(fat_buf + 32);
        nclus = ((tot - (root_lba - part) - ((rootent + 15) >> 4)) >> (clshift - 9)) + 2;
    }
    root_secs = (rootent + 15) >> 4;
    data_lba  = root_lba + root_secs;
    is32      = (rootent == 0);
    root_clus = is32 ? le32(fat_buf + 44) : 0;
    fsinfo_lba = is32 && le16(fat_buf + 48) ? part + le16(fat_buf + 48) : 0;
    return 0;
}

uint32_t fat_clus_lba(uint32_t clus)
{
    return data_lba + (clus - 2) * fat_spc;
}

static uint32_t fat_lba_of(uint32_t clus, uint16_t *off)
{
    if (is32) { *off = ((uint16_t)clus & 127) << 2; return fat_lba + (clus >> 7); }
    *off = ((uint16_t)clus & 255) << 1;
    return fat_lba + (clus >> 8);
}

uint32_t fat_next(uint32_t clus)
{
    clus = fat_next_raw(clus);
    if (clus == 0xFFFFFFFFUL) return FAT_EOC;
    if (is32 ? clus >= 0x0FFFFFF8UL : clus >= 0xFFF8) clus = FAT_EOC;
    if (clus < 2) clus = FAT_EOC;
    return clus;
}

/* raw FAT entry (0 = free), 0xFFFFFFFF on read error */
uint32_t fat_next_raw(uint32_t clus)
{
    uint8_t *e = fat_entry(clus);
    if (!e) return 0xFFFFFFFFUL;
    return is32 ? le32(e) & 0x0FFFFFFFUL : le16(e);
}

/* ---------------------------------------------------------------- walk */
/* calls cb for every 32-byte entry of directory 'clus' (0 = root), also
 * the deleted ones and the end marker; stops when cb returns non-zero
 * (that value is returned) or at the end of the directory (0). The entry
 * is in fat_buf, at sector w_lba offset w_off. */
static uint32_t w_lba;
static uint16_t w_off;

static uint8_t walk(uint32_t clus, uint8_t (*cb)(uint8_t *e))
{
    uint16_t nsec;          /* sectors left in this cluster / root region */
    uint8_t  r;

    if (clus == 0 && is32) clus = root_clus;
    if (clus == 0) { w_lba = root_lba; nsec = root_secs; }
    else           { w_lba = fat_clus_lba(clus); nsec = fat_spc; }
    for (;;) {
        if (nsec == 0) {
            if (clus == 0) return 0;                /* end of FAT16 root */
            clus = fat_next(clus);
            if (clus == FAT_EOC) return 0;
            w_lba = fat_clus_lba(clus);
            nsec = fat_spc;
        }
        if (sd_read_sector(w_lba, fat_buf)) return 0;
        for (w_off = 0; w_off < 512; w_off += 32) {
            if ((r = cb(fat_buf + w_off))) return r;
            if (fat_buf[w_off] == 0) return 0;      /* end of directory */
        }
        ++w_lba; --nsec;
    }
}

static dirent_t *w_ents;
static uint8_t   w_n, w_max;

static void fill(dirent_t *d, const uint8_t *e)
{
    d->attr = e[11];
    d->clus = le16(e + 26) | ((uint32_t)le16(e + 20) << 16);
    d->size = le32(e + 28);
}

static uint8_t cb_list(uint8_t *e)
{
    if (e[0] == 0 || e[0] == 0xE5) return 0;    /* end, deleted */
    if (e[11] == 0x0F || (e[11] & 0x08)) return 0;  /* LFN, label */
    if (e[0] == '.' && e[1] == ' ') return 0;   /* "." */
    memcpy(w_ents[w_n].name, e, 11);
    fill(&w_ents[w_n], e);
    return ++w_n == w_max;
}

uint8_t fat_readdir(uint32_t clus, dirent_t *ents, uint8_t max)
{
    w_ents = ents; w_n = 0; w_max = max;
    walk(clus, cb_list);
    return w_n;
}

/* ------------------------------------------------------------------ write */
/* FAT entry of 'clus' set to 'val' (in fat_cache, see fat_flush) */
static uint8_t fat_set(uint32_t clus, uint32_t val)
{
    uint8_t *e = fat_entry(clus);
    if (!e) return 1;
    e[0] = (uint8_t)val;
    e[1] = (uint8_t)(val >> 8);
    if (is32) {
        e[2] = (uint8_t)(val >> 16);
        e[3] = (e[3] & 0xF0) | ((uint8_t)(val >> 24) & 0x0F);
    }
    cache_dirty = 1;
    return 0;
}

/* entry of 'name' in the root directory: returns 0 if found (*e filled),
 * else 1, with the first free entry position in free_lba / free_off
 * (free_lba = 0: none) */
static uint32_t free_lba;
static uint16_t free_off;
static const char *w_name;

static uint8_t cb_find(uint8_t *e)
{
    if (e[0] == 0 || e[0] == 0xE5) {
        if (!free_lba) { free_lba = w_lba; free_off = w_off; }
        return 0;
    }
    return memcmp(e, w_name, 11) == 0 && !(e[11] & 0x18);
}

uint8_t fat_find_root(const char *name, dirent_t *e)
{
    free_lba = 0;
    w_name = name;
    if (!walk(0, cb_find)) return 1;
    fill(e, fat_buf + w_off);
    return 0;
}

/* creates 'name' (size bytes, contents undefined) in the root directory
 * after a failed fat_find_root; 0 = ok (*e filled) */
uint8_t fat_create_root(const char *name, uint32_t size, dirent_t *e)
{
    uint32_t need, c, prev = 0, first = 0;
    uint8_t *d;

    if (!free_lba) return 2;                    /* root directory full */
    need = (size + ((uint32_t)fat_spc << 9) - 1) >> clshift;
    c = 2;                                      /* FAT32: FSInfo next free hint */
    if (fsinfo_lba && !sd_read_sector(fsinfo_lba, fat_buf)
        && fat_buf[0] == 'R' && fat_buf[1] == 'R') {
        uint32_t h = le32(fat_buf + 0x1EC);
        if (h >= 2 && h < nclus) c = h;
    }
    for (; c < nclus && need; ++c) {            /* free clusters, chained */
        uint32_t v = fat_next_raw(c);
        if (v == 0xFFFFFFFFUL) return 1;
        if (v) continue;
        if (fat_set(c, FAT_EOC)) return 1;
        if (prev) { if (fat_set(prev, c)) return 1; } else first = c;
        prev = c;
        --need;
    }
    if (fat_flush()) return 1;
    if (need) return 3;                         /* card full */
    if (fsinfo_lba && !sd_read_sector(fsinfo_lba, fat_buf)
        && fat_buf[0] == 'R' && fat_buf[1] == 'R') {
        memset(fat_buf + 0x1E8, 0xFF, 4);       /* free count: unknown */
        fat_buf[0x1EC] = (uint8_t)c;            /* next free */
        fat_buf[0x1ED] = (uint8_t)(c >> 8);
        fat_buf[0x1EE] = (uint8_t)(c >> 16);
        fat_buf[0x1EF] = (uint8_t)(c >> 24);
        sd_write_sector(fsinfo_lba, fat_buf);
    }
    if (sd_read_sector(free_lba, fat_buf)) return 1;
    d = fat_buf + free_off;
    memset(d, 0, 32);
    memcpy(d, name, 11);
    d[11] = 0x20;                               /* archive */
    d[20] = (uint8_t)(first >> 16); d[21] = (uint8_t)(first >> 24);
    d[26] = (uint8_t)first;         d[27] = (uint8_t)(first >> 8);
    d[28] = (uint8_t)size;          d[29] = (uint8_t)(size >> 8);
    d[30] = (uint8_t)(size >> 16);  d[31] = (uint8_t)(size >> 24);
    if (sd_write_sector(free_lba, fat_buf)) return 1;
    e->clus = first;
    e->size = size;
    return 0;
}

/* LBA of byte offset 'off' (a multiple of 512) of the file starting at
 * cluster 'clus'; 0 on error. A cursor remembers the last cluster, so
 * walking a file forward costs one FAT lookup per cluster. */
static uint32_t cur_first, cur_clus, cur_idx;

uint32_t fat_file_lba(uint32_t clus, uint32_t off)
{
    uint32_t n = off >> clshift;
    if (clus != cur_first || n < cur_idx) {
        cur_first = cur_clus = clus;
        cur_idx = 0;
    }
    while (cur_idx < n) {
        cur_clus = fat_next(cur_clus);
        if (cur_clus == FAT_EOC) { cur_first = 0; return 0; }
        ++cur_idx;
    }
    return fat_clus_lba(cur_clus) + (uint8_t)((off >> 9) & (fat_spc - 1));
}
