/* disk.c : programs inside .D64 (35/40 tracks) and .D81 disk images.
 *
 * The image is a plain file of 256-byte sectors: D64 has 21/19/18/17
 * sectors per track (tracks 1-17/18-24/25-30/31-40), directory from
 * track 18 sector 1; D81 has 40 sectors on each of 80 tracks, directory
 * from track 40 sector 3. Directory sectors hold 8 entries of 32 bytes:
 * type ($82 = closed PRG), first track / sector, name (16, $A0 padded),
 * size in blocks. File sectors: next track / sector (track 0: the byte
 * [1] is the last used one), then 254 data bytes; the first two data bytes
 * of a PRG are its load address. */
#include <stdint.h>
#include <string.h>
#include "lib/sdcard.h"
#include "fat.h"
#include "disk.h"

extern const char e_nofit[], e_read[], e_empty[];   /* main.c */

static uint32_t img_clus;
static uint8_t  d81;

/* reads sector t/s of the image; returns its 256 bytes (in fat_buf) */
static uint8_t *read_ts(uint8_t t, uint8_t s)
{
    uint16_t n;                                 /* sectors before track t */
    uint32_t off, lba;

    if (d81) n = (uint16_t)(t - 1) * 40;
    else if (t <= 17) n = (uint16_t)(t - 1) * 21;
    else if (t <= 24) n = 357 + (uint16_t)(t - 18) * 19;
    else if (t <= 30) n = 490 + (uint16_t)(t - 25) * 18;
    else n = 598 + (uint16_t)(t - 31) * 17;
    off = (uint32_t)(n + s) << 8;
    lba = fat_file_lba(img_clus, off & ~511UL);
    if (!lba || sd_read_sector(lba, fat_buf)) return 0;
    return fat_buf + ((uint16_t)off & 256);
}

uint8_t disk_open(dirent_t *img, uint8_t is_d81, dirent_t *ents, uint8_t max)
{
    uint8_t t, s, i, n = 1, *b, *e, guard = 0;
    dskent_t *d;

    img_clus = img->clus;
    d81 = is_d81;
    memset(&ents[0], 0, sizeof(dirent_t));     /* ".." back to the folder */
    memcpy(ents[0].name, "..", 2);
    t = d81 ? 40 : 18;
    s = d81 ? 3 : 1;
    while (t && n < max && ++guard < 80) {
        b = read_ts(t, s);
        if (!b) return 0;
        t = b[0]; s = b[1];
        for (i = 0; i < 8 && n < max; ++i) {
            e = b + i * 32;
            if (e[2] != 0x82) continue;         /* closed PRG files only */
            d = (dskent_t *)&ents[n++];
            memcpy(d->name, e + 5, 16);
            d->track = e[3];
            d->sector = e[4];
            d->blocks = e[30] | (e[31] << 8);
        }
    }
    return n;
}

const char *disk_load(dskent_t *e, uint16_t *start, uint16_t *end)
{
    uint8_t t = e->track, s = e->sector, *b, first = 1, i, last;
    uint8_t *dst = 0;
    uint16_t guard = 0;

    while (t) {
        if (++guard > 3200) return "CADENA DEL DISCO ROTA";
        b = read_ts(t, s);
        if (!b) return e_read;
        t = b[0];
        s = b[1];
        last = t ? 255 : s;                     /* last used byte */
        i = 2;
        if (first) {
            *start = b[2] | (b[3] << 8);
            if (*start < 0x0200) return e_nofit;
            dst = (uint8_t *)*start;
            i = 4;
            first = 0;
        }
        if (last >= i) {
            if ((uint16_t)dst + (last - i + 1) > 0xC000) return e_nofit;
            memcpy(dst, b + i, last - i + 1);
            dst += last - i + 1;
        }
    }
    if (first) return e_empty;
    *end = (uint16_t)dst;
    return 0;
}
