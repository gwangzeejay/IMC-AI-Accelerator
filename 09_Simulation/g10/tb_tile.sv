`timescale 1ns/1ps
// Drives recap_tile_dwpw only through its ports. NVM persists over resets;
// every on-tile RAM is overwritten with X at each power loss, so any use of
// stale volatile state shows up as an X in the bus trace or in the output.
module tb_tile;
    `include "params.vh"
    localparam integer NVM=2*SLOT+1;
    reg clk=0; always #5 clk=~clk;
    reg rst_n=0,load_valid=0,start=0; reg [3:0] load_sel=0; reg [15:0] load_addr=0,out_addr=0; reg [31:0] load_data=0;
    wire load_ready,mem_valid,mem_write,done,error; wire [15:0] mem_addr; wire [7:0] mem_wdata,out_data;
    reg [7:0] nvm[0:NVM-1];
    reg pending=0; integer delay_count=0;
    wire mem_ready=rst_n&&pending&&delay_count==0;
    // Read data is only meaningful in the ready cycle.
    wire [7:0] mem_rdata=(mem_ready&&!mem_write)?nvm[mem_addr]:8'hxx;
    recap_tile_dwpw #(.IH(IH),.IW(IW),.CI(CI),.CO(CO),.SLOT_BYTES(SLOT)) dut(.clk(clk),.rst_n(rst_n),
        .load_valid(load_valid),.load_ready(load_ready),.load_sel(load_sel),.load_addr(load_addr),.load_data(load_data),
        .start(start),.mem_valid(mem_valid),.mem_write(mem_write),.mem_addr(mem_addr),.mem_wdata(mem_wdata),
        .mem_ready(mem_ready),.mem_rdata(mem_rdata),.done(done),.error(error),.out_addr(out_addr),.out_data(out_data));

    reg [7:0] x[0:IH*IW*CI-1],wd[0:9*CI-1],wp[0:CI*CO-1],ids[0:95];
    reg [31:0] bd[0:CI-1],bp[0:CO-1],dm[0:CI-1],ds[0:CI-1],pm[0:CO-1],psh[0:CO-1],cfg[0:1];
    integer case_id,save_z,keep_ps,chunk,cut1,cut2,mode,persist,seed,stall,sw,expect_error,backdoor;
    integer casefd,fd,status,i,ack_count,cycle,losses,cut,macs_dw,macs_pw,blocked,boots;
    reg [31:0] rng; reg waiting; reg [24:0] held; reg fire,finished;
    string dir,base,cases,trace,init;

    always @(negedge clk) begin
        if(!rst_n) pending=0;
        else if(!pending && mem_valid) begin
            pending=1;rng=rng*32'd1664525+32'd1013904223;
            delay_count=stall?(rng[17:16]):0;
        end else if(pending && delay_count>0) delay_count=delay_count-1;
    end
    always @(posedge clk) if(rst_n) begin
        cycle=cycle+1;
        if(^{mem_valid,done,error}===1'bx) $fatal(1,"X on control, case %0d",case_id);
        if(waiting && (!mem_valid || {mem_write,mem_addr,mem_wdata}!==held)) $fatal(1,"unstable request, case %0d",case_id);
        waiting=mem_valid&&!mem_ready;held={mem_write,mem_addr,mem_wdata};
        if(mem_valid && (mem_addr>=NVM || ^{mem_write,mem_addr}===1'bx || (mem_write && ^mem_wdata===1'bx)))
            $fatal(1,"bad request case %0d addr %0d data %b",case_id,mem_addr,mem_wdata);
        if(mem_valid&&!mem_ready) blocked=blocked+1;
        if(mem_valid&&mem_ready) begin
            if(mem_write) begin nvm[mem_addr]=mem_wdata;$fdisplay(fd,"W %0d %0d",mem_addr,mem_wdata);end
            else if(mem_addr==0) $fdisplay(fd,"B %0d",cycle);
            else if(mem_addr==NVM-1) $fdisplay(fd,"b");
            ack_count=ack_count+1;pending=0;
        end
        if(dut.mac.operand_valid && dut.mac.operand_ready) begin
            if(dut.pw_phase) macs_pw=macs_pw+1; else macs_dw=macs_dw+1;
        end
        if(dut.state==9 && dut.cmd_ready) $fdisplay(fd,"C %0d %0d %0d",dut.z_commit,!dut.z_commit&&!dut.last_chunk,dut.stop);
        if(dut.ck_done) $fdisplay(fd,"D %0d",cycle);
    end
    // Volatile memories lose their contents.
    `define WIPE(R,N) for(i=0;i<N;i=i+1) dut.R.mem[i]={32{1'bx}};
    task automatic wipe;
        integer i;
        begin
            `WIPE(x_ram,IH*IW*CI) `WIPE(wd_ram,9*CI) `WIPE(wp_ram,CI*CO) `WIPE(bd_ram,CI) `WIPE(bp_ram,CO)
            `WIPE(dm_ram,CI) `WIPE(ds_ram,CI) `WIPE(pm_ram,CO) `WIPE(ps_ram,CO) `WIPE(id_ram,96)
            `WIPE(z_ram,ZB) `WIPE(sum_ram,OB) `WIPE(out_ram,OB) `WIPE(ckpt.scan_ram,NVM)
            for(i=0;i<(2<<$clog2(ZB+PB));i=i+1) dut.ckpt.copy_ram.mem[i]=8'hxx;
            {dut.dw_max,dut.dw_min,dut.dw_ozp,dut.dw_izp,dut.pw_max,dut.pw_min,dut.pw_ozp,dut.pw_izp,dut.chunk,dut.save_z,dut.keep_ps}={82{1'bx}};
        end
    endtask
    task automatic put(input integer sel,input integer addr,input [31:0] data);
        begin load_sel=sel;load_addr=addr;load_data=data;load_valid=1;@(negedge clk);load_valid=0;end
    endtask
    // The slow port path is used in baseline cases; bulk fault cases poke RAMs.
    task automatic boot(input integer z,input integer k);
        integer i;
        begin
            if(!backdoor) begin
                for(i=0;i<IH*IW*CI;i=i+1) put(0,i,x[i]);
                for(i=0;i<9*CI;i=i+1) put(1,i,wd[i]);
                for(i=0;i<CI*CO;i=i+1) put(2,i,wp[i]);
                for(i=0;i<CI;i=i+1) begin put(3,i,bd[i]);put(5,i,dm[i]);put(6,i,ds[i]);end
                for(i=0;i<CO;i=i+1) begin put(4,i,bp[i]);put(7,i,pm[i]);put(8,i,psh[i]);end
                for(i=0;i<96;i=i+1) put(9,i,ids[i]);
            end else begin
                for(i=0;i<IH*IW*CI;i=i+1) dut.x_ram.mem[i]=x[i];
                for(i=0;i<9*CI;i=i+1) dut.wd_ram.mem[i]=wd[i];
                for(i=0;i<CI*CO;i=i+1) dut.wp_ram.mem[i]=wp[i];
                for(i=0;i<CI;i=i+1) begin dut.bd_ram.mem[i]=bd[i];dut.dm_ram.mem[i]=dm[i];dut.ds_ram.mem[i]=ds[i];end
                for(i=0;i<CO;i=i+1) begin dut.bp_ram.mem[i]=bp[i];dut.pm_ram.mem[i]=pm[i];dut.ps_ram.mem[i]=psh[i];end
                for(i=0;i<96;i=i+1) dut.id_ram.mem[i]=ids[i];
            end
            put(10,0,cfg[0]);put(10,1,cfg[1]);put(10,2,{14'b0,k[0],z[0],chunk[15:0]});
            if(mem_valid) $fatal(1,"NVM access before start");
            start=1;@(negedge clk);start=0;boots=boots+1;
        end
    endtask
    task automatic reset_tile;
        begin rst_n=0;load_valid=0;start=0;waiting=0;wipe();repeat(3) @(negedge clk);rst_n=1;@(negedge clk);end
    endtask
    initial begin
        if(!$value$plusargs("BASE=%s",base)||!$value$plusargs("CASES=%s",cases)||!$value$plusargs("TRACE=%s",trace)) $fatal(1,"args");
        casefd=$fopen(cases,"r");fd=$fopen(trace,"w");if(!casefd||!fd) $fatal(1,"files");
        // dir id z ps chunk cut1 cut2 mode persist seed stall switch expect_error backdoor init
        while($fscanf(casefd,"%s %d %d %d %d %d %d %d %d %d %d %d %d %d %s\n",dir,case_id,save_z,keep_ps,chunk,cut1,cut2,mode,persist,seed,stall,sw,expect_error,backdoor,init)==15) begin
            dir={base,dir,"/"};
            $readmemh({dir,"x.hex"},x);$readmemh({dir,"wd.hex"},wd);$readmemh({dir,"wp.hex"},wp);$readmemh({dir,"bd.hex"},bd);$readmemh({dir,"bp.hex"},bp);
            $readmemh({dir,"dm.hex"},dm);$readmemh({dir,"ds.hex"},ds);$readmemh({dir,"pm.hex"},pm);$readmemh({dir,"ps.hex"},psh);
            $readmemh({dir,"ids.hex"},ids);$readmemh({dir,"cfg.hex"},cfg);
            for(i=0;i<NVM;i=i+1) nvm[i]=0;
            if(init!="-") $readmemh({base,init},nvm);
            rng=seed;ack_count=0;cycle=0;losses=0;macs_dw=0;macs_pw=0;blocked=0;boots=0;finished=0;
            $fdisplay(fd,"S %0d",case_id);
            @(negedge clk);reset_tile();boot(save_z,keep_ps);
            while(!finished) begin
                // modes: 0 after ACK n, 1 request n pending, 2 at active cycle n
                cut=losses==0?cut1:cut2;fire=0;
                if(losses<2 && cut>=0) begin
                    if(mode==0) fire=ack_count==cut+1;
                    else if(mode==1) fire=ack_count==cut && pending && mem_valid && !mem_ready;
                    else fire=cycle>=cut;
                end
                if(fire && !done) begin
                    if(mode==1 && persist && mem_write) begin nvm[mem_addr]=mem_wdata;$fdisplay(fd,"U %0d %0d",mem_addr,mem_wdata);end
                    $fdisplay(fd,"X %0d %0d %0d",cycle,dut.state,dut.ckpt.state);
                    losses=losses+1;reset_tile();
                    boot(sw?!save_z:save_z,sw?!keep_ps:keep_ps);
                end else if(error) begin
                    if(!expect_error) $fatal(1,"tile error case %0d",case_id);
                    $fdisplay(fd,"E");finished=1;
                end else if(done) begin
                    if(expect_error) $fatal(1,"expected error absent, case %0d",case_id);
                    $fwrite(fd,"O");
                    for(i=0;i<OB;i=i+1) begin out_addr=i;@(negedge clk);$fwrite(fd," %b",out_data);end
                    $fwrite(fd,"\nM");
                    for(i=0;i<NVM;i=i+1) $fwrite(fd," %h",nvm[i]);
                    $fdisplay(fd,"\nP %0d %0d %0d %0d %0d %0d",cycle,losses,ack_count,macs_dw,macs_pw,blocked);finished=1;
                end else @(negedge clk);
                if(cycle>2000000) $fatal(1,"timeout case %0d",case_id);
            end
        end
        $fclose(fd);$display("PASS tile testbench");$finish;
    end
endmodule
