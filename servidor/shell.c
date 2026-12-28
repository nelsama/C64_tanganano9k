/* shell.c : Linux-like commands over the UART (115200, any terminal).
 * After D:/Proyectos/cmd (shell for the Monitor 6502), on fs.c.
 * Built with cc65 -t none: the strings are ASCII. */
#include <stdint.h>
#include <string.h>
#include "fs.h"
#include "shell.h"

#define LINE_MAX  120
#define MAX_ARGS  8
#define HIST      4

static char    line[LINE_MAX], hist[HIST][LINE_MAX];
static uint8_t len, esc, last, greeted, hpos;
static char   *argv[MAX_ARGS];
static uint8_t argc, failed;

static void outc(char c) { tx((uint8_t)c); }
static void out(const char *s) { while (*s) tx((uint8_t)*s++); }
static void nl(void) { out("\r\n"); }

static uint8_t outnum(uint32_t n, uint8_t width)
{
    char b[11];
    uint8_t i = 10, k;
    b[10] = 0;
    do { b[--i] = '0' + (uint8_t)(n % 10); n /= 10; } while (n);
    k = 10 - i;
    for (; k < width; ++k) outc(' ');
    out(b + i);
    return k;
}

static void two(uint8_t n) { outc('0' + n / 10); outc('0' + n % 10); }

static uint8_t bad(const char *what, const char *msg)
{
    failed = 1;
    if (what) { out(what); out(": "); }
    out(msg);
    nl();
    return 1;
}

static uint8_t stop(void) { return key_waiting() == 3; }

static uint8_t break_(void)
{
    if (!stop()) return 0;
    out("^C\r\n");
    failed = 1;
    return 1;
}

static void prompt(void)
{
    out("c64:");
    out(cwdpath);
    out("$ ");
}

/* walk() that must find something; W_NONE and W_ERR are reported */
static uint8_t must(const char *p)
{
    uint8_t r = walk(p);
    if (r == W_NONE) bad(p, "no existe");
    else if (r == W_ERR) bad(p, err);
    else return r;
    return W_NONE;
}

/* -------------------------------------------------------------- commands */
static uint8_t column;

static void show(uint8_t l)
{
    uint8_t n = strlen(E.name);
    if (l) {
        if (E.attr & A_DIR) out(" <carpeta>");
        else outnum(E.size, 10);
        out("  ");
        if (E.date) {
            outnum(1980 + (E.date >> 9), 4); outc('-');
            two((uint8_t)(E.date >> 5) & 15); outc('-');
            two((uint8_t)E.date & 31); outc(' ');
            two((uint8_t)(E.time >> 11)); outc(':');
            two((uint8_t)(E.time >> 5) & 63);
        } else out("                ");
        out("  ");
    } else if (column && column + n > 74) { nl(); column = 0; }
    out(E.name);
    if (E.attr & A_DIR) { outc('/'); ++n; }
    if (l) { nl(); return; }
    column += n;
    do { outc(' '); ++column; } while (column % 26);
    if (column >= 78) { nl(); column = 0; }
}

static void cmd_ls(void)
{
    uint8_t a = 1, l = 0, r;
    uint16_t files = 0, dirs = 0;

    if (argc > 1 && same(argv[1], "-l")) { l = 1; a = 2; }
    r = must(a < argc ? argv[a] : ".");
    if (!r) return;
    column = 0;
    if (r == W_ENT && !(E.attr & A_DIR)) {
        show(1);
        return;
    }
    d_start(r == W_ENT ? E.clus : dir);
    while (next_entry()) {
        if (E.attr & 6) continue;           /* hidden, system */
        if (E.attr & A_DIR) ++dirs; else ++files;
        show(l);
        if (break_()) return;
    }
    if (column) nl();
    if (err) { bad(0, err); return; }
    if (l) {
        outnum(dirs, 0); out(" carpetas, ");
        outnum(files, 0); out(" archivos\r\n");
    }
}

static void cmd_cd(void)
{
    uint8_t r = must(argc > 1 ? argv[1] : "/");
    if (!r) return;
    if (r == W_ENT) {
        if (!(E.attr & A_DIR)) { bad(argv[1], "no es una carpeta"); return; }
        cwd = E.clus;
    } else cwd = dir;
    strcpy(cwdpath, newpath);
}

static void cmd_pwd(void) { out(cwdpath); nl(); }

static void cmd_mkdir(void)
{
    uint8_t r = walk(argv[1]);
    if (r == W_ERR) bad(argv[1], err);
    else if (r != W_NONE) bad(argv[1], "ya existe");
    else if (fs_mkdir()) bad(argv[1], err);
}

static uint8_t protected_(const char *p)
{
    return (E.attr & 5) ? bad(p, "protegido (solo lectura o de sistema)") : 0;
}

static void cmd_rmdir(void)
{
    static ent_t d;
    uint8_t r = must(argv[1]);
    if (!r) return;
    if (r == W_DIR || !(E.attr & A_DIR)) { bad(argv[1], r == W_DIR ? "no se puede borrar" : "no es una carpeta"); return; }
    if (protected_(argv[1])) return;
    if (E.clus == cwd) { bad(argv[1], "es la carpeta actual"); return; }
    d = E;
    if (fs_empty(d.clus)) { bad(argv[1], err); return; }
    E = d;
    if (fs_delete()) bad(argv[1], err);
}

static void cmd_rm(void)
{
    uint8_t i, c;
    for (i = 1; i < argc; ++i) {
        if (!(c = must(argv[i]))) continue;
        if (c == W_DIR || (E.attr & A_DIR)) { bad(argv[i], "es una carpeta: usa rmdir"); continue; }
        if (protected_(argv[i])) continue;
        out("borrar "); out(E.name); out(" ("); outnum(E.size, 0); out(" bytes)? s/n ");
        do c = get_key() | 0x20; while (c != 's' && c != 'n' && c != (3 | 0x20) && c != (13 | 0x20));
        if (c != 's') { out("no\r\n"); if (c == (3 | 0x20)) return; continue; }
        out("si\r\n");
        if (fs_delete()) { bad(argv[i], err); return; }
    }
}

/* the data of E, a sector at a time in BUF; f() != 0 stops */
static uint8_t each(uint8_t (*f)(uint16_t n))
{
    uint32_t c = E.clus, left = E.size;
    uint16_t n;
    uint8_t i;
    while (left) {
        if (c < 2 || c == EOC) return bad(E.name, "archivo danado");
        for (i = 0; i < spc && left; ++i) {
            if (rd_sector(clus_lba(c) + i, BUF)) return bad(E.name, "error de la tarjeta SD");
            n = left > 512 ? 512 : (uint16_t)left;
            left -= n;
            if (f(n)) return 1;
        }
        if (left) c = fat_get(c);
    }
    return 0;
}

static uint8_t cat_sector(uint16_t n)
{
    static uint8_t prev;
    uint8_t *p = BUF, c;
    for (; n; --n) {
        c = *p++;
        if (c == '\n') { if (prev != '\r') outc('\r'); }
        else if (c != '\r' && c != '\t' && (c < ' ' || c == 0x7F)) c = '.';
        outc(c);
        prev = c;
        if (stop()) { out("^C"); return 1; }
    }
    return 0;
}

static void cmd_cat(void)
{
    uint8_t i, r;
    for (i = 1; i < argc; ++i) {
        if (!(r = must(argv[i]))) continue;
        if (r == W_DIR || (E.attr & A_DIR)) { bad(argv[i], "es una carpeta"); continue; }
        r = each(cat_sector);
        nl();
        if (r) return;
    }
}

static uint8_t source(void)
{
    uint8_t r = must(argv[1]);
    if (!r) return 1;
    if (r == W_DIR) return bad(argv[1], "no se puede");
    return fs_take();
}

static uint8_t copy_step(void)
{
    advance();
    return stop();
}

static void cmd_cp(void)
{
    if (source()) return;
    if (Src.attr & A_DIR) { bad(argv[1], "es una carpeta: cp copia archivos"); return; }
    if (fs_target(argv[2])) { bad(argv[2], err); return; }
    if (Src.size) bar_begin((Src.size + 511) >> 9, "COPIANDO...");
    if (fs_copy(copy_step)) bad(argv[1], err);
}

static void cmd_mv(void)
{
    if (source() || (E.attr & 4 && bad(argv[1], "protegido (de sistema)"))) return;
    if (fs_target(argv[2]) || fs_move()) bad(argv[2], err);
}

static uint8_t first_;
static uint8_t run_sector(uint16_t n)
{
    if (first_) {
        first_ = 0;
        run_start = *(uint16_t *)BUF;
        if (run_start < 0x0400 || run_start + E.size - 2 > 0x10000UL)
            return bad(E.name, "no cabe en la memoria");
        run_end = run_start + (uint16_t)E.size - 2;
        stage_at(run_start - 2);            /* the address goes just before */
    }
    stage(n);
    return stop();
}

static void cmd_run(void)
{
    char *x;
    uint8_t r = must(argv[1]);
    if (!r) return;
    x = E.s83 + strlen(E.s83) - 4;
    if (r == W_DIR || (E.attr & A_DIR) || x < E.s83 || !same(x, ".PRG") || E.size < 3) {
        bad(argv[1], "solo .PRG (los .CRT y .D64, desde el menu)");
        return;
    }
    first_ = 1;
    if (each(run_sector)) { failed = 1; return; }
    out("arrancando... S1 para volver al menu\r\n");
    run_staged();
}

static void cmd_clear(void) { out("\033[2J\033[H"); }

static void cmd_exit(void)
{
    out("menu del C64\r\n");
    to_menu();
}

static void cmd_help(void);

static const struct { const char *name; void (*fn)(void); uint8_t min; const char *usage; } cmds[] = {
    { "ls",    cmd_ls,    0, "ls [-l] [ruta]         ver una carpeta" },
    { "cd",    cmd_cd,    0, "cd [carpeta]           entrar (cd .. sube)" },
    { "pwd",   cmd_pwd,   0, "pwd                    carpeta actual" },
    { "mkdir", cmd_mkdir, 1, "mkdir carpeta          crear una carpeta" },
    { "rmdir", cmd_rmdir, 1, "rmdir carpeta          borrar una carpeta vacia" },
    { "rm",    cmd_rm,    1, "rm archivo...          borrar, pide confirmar" },
    { "cp",    cmd_cp,    2, "cp origen destino      copiar un archivo" },
    { "mv",    cmd_mv,    2, "mv origen destino      mover o cambiar el nombre" },
    { "cat",   cmd_cat,   1, "cat archivo...         mostrar un texto" },
    { "run",   cmd_run,   1, "run juego.prg          cargar y arrancar" },
    { "clear", cmd_clear, 0, "clear                  limpiar el terminal" },
    { "exit",  cmd_exit,  0, "exit                   volver al menu del C64" },
    { "help",  cmd_help,  0, "help                   esta ayuda" }
};
#define NCMDS (sizeof cmds / sizeof cmds[0])

static void cmd_help(void)
{
    uint8_t i;
    for (i = 0; i < NCMDS; ++i) { out("  "); out(cmds[i].usage); nl(); }
    out("Tab completa, flecha arriba repite, Ctrl-C corta.\r\n"
        "Nombres con espacios entre comillas: \"mi juego.prg\"\r\n");
}

/* ------------------------------------------------------------------- Tab */
static char    common[NAME_LEN + 1];
static uint8_t matches, match_dir;

static void candidate(const char *name, uint8_t d, const char *pre, uint8_t list)
{
    uint8_t i;
    char a, b;
    for (i = 0; pre[i]; ++i) {
        a = name[i]; b = pre[i];
        if (a >= 'A' && a <= 'Z') a += 32;
        if (b >= 'A' && b <= 'Z') b += 32;
        if (a != b) return;
    }
    if (list) {
        out(name);
        if (d) outc('/');
        out("  ");
    } else if (!matches) {
        strcpy(common, name);
        match_dir = d;
    } else {
        for (i = 0; common[i] && name[i]; ++i) {
            a = common[i]; b = name[i];
            if (a >= 'A' && a <= 'Z') a += 32;
            if (b >= 'A' && b <= 'Z') b += 32;
            if (a != b) break;
        }
        common[i] = 0;
    }
    if (matches < 255) ++matches;
}

static void search(uint8_t is_cmd, uint8_t only_dirs, uint32_t d, const char *pre, uint8_t list)
{
    uint8_t i;
    matches = 0;
    if (is_cmd) {
        for (i = 0; i < NCMDS; ++i) candidate(cmds[i].name, 0, pre, list);
        return;
    }
    d_start(d);
    while (next_entry())
        if (!(E.attr & 6) && (!only_dirs || (E.attr & A_DIR)))
            candidate(E.name, E.attr & A_DIR, pre, list);
}

static void rub(uint8_t n) { for (; n; --n) out("\b \b"); }

static uint8_t width(const char *s)         /* characters, not UTF-8 bytes */
{
    uint8_t n = 0;
    for (; *s; ++s) if ((*s & 0xC0) != 0x80) ++n;
    return n;
}

static void complete(void)
{
    static char pre[LINE_MAX];
    uint8_t start = 0, word, i, n, q = 0, is_cmd, only_dirs, r;
    uint32_t d;

    line[len] = 0;
    for (i = 0; i < len; ++i) {             /* last word, open quote */
        if (line[i] == '"') q ^= 1;
        else if (line[i] == ' ' && !q) start = i + 1;
    }
    is_cmd = 1;
    for (i = 0; i < start; ++i) if (line[i] != ' ') is_cmd = 0;
    only_dirs = !strncmp(line, "cd ", 3) || !strncmp(line, "rmdir ", 6);
    word = start;
    if (line[word] == '"') ++word;
    strcpy(pre, line + word);
    n = 0;                                  /* folder part of the word */
    for (i = 0; pre[i]; ++i) if (pre[i] == '/') n = i + 1;
    if (!is_cmd || n) {
        is_cmd = 0;
        if (fs_begin()) return;
        r = pre[n];
        pre[n] = 0;
        i = walk(n ? pre : ".");
        pre[n] = r;
        if (i == W_ENT && (E.attr & A_DIR)) d = E.clus;
        else if (i == W_DIR) d = dir;
        else return;
    }
    search(is_cmd, only_dirs, d, pre + n, 0);
    if (!matches) return;
    i = strlen(common);
    if (matches > 1 && i <= strlen(pre + n)) {
        nl();
        search(is_cmd, only_dirs, d, pre + n, 1);
        nl();
        prompt();
        out(line);
        return;
    }
    if (word + n + i + 4 > LINE_MAX) return;
    rub(width(line + start));               /* the word again, as in the SD */
    pre[n] = 0;
    q = word > start;
    if (strchr(common, ' ')) q = 1;
    len = start;
    if (q) line[len++] = '"';
    strcpy(line + len, pre);
    strcpy(line + len + n, common);
    len += n + i;
    if (matches == 1) {
        if (match_dir) line[len++] = '/';
        else {
            if (q) line[len++] = '"';
            line[len++] = ' ';
        }
    }
    line[len] = 0;
    out(line + start);
}

/* ------------------------------------------------------------------ line */
static void split(void)
{
    char *p = line, *w;
    uint8_t q = 0;
    argc = 0;
    while (argc < MAX_ARGS) {
        while (*p == ' ') ++p;
        if (!*p) break;
        argv[argc++] = w = p;
        for (; *p && (q || *p != ' '); ++p) {
            if (*p == '"') q ^= 1;
            else *w++ = *p;
        }
        if (*p) ++p;
        *w = 0;
    }
}

static void execute(void)
{
    uint8_t i;
    static char text[33];

    strncpy(text, line, 32);
    split();
    if (!argc) return;
    failed = 0;
    show_command(text, CMD_RUN);
    if (fs_begin()) bad(0, err);
    else if (argv[0][0] == '.' && argv[0][1] == '/') {
        argv[1] = argv[0];
        argc = 2;
        cmd_run();
    } else {
        for (i = 0; i < NCMDS; ++i) if (same(argv[0], cmds[i].name)) break;
        if (i == NCMDS) bad(argv[0], "orden no encontrada (help: ayuda)");
        else if (argc <= cmds[i].min) { out("uso: "); bad(0, cmds[i].usage); }
        else cmds[i].fn();
    }
    show_command(text, failed ? CMD_ERR : CMD_OK);
}

static void recall(uint8_t up)
{
    if (up) { if (hpos == HIST || !hist[hpos][0]) return; ++hpos; }
    else { if (!hpos) return; --hpos; }
    line[len] = 0;
    rub(width(line));
    if (hpos) strcpy(line, hist[hpos - 1]); else line[0] = 0;
    len = strlen(line);
    out(line);
}

void sh_reset(void) { len = esc = 0; }

void __fastcall__ sh_char(uint8_t c)
{
    uint8_t p = last, i;

    last = c;
    if (!greeted) {
        greeted = 1;
        out("\r\nSD del C64 - help: ayuda\r\n");
        fs_begin();
        prompt();
        if (c == '\r' || c == '\n') return;
    }
    if (c == '\n' && p == '\r') return;
    if (esc) {                              /* arrows; the rest is dropped */
        if (esc == 1 && (c == '[' || c == 'O')) { esc = 2; return; }
        if (esc == 1 || c >= '@') {
            if (esc == 2 && (c == 'A' || c == 'B')) recall(c == 'A');
            esc = 0;
        }
        return;
    }
    switch (c) {
    case 27: esc = 1; return;
    case '\t': complete(); return;
    case 3:
        out("^C\r\n");
        break;
    case 8: case 127:
        if (len) {
            while (len > 1 && (line[len - 1] & 0xC0) == 0x80) --len;
            --len;
            out("\b \b");
        }
        return;
    case '\r': case '\n':
        line[len] = 0;
        nl();
        if (len) {
            if (strcmp(line, hist[0])) {
                for (i = HIST - 1; i; --i) strcpy(hist[i], hist[i - 1]);
                strcpy(hist[0], line);
            }
            execute();
        }
        break;
    default:
        if (c >= ' ' && len < LINE_MAX - 1) { line[len++] = c; outc(c); }
        return;
    }
    len = hpos = 0;
    prompt();
}
