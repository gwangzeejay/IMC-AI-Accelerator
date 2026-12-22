`timescale 1ns/1ps
// Pipelined requantizer versus the checked G4 core, one operand set per clock.
module tb_requant;
    reg clk=0; always #5 clk=~clk;
    reg rst_n=0,valid=0; reg signed [31:0] acc=0,mul=0; reg signed [5:0] shift=0; reg signed [7:0] zp=0,lo=0,hi=0;
    wire signed [7:0] r0,r1; wire e0,e1,v1; reg signed [7:0] hr[0:5]; reg he[0:5],hv[0:5];
    recap_requantize ref_core(acc,mul,shift,zp,lo,hi,r0,e0);
    recap_requantize_pipe dut(clk,rst_n,valid,acc,mul,shift,zp,lo,hi,v1,r1,e1);
    integer i,k,n=0,errs=0,seed,N; reg [31:0] a;
    function automatic [31:0] pick(input integer m);
        case(m%6) 0:pick=32'h80000000;1:pick=32'h7fffffff;2:pick=$urandom%7-3;3:pick=$signed($urandom)>>>($urandom%31);default:pick=$urandom; endcase
    endfunction
    initial begin
        if(!$value$plusargs("SEED=%d",seed)) seed=1; if(!$value$plusargs("N=%d",N)) N=1000; a=$urandom(seed);
        for(k=0;k<6;k=k+1) hv[k]=0;
        repeat(3) @(negedge clk);rst_n=1;
        for(i=0;i<N+8;i=i+1) begin
            valid=i<N && ($urandom%8!=0);acc=pick($urandom%12);mul=pick($urandom%12);if($urandom%4) mul=mul|32'h40000000;
            shift=$urandom;if($urandom%2) shift=-($urandom%14);zp=$urandom;lo=$urandom%4?-8'sd128:$urandom;hi=$urandom%4?8'sd127:$urandom;
            #1;
            // Output registered at the 6th edge after the operands are applied.
            if(v1!==hv[5]) begin $display("valid mismatch");$fatal(1);end
            if(v1) begin n=n+1;if(r1!==hr[5]||e1!==he[5]) $fatal(1,"mismatch %0d vs %0d err %b %b",r1,hr[5],e1,he[5]);if(e1) errs=errs+1;end
            for(k=5;k>0;k=k-1) begin hr[k]=hr[k-1];he[k]=he[k-1];hv[k]=hv[k-1];end
            hr[0]=r0;he[0]=e0;hv[0]=valid;
            @(negedge clk);
        end
        $display("PASS requant compared=%0d error_cases=%0d",n,errs);$finish;
    end
endmodule
