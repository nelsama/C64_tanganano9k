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
; at STAGE + (address - $C000); hi_copy puts them in place (at the launch
; and after a LOAD service) from a loop in zero page, with the I/O out.
;
; KERNAL LOAD service ("disk mode", after a program started from a .D64 /
; .D81): LOAD from device 8 reads the file from that same image. The
; vector ILOAD ($0330) points to a 26-byte stub that the FPGA shows at $DFE0
; (IO2) in disk mode (segment STUB, built into c64_sys). For device 8 the
; stub turns the menu ROM on and enters svc: the game's zero page $02-$27
; and RAM $C000-$CFFF go to PSRAM die 1, the menu RAM saved at the launch
; comes back (FAT state, image directory), svc_load (main.c) loads the file
; with the usual loader, and everything is put back. Other devices: KERNAL.
;
        .export     __STARTUP__ : absolute = 1
        .export     _run_program, _run_basic, _ld_begin, _ld_put, _ld_dst
        .export     _name_set, _name_match
        .import     _main, popax, pushax, _svc_load, _svc_name
        .import     __RAM_START__, __RAM_SIZE__, __STACKSIZE__
        .import     __BSS_RUN__, __BSS_SIZE__
        .import     zerobss, copydata
        .importzp   c_sp, ptr1, ptr2, tmp1

CART_CTRL   = $DE08
TRAMP       = $033C             ; cassette buffer
DADDR_L     = $DE10
DADDR_M     = $DE11
DADDR_H     = $DE12
DDATA       = $DE13
DSKMODE     = $DE1B             ; bit 0: disk mode (stub at $DFE0)
STAGE_H     = $3E               ; staging: die 1 $3E0000-$3E3FFF
MSNAP_M     = $40               ;   $3E4000 menu RAM $C000-$CFFF at launch
GSAVE_M     = $50               ;   $3E5000 game RAM $C000-$CFFF in svc
GZP_M       = $60               ;   $3E6100 game zero page $02-$27, name
P1SAVE      = $CD00             ; game page 1 during svc (free menu RAM,
                                ; below the C stack)
SVCJ        = $BFDC             ; JMP svc_entry (segment SVCJ)
ILOAD       = $0330
KLOAD       = $F4A5             ; KERNAL LOAD after the vector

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
        inx
        stx         DSKMODE         ; disk mode off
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
ld_hs:  .res        2               ; first staged address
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
        bit         ld_hi
        bmi         :+
        lda         ptr2
        sta         ld_hs
        stx         ld_hs+1
:       lda         ptr2            ; DADDR = STAGE + (address - $C000)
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

; ---------------------------------------------------------------------------
; CBM file name patterns (disk.c). name_set(p, n): at most 16 chars, a
; "0:" prefix and a ",S" / ",P" suffix dropped. name_match(name): 1 if the
; 16-char directory name ($A0 padded) matches: '?' any char, '*' the rest
        .segment    "BSS"
nm_p:   .res        2
nm_n:   .res        1

        .segment    "CODE"
_name_set:
        cmp         #17
        bcc         :+
        lda         #16
:       sta         nm_n
        jsr         popax
        sta         ptr1
        stx         ptr1+1
        lda         nm_n
        cmp         #2
        bcc         @np
        ldy         #1
        lda         (ptr1),y
        cmp         #':'
        bne         @np
        lda         ptr1            ; skip "0:"
        clc
        adc         #2
        sta         ptr1
        bcc         :+
        inc         ptr1+1
:       dec         nm_n
        dec         nm_n
@np:    ldy         #$FF
@c:     iny                         ; cut at ','
        cpy         nm_n
        bcs         @cd
        lda         (ptr1),y
        cmp         #','
        bne         @c
        sty         nm_n
@cd:    lda         ptr1
        sta         nm_p
        lda         ptr1+1
        sta         nm_p+1
        rts

_name_match:
        sta         ptr2
        stx         ptr2+1
        lda         nm_p
        sta         ptr1
        lda         nm_p+1
        sta         ptr1+1
        ldy         #$00
@l:     cpy         nm_n
        beq         @end
        lda         (ptr1),y
        cmp         #'*'
        beq         @yes
        cmp         #'?'
        beq         @nx
        cmp         (ptr2),y
        bne         @no
@nx:    iny
        bne         @l
@end:   cpy         #16             ; whole pattern: the name must end
        beq         @yes
        lda         (ptr2),y
        cmp         #$A0
        bne         @no
@yes:   lda         #$01
        .byte       $2C             ; (BIT abs: skips the LDA #0)
@no:    lda         #$00
        ldx         #$00
        rts

; void run_basic(void): back to plain BASIC, nothing loaded
_run_basic:
        lda         #$00
        sta         ld_hi
        tax
        jsr         pushax          ; end = 0
        lda         #$00            ; autorun = 0

; void run_program(unsigned end, unsigned char flags)
; end: first address after the loaded data ($2D/$2E); flags bit 0: type
; RUN, bit 1: disk mode (KERNAL LOAD from the image). end high = 0: nothing
; loaded (plain BASIC)
_run_program:
        tax
        and         #$01
        pha                         ; autorun
        txa
        and         #$02
        beq         @nod
        lda         #$01
        sta         DSKMODE
        lda         #$08            ; last device: 8 (boots reuse $BA)
        sta         $BA
        lda         #<stub
        sta         ILOAD
        lda         #>stub
        sta         ILOAD+1
        ldy         #MSNAP_M        ; menu RAM -> die 1 (for svc)
        jsr         page_out
@nod:   ldy         #$01
        lda         (c_sp),y
        sta         $27             ; end high
        dey
        lda         (c_sp),y
        sta         $26             ; end low
        sei
        bit         ld_hi
        bpl         :+
        lda         ld_hs           ; bytes for $C000+ (the C stack goes)
        sta         $24
        lda         ld_hs+1
        sta         $25
        jsr         hi_copy
:       ldx         #tramp_end - tramp  ; copy the trampoline
@cp:    lda         tramp-1,x
        sta         TRAMP-1,x
        dex
        bne         @cp
        lda         $27
        sta         tr_endh - tramp + TRAMP
        lda         $26
        sta         tr_endl - tramp + TRAMP
        pla
        sta         tr_run - tramp + TRAMP
        jmp         TRAMP

; ---------------------------------------------------------------------------
; die 1 helpers: DADDR = $3E:Y:X; RAM $C000-$CFFF to / from die 1 $3E:Y:00
daddr:  stx         DADDR_L
        sty         DADDR_M
        lda         #STAGE_H
        sta         DADDR_H
        rts

page_out:
        jsr         page_set
@l:     lda         (ptr1),y
        sta         DDATA
        iny
        bne         @l
        inc         ptr1+1
        lda         ptr1+1
        cmp         #$D0
        bne         @l
        rts

page_in:
        jsr         page_set
@l:     lda         DDATA
        sta         (ptr1),y
        iny
        bne         @l
        inc         ptr1+1
        lda         ptr1+1
        cmp         #$D0
        bne         @l
        rts

page_set:
        ldx         #$00
        jsr         daddr
        ldy         #$00
        sty         ptr1
        lda         #$C0
        sta         ptr1+1
        rts

; ---------------------------------------------------------------------------
; KERNAL LOAD service, entered from svc_entry with the menu ROM on, $01 =
; $37, IRQs off. Out: A = 0 (ok, $AE/$AF = end) or 4 (FILE NOT FOUND)
svc:    ldx         #$00            ; game zero page + file name -> die 1
        ldy         #GZP_M+1
        jsr         daddr
        ldx         #$02
@z:     lda         $00,x
        sta         DDATA
        inx
        cpx         #$28
        bne         @z
        jsr         name_cp
        ldy         #GSAVE_M        ; game RAM $C000-$CFFF -> die 1
        jsr         page_out
        ldy         #MSNAP_M        ; menu RAM back
        jsr         page_in
        ldx         #$00            ; game page 1 (stack) -> P1SAVE: the C
@s:     lda         $0100,x         ; code needs more stack than the KERNAL
        sta         P1SAVE,x        ; LOAD, and games keep code below their
        inx                         ; stack (Sonic: decruncher $0100-$01EF)
        bne         @s
        ldx         #$26            ; the file name -> svc_name
        ldy         #GZP_M+1
        jsr         daddr
        ldx         #$00
@r:     lda         DDATA
        sta         _svc_name,x
        inx
        cpx         #16
        bne         @r
        lda         #<(__RAM_START__ + __RAM_SIZE__ + __STACKSIZE__)
        sta         c_sp
        lda         #>(__RAM_START__ + __RAM_SIZE__ + __STACKSIZE__)
        sta         c_sp+1
        jsr         _svc_load
        pha                         ; result
        beq         :+
        lda         #$00            ; error: nothing to place
        sta         ld_hi
:       lda         ld_hs
        pha
        lda         ld_hs+1
        pha
        lda         ld_hi
        pha
        tsx                         ; page 1 back, only below the stack
@pb:    lda         P1SAVE,x        ; pointer (above it: this routine's
        sta         $0100,x         ; bytes and the caller's)
        dex
        cpx         #$FF
        bne         @pb
        ldy         #GSAVE_M        ; game RAM $C000-$CFFF back
        jsr         page_in
        pla
        bpl         @nohi
        pla                         ; staged bytes: first address
        sta         $25
        pla
        sta         $24
        lda         $AE             ; end
        sta         $26
        lda         $AF
        sta         $27
        jsr         hi_copy
        jmp         @zp
@nohi:  pla
        pla
@zp:    ldx         #$00            ; game zero page back
        ldy         #GZP_M+1
        jsr         daddr
        ldx         #$02
@zr:    lda         DDATA
        sta         $00,x
        inx
        cpx         #$28
        bne         @zr
        pla                         ; result
        bne         :+
        lda         #$40            ; ST: end of file
        sta         $90
        lda         #$00
:       jmp         svc_tail

; staged bytes to their place: $24/$25 = first address (>= $C000), $26/$27
; = end ($0000: up to $FFFF). Uses the zero page $02-$23, IRQs off.
hi_copy:
        ldx         #zr_end - zr - 1
@c:     lda         zr,x
        sta         $02,x
        dex
        bpl         @c
        lda         $25             ; DADDR = STAGE + (first - $C000)
        sec
        sbc         #$C0
        tay
        ldx         $24
        jsr         daddr
        ldy         $24             ; pointer $24/$25 = page, Y = low byte
        lda         #$00
        sta         $24
        jmp         $0002

; the loop, run at $0002 (the menu ROM is gone while $01 <> $37: HIRAM = 0
; maps out a 16K cartridge): DDATA read with the I/O in ($35), written with
; all RAM ($34)
zr:
        .org        $0002
        lda         #$35
        sta         $01
zr_lp:  lda         DDATA
        dec         $01
        sta         ($24),y
        inc         $01
        iny
        bne         :+
        inc         $25
:       cpy         $26
        bne         zr_lp
        lda         $25
        cmp         $27
        bne         zr_lp
        lda         #$37            ; ROM back for the return
        sta         $01
        rts
        .reloc
zr_end:
        .assert     zr_end - zr <= $22, error, "zero-page loop too long"

; ---------------------------------------------------------------------------
; entry / exit of the service, at the end of the ROM: in ROMH ($A000+),
; visible whatever the caller's LORAM
        .segment    "SVCV"
svc_entry:                          ; from the stub
        php
        sei
        lda         $01
        pha
        lda         #$37
        sta         $01
        jmp         svc
svc_tail:                           ; A = 0 / 4, $AE/$AF = end
        tay
        pla
        sta         $01             ; caller's memory configuration
        cpy         #$01            ; C = error
        tsx
        lda         $0101,x         ; caller's P: carry = error
        and         #$FE
        adc         #$00
        sta         $0101,x
        tya
        ldx         $AE
        ldy         $AF
        jmp         stub_exit
        .assert     svc_entry >= $A000, lderror, "svc_entry must be in ROMH"
        .assert     __BSS_RUN__ + __BSS_SIZE__ <= P1SAVE, lderror, "BSS reaches P1SAVE"
        .assert     __RAM_START__ + __RAM_SIZE__ >= P1SAVE + $100, lderror, "C stack below P1SAVE"

; ---------------------------------------------------------------------------
; the ILOAD stub, shown by the FPGA at $DFE0 in disk mode (not in the ROM;
; $DF00-$DFDF is the REU)
        .segment    "SVCJ"          ; $BFDC, fixed (cart.cfg)
        jmp         svc_entry

; the file name (16 bytes at ($BB)) -> DDATA. Read with $01 = $36: in 16K
; mode LORAM = 0 maps ROML out, so a name at $8000-$9FFF (BASIC strings sit
; just below $A000) is the game's RAM, not the menu ROM; this code is in
; ROMH and stays. KERNAL and I/O are in, as for a LOAD on a real C64.
name_cp:
        dec         $01             ; $37 -> $36
        ldy         #$00
@n:     lda         ($BB),y
        sta         DDATA
        iny
        cpy         #16
        bne         @n
        inc         $01
        rts

        .segment    "STUB"
stub:   sta         $93             ; verify flag
        lda         $BA
        cmp         #$08
        beq         :+
        lda         $93
        jmp         KLOAD           ; not device 8: KERNAL
:       lda         #$01
        sta         CART_CTRL       ; menu ROM in
        jmp         SVCJ            ; fixed: the stub (FPGA logic) never
                                ; changes when the menu does
stub_exit:
        sta         CART_CTRL       ; A = 0 / 4: menu ROM out
        plp
        rts

        .segment    "CODE"
; ---------------------------------------------------------------------------
; trampoline (position independent, runs at TRAMP with the cartridge gone)
tramp:  lda         #$00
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
        bne         tr_basic        ; always (A = 4). NOT jmp: the trampoline
                                ; runs at TRAMP with the cartridge gone, a
                                ; jmp went to the ROM address ($83xx), now
                                ; RAM: random crashes, and a BRK there reset
                                ; the KERNAL vectors (ILOAD) before RUN
        ; nothing loaded: NEW + CLR. RAMTAS cleared the zero page, so without
        ; it VARTAB ($2D) = 0 and the first BASIC line typed hangs the C64.
tr_new: jsr         $A644
tr_basic: cli
        ldx         #$FB
        txs
        jmp         $A474           ; BASIC: READY. and main loop
runtxt: .byte       "R", "U", "N", $0D
tramp_end:
