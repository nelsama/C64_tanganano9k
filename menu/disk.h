/* disk.h : programs inside .D64 / .D81 disk images (disk.c) */
#ifndef DISK_H
#define DISK_H
#include <stdint.h>
#include "fat.h"

/* a directory entry of the image, in the 20 bytes of a dirent_t */
typedef struct {
    char     name[16];      /* PETSCII, padded with $A0 */
    uint8_t  track, sector; /* first sector of the file */
    uint16_t blocks;
} dskent_t;

/* opens the image file img (D64, or D81 if is_d81) */
void disk_open(dirent_t *img, uint8_t is_d81);

/* a page of its SEQ / PRG / USR files into ents (as dskent_t), index 0
 * being a ".." entry: entries skip.. (at most max); returns the count, 0 on
 * a read error */
uint8_t disk_page(dirent_t *ents, uint16_t skip, uint8_t max);

/* loads the file of entry 'e' into RAM like load_prg (main.c), at *start
 * if not 0, else at its own address; 0 = ok (start, end), else an error */
const char *disk_load(dskent_t *e, uint16_t *start, uint16_t *end);

/* the first file of the image opened last that matches name p (pn chars,
 * "0:" prefix and ",S" suffix dropped, '?' any char, '*' the rest), into
 * *d; 1 = found */
uint8_t disk_find(const uint8_t *p, uint8_t pn, dskent_t *d);

/* loader byte sink (crt0.s): RAM below $C000, bytes for $C000-$FFFF staged
 * in die 1 and moved into place by run_program; ld_put returns 1 past $FFFF */
extern uint16_t ld_dst;
void __fastcall__ ld_begin(uint16_t start);
uint8_t __fastcall__ ld_put(const uint8_t *src, uint16_t n);

#endif
