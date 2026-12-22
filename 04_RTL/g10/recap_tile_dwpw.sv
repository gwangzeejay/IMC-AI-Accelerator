// One complete DW-PW tile: operand SRAM, serial INT8 datapath, requantization
// and power-loss recovery. Scalar reference datapath, NOT an SRAM-CIM macro.
//
// After every reset the host reloads the volatile operands through load_*,
// then pulses start. The tile scans NVM, resumes from the newest published
// record, and raises done once the output record and frontier are persistent.
// One input per NVM window: clearing the window for a new input is host work.
//
// load_sel: 0 x, 1 wd, 2 wp, 3 bd, 4 bp, 5 dw multiplier, 6 dw shift,
//           7 pw multiplier, 8 pw shift, 9 identities (96 B), 10 config
// config:   0 {dw_max,dw_min,dw_out_zp,dw_in_zp}, 1 same for PW,
//           2 {keep_ps[17],save_z[16],chunk[15:0]}
module recap_tile_dwpw #(
    parameter integer IH=3, IW=4, CI=64, CO=16, SLOT_BYTES=512
)(
    input wire clk, input wire rst_n,
    input wire load_valid, output wire load_ready,
    input wire [3:0] load_sel, input wire [15:0] load_addr, input wire [31:0] load_data,
    input wire start,
    output wire mem_valid, output wire mem_write, output wire [15:0] mem_addr,
    output wire [7:0] mem_wdata, input wire mem_ready, input wire [7:0] mem_rdata,
    output wire done, output reg error,
    input wire [15:0] out_addr, output wire [7:0] out_data
);
    localparam integer OH=IH-2, OW=IW-2, PIXELS=OH*OW;
    localparam integer ZB=PIXELS*CI, NPS=PIXELS*CO, PB=4*NPS, OB=NPS;
    function automatic integer aw(input integer n); aw=(n>1)?$clog2(n):1; endfunction

    localparam [3:0] LOAD=0, BOOT=1, RESUME=2, FETCH=3, MAC_START=4, FEED=5, MAC_WAIT=6,
        Q_WAIT=7, NEXT=8, COMMIT=9, COMMIT_WAIT=10, DONE=11, FAIL=12;
    reg [3:0] state;
    assign load_ready=state==LOAD;
    assign done=state==DONE;
    wire load=load_valid&&load_ready;

    // ---------------- configuration
    reg signed [7:0] dw_izp,dw_ozp,dw_min,dw_max,pw_izp,pw_ozp,pw_min,pw_max;
    reg [15:0] chunk; reg save_z,keep_ps;
    always @(posedge clk) if(load && load_sel==10) case(load_addr[1:0])
        0:{dw_max,dw_min,dw_ozp,dw_izp}<=load_data;
        1:{pw_max,pw_min,pw_ozp,pw_izp}<=load_data;
        2:{keep_ps,save_z,chunk}<=load_data[17:0];
        default:;
    endcase

    // ---------------- progress
    reg pw_phase, z_commit;
    reg [15:0] prefix, stop, channel;         // channel: DW ci or PW co
    reg [15:0] py, px, pixel;
    reg [15:0] term;
    reg [1:0] ky, kx;
    reg z_durable;
    wire last_chunk=stop==CI;
    wire [15:0] terms=pw_phase?stop-prefix:16'd9;

    // ---------------- checkpoint controller
    wire ck_boot_done,ck_done,ck_error,ck_valid,ck_slot,restore_valid,cmd_ready;
    wire [31:0] ck_generation; wire [15:0] ck_offset,payload_addr,restore_addr;
    wire [2:0] ck_flags; wire [7:0] restore_data,id_data; wire [6:0] id_addr; wire [4:0] ck_state;
    reg [7:0] payload_rdata;
    recap_checkpoint_ctrl_ram #(.Z_BYTES(ZB),.PS_BYTES(PB),.OUT_BYTES(OB),.CHANNELS(CI),.SLOT_BYTES(SLOT_BYTES)) ckpt(
        .clk(clk),.rst_n(rst_n),.boot_start(state==BOOT),.id_addr(id_addr),.id_data(id_data),
        .cmd_valid(state==COMMIT),.cmd_ready(cmd_ready),.cmd_save_z(z_commit),
        .cmd_keep_ps(!z_commit&&!last_chunk),.cmd_output(!z_commit&&last_chunk),.cmd_offset(stop),
        .payload_addr(payload_addr),.payload_rdata(payload_rdata),
        .mem_valid(mem_valid),.mem_write(mem_write),.mem_addr(mem_addr),.mem_wdata(mem_wdata),
        .mem_ready(mem_ready),.mem_rdata(mem_rdata),
        .restore_valid(restore_valid),.restore_addr(restore_addr),.restore_data(restore_data),
        .boot_done(ck_boot_done),.commit_done(ck_done),.protocol_error(ck_error),
        .active_valid(ck_valid),.active_slot(ck_slot),.active_generation(ck_generation),
        .committed_offset(ck_offset),.active_flags(ck_flags),.dbg_state(ck_state));

    // ---------------- operand memories (read addresses are registered)
    reg [15:0] act_addr, wgt_addr;
    wire signed [7:0] x_q,wd_q,wp_q,z_q;
    wire signed [31:0] bd_q,bp_q,dm_q,pm_q; wire signed [5:0] ds_q,ps_q;
    wire signed [31:0] sum_q;
    wire restore_z=restore_valid && ck_flags[0] && restore_addr<ZB;
    wire restore_ps=restore_valid && ck_flags[1] && !(ck_flags[0] && restore_addr<ZB);
    wire restore_out=restore_valid && ck_flags[2];
    wire [15:0] restore_ps_index=restore_addr-(ck_flags[0]?ZB:0);
    reg [23:0] ps_shift;
    always @(posedge clk) if(restore_ps) ps_shift<={restore_data,ps_shift[23:8]};

    recap_ram #(.WIDTH(8),.DEPTH(IH*IW*CI)) x_ram(.clk(clk),.we(load&&load_sel==0),.waddr(load_addr[aw(IH*IW*CI)-1:0]),
        .wdata(load_data[7:0]),.raddr(act_addr[aw(IH*IW*CI)-1:0]),.rdata(x_q));
    recap_ram #(.WIDTH(8),.DEPTH(9*CI)) wd_ram(.clk(clk),.we(load&&load_sel==1),.waddr(load_addr[aw(9*CI)-1:0]),
        .wdata(load_data[7:0]),.raddr(wgt_addr[aw(9*CI)-1:0]),.rdata(wd_q));
    recap_ram #(.WIDTH(8),.DEPTH(CI*CO)) wp_ram(.clk(clk),.we(load&&load_sel==2),.waddr(load_addr[aw(CI*CO)-1:0]),
        .wdata(load_data[7:0]),.raddr(wgt_addr[aw(CI*CO)-1:0]),.rdata(wp_q));
    recap_ram #(.WIDTH(32),.DEPTH(CI)) bd_ram(.clk(clk),.we(load&&load_sel==3),.waddr(load_addr[aw(CI)-1:0]),
        .wdata(load_data),.raddr(channel[aw(CI)-1:0]),.rdata(bd_q));
    recap_ram #(.WIDTH(32),.DEPTH(CO)) bp_ram(.clk(clk),.we(load&&load_sel==4),.waddr(load_addr[aw(CO)-1:0]),
        .wdata(load_data),.raddr(channel[aw(CO)-1:0]),.rdata(bp_q));
    recap_ram #(.WIDTH(32),.DEPTH(CI)) dm_ram(.clk(clk),.we(load&&load_sel==5),.waddr(load_addr[aw(CI)-1:0]),
        .wdata(load_data),.raddr(channel[aw(CI)-1:0]),.rdata(dm_q));
    recap_ram #(.WIDTH(6),.DEPTH(CI)) ds_ram(.clk(clk),.we(load&&load_sel==6),.waddr(load_addr[aw(CI)-1:0]),
        .wdata(load_data[5:0]),.raddr(channel[aw(CI)-1:0]),.rdata(ds_q));
    recap_ram #(.WIDTH(32),.DEPTH(CO)) pm_ram(.clk(clk),.we(load&&load_sel==7),.waddr(load_addr[aw(CO)-1:0]),
        .wdata(load_data),.raddr(channel[aw(CO)-1:0]),.rdata(pm_q));
    recap_ram #(.WIDTH(6),.DEPTH(CO)) ps_ram(.clk(clk),.we(load&&load_sel==8),.waddr(load_addr[aw(CO)-1:0]),
        .wdata(load_data[5:0]),.raddr(channel[aw(CO)-1:0]),.rdata(ps_q));
    recap_ram #(.WIDTH(8),.DEPTH(96)) id_ram(.clk(clk),.we(load&&load_sel==9),.waddr(load_addr[6:0]),
        .wdata(load_data[7:0]),.raddr(id_addr),.rdata(id_data));

    // ---------------- volatile results: Z, partial sums, output
    reg [15:0] result_index;                  // pixel*CI+c (DW) or pixel*CO+c (PW)
    wire commit_read=state==COMMIT||state==COMMIT_WAIT;
    wire q_valid,q_error; wire signed [7:0] q_result;
    wire mac_done,mac_error; wire signed [31:0] mac_acc;
    wire z_we=q_valid&&!pw_phase, out_we=q_valid&&pw_phase;
    wire sum_we=(state==MAC_WAIT&&mac_done&&pw_phase);
    wire [15:0] payload_ps=payload_addr-ZB, payload_out=payload_addr-ZB-PB;
    recap_ram #(.WIDTH(8),.DEPTH(ZB)) z_ram(.clk(clk),.we(z_we||restore_z),
        .waddr(restore_z?restore_addr[aw(ZB)-1:0]:result_index[aw(ZB)-1:0]),.wdata(restore_z?restore_data:q_result),
        .raddr(commit_read?payload_addr[aw(ZB)-1:0]:act_addr[aw(ZB)-1:0]),.rdata(z_q));
    wire sum_restore=restore_ps && restore_ps_index[1:0]==3;
    recap_ram #(.WIDTH(32),.DEPTH(NPS)) sum_ram(.clk(clk),.we(sum_we||sum_restore),
        .waddr(sum_restore?restore_ps_index[2+:aw(NPS)]:result_index[aw(NPS)-1:0]),
        .wdata(sum_restore?{restore_data,ps_shift}:mac_acc),
        .raddr(commit_read?payload_ps[2+:aw(NPS)]:result_index[aw(NPS)-1:0]),.rdata(sum_q));
    wire [7:0] out_q;
    recap_ram #(.WIDTH(8),.DEPTH(OB)) out_ram(.clk(clk),.we(out_we||restore_out),
        .waddr(restore_out?restore_addr[aw(OB)-1:0]:result_index[aw(OB)-1:0]),.wdata(restore_out?restore_data:q_result),
        .raddr(commit_read?payload_out[aw(OB)-1:0]:out_addr[aw(OB)-1:0]),.rdata(out_q));
    assign out_data=out_q;
    reg [15:0] payload_addr_q;
    always @(posedge clk) payload_addr_q<=payload_addr;
    always @* begin
        if(payload_addr_q<ZB) payload_rdata=z_q;
        else if(payload_addr_q<ZB+PB) payload_rdata=sum_q[8*payload_addr_q[1:0]+:8];
        else payload_rdata=out_q;
    end
    initial if(ZB%4!=0) $fatal(1,"PS byte lanes require ZB to be a multiple of 4");

    // ---------------- MAC and requantization
    // Operands are registered after the RAM and DW/PW mux; this cuts the
    // RAM-to-multiplier path. feedN tracks address, RAM data, operand register.
    reg feed1,feed2,feed3;
    reg signed [7:0] act_q,wgt_q;
    always @(posedge clk) begin act_q<=pw_phase?z_q:x_q;wgt_q<=pw_phase?wp_q:wd_q;end
    wire mac_ready;
    recap_int8_mac #(.MAX_TERMS(256)) mac(.clk(clk),.rst_n(rst_n),.start(state==MAC_START),.terms(terms[8:0]),
        .bias(!pw_phase?bd_q:prefix==0?bp_q:sum_q),.operand_valid(feed3),.operand_ready(mac_ready),
        .activation(act_q),.weight(wgt_q),.zero_point(pw_phase?pw_izp:dw_izp),
        .accumulator(mac_acc),.done(mac_done),.error(mac_error),.count());
    recap_requantize_pipe requant(.clk(clk),.rst_n(rst_n),
        .in_valid(state==MAC_WAIT&&mac_done&&!(pw_phase&&!last_chunk)),
        .accumulator(mac_acc),.multiplier(pw_phase?pm_q:dm_q),.shift(pw_phase?ps_q:ds_q),
        .zero_point(pw_phase?pw_ozp:dw_ozp),.activation_min(pw_phase?pw_min:dw_min),.activation_max(pw_phase?pw_max:dw_max),
        .out_valid(q_valid),.result(q_result),.error(q_error));

    // ---------------- control
    wire last_channel=channel==(pw_phase?CO-1:CI-1);
    wire last_pixel=pixel==PIXELS-1;
    wire [15:0] resume_offset=ck_flags[1]?ck_offset:16'd0;
    function automatic [15:0] chunk_end(input [15:0] from, input [15:0] size);
        chunk_end=(from+size>CI)?CI:from+size;
    endfunction
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=LOAD;error<=0;pw_phase<=0;z_durable<=0;z_commit<=0;
            prefix<=0;stop<=0;channel<=0;py<=0;px<=0;pixel<=0;term<=0;ky<=0;kx<=0;
            act_addr<=0;wgt_addr<=0;result_index<=0;feed1<=0;feed2<=0;feed3<=0;
        end else begin
            feed1<=0;feed2<=feed1;feed3<=feed2;
            case(state)
                LOAD:if(start) begin
                    if(chunk==0 || chunk>256 || chunk>CI) begin error<=1;state<=FAIL;end
                    else state<=BOOT;
                end
                BOOT:if(ck_boot_done) state<=RESUME;
                RESUME:begin
                    // Only published state counts: Z and PS are independent.
                    z_durable<=ck_flags[0];pw_phase<=ck_flags[0];
                    prefix<=resume_offset;stop<=chunk_end(resume_offset,chunk);
                    if(ck_flags[2]) state<=DONE;
                    else if(ck_flags[0] && resume_offset==CI) begin error<=1;state<=FAIL;end
                    else state<=FETCH;
                end
                FETCH:state<=MAC_START;            // bias/PS/quant RAM read
                MAC_START:begin term<=0;ky<=0;kx<=0;state<=FEED;end
                FEED:begin
                    feed1<=1;term<=term+1;
                    if(kx==2) begin kx<=0;ky<=ky+1;end else kx<=kx+1;
                    if(pw_phase) begin
                        act_addr<=pixel*CI+prefix+term;wgt_addr<=(prefix+term)*CO+channel;
                    end else begin
                        act_addr<=((py+ky)*IW+px+kx)*CI+channel;wgt_addr<=(ky*3+kx)*CI+channel;
                    end
                    if(term+1==terms) state<=MAC_WAIT;
                end
                MAC_WAIT:if(mac_done) state<=(pw_phase&&!last_chunk)?NEXT:Q_WAIT;
                Q_WAIT:if(q_valid) state<=NEXT;
                NEXT:begin
                    state<=FETCH;result_index<=result_index+1;
                    if(!last_channel) channel<=channel+1;
                    else begin
                        channel<=0;
                        if(!last_pixel) begin
                            pixel<=pixel+1;
                            if(px==OW-1) begin px<=0;py<=py+1;end else px<=px+1;
                        end else begin
                            pixel<=0;px<=0;py<=0;result_index<=0;
                            if(!pw_phase) begin
                                pw_phase<=1;
                                if(save_z&&!z_durable) begin z_commit<=1;state<=COMMIT;end
                            end else if(last_chunk||keep_ps) state<=COMMIT;
                            else begin prefix<=stop;stop<=chunk_end(stop,chunk);end
                        end
                    end
                end
                COMMIT:if(cmd_ready) state<=COMMIT_WAIT;
                COMMIT_WAIT:if(ck_done) begin
                    state<=FETCH;z_commit<=0;
                    if(z_commit) z_durable<=1;
                    else if(last_chunk) state<=DONE;
                    else begin prefix<=stop;stop<=chunk_end(stop,chunk);end
                end
                DONE:;
                default:state<=FAIL;
            endcase
            if(ck_error || mac_error || (q_valid&&q_error)) begin error<=1;state<=FAIL;end
        end
    end
endmodule
