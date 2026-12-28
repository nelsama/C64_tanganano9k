; srv.s : UART and SD byte loops of SERVIDOR.PRG (see servidor.c)
; The UART holds one received byte: it must be read within 87 us (~88 CPU
; cycles). The receive loop takes 53, so even with a VIC bad line (43 cycles
; stolen every 504) it keeps up and the screen can stay on.
        .export _srv_init, _rx_request, _rx_data, _tx, _tx_sector, _run_new, _sd_compare
        .export _sd_write_block, _sd_read_block, _sd_take, _tbuf, _tlen
        .export _key_waiting, _stage_at, _stage, _run_staged, _to_menu
        .export _run_start, _run_end
        .export _rq
        .importzp ptr1, tmp1

SPI_RX  = $DE00
SPI_TX  = $DE01
SPI_ST  = $DE02
UART    = $DE09                 ; W: send. R: bit 7 received, bit 0 sending
UART_RX = $DE0E

tlo     = $C000                 ; CRC-16/XMODEM tables
thi     = $C100

crcl    = $FB                   ; free zero page of BASIC / KERNAL
crch    = $FC
tmo     = $FD                   ; and $FE

        .bss
_rq:    .res 8
_tbuf:  .res 256
_tlen:  .res 1
_run_start: .res 2
_run_end:   .res 2

        .code
.proc _srv_init
        sei
        cld
        ldx     #0
@byte:  lda     #0
        sta     crcl
        txa
        ldy     #8
@bit:   asl     crcl            ; crc in A (high) : crcl
        rol     a
        bcc     @next
        eor     #$10
        pha
        lda     crcl
        eor     #$21
        sta     crcl
        pla
@next:  dey
        bne     @bit
        sta     thi,x
        lda     crcl
        sta     tlo,x
        inx
        bne     @byte
        rts
.endproc

; receives from (ptr1),y up to the end of page number tmp1 (counted from the
; start), with the CRC over everything. Z = 1, A = 0: CRC right.
; A silence of ~140 ms gives it up (A = 1).
.proc receive
        lda     #0
        sta     crcl
        sta     crch
@byte:  lda     #0
        sta     tmo
        lda     #$D8
        sta     tmo+1
@wait:  lda     UART
        bmi     @got
        inc     tmo
        bne     @wait
        inc     tmo+1
        bne     @wait
        lda     #1
        rts
@got:   lda     UART_RX
        sta     (ptr1),y
        eor     crch
        tax
        lda     crcl
        eor     thi,x
        sta     crch
        lda     tlo,x
        sta     crcl
        iny
        bne     @byte
        inc     ptr1+1
        dec     tmp1
        bne     @byte
        lda     crcl
        ora     crch
        beq     @ok
        lda     #1
@ok:    rts
.endproc

; uint8_t rx_request(void) : waits for $A5 and takes the 8 bytes after it.
; 0 = ok, 1 = damaged, 2 = nothing arrived in ~1 s, 3 = text: _tlen bytes
; in _tbuf, up to a silence of ~3 ms (an arrow key, something pasted)
.proc _rx_request
        lda     #<(_rq - 248)
        sta     ptr1
        lda     #>(_rq - 248)
        sta     ptr1+1
        ldy     #1
        sty     tmp1
        ldy     #248
        lda     #0
        sta     tmo
        sta     tmo+1
@sync:  lda     UART
        bmi     @got
        inc     tmo
        bne     @sync
        inc     tmo+1
        bne     @sync
        lda     #2
        ldx     #0
        rts
@got:
        lda     UART_RX
        cmp     #$A5
        beq     @req
        ldy     #0
@text:  sta     _tbuf,y
        iny
        ldx     #0
@next:  bit     UART
        bmi     @more
        inx
        bne     @next
@end:   sty     _tlen
        lda     #3
        ldx     #0
        rts
@more:  lda     UART_RX
        cpy     #255
        bne     @text
        beq     @end
@req:
        jsr     receive
        ldx     #0
        rts
.endproc

; uint8_t rx_data(uint8_t *p) : 512 bytes at p. The two CRC bytes that follow
; go to p + 512
.proc _rx_data
        sec
        sbc     #254            ; p - 254, y = 254: 514 bytes to go
        sta     ptr1
        txa
        sbc     #0
        sta     ptr1+1
        lda     #3
        sta     tmp1
        ldy     #254
        jsr     receive
        ldx     #0
        rts
.endproc

; void tx(uint8_t b)
.proc _tx
        tax
@wait:  lda     UART
        lsr     a
        bcs     @wait
        stx     UART
        rts
.endproc

; void tx_sector(void) : after sd_read_begin, 512 bytes and the CRC-16 the
; card sends after them, from the SD to the UART
.proc _tx_sector
        lda     #3
        sta     tmp1
        ldy     #254            ; 2 + 256 + 256
@byte:  lda     #$FF
        sta     SPI_TX
@spi:   bit     SPI_ST          ; bit 6: byte received
        bvc     @spi
        ldx     SPI_RX
@wait:  lda     UART
        lsr     a
        bcs     @wait
        stx     UART
        iny
        bne     @byte
        dec     tmp1
        bne     @byte
        rts
.endproc

; uint8_t sd_compare(const uint8_t *p) : after sd_read_begin, takes the 512
; bytes and compares them with p: 0 = equal
.proc _sd_compare
        sta     ptr1
        stx     ptr1+1
        ldy     #0
        sty     tmp1            ; differences
        ldx     #2
@byte:  lda     #$FF
        sta     SPI_TX
@spi:   bit     SPI_ST
        bvc     @spi
        lda     SPI_RX
        eor     (ptr1),y
        ora     tmp1
        sta     tmp1
        iny
        bne     @byte
        inc     ptr1+1
        dex
        bne     @byte
        lda     tmp1
        rts                     ; X = 0
.endproc

; void sd_write_block(const uint8_t *p) : 512 bytes to the SD, used by
; sd_write_sector instead of the one in sdcard_asm.s (half the time)
.proc _sd_write_block
        sta     ptr1
        stx     ptr1+1
        ldy     #0
        ldx     #2
@byte:  lda     (ptr1),y
        sta     SPI_TX
@spi:   bit     SPI_ST
        bvc     @spi
        lda     SPI_RX
        iny
        bne     @byte
        inc     ptr1+1
        dex
        bne     @byte
        rts
.endproc

;_sd_read_sector is not used here: rd_sector, with the CRC
_sd_read_block:
        rts

; uint8_t sd_take(uint8_t *p) : after sd_read_begin, 512 bytes to p and the
; CRC of the card checked: 0 = right
.proc _sd_take
        sta     ptr1
        stx     ptr1+1
        ldy     #0
        sty     crcl
        sty     crch
        lda     #2
        sta     tmp1
@byte:  jsr     sd_crc
        sta     (ptr1),y
        iny
        bne     @byte
        inc     ptr1+1
        dec     tmp1
        bne     @byte
        jsr     sd_crc
        jsr     sd_crc
        lda     crcl
        ora     crch
        ldx     #0
        rts
.endproc

sd_crc: lda     #$FF
        sta     SPI_TX
@spi:   bit     SPI_ST
        bvc     @spi
        lda     SPI_RX
        pha
        eor     crch
        tax
        lda     crcl
        eor     thi,x
        sta     crch
        lda     tlo,x
        sta     crcl
        pla
        rts

; uint8_t key_waiting(void)
.proc _key_waiting
        ldx     #0
        lda     UART
        bpl     @no
        lda     UART_RX
        rts
@no:    txa
        rts
.endproc

; a program for "run" waits in PSRAM die 1, at $3E0000 + its address
DADDR_L = $DE10
DADDR_M = $DE11
DADDR_H = $DE12
DDATA   = $DE13
STAGE_H = $3E
buf     = $C200                 ; BUF of fs.h

; void stage_at(uint16_t a)
.proc _stage_at
        sta     DADDR_L
        stx     DADDR_M
        lda     #STAGE_H
        sta     DADDR_H
        rts
.endproc

; void stage(uint16_t n) : 1..512 bytes of BUF
.proc _stage
        sta     tmp1            ; low byte of n
        stx     tmo
        lda     #<buf
        sta     ptr1
        lda     #>buf
        sta     ptr1+1
        ldy     #0
@page:  lda     tmo
        beq     @rest
@p:     lda     (ptr1),y
        sta     DDATA
        iny
        bne     @p
        inc     ptr1+1
        dec     tmo
        jmp     @page
@rest:  cpy     tmp1
        beq     @done
        lda     (ptr1),y
        sta     DDATA
        iny
        bne     @rest
@done:  rts
.endproc

; void run_staged(void) : the C64 as after power-up, the program from the
; PSRAM to run_start..run_end - 1, and RUN if it starts at $0801. The copy
; loop runs in zero page and the end in the cassette buffer: this program is
; overwritten.
TRAMP   = $033C
.proc _run_staged
        sei
        lda     #$37
        sta     $01
        ldx     #$FF
        txs
        jsr     $FDA3           ; IOINIT
        jsr     $FD50           ; RAMTAS (clears pages 0, 2 and 3)
        jsr     $FD15           ; RESTOR
        jsr     $FF5B           ; CINT
        sei
        ldx     #tramp_end - tramp
@t:     lda     tramp-1,x
        sta     TRAMP-1,x
        dex
        bne     @t
        ldx     #zr_end - zr
@z:     lda     zr-1,x
        sta     $02-1,x
        dex
        bne     @z
        lda     _run_start
        ldx     _run_start+1
        jsr     _stage_at
        lda     _run_end
        sta     $2D
        lda     _run_end+1
        sta     $2E
        lda     #0
        sta     $2A
        ldy     _run_start
        lda     _run_start+1
        sta     $2B
        cpy     #$01
        bne     @no
        cmp     #$08
        bne     @no
        lda     #4              ; keys waiting: RUN
        sta     TRAMP + (keys - tramp)
@no:    jmp     $0002
.endproc

zr:     .org    $0002
        lda     #$35
        sta     $01
zlp:    lda     DDATA           ; with the I/O
        dec     $01
        sta     ($2A),y         ; all RAM
        inc     $01
        iny
        bne     :+
        inc     $2B
:       cpy     $2D
        bne     zlp
        lda     $2B
        cmp     $2E
        bne     zlp
        lda     #$37
        sta     $01
        jmp     TRAMP
        .reloc
zr_end:
        .assert zr_end - zr <= $28, error, "zero page loop too long"

tramp:  ldx     #$FF
        txs
        lda     $2D             ; the BASIC start changes these. Not to the
        sta     crcl            ; stack: it also writes $01FC / $01FD
        lda     $2E
        sta     crch
        jsr     $E453           ; BASIC vectors
        jsr     $E3BF           ; BASIC RAM
        lda     crch
        sta     $2E
        lda     crcl
        sta     $2D
        lda     #$93
        jsr     $FFD2
        jsr     $A533           ; relink the lines
        jsr     $A660           ; CLR
        ldx     #3
tkey:   lda     TRAMP + (keytxt - tramp),x
        sta     $0277,x
        dex
        bpl     tkey
        lda     #0              ; patched: 4 for a BASIC program
keys    = * - 1
        sta     $C6
        cli
        ldx     #$FB
        txs
        jmp     $A474           ; READY.
keytxt: .byte   $52, $55, $4E, $0D
tramp_end:

; void to_menu(void) : the menu cartridge back and a reset
.proc _to_menu
        sei
        lda     #$37
        sta     $01
        lda     #1
        sta     $DE08
        jmp     $FCE2
.endproc

; void run_new(uint8_t pages) : from the PSRAM ('P' put them there, at $4000)
; to $0800... and SYS 2061. From the cassette buffer: this program is
; overwritten
.proc _run_new
        sta     tmp1
        lda     #$00
        ldx     #$40
        jsr     _stage_at
        ldx     #mover_end - mover - 1
@copy:  lda     mover,x
        sta     TRAMP,x
        dex
        bpl     @copy
        lda     #$00
        sta     ptr1
        tay
        lda     #$08
        sta     ptr1+1
        jmp     TRAMP
mover:  lda     DDATA
        sta     (ptr1),y
        iny
        bne     mover
        inc     ptr1+1
        dec     tmp1
        bne     mover
        ldx     #$FF
        txs
        lda     #$37
        sta     $01
        jmp     $080D
mover_end:
.endproc
