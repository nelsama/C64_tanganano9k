/* efsave.h : EasyFlash saved games in EFSAVES.DAT (efsave.c) */
#ifndef EFSAVE_H
#define EFSAVE_H
#include <stdint.h>

/* after loading an EasyFlash CRT into die 1: notes which game it is and
 * copies its saved sectors (if any) over the image */
void efs_restore(const char *name32, uint32_t crt_size);

/* at menu start: 1 if the last EasyFlash game wrote its flash */
uint8_t efs_pending(void);

/* saves the written sectors into EFSAVES.DAT (creating it if needed);
 * returns 0 or an error message */
const char *efs_save(void);

#endif
