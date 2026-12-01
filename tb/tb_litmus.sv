// tb_litmus.sv
// Memory-consistency litmus tests (verification-plan item 6).
//
// Runs the classic two-core litmus tests against coherence_system, each many
// times with randomized timing perturbations, and checks that NO outcome that
// is forbidden under Sequential Consistency (SC) ever occurs.
//
// Why SC is expected: each core here is in-order and blocking (one outstanding
// request, waits for ack), there is no store buffer, and the snooping bus is
// atomic (one coherence transaction commits at a time). Under those conditions
// the machine is sequentially consistent, so the SC-forbidden outcomes below
// must never appear. (Adding a store buffer would make SB's r1=r2=0 legal under
// TSO -- a natural "future work" talking point.)
//
//   Test  Program (core0 | core1)                 SC-forbidden outcome
//   MP    x=1; y=1       | r1=y; r2=x              r1=1 && r2=0
//   SB    x=1; r1=y      | y=1; r2=x               r1=0 && r2=0
//   LB    r1=x; y=1      | r2=y; x=1               r1=1 && r2=1
//   CoRR  x=1; x=2       | r1=x; r2=x              r1=2 && r2=1  (per-loc order)
//   CoWW  x=1            | x=2 ; then both read    the two cores disagree
//
// x and y are in different cache lines. Each iteration resets the DUT and zeroes
// L2 so it starts from x=y=0.

`timescale 1ns/1ps

module tb_litmus;

  localparam int L2_LINES = 256, L2_LATENCY = 4;
  localparam int ITERS = 200;                 // iterations per test
  localparam logic [31:0] X = 32'h0000;       // line in set 0
  localparam logic [31:0] Y = 32'h0040;       // line in set 4 (different line)

  logic clk = 1'b0; always #5 clk = ~clk;
  logic rst_n;
  logic cpu0_req, cpu0_we; logic [31:0] cpu0_addr, cpu0_wdata, cpu0_rdata; logic cpu0_ack;
  logic cpu1_req, cpu1_we; logic [31:0] cpu1_addr, cpu1_wdata, cpu1_rdata; logic cpu1_ack;

  coherence_system #(
    .NUM_SETS (16), .NUM_WAYS (2), .LINE_WORDS (4), .WORD_W (32),
    .L2_LINES (L2_LINES), .L2_LATENCY (L2_LATENCY)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .cpu0_req (cpu0_req), .cpu0_we (cpu0_we), .cpu0_addr (cpu0_addr),
    .cpu0_wdata (cpu0_wdata), .cpu0_rdata (cpu0_rdata), .cpu0_ack (cpu0_ack),
    .cpu1_req (cpu1_req), .cpu1_we (cpu1_we), .cpu1_addr (cpu1_addr),
    .cpu1_wdata (cpu1_wdata), .cpu1_rdata (cpu1_rdata), .cpu1_ack (cpu1_ack)
  );

  task automatic tick; @(posedge clk); #1ps; endtask

  task automatic c0_op(input logic we, input logic [31:0] a, input logic [31:0] wd, output logic [31:0] rd);
    automatic int t;
    cpu0_req = 1; cpu0_we = we; cpu0_addr = a; cpu0_wdata = wd;
    for (t = 0; t < 400; t++) begin @(posedge clk); #1ps; if (cpu0_ack) break; end
    rd = cpu0_rdata; cpu0_req = 0; cpu0_we = 0; @(posedge clk); #1ps;
  endtask
  task automatic c1_op(input logic we, input logic [31:0] a, input logic [31:0] wd, output logic [31:0] rd);
    automatic int t;
    cpu1_req = 1; cpu1_we = we; cpu1_addr = a; cpu1_wdata = wd;
    for (t = 0; t < 400; t++) begin @(posedge clk); #1ps; if (cpu1_ack) break; end
    rd = cpu1_rdata; cpu1_req = 0; cpu1_we = 0; @(posedge clk); #1ps;
  endtask

  task automatic reset_dut();
    rst_n = 0;
    cpu0_req = 0; cpu0_we = 0; cpu0_addr = 0; cpu0_wdata = 0;
    cpu1_req = 0; cpu1_we = 0; cpu1_addr = 0; cpu1_wdata = 0;
    repeat (3) tick();
    for (int i = 0; i < L2_LINES; i++) dut.l2.mem[i] = '0;
    rst_n = 1; repeat (2) tick();
  endtask

  int forbidden_total = 0;

  // Run one litmus test ITERS times; report outcome histogram + forbidden count.
  task automatic run_test(input string name);
    int hist[string];
    int forbidden = 0;
    logic [31:0] r0, r1, dump;
    for (int it = 0; it < ITERS; it++) begin : one
      // Perturbation wide enough to reorder the global schedule: a single bus
      // transaction is ~16 cycles and each core issues two, so skew spans a few
      // transactions to exercise both "flag observed" and "not yet" windows.
      automatic int skew  = $urandom % 56;  // delay core1 start 0..55 cycles
      automatic int gap   = $urandom % 20;  // gap between core0's two ops
      automatic bit bad   = 0;
      automatic string key;
      reset_dut();

      case (name)
        "MP": begin
          fork
            begin c0_op(1, X, 1, dump); repeat (gap) tick(); c0_op(1, Y, 1, dump); end
            begin repeat (skew) tick(); c1_op(0, Y, 0, r0); c1_op(0, X, 0, r1); end
          join
          bad = (r0 == 1 && r1 == 0);
          key = $sformatf("y=%0d,x=%0d", r0, r1);
        end
        "SB": begin
          fork
            begin c0_op(1, X, 1, dump); repeat (gap) tick(); c0_op(0, Y, 0, r0); end
            begin repeat (skew) tick(); c1_op(1, Y, 1, dump); c1_op(0, X, 0, r1); end
          join
          bad = (r0 == 0 && r1 == 0);
          key = $sformatf("r1=%0d,r2=%0d", r0, r1);
        end
        "LB": begin
          fork
            begin c0_op(0, X, 0, r0); repeat (gap) tick(); c0_op(1, Y, 1, dump); end
            begin repeat (skew) tick(); c1_op(0, Y, 0, r1); c1_op(1, X, 1, dump); end
          join
          bad = (r0 == 1 && r1 == 1);
          key = $sformatf("r1=%0d,r2=%0d", r0, r1);
        end
        "CoRR": begin
          fork
            begin c0_op(1, X, 1, dump); repeat (gap) tick(); c0_op(1, X, 2, dump); end
            begin repeat (skew) tick(); c1_op(0, X, 0, r0); c1_op(0, X, 0, r1); end
          join
          bad = (r0 == 2 && r1 == 1);         // new-then-old violates read-read order
          key = $sformatf("rd1=%0d,rd2=%0d", r0, r1);
        end
        "CoWW": begin
          fork
            begin c0_op(1, X, 1, dump); end
            begin repeat (skew) tick(); c1_op(1, X, 2, dump); end
          join
          c0_op(0, X, 0, r0);                 // both cores read the final value
          c1_op(0, X, 0, r1);
          bad = (r0 !== r1);                  // disagreement => write order not global
          key = $sformatf("c0=%0d,c1=%0d", r0, r1);
        end
        default: ;
      endcase

      hist[key] = hist.exists(key) ? hist[key] + 1 : 1;
      if (bad) forbidden++;
    end

    $display("\n--- Litmus %s : %0d runs ---", name, ITERS);
    foreach (hist[k]) $display("    outcome %-14s : %0d", k, hist[k]);
    $display("    SC-forbidden outcomes: %0d", forbidden);
    forbidden_total += forbidden;
  endtask

  initial begin
    $display("=== tb_litmus: memory-consistency litmus tests ===");
    run_test("MP");
    run_test("SB");
    run_test("LB");
    run_test("CoRR");
    run_test("CoWW");

    $display("\n=== tb_litmus RESULTS ===");
    $display("Total SC-forbidden outcomes across all tests: %0d", forbidden_total);
    if (forbidden_total == 0) $display("tb_litmus: PASS (observations consistent with sequential consistency)");
    else                      $display("tb_litmus: FAIL (a consistency violation was observed)");
    $finish;
  end

  initial begin #20000000; $fatal(1, "[TB] watchdog timeout"); end

endmodule
