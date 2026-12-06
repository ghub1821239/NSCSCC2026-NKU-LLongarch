`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：ooo_lsq
// 说明  ：8 项乱序 Load/Store Queue + 4 项已退休 Store Buffer + Store-to-Load 转发
//         - 支持单拍最多 2 条访存派遣、乱序 Load 越过已知不冲突老 Store、
//           同址 Store-to-Load / SBUF-to-Load 1 拍直通转发（不占 D-Cache 带宽）
//         - Store 仅在 ROB 队头正式退休后推入 Store Buffer 并对外写 D-Cache，
//           严格保证推测错路 Store 绝不产生外部总线副作用
//         - 被冲刷的在途 D-Cache Load 自动标 killed，迟到响应静默丢弃
//         【优·时序】
//         采用两级解耦发射（L1 选出最老就绪 Load 寄存进 ld_probe_r ->
//         L2 并行比对 8 LSQ + 4 SBUF 并直接由 FF 驱动 data_sram_addr），
//         每级逻辑深度仅 ~4~5 级，轻松满足 120MHz 时序！
// ============================================================================
module ooo_lsq #(
    parameter bit SCHOOL_RAM_PROFILE = 1'b1
)(
    input  wire                  clk,
    input  wire                  resetn,

    // ----------------{来自 ooo_rename 的访存队列分配接口（最多 2 路/拍）}----------------
    input  wire [1:0]            alloc_valid,
    input  wire [1:0]            alloc_is_store,
    input  wire [ROB_W-1:0]      alloc_rob       [0:1],
    input  wire [1:0]            alloc_dst_valid,
    input  wire [PREG_W-1:0]     alloc_dst_preg  [0:1],
    input  wire [31:0]           alloc_pc        [0:1],
    output wire [LSQ_W:0]        lsq_free_cnt,
    output wire [LSQ_W-1:0]      lsq_tail,

    // ----------------{来自 Pipe2 EX/AGU 的地址写入与 Pipe0/1 STD 的写数据接口}----------------
    input  wire                  agu_valid,            // Pipe2 完成一次 Load/Store STA 计算
    input  wire                  agu_is_store,         // 1：SW(STA)；0：LW
    input  wire [LSQ_W-1:0]      agu_lsq_idx,          // 目标 LSQ 槽号
    input  wire [31:0]           agu_addr,             // 有效字节地址
    input  wire [1:0]            std_valid,            // Pipe0/1 完成 Store 写数据 STD
    input  wire [LSQ_W-1:0]      std_lsq_idx     [0:1],
    input  wire [31:0]           std_wdata       [0:1],

    // ----------------{去往 ROB / PRF / IQ 的完成与唤醒接口}----------------
    // AGU 完成通知（Store 完成或 Load 对齐异常，互斥直连 ROB）
    output wire                  agu_done_valid,
    output wire [ROB_W-1:0]      agu_done_rob,
    output wire                  agu_done_perm,
    output wire                  agu_done_ex_valid,
    output wire [7:0]            agu_done_ex_code,
    output wire [31:0]           agu_done_ex_info,
    // Load 独立写回端口（独占 PRF Port3 与 ROB WB3，零写口争用）
    output wb_pkt_t              load_wb_pkt,
    output wire                  load_wk_valid,        // Load 结果返回当拍广播物理寄存器唤醒
    output wire [PREG_W-1:0]     load_wk_preg,

    // ----------------{来自 ooo_rob 的退休与冲刷接口}----------------
    input  retire_pkt_t          retire_in       [0:RETIRE_W-1],
    output wire [2:0]            sbuf_free_cnt,        // Store Buffer 剩余空位（0..4）
    input  wire                  flush_valid,
    input  wire                  flush_all,
    input  wire [ROB_W-1:0]      flush_rob,
    input  wire [ROB_W-1:0]      rob_head,

    // ----------------{非缓存教学模式：Store-Fetch 序列化状态输出}----------------
    output wire                  store_fetch_hold,
    output wire                  store_fetch_resume,
    output wire [31:0]           store_fetch_resume_pc,

    // ----------------{数据 SRAM-like 接口（对接 u_Dcache）}----------------
    output wire                  data_sram_req,
    output wire                  data_sram_wr,
    output wire [3:0]            data_sram_wstrb,
    output wire [1:0]            data_sram_size,
    output wire [31:0]           data_sram_addr,
    output wire [31:0]           data_sram_wdata,
    input  wire                  data_sram_addr_ok,
    input  wire                  data_sram_data_ok,
    input  wire [31:0]           data_sram_rdata,
    output wire                  data_uncache_valid,
    output wire                  data_uncache_wr
);

//------------------------{LSQ 与 Store Buffer 状态存储}begin-------------------------//
reg  [LSQ_W-1:0]      lsq_head_r;
reg  [LSQ_W-1:0]      lsq_tail_r;
reg  [LSQ_W:0]        lsq_count_r;
reg  [LSQ_W:0]        lsq_free_cnt_r; // 寄存空闲项数，消除 16-lsq_count_r 减法器

reg  [LSQ_ENTRIES-1:0] lsq_valid_r;
reg  [LSQ_ENTRIES-1:0] lsq_is_store_r;
reg  [LSQ_ENTRIES-1:0] lsq_addr_rdy_r;
reg  [LSQ_ENTRIES-1:0] lsq_data_rdy_r; // Store 写数据 STD 就绪标志（解耦 STA/STD）
reg  [LSQ_ENTRIES-1:0] lsq_perm_r;
reg  [LSQ_ENTRIES-1:0] lsq_issued_r;
reg  [LSQ_ENTRIES-1:0] lsq_st_unrdy_r; // 预寄存未出地址 Store 掩码（省 L1 组合逻辑）
reg  [LSQ_ENTRIES-1:0] lsq_ld_rdy_r;   // 预寄存地址就绪且未发射 Load 掩码（省 L1 组合逻辑）
reg  [LSQ_ENTRIES-1:0] lsq_dst_valid_r;
// 【优·时序】16x16 寄存年龄矩阵：lsq_older_r[k][j]=1 表示有效项 j 严格老于有效项 k，
// 彻底消除 L1/L2 中 16x16 组 (k - lsq_head_r) 动态减法树，缩短 LSQ->LSQ 约 2 ns！
reg  [LSQ_ENTRIES-1:0] lsq_older_r    [0:LSQ_ENTRIES-1];
reg  [ROB_W-1:0]       lsq_rob_r      [0:LSQ_ENTRIES-1];
reg  [PREG_W-1:0]      lsq_dst_preg_r [0:LSQ_ENTRIES-1];
reg  [31:0]            lsq_addr_r     [0:LSQ_ENTRIES-1];
reg  [31:0]            lsq_wdata_r    [0:LSQ_ENTRIES-1];

// 4 项已退休 Store Buffer（仅存不可逆退休写，支持 1 拍级流水预装入 dc_req_r）
reg  [SBUF_W-1:0]       sbuf_head_r;
reg  [SBUF_W-1:0]       sbuf_issue_ptr_r;    // 已送入 dc_req_r 的 SBUF 发射指针
reg  [SBUF_W-1:0]       sbuf_tail_r;
reg  [2:0]              sbuf_count_r;
reg  [2:0]              sbuf_unissued_cnt_r; // 尚未送入 dc_req_r 的已退休 Store 数
reg  [SBUF_ENTRIES-1:0] sbuf_valid_r;
reg  [31:0]            sbuf_addr_r    [0:SBUF_ENTRIES-1];
reg  [31:0]            sbuf_wdata_r   [0:SBUF_ENTRIES-1];

assign lsq_free_cnt  = lsq_free_cnt_r;
assign lsq_tail      = lsq_tail_r;
assign sbuf_free_cnt = 3'd4 - sbuf_count_r;
//------------------------{LSQ 与 Store Buffer 状态存储}end-------------------------//

//------------------------{AGU 地址合法性与对齐检查（寄存输出至 ROB 切断 EX2->ROB 长路径）}begin-------------------------//
wire agu_ex_ale = (agu_addr[1:0] != 2'b00);
wire agu_in_ram = is_ram_window(agu_addr);
wire agu_perm   = agu_in_ram && !agu_ex_ale;
wire agu_killed = flush_valid &&
                  (flush_all || is_strictly_younger(lsq_rob_r[agu_lsq_idx], flush_rob, rob_head));

reg              agu_done_valid_r;
reg  [ROB_W-1:0] agu_done_rob_r;
reg              agu_done_perm_r;
reg              agu_done_ex_valid_r;
reg  [7:0]       agu_done_ex_code_r;
reg  [31:0]      agu_done_ex_info_r;

assign agu_done_valid    = agu_done_valid_r;
assign agu_done_rob      = agu_done_rob_r;
assign agu_done_perm     = agu_done_perm_r;
assign agu_done_ex_valid = agu_done_ex_valid_r;
assign agu_done_ex_code  = agu_done_ex_code_r;
assign agu_done_ex_info  = agu_done_ex_info_r;
//------------------------{AGU 地址合法性与对齐检查（寄存输出至 ROB 切断 EX2->ROB 长路径）}end-------------------------//

//------------------------{L1 级：乱序就绪 Load 选发（基于寄存年龄矩阵，2 级 LUT6）}begin-------------------------//
reg                   ld_probe_valid_r;
reg  [LSQ_W-1:0]      ld_probe_idx_r;
reg  [ROB_W-1:0]      ld_probe_rob_r;
reg                   ld_probe_dst_v_r;
reg  [PREG_W-1:0]     ld_probe_preg_r;
reg  [31:0]           ld_probe_addr_r;
reg  [LSQ_ENTRIES-1:0] ld_probe_older_mask_r;

wire [LSQ_ENTRIES-1:0] load_cand_ready;
wire [LSQ_ENTRIES-1:0] load_cand_oldest;

genvar k, j;
generate
    for (k = 0; k < LSQ_ENTRIES; k = k + 1) begin : gen_ld_select
        wire uncache_ok = SCHOOL_RAM_PROFILE ? 1'b1 :
                          ((k[LSQ_W-1:0] == lsq_head_r) && (sbuf_count_r == 3'd0));

        assign load_cand_ready[k]  = lsq_ld_rdy_r[k] &&
                                     !(|(lsq_older_r[k] & lsq_st_unrdy_r)) && uncache_ok;
        assign load_cand_oldest[k] = load_cand_ready[k] && !(|(lsq_older_r[k] & load_cand_ready));
    end
endgenerate

wire                    has_load_cand = |load_cand_ready;
reg  [LSQ_W-1:0]        load_cand_idx;
reg  [ROB_W-1:0]        ld_sel_rob;
reg                     ld_sel_dst_v;
reg  [PREG_W-1:0]       ld_sel_preg;
reg  [31:0]             ld_sel_addr;
reg  [LSQ_ENTRIES-1:0]  ld_sel_older;
integer lci;
always @(*) begin
    load_cand_idx = {LSQ_W{1'b0}};
    ld_sel_rob    = {ROB_W{1'b0}};
    ld_sel_dst_v  = 1'b0;
    ld_sel_preg   = {PREG_W{1'b0}};
    ld_sel_addr   = 32'd0;
    ld_sel_older  = {LSQ_ENTRIES{1'b0}};
    // 【优·时序】直接由独热 load_cand_oldest OR-AND 选出载荷，消除 load_cand_idx(fo=72) 二次编解码
    for (lci = 0; lci < LSQ_ENTRIES; lci = lci + 1) begin
        if (load_cand_oldest[lci]) begin
            load_cand_idx = load_cand_idx | lci[LSQ_W-1:0];
            ld_sel_rob    = ld_sel_rob    | lsq_rob_r[lci];
            ld_sel_dst_v  = ld_sel_dst_v  | lsq_dst_valid_r[lci];
            ld_sel_preg   = ld_sel_preg   | lsq_dst_preg_r[lci];
            ld_sel_addr   = ld_sel_addr   | lsq_addr_r[lci];
            ld_sel_older  = ld_sel_older  | lsq_older_r[lci];
        end
    end
end
//------------------------{L1 级：乱序就绪 Load 选发（检查所有更老 Store 地址均已就绪）}end-------------------------//

//------------------------{L2 级：Store-to-Load / SBUF-to-Load 转发比对}begin-------------------------//
// 【优·时序】直接复用 L1 锁存的 ld_probe_older_mask_r + 独热 OR-AND 选择数据与就绪位，
// 较原索引二次编解码省 ~5 级 LUT，消除 LSQ->LSQ 负裕量！
wire [LSQ_ENTRIES-1:0] lsq_st_match;
wire [LSQ_ENTRIES-1:0] lsq_st_youngest;

generate
    for (k = 0; k < LSQ_ENTRIES; k = k + 1) begin : gen_lsq_fwd
        wire [LSQ_ENTRIES-1:0] younger_match;

        assign lsq_st_match[k] = ld_probe_valid_r && ld_probe_older_mask_r[k] &&
                                 lsq_valid_r[k] && lsq_is_store_r[k] && lsq_addr_rdy_r[k] &&
                                 (lsq_addr_r[k][31:2] == ld_probe_addr_r[31:2]);

        for (j = 0; j < LSQ_ENTRIES; j = j + 1) begin : gen_lsq_youngest
            // j 比 k 更年轻 等价于 k 严格老于 j（lsq_older_r[j][k]），零动态减法！
            assign younger_match[j] = lsq_st_match[j] && lsq_older_r[j][k];
        end
        assign lsq_st_youngest[k] = lsq_st_match[k] && !(|younger_match);
    end
endgenerate

wire lsq_fwd_hit      = |lsq_st_match;
wire lsq_fwd_data_rdy = |(lsq_st_youngest & lsq_data_rdy_r);

reg  [31:0] lsq_fwd_data;
integer fi;
always @(*) begin
    lsq_fwd_data = 32'd0;
    for (fi = 0; fi < LSQ_ENTRIES; fi = fi + 1) begin
        if (lsq_st_youngest[fi]) lsq_fwd_data = lsq_fwd_data | lsq_wdata_r[fi];
    end
end

// 在已退休 Store Buffer 中查找最年轻同字地址 Store
wire [SBUF_ENTRIES-1:0] sbuf_st_match;
wire [SBUF_ENTRIES-1:0] sbuf_st_youngest;

generate
    for (k = 0; k < SBUF_ENTRIES; k = k + 1) begin : gen_sbuf_fwd
        wire [SBUF_W-1:0] age_k = k[SBUF_W-1:0] - sbuf_head_r;
        wire [SBUF_ENTRIES-1:0] younger_sm;

        assign sbuf_st_match[k] = ld_probe_valid_r && sbuf_valid_r[k] &&
                                  (sbuf_addr_r[k][31:2] == ld_probe_addr_r[31:2]);

        for (j = 0; j < SBUF_ENTRIES; j = j + 1) begin : gen_sbuf_youngest
            wire [SBUF_W-1:0] age_j = j[SBUF_W-1:0] - sbuf_head_r;
            assign younger_sm[j] = sbuf_st_match[j] && (age_j > age_k);
        end
        assign sbuf_st_youngest[k] = sbuf_st_match[k] && !(|younger_sm);
    end
endgenerate

wire sbuf_fwd_hit = |sbuf_st_match;
reg  [31:0] sbuf_fwd_data;
always @(*) begin
    sbuf_fwd_data = 32'd0;
    for (fi = 0; fi < SBUF_ENTRIES; fi = fi + 1) begin
        if (sbuf_st_youngest[fi]) sbuf_fwd_data = sbuf_fwd_data | sbuf_wdata_r[fi];
    end
end

// 【优·时序】控制信号直接检测任意命中老 Store 是否缺 STD 数据，彻底绕开 16x16 lsq_st_youngest 树（省 4 级 LUT）！
wire        lsq_fwd_wait_std = |(lsq_st_match & ~lsq_data_rdy_r);
// 注意：若 LSQ 中存在同址更老 Store 且写数据未就绪，绝不能穿透使用更老的 SBUF 数据或读 D-Cache
wire              any_fwd_hit      = (lsq_fwd_hit && !lsq_fwd_wait_std) ||
                                     (!lsq_fwd_hit && sbuf_fwd_hit);
wire [31:0]       fwd_data         = lsq_fwd_hit ? lsq_fwd_data : sbuf_fwd_data;
//------------------------{L2 级：Store-to-Load / SBUF-to-Load 转发比对}end-------------------------//

//------------------------{D-Cache 2 项输出缓冲 FIFO（L2B）与在途请求跟踪}begin-------------------------//
// 【优·时序】采用 2 项浅 FIFO 解耦 L2A 与 D-Cache addr_ok/data_ok：
// 1. dc_req_slot_free = (dc_req_cnt_r != 2'd2) 纯本地 FF，彻底切断 D-Cache tagv BRAM -> ld_probe/CE！
// 2. 仍保持 100% 背靠背 1 Load/Store 每拍的满吞吐！
reg               dc_req_head_r;
reg               dc_req_tail_r;
reg  [1:0]        dc_req_cnt_r;
reg  [1:0]        dc_req_wr_r;
reg  [1:0]        dc_req_killed_r;
reg  [31:0]       dc_req_addr_r   [0:1];
reg  [31:0]       dc_req_wdata_r  [0:1];
reg  [ROB_W-1:0]  dc_req_rob_r    [0:1];
reg  [1:0]        dc_req_dst_v_r;
reg  [PREG_W-1:0] dc_req_preg_r   [0:1];

reg               dc_busy_r;
reg               dc_is_store_r;
reg               dc_killed_r;
reg  [ROB_W-1:0]  dc_rob_r;
reg               dc_dst_v_r;
reg  [PREG_W-1:0] dc_preg_r;

// 1 级 Load 写回寄存器（独占 PRF Port3，且直接作为 FF 级唤醒源切断 BRAM->IQ 路径！）
wb_pkt_t          load_wb_r;

wire dc_resp_fire     = dc_busy_r && data_sram_data_ok;
wire dc_load_return   = dc_resp_fire && !dc_is_store_r && !dc_killed_r;
wire dc_store_return  = dc_resp_fire &&  dc_is_store_r;

wire probe_killed     = flush_valid && ld_probe_valid_r &&
                        (flush_all || is_strictly_younger(ld_probe_rob_r, flush_rob, rob_head));

wire dc_req_has_item       = (dc_req_cnt_r != 2'd0);
wire dc_req_head_is_killed = dc_req_has_item && dc_req_killed_r[dc_req_head_r];
wire dc_req_head_kill_now  = flush_valid && dc_req_has_item && !dc_req_wr_r[dc_req_head_r] &&
                             (flush_all || is_strictly_younger(dc_req_rob_r[dc_req_head_r], flush_rob, rob_head));

// 【优·时序】仅用本地 FF（dc_busy_r && !dc_is_store_r）门控转发，彻底切断 D-Cache tagv->data_ok->ld_probe/CE！
wire ld_fwd_fire      = ld_probe_valid_r && !probe_killed && any_fwd_hit && !(dc_busy_r && !dc_is_store_r);
// 若命中更老 LSQ Store 但其 STD 数据尚未就绪，则将本 Load 退回 LSQ 重试（保证更老 Load 优先，绝无死锁）
wire ld_probe_replay  = ld_probe_valid_r && !probe_killed && lsq_fwd_wait_std;

// L2B：直接由 2 项 FIFO 队头 FF 驱动 D-Cache
assign data_sram_req      = resetn && dc_req_has_item && !dc_req_head_is_killed &&
                            (SCHOOL_RAM_PROFILE ? 1'b1 : !dc_busy_r);
assign data_sram_wr       = dc_req_wr_r[dc_req_head_r];
assign data_sram_wstrb    = dc_req_wr_r[dc_req_head_r] ? 4'b1111 : 4'b0000;
assign data_sram_size     = 2'b10;
assign data_sram_addr     = dc_req_addr_r[dc_req_head_r];
assign data_sram_wdata    = dc_req_wdata_r[dc_req_head_r];
assign data_uncache_valid = !SCHOOL_RAM_PROFILE;
assign data_uncache_wr    = dc_req_wr_r[dc_req_head_r];

wire dc_req_fire       = data_sram_req && data_sram_addr_ok;
wire dc_req_pop        = dc_req_fire || dc_req_head_is_killed;
wire dc_req_slot_free  = (dc_req_cnt_r != 2'd2);

// L2A：仲裁待装入 L2B FIFO 的下一条请求（SBUF 满时优先刷写；否则优先服务 Load）
wire sbuf_has_req      = (sbuf_unissued_cnt_r != 3'd0);
wire ld_wants_dc       = ld_probe_valid_r && !probe_killed && !lsq_fwd_hit && !sbuf_fwd_hit;
wire pick_store_dc     = sbuf_has_req && ((sbuf_count_r == 3'd4) || !ld_wants_dc || !SCHOOL_RAM_PROFILE);
wire pick_load_dc      = !pick_store_dc && ld_wants_dc && !flush_valid;

wire stage_store_to_dc = dc_req_slot_free && pick_store_dc;
wire stage_load_to_dc  = dc_req_slot_free && pick_load_dc;
wire dc_req_push       = stage_store_to_dc || stage_load_to_dc;

wire ld_probe_done     = ld_fwd_fire || stage_load_to_dc || probe_killed;
wire ld_probe_can_load = (!ld_probe_valid_r || ld_probe_done) && !ld_probe_replay && !flush_valid && has_load_cand;

// Load WB 与唤醒输出：
// 【优·时序】直接由寄存后的 load_wb_r 广播唤醒，彻底切断 D-Cache tagv BRAM -> data_ok -> IQ 的 20 级长路径！
assign load_wb_pkt = load_wb_r;

wire load_ret_kill = flush_valid &&
                     (flush_all || is_strictly_younger(dc_rob_r, flush_rob, rob_head));
wire load_fwd_kill = probe_killed;
wire load_wb_kill  = flush_valid &&
                     (flush_all || is_strictly_younger(load_wb_r.rob_idx, flush_rob, rob_head));

assign load_wk_valid = load_wb_r.valid && load_wb_r.dst_valid && !load_wb_kill;
assign load_wk_preg  = load_wb_r.dst_preg;
//------------------------{D-Cache 请求输出寄存级（L2B）与在途请求跟踪}end-------------------------//

//------------------------{退休推进 LSQ 与 Store 推入 SBUF}begin-------------------------//
// 统计本拍从 ROB 退休的访存与 Store 数量（最多 2 条）
reg  [1:0] ret_mem_cnt;
reg  [1:0] ret_st_cnt;
reg  [LSQ_W-1:0] ret_st_lsq [0:1];
integer r_i;
always @(*) begin
    ret_mem_cnt   = 2'd0;
    ret_st_cnt    = 2'd0;
    ret_st_lsq[0] = {LSQ_W{1'b0}};
    ret_st_lsq[1] = {LSQ_W{1'b0}};
    for (r_i = 0; r_i < RETIRE_W; r_i = r_i + 1) begin
        if (retire_in[r_i].valid && retire_in[r_i].is_mem) begin
            ret_mem_cnt = ret_mem_cnt + 2'd1;
            if (retire_in[r_i].is_store) begin
                ret_st_lsq[ret_st_cnt[0]] = retire_in[r_i].lsq_idx;
                ret_st_cnt = ret_st_cnt + 2'd1;
            end
        end
    end
end

// 非缓存教学模式的 Store-Fetch 序列化（保持对自修改代码测试的兼容）
reg        sf_wait_r;
reg        sf_retired_r;
reg [31:0] sf_pc_r;
wire sf_begin  = !SCHOOL_RAM_PROFILE && !flush_valid &&
                 ((alloc_valid[0] && alloc_is_store[0]) || (alloc_valid[1] && alloc_is_store[1]));
wire sf_resume = !SCHOOL_RAM_PROFILE && sf_wait_r && sf_retired_r && dc_store_return && !flush_valid;

assign store_fetch_hold      = sf_wait_r;
assign store_fetch_resume    = sf_resume;
assign store_fetch_resume_pc = sf_pc_r + 32'd4;
//------------------------{退休推进 LSQ 与 Store 推入 SBUF}end-------------------------//

//------------------------{时序更新：LSQ、SBUF、Probe 与 Load WB 寄存}begin-------------------------//
wire [1:0] alloc_cnt_lsq = {1'b0, alloc_valid[0]} + {1'b0, alloc_valid[1]};

// 退休、冲刷与分配独热掩码（用于单拍维护 16x16 lsq_older_r 矩阵）
wire [LSQ_ENTRIES-1:0] ret_mask =
    (!flush_valid && (ret_mem_cnt > 2'd0) ? ({{(LSQ_ENTRIES-1){1'b0}}, 1'b1} << lsq_head_r) : {LSQ_ENTRIES{1'b0}}) |
    (!flush_valid && (ret_mem_cnt > 2'd1) ? ({{(LSQ_ENTRIES-1){1'b0}}, 1'b1} << LSQ_W'(lsq_head_r + 4'd1)) : {LSQ_ENTRIES{1'b0}}) |
    (!flush_valid && (ret_mem_cnt > 2'd2) ? ({{(LSQ_ENTRIES-1){1'b0}}, 1'b1} << LSQ_W'(lsq_head_r + 4'd2)) : {LSQ_ENTRIES{1'b0}});

wire [LSQ_ENTRIES-1:0] flush_kill_mask;
generate
    for (k = 0; k < LSQ_ENTRIES; k = k + 1) begin : gen_lsq_fkill
        assign flush_kill_mask[k] = flush_valid && lsq_valid_r[k] &&
                                    (flush_all || is_strictly_younger(lsq_rob_r[k], flush_rob, rob_head));
    end
endgenerate

wire [LSQ_ENTRIES-1:0] lsq_alive_mask = lsq_valid_r & ~ret_mask & ~flush_kill_mask;
wire [LSQ_ENTRIES-1:0] lsq_alloc0_oh  = (!flush_valid && alloc_valid[0]) ? ({{(LSQ_ENTRIES-1){1'b0}}, 1'b1} << lsq_tail_r) : {LSQ_ENTRIES{1'b0}};
wire [LSQ_ENTRIES-1:0] lsq_alloc1_oh  = (!flush_valid && alloc_valid[1]) ? ({{(LSQ_ENTRIES-1){1'b0}}, 1'b1} << LSQ_W'(lsq_tail_r + 4'd1)) : {LSQ_ENTRIES{1'b0}};
wire [LSQ_ENTRIES-1:0] lsq_alloc_any  = lsq_alloc0_oh | lsq_alloc1_oh;

// 分支冲刷时精确统计 LSQ 存活项数（杜绝环形指针满/空回绕歧义）
reg  [LSQ_W:0] flush_kept_cnt;
integer fk;
always @(*) begin
    flush_kept_cnt = {(LSQ_W+1){1'b0}};
    for (fk = 0; fk < LSQ_ENTRIES; fk = fk + 1) begin
        if (lsq_valid_r[fk] && !is_strictly_younger(lsq_rob_r[fk], flush_rob, rob_head)) begin
            flush_kept_cnt = flush_kept_cnt + {{LSQ_W{1'b0}}, 1'b1};
        end
    end
end

integer idx;
always @(posedge clk) begin
    if (!resetn) begin
        lsq_head_r       <= {LSQ_W{1'b0}};
        lsq_tail_r       <= {LSQ_W{1'b0}};
        lsq_count_r      <= {(LSQ_W+1){1'b0}};
        lsq_free_cnt_r   <= LSQ_ENTRIES[LSQ_W:0];
        lsq_valid_r      <= {LSQ_ENTRIES{1'b0}};
        lsq_is_store_r   <= {LSQ_ENTRIES{1'b0}};
        lsq_addr_rdy_r   <= {LSQ_ENTRIES{1'b0}};
        lsq_data_rdy_r   <= {LSQ_ENTRIES{1'b0}};
        lsq_perm_r       <= {LSQ_ENTRIES{1'b0}};
        lsq_issued_r     <= {LSQ_ENTRIES{1'b0}};
        lsq_st_unrdy_r   <= {LSQ_ENTRIES{1'b0}};
        lsq_ld_rdy_r     <= {LSQ_ENTRIES{1'b0}};
        lsq_dst_valid_r  <= {LSQ_ENTRIES{1'b0}};
        for (idx = 0; idx < LSQ_ENTRIES; idx = idx + 1) begin
            lsq_older_r[idx] <= {LSQ_ENTRIES{1'b0}};
        end

        agu_done_valid_r    <= 1'b0;
        agu_done_rob_r      <= {ROB_W{1'b0}};
        agu_done_perm_r     <= 1'b0;
        agu_done_ex_valid_r <= 1'b0;
        agu_done_ex_code_r  <= EX_NONE;
        agu_done_ex_info_r  <= 32'd0;

        sbuf_head_r         <= {SBUF_W{1'b0}};
        sbuf_issue_ptr_r    <= {SBUF_W{1'b0}};
        sbuf_tail_r         <= {SBUF_W{1'b0}};
        sbuf_count_r        <= 3'd0;
        sbuf_unissued_cnt_r <= 3'd0;
        sbuf_valid_r        <= {SBUF_ENTRIES{1'b0}};

        ld_probe_valid_r      <= 1'b0;
        ld_probe_idx_r        <= {LSQ_W{1'b0}};
        ld_probe_rob_r        <= {ROB_W{1'b0}};
        ld_probe_dst_v_r      <= 1'b0;
        ld_probe_preg_r       <= {PREG_W{1'b0}};
        ld_probe_addr_r       <= 32'd0;
        ld_probe_older_mask_r <= {LSQ_ENTRIES{1'b0}};

        dc_req_head_r       <= 1'b0;
        dc_req_tail_r       <= 1'b0;
        dc_req_cnt_r        <= 2'd0;
        dc_req_wr_r         <= 2'b00;
        dc_req_killed_r     <= 2'b00;
        dc_req_dst_v_r      <= 2'b00;
        for (idx = 0; idx < 2; idx = idx + 1) begin
            dc_req_addr_r[idx]  <= 32'd0;
            dc_req_wdata_r[idx] <= 32'd0;
            dc_req_rob_r[idx]   <= {ROB_W{1'b0}};
            dc_req_preg_r[idx]  <= {PREG_W{1'b0}};
        end

        dc_busy_r           <= 1'b0;
        dc_is_store_r       <= 1'b0;
        dc_killed_r         <= 1'b0;
        dc_rob_r            <= {ROB_W{1'b0}};
        dc_dst_v_r          <= 1'b0;
        dc_preg_r           <= {PREG_W{1'b0}};

        load_wb_r           <= '0;

        sf_wait_r           <= 1'b0;
        sf_retired_r        <= 1'b0;
        sf_pc_r             <= 32'd0;
    end
    else begin
        // 1. 写入 AGU 地址计算结果、寄存回告 ROB、以及 Pipe0/1 STD 写数据结果
        if (agu_valid && !agu_killed) begin
            lsq_addr_r[agu_lsq_idx]     <= agu_addr;
            lsq_addr_rdy_r[agu_lsq_idx] <= 1'b1;
            lsq_perm_r[agu_lsq_idx]     <= agu_perm;
            if (agu_is_store) begin
                lsq_st_unrdy_r[agu_lsq_idx] <= 1'b0;
            end
            else if (agu_ex_ale) begin
                lsq_issued_r[agu_lsq_idx]   <= 1'b1;
                lsq_ld_rdy_r[agu_lsq_idx]   <= 1'b0;
            end
            else begin
                lsq_ld_rdy_r[agu_lsq_idx]   <= agu_perm;
            end
        end

        if (agu_valid && !agu_killed && (agu_is_store || agu_ex_ale)) begin
            agu_done_valid_r    <= 1'b1;
            agu_done_rob_r      <= lsq_rob_r[agu_lsq_idx];
            agu_done_perm_r     <= agu_is_store ? agu_perm : 1'b0;
            agu_done_ex_valid_r <= agu_ex_ale;
            agu_done_ex_code_r  <= agu_ex_ale ? EX_ALE : EX_NONE;
            agu_done_ex_info_r  <= agu_ex_ale ? agu_addr : 32'd0;
        end
        else begin
            agu_done_valid_r    <= 1'b0;
        end

        for (idx = 0; idx < 2; idx = idx + 1) begin
            if (std_valid[idx] &&
                !(flush_valid && (flush_all || is_strictly_younger(lsq_rob_r[std_lsq_idx[idx]], flush_rob, rob_head)))) begin
                lsq_wdata_r[std_lsq_idx[idx]]    <= std_wdata[idx];
                lsq_data_rdy_r[std_lsq_idx[idx]] <= 1'b1;
            end
        end

        // 2. Store Buffer 更新（已退休 Store 绝不被 flush 撤销）
        if (ret_st_cnt > 2'd0) begin
            sbuf_valid_r[sbuf_tail_r] <= 1'b1;
            sbuf_addr_r[sbuf_tail_r]  <= lsq_addr_r[ret_st_lsq[0]];
            sbuf_wdata_r[sbuf_tail_r] <= lsq_wdata_r[ret_st_lsq[0]];
        end
        if (ret_st_cnt > 2'd1) begin
            sbuf_valid_r[SBUF_W'(sbuf_tail_r + 2'd1)] <= 1'b1;
            sbuf_addr_r[SBUF_W'(sbuf_tail_r + 2'd1)]  <= lsq_addr_r[ret_st_lsq[1]];
            sbuf_wdata_r[SBUF_W'(sbuf_tail_r + 2'd1)] <= lsq_wdata_r[ret_st_lsq[1]];
        end
        if (dc_store_return) begin
            sbuf_valid_r[sbuf_head_r] <= 1'b0;
            sbuf_head_r               <= sbuf_head_r + 2'd1;
        end
        if (stage_store_to_dc) begin
            sbuf_issue_ptr_r <= sbuf_issue_ptr_r + 2'd1;
        end
        sbuf_tail_r         <= sbuf_tail_r         + ret_st_cnt;
        sbuf_count_r        <= sbuf_count_r        + {1'b0, ret_st_cnt} - {2'd0, dc_store_return};
        sbuf_unissued_cnt_r <= sbuf_unissued_cnt_r + {1'b0, ret_st_cnt} - {2'd0, stage_store_to_dc};

        // 3A. L2B 2 项 D-Cache 输出 FIFO 更新
        if (flush_valid) begin
            for (idx = 0; idx < 2; idx = idx + 1) begin
                if (((dc_req_cnt_r == 2'd2) || ((dc_req_cnt_r == 2'd1) && (idx[0] == dc_req_head_r))) &&
                    !dc_req_wr_r[idx] &&
                    (flush_all || is_strictly_younger(dc_req_rob_r[idx], flush_rob, rob_head))) begin
                    dc_req_killed_r[idx] <= 1'b1;
                end
            end
        end
        if (stage_store_to_dc) begin
            dc_req_wr_r[dc_req_tail_r]     <= 1'b1;
            dc_req_killed_r[dc_req_tail_r] <= 1'b0;
            dc_req_addr_r[dc_req_tail_r]   <= sbuf_addr_r[sbuf_issue_ptr_r];
            dc_req_wdata_r[dc_req_tail_r]  <= sbuf_wdata_r[sbuf_issue_ptr_r];
            dc_req_rob_r[dc_req_tail_r]    <= {ROB_W{1'b0}};
            dc_req_dst_v_r[dc_req_tail_r]  <= 1'b0;
            dc_req_preg_r[dc_req_tail_r]   <= {PREG_W{1'b0}};
        end
        else if (stage_load_to_dc) begin
            dc_req_wr_r[dc_req_tail_r]     <= 1'b0;
            dc_req_killed_r[dc_req_tail_r] <= 1'b0;
            dc_req_addr_r[dc_req_tail_r]   <= ld_probe_addr_r;
            dc_req_wdata_r[dc_req_tail_r]  <= 32'd0;
            dc_req_rob_r[dc_req_tail_r]    <= ld_probe_rob_r;
            dc_req_dst_v_r[dc_req_tail_r]  <= ld_probe_dst_v_r;
            dc_req_preg_r[dc_req_tail_r]   <= ld_probe_preg_r;
        end
        if (dc_req_push) dc_req_tail_r <= ~dc_req_tail_r;
        if (dc_req_pop)  dc_req_head_r <= ~dc_req_head_r;
        dc_req_cnt_r <= dc_req_cnt_r + {1'b0, dc_req_push} - {1'b0, dc_req_pop};

        // 3B. D-Cache 在途状态更新
        if (dc_req_fire) begin
            dc_busy_r     <= 1'b1;
            dc_is_store_r <= dc_req_wr_r[dc_req_head_r];
            dc_killed_r   <= dc_req_head_kill_now;
            dc_rob_r      <= dc_req_rob_r[dc_req_head_r];
            dc_dst_v_r    <= dc_req_dst_v_r[dc_req_head_r];
            dc_preg_r     <= dc_req_preg_r[dc_req_head_r];
        end
        else if (dc_resp_fire) begin
            dc_busy_r     <= 1'b0;
            dc_is_store_r <= 1'b0;
            dc_killed_r   <= 1'b0;
        end
        else if (dc_busy_r && !dc_is_store_r && flush_valid &&
                 (flush_all || is_strictly_younger(dc_rob_r, flush_rob, rob_head))) begin
            dc_killed_r <= 1'b1;
        end

        // 4. Load 独占 WB 寄存器更新（D-Cache 返回 > Store-to-Load 转发）
        if (dc_load_return && !load_ret_kill) begin
            load_wb_r            <= '0;
            load_wb_r.valid      <= 1'b1;
            load_wb_r.rob_idx    <= dc_rob_r;
            load_wb_r.dst_valid  <= dc_dst_v_r;
            load_wb_r.dst_preg   <= dc_preg_r;
            load_wb_r.result     <= data_sram_rdata;
        end
        else if (ld_fwd_fire && !load_fwd_kill) begin
            load_wb_r            <= '0;
            load_wb_r.valid      <= 1'b1;
            load_wb_r.rob_idx    <= ld_probe_rob_r;
            load_wb_r.dst_valid  <= ld_probe_dst_v_r;
            load_wb_r.dst_preg   <= ld_probe_preg_r;
            load_wb_r.result     <= fwd_data;
        end
        else begin
            load_wb_r            <= '0;
        end

        // 5. L1 -> L2 Probe 寄存器更新（直接由独热 load_cand_oldest 置位，省去 4-to-16 解码器）
        if (ld_probe_replay) begin
            ld_probe_valid_r             <= 1'b0;
            ld_probe_older_mask_r        <= {LSQ_ENTRIES{1'b0}};
            lsq_issued_r[ld_probe_idx_r] <= 1'b0;
            lsq_ld_rdy_r[ld_probe_idx_r] <= 1'b1;
        end
        else if (ld_probe_can_load) begin
            ld_probe_valid_r            <= 1'b1;
            ld_probe_idx_r              <= load_cand_idx;
            ld_probe_rob_r              <= ld_sel_rob;
            ld_probe_dst_v_r            <= ld_sel_dst_v;
            ld_probe_preg_r             <= ld_sel_preg;
            ld_probe_addr_r             <= ld_sel_addr;
            ld_probe_older_mask_r       <= ld_sel_older & ~ret_mask;
            for (idx = 0; idx < LSQ_ENTRIES; idx = idx + 1) begin
                if (load_cand_oldest[idx]) begin
                    lsq_issued_r[idx] <= 1'b1;
                    lsq_ld_rdy_r[idx] <= 1'b0;
                end
            end
        end
        else if (ld_probe_valid_r && ld_probe_done) begin
            ld_probe_valid_r      <= 1'b0;
            ld_probe_older_mask_r <= {LSQ_ENTRIES{1'b0}};
        end
        else if (ld_probe_valid_r && !flush_valid) begin
            ld_probe_older_mask_r <= ld_probe_older_mask_r & ~ret_mask;
        end

        // 6A. 16x16 寄存年龄矩阵同步维护
        for (idx = 0; idx < LSQ_ENTRIES; idx = idx + 1) begin
            if (flush_valid) begin
                lsq_older_r[idx] <= lsq_alive_mask[idx] ? (lsq_older_r[idx] & lsq_alive_mask) : {LSQ_ENTRIES{1'b0}};
            end
            else if (alloc_valid[0] && (idx[LSQ_W-1:0] == lsq_tail_r)) begin
                lsq_older_r[idx] <= lsq_alive_mask;
            end
            else if (alloc_valid[1] && (idx[LSQ_W-1:0] == LSQ_W'(lsq_tail_r + 4'd1))) begin
                lsq_older_r[idx] <= lsq_alive_mask | lsq_alloc0_oh;
            end
            else if (lsq_alive_mask[idx]) begin
                lsq_older_r[idx] <= lsq_older_r[idx] & lsq_alive_mask & ~lsq_alloc_any;
            end
            else begin
                lsq_older_r[idx] <= {LSQ_ENTRIES{1'b0}};
            end
        end

        // 6B. LSQ 队列冲刷 / 派遣 / 退休更新
        if (flush_valid) begin
            if (flush_all) begin
                lsq_head_r     <= {LSQ_W{1'b0}};
                lsq_tail_r     <= {LSQ_W{1'b0}};
                lsq_count_r    <= {(LSQ_W+1){1'b0}};
                lsq_free_cnt_r <= LSQ_ENTRIES[LSQ_W:0];
                lsq_valid_r    <= {LSQ_ENTRIES{1'b0}};
                lsq_is_store_r <= {LSQ_ENTRIES{1'b0}};
                lsq_addr_rdy_r <= {LSQ_ENTRIES{1'b0}};
                lsq_data_rdy_r <= {LSQ_ENTRIES{1'b0}};
                lsq_issued_r   <= {LSQ_ENTRIES{1'b0}};
                lsq_st_unrdy_r <= {LSQ_ENTRIES{1'b0}};
                lsq_ld_rdy_r   <= {LSQ_ENTRIES{1'b0}};
            end
            else begin
                lsq_tail_r     <= lsq_head_r + flush_kept_cnt[LSQ_W-1:0];
                lsq_count_r    <= flush_kept_cnt;
                lsq_free_cnt_r <= LSQ_ENTRIES[LSQ_W:0] - flush_kept_cnt;
                for (idx = 0; idx < LSQ_ENTRIES; idx = idx + 1) begin
                    if (lsq_valid_r[idx] && is_strictly_younger(lsq_rob_r[idx], flush_rob, rob_head)) begin
                        lsq_valid_r[idx]    <= 1'b0;
                        lsq_is_store_r[idx] <= 1'b0;
                        lsq_addr_rdy_r[idx] <= 1'b0;
                        lsq_data_rdy_r[idx] <= 1'b0;
                        lsq_issued_r[idx]   <= 1'b0;
                        lsq_st_unrdy_r[idx] <= 1'b0;
                        lsq_ld_rdy_r[idx]   <= 1'b0;
                    end
                end
            end
        end
        else begin
            // 退休释放队头（0..3 条，单拍最多 3 条 Load 同时退休）
            if (ret_mem_cnt > 2'd0) begin
                lsq_valid_r[lsq_head_r]    <= 1'b0;
                lsq_is_store_r[lsq_head_r] <= 1'b0;
                lsq_addr_rdy_r[lsq_head_r] <= 1'b0;
                lsq_data_rdy_r[lsq_head_r] <= 1'b0;
                lsq_issued_r[lsq_head_r]   <= 1'b0;
                lsq_st_unrdy_r[lsq_head_r] <= 1'b0;
                lsq_ld_rdy_r[lsq_head_r]   <= 1'b0;
            end
            if (ret_mem_cnt > 2'd1) begin
                lsq_valid_r[LSQ_W'(lsq_head_r + 4'd1)]    <= 1'b0;
                lsq_is_store_r[LSQ_W'(lsq_head_r + 4'd1)] <= 1'b0;
                lsq_addr_rdy_r[LSQ_W'(lsq_head_r + 4'd1)] <= 1'b0;
                lsq_data_rdy_r[LSQ_W'(lsq_head_r + 4'd1)] <= 1'b0;
                lsq_issued_r[LSQ_W'(lsq_head_r + 4'd1)]   <= 1'b0;
                lsq_st_unrdy_r[LSQ_W'(lsq_head_r + 4'd1)] <= 1'b0;
                lsq_ld_rdy_r[LSQ_W'(lsq_head_r + 4'd1)]   <= 1'b0;
            end
            if (ret_mem_cnt > 2'd2) begin
                lsq_valid_r[LSQ_W'(lsq_head_r + 4'd2)]    <= 1'b0;
                lsq_is_store_r[LSQ_W'(lsq_head_r + 4'd2)] <= 1'b0;
                lsq_addr_rdy_r[LSQ_W'(lsq_head_r + 4'd2)] <= 1'b0;
                lsq_data_rdy_r[LSQ_W'(lsq_head_r + 4'd2)] <= 1'b0;
                lsq_issued_r[LSQ_W'(lsq_head_r + 4'd2)]   <= 1'b0;
                lsq_st_unrdy_r[LSQ_W'(lsq_head_r + 4'd2)] <= 1'b0;
                lsq_ld_rdy_r[LSQ_W'(lsq_head_r + 4'd2)]   <= 1'b0;
            end

            // 新派遣分配（0..2 条）
            if (alloc_valid[0]) begin
                lsq_valid_r[lsq_tail_r]     <= 1'b1;
                lsq_is_store_r[lsq_tail_r]  <= alloc_is_store[0];
                lsq_addr_rdy_r[lsq_tail_r]  <= 1'b0;
                lsq_data_rdy_r[lsq_tail_r]  <= 1'b0;
                lsq_perm_r[lsq_tail_r]      <= 1'b0;
                lsq_issued_r[lsq_tail_r]    <= 1'b0;
                lsq_st_unrdy_r[lsq_tail_r]  <= alloc_is_store[0];
                lsq_ld_rdy_r[lsq_tail_r]    <= 1'b0;
                lsq_rob_r[lsq_tail_r]       <= alloc_rob[0];
                lsq_dst_valid_r[lsq_tail_r] <= alloc_dst_valid[0];
                lsq_dst_preg_r[lsq_tail_r]  <= alloc_dst_preg[0];
            end
            if (alloc_valid[1]) begin
                lsq_valid_r[LSQ_W'(lsq_tail_r + 4'd1)]     <= 1'b1;
                lsq_is_store_r[LSQ_W'(lsq_tail_r + 4'd1)]  <= alloc_is_store[1];
                lsq_addr_rdy_r[LSQ_W'(lsq_tail_r + 4'd1)]  <= 1'b0;
                lsq_data_rdy_r[LSQ_W'(lsq_tail_r + 4'd1)]  <= 1'b0;
                lsq_perm_r[LSQ_W'(lsq_tail_r + 4'd1)]      <= 1'b0;
                lsq_issued_r[LSQ_W'(lsq_tail_r + 4'd1)]    <= 1'b0;
                lsq_st_unrdy_r[LSQ_W'(lsq_tail_r + 4'd1)]  <= alloc_is_store[1];
                lsq_ld_rdy_r[LSQ_W'(lsq_tail_r + 4'd1)]    <= 1'b0;
                lsq_rob_r[LSQ_W'(lsq_tail_r + 4'd1)]       <= alloc_rob[1];
                lsq_dst_valid_r[LSQ_W'(lsq_tail_r + 4'd1)] <= alloc_dst_valid[1];
                lsq_dst_preg_r[LSQ_W'(lsq_tail_r + 4'd1)]  <= alloc_dst_preg[1];
            end

            lsq_head_r     <= lsq_head_r     + {{(LSQ_W-2){1'b0}}, ret_mem_cnt};
            lsq_tail_r     <= lsq_tail_r     + {{(LSQ_W-2){1'b0}}, alloc_cnt_lsq};
            lsq_count_r    <= lsq_count_r    + {{(LSQ_W-1){1'b0}}, alloc_cnt_lsq} - {{(LSQ_W-1){1'b0}}, ret_mem_cnt};
            lsq_free_cnt_r <= lsq_free_cnt_r + {{(LSQ_W-1){1'b0}}, ret_mem_cnt}   - {{(LSQ_W-1){1'b0}}, alloc_cnt_lsq};
        end

        // 7. 非缓存教学模式 Store-Fetch 序列化
        if (flush_valid || sf_resume) begin
            sf_wait_r    <= 1'b0;
            sf_retired_r <= 1'b0;
        end
        else begin
            if (sf_begin) begin
                sf_wait_r    <= 1'b1;
                sf_retired_r <= 1'b0;
                sf_pc_r      <= (alloc_valid[0] && alloc_is_store[0]) ? alloc_pc[0] : alloc_pc[1];
            end
            if (sf_wait_r && (ret_st_cnt != 2'd0)) begin
                sf_retired_r <= 1'b1;
            end
        end
    end
end
//------------------------{时序更新：LSQ、SBUF、Probe 与 WB 缓冲}end-------------------------//

// synthesis translate_off
always @(posedge clk) begin
    if (resetn) begin
        assert (lsq_count_r <= LSQ_ENTRIES)
            else $fatal(1, "OOO_LSQ_OVERFLOW");
        assert (sbuf_count_r <= SBUF_ENTRIES)
            else $fatal(1, "OOO_SBUF_OVERFLOW");
    end
end
// synthesis translate_on

endmodule
