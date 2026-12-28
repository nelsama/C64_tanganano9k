/* fs.c : FAT16 / FAT32 for the terminal commands: folders, delete, copy,
 * move. Long names are shown, accepted and kept when a file is copied or
 * moved; new names are 8.3.
 *
 * Order of the writes, for a cut at any moment: new data and its FAT chain
 * before the folder entry, the folder entry away before its chain is freed.
 * The worst left behind is space in use without a file. The exception is a
 * move between folders: a cut between its two folder writes leaves the file
 * in both. */
#include <stdint.h>
#include <string.h>
#include "fs.h"

typedef struct {
    uint32_t lba;
    uint8_t  dirty;
    uint8_t  d[512];
} buf_t;
static buf_t S, F;                          /* folders, FAT */

const char *err;
ent_t    E, Src;
uint8_t  spc;
uint32_t root, cwd, dir;
char     cwdpath[PATH_LEN] = "/";
char     leaf[NAME_LEN + 1], newpath[PATH_LEN];

static uint8_t  is32, nfats;
static uint32_t fat_lba, fatsz, root_lba, data_lba, end_lba, nclus, fsinfo, hint;
static uint16_t root_secs;
static int32_t  dfree;                      /* change of the free clusters */
static pos_t    W;
static uint8_t  recs[21][32];               /* long name records of E */
static uint8_t  put_n;                      /* records of the new entry */
static uint8_t  put[21][32];
static uint32_t to;                         /* folder for the new entry */

#define le16(p) (*(uint16_t *)(p))
#define le32(p) (*(uint32_t *)(p))

static const char e_card[] = "error de la tarjeta SD";
static const char e_name[] = "nombre no valido: usa 8 letras, punto y 3 letras";
static const char e_full[] = "la tarjeta esta llena";
static const char e_exists[] = "ya existe";

static uint8_t fail(const char *m) { err = m; return 1; }

/* --------------------------------------------------------------- sectors */
/* Every write goes through here, and only to where it belongs: a mistake (of
 * this program or of the compiler: cc65 did miscompile the loop of flush()
 * once) must not reach another part of the card. */
#define IN_FAT   0
#define IN_DIRS  1                          /* folders, FSInfo */
#define IN_DATA  2
static uint8_t safe_write(uint8_t where, uint32_t lba, const uint8_t *p)
{
    uint8_t ok = 0;
    if (where == IN_FAT) {
        if (lba >= fat_lba) if (lba < root_lba) ok = 1;
    } else if (where == IN_DIRS) {
        if (lba >= root_lba) if (lba < end_lba) ok = 1;
        if (fsinfo) if (lba == fsinfo) ok = 1;
    } else {
        if (lba >= data_lba) if (lba < end_lba) ok = 1;
    }
    if (!ok) return fail("error interno: escritura fuera de lugar, no hecha");
    if (wr_sector(lba, p)) return fail(e_card);
    return 0;
}

static uint8_t flush(buf_t *b)
{
    if (!b->dirty) return 0;
    if (b == &F) {
        if (safe_write(IN_FAT, F.lba, F.d)) return 1;
        if (nfats == 2) if (safe_write(IN_FAT, F.lba + fatsz, F.d)) return 1;
    } else if (safe_write(IN_DIRS, S.lba, S.d)) return 1;
    b->dirty = 0;
    return 0;
}

static uint8_t get(buf_t *b, uint32_t lba)
{
    if (b->lba == lba) return 0;
    if (flush(b)) return 1;
    b->lba = 0xFFFFFFFFUL;
    if (rd_sector(lba, b->d)) return fail(e_card);
    b->lba = lba;
    return 0;
}

static uint8_t sync(void)
{
    return flush(&F) || flush(&S);
}

/* ------------------------------------------------------------------- FAT */
uint32_t clus_lba(uint32_t c)
{
    return data_lba + (c - 2) * spc;
}

static uint8_t *fat_at(uint32_t c)
{
    if (c < 2 || c >= nclus) { err = "tabla FAT danada"; return 0; }
    if (get(&F, fat_lba + (is32 ? c >> 7 : c >> 8))) return 0;
    return F.d + (is32 ? ((uint8_t)c & 127) << 2 : (uint16_t)(uint8_t)c << 1);
}

uint32_t fat_get(uint32_t c)
{
    uint8_t *p = fat_at(c);
    if (!p) return 1;
    if (is32) {
        c = le32(p) & EOC;
        return c >= 0x0FFFFFF8UL ? EOC : c;
    }
    c = le16(p);
    return c >= 0xFFF8 ? EOC : c;
}

static uint8_t fat_put(uint32_t c, uint32_t v)
{
    uint8_t *p = fat_at(c);
    if (!p) return 1;
    if (is32) {
        p[3] = (p[3] & 0xF0) | ((uint8_t)(v >> 24) & 0x0F);
        memcpy(p, &v, 3);
    } else le16(p) = (uint16_t)v;
    F.dirty = 1;
    return 0;
}

/* a free cluster, 0 = none or error (err). Not marked yet */
static uint32_t find_free(void)
{
    uint32_t c = hint, n = nclus;
    uint8_t *p;

    while (n) {
        if (++c >= nclus) c = 2;
        if (!(p = fat_at(c))) return 0;
        do {                                /* the rest of this sector */
            if (is32 ? !(p[0] | p[1] | p[2] | (p[3] & 0x0F)) : !(p[0] | p[1])) {
                hint = c;
                return c;
            }
            p += is32 ? 4 : 2;
            --n;
            if (p >= F.d + 512 || !n) break;
        } while (++c < nclus);
    }
    err = e_full;
    return 0;
}

static uint8_t free_chain(uint32_t c)
{
    uint32_t n;
    while (c && c != EOC) {
        n = fat_get(c);
        if (n == 1) return 1;
        if (!n) break;                      /* already free: stop here */
        if (fat_put(c, 0)) return 1;
        ++dfree;
        c = n;
    }
    return flush(&F);
}

/* end of a command that changed the FAT: FSInfo is only a hint for others */
static uint8_t done(void)
{
    if (sync()) return 1;
    if (fsinfo && !get(&S, fsinfo) && le32(S.d) == 0x41615252UL && le32(S.d + 484) == 0x61417272UL) {
        uint32_t f = le32(S.d + 488);
        if (f < nclus) le32(S.d + 488) = f + dfree;
        le32(S.d + 492) = hint;
        S.dirty = 1;
    }
    dfree = 0;
    return flush(&S);
}

/* ----------------------------------------------------------------- mount */
static uint8_t is_bpb(void)
{
    return le16(S.d + 11) == 512 && S.d[13] && (S.d[16] == 1 || S.d[16] == 2);
}

static uint8_t mount(void)
{
    uint32_t part = 0, tot;
    uint16_t n;

    S.lba = F.lba = 0xFFFFFFFFUL;
    S.dirty = F.dirty = 0;
    dfree = 0;
    fatsz = 0;
    if (get(&S, 0)) return 1;
    if (!is_bpb()) {
        part = le32(S.d + 0x1C6);
        if (get(&S, part)) return 1;
        if (!is_bpb()) return fail("la tarjeta no es FAT16 ni FAT32");
    }
    spc = S.d[13];
    nfats = S.d[16];
    fat_lba = part + le16(S.d + 14);
    n = le16(S.d + 17);
    is32 = n == 0;
    if (is32 && (S.d[40] & 0x80)) return fail("tarjeta con una sola FAT activa");
    fatsz = le16(S.d + 22);
    if (!fatsz) fatsz = le32(S.d + 36);
    root_secs = (n + 15) >> 4;
    root_lba = fat_lba + fatsz * nfats;
    data_lba = root_lba + root_secs;
    tot = le16(S.d + 19);
    if (!tot) tot = le32(S.d + 32);
    nclus = (part + tot - data_lba) / spc + 2;
    if (!is32 && nclus < 4087) return fail("FAT12 no se admite");
    tot = fatsz << (is32 ? 7 : 8);
    if (nclus > tot) nclus = tot;
    end_lba = data_lba + (nclus - 2) * spc;
    root = is32 ? le32(S.d + 44) : 0;
    n = is32 ? le16(S.d + 48) : 0;
    fsinfo = n && n != 0xFFFF ? part + n : 0;
    hint = 1;
    if (fsinfo) {
        if (get(&S, fsinfo)) return 1;
        tot = le32(S.d + 492);
        if (le32(S.d) == 0x41615252UL && tot >= 2 && tot < nclus) hint = tot;
    }
    return 0;
}

/* --------------------------------------------------------------- folders */
void d_start(uint32_t c)
{
    W.clus = c;
    W.off = 0;
    if (c) { W.lba = clus_lba(c); W.left = spc; }
    else   { W.lba = root_lba; W.left = root_secs; }
}

/* the record at W, 0 = end of the folder or error (err) */
static uint8_t *d_cur(void)
{
    uint32_t n;
    if (!W.left) {
        if (!W.clus) return 0;
        n = fat_get(W.clus);
        if (n == EOC) return 0;
        if (n < 2) { if (!err) err = "tabla FAT danada"; return 0; }
        W.clus = n;
        W.lba = clus_lba(n);
        W.left = spc;
    }
    if (get(&S, W.lba)) return 0;
    return S.d + W.off;
}

static void d_adv(void)
{
    if ((W.off += 32) == 512) { W.off = 0; ++W.lba; --W.left; }
}

static uint8_t up(uint8_t c) { return c >= 'a' && c <= 'z' ? c - 32 : c; }

uint8_t same(const char *a, const char *b)
{
    while (*a && up(*a) == up(*b)) { ++a; ++b; }
    return up(*a) == up(*b);
}

static uint16_t ucs[NAME_LEN + 1];
static const uint8_t at13[13] = {1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30};

static void short_name(void)
{
    uint8_t i, c, n = 0, low = E.raw[12];
    for (i = 0; i < 11; ++i) {
        c = E.raw[i];
        if (i == 8) { if (E.raw[8] == ' ') break; E.s83[n++] = '.'; }
        if (c == ' ') continue;
        if (c >= 0x80 || c < 32) c = '?';
        if ((low & (i < 8 ? 8 : 16)) && c >= 'A' && c <= 'Z') c += 32;
        E.s83[n++] = c;
    }
    E.s83[n] = 0;
}

static uint8_t long_name(void)
{
    uint8_t n = 0;
    uint16_t *p = ucs, c;
    while ((c = *p++) != 0) {
        if (n > NAME_LEN - 3) return 0;
        if (c < 0x80) E.name[n++] = (char)c;
        else if (c < 0x800) {
            E.name[n++] = 0xC0 | (uint8_t)(c >> 6);
            E.name[n++] = 0x80 | ((uint8_t)c & 0x3F);
        } else {
            E.name[n++] = 0xE0 | (uint8_t)(c >> 12);
            E.name[n++] = 0x80 | ((uint8_t)(c >> 6) & 0x3F);
            E.name[n++] = 0x80 | ((uint8_t)c & 0x3F);
        }
    }
    E.name[n] = 0;
    return n;
}

uint8_t next_entry(void)
{
    uint8_t *p, i, k, sum, lsum = 0, seq = 0, big = 0;
    uint16_t c;

    E.nrec = 0;
    err = 0;
    for (;; d_adv()) {
        p = d_cur();
        if (!p || !p[0]) return 0;
        if (p[0] == 0xE5) { E.nrec = seq = 0; continue; }
        if ((p[11] & 0x3F) == 0x0F) {
            k = p[0] & 0x1F;
            if (p[0] & 0x40) {
                E.first = W; E.nrec = 0; lsum = p[13];
                big = k > (NAME_LEN + 12) / 13;
                memset(ucs, 0, sizeof ucs);
            } else if (k + 1 != seq || p[13] != lsum) k = 0;
            seq = k;
            if (!k || k > 20) { E.nrec = seq = 0; continue; }
            memcpy(recs[E.nrec++], p, 32);
            --k;
            if (!big) for (i = 0; i < 13; ++i) {
                c = le16(p + at13[i]);
                if (!c) break;
                if (k * 13 + i < NAME_LEN) ucs[k * 13 + i] = c;
                else big = 1;
            }
            continue;
        }
        if ((p[11] & 0x08) || p[0] == '.') { E.nrec = seq = 0; continue; }
        break;
    }
    memcpy(E.raw, p, 32);
    for (sum = i = 0; i < 11; ++i) sum = (uint8_t)((sum >> 1) | (sum << 7)) + p[i];
    if (seq != 1 || sum != lsum) E.nrec = 0;
    E.at = W;
    if (!E.nrec) E.first = W;
    E.attr = p[11];
    E.clus = le16(p + 26) | (is32 ? (uint32_t)le16(p + 20) << 16 : 0);
    E.size = le32(p + 28);
    E.time = le16(p + 22);
    E.date = le16(p + 24);
    short_name();
    if (!E.nrec || big || !long_name()) strcpy(E.name, E.s83);
    d_adv();
    return 1;
}

uint8_t find(uint32_t d, const char *name)
{
    d_start(d);
    while (next_entry())
        if (same(E.name, name) || same(E.s83, name)) return 1;
    return 0;
}

static uint32_t parent(uint32_t d)
{
    uint32_t c;
    if (d == root || get(&S, clus_lba(d))) return root;
    c = le16(S.d + 32 + 26) | (is32 ? (uint32_t)le16(S.d + 32 + 20) << 16 : 0);
    return c ? c : root;
}

uint8_t walk(const char *p)
{
    uint8_t n, r = W_DIR;
    char *q;

    err = 0;
    dir = cwd;
    strcpy(newpath, cwdpath);
    if (*p == '/') { dir = root; newpath[1] = 0; }
    for (;;) {
        while (*p == '/') ++p;
        if (!*p) return r;
        if (r == W_ENT) {                   /* one more name: enter E */
            if (!(E.attr & A_DIR)) { err = "no es una carpeta"; return W_ERR; }
            dir = E.clus;
        }
        for (n = 0; *p && *p != '/'; ++p) {
            if (n == NAME_LEN) { err = "nombre demasiado largo"; return W_ERR; }
            leaf[n++] = *p;
        }
        leaf[n] = 0;
        if (n == 1 && leaf[0] == '.') { if (r == W_ENT) r = W_DIR; continue; }
        if (n == 2 && leaf[0] == '.' && leaf[1] == '.') {
            dir = parent(dir);
            if (err) return W_ERR;
            r = W_DIR;
            for (q = newpath + strlen(newpath); q > newpath && *q != '/'; --q) ;
            if (q == newpath) ++q;
            *q = 0;
            continue;
        }
        if (find(dir, leaf)) {
            r = W_ENT;
            n = strlen(newpath);
            if (n + strlen(E.name) + 2 > PATH_LEN) { err = "ruta demasiado larga"; return W_ERR; }
            if (n > 1) newpath[n++] = '/';
            strcpy(newpath + n, E.name);
            continue;
        }
        if (err) return W_ERR;
        while (*p == '/') ++p;
        if (!*p) return W_NONE;
        err = "no existe";
        return W_ERR;
    }
}

uint8_t fs_begin(void)
{
    uint8_t r;
    err = 0;
    if (mount()) return 1;
    cwd = root;
    memcpy(newpath, cwdpath, PATH_LEN);
    cwdpath[0] = '/'; cwdpath[1] = 0;
    if (newpath[1]) {                       /* the PC may have changed it */
        static char t[PATH_LEN];
        strcpy(t, newpath);
        r = walk(t);
        if (r == W_ENT && (E.attr & A_DIR)) {
            cwd = E.clus;
            strcpy(cwdpath, t);
        }
        err = 0;
    }
    return 0;
}

/* --------------------------------------------------------------- changes */
/* put_n records of put[] as a new entry of the folder 'to' */
static uint32_t slot_lba[22];
static uint16_t slot_off[22];

static uint8_t zero_cluster(uint32_t c)     /* sector 0 stays in S, clean */
{
    uint8_t i = spc;
    if (sync()) return 1;
    memset(S.d, 0, 512);
    do {
        S.lba = clus_lba(c) + --i;
        S.dirty = 1;
        if (flush(&S)) return 1;
    } while (i);
    return 0;
}

static uint8_t insert(void)
{
    uint8_t run, end, *p;
    uint32_t c, last;

again:
    run = end = 0;
    err = 0;
    d_start(to);
    while ((p = d_cur()) != 0) {
        if (end || !p[0]) end = 1;
        else if (p[0] != 0xE5) { run = 0; d_adv(); continue; }
        slot_lba[run] = W.lba;
        slot_off[run] = W.off;
        ++run;
        if (run == put_n + end) goto place; /* with room for the new end */
        d_adv();
    }
    if (err) return 1;
    if (run < put_n) {                      /* one more cluster, empty */
        if (!W.clus) return fail("la carpeta principal esta llena");
        last = W.clus;
        if (!(c = find_free())) return 1;
        if (zero_cluster(c) || fat_put(c, EOC) || flush(&F)) return 1;
        if (fat_put(last, c) || flush(&F)) return 1;
        --dfree;
        goto again;
    }
    end = 0;
place:
    if (end) {
        if (get(&S, slot_lba[put_n])) return 1;
        memset(S.d + slot_off[put_n], 0, 32);
        S.dirty = 1;
    }
    for (run = put_n; run--; ) {            /* backwards: the visible last */
        if (get(&S, slot_lba[run])) return 1;
        memcpy(S.d + slot_off[run], put[run], 32);
        S.dirty = 1;
    }
    return flush(&S);
}

static uint8_t erase(pos_t *at, uint8_t n)  /* n records deleted */
{
    uint8_t *p;
    W = *at;
    for (; n; --n) {
        if (!(p = d_cur())) return fail(e_card);
        p[0] = 0xE5;
        S.dirty = 1;
        d_adv();
    }
    return flush(&S);
}

static uint8_t name83(const char *s, uint8_t *raw)
{
    uint8_t n = 0, c, lim = 8;
    memset(raw, ' ', 11);
    if (*s == '.' || !*s) return fail(e_name);
    for (; (c = up(*s)) != 0; ++s) {
        if (c == '.') {
            if (lim == 11 || !s[1]) return fail(e_name);
            n = 8; lim = 11;
            continue;
        }
        if (n == lim || c <= ' ' || c >= 0x7F || strchr("\"*+,/:;<=>?[\\]|", c)) return fail(e_name);
        raw[n++] = c;
    }
    return 0;
}

uint8_t fs_delete(void)
{
    if (erase(&E.first, E.nrec + 1)) return 1;
    if (free_chain(E.clus)) return 1;
    return done();
}

uint8_t fs_empty(uint32_t d)
{
    uint8_t *p;
    err = 0;
    d_start(d);
    while ((p = d_cur()) != 0 && p[0]) {
        if (p[0] != 0xE5 && (p[11] & 0x3F) != 0x0F && p[0] != '.')
            return fail("la carpeta no esta vacia");
        d_adv();
    }
    return err != 0;
}

static void new_entry(uint8_t attr, uint32_t c)
{
    put[0][11] = attr;
    le16(put[0] + 16) = le16(put[0] + 18) = le16(put[0] + 24) = 0x5C21;     /* 2026-01-01 */
    le16(put[0] + 20) = c >> 16;
    le16(put[0] + 26) = (uint16_t)c;
}

uint8_t fs_mkdir(void)
{
    uint32_t c;

    memset(put[0], 0, 32);
    if (name83(leaf, put[0])) return 1;
    if (!(c = find_free()) || zero_cluster(c)) return 1;
    put_n = 1;
    new_entry(A_DIR, c);
    memcpy(S.d, put[0], 32);                /* "." and ".." */
    memset(S.d, ' ', 11);
    S.d[0] = '.';
    memcpy(S.d + 32, S.d, 32);
    S.d[33] = '.';
    {
        uint32_t u = dir == root ? 0 : dir;
        le16(S.d + 32 + 20) = u >> 16;
        le16(S.d + 32 + 26) = (uint16_t)u;
    }
    S.dirty = 1;
    if (flush(&S) || fat_put(c, EOC) || flush(&F)) return 1;
    --dfree;
    to = dir;
    if (insert()) {                         /* give the cluster back */
        const char *e = err;
        free_chain(c);
        done();
        err = e;
        return 1;
    }
    return done();
}

uint8_t fs_take(void)
{
    Src = E;
    put_n = E.nrec + 1;
    memcpy(put, recs, sizeof put);
    memcpy(put[E.nrec], E.raw, 32);
    return 0;
}

static uint32_t from;                       /* folder of Src */

uint8_t fs_target(const char *path)
{
    uint8_t r;

    from = dir;
    r = walk(path);
    if (r == W_ERR) return 1;
    if (r == W_NONE) {                      /* a new name */
        to = dir;
        memcpy(put[0], Src.raw, 32);
        put[0][12] &= ~0x18;
        put_n = 1;
        return name83(leaf, put[0]);
    }
    if (r == W_ENT) {
        if (!(E.attr & A_DIR)) return fail(e_exists);
        to = E.clus;
    } else to = dir;
    if (find(to, Src.name) || find(to, Src.s83)) return fail(e_exists);
    return err != 0;
}

uint8_t fs_copy(uint8_t (*step)(void))
{
    uint32_t left = (Src.size + 511) >> 9, s = Src.clus, first = 0, prev = 0, c, a, b;
    uint8_t i;
    const char *e;

    while (left) {
        if (s < 2 || s == EOC) { err = "archivo danado"; goto undo; }
        if (!(c = find_free())) goto undo;
        a = clus_lba(s);
        b = clus_lba(c);
        for (i = 0; i < spc && left; ++i, --left) {
            if (step()) { err = "cancelado"; goto undo; }
            if (rd_sector(a + i, BUF)) { err = e_card; goto undo; }
            if (safe_write(IN_DATA, b + i, BUF)) goto undo;
        }
        if (fat_put(c, EOC)) goto undo;
        --dfree;
        if (!first) first = c;
        else if (fat_put(prev, c)) goto undo;
        prev = c;
        s = fat_get(s);
    }
    if (flush(&F)) goto undo;
    i = put_n - 1;
    le16(put[i] + 20) = first >> 16;
    le16(put[i] + 26) = (uint16_t)first;
    if (!insert()) return done();
undo:
    e = err;
    err = 0;
    if (first) free_chain(first);
    done();
    err = e;
    return 1;
}

uint8_t fs_move(void)
{
    uint32_t c;
    uint8_t *p;

    if (Src.attr & A_DIR) {                 /* not into itself */
        for (c = to; ; c = parent(c)) {
            if (c == Src.clus) return fail("no se puede mover dentro de si misma");
            if (c == root) break;
            if (err) return 1;
        }
    }
    if (to == from && put_n == 1) {         /* rename: one record */
        W = Src.at;
        if (!(p = d_cur())) return fail(e_card);
        memcpy(p, put[0], 13);
        S.dirty = 1;
        if (flush(&S)) return 1;
        return Src.nrec ? erase(&Src.first, Src.nrec) : 0;
    }
    if (insert()) return 1;
    if (Src.attr & A_DIR) {                 /* its ".." */
        if (get(&S, clus_lba(Src.clus))) return 1;
        c = to == root ? 0 : to;
        le16(S.d + 32 + 20) = c >> 16;
        le16(S.d + 32 + 26) = (uint16_t)c;
        S.dirty = 1;
    }
    if (erase(&Src.first, Src.nrec + 1)) return 1;
    return done();
}
