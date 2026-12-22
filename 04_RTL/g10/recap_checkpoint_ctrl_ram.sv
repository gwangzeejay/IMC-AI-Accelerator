// RAM-based checkpoint controller. Same binary-v1 NVM image, byte order and
// copy-on-write rules as g4/recap_checkpoint_ctrl.sv, but every buffer has one
// synchronous read port, so it maps to block RAM. Cycle counts differ from G4.
//
// mem_ready: read data valid / write byte is persistent. One request at a time.
// The one-byte marker and frontier are assumed atomic across a power failure.
module recap_checkpoint_ctrl_ram #(
    parameter integer Z_BYTES=128, PS_BYTES=128, OUT_BYTES=32,
    parameter integer CHANNELS=64, SLOT_BYTES=512
)(
    input wire clk, input wire rst_n,
    input wire boot_start,                       // operands and identities loaded
    output wire [6:0] id_addr, input wire [7:0] id_data, // model|input|descriptor
    input wire cmd_valid, output wire cmd_ready,
    input wire cmd_save_z, input wire cmd_keep_ps, input wire cmd_output,
    input wire [15:0] cmd_offset,
    output reg [15:0] payload_addr, input wire [7:0] payload_rdata, // 1-cycle read
    output reg mem_valid, output reg mem_write, output reg [15:0] mem_addr,
    output reg [7:0] mem_wdata, input wire mem_ready, input wire [7:0] mem_rdata,
    output wire restore_valid, output wire [15:0] restore_addr, output wire [7:0] restore_data,
    output reg boot_done, output reg commit_done, output reg protocol_error,
    output reg active_valid, output reg active_slot, output reg [31:0] active_generation,
    output reg [15:0] committed_offset, output reg [2:0] active_flags,
    output wire [4:0] dbg_state
);
    localparam integer HEADER_BYTES=124;
    localparam integer MAX_PAYLOAD=(Z_BYTES+PS_BYTES>OUT_BYTES)?Z_BYTES+PS_BYTES:OUT_BYTES;
    localparam integer FRONTIER_ADDR=2*SLOT_BYTES;
    localparam integer SW=$clog2(2*SLOT_BYTES+1), PW=$clog2(MAX_PAYLOAD);
    initial if(HEADER_BYTES+MAX_PAYLOAD>SLOT_BYTES || 2*SLOT_BYTES>65535) $fatal(1,"slot too small");

    localparam [4:0] WAIT=0, BOOT_READ=1, H_ADDR=2, H_CHECK=3, H_DECIDE=4,
        P_ADDR=5, P_CRC=6, P_DECIDE=7, SELECT=8, R_ADDR=9, R_COPY=10, IDLE=11,
        S_ADDR=12, S_COPY=13, C_ADDR=14, C_CRC=15, INVALIDATE=16, W_ADDR=17,
        W_DATA=18, M_ADDR=19, M_DATA=20, PUBLISH=21, FRONTIER=22, ERROR=23;
    reg [4:0] state;
    reg [15:0] cursor;
    assign dbg_state=state;
    assign cmd_ready=state==IDLE && !active_flags[2];

    function automatic [31:0] crc_byte(input [31:0] previous,input [7:0] value);
        reg [31:0] v; integer b;
        begin
            v=previous^{24'b0,value};
            for(b=0;b<8;b=b+1) v=v[0]?((v>>1)^32'hedb88320):(v>>1);
            crc_byte=v;
        end
    endfunction
    function automatic [15:0] payload_size(input [2:0] flags);
        payload_size=(flags[0]?Z_BYTES:0)+(flags[1]?PS_BYTES:0)+(flags[2]?OUT_BYTES:0);
    endfunction
    function automatic [15:0] slot_base(input slot);
        slot_base=slot?SLOT_BYTES:0;
    endfunction

    // --- per-slot results of the boot scan
    reg [1:0] slot_valid;
    reg [31:0] gen_of [0:1];
    reg [15:0] offset_of [0:1];
    reg [2:0] flags_of [0:1];
    reg frontier;
    reg cand, legal;
    reg [2:0] cflags;
    reg [31:0] crc, field;          // field: last four header bytes, little-endian
    reg [31:0] payload_crc, cgen;
    reg [15:0] coffset;
    // --- pending commit
    reg target_slot, use_new_z, use_new_ps, bank;
    reg [2:0] next_flags;
    reg [15:0] next_offset, next_length;
    reg [31:0] next_generation;

    // Boot image of both slots.
    wire [7:0] scan_data;
    reg [15:0] scan_raddr;
    recap_ram #(.WIDTH(8),.DEPTH(2*SLOT_BYTES+1)) scan_ram(.clk(clk),
        .we(state==BOOT_READ && mem_ready),.waddr(cursor[SW-1:0]),.wdata(mem_rdata),
        .raddr(scan_raddr[SW-1:0]),.rdata(scan_data));
    // Ping-pong payload copy: {bank} mirrors the published record, {~bank} is
    // staging. The bank flips only after the marker is persistent.
    wire [7:0] copy_data;
    reg [PW:0] copy_raddr;
    wire stage_we=state==S_COPY && cursor!=next_length;
    wire restore_step=state==R_COPY;
    reg [7:0] stage_byte;
    recap_ram #(.WIDTH(8),.DEPTH(2<<PW)) copy_ram(.clk(clk),
        .we(stage_we||restore_step),.waddr({restore_step?bank:~bank,cursor[PW-1:0]}),
        .wdata(restore_step?scan_data:stage_byte),.raddr(copy_raddr),.rdata(copy_data));

    assign restore_valid=restore_step;
    assign restore_addr=cursor;
    assign restore_data=scan_data;
    assign id_addr=cursor[6:0]-7'd8;

    wire old_ps=!next_flags[2] && (!next_flags[0]||cursor>=Z_BYTES) && !use_new_ps;
    wire old_z=!next_flags[2] && next_flags[0] && cursor<Z_BYTES && !use_new_z;
    wire [15:0] ps_index=cursor-(next_flags[0]?Z_BYTES:0);
    always @* begin
        scan_raddr=slot_base(cand)+cursor;
        if(state==P_ADDR||state==P_CRC) scan_raddr=slot_base(cand)+HEADER_BYTES+cursor;
        if(state==R_ADDR||state==R_COPY) scan_raddr=slot_base(active_slot)+HEADER_BYTES+cursor;
        // Staging reads the published copy; publication reads the staged copy.
        copy_raddr={~bank,cursor[PW-1:0]};
        if(state==S_ADDR||state==S_COPY) copy_raddr={bank,cursor[PW-1:0]};
        if((state==S_ADDR||state==S_COPY) && old_ps)
            copy_raddr={bank,{PW{1'b0}}}+ps_index+(active_flags[0]?Z_BYTES:0);
        if(next_flags[2]) payload_addr=Z_BYTES+PS_BYTES+cursor;
        else if(next_flags[0] && cursor<Z_BYTES) payload_addr=cursor;
        else payload_addr=Z_BYTES+ps_index;
        stage_byte=(old_z||old_ps)?copy_data:payload_rdata;
    end

    // Header byte for the pending commit; positions 8..103 come from id_data.
    reg [7:0] header_byte;
    always @* begin
        header_byte=0;
        case(cursor)
            1:header_byte=1;
            2:header_byte={5'b0,next_flags};
            4:header_byte=next_generation[7:0];
            5:header_byte=next_generation[15:8];
            6:header_byte=next_generation[23:16];
            7:header_byte=next_generation[31:24];
            104:header_byte=next_offset[7:0];
            105:header_byte=next_offset[15:8];
            108:if(next_flags[0]) header_byte=Z_BYTES&255;
            109:if(next_flags[0]) header_byte=Z_BYTES>>8;
            110:if(next_flags[1]) header_byte=PS_BYTES&255;
            111:if(next_flags[1]) header_byte=PS_BYTES>>8;
            112:if(next_flags[2]) header_byte=OUT_BYTES&255;
            113:if(next_flags[2]) header_byte=OUT_BYTES>>8;
            116:header_byte=payload_crc[7:0];
            117:header_byte=payload_crc[15:8];
            118:header_byte=payload_crc[23:16];
            119:header_byte=payload_crc[31:24];
            120:header_byte=crc[7:0];
            121:header_byte=crc[15:8];
            122:header_byte=crc[23:16];
            123:header_byte=crc[31:24];
            default:if(cursor>=8 && cursor<104) header_byte=id_data;
        endcase
    end

    always @* begin
        mem_valid=0;mem_write=1;mem_addr=0;mem_wdata=0;
        case(state)
            BOOT_READ:begin mem_valid=1;mem_write=0;mem_addr=cursor;end
            INVALIDATE:begin mem_valid=1;mem_addr=slot_base(target_slot);end
            W_DATA:begin mem_valid=1;mem_addr=slot_base(target_slot)+HEADER_BYTES+cursor;mem_wdata=copy_data;end
            M_DATA:begin mem_valid=1;mem_addr=slot_base(target_slot)+cursor;mem_wdata=header_byte;end
            PUBLISH:begin mem_valid=1;mem_addr=slot_base(target_slot);mem_wdata=8'ha5;end
            FRONTIER:begin mem_valid=1;mem_addr=FRONTIER_ADDR;mem_wdata=1;end
            default:mem_write=0;
        endcase
    end

    wire [31:0] next_field={scan_data,field[31:8]};
    // One header byte per step: same legality rules as G4 header_legal().
    reg byte_ok;
    always @* begin
        byte_ok=1;
        case(cursor)
            0:byte_ok=scan_data==8'ha5;
            1:byte_ok=scan_data==1;
            2:byte_ok=scan_data[7:3]==0 && (!scan_data[2] || scan_data[1:0]==0);
            3:byte_ok=scan_data==0;
            7:byte_ok=next_field!=0;
            107:byte_ok=next_field<=CHANNELS && (cflags[1]||cflags[2]||next_field==0) &&
                        (!cflags[2]||next_field==CHANNELS);
            109:byte_ok=next_field[31:16]==(cflags[0]?Z_BYTES:0);
            111:byte_ok=next_field[31:16]==(cflags[1]?PS_BYTES:0);
            113:byte_ok=next_field[31:16]==(cflags[2]?OUT_BYTES:0);
            115:byte_ok=next_field[31:16]==0;
            123:byte_ok=next_field==~crc;
            default:if(cursor>=8 && cursor<104) byte_ok=scan_data==id_data;
        endcase
    end

    wire pick=slot_valid[1] && (!slot_valid[0] || gen_of[1]>gen_of[0]);
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=WAIT;cursor<=0;boot_done<=0;commit_done<=0;protocol_error<=0;
            active_valid<=0;active_slot<=0;active_generation<=0;committed_offset<=0;active_flags<=0;
            slot_valid<=0;frontier<=0;cand<=0;legal<=0;cflags<=0;crc<=0;field<=0;payload_crc<=0;
            cgen<=0;coffset<=0;target_slot<=0;use_new_z<=0;use_new_ps<=0;bank<=0;
            next_flags<=0;next_offset<=0;next_length<=0;next_generation<=0;
        end else begin
            commit_done<=0;
            case(state)
                WAIT:if(boot_start) state<=BOOT_READ;
                BOOT_READ:if(mem_ready) begin
                    if(cursor==FRONTIER_ADDR) begin
                        frontier<=mem_rdata!=0;cand<=0;cursor<=0;legal<=1;crc<=32'hffffffff;state<=H_ADDR;
                    end else cursor<=cursor+1;
                end
                H_ADDR:state<=H_CHECK;
                H_CHECK:begin
                    legal<=legal&&byte_ok;field<=next_field;
                    if(cursor==2) cflags<=scan_data[2:0];
                    if(cursor==7) cgen<=next_field;
                    if(cursor==107) coffset<=next_field[15:0];
                    if(cursor==119) payload_crc<=next_field;
                    if(cursor>=1 && cursor<120) crc<=crc_byte(crc,scan_data);
                    if(cursor==HEADER_BYTES-1) state<=H_DECIDE;
                    else begin cursor<=cursor+1;state<=H_ADDR;end
                end
                H_DECIDE:begin
                    cursor<=0;crc<=32'hffffffff;
                    if(legal) state<=(payload_size(cflags)==0)?P_DECIDE:P_ADDR;
                    else begin legal<=1;cand<=1;state<=cand?SELECT:H_ADDR;end
                end
                P_ADDR:state<=P_CRC;
                P_CRC:begin
                    crc<=crc_byte(crc,scan_data);
                    if(cursor+1==payload_size(cflags)) state<=P_DECIDE;
                    else begin cursor<=cursor+1;state<=P_ADDR;end
                end
                P_DECIDE:begin
                    if(~crc==payload_crc) begin
                        slot_valid[cand]<=1;gen_of[cand]<=cgen;offset_of[cand]<=coffset;flags_of[cand]<=cflags;
                    end
                    cursor<=0;crc<=32'hffffffff;legal<=1;cand<=1;state<=cand?SELECT:H_ADDR;
                end
                SELECT:begin
                    cursor<=0;
                    if(slot_valid!=0) begin
                        active_valid<=1;active_slot<=pick;active_generation<=gen_of[pick];
                        committed_offset<=offset_of[pick];active_flags<=flags_of[pick];
                        if(frontier && !flags_of[pick][2]) begin protocol_error<=1;state<=ERROR;end
                        else if(payload_size(flags_of[pick])==0) begin boot_done<=1;state<=IDLE;end
                        else state<=R_ADDR;
                    end else if(frontier) begin protocol_error<=1;state<=ERROR;end
                    else begin boot_done<=1;state<=IDLE;end
                end
                R_ADDR:state<=R_COPY;
                R_COPY:begin
                    if(cursor+1==payload_size(active_flags)) begin
                        if(active_flags[2] && !frontier) state<=FRONTIER;
                        else begin boot_done<=1;state<=IDLE;end
                    end else begin cursor<=cursor+1;state<=R_ADDR;end
                end
                IDLE:if(cmd_valid && cmd_ready) begin
                    if(active_generation==32'hffffffff || cmd_offset>CHANNELS ||
                       (cmd_output && cmd_offset!=CHANNELS) || (cmd_keep_ps && cmd_offset<committed_offset)) begin
                        protocol_error<=1;state<=ERROR;
                    end else begin
                        next_flags<=cmd_output?3'd4:{1'b0,cmd_keep_ps||active_flags[1],cmd_save_z||active_flags[0]};
                        next_length<=payload_size(cmd_output?3'd4:{1'b0,cmd_keep_ps||active_flags[1],cmd_save_z||active_flags[0]});
                        next_offset<=cmd_output?CHANNELS:(cmd_keep_ps?cmd_offset:committed_offset);
                        next_generation<=active_generation+1;target_slot<=active_valid?!active_slot:1'b0;
                        use_new_z<=cmd_save_z;use_new_ps<=cmd_keep_ps;
                        cursor<=0;crc<=32'hffffffff;state<=S_ADDR;
                    end
                end
                S_ADDR:state<=S_COPY;
                S_COPY:begin
                    if(cursor==next_length) begin
                        payload_crc<=~crc;crc<=32'hffffffff;cursor<=1;state<=C_ADDR;
                    end else begin crc<=crc_byte(crc,stage_byte);cursor<=cursor+1;state<=S_ADDR;end
                end
                // The header is never buffered: CRC pass, then regenerated on write.
                C_ADDR:state<=C_CRC;
                C_CRC:begin
                    if(cursor==119) begin crc<=~crc_byte(crc,header_byte);cursor<=0;state<=INVALIDATE;end
                    else begin crc<=crc_byte(crc,header_byte);cursor<=cursor+1;state<=C_ADDR;end
                end
                INVALIDATE:if(mem_ready) begin
                    if(next_length==0) begin cursor<=1;state<=M_ADDR;end
                    else begin cursor<=0;state<=W_ADDR;end
                end
                W_ADDR:state<=W_DATA;
                W_DATA:if(mem_ready) begin
                    if(cursor+1==next_length) begin cursor<=1;state<=M_ADDR;end
                    else begin cursor<=cursor+1;state<=W_ADDR;end
                end
                M_ADDR:state<=M_DATA;
                M_DATA:if(mem_ready) begin
                    if(cursor==HEADER_BYTES-1) begin cursor<=0;state<=PUBLISH;end
                    else begin cursor<=cursor+1;state<=M_ADDR;end
                end
                PUBLISH:if(mem_ready) begin
                    active_valid<=1;active_slot<=target_slot;active_generation<=next_generation;
                    active_flags<=next_flags;committed_offset<=next_offset;bank<=~bank;
                    if(next_flags[2]) state<=FRONTIER;
                    else begin commit_done<=1;state<=IDLE;end
                end
                FRONTIER:if(mem_ready) begin
                    commit_done<=boot_done;boot_done<=1;state<=IDLE;
                end
                ERROR:protocol_error<=1;
                default:begin protocol_error<=1;state<=ERROR;end
            endcase
        end
    end
endmodule
