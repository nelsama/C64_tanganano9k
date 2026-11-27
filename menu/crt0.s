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
        .export     __STARTUP__ : absolute = 1
        .export     _run_program
        .import     _main
        .import     __RAM_START__, __RAM_SIZE__, __STACKSIZE__
        .import     zerobss, copydata
        .importzp   c_sp

CART_CTRL   = $DE08
TRAMP       = $033C             ; cassette buffer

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
        ldx         #tramp_end - tramp - 1
@cp:    lda         tramp,x
        sta         TRAMP,x
        dex
        bpl         @cp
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
        lda         #$00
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
