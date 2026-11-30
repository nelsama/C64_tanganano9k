/* fat.h : minimal read-only FAT16 / FAT32 for the TN9K C64 menu.
 * 512-byte sectors, first partition of an MBR or a "superfloppy" (no MBR).
 * 8.3 names only (long file names are skipped). */
#ifndef FAT_H
#define FAT_H
#include <stdint.h>

#define FAT_EOC     0x0FFFFFFFUL

#define ATTR_DIR    0x10

typedef struct {
    char     name[11];      /* 8.3, space padded, no dot */
    uint8_t  attr;
    uint32_t clus;          /* first cluster (0 = root of FAT16) */
    uint32_t size;
} dirent_t;

extern uint8_t fat_buf[512];    /* sector buffer, also used by the loader */
extern uint8_t fat_spc;         /* sectors per cluster */

/* 0 = ok, 1 = read error, 2 = no 55AA, 3 = not FAT16/32 */
uint8_t  fat_mount(void);
/* reads directory 'clus' (0 = root) into ents, returns the count (<= max) */
uint8_t  fat_readdir(uint32_t clus, dirent_t *ents, uint16_t skip, uint8_t max,
                     uint8_t dirs);
uint32_t fat_next(uint32_t clus);       /* FAT_EOC at the end of the chain */
uint32_t fat_clus_lba(uint32_t clus);
uint32_t fat_next_raw(uint32_t clus);   /* 0 = free, 0xFFFFFFFF = error */

/* write support (root directory only) */
uint8_t  fat_find_root(const char *name, dirent_t *e);         /* 0 = found */
uint8_t  fat_create_root(const char *name, uint32_t size, dirent_t *e);
uint32_t fat_file_lba(uint32_t clus, uint32_t off);            /* 0 = error */
uint8_t  fat_flush(void);         /* writes a changed FAT sector back */

#endif
