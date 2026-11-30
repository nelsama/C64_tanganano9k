/* disk.c : programs inside .D64 (35/40 tracks) and .D81 disk images.
 *
 * The image is a plain file of 256-byte sectors: D64 has 21/19/18/17
 * sectors per track (tracks 1-17/18-24/25-30/31-40), directory from
 * track 18 sector 1; D81 has 40 sectors on each of 80 tracks, directory
 * from track 40 sector 3. Directory sectors hold 8 entries of 32 bytes:
 * type ($01 SEQ, $02 PRG, $03 USR, + $80 closed), first track / sector, name (16, $A0 padded),
 * size in blocks. File sectors: next track / sector (track 0: the byte
 * [1] is the last used one), then 254 data bytes; the first two data bytes
 * of a PRG are its load address. */
#include <stdint.h>
#include <string.h>
#include "lib/sdcard.h"
#include "fat.h"
#include "disk.h"

extern const char e_nofit[], e_read[], e_empty[];   /* main.c */

/* CBM file name pattern (crt0.s): name_set(p, n), then name_match(16
 * chars of a directory entry, $A0 padded) = 1 if it matches */
extern void __fastcall__ name_set(const uint8_t *p, uint8_t n);
extern uint8_t __fastcall__ name_match(const uint8_t *name);

static uint32_t img_clus;
static uint8_t  d81;

/* reads sector t/s of the image; returns its 256 bytes (in fat_buf) */
static uint8_t *read_ts(uint8_t t, uint8_t s)
{
    uint16_t n = s;                             /* sector index in the image */
    uint32_t off, lba;
    uint8_t i;

    for (i = 1; i < t; ++i)                     /* + sectors of tracks 1..t-1 */
        n += d81 ? 40 : i < 18 ? 21 : i < 25 ? 19 : i < 31 ? 18 : 17;
    off = (uint32_t)n << 8;
    lba = fat_file_lba(img_clus, off & ~511UL);
    if (!lba || sd_read_sector(lba, fat_buf)) return 0;
    return fat_buf + ((uint16_t)off & 256);
}

/* walks the directory of the open image: after 'skip' files, the files go
 * to ents[n..max-1]; with p, only the first file that matches the pattern
 * set by name_set (crt0.s: '?' any char, '*' the rest), and returns at
 * once. Returns the new n, 0 on a read error or when nothing matched. */
static uint8_t scan(dirent_t *ents, uint8_t n, uint8_t max, uint16_t skip,
                    uint8_t p)
{
    uint8_t t, s, i, *b, *e, guard = 0;
    dskent_t *d;

    t = d81 ? 40 : 18;
    s = d81 ? 3 : 1;
    while (t && n < max && ++guard < 80) {
        b = read_ts(t, s);
        if (!b) return 0;
        t = b[0]; s = b[1];
        for (i = 0; i < 8 && n < max; ++i) {
            e = b + i * 32;
            /* closed SEQ / PRG / USR files: a 1541 LOADs any of them (games
             * keep scores in SEQ files) */
            if ((uint8_t)(e[2] - 0x81) > 2) continue;
            if (p && !name_match(e + 5)) continue;
            if (skip) { --skip; continue; }
            d = (dskent_t *)&ents[n++];
            memcpy(d->name, e + 5, 16);
            d->track = e[3];
            d->sector = e[4];
            d->blocks = e[30] | (e[31] << 8);
            if (p) return n;
        }
    }
    return p ? 0 : n;
}

void disk_open(dirent_t *img, uint8_t is_d81)
{
    img_clus = img->clus;
    d81 = is_d81;
}

uint8_t disk_page(dirent_t *ents, uint16_t skip, uint8_t max)
{
    uint8_t n = 0;
    if (skip) --skip;                           /* entry 0: ".." */
    else {
        memset(&ents[0], 0, sizeof(dirent_t));
        memcpy(ents[0].name, "..", 2);
        n = 1;
    }
    return scan(ents, n, max, skip, 0);
}

uint8_t disk_find(const uint8_t *p, uint8_t pn, dskent_t *d)
{
    name_set(p, pn);
    return scan((dirent_t *)d, 0, 1, 0, 1);
}

const char *disk_load(dskent_t *e, uint16_t *start, uint16_t *end)
{
    uint8_t t = e->track, s = e->sector, *b, first = 1, i, last;
    uint16_t guard = 0;

    while (t) {
        if (++guard > 3200) return e_read;
        b = read_ts(t, s);
        if (!b) return e_read;
        t = b[0];
        s = b[1];
        last = t ? 255 : s;                     /* last used byte */
        i = 2;
        if (first) {
            if (!*start) *start = b[2] | (b[3] << 8);  /* else: forced */
            if (*start < 0x0200) return e_nofit;
            ld_begin(*start);
            i = 4;
            first = 0;
        }
        if (last >= i && ld_put(b + i, last - i + 1)) return e_nofit;
    }
    if (first) return e_empty;
    *end = ld_dst;
    return 0;
}
