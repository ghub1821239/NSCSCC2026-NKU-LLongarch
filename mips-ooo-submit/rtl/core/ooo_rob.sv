`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：ooo_rob
// 说明  ：64 项重排序缓冲（ROB）+ 3 路精确顺序退休 + 异常/分支冲刷统一仲裁
//         - 支持 3 路派遣入队、3 路 WB + Store AGU 完成写回、3 路顺序提交
//         - 精确异常在 ROB 队头触发，优先级严格高于任意年轻分支误预测
//         - 分支误预测 1 拍回滚 rob_tail / rob_count，无需等待排空或扫描
//         - 同步维护退休结果值表（用于 3 路内部追踪及 2 路兼容调试提交口）
// ============================================================================
module ooo_rob #(
    parameter integer RETIRE_WIDTH = RETIRE_W // 性能档为 3，兼容双槽调试档可设为 2
)(
    input  wire                  clk,
    input  wire                  resetn,

    // ----------------{来自 ooo_rename 的 3 路派遣分配接口}----------------
    input  wire [1:0]            alloc_cnt,
    input  wire [31:0]           alloc_pc        [0:DECODE_W-1],
    input  wire [2:0]            alloc_dst_valid,
    input  wire [4:0]            alloc_dst_arch  [0:DECODE_W-1],
    input  wire [PREG_W-1:0]     alloc_pnew      [0:DECODE_W-1],
    input  wire [PREG_W-1:0]     alloc_pold      [0:DECODE_W-1],
    input  wire [2:0]            alloc_is_store,
    input  wire [2:0]            alloc_is_mem,
    input  wire [LSQ_W-1:0]      alloc_lsq_idx   [0:DECODE_W-1],
    input  wire [2:0]            alloc_cp_valid,
    input  wire [CP_W-1:0]       alloc_cp_idx    [0:DECODE_W-1],
    input  wire [2:0]            alloc_ex_valid,
    input  wire [7:0]            alloc_ex_code   [0:DECODE_W-1],
    input  wire [31:0]           alloc_ex_info   [0:DECODE_W-1],
    output wire [ROB_W:0]        rob_free_cnt,
    output wire [ROB_W-1:0]      rob_head,
    output wire [ROB_W-1:0]      rob_tail,

    // ----------------{来自执行级 WB（4 路）与 AGU 的完成写回接口}----------------
    input  wb_pkt_t              wb_in           [0:3],        // 4 路写回（Pipe0, Pipe1, Pipe2, Load）
    input  wire                  agu_done_valid,               // Store AGU 或 Load 对齐异常完成通知
    input  wire [ROB_W-1:0]      agu_done_rob,
    input  wire                  agu_done_perm,                // Store 地址合法可写 RAM（非 MMIO）
    input  wire                  agu_done_ex_valid,            // 访存地址未对齐异常（ALE）
    input  wire [7:0]            agu_done_ex_code,
    input  wire [31:0]           agu_done_ex_info,
    input  wire [1:0]            std_valid,                    // Pipe0/1 Store 数据微操作 STD 完成
    input  wire [ROB_W-1:0]      std_rob_idx     [0:1],

    // ----------------{来自 Pipe0 EX 级的分支解析接口}----------------
    input  br_resolve_t          br_res,

    // ----------------{来自 ooo_lsq 的 Store Buffer 空间反压}----------------
    input  wire [2:0]            sbuf_free_cnt,                // Store Buffer 空余槽数（0..4）

    // ----------------{统一冲刷与停机控制输出}----------------
    output wire                  flush_valid,                  // 全局冲刷有效（异常或分支误预测）
    output wire                  flush_all,                    // 1：队头精确异常全清；0：分支部分冲刷
    output wire [ROB_W-1:0]      flush_rob,                    // 分支冲刷边界 ROB 号
    output wire [CP_W-1:0]       flush_cp_idx,                 // 分支恢复检查点号
    output wire [31:0]           flush_pc,                     // 前端重定向 PC
    output wire                  core_halted,                  // 队头异常后精确停机

    // ----------------{3 路顺序退休与精确异常观测输出}----------------
    output retire_pkt_t          retire_out      [0:RETIRE_W-1],
    output wire                  head_ex_fire,                 // 本拍队头精确异常提交脉冲
    output wire [31:0]           head_ex_pc,
    output wire [7:0]            head_ex_code,
    output wire [31:0]           head_ex_info
);

//------------------------{ROB 存储阵列与指针}begin-------------------------//
reg  [ROB_W-1:0]      head_r;
reg  [ROB_W-1:0]      tail_r;
reg  [ROB_W:0]        count_r;
reg  [ROB_W:0]        free_cnt_r; // 寄存空闲项数，消除减法器以缩短 ROB->Rename->Decode 路径
reg                   halted_r;

reg  [ROB_ENTRIES-1:0] done_r;
reg  [ROB_ENTRIES-1:0] st_data_done_r; // Store 写数据 STD 完成位（非 Store 恒为 1）
reg  [ROB_ENTRIES-1:0] dst_valid_r;
reg  [ROB_ENTRIES-1:0] is_store_r;
reg  [ROB_ENTRIES-1:0] is_mem_r;
reg  [ROB_ENTRIES-1:0] store_perm_r;
reg  [ROB_ENTRIES-1:0] cp_valid_r;
reg  [ROB_ENTRIES-1:0] ex_valid_r;

reg  [31:0]           pc_r       [0:ROB_ENTRIES-1];
reg  [4:0]            dst_arch_r [0:ROB_ENTRIES-1];
reg  [PREG_W-1:0]     pnew_r     [0:ROB_ENTRIES-1];
reg  [PREG_W-1:0]     pold_r     [0:ROB_ENTRIES-1];
reg  [LSQ_W-1:0]      lsq_idx_r  [0:ROB_ENTRIES-1];
reg  [CP_W-1:0]       cp_idx_r   [0:ROB_ENTRIES-1];
reg  [7:0]            ex_code_r  [0:ROB_ENTRIES-1];
reg  [31:0]           ex_info_r  [0:ROB_ENTRIES-1];
reg  [31:0]           value_r    [0:ROB_ENTRIES-1]; // 退休调试值记录

// 外部 rob_head 仅在 flush_valid_r=1 时用于冲刷年龄过滤，专设 flush_head_r 隔离 head_r 扇出
reg  [ROB_W-1:0] flush_head_r;

assign rob_head     = flush_head_r;
assign rob_tail     = tail_r;
assign rob_free_cnt = free_cnt_r;
assign core_halted  = halted_r;
//------------------------{ROB 存储阵列与指针}end-------------------------//

//------------------------{精确异常与分支误预测年龄优先级仲裁（输出全打拍，彻底切断跨模块冲刷长路径）}begin-------------------------//
// 队头异常严格优先于任意在途年轻分支误预测
reg              flush_valid_r;
reg              flush_all_r;
reg  [ROB_W-1:0] flush_rob_r;
reg  [CP_W-1:0]  flush_cp_idx_r;
reg  [31:0]      flush_pc_r;
reg              head_ex_fire_r;
reg  [31:0]      head_ex_pc_r;
reg  [7:0]       head_ex_code_r;
reg  [31:0]      head_ex_info_r;

wire br_res_survives = br_res.valid &&
                       (!flush_valid_r ||
                        (!flush_all_r &&
                         !is_strictly_younger(br_res.rob_idx, flush_rob_r, head_r) &&
                         (br_res.rob_idx != flush_rob_r)));
wire [ROB_ENTRIES-1:0] entry_ex_ready = done_r & ex_valid_r;
wire head_has_ex     = resetn && !halted_r && !flush_valid_r && (count_r != {(ROB_W+1){1'b0}}) &&
                       entry_ex_ready[head_r];
wire br_mispred_fire = resetn && !halted_r && !head_has_ex &&
                       br_res_survives && br_res.mispred;

assign head_ex_fire = head_ex_fire_r;
assign head_ex_pc   = head_ex_pc_r;
assign head_ex_code = head_ex_code_r;
assign head_ex_info = head_ex_info_r;

assign flush_valid  = flush_valid_r;
assign flush_all    = flush_all_r;
assign flush_rob    = flush_rob_r;
assign flush_cp_idx = flush_cp_idx_r;
assign flush_pc     = flush_pc_r;
//------------------------{精确异常与分支误预测年龄优先级仲裁（输出全打拍，彻底切断跨模块冲刷长路径）}end-------------------------//

//------------------------{3 路顺序提交仲裁与退休打拍输出（切断 ROB->FreeList/LSQ 长路径）}begin-------------------------//
// 预合并每项可提交标志（每项仅 1 级 LUT5，将 4 组 32:1 MUX 缩为 1 组）
wire [ROB_ENTRIES-1:0] entry_can_retire;
genvar re;
generate
    for (re = 0; re < ROB_ENTRIES; re = re + 1) begin : gen_rob_can_ret
        assign entry_can_retire[re] = done_r[re] && !ex_valid_r[re] &&
                                      (!is_store_r[re] || (st_data_done_r[re] && store_perm_r[re]));
    end
endgenerate

retire_pkt_t retire_comb   [0:RETIRE_W-1];
retire_pkt_t retire_out_r  [0:RETIRE_W-1];
reg  [1:0]   ret_st_cnt_r; // 正在 retire_out_r 中等待下拍入 SBUF 的 Store 数量

// 扣除已在 retire_out_r 中的在途 Store 信用，保证绝不溢出 SBUF
wire [2:0]   eff_sbuf_free = sbuf_free_cnt - {1'b0, ret_st_cnt_r};

reg  [1:0] commit_cnt;
reg        commit_open;
reg  [1:0] st_commit_used;
integer    c;
reg  [ROB_W-1:0] ci;

always @(*) begin
    commit_cnt     = 2'd0;
    // 【优·时序】flush_valid_r=0 时 br_res_survives 恒等价于 br_res.valid，彻底切断 head_r->年龄比较->commit_open
    commit_open    = resetn && !halted_r && !flush_valid_r && !head_has_ex && !(br_res.valid && br_res.mispred);
    st_commit_used = 2'd0;
    for (c = 0; c < RETIRE_W; c = c + 1) begin
        retire_comb[c] = '0;
    end

    for (c = 0; c < RETIRE_W; c = c + 1) begin
        ci = head_r + c[ROB_W-1:0];
        if (commit_open && (c < RETIRE_WIDTH) && ({{(ROB_W-1){1'b0}}, c[1:0]} < count_r)) begin
            if (!entry_can_retire[ci]) begin
                commit_open = 1'b0;
            end
            else if (is_store_r[ci] &&
                     ((st_commit_used >= 2'd2) || ({1'b0, st_commit_used} >= eff_sbuf_free))) begin
                // Store 需等待 Store Buffer 有效空位（单拍最多退休 2 条 Store）
                commit_open = 1'b0;
            end
            else begin
                retire_comb[c].valid     = 1'b1;
                retire_comb[c].pc        = pc_r[ci];
                retire_comb[c].rob_idx   = ci;
                retire_comb[c].dst_valid = dst_valid_r[ci];
                retire_comb[c].dst_arch  = dst_arch_r[ci];
                retire_comb[c].pnew      = pnew_r[ci];
                retire_comb[c].pold      = pold_r[ci];
                retire_comb[c].value     = dst_valid_r[ci] ? value_r[ci] : 32'd0;
                retire_comb[c].is_store  = is_store_r[ci];
                retire_comb[c].is_mem    = is_mem_r[ci];
                retire_comb[c].lsq_idx   = lsq_idx_r[ci];
                retire_comb[c].cp_valid  = cp_valid_r[ci];
                retire_comb[c].cp_idx    = cp_idx_r[ci];
                commit_cnt = commit_cnt + 2'd1;
                if (is_store_r[ci]) begin
                    st_commit_used = st_commit_used + 2'd1;
                end
            end
        end
        else begin
            commit_open = 1'b0;
        end
    end
end

genvar ro;
generate
    for (ro = 0; ro < RETIRE_W; ro = ro + 1) begin : gen_ret_out_reg
        assign retire_out[ro] = retire_out_r[ro];
    end
endgenerate
//------------------------{3 路顺序提交仲裁与退休打拍输出（切断 ROB->FreeList/LSQ 长路径）}end-------------------------//

//------------------------{ROB 时序更新：完成写回、冲刷回滚、派遣与退休}begin-------------------------//
wire [ROB_W-1:0] br_keep_age  = br_res.rob_idx - head_r;
wire [ROB_W:0]   br_keep_cnt  = {1'b0, br_keep_age} + {{ROB_W{1'b0}}, 1'b1};

integer i;
reg [ROB_W-1:0] w_idx;
always @(posedge clk) begin
    if (!resetn) begin
        head_r         <= {ROB_W{1'b0}};
        tail_r         <= {ROB_W{1'b0}};
        count_r        <= {(ROB_W+1){1'b0}};
        free_cnt_r     <= ROB_ENTRIES[ROB_W:0];
        halted_r       <= 1'b0;
        ret_st_cnt_r   <= 2'd0;
        for (i = 0; i < RETIRE_W; i = i + 1) begin
            retire_out_r[i] <= '0;
        end
        flush_valid_r  <= 1'b0;
        flush_all_r    <= 1'b0;
        flush_rob_r    <= {ROB_W{1'b0}};
        flush_head_r   <= {ROB_W{1'b0}};
        flush_cp_idx_r <= {CP_W{1'b0}};
        flush_pc_r     <= 32'd0;
        head_ex_fire_r <= 1'b0;
        head_ex_pc_r   <= 32'd0;
        head_ex_code_r <= EX_NONE;
        head_ex_info_r <= 32'd0;
        done_r         <= {ROB_ENTRIES{1'b0}};
        st_data_done_r <= {ROB_ENTRIES{1'b0}};
        dst_valid_r    <= {ROB_ENTRIES{1'b0}};
        is_store_r   <= {ROB_ENTRIES{1'b0}};
        is_mem_r     <= {ROB_ENTRIES{1'b0}};
        store_perm_r <= {ROB_ENTRIES{1'b0}};
        cp_valid_r   <= {ROB_ENTRIES{1'b0}};
        ex_valid_r   <= {ROB_ENTRIES{1'b0}};
    end
    else begin
        // 默认清零单拍冲刷脉冲，若本拍触发异常或误预测则在下方置起
        flush_valid_r  <= 1'b0;
        flush_all_r    <= 1'b0;
        head_ex_fire_r <= 1'b0;

        // 1. 记录来自 4 路 WB、AGU 与 STD 的完成状态（若同时发生冲刷，过滤被冲刷年轻项）
        for (i = 0; i < 4; i = i + 1) begin
            if (wb_in[i].valid &&
                (!flush_valid_r || (!flush_all_r && !is_strictly_younger(wb_in[i].rob_idx, flush_rob_r, head_r)))) begin
                done_r[wb_in[i].rob_idx]     <= 1'b1;
                value_r[wb_in[i].rob_idx]    <= wb_in[i].result;
                if (wb_in[i].ex_valid) begin
                    ex_valid_r[wb_in[i].rob_idx] <= 1'b1;
                    ex_code_r[wb_in[i].rob_idx]  <= wb_in[i].ex_code;
                    ex_info_r[wb_in[i].rob_idx]  <= wb_in[i].ex_info;
                end
            end
        end

        if (agu_done_valid &&
            (!flush_valid_r || (!flush_all_r && !is_strictly_younger(agu_done_rob, flush_rob_r, head_r)))) begin
            done_r[agu_done_rob]       <= 1'b1;
            store_perm_r[agu_done_rob] <= agu_done_perm;
            if (agu_done_ex_valid) begin
                ex_valid_r[agu_done_rob] <= 1'b1;
                ex_code_r[agu_done_rob]  <= agu_done_ex_code;
                ex_info_r[agu_done_rob]  <= agu_done_ex_info;
            end
        end

        // Store 写数据 STD 完成（来自 Pipe0 / Pipe1）
        for (i = 0; i < 2; i = i + 1) begin
            if (std_valid[i] &&
                (!flush_valid_r || (!flush_all_r && !is_strictly_younger(std_rob_idx[i], flush_rob_r, head_r)))) begin
                st_data_done_r[std_rob_idx[i]] <= 1'b1;
            end
        end

        // 分支自身执行完成标记（严格老于冲刷点的分支绝不丢弃，年轻错路分支精确过滤）
        if (br_res_survives && !head_has_ex) begin
            done_r[br_res.rob_idx] <= 1'b1;
            if (br_res.mispred) begin
                // 误预测分支将在下一拍 flush 恢复边沿释放自身检查点，避免退休时重复释放
                cp_valid_r[br_res.rob_idx] <= 1'b0;
            end
        end

        // 默认打拍输出本拍退休包（若触发异常或误预测，commit_open=0 保证 retire_comb 全 0）
        for (i = 0; i < RETIRE_W; i = i + 1) begin
            retire_out_r[i] <= retire_comb[i];
        end
        ret_st_cnt_r <= st_commit_used;

        // 2. 指针与冲刷状态机更新
        if (head_has_ex) begin
            // 队头精确异常：下拍广播全清脉冲并精确停机
            halted_r       <= 1'b1;
            flush_valid_r  <= 1'b1;
            flush_all_r    <= 1'b1;
            flush_rob_r    <= head_r;
            flush_head_r   <= head_r;
            flush_pc_r     <= pc_r[head_r];
            head_ex_fire_r <= 1'b1;
            head_ex_pc_r   <= pc_r[head_r];
            head_ex_code_r <= ex_code_r[head_r];
            head_ex_info_r <= ex_info_r[head_r];
            head_r         <= {ROB_W{1'b0}};
            tail_r         <= {ROB_W{1'b0}};
            count_r        <= {(ROB_W+1){1'b0}};
            free_cnt_r     <= ROB_ENTRIES[ROB_W:0];
            done_r         <= {ROB_ENTRIES{1'b0}};
            st_data_done_r <= {ROB_ENTRIES{1'b0}};
        end
        else if (br_mispred_fire) begin
            // 1 拍回滚 ROB 尾指针至误预测分支之后，并下拍广播分支冲刷脉冲
            flush_valid_r  <= 1'b1;
            flush_all_r    <= 1'b0;
            flush_rob_r    <= br_res.rob_idx;
            flush_head_r   <= head_r;
            flush_cp_idx_r <= br_res.cp_idx;
            flush_pc_r     <= br_res.redirect_pc;
            tail_r         <= br_res.rob_idx + {{(ROB_W-1){1'b0}}, 1'b1};
            count_r        <= br_keep_cnt;
            free_cnt_r     <= ROB_ENTRIES[ROB_W:0] - br_keep_cnt;
        end
        else if (!flush_valid_r && !halted_r) begin
            // 正常派遣入队（最多 3 路）
            for (i = 0; i < DECODE_W; i = i + 1) begin
                if (i < alloc_cnt) begin
                    w_idx = tail_r + i[ROB_W-1:0];
                    pc_r[w_idx]           <= alloc_pc[i];
                    dst_valid_r[w_idx]    <= alloc_dst_valid[i];
                    dst_arch_r[w_idx]     <= alloc_dst_arch[i];
                    pnew_r[w_idx]         <= alloc_pnew[i];
                    pold_r[w_idx]         <= alloc_pold[i];
                    is_store_r[w_idx]     <= alloc_is_store[i];
                    is_mem_r[w_idx]       <= alloc_is_mem[i];
                    store_perm_r[w_idx]   <= 1'b0;
                    lsq_idx_r[w_idx]      <= alloc_lsq_idx[i];
                    cp_valid_r[w_idx]     <= alloc_cp_valid[i];
                    cp_idx_r[w_idx]       <= alloc_cp_idx[i];
                    // 取指/译码异常指令入队即 done，等待到达队头精确上报
                    done_r[w_idx]         <= alloc_ex_valid[i];
                    st_data_done_r[w_idx] <= !alloc_is_store[i] || alloc_ex_valid[i];
                    ex_valid_r[w_idx]     <= alloc_ex_valid[i];
                    ex_code_r[w_idx]      <= alloc_ex_code[i];
                    ex_info_r[w_idx]      <= alloc_ex_info[i];
                    value_r[w_idx]        <= 32'd0;
                end
            end

            head_r     <= head_r     + {{(ROB_W-2){1'b0}}, commit_cnt};
            tail_r     <= tail_r     + {{(ROB_W-2){1'b0}}, alloc_cnt};
            count_r    <= count_r    + {{(ROB_W-1){1'b0}}, alloc_cnt}  - {{(ROB_W-1){1'b0}}, commit_cnt};
            free_cnt_r <= free_cnt_r + {{(ROB_W-1){1'b0}}, commit_cnt} - {{(ROB_W-1){1'b0}}, alloc_cnt};
        end
    end
end
//------------------------{ROB 时序更新：完成写回、冲刷回滚、派遣与退休}end-------------------------//

// synthesis translate_off
always @(posedge clk) begin
    if (resetn) begin
        assert (count_r <= ROB_ENTRIES)
            else $fatal(1, "OOO_ROB_OVERFLOW");
    end
end
// synthesis translate_on

endmodule
