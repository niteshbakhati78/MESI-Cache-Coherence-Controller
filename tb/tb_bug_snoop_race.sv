// tb_bug_snoop_race.sv
// Directed reproduction test for BUG-1: snoop / FSM write-after-write race.
//
// Scenario (unit level, single l1_cache_controller):
//   1. Bring a line into Exclusive (read miss + fill) in a known set/way.
//   2. Issue a CPU WRITE to it. On the next cycle the FSM is in FSM_HIT_ACK
//      and is about to upgrade the entry E->M.
//   3. In that SAME cycle, drive a snoop for the same line (as if the other
//      core is accessing it on the bus).
//
// Two snoop variants, same root cause:
//   A) BUS_RD snoop  -> MESI spec: this cache must downgrade E->S.
//   B) BUS_RDX snoop -> MESI spec: this cache must invalidate the entry.
//
// Buggy RTL applies the snoop block BEFORE the FSM case, so the FSM's
// state_arr<=ST_M nonblocking write (later in the block) overrides the snoop's
// state write. The entry is left MODIFIED. For BUS_RDX the snoop still clears
// the tag, so the entry becomes a corrupt phantom line (state=M, tag=0) and the
// CPU's write is lost; for BUS_RD the entry stays wrongly M (should be S),
// which at system level is an S+M coherence violation.
//
// Checks inspect the RAW physical entry (NOT a tag-filtered lookup), because
// the tag is itself corrupted in the BUS_RDX case. Fails on buggy RTL, passes
// after the fix. See docs/BUGS_FOUND.md.

`timescale 1ns/1ps

module tb_bug_snoop_race;

  localparam int NUM_SETS   = 16;
  localparam int NUM_WAYS   = 2;
  localparam int LINE_WORDS = 4;
  localparam int WORD_W     = 32;
  localparam int LINE_W     = LINE_WORDS * WORD_W;

  localparam logic [1:0] ST_I = 2'd0;
  localparam logic [1:0] ST_S = 2'd1;
  localparam logic [1:0] ST_E = 2'd2;
  localparam logic [1:0] ST_M = 2'd3;

  localparam logic [1:0] OP_RD   = 2'd0;
  localparam logic [1:0] OP_RDX  = 2'd1;
  localparam logic [1:0] OP_UPGR = 2'd2;
  localparam logic [1:0] OP_WB   = 2'd3;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic              rst_n;
  logic              cpu_req, cpu_we;
  logic [31:0]       cpu_addr;
  logic [WORD_W-1:0] cpu_wdata, cpu_rdata;
  logic              cpu_ack;

  logic                bus_ack;
  logic [LINE_W-1:0]   bus_rdata;
  logic                bus_shared;
  logic                bus_req;
  logic [1:0]          bus_op;
  logic [31:0]         bus_addr_out;
  logic [LINE_W-1:0]   bus_wdata_out;

  logic              snoop_valid;
  logic [1:0]        snoop_op;
  logic [31:0]       snoop_addr;
  logic              snoop_hit, snoop_dirty;
  logic [LINE_W-1:0] snoop_data;

  logic [1:0]  dbg_state [0:NUM_SETS-1][0:NUM_WAYS-1];
  logic [31:0] dbg_tag   [0:NUM_SETS-1][0:NUM_WAYS-1];

  l1_cache_controller #(
    .CACHE_ID (0), .NUM_SETS (NUM_SETS), .NUM_WAYS (NUM_WAYS),
    .LINE_WORDS (LINE_WORDS), .WORD_W (WORD_W)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .cpu_req (cpu_req), .cpu_we (cpu_we), .cpu_addr (cpu_addr),
    .cpu_wdata (cpu_wdata), .cpu_rdata (cpu_rdata), .cpu_ack (cpu_ack),
    .bus_ack (bus_ack), .bus_rdata (bus_rdata), .bus_shared (bus_shared),
    .bus_req (bus_req), .bus_op (bus_op), .bus_addr (bus_addr_out),
    .bus_wdata (bus_wdata_out),
    .snoop_valid (snoop_valid), .snoop_op (snoop_op), .snoop_addr (snoop_addr),
    .snoop_hit (snoop_hit), .snoop_dirty (snoop_dirty), .snoop_data (snoop_data),
    .stat_hits (), .stat_misses (),
    .dbg_state (dbg_state), .dbg_tag (dbg_tag)
  );

  task automatic tick; @(posedge clk); #1ps; endtask

  task automatic bus_respond(input logic [1:0] op_expected,
                             input logic [LINE_W-1:0] fill,
                             input logic shared_flag);
    begin : wb
      automatic int t;
      for (t = 0; t < 100; t++) begin if (bus_req) break; tick(); end
      if (!bus_req) $fatal(1, "[TB] timeout waiting for bus_req");
    end
    if (bus_op !== op_expected)
      $error("[TB] bus_op mismatch: exp %0d got %0d", op_expected, bus_op);
    bus_rdata = fill; bus_shared = shared_flag; bus_ack = 1'b1;
    tick();
    bus_ack = 1'b0; bus_rdata = '0; bus_shared = 1'b0;
  endtask

  task automatic cpu_read(input logic [31:0] addr);
    cpu_req = 1'b1; cpu_we = 1'b0; cpu_addr = addr; cpu_wdata = '0;
    begin : w
      automatic int t; automatic logic got; got = 0;
      for (t = 0; t < 50; t++) begin tick(); if (cpu_ack) begin got = 1; break; end end
      if (!got) $fatal(1, "[TB] cpu_read timeout");
    end
    cpu_req = 1'b0; tick();
  endtask

  int pass_count = 0, fail_count = 0;
  task automatic check(input string name, input logic cond);
    if (cond) begin $display("  PASS: %s", name); pass_count++; end
    else      begin $display("  FAIL: %s", name); fail_count++; end
  endtask

  // Drive the race: write-hit on a line held Exclusive at set/way0, with a
  // same-cycle snoop (op) on the same address.
  task automatic race(input logic [31:0] addr, input logic [1:0] snp_op);
    cpu_req = 1'b1; cpu_we = 1'b1; cpu_addr = addr; cpu_wdata = 32'hDEAD_BEEF;
    @(posedge clk); #1ps;              // IDLE captures write-hit-E -> FSM now HIT_ACK
    cpu_req = 1'b0; cpu_we = 1'b0;
    snoop_valid = 1'b1; snoop_op = snp_op; snoop_addr = addr; // snoop during HIT_ACK
    @(posedge clk); #1ps;              // snoop and FSM HIT_ACK both write state_arr here
    snoop_valid = 1'b0;
    tick();
  endtask

  localparam logic [31:0]       ADDR_A = 32'h100;   // set0, way0
  localparam logic [31:0]       ADDR_B = 32'h110;   // set1, way0
  localparam logic [LINE_W-1:0] DATA   = {4{32'hAAAA_0000}};

  initial begin
    rst_n = 0;
    cpu_req = 0; cpu_we = 0; cpu_addr = 0; cpu_wdata = 0;
    bus_ack = 0; bus_rdata = 0; bus_shared = 0;
    snoop_valid = 0; snoop_op = 0; snoop_addr = 0;

    repeat (4) tick();
    rst_n = 1;
    repeat (2) tick();

    $display("=== tb_bug_snoop_race: BUG-1 reproduction ===");

    // ── Variant A: BUS_RD snoop during E->M upgrade (spec: downgrade to S) ──
    fork cpu_read(ADDR_A); bus_respond(OP_RD, DATA, 1'b0); join
    check("A setup: set0/way0 is EXCLUSIVE", dbg_state[0][0] == ST_E);
    race(ADDR_A, OP_RD);
    // Spec: a BusRD snoop must downgrade E->S; it must NOT remain Modified.
    check("BUG-1(A): entry downgraded to SHARED after BusRD snoop (not stale M)",
          dbg_state[0][0] == ST_S);

    // ── Variant B: BUS_RDX snoop during E->M upgrade (spec: invalidate) ─────
    fork cpu_read(ADDR_B); bus_respond(OP_RD, DATA, 1'b0); join
    check("B setup: set1/way0 is EXCLUSIVE", dbg_state[1][0] == ST_E);
    race(ADDR_B, OP_RDX);
    // Spec: a BusRDX snoop must invalidate the entry (raw entry, tag-independent).
    check("BUG-1(B): entry INVALID after BusRDX snoop (no phantom Modified line)",
          dbg_state[1][0] == ST_I);

    $display("\n=== tb_bug_snoop_race RESULTS: PASS=%0d FAIL=%0d ===",
             pass_count, fail_count);
    if (fail_count == 0) $display("tb_bug_snoop_race: PASS (bug fixed)");
    else                 $display("tb_bug_snoop_race: FAIL (BUG-1 present)");
    $finish;
  end

  initial begin #50000; $fatal(1, "[TB] watchdog timeout"); end

endmodule
