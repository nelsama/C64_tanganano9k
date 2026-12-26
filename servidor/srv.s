; srv.s : UART and SD byte loops of SERVIDOR.PRG (see servidor.c)
; The UART holds one received byte: it must be read within 87 us (~88 CPU
; cycles). The receive loop takes 53, so even with a VIC bad line (43 cycles
; stolen every 504) it keeps up and the screen can stay on.
        .export _srv_init, _rx_request, _rx_data, _tx, _tx_sector, _run_new, _sd_compare
        .export _sd_write_block, _sd_read_block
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
; 0 = ok, 1 = damaged, 2 = nothing arrived in ~1 s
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
        bne     @sync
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

_sd_read_block:                 ; sd_read_sector is not used here
        rts

; void run_new(uint8_t pages) : $4000... to $0800... and SYS 2061, from the
; cassette buffer (this program is overwritten)
.proc _run_new
        sta     $033C
        ldx     #mover_end - mover - 1
@copy:  lda     mover,x
        sta     $0340,x
        dex
        bpl     @copy
        jmp     $0340
mover:  ldy     #0
m1:     lda     $4000,y
        sta     $0800,y
        iny
        bne     m1
        inc     $0340 + (m1 - mover) + 2
        inc     $0340 + (m1 - mover) + 5
        dec     $033C
        bne     m1
        ldx     #$FF
        txs
        lda     #$37
        sta     $01
        jmp     $080D
mover_end:
.endproc
