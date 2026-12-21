// Simulation-only check of ptp_pulse_sched. Not part of the Vivado project.
`timescale 1ns/100ps

module ptp_pulse_sched_tb;
  reg clk = 0;
  reg rst_n = 0;
  reg tod_clk = 0;
  reg tod_rst_n = 0;
  reg [47:0] tod_sec = 0;
  reg [31:0] tod_ns = 0;

  reg [11:0] awaddr = 0;
  reg awvalid = 0;
  reg [31:0] wdata = 0;
  reg wvalid = 0;
  reg bready = 0;
  reg [11:0] araddr = 0;
  reg arvalid = 0;
  reg rready = 0;
  wire awready, wready, bvalid, arready, rvalid;
  wire [1:0] bresp, rresp;
  wire [31:0] rdata;
  wire pulse, pulse_en;

  ptp_pulse_sched dut (
    .s_axi_aclk(clk),
    .s_axi_aresetn(rst_n),
    .s_axi_awaddr(awaddr),
    .s_axi_awvalid(awvalid),
    .s_axi_awready(awready),
    .s_axi_awprot(3'b000),
    .s_axi_wdata(wdata),
    .s_axi_wstrb(4'hf),
    .s_axi_wvalid(wvalid),
    .s_axi_wready(wready),
    .s_axi_bresp(bresp),
    .s_axi_bvalid(bvalid),
    .s_axi_bready(bready),
    .s_axi_araddr(araddr),
    .s_axi_arvalid(arvalid),
    .s_axi_arready(arready),
    .s_axi_arprot(3'b000),
    .s_axi_rdata(rdata),
    .s_axi_rresp(rresp),
    .s_axi_rvalid(rvalid),
    .s_axi_rready(rready),
    .tod_clk(tod_clk),
    .tod_resetn(tod_rst_n),
    .tod_sec(tod_sec),
    .tod_ns(tod_ns),
    .pulse(pulse),
    .pulse_en(pulse_en)
  );

  always #5 clk = ~clk;
  always #3.2 tod_clk = ~tod_clk;

  task axi_write;
    input [11:0] addr;
    input [31:0] data;
    begin
      @(posedge clk);
      awaddr <= addr;
      awvalid <= 1;
      wdata <= data;
      wvalid <= 1;
      bready <= 1;
      wait (awready && wready);
      @(posedge clk);
      awvalid <= 0;
      wvalid <= 0;
      wait (bvalid);
      @(posedge clk);
      bready <= 0;
    end
  endtask

  task axi_read;
    input [11:0] addr;
    output [31:0] data;
    begin
      @(posedge clk);
      araddr <= addr;
      arvalid <= 1;
      rready <= 1;
      wait (arready);
      @(posedge clk);
      arvalid <= 0;
      wait (rvalid);
      data = rdata;
      @(posedge clk);
      rready <= 0;
    end
  endtask

  task wait_status;
    input [31:0] mask;
    input [31:0] value;
    output [31:0] result;
    integer i;
    begin
      result = 32'hx;
      for (i = 0; i < 40; i = i + 1) begin
        axi_read(12'h1c, result);
        if ((result & mask) == value)
          i = 40;
        else
          repeat (5) @(posedge tod_clk);
      end
      if ((result & mask) != value) begin
        $display("FAIL status got %h mask %h value %h", result, mask, value);
        $finish(1);
      end
    end
  endtask

  reg [31:0] s;
  integer n;
  integer highs;

  initial begin
    repeat (4) @(posedge clk);
    rst_n <= 1;
    tod_rst_n <= 1;
    repeat (4) @(posedge clk);

    axi_read(12'h20, s);
    if (s !== 32'h50545031) begin
      $display("FAIL id %h", s);
      $finish(1);
    end

    // Three pulses, 1000 ns apart, 200 ns wide, starting 5 us from now.
    // Time moves 100 ns per tick so the step detector (1 ms) stays quiet.
    axi_write(12'h04, 32'd0);
    axi_write(12'h08, 32'd0);
    axi_write(12'h0c, 32'd5000);
    axi_write(12'h10, 32'd1000);
    axi_write(12'h14, 32'd3);
    axi_write(12'h18, 32'd200);
    axi_write(12'h00, 32'h5); // OUT_EN + ARM
    // armed, not busy, not past, not param_err
    wait_status(32'h00000057, 32'h00000001, s);
    if (s[31:16] !== 16'd3) begin
      $display("FAIL pulses left %0d", s[31:16]);
      $finish(1);
    end
    if (!pulse_en) begin
      $display("FAIL pulse_en");
      $finish(1);
    end

    highs = 0;
    for (n = 0; n < 80; n = n + 1) begin
      tod_ns = tod_ns + 32'd100;
      @(posedge tod_clk);
      #1;
      if (pulse && (tod_ns == 32'd5000 || tod_ns == 32'd6000 || tod_ns == 32'd7000))
        highs = highs + 1;
      if (pulse && !(tod_ns == 32'd5000 || tod_ns == 32'd5100 ||
                     tod_ns == 32'd6000 || tod_ns == 32'd6100 ||
                     tod_ns == 32'd7000 || tod_ns == 32'd7100)) begin
        $display("FAIL pulse high at ns %0d", tod_ns);
        $finish(1);
      end
    end
    if (highs != 3) begin
      $display("FAIL saw %0d rising samples, expected 3", highs);
      $finish(1);
    end
    repeat (30) @(posedge clk);
    axi_read(12'h1c, s);
    if (s[0] !== 1'b0 || s[3] !== 1'b0) begin
      $display("FAIL still armed after 3 pulses: %h", s);
      $finish(1);
    end

    // Start already past.
    tod_sec = 5;
    tod_ns = 0;
    axi_write(12'h04, 32'd4);
    axi_write(12'h00, 32'h5);
    wait_status(32'h00000053, 32'h00000002, s);

    // Illegal width.
    axi_write(12'h04, 32'd9);
    axi_write(12'h10, 32'd1000);
    axi_write(12'h18, 32'd1000);
    axi_write(12'h00, 32'h5);
    wait_status(32'h00000053, 32'h00000010, s);

    // Armed, then the time jumps.
    axi_write(12'h04, 32'd20);
    axi_write(12'h0c, 32'd0);
    axi_write(12'h10, 32'd1000000000);
    axi_write(12'h14, 32'd0);
    axi_write(12'h18, 32'd1000);
    tod_sec = 10;
    tod_ns = 0;
    axi_write(12'h00, 32'h5);
    wait_status(32'h00000021, 32'h00000021, s); // armed + continuous
    tod_sec = 12;
    tod_ns = 0;
    @(posedge tod_clk);
    @(posedge tod_clk);
    repeat (10) @(posedge clk);
    wait_status(32'h00000007, 32'h00000004, s); // time_step, not armed
    if (pulse) begin
      $display("FAIL pulse high after time step");
      $finish(1);
    end

    $display("PASS ptp_pulse_sched");
    $finish;
  end
endmodule
