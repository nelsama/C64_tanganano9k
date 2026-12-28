/* shell.h : the terminal side of SERVIDOR.PRG (shell.c) */
#ifndef SHELL_H
#define SHELL_H
#include <stdint.h>

void __fastcall__ sh_char(uint8_t c);       /* a character typed */
void sh_reset(void);                        /* the PC window took over */

/* servidor.c */
uint8_t get_key(void);                      /* waits; 3 = ^C or the window */
void show_command(const char *s, uint8_t state);
#define CMD_RUN   0
#define CMD_OK    1
#define CMD_ERR   2
void bar_begin(uint32_t sectors, const char *action);   /* ASCII */
void advance(void);

/* srv.s */
void __fastcall__ tx(uint8_t b);
uint8_t key_waiting(void);                  /* the byte, 0 = none */
void __fastcall__ stage_at(uint16_t a);     /* PSRAM $3E0000 + a */
void __fastcall__ stage(uint16_t n);        /* n bytes of BUF */
extern uint16_t run_start, run_end;
void run_staged(void);                      /* do not return */
void to_menu(void);
#endif
