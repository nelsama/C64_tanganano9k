; kernal.s : the few KERNAL calls used by the menu (cc65 fastcall).
        .export     _k_getin

; unsigned char k_getin(void) : key from the keyboard buffer, 0 = none
_k_getin:
        jsr         $FFE4
        ldx         #$00
        rts
