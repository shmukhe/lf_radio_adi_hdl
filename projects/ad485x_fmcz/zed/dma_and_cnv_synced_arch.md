# DMA and CNV GPS-Synchronized Architecture
## ad485x_fmcz_zed — Phase 2: GPS 100 MHz Clock for CNV, Pin Remapping

---

## 1. Overview of Changes

Three modifications to the current working design (built on branch `sync_dma_cnv`):

| Signal | Current source | New source | Change type |
|---|---|---|---|
| `gps_phase_locked` | FMC M19 (LA03_N), LVCMOS25 | ZedBoard SW0 via `gpio_i[11]` in `system_top.v` → new 1-bit `gps_phase_locked` BD port | Physical port removed; replaced by internal BD port |
| `gps_1pps` | FMC M20 (LA03_P), LVCMOS25 | PMOD JA1 (Y11), LVCMOS33 | Move to different physical pin |
| `gps_clk_100m` | — (new) | JD1_N (W7, bank 13, LVCMOS33) via IBUF+BUFR | New clock input |

**What these changes accomplish:**
- SW0 provides manual control of phase_locked during testing and development, without needing a GPS module to be physically attached. The DIP switch toggles are orders of magnitude slower than any clock, so no synchronizer is needed for the gps_clk domain.
- Moving 1PPS to PMOD JA frees up FMC pins and uses a more accessible connector.
- The GPS 100 MHz clock drives `axi_pwm_gen` exclusively; CNV pulses are therefore GPS-coherent in frequency when phase_locked is active. The sample *start* was already GPS-aligned via 1PPS; now the sample *rate* is also GPS-coherent.

**What does not change:**
- `adc_clk` (200 MHz, PS7-sourced) continues to clock the entire data path.
- DMA sync mechanism (1PPS rising edge gating) is unchanged.
- Reset architecture (`gps_reset_and`, `adc_rstgen`) is unchanged.
- `gps_sync.v` is **unchanged from Phase 1** — no new ports, no new synchronizer chains.

---

## 1.1 Why the GPS 100 MHz Signal Requires IBUF + BUFR (not a direct wire)

This section answers: *why can't the GPS 100 MHz signal be wired directly from the PMOD pin to `axi_pwm_gen/ext_clk` through fabric routing?*

### `ext_clk` is a clock port, not a data port

`axi_pwm_gen/ext_clk` is declared as a **clock input** in the ADI IP. It directly drives the clock pin (`C`) of the flip-flops inside the PWM period counter and pulse-width counter. This is not a data signal that happens to toggle at 100 MHz — it is the synchronous clock source for sequential logic.

### Data signals vs. clock signals in a 7-series FPGA

| | Data signal | Clock signal |
|---|---|---|
| Routing network | General fabric interconnect | Dedicated clock routing (low-skew) |
| Delay to each FF | Variable, placement-dependent | Matched, globally controlled |
| Reachable through | LUTs and interconnect wires | Clock buffer primitives only (BUFG, BUFR) |

At 100 MHz (10 ns period), fabric routing introduces 2–5 ns of uncontrolled clock skew across a region. This directly violates setup and hold windows on every FF clocked by that signal, causing counter miscounts and glitched PWM output edges.

### Why BUFG cannot be used

BUFG drives the *global* clock network and requires a **clock-capable (CC)** input pin — identified by `_MRCC_` or `_SRCC_` in the Xilinx pin name (e.g. `IO_L12P_T1_MRCC_35`). W7 is `IO_L23N_T3_13` — no CC designator. Vivado enforces this: attempting to use BUFG on a non-CC source produces `[DRC CLOCK_DEDICATED_ROUTE-1]`, a hard build error.

### Why BUFR works

BUFR drives the *regional* clock routing network for **one clock region**. It does not require a CC pin. Since `axi_pwm_gen` synthesizes to a handful of counters (~10–20 FFs), it easily fits within one clock region adjacent to bank 13 (where W7 lives). The BUFR output carries the 100 MHz signal onto the regional clock tree with the same low-skew guarantees as BUFG, just limited to one region.

IBUF is also required: any external signal entering the FPGA must pass through an I/O buffer primitive before it can be used inside the fabric. For a clock path the chain is: physical pin → IBUF → BUFR → regional clock tree → FF clock pins.

### Why `create_clock` is also required

`create_clock -period 10.0 [get_pins u_gps_clk_bufr/O]` does not make the signal run at 100 MHz — it *tells Vivado's Static Timing Analysis (STA)* engine that this clock has a 10 ns period. Without it:
- Vivado treats the BUFR output as an **unconstrained clock** and skips timing analysis on all FFs inside `axi_pwm_gen`.
- The build completes without error, but there is no guarantee the placed-and-routed implementation meets setup/hold at 100 MHz.
- With `create_clock`, Vivado verifies every path and fails implementation if timing cannot be closed — giving a deterministic correctness guarantee.

---

## 2. Critical Pre-Implementation Verification Items

### 2.1 W7 (JD1_N) — CONFIRMED NOT CLOCK-CAPABLE

XC7Z020-CLG484 pin data for W7:
```
Pin Name: IO_L23N_T3_13    Bank: 13    I/O Type: HR    VCCO: 3.3V
```

In Xilinx 7-series naming, clock-capable pins carry `_MRCC_` or `_SRCC_` in their name. `IO_L23N_T3_13` has no such token — it cannot drive a BUFG. Vivado would error with `[DRC CLOCK_DEDICATED_ROUTE-1]` if a `create_clock` is applied to it with a BUFG in the path.

**Resolution: Path B — BUFR on W7 (chosen).** BUFR does not require a CC pin. Explicit IBUF + BUFR instantiation in `system_top` bypasses Vivado's default BUFG inference. The `create_clock` is placed on the BUFR output pin `[get_pins u_gps_clk_bufr/O]`, not the physical port.

**Fallback: Path A — FMC LA00_CC (N17).** Both N17 and N18 are CC pins (confirmed free in Phase 1 planning §6 of `gps_sync_design_plan.md`), bank 34, VCCO=2.5V. Use if BUFR region placement fails.

#### 2.1.1 Path B detail — IBUF + BUFR

```verilog
// In system_top_lvds.v (add near IBUF/BUFG block):
wire gps_clk_100m_ibuf;
wire gps_clk_100m;

IBUF #(.IOSTANDARD("LVCMOS33")) u_gps_clk_ibuf (
  .I(gps_clk_100m_pin),    // W7, the physical port
  .O(gps_clk_100m_ibuf)
);

BUFR #(.BUFR_DIVIDE("BYPASS"), .SIM_DEVICE("7SERIES")) u_gps_clk_bufr (
  .I(gps_clk_100m_ibuf), .CE(1'b1), .CLR(1'b0),
  .O(gps_clk_100m)
);
// gps_clk_100m is passed to system_wrapper as the GPS clock port
```

XDC:
```tcl
set_property -dict {PACKAGE_PIN W7 IOSTANDARD LVCMOS33} [get_ports gps_clk_100m_pin]
set_false_path -from [get_ports gps_clk_100m_pin]
create_clock -period 10.0 -name gps_clk_100m [get_pins u_gps_clk_bufr/O]
```

**Placement risk:** BUFR drives only one clock region. If `axi_pwm_gen` synthesizes outside the BUFR's region, Vivado errors with `[Place 30-xxx]`. Mitigation: add a Pblock constraint to keep `axi_pwm_gen` in the clock region adjacent to bank 13.

### 2.2 W7 — IO Bank and VCCO

Bank 13, VCCO=3.3V, confirmed from pin name `IO_L23N_T3_13`. Nearby bank 13 pins (W18/W17 HDMI) use LVCMOS33. **GPS 3.3V CMOS output is compatible.**

### 2.3 GPS Output Type — Single-Ended CMOS

**Confirmed: GPS module outputs single-ended 3.3V CMOS.** Use `IBUF` on W7 (JD1_N) directly. JD1_P (the P-side, V7) is left floating — do not set `DIFF_TERM TRUE`. No `IBUFDS`.

### 2.4 Y11 — Confirm Unused

Y11 is PMOD JA1, bank 13, LVCMOS33. Verify it is not claimed by any existing signal:

```
grep -r "Y11" *.xdc ../../common/zed/zed_system_constr.xdc
```

Expected result: no matches.

### 2.5 SW0 Voltage Compatibility

SW0 → gpio_bd[11] → F22, LVCMOS25 (bank 35, VCCO=2.5V). This is the ZedBoard DIP switch, driven by the user. No compatibility issue with the board itself. If a future version wires a real GPS module's phase_locked output to this signal path, confirm the module's output is 2.5V-compatible (many GPS modules output 3.3V; overvoltage into bank 35 would require a different pin on bank 13).

---

## 3. Updated Architecture

```
GPS Module
  ├── 100 MHz clock ─────► W7 (JD1_N) ─► IBUF+BUFR ─► gps_clk_100m ─► axi_pwm_gen/ext_clk
  │                                                                              │
  │                                                                       pwm_0 (gps_clk domain)
  │                                                                              │
  │                                                                       ┌──────▼──────────┐
  │                         gps_phase_locked BD port (gpio_i[11], async) ►│   cnv_gate      │
  │                                                                       │   Op1 AND Op2   │
  │                                                                       └──────┬──────────┘
  │                                                                              │ (gps_clk domain)
  │                                                                    ┌─────────┴─────────┐
  │                                                                    ▼                   ▼
  │                                                             cnv (phys. pin)   axi_ad485x/cnvs
  │                                                                                (CDC — see §5)
  │
  ├── 1PPS ──────────────► Y11 (PMOD JA1) ─► gps_1pps ─► gps_sync/gps_1pps
  │                                                              │
  │                                                   dma_sync (adc_clk domain)
  │                                                              │
  │                                                   ad485x_dma/sync
  │
  └── (phase_locked from GPS module not used as physical port)

ZedBoard
  └── SW0 DIP switch ─────► gpio_bd[11] ─► gpio_i[11] ─► .gps_phase_locked(gpio_i[11]) in system_top
       (F22, LVCMOS25)        (iobuf output)                         │ (1-bit BD port)
       already constrained                                            ├─► gps_sync/gps_phase_locked (adc_clk sync → reset, dma_sync)
                                                                      └─► cnv_gate/Op2 (async, set_false_path)
```

### 3.1 GPS Phase_Locked via `system_top` Port — How It Works

`gpio_bd` is an `inout [31:0]` port connected to the `ad_iobuf` instance in `system_top`. The `ad_iobuf` output `dio_o` (= `gpio_i[31:0]`) reflects the real-time physical pin state regardless of whether the PS7 has the pin configured as input or output.

In `system_top_lvds.v`:
```verilog
ad_iobuf #(.DATA_WIDTH(32)) i_iobuf (
  .dio_t (gpio_t[31:0]),
  .dio_i (gpio_o[31:0]),
  .dio_o (gpio_i[31:0]),   // physical pin state always available here
  .dio_p (gpio_bd));
```

`gpio_i[11]` is SW0's real-time state. It is passed directly to the `system_wrapper` as the BD's `gps_phase_locked` port:

```verilog
// In system_wrapper instantiation (system_top_lvds.v):
.gps_phase_locked (gpio_i[11])
```

In `ad485x_fmcz_bd.tcl`:
```tcl
create_bd_port -dir I gps_phase_locked    // 1-bit BD port
ad_connect gps_phase_locked gps_sync_inst/gps_phase_locked
ad_connect gps_phase_locked cnv_gate/Op2
```

No `xlslice` IP is used. The bit extraction is a plain Verilog subscript in `system_top.v`, which keeps the BD IP count lower and avoids the Vivado 2025.1 rodin slave pool bug (see `gps_sync_design_plan.md` §L7).

**SW0 polarity convention:** Flip SW0 to the UP (ON) position to assert phase_locked = 1. When the design is later connected to an actual GPS module, the module's lock pin (active-high when locked) should target a PMOD pin (bank 13, LVCMOS33) to avoid the bank 35 voltage concern noted in §2.5.

---

## 4. gps_sync.v — Unchanged from Phase 1

No modifications to `hdl/gps_sync.v`. The Phase 1 module already provides:
- `phase_locked_sync`: adc_clk-domain 2-FF synchronized `gps_phase_locked` — used by `gps_reset_and` (holds data path in reset when unlocked) and as the gate for `dma_sync`.
- `dma_sync`: adc_clk-domain 1-cycle pulse at 1PPS rising edge — connects to `ad485x_dma/sync`.

For `cnv_gate/Op2`, the raw `gps_phase_locked` BD port (SW0 state, async) is used directly — no GPS-domain synchronizer is needed because:
1. SW0 toggles at <<1 Hz; at 100 MHz, MTBF for metastability exceeds 10^20 years.
2. `set_false_path -from [get_ports {gpio_bd[11]}]` in the XDC covers all paths from the physical SW0 pin through `gpio_i[11]` to `gps_phase_locked`, suppressing timing analysis.

The decision to NOT add a `gps_clk` synchronizer to `gps_sync.v` keeps the module simple and avoids an unnecessary port change that would require re-generating the xgui scaffold.

---

## 5. CDC Analysis: cnv_gate/Res → axi_ad485x/cnvs

After the change, `cnv_gate/Res` is in the `gps_clk` (100 MHz) domain. The `axi_ad485x` IP is clocked by `adc_clk` (200 MHz). This creates a CDC crossing on the `cnvs` input.

**Strategy: set_false_path (Option B).** Add to XDC:
```tcl
set_false_path -from [get_clocks gps_clk_100m] \
  -to [get_clocks -of_objects [get_pins i_system_wrapper/system_i/adc_clkgen/inst/i_mmcm_drp/i_mmcm/CLKOUT0]]
```

This suppresses timing analysis on the gps_clk → adc_clk crossing. Acceptable because:
1. `axi_pwm_gen/pwm_0` generates a pulse at most 1 µs wide at 500 kSPS. The AD4858 conversion time is ~2 µs. Brief metastability on `cnvs` during the ~10 ns transition window is harmless — if the CNV edge is missed, the ADC misses one sample, which is the same behavior as if the CNV pulse were not generated at all.
2. `adc_rstgen` holds the data path in reset whenever phase_locked is deasserted (SW0 down), providing a clean state at the only time the CNV gate changes slowly.

If this proves inadequate in hardware (observable as occasional spurious conversions), Option A (2-FF synchronizer for `cnvs` in `gps_sync.v`) can be added as a follow-on fix.

---

## 6. PWM Period Recalculation

`axi_pwm_gen` default configuration in the BD:
```tcl
CONFIG.PULSE_0_PERIOD 8   # was: 8 × 5 ns = 40 ns at 200 MHz → 25 MHz CNV
                           # now: 8 × 10 ns = 80 ns at 100 MHz → 12.5 MHz CNV
CONFIG.PULSE_0_WIDTH  1
```

The AD4858 supports up to 1 MSPS = 1 µs conversion period. At 100 MHz GPS clock:

| Sample rate | CNV period | Register value (PERIOD) |
|---|---|---|
| 1 MSPS | 1 µs | 100 |
| 500 kSPS | 2 µs | 200 |
| 100 kSPS | 10 µs | 1000 |

**The BD default (8) causes 12.5 MHz CNV — far above the ADC maximum.** Software must write the correct PERIOD register value before enabling the DMA. Optionally update the BD default to a safe value:
```tcl
ad_ip_parameter axi_pwm_gen CONFIG.PULSE_0_PERIOD 200   # 500 kSPS at 100 MHz GPS clock
```

---

## 7. Layer-by-Layer Change Plan

### Layer 1 — XDC Constraint Files

Apply to all three: `system_constr_lvds.xdc`, `system_constr_cmos_octa.xdc`, `system_constr_cmos_quad.xdc`.

**Remove:**
```tcl
set_property -dict {PACKAGE_PIN M20 IOSTANDARD LVCMOS25} [get_ports gps_1pps]
set_property -dict {PACKAGE_PIN M19 IOSTANDARD LVCMOS25} [get_ports gps_phase_locked]
set_false_path -from [get_ports gps_phase_locked]
set_false_path -from [get_ports gps_1pps]
```

**Add:**
```tcl
# GPS 1PPS — PMOD JA1 (Y11), bank 13, LVCMOS33
set_property -dict {PACKAGE_PIN Y11 IOSTANDARD LVCMOS33} [get_ports gps_1pps]
set_false_path -from [get_ports gps_1pps]

# GPS 100 MHz clock — JD1_N (W7), bank 13, LVCMOS33; single-ended CMOS
# Clock is on the BUFR output instantiated in system_top, NOT on the port itself
set_property -dict {PACKAGE_PIN W7 IOSTANDARD LVCMOS33} [get_ports gps_clk_100m_pin]
set_false_path -from [get_ports gps_clk_100m_pin]
create_clock -period 10.0 -name gps_clk_100m [get_pins u_gps_clk_bufr/O]

# GPS clock domain → adc_clk domain: covers cnv_gate/Res → axi_ad485x/cnvs CDC
set_false_path -from [get_clocks gps_clk_100m] \
  -to [get_clocks -of_objects [get_pins i_system_wrapper/system_i/adc_clkgen/inst/i_mmcm_drp/i_mmcm/CLKOUT0]]

# SW0 (gpio_bd[11]) → xlslice → cnv_gate/Op2 and gps_sync/gps_phase_locked: async DIP switch
# gpio_bd[11] pin constraint (F22, LVCMOS25) already in zed_system_constr.xdc
set_false_path -from [get_ports {gpio_bd[11]}]
```

No entry for `gps_phase_locked` — it is no longer a physical port.

### Layer 2 — system_top_lvds.v (and cmos variants)

**Module port list — changes:**
```verilog
// Remove:
input   gps_phase_locked,

// Add:
input   gps_clk_100m_pin,   // raw physical W7 pin; BUFR added in RTL below

// Keep unchanged:
input   gps_1pps,
```

**Internal wiring — add after the ad_iobuf instantiation (no gps_phase_locked_s wire needed):**
```verilog
wire gps_clk_100m_ibuf;
wire gps_clk_100m;

IBUF #(.IOSTANDARD("LVCMOS33")) u_gps_clk_ibuf (
  .I(gps_clk_100m_pin),
  .O(gps_clk_100m_ibuf)
);

BUFR #(.BUFR_DIVIDE("BYPASS"), .SIM_DEVICE("7SERIES")) u_gps_clk_bufr (
  .I(gps_clk_100m_ibuf), .CE(1'b1), .CLR(1'b0),
  .O(gps_clk_100m)
);
```

**system_wrapper instantiation — update:**
```verilog
// Add both new ports (gps_phase_locked replaces the old physical port, now driven internally):
.gps_clk_100m      (gps_clk_100m),
.gps_phase_locked  (gpio_i[11]),

// Keep unchanged:
.gps_1pps          (gps_1pps),
```

Note: `system_wrapper` gains `gps_clk_100m` and `gps_phase_locked` ports automatically when the BD is regenerated from the TCL (Layers 3/4 are auto-generated — do not hand-edit `system_wrapper.v`).

### Layer 5 — ad485x_fmcz_bd.tcl

**a) Add both new BD ports:**
```tcl
create_bd_port -dir I gps_clk_100m
create_bd_port -dir I gps_phase_locked    // 1-bit; driven by gpio_i[11] in system_top
```

**b) Change `axi_pwm_gen/ext_clk` source:**
```tcl
# Remove:
ad_connect adc_clk        axi_pwm_gen/ext_clk
# Add:
ad_connect gps_clk_100m   axi_pwm_gen/ext_clk
```

**c) Connect gps_phase_locked BD port to both consumers:**
```tcl
create_bd_cell -type module -reference gps_sync gps_sync_inst
ad_connect adc_clk          gps_sync_inst/adc_clk
ad_connect gps_1pps         gps_sync_inst/gps_1pps
ad_connect gps_phase_locked gps_sync_inst/gps_phase_locked

ad_connect gps_phase_locked cnv_gate/Op2
```

No `xlslice` IP is instantiated. `gps_phase_locked` is a plain 1-bit BD port; the bit extraction from `gpio_i` happens in `system_top.v` via `.gps_phase_locked(gpio_i[11])`.

**No changes to:** `gps_reset_and` (uses `phase_locked_sync`, adc_clk domain — correct), `ad485x_dma/sync` (uses `dma_sync`, adc_clk domain — correct).

### system_bd.tcl — Updated

`system_bd.tcl` required three changes (see `gps_sync_design_plan.md` §L6.5, §L6.6):
1. `add_files` for `gps_sync.v` uses `[info script]` for CWD-independent absolute path.
2. xgui scaffold copy uses `[info script]` for CWD-independent absolute path.
3. `if {![file exists...]}` guard replaced with unconditional `file copy -force` so incremental builds always get the current scaffold.

```tcl
set _script_dir [file dirname [file normalize [info script]]]
add_files -norecurse -fileset sources_1 \
  [file normalize [file join ${_script_dir} "hdl/gps_sync.v"]]
set _pdir  [get_property DIRECTORY [current_project]]
set _pname [current_project]
set _xdir  "${_pdir}/${_pname}.gen/sources_1/bd/mref/gps_sync/xgui"
file mkdir ${_xdir}
file copy -force [file join ${_script_dir} "hdl/gps_sync_v1_0.tcl"] ${_xdir}
unset _script_dir _pdir _pname _xdir
```

---

## 8. Updated Clock Domain Map

| Clock | Source | Frequency | What it clocks |
|---|---|---|---|
| `sys_cpu_clk` | PS7 FCLK0 | ~100 MHz | AXI Lite to all IPs |
| `sys_200m_clk` | PS7 FCLK1 | 200 MHz | `adc_clkgen` input; IODELAY ref |
| `adc_clk` | `axi_clkgen` clk_0 | 200 MHz | `axi_ad485x`, `util_cpack2`, `ad485x_dma`, `gps_sync` adc_clk chain |
| `adc_fast_clk` | `axi_clkgen` clk_1 | 400 MHz | `axi_ad485x` LVDS DDR capture |
| `gps_clk_100m` | GPS module via IBUF+BUFR (W7) | 100 MHz | `axi_pwm_gen` only |

The `gps_clk_100m` domain is completely isolated to `axi_pwm_gen`. The only CDC path leaving that domain is:
- `cnv_gate/Res` → `axi_ad485x/cnvs` (GPS → adc_clk): covered by `set_false_path` in XDC (§5)
- `cnv_gate/Res` → `cnv` physical port: no domain, correct

---

## 9. Implementation Checklist

### Pre-implementation decisions
- [x] W7 (IO_L23N_T3_13): bank 13, HR, LVCMOS33 — **CONFIRMED NOT CC-CAPABLE**
- [x] W7 confirmed bank 13, VCCO=3.3V → LVCMOS33
- [x] **Clock input: Path B chosen — IBUF+BUFR on W7 (JD1_N, PMOD JD)**
- [x] **GPS output type: single-ended CMOS → IBUF only, JD1_P floating**
- [x] **cnvs CDC: Option B chosen — set_false_path (gps_clk_100m → adc_clk)**
- [x] **gps_phase_locked: `gpio_i[11]` in `system_top.v` → 1-bit BD port (no xlslice)**
- [x] **GPS-domain synchronizer: not needed; set_false_path sufficient for DIP switch**
- [x] Y11 confirmed free

### gps_sync.v — NO CHANGES (complete)

### ad485x_fmcz_bd.tcl (complete)
- [x] `create_bd_port -dir I gps_clk_100m`
- [x] `create_bd_port -dir I gps_phase_locked` (1-bit; no xlslice)
- [x] `axi_pwm_gen/ext_clk` source changed from `adc_clk` to `gps_clk_100m`
- [x] `gps_phase_locked` connected to `gps_sync_inst/gps_phase_locked` and `cnv_gate/Op2`

### system_top_lvds.v (and both cmos variants) (complete)
- [x] Removed `input gps_phase_locked` from port list
- [x] Added `input gps_clk_100m_pin` to port list
- [x] IBUF (`u_gps_clk_ibuf`) + BUFR (`u_gps_clk_bufr`) instantiation added after `ad_iobuf`
- [x] wrapper: `.gps_clk_100m(gps_clk_100m)` and `.gps_phase_locked(gpio_i[11])`

### XDC files (all three variants) (complete)
- [x] M20 / M19 constraints and their `set_false_path` lines removed
- [x] Y11 LVCMOS33 constraint with `set_false_path`
- [x] W7 LVCMOS33 constraint for `gps_clk_100m_pin` with `set_false_path`
- [x] `create_clock -period 10.0 [get_pins u_gps_clk_bufr/O]`
- [x] `set_false_path -from [get_clocks gps_clk_100m] -to [get_clocks -of_objects [...CLKOUT0]]`
- [x] `set_false_path -from [get_ports {gpio_bd[11]}]`

### system_bd.tcl (complete)
- [x] `add_files` and scaffold copy use `[info script]`-based absolute paths
- [x] `file copy -force` (no if-exists guard)
- [x] xgui scaffold `init_gui` uses `catch {}` around ipgui calls

### Build and verify (complete — Build 5 succeeded)
- [x] `make LVDS_CMOS_N=1`
- [x] `grep "CLOCK_DEDICATED_ROUTE"` — 0 lines (BUFR path confirmed)
- [x] `grep "Finished Writing Device Image"` — **CONFIRMED**

---

## 10. Open Questions and Risks

| # | Risk | Severity | Resolution |
|---|---|---|---|
| R1 | W7 not CC-capable | **Confirmed** | Path B: explicit BUFR in system_top. Fallback: Path A (FMC LA00_CC N17). |
| R2 | W7 bank 13 VCCO=3.3V vs GPS module output | **Confirmed safe** | Bank 13 is 3.3V; standard 3.3V CMOS GPS output compatible. |
| R3 | `axi_ad485x` does not synchronize cnvs internally | Medium | Metastability probability low; fix if observed in hardware (add Option A 2-FF sync) |
| R4 | SW0 polarity mismatch (UP=0 on some board revisions) | Low | Test in hardware; if UP=0, invert in `system_top.v`: `.gps_phase_locked(~gpio_i[11])` |
| R5 | PWM default period too fast before software init | Low | Change BD default period to 200, or document software initialization order |
| R6 | SW0 bank 35 (LVCMOS25) incompatible with real GPS module lock output | Low-future | Only matters if GPS module is later connected here; use a PMOD pin (bank 13, LVCMOS33) instead for that case |

---

## 12. Build History

### 12.1 Complete Build Record

Phase 2 **build completed successfully on Build 5.** All source files reflect the final implemented state described in §§1–10 of this document.

| Build | Error | Root cause | Fix applied |
|---|---|---|---|
| 1 | `[IP_Flow 19-883]` Failed to create TCL scope for gps_sync | Empty `init_gui` proc body `{}` fails Vivado 2025.1 scope validation | Updated `hdl/gps_sync_v1_0.tcl` to include `ipgui::add_param` + `ipgui::add_page` |
| 2 | `couldn't read file .../gps_sync_v1_0.tcl: no such file` | `file normalize "hdl/..."` in `system_bd.tcl` resolved against Vivado's CWD (`LVDSCMOSN1/`), not `zed/` | Fixed `system_bd.tcl` to use `[info script]` for CWD-independent absolute paths |
| 3 | `[Common 17-233] Error initializing slave interpreter 'rodin:slave35'` on `axi_hp1_interconnect` | Vivado 2025.1 rodin slave pool bug: `xlslice_phase_locked` pushed total BD IP count past the crash threshold | Removed `xlslice_phase_locked`; replaced with direct 1-bit `gps_phase_locked` BD port wired from `gpio_i[11]` in `system_top.v` |
| 4 | `[Common 17-232]` (blank) + `[IP_Flow 19-883]` Failed to create TCL scope for gps_sync | `ipgui::add_param` throws empty-string Tcl error on module-reference IPINST objects; stale in-build xgui copy wasn't being refreshed | Wrapped ipgui calls in `catch {}`; changed scaffold copy to `file copy -force` (no if-exists guard) |
| 5 | **SUCCESS** — `Finished Writing Device Image` | — | — |

Note: there is a stale `LVDSCMOSN1/LVDSCMOSN1/` nested directory from Build 2 (created when `get_property DIRECTORY` returned a relative path before the `[info script]` fix). It can be deleted safely.

## 11. Relationship to Phase 1 (gps_sync_design_plan.md)

This document builds on the implemented Phase 1 design. Lessons L1–L6 in `gps_sync_design_plan.md` continue to apply, particularly:

- **L2**: Bank and CC-pin verification before committing any pin (critical for W7)
- **L3**: BD TCL connection ordering — all new `ad_connect` calls go after `ad_ip_instance` for each block
- **L6**: The mref xgui scaffold survives without re-creation because `gps_sync.v` is unchanged and the scaffold proc is port-independent

New lessons added to `gps_sync_design_plan.md` from Phase 2 (§L6.5–L6.7, §L7, §L8):
- **L6.5**: `file normalize` in `system_bd.tcl` is CWD-relative; use `[info script]` instead.
- **L6.6**: Use `file copy -force` for the xgui scaffold — never guard with `if {![file exists]}`.
- **L6.7**: `ipgui::add_param`/`ipgui::add_page` throw empty-string errors on module-reference IPINST objects; wrap in `catch {}`.
- **L7**: Vivado 2025.1 rodin slave pool bug — extra BD IP instances can crash unrelated IPs at implementation. Keep BD IP count minimal.
- **L8**: Wire BD signals from `system_top` (new 1-bit port) rather than extracting inside the BD (xlslice). Fewer IPs, simpler code, avoids §L7 bug.
