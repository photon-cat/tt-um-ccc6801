; Self-checking program for the cocotb test (test.py). Results go to $80-$8F; the program ends by
; writing $A5 to $0FFF. Writing to $0F00 sets the testbench's IRQ1 line to (data != 0).
; Assemble: dasm prog.asm -f3 -oprog.bin   (the bytes are embedded in test.py)
        processor 6803
        org $F000
reset:  lds #$00FF
        ldx #$0080
        ldaa #$12
        ldab #$34
        mul                 ; D = $03A8
        std 0,x             ; $80 $81
        ldaa #$45
        adda #$38           ; $7D
        daa                 ; $83
        staa 2,x            ; $82
        ldd #$1234
        addd #$F00F         ; $0243, C=1
        std $83             ; $83 $84
        tpa                 ; flags after ADDD
        staa $8A
        ldab #10
        clra
loop:   adda #3
        decb
        bne loop            ; A = $1E
        staa $85
        jsr sub             ; A = $3C
        staa $86
        ldx #$1000
        stx $8B
        ldx $8B
        inx
        stx $8D             ; $1001
        pshb                ; B = 0
        ldab #$7F
        pulb                ; B = 0 again
        stab $8F
        clr $87             ; IRQ counter
        cli
        ldaa #1
        staa $0F00          ; testbench raises IRQ1
wait:   ldaa $87
        beq wait
        sei
        swi                 ; handler stores $5A at $88
        ldaa #$C3
        lsra                ; $61, C=1
        rora                ; $B0
        asra                ; $D8
        staa $89
        ldaa #$A5
        staa $0FFF          ; done
end:    bra end
sub:    asla
        rts
isr:    inc $87
        clr $0F00           ; testbench drops IRQ1
        rti
swih:   ldaa #$5A
        staa $88
        rti
        org $FFF8
        dc.w isr, swih, reset, reset
