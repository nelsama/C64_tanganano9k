/* main.c : TN9K C64 menu. Lists the microSD (FAT16/FAT32, 8.3 names),
 * enters directories, loads .PRG files into RAM and runs them, and starts
 * .CRT cartridges (crt.c), and opens .D64 / .D81 images as folders of
 * programs (disk.c).
 *
 *   CRSR up/down    move          CRSR left/right  page
 *   RETURN          open / load   RUN/STOP         BASIC
 *   Joystick in port 2: up/down move, left/right page, fire = RETURN
 *   J               joystick to port 1 / port 2 (for the games), $DE0B
 *
 * Runs as a 16K cartridge, 12K used (crt0.s). RAM $C000-$CFFF is the menu's,
 * so programs are accepted up to $BFFF. */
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
#define JIFFY       (*(volatile uint8_t *)0x00A2)   /* KERNAL clock, 1/60 s */

#define MAXENT      110
#define LIST_ROW    3
#define LIST_ROWS   18

#define K_DOWN      17
#define K_UP        145
#define K_RIGHT     29
#define K_LEFT      157
#define K_RETURN    13
#define K_STOP      3

extern unsigned char k_getin(void);
extern void run_program(unsigned end, unsigned char autorun);

/* messages shared with disk.c */
const char e_nofit[] = "NO CABE: SOLO $0200-$BFFF";
const char e_read[]  = "ERROR DE LECTURA";
const char e_empty[] = "ARCHIVO VACIO";

static dirent_t ents[MAXENT];
static uint8_t  order[MAXENT];
static uint8_t  nent;
static uint32_t cur_dir;
static uint8_t  in_img;          /* the list is a disk image (dskent_t) */

/* ---------------------------------------------------------------- debug */
void dbg(const char *s)
{
    while (*s) {
        while (DBG_UART & 1) ;
        DBG_UART = *s++;
    }
}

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
static uint8_t scr(char c)              /* ASCII -> screen code */
{
    if (c >= 'a' && c <= 'z') return c - 'a' + 1;
    if (c >= 'A' && c <= 'Z') return c - 'A' + 1;
    if (c == '@') return 0;
    if (c >= 32 && c < 64) return c;
    return '.';
}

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

static void hex2(char *d, uint8_t v)
{
    static const char h[] = "0123456789ABCDEF";
    d[0] = h[v >> 4];
    d[1] = h[v & 15];
}

/* ---------------------------------------------------------------- list */
static uint8_t is_dir(uint8_t i) { return ents[i].attr & ATTR_DIR; }

static uint8_t ext_is(uint8_t i, const char *x)
{
    return memcmp(ents[i].name + 8, x, 3) == 0;
}

/* directories first, then by name (insertion sort, n <= 120) */
static void sort(void)
{
    uint8_t i, j, t;
    for (i = 0; i < nent; ++i) order[i] = i;
    for (i = 1; i < nent; ++i) {
        t = order[i];
        for (j = i; j > 0; --j) {
            uint8_t a = order[j - 1];
            int8_t d = (int8_t)(is_dir(t) ? 1 : 0) - (int8_t)(is_dir(a) ? 1 : 0);
            if (d < 0 || (d == 0 && memcmp(ents[a].name, ents[t].name, 11) <= 0)) break;
            order[j] = a;
        }
        order[j] = t;
    }
}

static void draw_entry(uint8_t row, uint8_t i, uint8_t sel)
{
    char line[41];
    uint8_t k;
    uint16_t o = (uint16_t)(row + LIST_ROW) * 40;
    dirent_t *e = &ents[i];

    memset(line, ' ', 40);
    line[40] = 0;
    if (in_img) {                   /* program of a disk image */
        dskent_t *d = (dskent_t *)e;
        if (i == 0) memcpy(line + 2, "..", 2);
        else {
            uint16_t b = d->blocks;
            for (k = 0; k < 16; ++k)
                line[2 + k] = d->name[k] == (char)0xA0 ? ' ' : d->name[k];
            for (k = 24; k >= 20; --k) { line[k] = '0' + b % 10; b /= 10; if (!b) break; }
        }
        put(row + LIST_ROW, 0, line, i ? 1 : 3);
        if (sel)
            for (k = 0; k < 40; ++k) SCREEN[o + k] |= 0x80;
        return;
    }
    memcpy(line + 2, e->name, 8);
    if (e->name[8] != ' ') { line[10] = '.'; memcpy(line + 11, e->name + 8, 3); }
    if (is_dir(i)) memcpy(line + 16, "<DIR>", 5);
    else {                          /* size in KB (shifts only: fast) */
        uint16_t b = (uint16_t)((e->size + 1023) >> 10);
        line[22] = 'K';
        for (k = 21; k >= 16; --k) { line[k] = '0' + b % 10; b /= 10; if (!b) break; }
    }
    put(row + LIST_ROW, 0, line, is_dir(i) ? 3 : (ext_is(i, "PRG") ? 1 : (ext_is(i, "CRT") ? 7 :
        (ext_is(i, "D64") || ext_is(i, "D81") ? 5 : 15))));
    if (sel)
        for (k = 0; k < 40; ++k) SCREEN[o + k] |= 0x80;
}

/* toggles the reverse video of list row 'row' (selection bar) */
static void invert(uint8_t row)
{
    uint8_t k;
    uint8_t *p = SCREEN + (uint16_t)(row + LIST_ROW) * 40;
    for (k = 0; k < 40; ++k) p[k] ^= 0x80;
}

static void draw_list(uint8_t top, uint8_t sel)
{
    uint8_t r;
    clear_rows(LIST_ROW, LIST_ROW + LIST_ROWS - 1);
    for (r = 0; r < LIST_ROWS && top + r < nent; ++r)
        draw_entry(r, order[top + r], top + r == sel);
}

/* ---------------------------------------------------------------- load */
/* loads a PRG; returns 0 and the end address, or an error message */
static const char *load_prg(dirent_t *e, uint16_t *start, uint16_t *end)
{
    uint32_t c = e->clus, left = e->size;
    uint8_t *dst = 0;
    uint16_t n, i;
    uint8_t s, first = 1;

    if (left < 3) return e_empty;
    while (left) {
        if (c < 2 || c == FAT_EOC) return "CADENA FAT CORTA";
        for (s = 0; s < fat_spc && left; ++s) {
            if (sd_read_sector(fat_clus_lba(c) + s, fat_buf)) return e_read;
            n = left > 512 ? 512 : (uint16_t)left;
            i = 0;
            if (first) {
                *start = fat_buf[0] | (fat_buf[1] << 8);
                if (*start < 0x0200 || *start + (uint32_t)e->size - 2 > 0xC000)
                    return e_nofit;
                dst = (uint8_t *)*start;
                i = 2;
                first = 0;
            }
            memcpy(dst, fat_buf + i, n - i);
            dst += n - i;
            left -= n;
        }
        c = fat_next(c);
    }
    *end = (uint16_t)dst;
    return 0;
}

/* ---------------------------------------------------------------- main */
static void show_port(void)
{
    put(0, 27, (JOYSWAP & 1) ? "JOY PUERTO 1" : "JOY PUERTO 2", 7);
}

static void header(void)
{
    VIC_BORDER = 0;
    VIC_BG = 0;
    clear_rows(0, 24);
    put(0, 0, "C64 TN9K  -  MICROSD", 13);
    show_port();
    put(22, 0, "RETURN/DISPARO CARGA   RUN/STOP BASIC", 12);
    put(23, 0, "CRSR/JOYSTICK MUEVE   J CAMBIA PUERTO", 12);
}

static uint8_t open_dir(uint32_t clus)
{
    in_img = 0;
    cur_dir = clus;
    nent = fat_readdir(clus, ents, MAXENT);
    sort();
    clear_rows(1, 1);
    put(1, 0, clus ? "DIRECTORIO" : "RAIZ", 14);
    return nent;
}

void main(void)
{
    uint8_t r, top = 0, sel = 0, k;
    char msg[36];
    const char *err;
    uint16_t start, end;

    header();
    dbg("C64 TN9K menu\r\n");
    status("INICIANDO SD...");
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
        memcpy(msg, "SIN SD (ERROR xx) TECLA REINTENTA", 34);
        hex2(msg + 14, r);
        status(msg);
        while (!(k = k_getin())) ;
        if (k == K_STOP) run_program(0, 0);
        status("INICIANDO SD...");
    }
    SPI_CTRL = 1;                       /* SCK 3.9 MHz after the init */
    r = fat_mount();
    if (r) {
        memcpy(msg, "SD SIN FAT16/32 (xx)", 21);
        hex2(msg + 17, r);
        status(msg);
        while (k_getin() != K_STOP) ;
        run_program(0, 0);
    }
    dbg("fat ok\r\n");
    err = 0;
    if (efs_pending()) {                /* EasyFlash game saved: to the SD */
        status("GUARDANDO PARTIDA...");
        err = efs_save();
        if (!err) err = "PARTIDA GUARDADA";
        dbg(err); dbg("\r\n");
    }
    open_dir(0);
    status(err ? err : (nent ? "" : "DIRECTORIO VACIO"));
    draw_list(top, sel);

    joy_last = joy_read();              /* ignore a fire held at start */
    for (;;) {
        uint8_t old_sel, old_top, full = 0;
        k = get_key();
        if (!k) continue;
        old_sel = sel;
        old_top = top;
        if (k == K_STOP) run_program(0, 0);
        if (k == 'J') { JOYSWAP ^= 1; show_port(); joy_last = joy_read(); continue; }
        if (!nent) continue;
        if (k == K_DOWN && sel + 1 < nent) ++sel;
        else if (k == K_UP && sel) --sel;
        else if (k == K_RIGHT) sel = (sel + LIST_ROWS < nent) ? sel + LIST_ROWS : nent - 1;
        else if (k == K_LEFT) sel = sel > LIST_ROWS ? sel - LIST_ROWS : 0;
        else if (k == K_RETURN) {
            dirent_t *e = &ents[order[sel]];
            full = 1;
            if (in_img) {                   /* inside a disk image */
                if (sel == 0) open_dir(cur_dir);
                else {
                    status("CARGANDO...");
                    err = disk_load((dskent_t *)e, &start, &end);
                    if (err) status(err);
                    else run_program(end, start == 0x0801);
                }
                top = sel = 0;
            } else if (e->attr & ATTR_DIR) {
                open_dir(e->clus);      /* ".." of a first-level dir: 0 = root */
                top = sel = 0;
                status(nent ? "" : "DIRECTORIO VACIO");
            } else if (ext_is(order[sel], "PRG")) {
                status("CARGANDO...");
                err = load_prg(e, &start, &end);
                if (err) {
                    status(err);
                    /* the file may have overwritten the list: reload it */
                    open_dir(cur_dir);
                } else {
                    run_program(end, start == 0x0801);
                }
            } else if (ext_is(order[sel], "CRT")) {
                status("CARGANDO CARTUCHO...");
                status(crt_run(e));             /* returns only on error */
                open_dir(cur_dir);
            } else if (ext_is(order[sel], "D64") || ext_is(order[sel], "D81")) {
                uint8_t i, is81 = ext_is(order[sel], "D81");

                nent = disk_open(e, is81, ents, MAXENT);  /* reads e->clus first */
                if (nent) {
                    in_img = 1;
                    for (i = 0; i < nent; ++i) order[i] = i;
                    clear_rows(1, 1);
                    put(1, 0, is81 ? "DISCO .D81" : "DISCO .D64", 5);
                    status(nent > 1 ? "" : "DISCO SIN PROGRAMAS");
                } else {
                    status("ERROR AL LEER EL DISCO");
                    open_dir(cur_dir);
                }
                top = sel = 0;
            } else {
                status("SOLO .PRG .CRT .D64 .D81");
            }
        }
        if (sel < top) top = sel;
        if (sel >= top + LIST_ROWS) top = sel - LIST_ROWS + 1;
        /* same page: move the bar only; otherwise redraw the page */
        if (full || top != old_top) draw_list(top, sel);
        else if (sel != old_sel) { invert(old_sel - top); invert(sel - top); }
    }
}
