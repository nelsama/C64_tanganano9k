/* fs.h : FAT16 / FAT32 for the terminal commands (fs.c) */
#ifndef FS_H
#define FS_H
#include <stdint.h>

#define NAME_LEN  100                       /* longer names: the short one */
#define PATH_LEN  160
#define EOC       0x0FFFFFFFUL
#define A_DIR     0x10

typedef struct {                            /* a place in a directory */
    uint32_t clus, lba;                     /* cluster (0: FAT16 root), sector */
    uint16_t left, off;                     /* sectors left, byte offset */
} pos_t;

typedef struct {
    uint8_t  attr, nrec;                    /* long name records before it */
    uint32_t clus, size;
    uint16_t date, time;
    pos_t    first, at;                     /* first record, the entry */
    uint8_t  raw[32];
    char     s83[13];                       /* short name */
    char     name[NAME_LEN + 1];            /* long name, UTF-8 (or s83) */
} ent_t;

extern const char *err;                     /* why the last call failed */
extern ent_t    E, Src;                     /* last entry found; source of cp, mv */
extern uint8_t  spc;
extern uint32_t root, cwd;
extern char     cwdpath[PATH_LEN];

/* result of walk(): */
#define W_NONE  0                           /* leaf does not exist (in dir) */
#define W_ENT   1                           /* E, inside dir */
#define W_DIR   2                           /* the directory dir itself ("/", "..") */
#define W_ERR   3
extern uint32_t dir;
extern char     leaf[NAME_LEN + 1], newpath[PATH_LEN];

uint8_t  fs_begin(void);                    /* fresh state, cwd again; 0 = ok */
uint8_t  walk(const char *path);
void     d_start(uint32_t clus);
uint8_t  next_entry(void);                  /* 1 = E, 0 = end (or err) */
uint8_t  find(uint32_t d, const char *name);
uint32_t clus_lba(uint32_t c);
uint32_t fat_get(uint32_t c);               /* EOC, 0 = free, 1 = error */
uint8_t  same(const char *a, const char *b);

/* 0 = ok, else err */
uint8_t  fs_delete(void);                   /* E: file or folder, with its data */
uint8_t  fs_empty(uint32_t d);              /* 0 = empty folder */
uint8_t  fs_mkdir(void);                    /* dir / leaf after walk() */
uint8_t  fs_take(void);                     /* E is the source: Src */
uint8_t  fs_target(const char *path);       /* where cp / mv put it */
uint8_t  fs_copy(uint8_t (*step)(void));    /* step() != 0: stop */
uint8_t  fs_move(void);

/* sectors, checked (servidor.c, srv.s) */
#define BUF ((uint8_t *)0xC200)             /* 514 bytes, after the CRC tables */
uint8_t  rd_sector(uint32_t lba, uint8_t *p);
uint8_t  wr_sector(uint32_t lba, const uint8_t *p);
#endif
