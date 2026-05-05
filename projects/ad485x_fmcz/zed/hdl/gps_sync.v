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

  assign phase_locked_sync = locked_r[1];
  assign adc_rst_req       = ~locked_r[1];
  assign dma_sync          = pps_r[1] & ~pps_d & locked_r[1];

endmodule
