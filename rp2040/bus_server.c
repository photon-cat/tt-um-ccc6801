// UNTESTED SKETCH -- never compiled against the pico-sdk, never run on hardware.
//
// RP2040 bus server for the tt6801 tile on the Tiny Tapeout demo board: the RP2040 drives the
// project clock itself (so it can stretch phase 15 for as long as an access takes), serves a 64 KB
// memory image (the CCC firmware ROM at $C000, RAM) and hands I/O addresses to a chip-model hook.
//
// Protocol (README "Bus protocol"): 16 clocks per pass. Before each rising edge the server sets
// ui_in (READY, IRQ1, NMI, IRQ2, VSEL); after it, it samples uo_out: AO (bit ph of the next
// cycle's address), DO (bit ph-8 of the write data in phases 8..15), BT (cycle type), PH15.
// In phase 15 the address/data are complete: the server performs the access and puts read data on
// uio[7:0] before the next rising edge. One active pass = one E cycle, so counting passes with
// READY=1 gives the 6801 E-cycle count (= MAME's cycle counter) for timers in the chip models.
//
// Pin numbers below are placeholders: take them from the demo board schematic / the
// tt-micropython-firmware pin map of your board revision.
#include <stdint.h>
#include "pico/stdlib.h"
#include "hardware/gpio.h"

#define PIN_CLK    0     // project clock (placeholder)
#define PIN_RST_N  1     // project reset (placeholder)
static const uint PIN_UI[8]  = {9, 10, 11, 12, 17, 18, 19, 20};   // ui_in[7:0]  (placeholders)
static const uint PIN_UO[8]  = {5, 6, 7, 8, 13, 14, 15, 16};      // uo_out[7:0] (placeholders)
static const uint PIN_UIO[8] = {21, 22, 23, 24, 25, 26, 27, 28};  // uio[7:0]    (placeholders)

extern const uint8_t firmware[0x4000];          // e.g. firmware/ccc/ccc.bin, mapped at $C000
static uint8_t mem[0x10000];
static uint64_t e_cycles;                       // E cycles executed (the chip models' time base)

// chip models (ports, timer/IO, A/D...): return 1 if the address is I/O and handled
int io_read(uint16_t a, uint64_t t, uint8_t *v);
int io_write(uint16_t a, uint8_t v, uint64_t t);
void io_lines(uint64_t t, int *irq1, int *nmi, int *irq2, int *vsel);   // interrupt lines now

static inline void put_ui(uint8_t v) { for (int i = 0; i < 8; i++) gpio_put(PIN_UI[i], v >> i & 1); }
static inline void put_uio(uint8_t v) { for (int i = 0; i < 8; i++) gpio_put(PIN_UIO[i], v >> i & 1); }
static inline uint8_t get_uo(void) {
    uint32_t all = gpio_get_all();
    uint8_t v = 0;
    for (int i = 0; i < 8; i++) v |= (all >> PIN_UO[i] & 1) << i;
    return v;
}
static inline void clk_pulse(void) { gpio_put(PIN_CLK, 1); __asm volatile("nop; nop; nop"); gpio_put(PIN_CLK, 0); }

int main(void) {
    for (int i = 0; i < 0x4000; i++) mem[0xC000 + i] = firmware[i];
    gpio_init(PIN_CLK); gpio_set_dir(PIN_CLK, GPIO_OUT);
    gpio_init(PIN_RST_N); gpio_set_dir(PIN_RST_N, GPIO_OUT);
    for (int i = 0; i < 8; i++) {
        gpio_init(PIN_UI[i]); gpio_set_dir(PIN_UI[i], GPIO_OUT);
        gpio_init(PIN_UO[i]); gpio_set_dir(PIN_UO[i], GPIO_IN);
        gpio_init(PIN_UIO[i]); gpio_set_dir(PIN_UIO[i], GPIO_OUT);  // the tile never drives uio
    }
    // reset: a few clocks with rst_n low; afterwards the tile is at phase 0 of an idle pass
    gpio_put(PIN_RST_N, 0);
    put_ui(0x01);                                // READY=1, no interrupts
    for (int i = 0; i < 8; i++) clk_pulse();
    gpio_put(PIN_RST_N, 1);

    uint32_t addr = 0, wdata = 0;
    int ph = 0;
    for (;;) {
        uint8_t uo = get_uo();                   // outputs of phase ph (settled since the last edge)
        addr |= (uint32_t)(uo & 1) << ph;
        if (ph >= 8) wdata |= (uint32_t)(uo >> 1 & 1) << (ph - 8);
        if (ph == 15) {                          // uo[5] (PH15) is high here; could resync on it
            int bt = uo >> 2 & 3;                // 0 internal, 1 read, 2 write, 3 opcode fetch
            if (bt == 1 || bt == 3) {
                uint8_t v;
                if (!io_read((uint16_t)addr, e_cycles, &v)) v = mem[addr];
                put_uio(v);                      // valid for the whole next pass
            } else if (bt == 2) {
                if (!io_write((uint16_t)addr, (uint8_t)wdata, e_cycles) && addr < 0xC000) mem[addr] = (uint8_t)wdata;
            }
            // E = uo[4] was high in phases 0..7 of this pass if it was an active pass; with READY
            // always 1 every pass after reset is active
            e_cycles++;
            int irq1, nmi, irq2, vsel;
            io_lines(e_cycles, &irq1, &nmi, &irq2, &vsel);
            put_ui(1 | irq1 << 1 | nmi << 2 | irq2 << 3 | (vsel & 3) << 4);
            addr = wdata = 0;
        }
        clk_pulse();                             // the pass boundary after phase 15
        ph = (ph + 1) & 15;
        // For real-time E (1.048 MHz for the CCC ECM) the loop must sustain 16.8 MHz clocks, which
        // needs a PIO program shifting AO/DO in and pushing whole passes to the CPU; this simple
        // loop is slower than real time, so the chip models must run on e_cycles (not wall time).
    }
}
