/* crt.h : .CRT cartridge loader (crt.c) */
#ifndef CRT_H
#define CRT_H
#include "fat.h"

/* loads the image into PSRAM die 1 and resets into it; returns only on
 * error (message for the status line) */
const char *crt_run(dirent_t *e);

/* one SD sector to PSRAM die 1 at the current DADDR ($DE10-$DE12) */
uint8_t sd_sector_to_d1(uint32_t lba);

#endif
