/* servidor.c : SERVIDOR.PRG, lets a PC use the microSD over the UART
 * (tools/c64sd.py). The PC does all the FAT work; this side only reads and
 * writes sectors.
 *
 * Request (PC), 9 bytes:   A5 cmd n a0 a1 a2 a3 crc_hi crc_lo
 *   crc: CRC-16/XMODEM of cmd..a3. A bad or cut request is ignored in
 *   silence: the PC repeats it after a timeout, all commands may be repeated.
 * Reply:                   5A status [payload]
 *   'I'  starts the SD card. Payload: 'S' 'V' version card_type
 *   'R'  n sectors from LBA a: for each one 5A status, and with status 0
 *        its 512 bytes and the CRC-16 of the card itself (so the check goes
 *        from the card to the PC). A status not 0 ends the reply.
 *   'W'  n sectors from LBA a: for each one replies 5A 02 (go on), takes 512
 *        bytes + CRC-16, writes them, reads them back to compare and replies
 *        5A status: 0 = ok, 1 = damaged on the wire, 3 = card error. A status
 *        not 0 ends the command.
 *   'P'  replies 5A 02 (go on), takes 512 bytes + CRC-16, stores them at
 *        address a ($4000-$BE00, multiple of 256) and replies 5A status: a
 *        new version of this program
 *   'X'  n pages from $4000 to $0800 and starts them
 */
#include <stdint.h>
#include "lib/sdcard.h"

#define VERSION   2
#define SPI_CTRL  (*(volatile uint8_t *)0xDE03)
#define HW_ID     (*(volatile uint8_t *)0xDE0A)
#define SCREEN    ((uint8_t *)0x0400)
#define COLOR     ((uint8_t *)0xD800)
#define BORDER    (*(volatile uint8_t *)0xD020)
#define BG        (*(volatile uint8_t *)0xD021)
#define BUF       ((uint8_t *)0xC200)       /* 514 bytes, after the tables */
#define VMEM      (*(volatile uint8_t *)0xD018)

/* srv.s */
extern uint8_t rq[8];                       /* cmd n a0..a3 crc crc */
void srv_init(void);                        /* SEI, CRC tables */
uint8_t rx_request(void);                   /* 0 = a good one in rq */
uint8_t __fastcall__ rx_data(uint8_t *p);   /* 512 + CRC, 0 = ok */
void __fastcall__ tx(uint8_t b);
void tx_sector(void);                       /* 514 bytes from SD to UART */
uint8_t __fastcall__ sd_compare(const uint8_t *p);  /* SD data = p: 0 */
void __fastcall__ run_new(uint8_t pages);

uint8_t sd_read_begin(uint32_t sector);
void spi_deselect(void);
uint8_t __fastcall__ spi_transfer(uint8_t b);

static void text(uint8_t row, uint8_t col, const char *s, uint8_t color)
{
    uint16_t p = row * 40 + col;
    for (; *s; ++s, ++p) {
        SCREEN[p] = *s & 0x3F;
        COLOR[p] = color;
    }
}

static uint8_t start_card(void)
{
    uint8_t r;
    SPI_CTRL = 0;                           /* slow clock */
    r = sd_init();
    SPI_CTRL = 1;
    text(14, 4, r ? "TARJETA: NO RESPONDE" : "TARJETA: LISTA      ", r ? 10 : 13);
    return r;
}

static void read_sectors(void)
{
    uint8_t n = rq[1];
    uint32_t lba = *(uint32_t *)(rq + 2);

    for (; n; --n, ++lba) {
        if (sd_read_begin(lba)) {
            tx(0x5A); tx(1);
            return;
        }
        tx(0x5A); tx(0);
        tx_sector();
        spi_deselect();
        spi_transfer(0xFF);
    }
}

static void write_sectors(void)
{
    uint8_t n = rq[1], r;
    uint32_t lba = *(uint32_t *)(rq + 2);

    for (; n; --n, ++lba) {
        tx(0x5A); tx(2);
        r = rx_data(BUF);
        if (!r) {
            r = 3;
            if (!sd_write_sector(lba, BUF) && !sd_read_begin(lba)) {
                if (!sd_compare(BUF)) r = 0;
                spi_transfer(0xFF);         /* CRC of the card */
                spi_transfer(0xFF);
                spi_deselect();
                spi_transfer(0xFF);
            }
        }
        tx(0x5A); tx(r);
        if (r) return;
    }
}

void main(void)
{
    uint16_t i;
    uint8_t r;

    srv_init();
    VMEM = 0x15;                            /* capitals */
    BORDER = 6; BG = 6;
    for (i = 0; i < 1000; ++i) SCREEN[i] = 32;
    text(2, 4, "SERVIDOR DE ARCHIVOS", 1);
    text(3, 4, "--------------------", 14);
    text(6, 4, "EN EL PC EJECUTA:", 15);
    text(8, 6, "PYTHON TOOLS/C64SD.PY", 7);
    text(11, 4, "S1 PARA SALIR.", 15);
    if (HW_ID != 0x64) {
        text(14, 4, "ESTE C64 NO TIENE EL HARDWARE", 10);
        for (;;) ;
    }
    start_card();

    for (;;) {
        if (rx_request()) continue;
        BORDER = 14;
        switch (rq[0]) {
        case 0x49:
            r = start_card();
            tx(0x5A); tx(r);
            tx(0x53); tx(0x56); tx(VERSION); tx(sd_get_type());
            break;
        case 0x52:
            read_sectors();
            break;
        case 0x57:
            write_sectors();
            break;
        case 0x50:
            r = rq[3];
            if (rq[2] || r < 0x40 || r > 0xBE) break;
            tx(0x5A); tx(2);
            r = rx_data((uint8_t *)(r << 8));
            tx(0x5A); tx(r);
            break;
        case 0x58:
            tx(0x5A); tx(0);
            run_new(rq[1]);
        }
        BORDER = 6;
    }
}
