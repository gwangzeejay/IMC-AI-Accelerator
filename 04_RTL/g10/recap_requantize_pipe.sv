// Pipelined form of g4/recap_requantize.sv (gemmlowp two-rounding).
// Same result/error for every operand; latency is 6 clocks from in_valid.
module recap_requantize_pipe(
    input wire clk, input wire rst_n, input wire in_valid,
    input wire signed [31:0] accumulator, input wire signed [31:0] multiplier,
    input wire signed [5:0] shift, input wire signed [7:0] zero_point,
    input wire signed [7:0] activation_min, input wire signed [7:0] activation_max,
    output reg out_valid, output reg signed [7:0] result, output reg error
);
    reg [5:1] v;
    reg [23:0] cfg1,cfg2,cfg3,cfg4,cfg5;  // {max,min,zero_point} travels with its operand
    wire signed [7:0] zp5=cfg5[7:0],min5=cfg5[15:8],max5=cfg5[23:16];
    // 1: optional left shift, range check
    wire signed [63:0] wide=$signed(accumulator);
    wire signed [63:0] shifted=(shift>0)?(wide<<<shift[4:0]):wide;
    wire bad_shift=(shift>30)||(shift< -31);
    wire overflow=(shifted[63:31]!={33{shifted[31]}});
    reg signed [31:0] left1,mult1; reg [4:0] exp1,exp2,exp3,exp4;
    reg err1,err2,err3,err4,err5,sat1,sat2,sat3;
    // 2-3: registered 32x32 multiply, then nudge and truncating /2^31
    reg signed [63:0] prod2,sum3;
    wire signed [63:0] nudged=prod2+(prod2[63]?-64'sd1073741823:64'sd1073741824);
    // Truncation toward zero: add 2^31-1 to negative values before the shift.
    wire signed [63:0] trunc=(sum3+(sum3[63]?64'sd2147483647:64'sd0))>>>31;
    reg signed [32:0] high4;
    // 5: rounding right shift
    wire [31:0] mask=(32'd1<<exp4)-32'd1;
    wire [31:0] remainder=high4[31:0]&mask;
    wire [31:0] threshold=(mask>>1)+{31'b0,high4[32]};
    wire signed [32:0] floor5=high4>>>exp4;
    reg signed [33:0] value5;
    // 6: zero point and activation clamp
    wire signed [34:0] offset=$signed(value5)+$signed(zp5);
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin v<=0;out_valid<=0;result<=0;error<=0;end
        else begin
            v<={v[4:1],in_valid};out_valid<=v[5];
            if(v[5]) begin
                error<=err5;
                if(err5) result<=0;
                else if(offset<$signed(min5)) result<=min5;
                else if(offset>$signed(max5)) result<=max5;
                else result<=offset[7:0];
            end
        end
    end
    always @(posedge clk) begin
        cfg1<={activation_max,activation_min,zero_point};cfg2<=cfg1;cfg3<=cfg2;cfg4<=cfg3;cfg5<=cfg4;
        left1<=shifted[31:0];mult1<=multiplier;exp1<=(shift<0)?(-shift):5'd0;
        err1<=bad_shift||overflow||(activation_min>activation_max);
        sat1<=(shifted[31:0]==32'h80000000)&&(multiplier==32'sh80000000);
        prod2<=left1*mult1;exp2<=exp1;err2<=err1;sat2<=sat1;
        sum3<=nudged;exp3<=exp2;err3<=err2;sat3<=sat2;
        high4<=sat3?33'sd2147483647:trunc[32:0];exp4<=exp3;err4<=err3;
        value5<=$signed(floor5)+$signed({1'b0,(remainder>threshold)});err5<=err4;
    end
endmodule
