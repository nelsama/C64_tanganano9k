/* servidor.c : SERVIDOR.PRG, lets a PC use the microSD over the UART
 * (tools/c64sd.py). The PC does all the FAT work; this side only reads and
 * writes sectors.
 *
 * Anything that does not start with A5 is a person at a terminal: shell.c,
 * Linux-like commands on the C64's own FAT code (fs.c).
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
 *   'S'  as 'P', but the 512 bytes are a message for the screen (msg_t)
 *        (it waits in the PSRAM)
 *   'X'  n pages from $4000 to $0800 and starts them
 */
#include <stdint.h>
#include "lib/sdcard.h"
#include "shell.h"
#include "fs.h"

#define VERSION   4
#define SPI_CTRL  (*(volatile uint8_t *)0xDE03)
#define HW_ID     (*(volatile uint8_t *)0xDE0A)
#define SCREEN    ((uint8_t *)0x0400)
#define COLOR     ((uint8_t *)0xD800)
#define BORDER    (*(volatile uint8_t *)0xD020)
#define BG        (*(volatile uint8_t *)0xD021)
#define VMEM      (*(volatile uint8_t *)0xD018)

/* srv.s */
extern uint8_t rq[8];                       /* cmd n a0..a3 crc crc */
void srv_init(void);                        /* SEI, CRC tables */
uint8_t rx_request(void);                   /* 0 = a good one in rq, 3 = text */
extern uint8_t tbuf[256], tlen;             /* the text */
uint8_t __fastcall__ sd_take(uint8_t *p);   /* 512 + CRC from the SD: 0 = ok */
uint8_t __fastcall__ rx_data(uint8_t *p);   /* 512 + CRC, 0 = ok */
void __fastcall__ tx(uint8_t b);
void tx_sector(void);                       /* 514 bytes from SD to UART */
uint8_t __fastcall__ sd_compare(const uint8_t *p);  /* SD data = p: 0 */
void __fastcall__ run_new(uint8_t pages);

uint8_t sd_read_begin(uint32_t sector);
void spi_deselect(void);
uint8_t __fastcall__ spi_transfer(uint8_t b);

/* 'S': what the PC is doing. During a transfer the sectors are counted here,
 * so the bar moves without more messages */
typedef struct {
    uint8_t  kind;                          /* M_xxx */
    uint8_t  color;
    uint32_t sectors;                       /* M_BEGIN: total */
    char     kb[6];                         /* total KB, screen codes */
    uint8_t  pad[4];
    char     action[32], name[32];          /* screen codes, spaces */
} msg_t;
#define MSG       ((msg_t *)BUF)
#define M_INFO    0                         /* no bar */
#define M_BEGIN   1                         /* new bar, start counting */
#define M_RECV    2                         /* file received */
#define M_SENT    3                         /* file sent */
#define M_KEEP    4                         /* text only, the bar stays */

#define BAR       (SCREEN + 12 * 40 + 5)
#define BAR_LEN   30
#define KB        (SCREEN + 14 * 40 + 9)    /* last digit of the KB so far */
static uint8_t  active, odd, eighth, idle, tpos;
static uint8_t *cell;
static uint32_t total, acc;
/* screen codes of a cell filled 1/8 to 8/8 from the left */
static const uint8_t part[8] = {0x65, 0x74, 0x75, 0x61, 0xF6, 0xE7, 0xEA, 0xA0};

static void text(uint8_t row, uint8_t col, const char *s, uint8_t color)
{
    uint16_t p = row * 40 + col;
    for (; *s; ++s, ++p) {
        SCREEN[p] = *s & 0x3F;
        COLOR[p] = color;
    }
}

static void line(uint8_t row, uint8_t ch, uint8_t color)
{
    uint8_t i;
    uint8_t *s = SCREEN + row * 40;
    uint8_t *c = COLOR + row * 40;
    for (i = 0; i < 40; ++i) { s[i] = ch; c[i] = color; }
}

/* one more number on the screen, p = its last digit */
static void count(uint8_t *p)
{
    while (*p == '9') *p-- = '0';
    *p = *p == ' ' ? '1' : *p + 1;
}

static void put32(uint8_t row, const char *s, uint8_t color)
{
    uint8_t i;
    uint16_t p = row * 40 + 4;
    for (i = 0; i < 32; ++i, ++p) {
        SCREEN[p] = s[i];
        COLOR[p] = color;
    }
}

/* the empty bar; p: 6 digits of total KB, screen codes */
static void new_bar(uint32_t sectors, const char *p)
{
    uint8_t i;
    line(12, 32, 5);
    line(14, 32, 15);
    for (i = 0; i < BAR_LEN; ++i) {
        BAR[i] = 0x64;                      /* low line */
        BAR[i + (0xD800 - 0x0400)] = 13;
    }
    KB[0] = '0';
    text(14, 11, "DE", 15);
    for (i = 0; i < 6; ++i) KB[5 + i] = p[i];
    text(14, 21, "KB", 15);
    total = sectors;
    acc = 0; odd = 0; eighth = 0;
    cell = BAR;
    active = total != 0;
}

/* 32 ASCII characters to screen codes */
static char codes[32];
static void ascii(const char *s)
{
    uint8_t i, c;
    for (i = 0; i < 32; ++i) {
        c = *s ? *s++ : 32;
        codes[i] = c >= 0x60 ? c & 0x1F : c & 0x3F;
    }
}

void bar_begin(uint32_t sectors, const char *action)
{
    char n[6];
    uint8_t i = 6;
    uint32_t k = (sectors + 1) >> 1;
    do { n[--i] = '0' + (uint8_t)(k % 10); k /= 10; } while (k);
    while (i) n[--i] = 32;
    new_bar(sectors, n);
    ascii(action);
    put32(8, codes, 7);
}

void show_command(const char *s, uint8_t state)
{
    active = 0;
    if (state == CMD_RUN) {
        line(9, 32, 1); line(12, 32, 1); line(14, 32, 1);
        text(4, 4, "PC:      TERMINAL ", 13);
        COLOR[164] = COLOR[165] = COLOR[166] = 15;
    }
    put32(8, "                                ", 1);
    text(8, 4, state == CMD_RUN ? "EJECUTANDO:" : state == CMD_OK ? "COMANDO TERMINADO:" :
         "COMANDO CON ERROR:", state == CMD_RUN ? 7 : state == CMD_OK ? 13 : 10);
    ascii(s);
    put32(10, codes, 1);
}

uint8_t get_key(void)
{
    uint8_t r;
    if (tpos < tlen) return tbuf[tpos++];
    do r = rx_request(); while (r == 1 || r == 2);
    if (r == 0) return 3;                   /* the window: it asks again */
    tpos = 1;
    return tbuf[0];
}

/* three tries, checked with the CRC of the card */
uint8_t rd_sector(uint32_t lba, uint8_t *p)
{
    uint8_t n, r;
    for (n = 0; n < 3; ++n) {
        if (sd_read_begin(lba)) continue;
        r = sd_take(p);
        spi_deselect();
        spi_transfer(0xFF);
        if (!r) return 0;
    }
    return 1;
}

/* written and read back */
uint8_t wr_sector(uint32_t lba, const uint8_t *p)
{
    uint8_t n, r;
    for (n = 0; n < 3; ++n) {
        if (sd_write_sector(lba, p) || sd_read_begin(lba)) continue;
        r = sd_compare(p);
        spi_transfer(0xFF);                 /* CRC of the card */
        spi_transfer(0xFF);
        spi_deselect();
        spi_transfer(0xFF);
        if (!r) return 0;
    }
    return 1;
}

static void message(void)
{
    uint8_t k = MSG->kind;

    put32(8, MSG->action, MSG->color);
    put32(10, MSG->name, 1);
    active = 0;
    if (k == M_INFO) {
        line(12, 32, 5);
        line(14, 32, 15);
    }
    if (k == M_BEGIN) new_bar(MSG->sectors, MSG->kb);
    if (k == M_RECV) count(SCREEN + 18 * 40 + 17);
    if (k == M_SENT) count(SCREEN + 18 * 40 + 34);
}

/* a sector of the file went by */
void advance(void)
{
    if (!active) return;
    if (odd ^= 1) count(KB);
    acc += BAR_LEN * 8;
    while (acc >= total) {
        acc -= total;
        if (cell == BAR + BAR_LEN) { active = 0; return; }
        *cell = part[eighth];
        if (++eighth == 8) { eighth = 0; ++cell; }
    }
}

static uint8_t start_card(void)
{
    uint8_t r;
    SPI_CTRL = 0;                           /* slow clock */
    r = sd_init();
    SPI_CTRL = 1;
    text(3, 4, r ? "TARJETA: NO RESPONDE" : "TARJETA: LISTA      ", r ? 10 : 13);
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
        advance();                          /* not after: the PC may talk */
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
            if (wr_sector(lba, BUF)) r = 3;
        }
        if (!r) advance();                  /* before the PC goes on */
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
    line(0, 0xA0, 14);
    text(0, 10, "SERVIDOR DE ARCHIVOS", 14);
    for (i = 10; i < 30; ++i) SCREEN[i] |= 0x80;
    line(6, 0x40, 14);
    line(16, 0x40, 14);
    text(4, 4, "PC:      ESPERANDO", 15);
    text(8, 4, "ABRE LA VENTANA EN EL PC", 7);
    text(9, 4, "O UN TERMINAL EN EL PUERTO COM", 7);
    text(18, 4, "RECIBIDOS:   0", 15);
    text(18, 22, "ENVIADOS:   0", 15);
    text(22, 4, "S1: VOLVER AL MENU", 12);
    if (HW_ID != 0x64) {
        text(12, 4, "ESTE C64 NO TIENE EL HARDWARE", 10);
        for (;;) ;
    }
    start_card();

    for (;;) {
        r = rx_request();
        if (r == 3) {                       /* someone typing */
            for (tpos = 0; tpos < tlen; ) sh_char(tbuf[tpos++]);
            continue;
        }
        if (r) {
            if (r == 2 && active && ++idle == 6) {      /* ~6 s of silence */
                active = 0;
                text(8, 4, "EL PC DEJO DE RESPONDER         ", 10);
            }
            continue;
        }
        idle = 0;
        BORDER = 14;
        switch (rq[0]) {
        case 0x49:
            r = start_card();
            active = 0;
            line(8, 32, 1); line(9, 32, 1); line(10, 32, 1);
            line(12, 32, 1); line(14, 32, 1);
            sh_reset();
            text(4, 13, "CONECTADO", 13);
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
            r = rx_data(BUF);
            if (!r) {
                stage_at(rq[3] << 8);
                stage(512);
            }
            tx(0x5A); tx(r);
            break;
        case 0x53:
            tx(0x5A); tx(2);
            r = rx_data(BUF);
            if (!r) message();
            tx(0x5A); tx(r);
            break;
        case 0x58:
            tx(0x5A); tx(0);
            run_new(rq[1]);
        }
        BORDER = 6;
    }
}
