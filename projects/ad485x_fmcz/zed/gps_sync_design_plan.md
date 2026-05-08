# GPS-Synchronized ADC Design Plan
## ad485x_fmcz_zed — GPS 1PPS + Phase-Lock Integration

---

## 1. Goal

Align ADC data capture and DMA transfers to GPS time. The DMA shall only stream data after the GPS receiver reports phase lock, and each DMA burst shall begin aligned to the GPS one-pulse-per-second (1PPS) boundary.

The cnvs_0 external-pin prototype is abandoned. This design reinstates `axi_pwm_gen` (driven by the existing `adc_clk`) to generate the CNV signal internally, as in the original project.

**GPS clock not used as `adc_clk` source.** The GPS module in this project outputs a maximum of 10 MHz. The Xilinx 7-series MMCM has a minimum input frequency of 10 MHz and a VCO minimum of 600 MHz; at 10 MHz input the MMCM operates right at its floor with degraded jitter, and a 1 MHz input is architecturally impossible (max VCO reachable = 1 MHz × 64 = 64 MHz, far below 600 MHz minimum). To truly drive `adc_clk` from GPS would require an off-chip frequency synthesizer IC (e.g. Si5338, AD9518) that phase-locks a fast VCO to the GPS reference and outputs 100–200 MHz to the FPGA. That is a hardware addition beyond this project scope.

Instead, `sys_200m_clk` (PS7-sourced, unchanged) continues to clock the data path. GPS contributes two signals: **1PPS** aligns the DMA burst start to the GPS second boundary, and **phase_locked** gates the entire system.

---

## 2. Existing Design Architecture

### 2.1 Clock domains

| Clock net | Source | Frequency | What it clocks |
|---|---|---|---|
| `sys_cpu_clk` | PS7 FCLK_CLK0 | ~100 MHz | AXI Lite buses to all IP blocks |
| `sys_200m_clk` | PS7 FCLK_CLK1 | 200 MHz | Input to `adc_clkgen`; IODELAY reference (`delay_clk`) |
| `adc_clk` | `axi_clkgen` clk_0 | 200 MHz | **Entire data path** — see §2.2 |
| `adc_fast_clk` | `axi_clkgen` clk_1 | 400 MHz (LVDS only) | LVDS DDR capture in `axi_ad485x` |
| `sys_dma_clk` | PS7 / interconnect | varies | DMA read side (DDR writes) |

### 2.2 `adc_clk` is the single data-path clock

```
adc_clk ──► axi_ad485x/external_clk    (serial interface, capture)
        ──► axi_pwm_gen/ext_clk         (CNV pulse generation)
        ──► util_cpack2/clk             (channel packing)
        ──► ad485x_dma/fifo_wr_clk      (DMA FIFO write port)
        ──► adc_rstgen/slowest_sync_clk (reset synchronizer)
```

Everything that touches sample data is in one clock domain. This is the key property that makes GPS-alignment straightforward.

### 2.3 `adc_clkgen` MMCM — frequency passthrough

```tcl
CONFIG.CLKIN_PERIOD 5     # 200 MHz input (5 ns period)
CONFIG.VCO_DIV     1
CONFIG.VCO_MUL     6      # VCO = 200 × 6 = 1200 MHz
CONFIG.CLK0_DIV    6      # adc_clk = 1200 / 6 = 200 MHz
CONFIG.CLK1_DIV    3      # adc_fast_clk = 1200 / 3 = 400 MHz (LVDS only)
```

The MMCM is a ×1 passthrough in frequency. Its purpose is clock cleanup, phase adjustability (via AXI Lite), and generating the 400 MHz LVDS fast clock — not frequency conversion. `adc_clk` = `sys_200m_clk` = 200 MHz.

### 2.4 DMA sync mechanism (already in place)

`axi_dmac` is configured with `SYNC_TRANSFER_START=1`. The DMA waits for a pulse on its `sync` input before starting each burst. Currently `util_cpack2/packed_sync` drives this. The GPS design replaces that connection with a 1PPS-derived pulse.

---

## 3. GPS Signal Roles

| Signal | Type | Rate | CC pin needed? | Role |
|---|---|---|---|---|
| `gps_1pps` | data | 1 Hz | No | Rising edge starts each DMA burst |
| `gps_phase_locked` | data | static | No | Resets data path when low; gates CNV output |

No GPS clock signal is used in the FPGA. The 1PPS edge provides sub-microsecond alignment accuracy — sufficient for GPS-synchronized data capture.

---

## 4. Why Clock Gating (BUFGCE) Is Not the Right Approach

The instinct to gate `adc_clk` through a BUFGCE when `gps_phase_locked` is low creates hard problems:

**Metastability on the enable.** `gps_phase_locked` is asynchronous to any FPGA clock. A glitch on the BUFGCE enable produces a partial clock edge — primary cause of silent data corruption.

**State machine corruption on clock stop.** Every flip-flop retains its last value when the clock stops. The DMA, pack, and ADC interface resume from wherever they were — not from a clean idle state. The DMA has multi-state burst arbitration; resuming mid-burst produces garbage samples and AXI protocol violations.

**AXI Lite clock-crossing hazard.** `sys_cpu_clk` continues while `adc_clk` is stopped. Register writes to `axi_ad485x` and `axi_dmac` can issue mid-handshake, permanently hanging the AXI bus.

**The FPGA-correct solution:** keep `adc_clk` running always. Control data flow using synchronous reset and a DMA sync gate:
- `proc_sys_reset` resets the data path when phase lock is lost
- CNV output is ANDed with `phase_locked_sync` to stop conversions
- DMA only starts on a 1PPS pulse while locked

---

## 5. Recommended Design

### 5.1 Architecture

```
                ┌──────────────────────────────────────────────────────┐
                │  FPGA                                                 │
                │                                                       │
sys_200m_clk ───┼──► axi_clkgen ──► adc_clk (200 MHz) ──► data path   │
(PS7, unchanged)│                                                       │
                │                   axi_pwm_gen ──► [CNV gate] ──► cnv │
                │                                        ▲             │
                │                               phase_locked_sync      │
                │                                        │             │
gps_1pps ───────┼──► [2-flop sync] ──► [edge detect] ──►│             │
                │      (adc_clk domain)         dma_sync─┘             │
                │                                    │                 │
                │                                    └──► axi_dmac/sync│
                │                                                       │
gps_phase_locked┼──► [2-flop sync] ──► ~lock ──► adc_rstgen reset      │
                │                   └──► lock ──► CNV gate             │
                └──────────────────────────────────────────────────────┘
```

### 5.2 Behavior on phase-lock loss

1. `gps_phase_locked` goes low.
2. `phase_locked_sync` goes low within 2–3 `adc_clk` cycles.
3. `adc_rstgen/ext_reset_in` de-asserts → entire data path enters reset.
4. CNV gate closes → no more ADC conversions.
5. `dma_sync` can only fire when locked, so DMA will not start a new burst.

On GPS re-lock: reset de-asserts, data path re-initializes, DMA waits for next 1PPS edge.

---

## 6. Available FMC LPC Pins

The ZedBoard FMC LPC connector exposes bank 34 (VCCO = 2.5 V). All existing project signals use this bank. The following pins are free across all three build variants:

| FPGA pin | FMC LPC label | Available | Proposed use |
|---|---|---|---|
| M20 | LA03_P | Free | `gps_1pps` |
| M19 | LA03_N | Free | `gps_phase_locked` |
| L18 | LA04_P | Free | spare |
| L19 | LA04_N | Free | spare |
| N17 | LA00_CC_P | Free | spare (CC-capable; reserve for future clock input) |
| N18 | LA00_CC_N | Free | spare |

`gps_1pps` and `gps_phase_locked` are data signals; no clock-capable pin is required.

---

## 7. New RTL Module: `gps_sync`

```verilog
// gps_sync.v
// Synchronizes GPS control signals into the adc_clk domain.
// Resource: ~10 LUTs, 8 FFs.
module gps_sync (
  input  wire  adc_clk,
  input  wire  gps_1pps,            // asynchronous
  input  wire  gps_phase_locked,    // asynchronous
  output wire  dma_sync,            // one-cycle pulse at 1PPS rising edge (locked only)
  output wire  phase_locked_sync,   // synchronized phase_locked (for reset AND and CNV gate)
  output wire  adc_rst_req          // high when GPS not locked
);

  (* ASYNC_REG = "TRUE" *) reg [1:0] locked_r;
  (* ASYNC_REG = "TRUE" *) reg [1:0] pps_r;

  always @(posedge adc_clk) begin
    locked_r <= {locked_r[0], gps_phase_locked};
    pps_r    <= {pps_r[0],    gps_1pps};
  end

  reg pps_d;
  always @(posedge adc_clk) pps_d <= pps_r[1];

  assign phase_locked_sync = locked_r[1];
  assign adc_rst_req       = ~locked_r[1];
  assign dma_sync          = pps_r[1] & ~pps_d & locked_r[1];

endmodule
```

`ASYNC_REG` tells Vivado to place each synchronizer pair in adjacent flip-flop sites and suppresses false-path timing warnings on the async inputs.

---

## 8. Block Design Changes (`ad485x_fmcz_bd.tcl`)

### 8.1 Revert cnvs_0 test changes

- Remove `create_bd_port -dir I cnvs_0`
- Remove `ad_connect cnvs_0 axi_ad485x/cnvs`
- Remove `ad_connect cnvs_0 cnv`
- Uncomment all `axi_pwm_gen` lines (restore original pwm_gen block)

### 8.2 GPS input ports

```tcl
create_bd_port -dir I gps_1pps
create_bd_port -dir I gps_phase_locked
```

Declare these early (with the other `create_bd_port` calls). Port declarations have no dependency on IP instances and can go anywhere in the script.

### 8.3 Instantiate `gps_sync`

```tcl
ad_ip_instance gps_sync gps_sync_inst
```

Connect signals **after** the IP is instantiated:

```tcl
ad_connect adc_clk          gps_sync_inst/adc_clk
ad_connect gps_1pps         gps_sync_inst/gps_1pps
ad_connect gps_phase_locked gps_sync_inst/gps_phase_locked
```

### 8.4 DMA sync — replace packed_sync with 1PPS trigger

```tcl
# Remove:
ad_connect ad485x_adc_pack/packed_sync ad485x_dma/sync

# Add:
ad_connect gps_sync_inst/dma_sync ad485x_dma/sync
```

### 8.5 Reset gating — AND sys_cpu_resetn with GPS lock

`adc_rstgen/ext_reset_in` is active-low. It must be low (asserted) when either software requests reset OR GPS is unlocked:

```tcl
# Remove:
ad_connect sys_cpu_resetn adc_rstgen/ext_reset_in

# Add a 1-bit AND gate:
ad_ip_instance util_vector_logic gps_reset_and
ad_ip_parameter gps_reset_and CONFIG.C_SIZE 1
ad_ip_parameter gps_reset_and CONFIG.C_OPERATION {and}

# sys_cpu_resetn is active-low (1 = running)
# phase_locked_sync is active-high (1 = locked = do not reset)
# AND of both = reset only when software is NOT resetting AND GPS is locked
ad_connect sys_cpu_resetn                gps_reset_and/Op1
ad_connect gps_sync_inst/phase_locked_sync gps_reset_and/Op2
ad_connect gps_reset_and/Res            adc_rstgen/ext_reset_in
```

### 8.6 CNV gating — AND pwm_0 with phase_locked_sync

```tcl
ad_ip_instance util_vector_logic cnv_gate
ad_ip_parameter cnv_gate CONFIG.C_SIZE 1
ad_ip_parameter cnv_gate CONFIG.C_OPERATION {and}

ad_connect axi_pwm_gen/pwm_0               cnv_gate/Op1
ad_connect gps_sync_inst/phase_locked_sync cnv_gate/Op2
ad_connect cnv_gate/Res                    axi_ad485x/cnvs
ad_connect cnv_gate/Res                    cnv
```

Place these connections **after** both `axi_pwm_gen` and `gps_sync_inst` are instantiated.

### 8.7 Restore pwm_gen AXI slot

```tcl
ad_cpu_interconnect 0x43d00000 axi_pwm_gen
```

---

## 9. Top-Level RTL Changes (`system_top_*.v`)

Apply identically to all three variants:

**Port list — add:**
```verilog
input   gps_1pps,
input   gps_phase_locked,
```

**`system_wrapper` instantiation — add:**
```verilog
.gps_1pps          (gps_1pps),
.gps_phase_locked  (gps_phase_locked),
```

**Remove** the `.cnvs_0` port and connection added during the test.

---

## 10. Constraint File Changes (all three XDC files)

**Remove** the `cnvs_0` entry added during the test.

**Add:**
```tcl
# GPS signals — bank 34, LVCMOS25 (matches all other FMC signals in this project)
set_property -dict {PACKAGE_PIN M20 IOSTANDARD LVCMOS25} [get_ports gps_1pps]          ; ## LA03_P
set_property -dict {PACKAGE_PIN M19 IOSTANDARD LVCMOS25} [get_ports gps_phase_locked]  ; ## LA03_N

# Both are asynchronous to all FPGA clocks; synchronization handled in gps_sync.v
set_false_path -from [get_ports gps_1pps]
set_false_path -from [get_ports gps_phase_locked]
```

---

## 11. Makefile

```makefile
LIB_DEPS += axi_pwm_gen   # restore (was commented out during cnvs_0 test)
```

---

## 12. New Source File

All custom HDL modules live under `zed/hdl/`. This keeps hand-written RTL separate from the generated and vendor files at the `zed/` level.

Add `gps_sync.v` to `system_project.tcl`:

```tcl
adi_project_files {} [list \
  "hdl/gps_sync.v" \
  ...
]
```

Place `gps_sync.v` in the `zed/hdl/` directory.

---

## 13. Implementation Checklist

### Pre-work
- [ ] Revert cnvs_0 test changes (port, connections, XDC entry) in all files
- [ ] Restore `axi_pwm_gen` block (uncomment in `ad485x_fmcz_bd.tcl`)
- [ ] Restore `LIB_DEPS += axi_pwm_gen` in Makefile

### New files
- [ ] Write `gps_sync.v` in `zed/hdl/` (all custom HDL lives there)

### `ad485x_fmcz_bd.tcl`
- [ ] `create_bd_port -dir I gps_1pps` and `gps_phase_locked` (early, with other port declarations)
- [ ] Instantiate `gps_sync_inst` and connect after instantiation
- [ ] Replace `packed_sync → dma/sync` with `gps_sync_inst/dma_sync → dma/sync`
- [ ] Add `gps_reset_and` (`util_vector_logic`) and rewire `adc_rstgen/ext_reset_in`
- [ ] Add `cnv_gate` (`util_vector_logic`) for gated CNV output
- [ ] Restore `ad_cpu_interconnect 0x43d00000 axi_pwm_gen`

### `system_top_*.v` (all three variants)
- [ ] Remove `cnvs_0` port and wrapper connection
- [ ] Add `gps_1pps` and `gps_phase_locked` ports and wrapper connections

### XDC files (all three)
- [ ] Remove `cnvs_0` constraint
- [ ] Add M20 / M19 constraints with `LVCMOS25`
- [ ] Add `set_false_path` for both GPS signals

### `system_project.tcl`
- [ ] Add `gps_sync.v` to `adi_project_files`

---

## 14. Key Caveats

**1PPS alignment accuracy vs. sample clock accuracy.**
DMA burst start is GPS-aligned to within a few `adc_clk` cycles (~5–15 ns at 200 MHz). The sample *rate* accuracy depends on the PS7 oscillator (~20–50 ppm). For applications needing GPS-accurate sample frequency (not just GPS-aligned start), an off-chip synthesizer IC disciplined to the GPS reference clock is required.

**MMCM lock during GPS unlock cycles.**
When GPS loses lock, `adc_clk` continues from the MMCM (which remains locked to `sys_200m_clk`). The data path is held in reset. Re-lock is nearly instantaneous once `gps_phase_locked` goes high again.

**`packed_sync` disconnection.**
`util_cpack2/packed_sync` is left unconnected after the DMA sync is rewired. Verify in Vivado that no other consumers use it; an unconnected output generates a warning but not an error.

**`gps_sync` packaging.**
`gps_sync.v` must either be packaged as a Vivado IP (using the IP Packager flow) for use with `ad_ip_instance`, or the synchronization logic can be built entirely from block design primitives (`util_vector_logic`, `xlconstant`, etc.) without any new Verilog. The Verilog module above is the reference implementation.

---

---

# Implementation Lessons: Adding External Signals to This Project

This section captures the practical lessons learned during the cnvs_0 integration prototype. These apply to any new external signal added to this (or a similar ADI HDL) project.

---

## L1. The Five-Layer Architecture

Every external signal must be declared and connected at each of five layers in order. Missing any one layer produces an error at synthesis or implementation.

```
Physical FPGA pin
      │
      ▼
Layer 1 — XDC constraint file
           Maps port name → FPGA package pin and IO standard
      │
      ▼
Layer 2 — system_top_<mode>.v
           Hand-written RTL; declares all physical ports;
           wires them into system_wrapper
      │
      ▼
Layer 3 — system_wrapper.v  [AUTO-GENERATED — never hand-edit]
           Vivado generates this from the block design;
           automatically gains new ports after BD changes
      │
      ▼
Layer 4 — system.bd  [AUTO-GENERATED — never hand-edit]
           Vivado block design JSON; regenerated by make from the TCL
      │
      ▼
Layer 5 — ad485x_fmcz_bd.tcl
           Source-of-truth TCL script; must be kept manually in sync
           with any block design changes
```

Layers 3 and 4 are auto-generated. You only hand-edit Layers 1, 2, and 5.

---

## L2. Choosing the Right FPGA Package Pin

### L2.1 Find which IO bank the candidate pin lives in

Every IO bank on a Xilinx FPGA has a single supply voltage (VCCO). All pins in that bank must use IO standards compatible with that voltage. Mixing voltages within a bank causes a hard DRC error at placement (`BIVC-1: Conflicting Vcc voltages`).

On the ZedBoard (XC7Z020):
- **Bank 34** — FMC LPC connector, VCCO = 2.5 V → use `LVCMOS25`
- **Bank 35** — FMC LPC connector, VCCO = 2.5 V → use `LVCMOS25`
- **Bank 13** — on-board peripherals (HDMI, I2S, IIC), VCCO = 3.3 V → use `LVCMOS33`

**Quick check:** grep the shared ZedBoard constraint file (`zed_system_constr.xdc`) and all project XDC files for any signal already assigned to the bank. If those signals use `LVCMOS33`, your new signal must also use `LVCMOS33` in that bank, or you must choose a different pin in a 2.5 V bank.

### L2.2 Clock-capable (CC) pins

External signals that will drive an MMCM, PLL, or global clock buffer (`BUFG`) **must** be placed on a clock-capable (CC) pin. Non-CC pins cannot reach global clock routing without generating a `CLOCK_DEDICATED_ROUTE` DRC error.

On the ZedBoard FMC LPC connector, the CC pin pairs in bank 34 are:
- `LA00_CC_P/N` → FPGA pins N17/N18
- `LA01_CC_P/N` → FPGA pins N19/N20
- `LA17_CC_P/N` → FPGA pins B19/B20
- `LA18_CC_P/N` → (check schematic for pin numbers)

**Always** verify the desired CC pin is not already occupied by another signal (e.g. `LA01_CC` and `LA17_CC` are used by the ADC SCKI/SCKO interface).

Data signals (GPIO, status flags, pulse inputs) do **not** need CC pins.

### L2.3 Verify a pin is free

Before assigning any pin, grep all XDC files in the project — including the shared board constraint file — for the candidate package pin:

```
grep -r "N17" *.xdc ../../common/zed/zed_system_constr.xdc
```

If there is no match, the pin is free to use.

---

## L3. Block Design TCL — Connection Ordering Rules

### L3.1 IP must exist before its pins can be connected

`ad_connect <A> <B>` works by resolving both names to BD objects. If either name contains a `/` (IP pin notation), Vivado calls `get_bd_pins <name>`. If the IP instance has not been created yet with `ad_ip_instance`, `get_bd_pins` returns empty. When one operand resolves to nothing, `ad_connect` treats it as a new net name — and `connect_bd_net` rejects net names containing `/` because `/` is illegal in net identifiers.

**Error signature:**
```
ERROR: [BD 41-85] Illegal Name: The name 'axi_ad485x/cnvs' contains illegal characters.
ERROR: [BD 5-4] Error: running connect_bd_net.
```

**Fix:** place all `ad_connect` calls that reference an IP pin *after* the `ad_ip_instance` call for that IP.

### L3.2 `create_bd_port` has no ordering constraint

Port declarations (`create_bd_port -dir I my_signal`) do not depend on any IP instance and can be placed anywhere in the script — typically grouped with the other port declarations near the top.

### L3.3 Correct pattern

```tcl
# Early: declare all BD ports (no ordering constraint)
create_bd_port -dir I gps_1pps
create_bd_port -dir I gps_phase_locked

# ... later, after the IP is instantiated ...

ad_ip_instance gps_sync gps_sync_inst      # <-- IP must exist first

# NOW the pin connections are valid:
ad_connect gps_1pps          gps_sync_inst/gps_1pps
ad_connect gps_phase_locked  gps_sync_inst/gps_phase_locked
ad_connect adc_clk           gps_sync_inst/adc_clk
```

### L3.4 Where to place new connections relative to similar signals

Use the pattern already established in the file. Signals connected to `axi_ad485x` pins (e.g. `busy`, `lvds_cmos_n`) are all connected *after* the full `axi_ad485x` configuration block. Place new connections to the same IP in the same location to guarantee ordering is correct.

---

## L4. Windows 260-Character Path Limit

Vivado uses OOC (Out-Of-Context) synthesis, spawning a sub-process for each IP block. Each sub-process creates a `.Xil` scratch directory in its working directory (the synthesis run folder). The resulting paths look like:

```
<project_root>/<build_dir>/<project>.runs/<ip_synth_run>/.Xil/<vivado_pid>/realtime/<file>.xdc
```

With a deep `<project_root>` and a `<build_dir>` name derived from make parameters (e.g. `LVDSCMOSN1_THREEWSPI0`), this nested structure easily exceeds Windows' hard 260-character path limit, causing synthesis to fail with:

```
ERROR: [Common 17-680] Path length exceeds 260-Byte maximum allowed by Windows
```

### L4.1 How the build directory name is formed

`project-xilinx.mk` constructs `DIR_NAME` from all variables passed on the `make` command line. Each variable name has underscores stripped, and parameters are joined with `_`:

```
make LVDS_CMOS_N=1 THREE_W_SPI=0
→ DIR_NAME = LVDSCMOSN1_THREEWSPI0   (22 chars added to every path)
```

Only pass the parameters your project actually needs. Unnecessary extra parameters (like `THREE_W_SPI` when it is unused) add characters to every path in the build tree.

### L4.2 The `-tempDir` flag and why relative paths make it worse

`project-xilinx.mk` originally passes `-tempDir <path>` to Vivado. This tells Vivado (and its OOC sub-processes) where to put the `.Xil` scratch tree.

**Using a relative path** (the original upstream default, `$(DIR_NAME)/.Xil`) is incorrect on Windows with OOC synthesis. Each OOC sub-process changes its working directory to its own synthesis run folder before launching. The relative path is then resolved from *that* subdirectory, producing:

```
.../LVDSCMOSN1_THREEWSPI0/ad485x_fmcz_zed.runs/some_ip_synth_1/
    LVDSCMOSN1_THREEWSPI0/.Xil/...
```

`LVDSCMOSN1_THREEWSPI0` appears **twice**, adding ~22 extra characters and pushing paths that were near the limit firmly over it.

**Removing `-tempDir` entirely** does not help: without the flag, each OOC sub-process still creates `.Xil` inside its own run directory, producing the same deep nesting.

### L4.3 The correct fix: absolute `-tempDir`

Use `$(shell cygpath -m $(CURDIR))` to produce a forward-slash Windows absolute path that Vivado and all its sub-processes resolve identically regardless of working directory:

```makefile
# In project-xilinx.mk, the DIR_NAME branch:
VIVADO := vivado \
  -tempDir $(shell cygpath -m $(CURDIR))/$(DIR_NAME)/.Xil \
  -log $(DIR_NAME)/vivado.log \
  -journal $(DIR_NAME)/vivado.jou \
  -mode batch -source
```

With this, every OOC sub-process writes temp files to the same absolute location at the build root, and `.Xil` never appears inside an individual synthesis run directory.

The no-`DIR_NAME` branch (building without command-line parameters) has a shorter base path that fits under 260 chars even with per-run `.Xil` directories, so it can safely omit `-tempDir`:

```makefile
# Without DIR_NAME:
VIVADO := vivado -mode batch -source
```

### L4.4 Path length budget

For the LVDS build (`LVDSCMOSN1_THREEWSPI0`) on this machine, the critical path is:

| Segment | Chars |
|---|---|
| `C:/Users/shaan/Documents/lf-radio/ad4858_cnv_pin_external/projects/ad485x_fmcz/zed/` | 83 |
| `LVDSCMOSN1_THREEWSPI0/` | 22 |
| `ad485x_fmcz_zed.runs/` | 21 |
| `system_axi_gp0_interconnect_imp_auto_pc_0_synth_1/` | 50 |
| `.Xil/Vivado-XXXX-host/realtime/` | ~36 |
| `system_axi_gp0_interconnect_imp_auto_pc_0_synth.xdc` | 51 |
| **Total** | **~263** |

Removing `.Xil` from inside the synthesis run folder (via absolute `-tempDir`) drops the path to ~213 characters — safely under 260.

---

## L6. Module Reference in BD: File Must Be Added Before BD TCL Runs

### L6.1 Root cause

`adi_project` (called first in `system_project.tcl`) creates the Vivado project **and** immediately sources `system_bd.tcl` → `ad485x_fmcz_bd.tcl`. Only after `adi_project` returns does `adi_project_files` add the hand-written RTL sources to `sources_1`. Any `create_bd_cell -type module -reference` call in the BD TCL therefore runs before the file exists in the fileset.

**Error signature:**
```
CRITICAL WARNING: [filemgmt 20-730] Could not find a top module in the fileset sources_1.
ERROR: [filemgmt 56-587] Failed to resolve reference. Nothing was found in the project to match the name gps_sync
ERROR: [BD 41-1690] Unable to resolve module-source based on inputs: gps_sync
ERROR: [BD 5-7] Error: running create_bd_cell -type module -reference gps_sync -name gps_sync_inst .
```

The critical warning "Could not find a top module" after `update_compile_order` is the tell — it means `sources_1` is empty, confirming the file was never added.

### L6.2 Fix

Add the file directly in `system_bd.tcl`, **before** sourcing `ad485x_fmcz_bd.tcl`. `file normalize` converts the relative path to absolute using the working directory (always `zed/` when Vivado is invoked by make):

```tcl
# In system_bd.tcl, before sourcing ad485x_fmcz_bd.tcl:
add_files -norecurse -fileset sources_1 [file normalize "hdl/gps_sync.v"]
source ../common/ad485x_fmcz_bd.tcl
```

Do **not** call `update_compile_order -fileset sources_1` here. In Vivado 2025.1, calling it mid-BD-creation (before the top-level RTL files have been added) triggers an internal scan that produces a "Could not find top module" critical warning and leaves Vivado in a state where subsequent IP creation (`proc_sys_reset`, etc.) fails with "couldn't read file ... invalid argument". `add_files` alone is sufficient — Vivado resolves the module reference when `create_bd_cell -type module -reference` is called.

### L6.3 Clean-build: mref xgui scaffold must be pre-created

In Vivado 2025.1, `create_bd_cell -type module -reference` also requires the file `{proj}.gen/sources_1/bd/mref/{module}/xgui/{module}_v1_0.tcl` to exist. Vivado auto-generates this file once on the first non-clean build and caches it; a `make clean` deletes it. On a clean build it is missing, producing:

```
couldn't read file ".../mref/gps_sync/xgui/gps_sync_v1_0.tcl": no such file or directory
ERROR: [IP_Flow 19-3428] Failed to create Customization object gps_sync_inst
ERROR: [BD 41-1699] Unable to add reference type cell for reference-module 'gps_sync'
```

Pre-create a minimal stub in `system_bd.tcl` before sourcing `ad485x_fmcz_bd.tcl`:

```tcl
set _pdir [get_property DIRECTORY [current_project]]
set _pname [current_project]
set _xdir "${_pdir}/${_pname}.gen/sources_1/bd/mref/gps_sync/xgui"
file mkdir ${_xdir}
set _fh [open "${_xdir}/gps_sync_v1_0.tcl" w]
puts ${_fh} "proc init_gui { IPINST } {}"
close ${_fh}
unset _pdir _pname _xdir _fh
```

Files in `hdl/` that are needed as BD module references must be added here. `adi_project_files` in `system_project.tcl` is too late for this purpose (though it can be left in for documentation — Vivado ignores duplicate `add_files` calls).

### L6.4 xgui scaffold content: minimal stub is insufficient in Vivado 2025.1

The Phase 1 implementation used a single-line stub in `hdl/gps_sync_v1_0.tcl`:
```tcl
proc init_gui { IPINST } {}
```

In subsequent builds (or when Vivado's xgui validation tightens), `create_bd_cell -type module -reference` fails with:
```
ERROR: [Common 17-232]  (empty message)
ERROR: [IP_Flow 19-883] Failed to create TCL scope '::ipgui_<project>_xilinx_com_module_ref_gps_sync_1_0_0' for IP GUI
ERROR: [IP_Flow 19-3428] Failed to create Customization object gps_sync_inst
```

**Root cause:** Vivado requires `ipgui::add_param` and `ipgui::add_page` calls inside `init_gui`. The empty body `{}` fails the TCL scope instantiation step.

**Fix:** Update `hdl/gps_sync_v1_0.tcl` to include the calls, wrapped in `catch` (see §L6.7 for why `catch` is required):
```tcl
# Definitional proc to organize widgets for parameters.
proc init_gui { IPINST } {
  catch {ipgui::add_param $IPINST -name "Component_Name"}
  catch {ipgui::add_page  $IPINST -name "Page 0"}
}
```

### L6.5 `file normalize` in `system_bd.tcl` resolves against Vivado's CWD, not `zed/`

When Vivado sources `system_bd.tcl` it does **not** change its working directory to `zed/`. The CWD is the build output directory (e.g. `LVDSCMOSN1/`). Any `file normalize "relative/path"` call in `system_bd.tcl` resolves the relative path from `LVDSCMOSN1/`, not from `zed/`.

**Error signature:** The scaffold copy silently fails (no Tcl error; `file copy` just doesn't find the source), leaving the xgui directory empty. On the next `create_bd_cell -type module -reference`, Vivado reports:
```
couldn't read file ".../LVDSCMOSN1/.../gps_sync/xgui/gps_sync_v1_0.tcl": no such file or directory
```

A secondary symptom: if `get_property DIRECTORY` also returns a relative path, the xgui directory itself is created at a doubly-nested location (e.g. `LVDSCMOSN1/LVDSCMOSN1/.../xgui/`).

**Fix:** Use `[info script]` to obtain the absolute path of the currently-executing script, then construct all paths relative to that:
```tcl
# Correct — CWD-independent
set _script_dir [file dirname [file normalize [info script]]]
add_files -norecurse -fileset sources_1 \
  [file join ${_script_dir} "hdl/gps_sync.v"]
file copy -force [file join ${_script_dir} "hdl/gps_sync_v1_0.tcl"] ${_xdir}

# Wrong — resolves against Vivado's CWD (LVDSCMOSN1/), not zed/
add_files -norecurse -fileset sources_1 [file normalize "hdl/gps_sync.v"]
file copy [file normalize "hdl/gps_sync_v1_0.tcl"] ${_xdir}
```

### L6.6 Use `file copy -force` for the xgui scaffold — never guard with `if {![file exists]}`

The original `system_bd.tcl` used:
```tcl
if {![file exists "${_xdir}/gps_sync_v1_0.tcl"]} {
  file copy ...
}
```

This means on any incremental build (where the xgui file already exists from a prior run), the copy is **skipped**. If `hdl/gps_sync_v1_0.tcl` is updated (e.g., to add `catch` blocks), the in-build copy stays stale and the fix never reaches the build.

**Fix:** Always force-copy unconditionally. `file mkdir` in Tcl is already idempotent — it succeeds silently if the directory exists:
```tcl
file mkdir ${_xdir}
file copy -force [file join ${_script_dir} "hdl/gps_sync_v1_0.tcl"] ${_xdir}
```

### L6.7 `ipgui::add_param` throws an empty-string error for module-reference IPINST objects

Even with the correct `init_gui` body (§L6.4), Vivado 2025.1 may still fail with:
```
ERROR: [Common 17-232]  (blank message)
ERROR: [IP_Flow 19-883] Failed to create TCL scope '...'
```

**Root cause:** `[Common 17-232]` with a blank message means a Tcl `error` was raised inside the slave interpreter but with an empty string. For `create_bd_cell -type module -reference`, the IPINST object passed to `init_gui` is a module-reference object, not a packaged-IP object. `ipgui::add_param` and `ipgui::add_page` expect a packaged-IP IPINST and throw an empty-string error when given a module-reference IPINST.

**Fix:** Wrap the calls in `catch {}` so the error is absorbed and does not propagate to the scope-creation machinery:
```tcl
proc init_gui { IPINST } {
  catch {ipgui::add_param $IPINST -name "Component_Name"}
  catch {ipgui::add_page  $IPINST -name "Page 0"}
}
```

The proc body is non-empty (satisfying §L6.4), and the failed ipgui calls do not abort scope creation.

---

## L7. Vivado 2025.1 Rodin Slave Interpreter Pool Bug

Adding IP instances to a block design increments Vivado's internal rodin slave interpreter counter. In Vivado 2025.1, when the total BD IP count crosses a specific threshold (~35 instances), the interpreter assigned to a subsequent IP fails to initialize, producing:

```
ERROR: [Common 17-233] Error initializing slave interpreter 'rodin:slave35'.
'couldn't read file "C:/Xilinx/2025.1/Vivado\scripts\builtin.tcl": invalid argument'.
ERROR: [IP_Flow 19-883] Failed to create TCL scope '::ipgui_..._axi_hp1_interconnect_0_0'
ERROR: [IP_Flow 19-3428] Failed to create Customization object axi_hp1_interconnect
```

Note the mixed-slash path (`Vivado\scripts`) in the error message — this is a Vivado internal path-resolution bug triggered by the slave numbering reaching the threshold.

**The affected IP is whichever one lands at the threshold slot** — in this project it was `axi_hp1_interconnect` when `xlslice_phase_locked` was added. The error appears unrelated to the IP itself.

**Fix:** Minimize BD IP instance count. Do not add wrapper IPs inside the BD (e.g. `xlslice`, extra `util_vector_logic`) when the same function can be achieved by wiring a signal from `system_top.v` as a new BD port. Each avoided BD IP reduces the risk of hitting the threshold on future builds.

**Diagnostic:** If the error is on a standard IP that has never caused problems before (like `axi_hp1_interconnect` or `proc_sys_reset`), count the total BD IP instances and compare against a previously-working build — a newly added IP is likely the cause, even if it appears earlier in the TCL.

---

## L8. Wire BD Signals from `system_top` — Do Not Extract Inside the BD

When a signal that exists in `system_top.v` (e.g. `gpio_i[11]`, a bit of a bus) is needed inside the block design, there are two approaches:

**Option A — BD-internal extraction (xlslice or similar):**
```tcl
ad_ip_instance xlslice xlslice_phase_locked
ad_ip_parameter xlslice_phase_locked CONFIG.DIN_WIDTH 64
ad_ip_parameter xlslice_phase_locked CONFIG.DIN_FROM 11
ad_ip_parameter xlslice_phase_locked CONFIG.DIN_TO   11
ad_connect gpio_i xlslice_phase_locked/Din
```

**Option B — New 1-bit BD port wired from `system_top.v`:**
```tcl
# In ad485x_fmcz_bd.tcl:
create_bd_port -dir I gps_phase_locked

# In system_top_*.v:
.gps_phase_locked (gpio_i[11])
```

**Always prefer Option B.** Reasons:
1. Each `ad_ip_instance` call adds a BD IP and increments the rodin slave pool (§L7).
2. Option B is simpler: the bit extraction is a Verilog subscript, not an IP instance.
3. Option B makes the signal visible in the `system_top` port list, improving readability and XDC traceability.
4. `set_false_path -from [get_ports {gpio_bd[11]}]` in the XDC already covers the async path from the physical pin — no additional constraint is needed for the BD port.

The only reason to use Option A is if the source bus (`gpio_i`) is not available at the `system_top` boundary and cannot be made available without significant restructuring.

---

## L5. Summary: External Signal Integration Workflow

The following order of operations avoids all the errors encountered in this session:

1. **Identify the target FPGA pin.** Confirm it is free (grep all XDC files). Check which IO bank it belongs to and confirm the VCCO matches your signal's IO standard. If the signal is a clock, confirm the pin is CC-capable.

2. **Add XDC constraint (Layer 1).** Use `set_property -dict {PACKAGE_PIN <pin> IOSTANDARD <std>} [get_ports <name>]`. For asynchronous data inputs, add `set_false_path -from [get_ports <name>]`. For clock inputs, add `create_clock`.

3. **Add port to `system_top_<mode>.v` (Layer 2).** Add the port to the module port list (correct direction), and add the corresponding `.signal(signal)` connection in the `system_wrapper` instantiation.

4. **Update `ad485x_fmcz_bd.tcl` (Layer 5).** Declare the BD port with `create_bd_port` near the top of the file. Add `ad_connect` calls *after* the IP instance they reference is created with `ad_ip_instance`. Follow the grouping already established in the file (e.g. all `axi_ad485x` connections go in the same block as the existing `busy` and `lvds_cmos_n` connections).

5. **Run the build.** Vivado regenerates `system.bd` and `system_wrapper.v` (Layers 3 and 4) automatically from the TCL. Do not hand-edit those files.

6. **If the build fails with path-length errors**, verify that `project-xilinx.mk` uses an absolute path for `-tempDir` in the `DIR_NAME` branch (see §L4.3). Do not pass unnecessary make parameters that inflate `DIR_NAME`.

---

# Iterative Development Workflow

This section is written for a future Claude session continuing GPS sync implementation after the initial code changes are in place. It describes the build-test-fix loop, how to interpret the Vivado log, and how to configure the session for autonomous operation.

---

## I1. Build Command and Paths

All commands are run from the `zed/` directory:

```
(repo_root)/projects/ad485x_fmcz/zed/
```

**Primary build command (LVDS, 4-wire SPI):**
```bash
make LVDS_CMOS_N=1 THREE_W_SPI=0
```

**Log file location** (created/updated each build):
```
(repo_root)/projects/ad485x_fmcz/zed/LVDSCMOSN1_THREEWSPI0/ad485x_fmcz_zed_vivado.log
```

**Other build variants** (for reference — only test the LVDS build unless specifically validating another variant):
```bash
make LVDS_CMOS_N=0 THREE_W_SPI=0   # CMOS octa (sdo[0..7])
make LVDS_CMOS_N=0 THREE_W_SPI=1   # CMOS quad (sdo[0..3])
```

---

## I2. Reading the Vivado Log

The log file is large (~5000+ lines). Do not read it in full. Use targeted searches:

**Check overall pass/fail:**
```bash
grep -E "^(ERROR|WARNING|INFO.*Finished)" LVDSCMOSN1_THREEWSPI0/ad485x_fmcz_zed_vivado.log | tail -50
```

**Find first fatal error:**
```bash
grep -n "^ERROR" LVDSCMOSN1_THREEWSPI0/ad485x_fmcz_zed_vivado.log | head -20
```

**Read context around a specific error** (e.g., line 1234):
Use `Read` tool with `offset` and `limit` to read 30–40 lines around the error line number.

**Check if implementation succeeded:**
```bash
grep -c "Finished Implementation" LVDSCMOSN1_THREEWSPI0/ad485x_fmcz_zed_vivado.log
```
Output `1` = implementation complete. Output `0` = failed before or during implementation.

**Check if bitstream/XSA was generated:**
```bash
grep "Finished Writing Device Image" LVDSCMOSN1_THREEWSPI0/ad485x_fmcz_zed_vivado.log
```

---

## I3. Common Error Patterns and Fixes

| Error prefix / keyword | Likely phase | See |
|---|---|---|
| `[BD 41-85] Illegal Name` | Block design TCL | §L3 — `ad_connect` ordering |
| `[DRC BIVC-1]` | Implementation | §L2 — wrong IO bank / voltage mismatch |
| `[Common 17-680] Path length` | OOC synthesis | §L4 — absolute `-tempDir` |
| `[BD 41-1839]` / `port not found` | Block design TCL | Port declared but IP not instantiated yet, or typo |
| `[Synth 8-6090]` / `signal not in port list` | RTL synthesis | Signal added to `ad_connect` but missing from `system_top_*.v` port list |
| `[IP_Flow 19-3656]` / `IP not found` | Block design | IP name wrong in `ad_ip_instance`, or library not built (`LIB_DEPS` missing) |
| `[DRC UCIO-1]` / `unconstrained port` | Implementation | Port declared in `system_top_*.v` and BD but no matching XDC entry |
| `[Timing 38-282]` / `timing constraint not met` | Implementation | Usually non-fatal warning; check if it's on a `set_false_path` signal |

When an error is found: read the 10–20 log lines before and after it for full context before editing any source file.

---

## I4. Iterative Fix Loop

Each iteration:

1. **Read the log** — identify the first `ERROR` line and its context.
2. **Identify the layer** — which file caused the error (XDC, `system_top_*.v`, `ad485x_fmcz_bd.tcl`, or a library).
3. **Edit the file** — make the minimal change that addresses the error.
4. **Clean if needed** — some errors require a clean build:
   ```bash
   make clean
   ```
   Only run `make clean` if the error is in block design TCL or constraint files. Synthesis-only errors (RTL) can usually be fixed without cleaning.
5. **Rebuild:**
   ```bash
   make LVDS_CMOS_N=1 THREE_W_SPI=0
   ```
6. **Repeat** until `grep "Finished Writing Device Image"` returns a match.

**Do not make multiple speculative changes in a single iteration.** Change one thing, rebuild, confirm the error is gone before addressing the next.

---

## I5. Session Setup for Unsupervised Operation

### I5.1 What "unsupervised" means here

Claude will run builds, read logs, edit source files, and re-run builds without stopping to ask for approval at each step. This requires the session to be configured so all tool calls are auto-approved.

### I5.2 User setup — before starting the session

**Option A — Max mode (recommended for long builds):**
Launch Claude Code with auto-approve enabled:
```bash
claude --dangerously-skip-permissions
```
This skips all permission prompts for the session. Use this only in a trusted working directory with no secrets at risk.

**Option B — Per-session in the Claude Code UI:**
In the Claude Code interactive session, type:
```
/permissions
```
and enable auto-approve for Bash, Read, Edit, Write, and Glob tools. This is safer than `--dangerously-skip-permissions` because it still prompts for network and agent tools.

**Option C — CLAUDE.md persistent rule:**
Add to `(repo_root)/projects/ad485x_fmcz/zed/CLAUDE.md` (create if absent):
```markdown
# Session Permissions
Auto-approve all local file and shell tool calls without prompting.
The working directory is a local HDL project with no secrets.
Do not ask for confirmation before running make, reading logs, or editing source files.
```
This persists across sessions without requiring a CLI flag each time.

### I5.3 Claude instructions — initial prompt for a new session

Paste the following as the opening message to a new Claude session when you want it to execute the GPS sync implementation autonomously:

---

> **Context:** You are continuing the GPS sync implementation for the ad485x_fmcz_zed Vivado project. The full design plan and implementation lessons are in:
> ```
> (repo_root)/projects/ad485x_fmcz/zed/gps_sync_design_plan.md
> ```
> Read that document first — it has architecture, RTL module code, block design changes, and the implementation checklist (Section 13).
>
> **Working directory:** `(repo_root)/projects/ad485x_fmcz/zed/`
>
> **Build command:** `make LVDS_CMOS_N=1 THREE_W_SPI=0`  
> **Log file:** `LVDSCMOSN1_THREEWSPI0/ad485x_fmcz_zed_vivado.log`
>
> **Your task:** Work through the checklist in Section 13. After each group of changes, run the build. If it errors, read the log, fix the error, and rebuild. Repeat until the build completes with "Finished Writing Device Image" in the log.
>
> **Constraints:**
> - Do not ask for confirmation before running make, reading files, or editing source files.
> - Make one targeted fix per build iteration — do not batch speculative changes.
> - Do not modify `system_wrapper.v` or `system.bd` directly; they are auto-generated.
> - If you encounter an error not covered by the lessons in the design plan, document it in the plan under a new `L6` lesson before continuing.

---

### I5.4 Checkpointing between sessions

If a session ends mid-way, the next session can determine current state by:

1. **Check which checklist items are done:** Read `gps_sync_design_plan.md` Section 13 and compare against actual file contents with `grep`.
2. **Check last build result:** Run `grep -c "Finished Writing Device Image" LVDSCMOSN1_THREEWSPI0/ad485x_fmcz_zed_vivado.log`. If `0`, read the last ERROR in the log to understand where it stopped.
3. **Check git status:** `git diff --stat` shows which files have been modified, confirming which implementation steps have been applied.

This three-check sequence takes under 60 seconds and reliably reconstructs progress state without reading a long transcript.
