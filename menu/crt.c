/* crt.c : loads a .CRT cartridge image into PSRAM die 1 and starts it.
 *
 * The file is read as a byte stream, sector by sector (CMD17). Headers go
 * through the CPU; CHIP data goes straight from the SD card to die 1 with
 * the SPI burst of c64_io ($DE10-$DE15), up to the end of each sector.
 * Die 1 layout (c64_cart.vhd): bank b ROML at b*16K, ROMH at b*16K + 8K.
 *
 * Supported hardware types: 0 normal, 5 Ocean, 15 C64GS/System 3,
 * 19 Magic Desk, 32 EasyFlash. */
#include <stdint.h>
#include <string.h>
#include "lib/sdcard.h"
#include "lib/spi.h"
#include "fat.h"
#include "crt.h"
#include "efsave.h"

#define IO(a)       (*(volatile uint8_t *)(0xDE00 + (a)))
#define DADDR_L     IO(0x10)
#define DADDR_M     IO(0x11)
#define DADDR_H     IO(0x12)
#define BCNT_L      IO(0x14)
#define BCNT_H      IO(0x15)
#define CRTTYPE     IO(0x18)
#define CRTLINES    IO(0x19)
#define LAUNCH      IO(0x1A)
#define ST_BURST    0x08

static uint32_t clus;           /* current cluster */
static uint8_t  sec;            /* sector in the cluster */
static uint16_t left;           /* bytes left in the current sector */
static uint32_t fleft;          /* bytes left in the file */

static uint8_t sd_cmd17(uint32_t lba)
{
    uint8_t r, i;
    uint16_t n;

    if (sd_get_type() != 2) lba <<= 9;          /* SDSC: byte address */
    spi_select(SPI_CS_SD);
    spi_transfer(0xFF);
    spi_transfer(0x51);
    spi_transfer(lba >> 24);
    spi_transfer(lba >> 16);
    spi_transfer(lba >> 8);
    spi_transfer(lba);
    spi_transfer(0xFF);
    for (i = 0; i < 10; ++i)
        if ((r = spi_transfer(0xFF)) != 0xFF) break;
    if (r) return 1;
    for (n = 0; n < 5000; ++n)
        if ((r = spi_transfer(0xFF)) == 0xFE) return 0;
    return 1;
}

static void sd_end(void)
{
    spi_transfer(0xFF);                         /* CRC */
    spi_transfer(0xFF);
    spi_deselect();
    spi_transfer(0xFF);
}

/* ends the current sector: the card must send all of it (and its CRC)
 * before it accepts the next command, so the rest is read and dropped */
static void sd_drain(void)
{
    if (left) {
        while (left) { spi_receive(); --left; }
        sd_end();
    }
}

/* makes sure the stream is inside a sector with data left */
static uint8_t next_sector(void)
{
    if (left) return 0;
    if (sec == fat_spc) {
        clus = fat_next(clus);
        if (clus == FAT_EOC) return 1;
        sec = 0;
    }
    if (sd_cmd17(fat_clus_lba(clus) + sec)) return 1;
    ++sec;
    left = 512;
    return 0;
}

/* n bytes of the stream: to dst (CPU) or, with dst = 0, to die 1 */
static uint8_t stream(uint8_t *dst, uint16_t n)
{
    uint16_t k;
    while (n) {
        if (!fleft) return 1;
        if (next_sector()) return 1;
        k = n < left ? n : left;
        if (k > fleft) k = (uint16_t)fleft;
        if (dst) {
            uint16_t i;
            for (i = 0; i < k; ++i) dst[i] = spi_receive();
            dst += k;
        } else {
            BCNT_L = (uint8_t)(k - 1);
            BCNT_H = (uint8_t)((k - 1) >> 8);   /* starts the burst */
            while (SPI_STATUS & ST_BURST) ;
        }
        n -= k; left -= k; fleft -= k;
        if (!left) sd_end();
    }
    return 0;
}

static uint16_t be16(const uint8_t *p) { return ((uint16_t)p[0] << 8) | p[1]; }

/* one SD sector straight to die 1 at the current DADDR (burst) */
uint8_t sd_sector_to_d1(uint32_t lba)
{
    if (sd_cmd17(lba)) { spi_deselect(); return 1; }
    BCNT_L = 0xFF;
    BCNT_H = 0x01;                              /* 512 bytes */
    while (SPI_STATUS & ST_BURST) ;
    sd_end();
    return 0;
}

static char crt_name[32];

static const char *load(dirent_t *e)
{
    uint8_t *h = fat_buf;                       /* headers */
    uint16_t type, bank, load, size, skip;
    uint32_t a;

    clus = e->clus; sec = 0; left = 0; fleft = e->size;
    if (stream(h, 64) || memcmp(h, "C64 CARTRIDGE", 13)) return "NO ES UN CRT";
    type = be16(h + 0x16);
    memcpy(crt_name, h + 0x20, 32);
    if (type != 0 && type != 5 && type != 15 && type != 19 && type != 32)
        return "TIPO DE CRT NO SOPORTADO";
    CRTTYPE = (uint8_t)type;
    CRTLINES = (h[0x18] ? 1 : 0) | (h[0x19] ? 2 : 0);
    skip = be16(h + 0x12) - 64;                 /* header length (BE 32) */
    if (skip && stream(h + 64, skip)) return "CRT CORTO";

    while (fleft >= 16) {
        if (stream(h, 16) || memcmp(h, "CHIP", 4)) return "PAQUETE CHIP MALO";
        bank = be16(h + 10);
        load = be16(h + 12);
        size = be16(h + 14);
        a = ((uint32_t)(bank & 127) << 14) | (load == 0x8000 ? 0 : 0x2000);
        DADDR_L = (uint8_t)a;
        DADDR_M = (uint8_t)(a >> 8);
        DADDR_H = (uint8_t)(a >> 16);
        if (stream(0, size)) return "CRT CORTO";
        skip = be16(h + 6) - 16 - size;         /* packet length (BE 32) */
        while (skip) {                          /* rare: padding */
            if (stream(h, 1)) return "CRT CORTO";
            --skip;
        }
    }
    sd_drain();
    if (type == 32) efs_restore(crt_name, e->size);   /* saved games */
    LAUNCH = 1;                                 /* resets the C64 */
    for (;;) ;
}

const char *crt_run(dirent_t *e)
{
    const char *r = load(e);
    sd_drain();                                 /* stopped inside a sector */
    return r;
}
