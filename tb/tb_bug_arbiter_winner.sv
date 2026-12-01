// tb_bug_arbiter_winner.sv
// Directed reproduction test for BUG-2: arbiter round-robin winner inconsistency.
//
// Scenario (unit level, single bus_arbiter):
//   1. Drive one L0 request so last_grant becomes 0 (L0 was last granted).
//   2. Assert l0_req and l1_req in the SAME cycle, to DIFFERENT addresses,
//      with both snoops missing (so data is fetched from L2).
//
// With last_grant==0 the round-robin intent is "give L1 the turn" (r_winner<=1),
// but the combinational grant and the capture mux use `last_grant==0`, so they
// grant and capture L0. Result: L0's request is serviced, but because the
// response path keys off r_winner (==1), the ack and fill data are delivered to
// L1 -- the wrong core -- and the snoop is sent to the requester itself.
//
// This test checks two spec invariants the original tb_bus_arbiter did NOT:
//   (a) routing: the granted core is the core that receives the ack;
//   (b) data:    the acked core receives the data for ITS OWN address.
// Both fail on the buggy RTL and pass after the fix. See docs/BUGS_FOUND.md.

`timescale 1ns/1ps

module tb_bug_arbiter_winner;

  localparam int LINE_WORDS = 4;
  localparam int WORD_W     = 32;
  localparam int LINE_W     = LINE_WORDS * WORD_W;
  localparam int L2_LATENCY = 2;

  localparam logic [1:0] OP_RD   = 2'd0;
  localparam logic [1:0] OP_RDX  = 2'd1;
  localparam logic [1:0] OP_UPGR = 2'd2;
  localparam logic [1:0] OP_WB   = 2'd3;

  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n;

  logic               l0_req, l0_gnt, l0_ack;
  logic [1:0]         l0_op;
  logic [31:0]        l0_addr;
  logic [LINE_W-1:0]  l0_wdata, l0_rdata;
  logic               l0_shared;

  logic               l1_req, l1_gnt, l1_ack;
  logic [1:0]         l1_op;
  logic [31:0]        l1_addr;
  logic [LINE_W-1:0]  l1_wdata, l1_rdata;
  logic               l1_shared;

  logic               snoop0_valid, snoop0_hit, snoop0_dirty;
  logic [1:0]         snoop0_op;
  logic [31:0]        snoop0_addr;
  logic [LINE_W-1:0]  snoop0_data;

  logic               snoop1_valid, snoop1_hit, snoop1_dirty;
  logic [1:0]         snoop1_op;
  logic [31:0]        snoop1_addr;
  logic [LINE_W-1:0]  snoop1_data;

  logic               l2_rd, l2_wr;
  logic [7:0]         l2_addr;
  logic [LINE_W-1:0]  l2_wdata, l2_rdata;

  bus_arbiter #(
    .LINE_WORDS (LINE_WORDS), .WORD_W (WORD_W),
    .L2_LATENCY (L2_LATENCY), .OFF_BITS (4)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .l0_req (l0_req), .l0_op (l0_op), .l0_addr (l0_addr),
    .l0_wdata (l0_wdata), .l0_gnt (l0_gnt), .l0_ack (l0_ack),
    .l0_rdata (l0_rdata), .l0_shared (l0_shared),
    .l1_req (l1_req), .l1_op (l1_op), .l1_addr (l1_addr),
    .l1_wdata (l1_wdata), .l1_gnt (l1_gnt), .l1_ack (l1_ack),
    .l1_rdata (l1_rdata), .l1_shared (l1_shared),
    .snoop0_valid (snoop0_valid), .snoop0_op (snoop0_op), .snoop0_addr (snoop0_addr),
    .snoop0_hit (snoop0_hit), .snoop0_dirty (snoop0_dirty), .snoop0_data (snoop0_data),
    .snoop1_valid (snoop1_valid), .snoop1_op (snoop1_op), .snoop1_addr (snoop1_addr),
    .snoop1_hit (snoop1_hit), .snoop1_dirty (snoop1_dirty), .snoop1_data (snoop1_data),
    .l2_rd (l2_rd), .l2_wr (l2_wr), .l2_addr (l2_addr),
    .l2_wdata (l2_wdata), .l2_rdata (l2_rdata),
    .stat_bus_rd (), .stat_bus_rdx (), .stat_bus_upgr (), .stat_bus_wb ()
  );

  // Behavioral L2: each line preloaded with a unique, recognizable value.
  // (plain `always`, not always_ff, because the initial block also preloads it)
  logic [LINE_W-1:0] l2_mem [0:255];
  always @(posedge clk) begin
    if (l2_wr) l2_mem[l2_addr] <= l2_wdata;
    if (l2_rd) l2_rdata        <= l2_mem[l2_addr];
  end

  task automatic tick; @(posedge clk); #1ps; endtask

  int pass_count = 0, fail_count = 0;
  task automatic check(input string name, input logic cond);
    if (cond) begin $display("  PASS: %s", name); pass_count++; end
    else      begin $display("  FAIL: %s", name); fail_count++; end
  endtask

  // L2 line index the arbiter derives from an address: addr[OFF_BITS +: 8].
  function automatic logic [7:0] l2_idx(input logic [31:0] addr);
    return addr[11:4];
  endfunction

  localparam logic [31:0] ADDR0 = 32'h100; // idx 0x10 = 16
  localparam logic [31:0] ADDR1 = 32'h200; // idx 0x20 = 32

  logic gnt0_seen, gnt1_seen;

  initial begin
    rst_n = 0;
    l0_req = 0; l0_op = OP_RD; l0_addr = 0; l0_wdata = 0;
    l1_req = 0; l1_op = OP_RD; l1_addr = 0; l1_wdata = 0;
    snoop0_valid = 0; snoop0_hit = 0; snoop0_dirty = 0; snoop0_data = 0;
    snoop1_valid = 0; snoop1_hit = 0; snoop1_dirty = 0; snoop1_data = 0;

    for (int i = 0; i < 256; i++) l2_mem[i] = {4{32'(i)}};

    repeat (4) @(posedge clk);
    rst_n = 1;
    repeat (2) tick();

    $display("=== tb_bug_arbiter_winner: BUG-2 reproduction ===");

    // Step 1: single L0 request -> last_grant becomes 0.
    l0_req = 1; l0_op = OP_RD; l0_addr = ADDR0;
    begin : s1 int t; for (t = 0; t < 50; t++) begin if (l0_ack) break; tick(); end end
    l0_req = 0; tick();

    // Step 2: simultaneous requests to different lines, both snoops miss.
    l0_req = 1; l0_op = OP_RD; l0_addr = ADDR0;  // wants l2_mem[16]
    l1_req = 1; l1_op = OP_RD; l1_addr = ADDR1;  // wants l2_mem[32]
    snoop0_hit = 0; snoop1_hit = 0;

    // Sample the combinational grant in this IDLE cycle.
    #1;
    gnt0_seen = l0_gnt;
    gnt1_seen = l1_gnt;
    check("exactly one grant asserted", gnt0_seen ^ gnt1_seen);

    // Advance to the first ack and check routing + data of the acked core.
    begin : wait_ack
      automatic int t; automatic logic done; done = 0;
      for (t = 0; t < 60 && !done; t++) begin
        tick();
        if (l0_ack) begin
          // Routing: the core that was granted must be the one acked.
          check("BUG-2 routing: L0 acked == L0 granted", gnt0_seen);
          // Data: acked core must get data for its OWN address.
          check("BUG-2 data: L0 receives l2_mem[L0 addr]",
                l0_rdata == l2_mem[l2_idx(ADDR0)]);
          l0_req = 0; done = 1;
        end else if (l1_ack) begin
          check("BUG-2 routing: L1 acked == L1 granted", gnt1_seen);
          check("BUG-2 data: L1 receives l2_mem[L1 addr]",
                l1_rdata == l2_mem[l2_idx(ADDR1)]);
          l1_req = 0; done = 1;
        end
      end
      if (!done) $fatal(1, "[TB] no ack within timeout");
    end

    // Drain the second request so the sim ends cleanly.
    begin : drain int t; for (t = 0; t < 60; t++) begin
      if (l0_ack) l0_req = 0;
      if (l1_ack) l1_req = 0;
      if (!l0_req && !l1_req) break;
      tick();
    end end

    $display("\n=== tb_bug_arbiter_winner RESULTS: PASS=%0d FAIL=%0d ===",
             pass_count, fail_count);
    if (fail_count == 0) $display("tb_bug_arbiter_winner: PASS (bug fixed)");
    else                 $display("tb_bug_arbiter_winner: FAIL (BUG-2 present)");
    $finish;
  end

  initial begin #50000; $fatal(1, "[TB_ARB] watchdog timeout"); end

endmodule
