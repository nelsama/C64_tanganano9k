/* efsave.c : EasyFlash saved games.
 *
 * The flash of a running EasyFlash cartridge is emulated in PSRAM die 1
 * (c64_cart.vhd): EAPI writes and erases go there and mark the 64K sectors
 * they touch ($DE0C/$DE0D, bit = chip * 8 + sector). They survive S1, so
 * at the next menu start those sectors are copied to EFSAVES.DAT in the
 * root of the SD card, in the slot of that game; loading the game again
 * puts them back over the image.
 *
 * EFSAVES.DAT: NSLOTS slots of SLOT_BYTES, created by the menu if missing.
 *   slot + 0    header sector: "EFS1", CRT name (32), CRT size (4 LE),
 *               count (1), sector ids (4); free slot: no "EFS1"
 *   slot + 512  saved sector i (64K) at 512 + i * 64K
 * A 64K sector of chip c, sector s, is banks 8s..8s+7 of that chip, i.e.
 * die 1 addresses bank * 16K + c * 8K (8K each, see c64_cart.vhd).
 *
 * Die 1 at META (above any image) remembers the loaded game: "EFM1",
 * CRT name (32), CRT size (4 LE).
 */
#include <stdint.h>
#include <string.h>
#include "lib/sdcard.h"
#include "fat.h"
#include "crt.h"
#include "efsave.h"

extern void status(const char *s);
extern void dbg(const char *s);

#define IO(a)       (*(volatile uint8_t *)(0xDE00 + (a)))
#define DIRTY_L     IO(0x0C)
#define DIRTY_H     IO(0x0D)
#define DADDR_L     IO(0x10)
#define DADDR_M     IO(0x11)
#define DADDR_H     IO(0x12)
#define DDATA       IO(0x13)

#define NSLOTS      16
#define NSEC        4
#define SLOT_BYTES  (512UL + NSEC * 65536UL)
#define FILE_BYTES  (NSLOTS * SLOT_BYTES)
#define META        0x3FF000UL

static const char fname[11] = { 'E','F','S','A','V','E','S',' ','D','A','T' };
static const char magic_s[4] = { 'E','F','S','1' };
static const char magic_m[4] = { 'E','F','M','1' };

static uint8_t hdr[48];         /* slot header / meta: magic, name, size, n, ids */
static dirent_t f;

/* debug: "label" + hex bytes to the UART */
static void dbgx(const char *label, const uint8_t *p, uint8_t n)
{
    static const char hx[] = "0123456789ABCDEF";
    char t[4];
    dbg(label);
    t[0] = ' '; t[3] = 0;
    while (n--) {
        t[1] = hx[*p >> 4];
        t[2] = hx[*p & 15];
        dbg(t);
        ++p;
    }
    dbg("\r\n");
}

static void daddr(uint32_t a)
{
    DADDR_L = (uint8_t)a;
    DADDR_M = (uint8_t)(a >> 8);
    DADDR_H = (uint8_t)(a >> 16);
}

/* die 1 address of 8K piece j of saved sector id (chip * 8 + sector) */
static uint32_t piece(uint8_t id, uint8_t j)
{
    return ((uint32_t)(((id & 7) << 3) | j) << 14) | ((id & 8) ? 0x2000 : 0);
}

/* reads the header of slot 'n' into hdr */
static uint8_t read_hdr(uint8_t n)
{
    uint32_t lba = fat_file_lba(f.clus, n * SLOT_BYTES);
    if (!lba || sd_read_sector(lba, fat_buf)) return 1;
    memcpy(hdr, fat_buf, sizeof(hdr));
    return 0;
}

/* the slot of hdr's game (name and size in hdr + 4), or a free one */
static uint8_t find_slot(uint8_t *slot, uint8_t want_free)
{
    uint8_t n;
    uint8_t game[36];
    memcpy(game, hdr + 4, 36);
    for (n = 0; n < NSLOTS; ++n) {
        if (read_hdr(n)) return 1;
        if (memcmp(hdr, magic_s, 4) == 0) {
            if (memcmp(hdr + 4, game, 36) == 0) { *slot = n; return 0; }
        } else if (want_free) {
            memcpy(hdr, magic_s, 4);
            memcpy(hdr + 4, game, 36);
            hdr[40] = 0;
            *slot = n;
            return 0;
        }
    }
    return 2;
}

void efs_restore(const char *name32, uint32_t crt_size)
{
    uint8_t slot, i, j, k;
    uint32_t off;

    /* remember the game in die 1 */
    memcpy(hdr, magic_m, 4);
    memcpy(hdr + 4, name32, 32);
    memcpy(hdr + 36, &crt_size, 4);
    daddr(META);
    for (i = 0; i < 40; ++i) DDATA = hdr[i];

    dbgx("efs: cargar, juego", hdr + 4, 8);
    if (fat_find_root(fname, &f)) { dbg("efs: sin EFSAVES.DAT\r\n"); return; }
    if (find_slot(&slot, 0)) { dbg("efs: sin ranura\r\n"); return; }
    hdr[47] = slot;
    dbgx("efs: ranura/n/ids", hdr + 40, 5);
    dbgx("efs: ranura", hdr + 47, 1);
    for (i = 0; i < hdr[40] && i < NSEC; ++i)
        for (j = 0; j < 8; ++j) {
            daddr(piece(hdr[41 + i], j));
            off = slot * SLOT_BYTES + 512 + ((uint32_t)i << 16) + ((uint16_t)j << 13);
            for (k = 0; k < 16; ++k)
                if (sd_sector_to_d1(fat_file_lba(f.clus, off + ((uint16_t)k << 9)))) return;
        }
}

uint8_t efs_pending(void)
{
    return DIRTY_L | DIRTY_H;
}

const char *efs_save(void)
{
    uint16_t dirty = DIRTY_L | ((uint16_t)DIRTY_H << 8), b;
    uint8_t slot, id, i, j, k, n;
    uint32_t off, lba;

    /* which game: the meta block in die 1 */
    daddr(META);
    for (i = 0; i < 40; ++i) hdr[i] = DDATA;
    if (memcmp(hdr, magic_m, 4)) { DIRTY_L = 0; return "SIN DATOS DEL JUEGO"; }

    dbg("efs: juego ok" "\r\n");
    if (fat_find_root(fname, &f)) {             /* create EFSAVES.DAT */
        uint8_t keep[40];
        status("CREANDO EFSAVES.DAT (4 MB)...");
        dbg("efs: creando" "\r\n");
        memcpy(keep, hdr, 40);
        if (fat_create_root(fname, FILE_BYTES, &f)) return "NO SE PUDO CREAR EFSAVES.DAT";
        memset(fat_buf, 0, 512);
        for (n = 0; n < NSLOTS; ++n) {
            lba = fat_file_lba(f.clus, n * SLOT_BYTES);
            if (!lba || sd_write_sector(lba, fat_buf)) return "ERROR AL ESCRIBIR LA SD";
        }
        memcpy(hdr, keep, 40);
    }
    dbg("efs: buscando ranura" "\r\n");
    if (find_slot(&slot, 1)) return "EFSAVES.DAT LLENO";
    {
        uint8_t t[3];
        t[0] = slot; t[1] = (uint8_t)dirty; t[2] = (uint8_t)(dirty >> 8);
        dbgx("efs: guardar ranura/dirty", t, 3);
        dbgx("efs: juego", hdr + 4, 8);
    }

    for (id = 0, b = 1; id < 16; ++id, b <<= 1) {
        if (!(dirty & b)) continue;
        for (i = 0; i < hdr[40] && hdr[41 + i] != id; ++i) ;
        if (i == hdr[40]) {
            if (i == NSEC) return "PARTIDA DEMASIADO GRANDE";
            hdr[41 + i] = id;
            ++hdr[40];
        }
        {
            static char m[] = "GUARDANDO SECTOR x...";
            m[17] = 'A' + id;
            status(m);
            dbg(m); dbg(" \r\n");
        }
        for (j = 0; j < 8; ++j) {
            daddr(piece(id, j));
            off = slot * SLOT_BYTES + 512 + ((uint32_t)i << 16) + ((uint16_t)j << 13);
            for (k = 0; k < 16; ++k) {
                uint16_t x;
                for (x = 0; x < 512; ++x) fat_buf[x] = DDATA;
                if (j == 0 && k == 0) dbgx("efs: datos", fat_buf, 8);
                lba = fat_file_lba(f.clus, off + ((uint16_t)k << 9));
                if (!lba || sd_write_sector(lba, fat_buf)) return "ERROR AL ESCRIBIR LA SD";
            }
        }
    }
    memset(fat_buf, 0, 512);
    memcpy(fat_buf, hdr, sizeof(hdr));
    lba = fat_file_lba(f.clus, slot * SLOT_BYTES);
    if (!lba || sd_write_sector(lba, fat_buf)) return "ERROR AL ESCRIBIR LA SD";
    DIRTY_L = 0;                                /* saved */
    return 0;
}
