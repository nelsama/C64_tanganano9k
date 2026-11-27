;
; crt0.s : start-up of the TN9K C64 menu cartridge (8K at $8000).
;
; The KERNAL finds "CBM80" at $8004 right after reset and jumps to the cold
; start vector before initialising anything, so the cartridge does the
; KERNAL part of the reset itself (IOINIT, RAMTAS, RESTOR, CINT), then the
; cc65 runtime (data copy, BSS clear, C stack) and calls main().
;
; run_program: called from C when a PRG has been loaded. It copies a small
; trampoline to the cassette buffer and jumps there: the trampoline hides
; the cartridge ($DE08 = 0), initialises BASIC, and returns to READY,
; typing RUN for programs loaded at $0801.
;
; ld_begin / ld_put: the loaders' byte sink. Bytes below $C000 go straight to
; RAM; bytes at $C000-$FFFF (menu RAM, I/O, KERNAL) are staged in PSRAM die 1
; at STAGE + (address - $C000) and the trampoline copies them into place,
; with the I/O banked out, before it hides the cartridge.
;
        .export     __STARTUP__ : absolute = 1
        .export     _run_program, _run_basic, _ld_begin, _ld_put, _ld_dst
        .import     _main, popax, pushax
        .import     __RAM_START__, __RAM_SIZE__, __STACKSIZE__
        .import     zerobss, copydata
        .importzp   c_sp, ptr1, ptr2, tmp1

CART_CTRL   = $DE08
TRAMP       = $033C             ; cassette buffer
DADDR_L     = $DE10
DADDR_M     = $DE11
DADDR_H     = $DE12
DDATA       = $DE13
STAGE_H     = $3E               ; staging: die 1 $3E0000-$3E3FFF
TPTR        = $FB               ; trampoline copy pointer (free zero page)

; KERNAL / BASIC entry points (stock ROMs)
IOINIT      = $FDA3
RAMTAS      = $FD50
RESTOR      = $FD15
CINT        = $FF5B
MEMTOP      = $FF99
NMIEXIT     = $FEBC             ; PLA/TAY/PLA/TAX/PLA/RTI

        .segment    "HEADER"
        .word       cold            ; $8000 cold start
        .word       warm            ; $8002 NMI (RESTORE)
        .byte       $C3, $C2, $CD, $38, $30     ; "CBM80"

        .segment    "STARTUP"
cold:   sei
        ldx         #$FF
        txs
        cld
        stx         $D016
        jsr         IOINIT
        jsr         RAMTAS
        jsr         RESTOR
        jsr         CINT
        cli
        ; cc65 runtime
        lda         #<(__RAM_START__ + __RAM_SIZE__ + __STACKSIZE__)
        sta         c_sp
        lda         #>(__RAM_START__ + __RAM_SIZE__ + __STACKSIZE__)
        sta         c_sp+1
        jsr         zerobss
        jsr         copydata
        jsr         _main
        ; main() does not return (it calls run_program); just in case:
        jmp         cold

warm:   jmp         NMIEXIT         ; RESTORE in the menu: ignored

        .segment    "BSS"
_ld_dst: .res       2               ; next load address
ld_hi:  .res        1               ; $80: bytes staged for $C000+
ld_cnt: .res        2

        .segment    "CODE"
; void ld_begin(unsigned start)
_ld_begin:
        sta         _ld_dst
        stx         _ld_dst+1
        lda         #$00
        sta         ld_hi
        rts

; unsigned char ld_put(const void *src, unsigned n): n bytes to ld_dst++;
; returns 1 when the data goes past $FFFF
_ld_put:
        sta         ld_cnt
        stx         ld_cnt+1
        jsr         popax
        sta         ptr1
        stx         ptr1+1
        lda         _ld_dst
        sta         ptr2
        lda         _ld_dst+1
        sta         ptr2+1
        ldy         #$00
        sty         tmp1            ; DADDR not set yet in this call
@lp:    lda         ld_cnt
        ora         ld_cnt+1
        beq         @done
        ldx         ptr2+1
        beq         @ovf            ; wrapped past $FFFF
        lda         (ptr1),y
        cpx         #$C0
        bcs         @hi
        sta         (ptr2),y
        bcc         @nx             ; (carry still clear)
@hi:    bit         tmp1
        bmi         @w
        pha
        lda         ptr2            ; DADDR = STAGE + (address - $C000)
        sta         DADDR_L
        txa
        sbc         #$C0            ; (carry set)
        sta         DADDR_M
        lda         #STAGE_H
        sta         DADDR_H
        lda         #$80
        sta         tmp1
        sta         ld_hi
        pla
@w:     sta         DDATA
@nx:    inc         ptr1
        bne         :+
        inc         ptr1+1
:       inc         ptr2
        bne         :+
        inc         ptr2+1
:       lda         ld_cnt
        bne         :+
        dec         ld_cnt+1
:       dec         ld_cnt
        jmp         @lp
@done:  lda         ptr2
        sta         _ld_dst
        lda         ptr2+1
        sta         _ld_dst+1
        lda         #$00
        rts
@ovf:   lda         #$01
        rts

; void run_basic(void): back to plain BASIC, nothing loaded
_run_basic:
        lda         #$00
        sta         ld_hi
        tax
        jsr         pushax          ; end = 0
        lda         #$00            ; autorun = 0

; void run_program(unsigned end, unsigned char autorun)
; end: first address after the loaded data ($2D/$2E), autorun: type RUN
; end high = 0: nothing loaded (plain BASIC)
_run_program:
        pha
        ldy         #$01
        lda         (c_sp),y
        tax                         ; end high
        dey
        lda         (c_sp),y          ; end low
        pha
        txa
        pha
        ; copy the trampoline
        ldx         #tramp_end - tramp
@cp:    lda         tramp-1,x
        sta         TRAMP-1,x
        dex
        bne         @cp
        lda         ld_hi
        sta         tr_hi - tramp + TRAMP
        pla
        sta         tr_endh - tramp + TRAMP
        pla
        sta         tr_endl - tramp + TRAMP
        pla
        sta         tr_run - tramp + TRAMP
        jmp         TRAMP

; ---------------------------------------------------------------------------
; trampoline (position independent, runs at TRAMP with the cartridge gone)
tramp:  sei
        lda         #$00            ; patched: $80 = bytes staged for $C000+
tr_hi = * - 1
        beq         tr_nohi
        ; staged bytes -> $C000..end-1 (end $0000 = up to $FFFF), read from
        ; DDATA with the I/O in, written with all RAM ($01 = $34)
        ldy         #$00
        sty         TPTR
        sty         DADDR_L
        sty         DADDR_M
        lda         #STAGE_H
        sta         DADDR_H
        lda         #$C0
        sta         TPTR+1
tr_cp:  lda         DDATA
        ldx         #$34
        stx         $01
        sta         (TPTR),y
        ldx         #$37
        stx         $01
        iny
        bne         :+
        inc         TPTR+1
:       cpy         tr_endl - tramp + TRAMP
        bne         tr_cp
        lda         TPTR+1
        cmp         tr_endh - tramp + TRAMP
        bne         tr_cp
tr_nohi: lda        #$00
        sta         CART_CTRL       ; hide the cartridge
        ldx         #$FF
        txs
        ldx         #$00            ; top of BASIC memory: $A000
        ldy         #$A0
        clc
        jsr         MEMTOP
        jsr         $E453           ; BASIC vectors
        jsr         $E3BF           ; BASIC RAM init (pointers, no NEW)
        lda         #14
        sta         $D020
        lda         #6
        sta         $D021
        lda         #$93            ; clear screen
        jsr         $FFD2
        lda         #$00            ; patched: end high
tr_endh = * - 1
        beq         tr_new          ; end high = 0: nothing loaded
        sta         $2E
        lda         #$00            ; patched: end low
tr_endl = * - 1
        sta         $2D             ; VARTAB = end of the program
        jsr         $A533           ; relink the BASIC lines
        jsr         $A660           ; CLR (variables / strings from VARTAB)
        lda         #$00            ; patched: autorun
tr_run = * - 1
        beq         tr_basic
        ldx         #$03            ; type "RUN" + RETURN
tr_kb:    lda         runtxt - tramp + TRAMP,x
        sta         $0277,x
        dex
        bpl         tr_kb
        lda         #$04
        sta         $C6
        jmp         tr_basic
        ; nothing loaded: NEW + CLR. RAMTAS cleared the zero page, so without
        ; it VARTAB ($2D) = 0 and the first BASIC line typed hangs the C64.
tr_new: jsr         $A644
tr_basic: cli
        ldx         #$FB
        txs
        jmp         $A474           ; BASIC: READY. and main loop
runtxt: .byte       "R", "U", "N", $0D
tramp_end:
