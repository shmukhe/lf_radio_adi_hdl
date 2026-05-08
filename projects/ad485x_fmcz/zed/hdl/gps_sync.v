// SPDX short identifier: ADIBSD
// Two-flop synchronizer + edge detector for GPS 1PPS and phase_locked signals.
// Resource: ~10 LUTs, 8 FFs.
`timescale 1ns/100ps

module gps_sync (
  input  wire  adc_clk,
  input  wire  gps_1pps,
  input  wire  gps_phase_locked,
  output wire  dma_sync,
  output wire  phase_locked_sync,
  output wire  adc_rst_req
);

  (* ASYNC_REG = "TRUE" *) reg [1:0] locked_r;
  (* ASYNC_REG = "TRUE" *) reg [1:0] pps_r;

  always @(posedge adc_clk) begin
    locked_r <= {locked_r[0], gps_phase_locked};
    pps_r    <= {pps_r[0],    gps_1pps};
  end

  reg pps_d;
  always @(posedge adc_clk) pps_d <= pps_r[1];

  // Hold dma_sync high for 300 adc_clk cycles after the 1PPS rising edge so
  // it is guaranteed to be coincident with fifo_wr_en (adc_valid), which the
  // axi_dmac src_fifo_inf requires in the same cycle to latch the sync event.
  // At 1 MSPS / 200 MHz adc_clk: one sample period = 200 cycles; 300 cycles
  // spans at least one full sample period with margin.
  reg [8:0] sync_hold;
  always @(posedge adc_clk) begin
    if (!locked_r[1])
      sync_hold <= 9'd0;
    else if (pps_r[1] & ~pps_d)
      sync_hold <= 9'd300;
    else if (sync_hold != 9'd0)
      sync_hold <= sync_hold - 9'd1;
  end

  assign phase_locked_sync = locked_r[1];
  assign adc_rst_req       = ~locked_r[1];
  assign dma_sync          = (sync_hold != 9'd0);

endmodule
