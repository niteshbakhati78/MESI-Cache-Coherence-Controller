// tb_coherence_ref.sv
// Transaction-level scoreboard for coherence_system using an INDEPENDENT,
// spec-derived reference model (tb/mesi_ref_pkg.sv, ported from the Python
// spec rather than the RTL). Implements verification-plan items 1 and 2:
//
//   item 1: independent reference model, compared at transaction boundaries
//   item 2: data-value invariant (every read == most recent write to that word,
//           tracked in a replacement-independent shadow memory) + SWMR checked
//           every cycle on the DUT state arrays.
//
// Stimulus: constrained-random sequential transactions over a narrow address
// space (2 sets x 3 tags) to force conflict misses, evictions, sharing,
// upgrades and interventions. One transaction completes (ack) before the next
// starts, so the DUT is quiescent at each comparison point.

`timescale 1ns/1ps

import mesi_ref_pkg::*;

module tb_coherence_ref;

  localparam int NUM_SETS   = 16;
  localparam int NUM_WAYS   = 2;
  localparam int LINE_WORDS = 4;
  localparam int WORD_W     = 32;
  localparam int L2_LATENCY = 4;
  localparam int L2_LINES   = 256;

  localparam bit [1:0] ST_I = 2'd0, ST_S = 2'd1, ST_E = 2'd2, ST_M = 2'd3;

  localparam int N_OPS   = 500;
  localparam int RD_PCT  = 60;    // percent reads
  int seed = 1;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic              rst_n;
  logic              cpu0_req, cpu0_we;  logic [31:0] cpu0_addr;  logic [31:0] cpu0_wdata;
  logic [31:0]       cpu0_rdata;         logic cpu0_ack;
  logic              cpu1_req, cpu1_we;  logic [31:0] cpu1_addr;  logic [31:0] cpu1_wdata;
  logic [31:0]       cpu1_rdata;         logic cpu1_ack;

  coherence_system #(
    .NUM_SETS (NUM_SETS), .NUM_WAYS (NUM_WAYS), .LINE_WORDS (LINE_WORDS),
    .WORD_W (WORD_W), .L2_LINES (L2_LINES), .L2_LATENCY (L2_LATENCY)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .cpu0_req (cpu0_req), .cpu0_we (cpu0_we), .cpu0_addr (cpu0_addr),
    .cpu0_wdata (cpu0_wdata), .cpu0_rdata (cpu0_rdata), .cpu0_ack (cpu0_ack),
    .cpu1_req (cpu1_req), .cpu1_we (cpu1_we), .cpu1_addr (cpu1_addr),
    .cpu1_wdata (cpu1_wdata), .cpu1_rdata (cpu1_rdata), .cpu1_ack (cpu1_ack)
  );

  mesi_ref_model ref_model;
  logic [31:0]   shadow [int];      // word-addressed golden memory (default 0)

  int pass_count = 0, fail_count = 0;
  int data_checks = 0, state_checks = 0, swmr_fails = 0;

  task automatic tick; @(posedge clk); #1ps; endtask

  task automatic check(input string name, input logic cond);
    if (cond) pass_count++;
    else begin $display("  FAIL @%0t: %s", $time, name); fail_count++; end
  endtask

  // ── DUT drivers (sequential; wait for ack) ─────────────────────────────
  task automatic c0_op(input logic we, input logic [31:0] addr, input logic [31:0] wd,
                       output logic [31:0] rd);
    automatic int t;
    cpu0_req = 1'b1; cpu0_we = we; cpu0_addr = addr; cpu0_wdata = wd;
    for (t = 0; t < 300; t++) begin if (cpu0_ack) break; tick(); end
    if (!cpu0_ack) $fatal(1, "[TB] core0 ack timeout @%0t", $time);
    rd = cpu0_rdata;
    cpu0_req = 1'b0; cpu0_we = 1'b0; tick();
  endtask

  task automatic c1_op(input logic we, input logic [31:0] addr, input logic [31:0] wd,
                       output logic [31:0] rd);
    automatic int t;
    cpu1_req = 1'b1; cpu1_we = we; cpu1_addr = addr; cpu1_wdata = wd;
    for (t = 0; t < 300; t++) begin if (cpu1_ack) break; tick(); end
    if (!cpu1_ack) $fatal(1, "[TB] core1 ack timeout @%0t", $time);
    rd = cpu1_rdata;
    cpu1_req = 1'b0; cpu1_we = 1'b0; tick();
  endtask

  // ── DUT state lookup (by address, via tag match) ───────────────────────
  function automatic logic [1:0] dut_state(input int core, input logic [31:0] addr);
    logic [3:0] s; logic [23:0] t;
    s = addr[7:4]; t = addr[31:8];
    for (int w = 0; w < NUM_WAYS; w++) begin
      if (core == 0) begin
        if (dut.l1_0.state_arr[s][w] != ST_I && dut.l1_0.tag_arr[s][w] == t)
          return dut.l1_0.state_arr[s][w];
      end else begin
        if (dut.l1_1.state_arr[s][w] != ST_I && dut.l1_1.tag_arr[s][w] == t)
          return dut.l1_1.state_arr[s][w];
      end
    end
    return ST_I;
  endfunction

  function automatic logic [31:0] shadow_rd(input logic [31:0] addr);
    int k; k = addr >> 2;
    if (shadow.exists(k)) return shadow[k];
    return '0;
  endfunction

  // ── Apply one transaction to DUT + model, then check ───────────────────
  task automatic do_op(input int core, input logic we, input logic [31:0] addr,
                       input logic [31:0] val);
    logic [31:0] dut_rd, exp_rd;
    string tag;
    dut_rd = '0;

    if (core == 0) c0_op(we, addr, val, dut_rd);
    else           c1_op(we, addr, val, dut_rd);

    if (we) begin
      ref_model.write(core, addr, val);
      shadow[addr >> 2] = val;
    end else begin
      exp_rd = ref_model.read(core, addr);
      tag = $sformatf("READ c%0d @%h -> dut=%h ref=%h shadow=%h",
                      core, addr, dut_rd, exp_rd, shadow_rd(addr));
      check({"data(ref): ",    tag}, dut_rd === exp_rd);
      check({"data(shadow): ", tag}, dut_rd === shadow_rd(addr));
      data_checks += 2;
    end

    // State comparison (both ops), both cores, for the touched line.
    check($sformatf("state c0 @%h dut=%0d ref=%0d", addr, dut_state(0, addr), ref_model.peek_state(0, addr)),
          dut_state(0, addr) === ref_model.peek_state(0, addr));
    check($sformatf("state c1 @%h dut=%0d ref=%0d", addr, dut_state(1, addr), ref_model.peek_state(1, addr)),
          dut_state(1, addr) === ref_model.peek_state(1, addr));
    state_checks += 2;
  endtask

  // ── Random address over a narrow space (2 sets x 3 tags x 4 words) ─────
  function automatic logic [31:0] rand_addr();
    int s, t, woff;
    s    = $urandom % 2;           // sets 0,1
    t    = $urandom % 3;           // tags 0,1,2  (3 > NUM_WAYS => evictions)
    woff = $urandom % LINE_WORDS;  // word 0..3
    return (t << 8) | (s << 4) | (woff << 2);
  endfunction

  // ── SWMR safety check on the DUT, every cycle after reset ──────────────
  task automatic swmr_cycle_check();
    logic [1:0] a, b; logic [23:0] ta, tb;
    for (int s = 0; s < NUM_SETS; s++) begin
      for (int w0 = 0; w0 < NUM_WAYS; w0++) begin
        for (int w1 = 0; w1 < NUM_WAYS; w1++) begin
          a = dut.l1_0.state_arr[s][w0]; ta = dut.l1_0.tag_arr[s][w0];
          b = dut.l1_1.state_arr[s][w1]; tb = dut.l1_1.tag_arr[s][w1];
          if (a != ST_I && b != ST_I && ta == tb) begin
            if ((a == ST_M && b == ST_M) ||
                (a == ST_M && b == ST_S) || (a == ST_S && b == ST_M) ||
                (a == ST_E && b != ST_I) || (b == ST_E && a != ST_I)) begin
              $display("  SWMR FAIL @%0t: set=%0d tag=%h l0=%0d l1=%0d", $time, s, ta, a, b);
              swmr_fails++;
            end
          end
        end
      end
    end
  endtask

  bit run_swmr = 0;
  always @(posedge clk) if (run_swmr) swmr_cycle_check();

  // ── Main ────────────────────────────────────────────────────────────────
  initial begin
    ref_model = new();
    rst_n = 1'b0;
    cpu0_req = 0; cpu0_we = 0; cpu0_addr = 0; cpu0_wdata = 0;
    cpu1_req = 0; cpu1_we = 0; cpu1_addr = 0; cpu1_wdata = 0;

    repeat (4) tick();
    // Zero-initialise DUT L2 so it matches the model's zero default.
    for (int i = 0; i < L2_LINES; i++) dut.l2.mem[i] = '0;
    rst_n = 1'b1;
    repeat (2) tick();
    run_swmr = 1;

    $display("=== tb_coherence_ref: independent ref-model scoreboard ===");
    $display("    %0d random transactions, 2 sets x 3 tags x 4 words", N_OPS);

    for (int i = 0; i < N_OPS; i++) begin
      automatic int          core = $urandom % 2;
      automatic logic        we   = ($urandom % 100) < (100 - RD_PCT);
      automatic logic [31:0] a    = rand_addr();
      automatic logic [31:0] v    = 32'hD000_0000 | i;
      do_op(core, we, a, v);
    end

    run_swmr = 0;
    $display("\n=== tb_coherence_ref RESULTS ===");
    $display("checks: data=%0d state=%0d | PASS=%0d FAIL=%0d | SWMR fails=%0d",
             data_checks, state_checks, pass_count, fail_count, swmr_fails);
    if (fail_count == 0 && swmr_fails == 0)
      $display("tb_coherence_ref: PASS (DUT matches independent spec model)");
    else
      $display("tb_coherence_ref: FAIL");
    $finish;
  end

  initial begin #2000000; $fatal(1, "[TB] watchdog timeout"); end

endmodule
