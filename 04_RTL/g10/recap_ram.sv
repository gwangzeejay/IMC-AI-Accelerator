// Simple dual-port synchronous RAM, one write and one read port, 1-cycle read.
// Contents are volatile: nothing may rely on them after rst_n was asserted.
module recap_ram #(
    parameter integer WIDTH=8, DEPTH=16,
    parameter integer AW=(DEPTH>1)?$clog2(DEPTH):1
)(
    input wire clk,
    input wire we, input wire [AW-1:0] waddr, input wire [WIDTH-1:0] wdata,
    input wire [AW-1:0] raddr, output reg [WIDTH-1:0] rdata
);
    reg [WIDTH-1:0] mem [0:DEPTH-1];
    always @(posedge clk) begin
        if(we) mem[waddr]<=wdata;
        rdata<=mem[raddr];
    end
endmodule
