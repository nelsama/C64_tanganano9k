/* main.c : TN9K C64 menu. Lists the microSD (FAT16/FAT32, 8.3 names),
 * enters directories, loads .PRG files into RAM and runs them, and starts
 * .CRT cartridges (crt.c), and opens .D64 / .D81 images as folders of
 * programs (disk.c).
 *
 *   CRSR up/down    move          CRSR left/right  page
 *   RETURN          open / load   RUN/STOP         BASIC
 *   Joystick in port 2: up/down move, left/right page, fire = RETURN
 *   Up from the first entry: the bar in row 0 (left/right, fire = change)
 *   J, bar          joystick to port 1 / port 2 (for the games), $DE0B
 *   V, bar          PAL / NTSC: $DE0B bit 7, the FPGA restarts in the other
 *
 * Runs as a 16K cartridge (crt0.s), RAM $C000-$CFFF. A folder lists its
 * subfolders first (up to 250, kept at $5000: free RAM while the menu runs)
 * and then its files, read one page (18) at a time; both in the order of
 * the card: any number of files. */
#include <stdint.h>
#include <string.h>
#include "lib/sdcard.h"
#include "lib/spi.h"
#include "fat.h"
#include "crt.h"
#include "efsave.h"
#include "disk.h"

#define SCREEN      ((uint8_t *)0x0400)
#define COLOR       ((uint8_t *)0xD800)
#define VIC_BORDER  (*(volatile uint8_t *)0xD020)
#define VIC_BG      (*(volatile uint8_t *)0xD021)
#define DBG_UART    (*(volatile uint8_t *)0xDE09)
#define CIA1_PRA    (*(volatile uint8_t *)0xDC00)   /* joystick port 2 */
#define CIA1_PRB    (*(volatile uint8_t *)0xDC01)   /* joystick port 1 */
#define JOYSWAP     (*(volatile uint8_t *)0xDE0B)
#define PALFLAG     (*(volatile uint8_t *)0x02A6)   /* set by the KERNAL (CINT) */
#define JIFFY       (*(volatile uint8_t *)0x00A2)   /* KERNAL clock, 1/60 s */

#define LIST_ROW    3
#define LIST_ROWS   18

#define K_DOWN      17
#define K_UP        145
#define K_RIGHT     29
#define K_LEFT      157
#define K_RETURN    13
#define K_STOP      3

#define VERSION     "1.0.0"

extern unsigned char k_getin(void);
extern void run_program(unsigned end, unsigned char flags);
extern void run_basic(void);

/* messages shared with disk.c */
const char e_nofit[] = "NO CABE EN RAM";
const char e_read[]  = "ERROR DE LECTURA";
const char e_empty[] = "ARCHIVO VACIO";
static const char m_empty[] = "VACIO";
static const char m_init[]  = "INICIANDO SD...";
static const char m_load[]  = "CARGANDO...";

static dirent_t ents[LIST_ROWS + 1];   /* the page, + 1 to see if more follow */
#define MAXDIRS     250
#define dirs        ((dirent_t *)0x5000)        /* MAXDIRS x 20 bytes */
static uint8_t  ndirs;
static uint16_t top;                    /* index of the page's first entry */
static uint8_t  more;                   /* a next page exists */
static uint8_t  nent;
static uint32_t cur_dir;
static uint8_t  in_img;          /* the list is a disk image (dskent_t) */


/* ---------------------------------------------------------------- joystick */
/* port 2 as keys: first move at once, then auto-repeat after 250 ms every
 * 67 ms; fire needs a release between presses */
static uint8_t joy_last, joy_next;

static uint8_t joy_read(void)
{
    return ~((JOYSWAP & 1) ? CIA1_PRB : CIA1_PRA) & 0x1F;
}

static uint8_t joy_key(void)
{
    uint8_t j = joy_read(), k;

    if (j != joy_last) {
        joy_last = j;
        joy_next = JIFFY + 15;
    } else if (!j || (j & 0x10) || (uint8_t)(JIFFY - joy_next) & 0x80) {
        return 0;                       /* idle, fire held or not yet */
    } else {
        joy_next = JIFFY + 4;
    }
    if (j & 0x10) k = K_RETURN;
    else if (j & 0x01) k = K_UP;
    else if (j & 0x02) k = K_DOWN;
    else if (j & 0x04) k = K_LEFT;
    else if (j & 0x08) k = K_RIGHT;
    else k = 0;
    return k;
}

static uint8_t get_key(void)
{
    uint8_t k = k_getin();
    return k ? k : joy_key();
}

/* ---------------------------------------------------------------- screen */
/* ASCII (8.3 names, texts: no lower case) or PETSCII -> screen code */
#define scr(c)      ((c) & 0x3F)

static void put(uint8_t row, uint8_t col, const char *s, uint8_t color)
{
    uint16_t o = row * 40 + col;
    while (*s && col++ < 40) {
        SCREEN[o] = scr(*s++);
        COLOR[o++] = color;
    }
}

static void clear_rows(uint8_t from, uint8_t to)
{
    memset(SCREEN + from * 40, 32, (to - from + 1) * 40);
}

void status(const char *s)
{
    clear_rows(24, 24);
    put(24, 0, s, 7);
}

/* message + error code digit at the bottom right */
static void status_code(const char *s, uint8_t r)
{
    status(s);
    SCREEN[999] = '0' + r;
}

/* ---------------------------------------------------------------- list */
static uint8_t is_dir(uint8_t i) { return ents[i].attr & ATTR_DIR; }

static uint8_t ext_is(uint8_t i, const char *x)
{
    return memcmp(ents[i].name + 8, x, 3) == 0;
}

/* toggles the reverse video of n characters */
static void reverse(uint8_t *p, uint8_t n)
{
    while (n) p[--n] ^= 0x80;
}

/* the same for list row 'row' (selection bar) */
static void invert(uint8_t row)
{
    reverse(SCREEN + (uint16_t)(row + LIST_ROW) * 40, 40);
}

static void draw_entry(uint8_t i, uint8_t sel)
{
    char line[41];
    uint8_t k = 0, c = 3;           /* k: last digit of the number, 0 = none */
    uint16_t b;
    dirent_t *e = &ents[i];
    dskent_t *d = (dskent_t *)e;

    memset(line, ' ', 40);
    line[40] = 0;
    if (in_img) {                   /* program of a disk image */
        if (i == 0 && !top) memcpy(line + 2, "..", 2);
        else {
            c = 1;
            b = d->blocks;
            for (k = 0; k < 16; ++k)
                line[2 + k] = d->name[k] == (char)0xA0 ? ' ' : d->name[k];
            k = 24;
        }
    } else {
        memcpy(line + 2, e->name, 8);
        if (e->name[8] != ' ') { line[10] = '.'; memcpy(line + 11, e->name + 8, 3); }
        if (is_dir(i)) memcpy(line + 16, "<DIR>", 5);
        else {                      /* size in KB (shifts only: fast) */
            c = ext_is(i, "PRG") ? 1 : ext_is(i, "CRT") ? 7 :
                ext_is(i, "D64") || ext_is(i, "D81") ? 5 : 15;
            b = (uint16_t)((e->size + 1023) >> 10);
            line[22] = 'K';
            k = 21;
        }
    }
    if (k)
        do { line[k--] = '0' + b % 10; b /= 10; } while (b);
    put(i + LIST_ROW, 0, line, c);
    if (sel) invert(i);
}

static void draw_list(uint8_t sel)
{
    uint8_t r;
    clear_rows(LIST_ROW, LIST_ROW + LIST_ROWS - 1);
    for (r = 0; r < nent; ++r)
        draw_entry(r, r == sel);
}

/* reads the page at 'top' of the folder (subfolders, then files) or image */
static void load_page(void)
{
    static uint8_t n;
    static uint16_t f;                  /* files before the page */

    if (in_img) n = disk_page(ents, top, LIST_ROWS + 1);
    else {
        n = 0;
        f = top - ndirs;
        if (top < ndirs) {              /* subfolders, from RAM */
            n = ndirs - (uint8_t)top;
            if (n > LIST_ROWS + 1) n = LIST_ROWS + 1;
            memcpy(ents, &dirs[(uint8_t)top], n * sizeof(dirent_t));
            f = 0;
        }
        if (n <= LIST_ROWS)             /* files, from the card */
            n += fat_readdir(cur_dir, &ents[n], f, LIST_ROWS + 1 - n, 0);
    }
    more = n > LIST_ROWS;
    nent = more ? LIST_ROWS : n;
}

/* ---------------------------------------------------------------- load */
/* loads a PRG; returns 0 and the end address, or an error message */
static const char *load_prg(dirent_t *e, uint16_t *start, uint16_t *end)
{
    uint32_t c = e->clus, left = e->size;
    uint16_t n, i;
    uint8_t s, first = 1;

    if (left < 3) return e_empty;
    while (left) {
        if (c < 2 || c == FAT_EOC) return e_read;
        for (s = 0; s < fat_spc && left; ++s) {
            if (sd_read_sector(fat_clus_lba(c) + s, fat_buf)) return e_read;
            n = left > 512 ? 512 : (uint16_t)left;
            i = 0;
            if (first) {
                *start = fat_buf[0] | (fat_buf[1] << 8);
                if (*start < 0x0200) return e_nofit;
                ld_begin(*start);
                i = 2;
                first = 0;
            }
            if (ld_put(fat_buf + i, n - i)) return e_nofit;
            left -= n;
        }
        c = fat_next(c);
    }
    *end = ld_dst;
    return 0;
}

/* ---------------------------------------------------------------- LOAD */
/* KERNAL LOAD from device 8 in disk mode (crt0.s svc): the menu RAM is as
 * at the launch from the image (disk.c knows the image). Name: svc_name,
 * length $B7 (disk_find / name_set: "0:", ",S", '?', '*'). Secondary
 * address $B9 = 0: to $C3/$C4. Returns 0 ($AE/$AF = end) or 4 (FILE NOT
 * FOUND) */
uint8_t svc_name[16];

uint8_t svc_load(void)
{
    uint16_t start, end;
    dskent_t d;

    if (!disk_find(svc_name, *(uint8_t *)0xB7, &d)) return 4;
    if (*(uint8_t *)0x93) return 0;             /* VERIFY: fine */
    start = *(uint8_t *)0xB9 ? 0 : *(uint16_t *)0xC3;
    if (disk_load(&d, &start, &end)) return 4;
    *(uint16_t *)0xAE = end;
    return 0;
}

/* ---------------------------------------------------------------- main */
static uint8_t bar;                     /* 0 list, 1 video, 2 joystick port */

static void draw_bar(void)
{
    put(0, 11, PALFLAG ? " VIDEO: PAL  " : " VIDEO: NTSC ", 7);
    put(0, 26, " JOY PUERTO 2 ", 7);
    if (JOYSWAP & 1) SCREEN[38] = '1';
    if (bar) reverse(SCREEN + (bar == 1 ? 11 : 26), bar == 1 ? 13 : 14);
}

static void video(void)
{
    JOYSWAP = 0x80;
    for (;;) ;                          /* until the reset */
}

static void port(void)
{
    JOYSWAP ^= 1;
    joy_last = joy_read();              /* the fire may still be held */
}

static void header(void)
{
    VIC_BORDER = 0;
    VIC_BG = 0;
    clear_rows(0, 24);
    put(0, 0, "C64 V" VERSION, 13);
    draw_bar();
    put(22, 0, "B/START CARGA Z TECLAS X MENU", 12);
    put(23, 0, "ARRIBA: VIDEO/JOY Y+Z SALIR", 12);
}

static void open_dir(uint32_t clus)
{
    in_img = 0;
    cur_dir = clus;
    top = 0;
    ndirs = fat_readdir(clus, dirs, 0, MAXDIRS, 1);
    load_page();
    clear_rows(1, 1);
    put(1, 0, clus ? "DIRECTORIO" : "RAIZ", 14);
    status(nent ? "" : m_empty);
}

void main(void)
{
    uint8_t r, sel = 0, k;
    const char *err;
    uint16_t start, end;

    header();
    status(m_init);
    /* A card left inside a transfer (a reset during a read, or the pins
     * floating during a JTAG reload: none of them power-cycles it) may miss
     * CMD0: flush it with clocks while selected, then retry the init. */
    for (;;) {
        for (k = 0; k < 5; ++k) {
            uint16_t n;
            spi_init();
            spi_select(SPI_CS_SD);
            for (n = 0; n < 600; ++n) spi_transfer(0xFF);
            spi_deselect();
            if (!(r = sd_init())) break;
        }
        if (!r) break;
        status_code("SIN SD - TECLA REINTENTA", r);
        while (!(k = k_getin())) ;
        if (k == K_STOP) run_basic();
        status(m_init);
    }
    SPI_CTRL = 1;                       /* SCK 3.9 MHz after the init */
    r = fat_mount();
    if (r) {
        status_code("SD SIN FAT16/32", r);
        while (k_getin() != K_STOP) ;
        run_basic();
    }
    err = 0;
    if (efs_pending()) {                /* EasyFlash game saved: to the SD */
        status("GUARDANDO...");
        err = efs_save();
        if (!err) err = "PARTIDA GUARDADA";
    }
    open_dir(0);
    if (err) status(err);
    draw_list(sel);

    joy_last = joy_read();              /* ignore a fire held at start */
    for (;;) {
        uint8_t old_sel, full = 0, pg = 0;
        k = get_key();
        if (!k) continue;
        old_sel = sel;
        if (k == ' ') k = K_RETURN;         /* Start of the pad */
        if (k == K_STOP) run_basic();
        if (k == 'V') video();
        if (k == 'J') port();
        else if (bar) {
            if (k == K_RETURN) { if (bar == 1) video(); port(); }
            else if (k == K_DOWN) { bar = 0; draw_list(sel); }
            else if (k != K_UP) bar ^= 3;       /* left / right */
        } else if (k == K_UP && !sel && !top) {
            bar = 1;
            draw_list(255);                     /* no entry selected */
        } else goto list;
        draw_bar();
        continue;
list:
        if (!nent) continue;
        /* up / down in the page, then to the next / previous page;
         * left / right: page */
        if (k == K_DOWN) {
            if (sel + 1 < nent) ++sel;
            else if (more) { sel = 0; pg = 1; }
        } else if (k == K_UP) {
            if (sel) --sel;
            else if (top) { sel = LIST_ROWS - 1; pg = 2; }
        } else if (k == K_RIGHT) {
            if (more) pg = 1;
        } else if (k == K_LEFT) {
            if (top) pg = 2;
        } else if (k == K_RETURN) {
            /* e = 0 at the end: (back to) the folder cur_dir */
            uint8_t x = sel;
            dirent_t *e = &ents[x];
            full = 1;
            err = 0;
            if (in_img || ext_is(x, "PRG")) {
                if (!in_img || top || sel) {    /* (".." of an image: back) */
                    status(m_load);
                    start = 0;
                    err = in_img ? disk_load((dskent_t *)e, &start, &end)
                                 : load_prg(e, &start, &end);
                    if (!err) run_program(end, (start == 0x0801) | (in_img << 1));
                }
                e = 0;              /* the file may have overwritten the list */
            } else if (e->attr & ATTR_DIR) {
                cur_dir = e->clus;  /* ".." of a first-level dir: 0 = root */
                e = 0;
            } else if (ext_is(x, "CRT")) {
                status(m_load);
                err = crt_run(e);           /* returns only on error */
                e = 0;
            } else if (ext_is(x, "D64") || ext_is(x, "D81")) {
                disk_open(e, ext_is(x, "D81"));
                in_img = 1;
                top = sel = 0;
                load_page();
                if (nent) {
                    clear_rows(1, 1);
                    put(1, 0, "DISCO", 5);
                    status(nent > 1 ? "" : "SIN PROGRAMAS");
                } else {
                    err = e_read;
                    e = 0;
                }
            } else {
                err = "SOLO .PRG .CRT .D64 .D81";
            }
            if (!e) {
                open_dir(cur_dir);
                sel = 0;
            }
            if (err) status(err);
        }
        if (pg) {                       /* 1: next page, 2: previous */
            if (pg == 1) top += LIST_ROWS; else top -= LIST_ROWS;
            load_page();
            if (sel >= nent) sel = nent - 1;
            full = 1;
        }
        /* same page: move the bar only; otherwise redraw the page */
        if (full) draw_list(sel);
        else if (sel != old_sel) { invert(old_sel); invert(sel); }
    }
}
