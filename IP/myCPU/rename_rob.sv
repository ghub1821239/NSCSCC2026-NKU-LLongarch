`timescale 1ns/1ps
import ooo_contract::*;
module rename_rob #(
    `ifdef SCHOOL_OOO
    parameter integer INTEGRATED_CONTROL = 0,
`endif
    parameter integer RETIRE_WIDTH = 3
) (
`ifdef SCHOOL_OOO
    input wire [31:0] branch_retire_block,
    input wire park_load_completion,
`ifdef SCHOOL_WIDE
    input wire [2:0] complete_park,
`endif
    output wire [63:0] issue_ready_bits,
    output wire [4:0] oldest_rob,
    input wire memory_head_valid, memory_head_is_store, store_retire_ready,
    input wire [4:0] memory_head_rob,
`endif
    input wire clk, resetn,
    input wire [1:0] dispatch_count,
    input candidate_t dispatch[0:2],
    input wire [4:0] iq_free,
    input wire [3:0] lsq_free,
    output logic [1:0] dispatch_take,
    output allocation_t allocation[0:2],
    input wire [2:0] start_valid,
    input wire [4:0] start_rob[0:2],
    output logic [2:0] start_ready, start_accept,
    input wire [2:0] complete_valid,
    input completion_t complete[0:2],
    output logic [2:0] complete_ready, complete_accept,
    input wire [5:0] read_addr[0:5],
    output wire [31:0] read_data[0:5],
    output wire [5:0] read_ready,
    output logic [1:0] commit_count,
    output retire_t commit[0:2],
    input wire branch_valid,
    input wire [4:0] branch_rob,
    output logic branch_ready, recovery_accept,
    output recovery_t recovery_event,
    output wire recovery_busy, recovery_done,
    output recovery_t recovery_info,
    output logic [5:0] rob_count,
    output logic [5:0] token_count,
    output logic [2:0] checkpoint_count,
    output logic [6:0] free_count
);
    logic [5:0] rat[0:31], rrat[0:31];
    logic [63:0] free_bits, ready_bits;
    rob_entry_t entries[0:31];
    logic [3:0] cp_valid;
    logic [4:0] cp_rob[0:3];
    logic [5:0] cp_map[0:3][0:31];
    logic [4:0] head,tail;
`ifdef SCHOOL_OOO
    assign issue_ready_bits = ready_bits;
    assign oldest_rob = head;
`endif
    typedef enum logic [2:0] {NORMAL,DRAIN,INIT,MAP,ROWS,CLEAN,FINISH} state_t;
    state_t state;
    logic [4:0] scan;
`ifdef SCHOOL_OOO
    localparam integer RECOVERY_SCAN_ROWS = INTEGRATED_CONTROL ? 4 : 1;
    wire [4:0] recovery_row[0:3];
    wire [63:0] recovery_used_mask;
    generate if (RECOVERY_SCAN_ROWS == 4) begin: four_row_recovery
        wire [63:0] used_by_row[0:3];
        for (genvar lane=0; lane<4; lane=lane+1) begin: bank
            // Each bank selects one of eight rows. The low bits are constant.
            localparam logic [1:0] BANK_NUMBER = lane;
            assign recovery_row[lane] = {scan[4:2], BANK_NUMBER};
            wire [4:0] row_id = recovery_row[lane];
            wire live_dst = entries[row_id].valid && !entries[row_id].cancelled &&
                            entries[row_id].identity.dst_valid;
            wire [5:0] phys = state == MAP ? rrat[row_id] : entries[row_id].identity.pnew;
            assign used_by_row[lane] = (state == MAP || live_dst) ? (64'd1 << phys) : 64'd0;
        end
        // Take the union before updating the free set, including repeated destinations.
        assign recovery_used_mask = (used_by_row[0] | used_by_row[1]) |
                                    (used_by_row[2] | used_by_row[3]);
    end endgenerate
`endif
    logic [5:0] keep_count;
    recovery_t saved_recovery;
    assign recovery_info=saved_recovery;
    assign recovery_busy=state!=NORMAL;
    assign recovery_done=state==FINISH;
    function automatic integer age(input logic [4:0] slot);
        age=(int'(slot)-int'(head)+32)%32;
    endfunction

    integer n;
    always @* begin
        token_count=0; checkpoint_count=0; free_count=0;
        for(integer j=0;j<32;j=j+1) token_count=token_count+entries[j].token;
        for(integer j=0;j<4;j=j+1) checkpoint_count=checkpoint_count+cp_valid[j];
        for(integer j=0;j<64;j=j+1) free_count=free_count+free_bits[j];
    end
    wire head_exception=rob_count!=0 && entries[head].valid &&
                        entries[head].done && entries[head].exception;
    wire branch_legal=entries[branch_rob].valid && !entries[branch_rob].cancelled &&
        entries[branch_rob].instruction.is_branch && entries[branch_rob].done &&
        !entries[branch_rob].exception && entries[branch_rob].identity.checkpoint_valid &&
        cp_valid[entries[branch_rob].identity.checkpoint] &&
        cp_rob[entries[branch_rob].identity.checkpoint]==branch_rob;
    logic [5:0] event_keep;
    always @* begin
        branch_ready=resetn && state==NORMAL && !head_exception && branch_legal;
        recovery_accept=resetn && state==NORMAL && (head_exception || (branch_valid && branch_ready));
        recovery_event='0; event_keep=0;
        if(recovery_accept) begin
            recovery_event.exception=head_exception;
            recovery_event.rob=head_exception ? head : branch_rob;
            recovery_event.pc=entries[recovery_event.rob].instruction.pc;
            if(head_exception) begin
                recovery_event.code=entries[head].code;
                recovery_event.info=entries[head].info;
            end else event_keep=age(branch_rob)+1;
        end
    end
    wire normal_events=resetn && state==NORMAL && !recovery_accept;
    logic [5:0] renamed_map[0:31], checkpoint_snapshot[0:31];
    logic [63:0] available_phys;
    integer rob_left,iq_left,lsq_left,phys_choice,cp_choice;
    logic prefix_open, branch_allocated;
    always @* begin
        dispatch_take=0;
        available_phys=free_bits;
        rob_left=32-int'(rob_count); iq_left=int'(iq_free); lsq_left=int'(lsq_free);
        // Compute the candidate prefix before applying the recovery/state gate.
        prefix_open=1'b1; branch_allocated=0; phys_choice=-1; cp_choice=-1;
        for(integer a=0;a<32;a=a+1) begin
            renamed_map[a]=rat[a]; checkpoint_snapshot[a]=rat[a];
        end
        for(integer c=0;c<4;c=c+1) if(!cp_valid[c] && cp_choice<0) cp_choice=c;
        for(integer l=0;l<3;l=l+1) begin
            allocation[l]='0; phys_choice=-1;
            for(integer p=1;p<64;p=p+1) if(available_phys[p] && phys_choice<0) phys_choice=p;
            if(l<int'(dispatch_count) && prefix_open) begin
                if(rob_left==0 || iq_left==0 || (dispatch[l].needs_lsq && lsq_left==0) ||
                   (dispatch[l].dst_write && dispatch[l].dst!=0 && phys_choice<0) ||
                   (dispatch[l].is_branch && (branch_allocated || cp_choice<0))) prefix_open=0;
                else begin
                    allocation[l].valid=1;
                    allocation[l].rob=tail+l;
                    allocation[l].src0=dispatch[l].src_use[0] ? renamed_map[dispatch[l].src0] : 0;
                    allocation[l].src1=dispatch[l].src_use[1] ? renamed_map[dispatch[l].src1] : 0;
                    allocation[l].dst_valid=dispatch[l].dst_write && dispatch[l].dst!=0;
                    if(allocation[l].dst_valid) begin
                        allocation[l].pold=renamed_map[dispatch[l].dst];
                        allocation[l].pnew=phys_choice;
                        renamed_map[dispatch[l].dst]=phys_choice;
                        available_phys[phys_choice]=0;
                    end
                    if(dispatch[l].is_branch) begin
                        branch_allocated=1;
                        allocation[l].checkpoint_valid=1; allocation[l].checkpoint=cp_choice;
                        for(integer a=0;a<32;a=a+1) checkpoint_snapshot[a]=renamed_map[a];
                    end
                    dispatch_take=dispatch_take+1;
                    rob_left=rob_left-1; iq_left=iq_left-1;
                    if(dispatch[l].needs_lsq) lsq_left=lsq_left-1;
                end
            end
        end
        // Only an accepted normal cycle exposes the computed prefix. The default
        // also preserves the original inactive behavior for an unknown gate.
        case (normal_events)
            1'b1: begin end
            default: begin
                dispatch_take=0;
                for(integer l=0;l<3;l=l+1) allocation[l]='0;
                for(integer a=0;a<32;a=a+1) begin
                    renamed_map[a]=rat[a]; checkpoint_snapshot[a]=rat[a];
                end
            end
        endcase
    end
    logic commit_open, commit_branch_seen;
    integer ci;
    always @* begin
        commit_count=0; commit_open=normal_events; commit_branch_seen=0; ci=0;
        for(integer l=0;l<3;l=l+1) begin
            commit[l]='0; ci=(int'(head)+l)%32;
            if(l<RETIRE_WIDTH && l<int'(rob_count) && commit_open) begin
                if(!entries[ci].valid || !entries[ci].done || entries[ci].exception) commit_open=0;
`ifdef SCHOOL_OOO
                // Check the reserved LSQ identity and FIFO credit before any retirement state moves.
                else if(entries[ci].instruction.is_branch && INTEGRATED_CONTROL && branch_retire_block[ci]) commit_open=0;
                else if(entries[ci].instruction.is_branch && INTEGRATED_CONTROL && commit_branch_seen) commit_open=0;
                else if (entries[ci].instruction.needs_lsq &&
                         (!memory_head_valid || memory_head_rob != ci[4:0] ||
                          (memory_head_is_store && !store_retire_ready))) commit_open=0;
`endif
                else begin
                    commit[l].valid=1; commit[l].rob=ci;
                    commit[l].pc=entries[ci].instruction.pc;
                    commit[l].dst_valid=entries[ci].identity.dst_valid;
                    commit[l].dst=entries[ci].identity.dst_valid ? entries[ci].instruction.dst : 0;
                    commit[l].pnew=entries[ci].identity.pnew;
                    commit[l].pold=entries[ci].identity.pold;
                    commit_count=commit_count+1;
                    if(entries[ci].instruction.is_branch) commit_branch_seen=1;
                end
            end
        end
    end
    logic [2:0] start_duplicate,complete_duplicate,complete_match,write_valid;
    wire [5:0] write_addr[0:2];
    wire [31:0] write_data[0:2];
    always @* begin
        start_duplicate=0; complete_duplicate=0;
        for(integer a=0;a<3;a=a+1) for(integer b=0;b<3;b=b+1) if(a!=b) begin
            if(start_valid[a] && start_valid[b] && start_rob[a]==start_rob[b]) start_duplicate[a]=1;
            if(complete_valid[a] && complete_valid[b] && complete[a].rob==complete[b].rob) complete_duplicate[a]=1;
        end
        start_ready=0; complete_ready=0; complete_match=0; write_valid=0;
        for(integer l=0;l<3;l=l+1) begin
            start_ready[l]=normal_events && entries[start_rob[l]].valid && !entries[start_rob[l]].done &&
                !entries[start_rob[l]].token && !entries[start_rob[l]].cancelled && !start_duplicate[l] &&
                ready_bits[entries[start_rob[l]].identity.src0] && ready_bits[entries[start_rob[l]].identity.src1];
            complete_match[l]=entries[complete[l].rob].token &&
                complete[l].dst_valid==entries[complete[l].rob].identity.dst_valid &&
                complete[l].pdst==entries[complete[l].rob].identity.pnew &&
                (complete[l].exception || (complete[l].code==0 && complete[l].info==0));
            complete_ready[l]=resetn && (state==NORMAL || state==DRAIN) && complete_match[l] && !complete_duplicate[l];
            write_valid[l]=complete_valid[l] && complete_ready[l] && complete[l].dst_valid &&
                `ifdef SCHOOL_OOO
`ifdef SCHOOL_WIDE
                !(INTEGRATED_CONTROL && complete_park[l]) &&
`else
                !(INTEGRATED_CONTROL && l==1 && park_load_completion) &&
`endif
`endif
                !complete[l].exception && !entries[complete[l].rob].cancelled &&
                !(recovery_accept && age(complete[l].rob)>=int'(event_keep));
        end
        start_accept=start_valid & start_ready;
        complete_accept=complete_valid & complete_ready;
    end
    genvar g;
    generate for(g=0;g<3;g=g+1) begin: wb
        assign write_addr[g]=complete[g].pdst;
        assign write_data[g]=complete[g].value;
    end
    for(g=0;g<6;g=g+1) begin: ready_query
        assign read_ready[g]=ready_bits[read_addr[g]];
    end endgenerate
    physical_regfile prf(.clk(clk),.resetn(resetn),.write_valid(write_valid),
        .write_addr(write_addr),.write_data(write_data),.read_addr(read_addr),.read_data(read_data));

    integer i,a,l,r;
    always @(posedge clk) begin
        if(!resetn) begin
            state<=NORMAL; head<=0; tail<=0; rob_count<=0; scan<=0; keep_count<=0; saved_recovery<='0;
            free_bits<=64'hffff_ffff_0000_0000; ready_bits<=64'h0000_0000_ffff_ffff; cp_valid<=0;
            for(a=0;a<32;a=a+1) begin rat[a]<=a; rrat[a]<=a; entries[a]<='0; end
            for(i=0;i<4;i=i+1) begin
                cp_rob[i]<=0;
                for(a=0;a<32;a=a+1) cp_map[i][a]<=0;
            end
        end else begin
            // Completions also retire tokens on the recovery-accept edge.
            for(l=0;l<3;l=l+1) if(complete_accept[l]) begin
                r=int'(complete[l].rob); entries[r].token<=0;
                if(
`ifdef SCHOOL_OOO
`ifdef SCHOOL_WIDE
                    !(INTEGRATED_CONTROL && complete_park[l]) &&
`else
                    !(INTEGRATED_CONTROL && l==1 && park_load_completion) &&
`endif
`endif
                    !entries[r].cancelled && !(recovery_accept && age(complete[l].rob)>=int'(event_keep))) begin
                    entries[r].done<=1; entries[r].exception<=complete[l].exception;
                    entries[r].code<=complete[l].code; entries[r].info<=complete[l].info;
                    if(write_valid[l]) ready_bits[complete[l].pdst]<=1;
                end
            end
            case(state)
                NORMAL: if(recovery_accept) begin
                    state<=DRAIN; keep_count<=event_keep; saved_recovery<=recovery_event;
                    for(i=0;i<32;i=i+1) begin
                        if(entries[i].valid && age(i)>=int'(event_keep)) entries[i].cancelled<=1;
                        rat[i]<=recovery_event.exception ? rrat[i] :
                            cp_map[entries[branch_rob].identity.checkpoint][i];
                    end
                end else begin
                    for(l=0;l<3;l=l+1) if(start_accept[l]) entries[start_rob[l]].token<=1;
                    for(l=0;l<3;l=l+1) if(l<int'(commit_count)) begin
                        r=int'(commit[l].rob);
                        if(commit[l].dst_valid) begin
                            rrat[commit[l].dst]<=commit[l].pnew;
                            free_bits[commit[l].pold]<=1; ready_bits[commit[l].pold]<=0;
                        end
                        if(entries[r].identity.checkpoint_valid)
                            cp_valid[entries[r].identity.checkpoint]<=0;
                        entries[r]<='0;
                    end
                    for(a=0;a<32;a=a+1) rat[a]<=renamed_map[a];
                    for(l=0;l<3;l=l+1) if(l<int'(dispatch_take)) begin
                        r=int'(allocation[l].rob);
                        entries[r].instruction<=dispatch[l]; entries[r].identity<=allocation[l];
                        entries[r].valid<=1; entries[r].done<=0; entries[r].token<=0;
                        entries[r].cancelled<=0; entries[r].exception<=0; entries[r].code<=0; entries[r].info<=0;
                        if(allocation[l].dst_valid) begin
                            free_bits[allocation[l].pnew]<=0; ready_bits[allocation[l].pnew]<=0;
                        end
                        if(allocation[l].checkpoint_valid) begin
                            cp_valid[allocation[l].checkpoint]<=1; cp_rob[allocation[l].checkpoint]<=allocation[l].rob;
                            for(a=0;a<32;a=a+1) cp_map[allocation[l].checkpoint][a]<=checkpoint_snapshot[a];
                        end
                    end
                    head<=head+commit_count; tail<=tail+dispatch_take;
                    rob_count<=rob_count+dispatch_take-commit_count;
                end
                DRAIN: if(token_count==0) state<=INIT;
                INIT: begin free_bits<=64'hffff_ffff_ffff_fffe; scan<=0; state<=MAP; end
                MAP: begin
`ifdef SCHOOL_OOO
                    if (RECOVERY_SCAN_ROWS == 4) begin
                        free_bits <= free_bits & ~recovery_used_mask;
                        if (scan == 28) begin scan <= 0; state <= ROWS; end
                        else scan <= scan + 5'd4;
                    end else begin
`endif
                        free_bits[rrat[scan]]<=0;
                        if(scan==31) begin scan<=0; state<=ROWS; end else scan<=scan+1;
`ifdef SCHOOL_OOO
                    end
`endif
                end
                ROWS: begin
`ifdef SCHOOL_OOO
                    if (RECOVERY_SCAN_ROWS == 4) begin
                        free_bits <= free_bits & ~recovery_used_mask;
                        for (integer lane=0; lane<4; lane=lane+1) begin
                            if (entries[recovery_row[lane]].valid && !entries[recovery_row[lane]].cancelled) begin
                                if (recovery_row[lane] == saved_recovery.rob)
                                    entries[recovery_row[lane]].identity.checkpoint_valid <= 0;
                            end else entries[recovery_row[lane]] <= '0;
                        end
                        if (scan == 28) state <= CLEAN;
                        else scan <= scan + 5'd4;
                    end else begin
`endif
                        if(entries[scan].valid && !entries[scan].cancelled) begin
                            if(entries[scan].identity.dst_valid) free_bits[entries[scan].identity.pnew]<=0;
                            if(scan==saved_recovery.rob) entries[scan].identity.checkpoint_valid<=0;
                        end else entries[scan]<='0;
                        if(scan==31) state<=CLEAN; else scan<=scan+1;
`ifdef SCHOOL_OOO
                    end
`endif
                end
                CLEAN: begin
                    ready_bits<=(ready_bits & ~free_bits) | 64'd1;
                    tail<=head+keep_count; rob_count<=keep_count;
                    for(i=0;i<4;i=i+1)
                        if(cp_valid[i] && (saved_recovery.exception || age(cp_rob[i])>=int'(keep_count)-1)) cp_valid[i]<=0;
                    state<=FINISH;
                end
                FINISH: state<=NORMAL;
                default: state<=NORMAL;
            endcase
        end
    end
    // synthesis translate_off
    integer x,y;
    always @(posedge clk) if(resetn) begin
        assert(iq_free<=16 && lsq_free<=8 && rob_count<=32) else $fatal(1,"L1_CAPACITY");
        assert(!free_bits[0] && ready_bits[0] && rat[0]==0 && rrat[0]==0) else $fatal(1,"L1_ZERO_STATE");
        for(x=0;x<3;x=x+1) begin
            if(start_valid[x] && normal_events) begin
                assert(!start_duplicate[x]) else $fatal(1,"L1_DUPLICATE_START");
                assert(entries[start_rob[x]].valid && !entries[start_rob[x]].done && !entries[start_rob[x]].token)
                    else $fatal(1,"L1_INVALID_START");
            end
            if(complete_valid[x]) begin
                assert(!complete_duplicate[x]) else $fatal(1,"L1_DUPLICATE_COMPLETE");
                assert(complete_match[x]) else $fatal(1,"L1_COMPLETE_IDENTITY");
            end
            if(commit[x].valid) assert(!entries[commit[x].rob].token) else $fatal(1,"L1_COMMIT_TOKEN");
            for(y=0;y<3;y=y+1) if(write_valid[x] && y<int'(dispatch_take) && allocation[y].dst_valid)
                assert(write_addr[x]!=allocation[y].pnew) else $fatal(1,"L1_ALLOC_WRITE_CONFLICT");
        end
    end
    // synthesis translate_on
endmodule
