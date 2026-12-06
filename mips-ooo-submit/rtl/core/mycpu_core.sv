`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：mycpu_core
// 说明  ：高主频三发射乱序 MIPS 核心顶层互联（对外端口与原 core_top 100% 兼容）
//         架构流水线（每级组合深度 <= 7~8 级 LUT，面向 Artix-7 120MHz 实际布线闭合）：
//           F1 (取指请求 + 4-Bank BPU) -> F2 (I-Cache 响应) -> F3 (冷 J 快跳/入 Fetch Buffer)
//           -> D1 (3 路 MIPS 译码) -> RN (3 路 RAT + 环形 FreeList + 1 拍检查点 + 派遣)
//           -> IS (3 条 8 项年龄矩阵 IQ 并行选发 + 1 拍投机唤醒)
//           -> RF (4W6R LVT-LUTRAM 物理寄存器堆读 + WB->RF 旁路 + EX->EX 旁路标记)
//           -> EX (Pipe0:ALU0+BR / Pipe1:ALU1 / Pipe2:ALU2+AGU，1 拍背靠背 ALU 延迟)
//           -> WB (4 路写回 PRF & ROB) -> CMT (3 路顺序退休 + 精确异常 + Store Buffer)
//         所有旧 LoongArch 缝合残留（TLB/CSR/旧顺序 4 级流水/除法器/旧 ARF）已彻底剥离。
// ============================================================================
module mycpu_core #(
    parameter integer TLBNUM = 16,
    parameter integer ISSUE  = 2
)(
    input  wire                clk,
    input  wire                resetn,

    // ----------------{指令 SRAM-like 接口（对接 u_Icache）}----------------
    output wire                inst_sram_req,
    output wire                inst_sram_wr,
    output wire [ 3:0]         inst_sram_wstrb,
    output wire [ 1:0]         inst_sram_size,
    output wire [31:0]         inst_sram_addr,
    output wire [31:0]         inst_sram_wdata,
    input  wire [127:0]        inst_sram_rdata,
    input  wire                inst_sram_addr_ok,
    input  wire                inst_sram_data_ok,
    output wire                inst_uncache_valid,
    output wire                inst_uncache_wr,

    // ----------------{数据 SRAM-like 接口（对接 u_Dcache）}----------------
    output wire                data_sram_req,
    output wire                data_sram_wr,
    output wire [ 3:0]         data_sram_wstrb,
    output wire [ 1:0]         data_sram_size,
    output wire [31:0]         data_sram_addr,
    output wire [31:0]         data_sram_wdata,
    input  wire                data_sram_addr_ok,
    input  wire                data_sram_data_ok,
    input  wire [31:0]         data_sram_rdata,
    output wire                data_uncache_valid,
    output wire                data_uncache_wr,

    // ----------------{Cache 维护接口（当前教学 MIPS 恒为 0）}----------------
    output wire                cacop_valid,
    output wire [ 4:0]         cache_code,
    input  wire                cacop_done,

    // ----------------{调试与退休追踪接口（兼容单槽/双槽公共口）}----------------
    output wire [31:0]         debug_wb_pc,
    output wire [ 3:0]         debug_wb_rf_we,
    output wire [ 4:0]         debug_wb_rf_wnum,
    output wire [31:0]         debug_wb_rf_wdata,
    output wire [ISSUE-1:0]    debug_commit_valid,
    output wire [ISSUE-1:0]    debug_commit_exception,
    output wire [ 5:0]         debug_commit_ecode,
    output wire [ 8:0]         debug_commit_esubcode,
    output wire [ISSUE*32-1:0] debug_commit_pc,
    output wire [ISSUE*4-1:0]  debug_commit_rf_wen,
    output wire [ISSUE*5-1:0]  debug_commit_rf_wnum,
    output wire [ISSUE*32-1:0] debug_commit_rf_wdata,

    // ----------------{硬件中断输入（保留接口）}----------------
    input  wire [ 7:0]         hw_int_in
);

//------------------------{编译配置参数}begin-------------------------//
// 缓存模式开关：SoC 原生缓存档为 1（4 词行取指 + 乱序转发），Harvard 非缓存档为 0
localparam bit SCHOOL_RAM_PROFILE =
`ifdef SCHOOL_CACHED_RAM
    1'b1;
`elsif MIPS_TEACHING
    `ifdef SCHOOL_OOO
        1'b0;
    `else
        1'b1;
    `endif
`else
    1'b1;
`endif

// 退休宽度档位：性能档 3 路退休，兼容调试档 2 路退休
localparam integer CORE_RETIRE_WIDTH =
`ifdef SCHOOL_PERF3
    3;
`elsif SCHOOL_WIDE
    2;
`else
    3;
`endif

assign cacop_valid = 1'b0;
assign cache_code  = 5'd0;
//------------------------{编译配置参数}end-------------------------//

//------------------------{模块间互联线网（按对接模块分组）}begin-------------------------//
// ----------------{BPU <-> Frontend}----------------
wire                 bpu_req_valid;
wire [31:0]          bpu_req_pc;
wire                 bpu_single_word;
wire                 bpu_pred_taken;
wire [1:0]           bpu_pred_slot;
wire [31:0]          bpu_pred_target;
wire [GHR_W-1:0]     bpu_pred_ghr_snap;
wire                 f3_btb_upd_valid;
wire [31:0]          f3_btb_upd_pc;
wire [31:0]          f3_btb_upd_target;

// ----------------{Frontend <-> Decode}----------------
fetch_entry_t        fb_to_dec         [0:DECODE_W-1];
wire [1:0]           dec_fb_consume_cnt;

// ----------------{Decode <-> Rename}----------------
decode_uop_t         dec_to_rn         [0:DECODE_W-1];
wire [1:0]           rn_dec_consume_cnt;

// ----------------{Rename <-> ROB}----------------
wire [1:0]           rob_alloc_cnt;
wire [31:0]          rob_alloc_pc        [0:DECODE_W-1];
wire [2:0]           rob_alloc_dst_valid;
wire [4:0]           rob_alloc_dst_arch  [0:DECODE_W-1];
wire [PREG_W-1:0]    rob_alloc_pnew      [0:DECODE_W-1];
wire [PREG_W-1:0]    rob_alloc_pold      [0:DECODE_W-1];
wire [2:0]           rob_alloc_is_store;
wire [2:0]           rob_alloc_is_mem;
wire [LSQ_W-1:0]     rob_alloc_lsq_idx   [0:DECODE_W-1];
wire [2:0]           rob_alloc_cp_valid;
wire [CP_W-1:0]      rob_alloc_cp_idx    [0:DECODE_W-1];
wire [2:0]           rob_alloc_ex_valid;
wire [7:0]           rob_alloc_ex_code   [0:DECODE_W-1];
wire [31:0]          rob_alloc_ex_info   [0:DECODE_W-1];
wire [ROB_W:0]       rob_free_cnt;
wire [ROB_W-1:0]     rob_head;
wire [ROB_W-1:0]     rob_tail;

// ----------------{Rename <-> 3 条分布式发射队列 (IQ0/IQ1/IQ2)}----------------
wire [1:0]           iq0_alloc_valid, iq1_alloc_valid, iq2_alloc_valid;
iq_uop_t             iq0_alloc_uop [0:1], iq1_alloc_uop [0:1], iq2_alloc_uop [0:1];
wire [1:0]           iq0_alloc_s0_rdy, iq0_alloc_s1_rdy;
wire [1:0]           iq1_alloc_s0_rdy, iq1_alloc_s1_rdy;
wire [1:0]           iq2_alloc_s0_rdy, iq2_alloc_s1_rdy;
wire [3:0]           iq0_free_cnt, iq1_free_cnt, iq2_free_cnt;

// ----------------{Rename <-> LSQ}----------------
wire [1:0]           lsq_alloc_valid;
wire [1:0]           lsq_alloc_is_store;
wire [ROB_W-1:0]     lsq_alloc_rob       [0:1];
wire [1:0]           lsq_alloc_dst_valid;
wire [PREG_W-1:0]    lsq_alloc_dst_preg  [0:1];
wire [31:0]          lsq_alloc_pc        [0:1];
wire [LSQ_W:0]       lsq_free_cnt;
wire [LSQ_W-1:0]     lsq_tail;

// ----------------{IS 选发与 4 路唤醒广播}----------------
wire [2:0]           is_valid;
iq_uop_t             is_uop              [0:2];
wire [3:0]           wk_valid;
wire [PREG_W-1:0]    wk_preg             [0:3];

// ----------------{PRF 4 写 6 读接口}----------------
wire [3:0]           prf_wr_en;
wire [PREG_W-1:0]    prf_wr_addr         [0:3];
wire [31:0]          prf_wr_data         [0:3];
wire [PREG_W-1:0]    prf_rd_addr         [0:5];
wire [31:0]          prf_rd_data         [0:5];

// ----------------{EX -> LSQ / ROB / BPU 接口}----------------
br_resolve_t         ex_br_res;
wire                 agu_valid;
wire                 agu_is_store;
wire [LSQ_W-1:0]     agu_lsq_idx;
wire [31:0]          agu_addr;
wire [1:0]           std_valid;
wire [LSQ_W-1:0]     std_lsq_idx         [0:1];
wire [ROB_W-1:0]     std_rob_idx         [0:1];
wire [31:0]          std_wdata           [0:1];
wire                 agu_done_valid;
wire [ROB_W-1:0]     agu_done_rob;
wire                 agu_done_perm;
wire                 agu_done_ex_valid;
wire [7:0]           agu_done_ex_code;
wire [31:0]          agu_done_ex_info;
wb_pkt_t             lsq_load_wb_pkt;
wire                 lsq_load_wk_valid;
wire [PREG_W-1:0]    lsq_load_wk_preg;
wire [2:0]           sbuf_free_cnt;
wire                 store_fetch_hold;
wire                 store_fetch_resume;
wire [31:0]          store_fetch_resume_pc;

// ----------------{ROB 统一冲刷、停机与 3 路退休接口}----------------
wire                 flush_valid;
wire                 flush_all;
wire [ROB_W-1:0]     flush_rob;
wire [CP_W-1:0]      flush_cp_idx;
wire [31:0]          flush_pc;
wire                 core_halted;
retire_pkt_t         ooo_retire          [0:RETIRE_W-1];
wire                 head_ex_fire;
wire [31:0]          head_ex_pc;
wire [7:0]           head_ex_code;
wire [31:0]          head_ex_info;
//------------------------{模块间互联线网（按对接模块分组）}end-------------------------//

//------------------------{前端例化：u_bpu + u_frontend + u_decode}begin-------------------------//
ooo_bpu u_bpu (
    .clk              (clk               ),
    .resetn           (resetn            ),
    // F1 并行查询
    .req_valid        (bpu_req_valid     ),
    .req_pc           (bpu_req_pc        ),
    .single_word_mode (bpu_single_word   ),
    .pred_taken       (bpu_pred_taken    ),
    .pred_slot        (bpu_pred_slot     ),
    .pred_target      (bpu_pred_target   ),
    .pred_ghr_snap    (bpu_pred_ghr_snap ),
    // F3 冷 J 快速补填
    .f3_btb_upd_valid (f3_btb_upd_valid  ),
    .f3_btb_upd_pc    (f3_btb_upd_pc     ),
    .f3_btb_upd_target(f3_btb_upd_target ),
    // 后端 WB/BR 级分支解析训练与 GHR 恢复（由寄存后的 br_res_r 驱动，切断 EX->BPU 长路径）
    .br_upd_valid     (ex_br_res.valid && !head_ex_fire &&
                       (!flush_valid || (!flush_all && !is_strictly_younger(ex_br_res.rob_idx, flush_rob, rob_head)))),
    .br_upd_mispred   (ex_br_res.mispred ),
    .br_upd_is_cond   (ex_br_res.is_cond ),
    .br_upd_pc        (ex_br_res.br_pc   ),
    .br_upd_taken     (ex_br_res.actual_taken),
    .br_upd_target    (ex_br_res.actual_target),
    .br_upd_ghr_snap  (ex_br_res.ghr_snap)
);

wire        fe_flush_valid = flush_valid || store_fetch_resume;
wire [31:0] fe_flush_pc    = flush_valid ? flush_pc : store_fetch_resume_pc;

ooo_frontend #(
    .SCHOOL_RAM_PROFILE (SCHOOL_RAM_PROFILE)
) u_frontend (
    .clk                (clk                ),
    .resetn             (resetn             ),
    // inst sram interface
    .inst_sram_req      (inst_sram_req      ),
    .inst_sram_wr       (inst_sram_wr       ),
    .inst_sram_wstrb    (inst_sram_wstrb    ),
    .inst_sram_size     (inst_sram_size     ),
    .inst_sram_addr     (inst_sram_addr     ),
    .inst_sram_wdata    (inst_sram_wdata    ),
    .inst_sram_addr_ok  (inst_sram_addr_ok  ),
    .inst_sram_data_ok  (inst_sram_data_ok  ),
    .inst_sram_rdata    (inst_sram_rdata    ),
    .inst_uncache_valid (inst_uncache_valid ),
    .inst_uncache_wr    (inst_uncache_wr    ),
    // BPU interface
    .bpu_req_valid      (bpu_req_valid      ),
    .bpu_req_pc         (bpu_req_pc         ),
    .bpu_single_word    (bpu_single_word    ),
    .bpu_pred_taken     (bpu_pred_taken     ),
    .bpu_pred_slot      (bpu_pred_slot      ),
    .bpu_pred_target    (bpu_pred_target    ),
    .bpu_pred_ghr_snap  (bpu_pred_ghr_snap  ),
    .f3_btb_upd_valid   (f3_btb_upd_valid   ),
    .f3_btb_upd_pc      (f3_btb_upd_pc      ),
    .f3_btb_upd_target  (f3_btb_upd_target  ),
    // backend flush / halt
    .be_flush_valid     (fe_flush_valid     ),
    .be_flush_pc        (fe_flush_pc        ),
    .core_halted        (core_halted        ),
    .store_fetch_hold   (store_fetch_hold   ),
    // Fetch Buffer -> Decode
    .dec_fetch          (fb_to_dec          ),
    .dec_consume_cnt    (dec_fb_consume_cnt )
);

mips_decode u_decode (
    .clk                (clk                ),
    .resetn             (resetn             ),
    // Frontend Fetch Buffer
    .fb_in              (fb_to_dec          ),
    .fb_consume_cnt     (dec_fb_consume_cnt ),
    // flush & Rename backpressure
    .flush_valid        (fe_flush_valid     ),
    .rn_consume_cnt     (rn_dec_consume_cnt ),
    // Decode -> Rename
    .dec_out            (dec_to_rn          )
);
//------------------------{前端例化：u_bpu + u_frontend + u_decode}end-------------------------//

//------------------------{重命名、ROB 与 3 条发射队列例化}begin-------------------------//
// 4 路唤醒广播：3 条 IQ 直出独热 ALU 唤醒（省 2 级 LUT）+ LSQ Load 寄存唤醒
assign wk_valid[3] = lsq_load_wk_valid;
assign wk_preg[3]  = lsq_load_wk_preg;

ooo_rename #(
    .SCHOOL_RAM_PROFILE (SCHOOL_RAM_PROFILE)
) u_rename (
    .clk                 (clk                ),
    .resetn              (resetn             ),
    // Decode -> Rename
    .dec_in              (dec_to_rn          ),
    .rn_consume_cnt      (rn_dec_consume_cnt ),
    // 下游余量与指针
    .rob_free_cnt        (rob_free_cnt       ),
    .rob_tail            (rob_tail           ),
    .rob_head            (rob_head           ),
    .iq0_free_cnt        (iq0_free_cnt       ),
    .iq1_free_cnt        (iq1_free_cnt       ),
    .iq2_free_cnt        (iq2_free_cnt       ),
    .lsq_free_cnt        (lsq_free_cnt       ),
    .lsq_tail            (lsq_tail           ),
    .core_halted         (core_halted        ),
    .store_fetch_hold    (store_fetch_hold   ),
    // 唤醒广播
    .wk_valid            (wk_valid           ),
    .wk_preg             (wk_preg            ),
    // ROB 退休与冲刷恢复
    .retire_in           (ooo_retire         ),
    .flush_valid         (flush_valid        ),
    .flush_all           (flush_all          ),
    .flush_rob           (flush_rob          ),
    .flush_cp_idx        (flush_cp_idx       ),
    .flush_lsq_tail      (                   ),
    // 去往 ROB
    .rob_alloc_cnt       (rob_alloc_cnt      ),
    .rob_alloc_pc        (rob_alloc_pc       ),
    .rob_alloc_dst_valid (rob_alloc_dst_valid),
    .rob_alloc_dst_arch  (rob_alloc_dst_arch ),
    .rob_alloc_pnew      (rob_alloc_pnew     ),
    .rob_alloc_pold      (rob_alloc_pold     ),
    .rob_alloc_is_store  (rob_alloc_is_store ),
    .rob_alloc_is_mem    (rob_alloc_is_mem   ),
    .rob_alloc_lsq_idx   (rob_alloc_lsq_idx  ),
    .rob_alloc_cp_valid  (rob_alloc_cp_valid ),
    .rob_alloc_cp_idx    (rob_alloc_cp_idx   ),
    .rob_alloc_ex_valid  (rob_alloc_ex_valid ),
    .rob_alloc_ex_code   (rob_alloc_ex_code  ),
    .rob_alloc_ex_info   (rob_alloc_ex_info  ),
    // 去往 3 条分布式发射队列
    .iq0_alloc_valid     (iq0_alloc_valid    ),
    .iq0_alloc_uop       (iq0_alloc_uop      ),
    .iq0_alloc_src0_rdy  (iq0_alloc_s0_rdy   ),
    .iq0_alloc_src1_rdy  (iq0_alloc_s1_rdy   ),
    .iq1_alloc_valid     (iq1_alloc_valid    ),
    .iq1_alloc_uop       (iq1_alloc_uop      ),
    .iq1_alloc_src0_rdy  (iq1_alloc_s0_rdy   ),
    .iq1_alloc_src1_rdy  (iq1_alloc_s1_rdy   ),
    .iq2_alloc_valid     (iq2_alloc_valid    ),
    .iq2_alloc_uop       (iq2_alloc_uop      ),
    .iq2_alloc_src0_rdy  (iq2_alloc_s0_rdy   ),
    .iq2_alloc_src1_rdy  (iq2_alloc_s1_rdy   ),
    // 去往 LSQ
    .lsq_alloc_valid     (lsq_alloc_valid    ),
    .lsq_alloc_is_store  (lsq_alloc_is_store ),
    .lsq_alloc_rob       (lsq_alloc_rob      ),
    .lsq_alloc_dst_valid (lsq_alloc_dst_valid),
    .lsq_alloc_dst_preg  (lsq_alloc_dst_preg ),
    .lsq_alloc_pc        (lsq_alloc_pc       )
);

// IQ0：ALU0 + Branch
ooo_iq u_iq0 (
    .clk             (clk             ),
    .resetn          (resetn          ),
    .alloc_valid     (iq0_alloc_valid ),
    .alloc_uop       (iq0_alloc_uop   ),
    .alloc_src0_rdy  (iq0_alloc_s0_rdy),
    .alloc_src1_rdy  (iq0_alloc_s1_rdy),
    .iq_free_cnt     (iq0_free_cnt    ),
    .wk_valid        (wk_valid        ),
    .wk_preg         (wk_preg         ),
    .flush_valid     (flush_valid     ),
    .flush_all       (flush_all       ),
    .flush_rob       (flush_rob       ),
    .rob_head        (rob_head        ),
    .issue_block_alu (1'b0            ),
    .issue_ready     (1'b1            ),
    .issue_valid     (is_valid[0]     ),
    .issue_uop       (is_uop[0]       ),
    .issue_wk_valid  (wk_valid[0]     ),
    .issue_wk_preg   (wk_preg[0]      )
);

// IQ1：ALU1
ooo_iq u_iq1 (
    .clk             (clk             ),
    .resetn          (resetn          ),
    .alloc_valid     (iq1_alloc_valid ),
    .alloc_uop       (iq1_alloc_uop   ),
    .alloc_src0_rdy  (iq1_alloc_s0_rdy),
    .alloc_src1_rdy  (iq1_alloc_s1_rdy),
    .iq_free_cnt     (iq1_free_cnt    ),
    .wk_valid        (wk_valid        ),
    .wk_preg         (wk_preg         ),
    .flush_valid     (flush_valid     ),
    .flush_all       (flush_all       ),
    .flush_rob       (flush_rob       ),
    .rob_head        (rob_head        ),
    .issue_block_alu (1'b0            ),
    .issue_ready     (1'b1            ),
    .issue_valid     (is_valid[1]     ),
    .issue_uop       (is_uop[1]       ),
    .issue_wk_valid  (wk_valid[1]     ),
    .issue_wk_preg   (wk_preg[1]      )
);

// IQ2：ALU2 + AGU (Load/Store)
ooo_iq u_iq2 (
    .clk             (clk             ),
    .resetn          (resetn          ),
    .alloc_valid     (iq2_alloc_valid ),
    .alloc_uop       (iq2_alloc_uop   ),
    .alloc_src0_rdy  (iq2_alloc_s0_rdy),
    .alloc_src1_rdy  (iq2_alloc_s1_rdy),
    .iq_free_cnt     (iq2_free_cnt    ),
    .wk_valid        (wk_valid        ),
    .wk_preg         (wk_preg         ),
    .flush_valid     (flush_valid     ),
    .flush_all       (flush_all       ),
    .flush_rob       (flush_rob       ),
    .rob_head        (rob_head        ),
    .issue_block_alu (1'b0            ),
    .issue_ready     (1'b1            ),
    .issue_valid     (is_valid[2]     ),
    .issue_uop       (is_uop[2]       ),
    .issue_wk_valid  (wk_valid[2]     ),
    .issue_wk_preg   (wk_preg[2]      )
);
//------------------------{重命名、ROB 与 3 条发射队列例化}end-------------------------//

//------------------------{RF -> EX -> WB 三路执行流水线与 1 拍旁路网络}begin-------------------------//
// IS -> RF 级流水线寄存器
reg      [2:0]   rf_valid_r;
iq_uop_t         rf_uop_r      [0:2];

// RF -> EX 级流水线寄存器（含预解码好的 EX->EX 旁路选择位，EX 级仅需 1 级 4:1 LUT6）
reg      [2:0]   ex_valid_r;
iq_uop_t         ex_uop_r      [0:2];
reg      [31:0]  ex_src0_r     [0:2];
reg      [31:0]  ex_src1_r     [0:2];
reg      [2:0]   ex_fwd0_en_r;
reg      [1:0]   ex_fwd0_sel_r [0:2];
reg      [2:0]   ex_fwd1_en_r;
reg      [1:0]   ex_fwd1_sel_r [0:2];

// EX -> WB 级写回寄存器（Pipe0/1/2 ALU 写回；Port3 由 LSQ 独占）
wb_pkt_t         wb_pkt_r      [0:2];
wb_pkt_t         wb_all        [0:3];

assign wb_all[0] = wb_pkt_r[0];
assign wb_all[1] = wb_pkt_r[1];
assign wb_all[2] = wb_pkt_r[2];
assign wb_all[3] = lsq_load_wb_pkt;

// 连接 PRF 4 路写口与 6 路读口
genvar p;
generate
    for (p = 0; p < 4; p = p + 1) begin : gen_prf_wr_conn
        assign prf_wr_en[p]   = wb_all[p].valid && wb_all[p].dst_valid && !wb_all[p].ex_valid;
        assign prf_wr_addr[p] = wb_all[p].dst_preg;
        assign prf_wr_data[p] = wb_all[p].result;
    end
    for (p = 0; p < 3; p = p + 1) begin : gen_prf_rd_conn
        assign prf_rd_addr[2*p]     = rf_uop_r[p].src0_preg;
        assign prf_rd_addr[2*p + 1] = rf_uop_r[p].src1_preg;
    end
endgenerate

ooo_prf u_prf (
    .clk     (clk        ),
    .resetn  (resetn     ),
    .wr_en   (prf_wr_en  ),
    .wr_addr (prf_wr_addr),
    .wr_data (prf_wr_data),
    .rd_addr (prf_rd_addr),
    .rd_data (prf_rd_data)
);

// RF 级：检查本拍正在 EX 级执行的 3 路 ALU 目的标签，提前生成下一拍 EX->EX 旁路控制
wire [2:0]        ex_alu_prod_v;
wire [PREG_W-1:0] ex_alu_prod_p [0:2];
wire [2:0]        rf_fwd0_en, rf_fwd1_en;
wire [1:0]        rf_fwd0_sel [0:2];
wire [1:0]        rf_fwd1_sel [0:2];

generate
    for (p = 0; p < 3; p = p + 1) begin : gen_ex_prod
        assign ex_alu_prod_v[p] = ex_valid_r[p] && (ex_uop_r[p].fu_type == FU_ALU) &&
                                  ex_uop_r[p].dst_valid && (ex_uop_r[p].dst_preg != 6'd0);
        assign ex_alu_prod_p[p] = ex_uop_r[p].dst_preg;
    end
    for (p = 0; p < 3; p = p + 1) begin : gen_rf_bypass_chk
        wire h0_0 = ex_alu_prod_v[0] && (ex_alu_prod_p[0] == rf_uop_r[p].src0_preg);
        wire h0_1 = ex_alu_prod_v[1] && (ex_alu_prod_p[1] == rf_uop_r[p].src0_preg);
        wire h0_2 = ex_alu_prod_v[2] && (ex_alu_prod_p[2] == rf_uop_r[p].src0_preg);
        assign rf_fwd0_en[p]  = (rf_uop_r[p].src0_preg != 6'd0) && (h0_0 || h0_1 || h0_2);
        assign rf_fwd0_sel[p] = h0_0 ? 2'd0 : h0_1 ? 2'd1 : 2'd2;

        wire h1_0 = ex_alu_prod_v[0] && (ex_alu_prod_p[0] == rf_uop_r[p].src1_preg);
        wire h1_1 = ex_alu_prod_v[1] && (ex_alu_prod_p[1] == rf_uop_r[p].src1_preg);
        wire h1_2 = ex_alu_prod_v[2] && (ex_alu_prod_p[2] == rf_uop_r[p].src1_preg);
        assign rf_fwd1_en[p]  = (rf_uop_r[p].src1_preg != 6'd0) && (h1_0 || h1_1 || h1_2);
        assign rf_fwd1_sel[p] = h1_0 ? 2'd0 : h1_1 ? 2'd1 : 2'd2;
    end
endgenerate

// EX 级：应用 1 级 EX->EX 旁路并送入 3 个并行 ALU
wire [31:0] ex_val0    [0:2];
wire [31:0] ex_val1    [0:2];
wire [31:0] ex_alu_a   [0:2];
wire [31:0] ex_alu_b   [0:2];
wire [31:0] ex_alu_res  [0:2];
wire [31:0] ex_add_res  [0:2];
wire [2:0]  pipe_br_taken;
wire [31:0] pipe_br_redirect [0:2];
wire [2:0]  pipe_br_mispred;
wire        p0_br_taken    = pipe_br_taken[0];
wire [31:0] p0_br_redirect = pipe_br_redirect[0];
wire        p0_br_mispred  = pipe_br_mispred[0];

generate
    for (p = 0; p < 3; p = p + 1) begin : gen_ex_alu
        wire [31:0] fwd0_val = (ex_fwd0_sel_r[p] == 2'd0) ? wb_pkt_r[0].result :
                               (ex_fwd0_sel_r[p] == 2'd1) ? wb_pkt_r[1].result :
                                                            wb_pkt_r[2].result;
        wire [31:0] fwd1_val = (ex_fwd1_sel_r[p] == 2'd0) ? wb_pkt_r[0].result :
                               (ex_fwd1_sel_r[p] == 2'd1) ? wb_pkt_r[1].result :
                                                            wb_pkt_r[2].result;

        assign ex_val0[p]  = ex_fwd0_en_r[p] ? fwd0_val : ex_src0_r[p];
        assign ex_val1[p]  = ex_fwd1_en_r[p] ? fwd1_val : ex_src1_r[p];
        assign ex_alu_a[p] = ex_val0[p];
        assign ex_alu_b[p] = ex_uop_r[p].use_imm ? ex_uop_r[p].imm : ex_val1[p];

        ooo_alu #(
            .ENABLE_BRANCH (p == 0)
        ) u_alu (
            .alu_op      (ex_uop_r[p].alu_op     ),
            .br_op       (ex_uop_r[p].br_op      ),
            .src_a       (ex_alu_a[p]            ),
            .src_b       (ex_alu_b[p]            ),
            .br_src_b    (ex_val1[p]             ),
            .pc          (ex_uop_r[p].pc         ),
            .br_target   (ex_uop_r[p].imm        ),
            .pred_taken  (ex_uop_r[p].pred_taken ),
            .pred_target (ex_uop_r[p].pred_target),
            .alu_result  (ex_alu_res[p]          ),
            .add_result  (ex_add_res[p]          ),
            .br_taken    (pipe_br_taken[p]       ),
            .br_redirect (pipe_br_redirect[p]    ),
            .br_mispred  (pipe_br_mispred[p]     )
        );
    end
endgenerate

// Pipe0 分支解析结果打包并打一拍至 br_res_r（彻底切断 EX 旁路+比较 -> ROB flush 的 26 级长路径！）
br_resolve_t ex_br_comb;
br_resolve_t br_res_r;

always @(*) begin
    ex_br_comb               = '0;
    ex_br_comb.valid         = ex_valid_r[0] && (ex_uop_r[0].fu_type == FU_BR);
    ex_br_comb.mispred       = p0_br_mispred;
    ex_br_comb.rob_idx       = ex_uop_r[0].rob_idx;
    ex_br_comb.cp_valid      = ex_uop_r[0].cp_valid;
    ex_br_comb.cp_idx        = ex_uop_r[0].cp_idx;
    ex_br_comb.br_pc         = ex_uop_r[0].pc;
    ex_br_comb.is_cond       = (ex_uop_r[0].br_op != BR_JUMP);
    ex_br_comb.actual_taken  = p0_br_taken;
    ex_br_comb.actual_target = ex_uop_r[0].imm;
    ex_br_comb.redirect_pc   = p0_br_redirect;
    ex_br_comb.ghr_snap      = ex_uop_r[0].ghr_snap;
end

assign ex_br_res = br_res_r;

// Pipe2 AGU 地址输出 + Pipe0/1 Store 数据微操作 STD 输出给 LSQ/ROB
assign agu_valid      = ex_valid_r[2] &&
                        ((ex_uop_r[2].fu_type == FU_LOAD) || (ex_uop_r[2].fu_type == FU_STORE));
assign agu_is_store   = (ex_uop_r[2].fu_type == FU_STORE);
assign agu_lsq_idx    = ex_uop_r[2].lsq_idx;
assign agu_addr       = ex_add_res[2];

assign std_valid[0]   = ex_valid_r[0] && (ex_uop_r[0].fu_type == FU_STD);
assign std_valid[1]   = ex_valid_r[1] && (ex_uop_r[1].fu_type == FU_STD);
assign std_lsq_idx[0] = ex_uop_r[0].lsq_idx;
assign std_lsq_idx[1] = ex_uop_r[1].lsq_idx;
assign std_rob_idx[0] = ex_uop_r[0].rob_idx;
assign std_rob_idx[1] = ex_uop_r[1].rob_idx;
assign std_wdata[0]   = ex_val0[0];
assign std_wdata[1]   = ex_val0[1];

// 流水线寄存器时序更新（冲刷时按 ROB 年龄精确过滤年轻指令，保留老指令继续完成）
integer pi;
always @(posedge clk) begin
    if (!resetn) begin
        rf_valid_r   <= 3'b000;
        ex_valid_r   <= 3'b000;
        ex_fwd0_en_r <= 3'b000;
        ex_fwd1_en_r <= 3'b000;
        for (pi = 0; pi < 3; pi = pi + 1) begin
            rf_uop_r[pi]      <= '0;
            ex_uop_r[pi]      <= '0;
            ex_src0_r[pi]     <= 32'd0;
            ex_src1_r[pi]     <= 32'd0;
            ex_fwd0_sel_r[pi] <= 2'd0;
            ex_fwd1_sel_r[pi] <= 2'd0;
            wb_pkt_r[pi]      <= '0;
        end
        br_res_r <= '0;
    end
    else begin
        // Pipe0 EX -> WB 分支解析寄存（冲刷时仅过滤年轻错路分支，保留老分支完成上报）
        if (ex_br_comb.valid &&
            !(flush_valid && (flush_all || is_strictly_younger(ex_br_comb.rob_idx, flush_rob, rob_head)))) begin
            br_res_r <= ex_br_comb;
        end
        else begin
            br_res_r <= '0;
        end
        for (pi = 0; pi < 3; pi = pi + 1) begin
            // IS -> RF
            rf_valid_r[pi] <= is_valid[pi] && !flush_valid;
            if (is_valid[pi]) begin
                rf_uop_r[pi] <= is_uop[pi];
            end

            // RF -> EX（过滤被本拍 flush 取消的年轻指令）
            if (rf_valid_r[pi] &&
                !(flush_valid && (flush_all || is_strictly_younger(rf_uop_r[pi].rob_idx, flush_rob, rob_head)))) begin
                ex_valid_r[pi]    <= 1'b1;
                ex_uop_r[pi]      <= rf_uop_r[pi];
                ex_src0_r[pi]     <= prf_rd_data[2*pi];
                ex_src1_r[pi]     <= prf_rd_data[2*pi + 1];
                ex_fwd0_en_r[pi]  <= rf_fwd0_en[pi];
                ex_fwd0_sel_r[pi] <= rf_fwd0_sel[pi];
                ex_fwd1_en_r[pi]  <= rf_fwd1_en[pi];
                ex_fwd1_sel_r[pi] <= rf_fwd1_sel[pi];
            end
            else begin
                ex_valid_r[pi]    <= 1'b0;
                ex_fwd0_en_r[pi]  <= 1'b0;
                ex_fwd1_en_r[pi]  <= 1'b0;
            end

            // EX -> WB（仅 ALU 类进入 WB 寄存器，分支与访存走专用通道）
            if (ex_valid_r[pi] && (ex_uop_r[pi].fu_type == FU_ALU) &&
                !(flush_valid && (flush_all || is_strictly_younger(ex_uop_r[pi].rob_idx, flush_rob, rob_head)))) begin
                wb_pkt_r[pi]           <= '0;
                wb_pkt_r[pi].valid     <= 1'b1;
                wb_pkt_r[pi].rob_idx   <= ex_uop_r[pi].rob_idx;
                wb_pkt_r[pi].dst_valid <= ex_uop_r[pi].dst_valid;
                wb_pkt_r[pi].dst_preg  <= ex_uop_r[pi].dst_preg;
                wb_pkt_r[pi].result    <= ex_alu_res[pi];
            end
            else begin
                wb_pkt_r[pi]           <= '0;
            end
        end
    end
end
//------------------------{RF -> EX -> WB 三路执行流水线与 1 拍旁路网络}end-------------------------//

//------------------------{LSQ 与 ROB 例化}begin-------------------------//
ooo_lsq #(
    .SCHOOL_RAM_PROFILE (SCHOOL_RAM_PROFILE)
) u_lsq (
    .clk                   (clk                  ),
    .resetn                (resetn               ),
    // Rename 分配
    .alloc_valid           (lsq_alloc_valid      ),
    .alloc_is_store        (lsq_alloc_is_store   ),
    .alloc_rob             (lsq_alloc_rob        ),
    .alloc_dst_valid       (lsq_alloc_dst_valid  ),
    .alloc_dst_preg        (lsq_alloc_dst_preg   ),
    .alloc_pc              (lsq_alloc_pc         ),
    .lsq_free_cnt          (lsq_free_cnt         ),
    .lsq_tail              (lsq_tail             ),
    // Pipe2 AGU 与 Pipe0/1 STD
    .agu_valid             (agu_valid            ),
    .agu_is_store          (agu_is_store         ),
    .agu_lsq_idx           (agu_lsq_idx          ),
    .agu_addr              (agu_addr             ),
    .std_valid             (std_valid            ),
    .std_lsq_idx           (std_lsq_idx          ),
    .std_wdata             (std_wdata            ),
    // 完成与唤醒
    .agu_done_valid        (agu_done_valid       ),
    .agu_done_rob          (agu_done_rob         ),
    .agu_done_perm         (agu_done_perm        ),
    .agu_done_ex_valid     (agu_done_ex_valid    ),
    .agu_done_ex_code      (agu_done_ex_code     ),
    .agu_done_ex_info      (agu_done_ex_info     ),
    .load_wb_pkt           (lsq_load_wb_pkt      ),
    .load_wk_valid         (lsq_load_wk_valid    ),
    .load_wk_preg          (lsq_load_wk_preg     ),
    // ROB 退休与冲刷
    .retire_in             (ooo_retire           ),
    .sbuf_free_cnt         (sbuf_free_cnt        ),
    .flush_valid           (flush_valid          ),
    .flush_all             (flush_all            ),
    .flush_rob             (flush_rob            ),
    .rob_head              (rob_head             ),
    // 非缓存教学 Store-Fetch 序列化
    .store_fetch_hold      (store_fetch_hold     ),
    .store_fetch_resume    (store_fetch_resume   ),
    .store_fetch_resume_pc (store_fetch_resume_pc),
    // data sram interface
    .data_sram_req         (data_sram_req        ),
    .data_sram_wr          (data_sram_wr         ),
    .data_sram_wstrb       (data_sram_wstrb      ),
    .data_sram_size        (data_sram_size       ),
    .data_sram_addr        (data_sram_addr       ),
    .data_sram_wdata       (data_sram_wdata      ),
    .data_sram_addr_ok     (data_sram_addr_ok    ),
    .data_sram_data_ok     (data_sram_data_ok    ),
    .data_sram_rdata       (data_sram_rdata      ),
    .data_uncache_valid    (data_uncache_valid   ),
    .data_uncache_wr       (data_uncache_wr      )
);

ooo_rob #(
    .RETIRE_WIDTH (CORE_RETIRE_WIDTH)
) u_rob (
    .clk               (clk                ),
    .resetn            (resetn             ),
    // Rename 分配
    .alloc_cnt         (rob_alloc_cnt      ),
    .alloc_pc          (rob_alloc_pc       ),
    .alloc_dst_valid   (rob_alloc_dst_valid),
    .alloc_dst_arch    (rob_alloc_dst_arch ),
    .alloc_pnew        (rob_alloc_pnew     ),
    .alloc_pold        (rob_alloc_pold     ),
    .alloc_is_store    (rob_alloc_is_store ),
    .alloc_is_mem      (rob_alloc_is_mem   ),
    .alloc_lsq_idx     (rob_alloc_lsq_idx  ),
    .alloc_cp_valid    (rob_alloc_cp_valid ),
    .alloc_cp_idx      (rob_alloc_cp_idx   ),
    .alloc_ex_valid    (rob_alloc_ex_valid ),
    .alloc_ex_code     (rob_alloc_ex_code  ),
    .alloc_ex_info     (rob_alloc_ex_info  ),
    .rob_free_cnt      (rob_free_cnt       ),
    .rob_head          (rob_head           ),
    .rob_tail          (rob_tail           ),
    // 4 路 WB 与 AGU 完成
    .wb_in             (wb_all             ),
    .agu_done_valid    (agu_done_valid     ),
    .agu_done_rob      (agu_done_rob       ),
    .agu_done_perm     (agu_done_perm      ),
    .agu_done_ex_valid (agu_done_ex_valid  ),
    .agu_done_ex_code  (agu_done_ex_code   ),
    .agu_done_ex_info  (agu_done_ex_info   ),
    .std_valid         (std_valid          ),
    .std_rob_idx       (std_rob_idx        ),
    // Pipe0 分支解析
    .br_res            (ex_br_res          ),
    // LSQ SBUF 反压
    .sbuf_free_cnt     (sbuf_free_cnt      ),
    // 冲刷与停机输出
    .flush_valid       (flush_valid        ),
    .flush_all         (flush_all          ),
    .flush_rob         (flush_rob          ),
    .flush_cp_idx      (flush_cp_idx       ),
    .flush_pc          (flush_pc           ),
    .core_halted       (core_halted        ),
    // 3 路退休与队头异常观测
    .retire_out        (ooo_retire         ),
    .head_ex_fire      (head_ex_fire       ),
    .head_ex_pc        (head_ex_pc         ),
    .head_ex_code      (head_ex_code       ),
    .head_ex_info      (head_ex_info       )
);
//------------------------{LSQ 与 ROB 例化}end-------------------------//

//------------------------{调试与退休追踪端口映射（兼容原 core_top 契约）}begin-------------------------//
// 核内 3 路无损追踪信号（供性能测试台完整统计三发射与三退休）
wire [2:0]  ooo_trace_issue_valid  = is_valid;
wire [2:0]  ooo_trace_exec_valid   = ex_valid_r;
wire [2:0]  ooo_trace_retire_valid = {ooo_retire[2].valid, ooo_retire[1].valid, ooo_retire[0].valid};

// 公共双槽 debug_commit 与单槽 debug_wb 输出（保持引脚与语义不变）
genvar dbg;
generate
    for (dbg = 0; dbg < ISSUE; dbg = dbg + 1) begin : gen_debug_ports
        wire slot_we = ooo_retire[dbg].valid && ooo_retire[dbg].dst_valid;
        assign debug_commit_valid[dbg]             = ooo_retire[dbg].valid || ((dbg == 0) && head_ex_fire);
        assign debug_commit_exception[dbg]         = (dbg == 0) && head_ex_fire;
        assign debug_commit_pc[dbg*32 +: 32]       = ((dbg == 0) && head_ex_fire) ? head_ex_pc :
                                                     ooo_retire[dbg].valid        ? ooo_retire[dbg].pc : 32'd0;
        assign debug_commit_rf_wen[dbg*4 +: 4]     = {4{slot_we}};
        assign debug_commit_rf_wnum[dbg*5 +: 5]    = slot_we ? ooo_retire[dbg].dst_arch : 5'd0;
        assign debug_commit_rf_wdata[dbg*32 +: 32] = slot_we ? ooo_retire[dbg].value    : 32'd0;
    end
endgenerate

assign debug_commit_ecode    = head_ex_fire ? head_ex_code[5:0] : 6'd0;
assign debug_commit_esubcode = 9'd0;

assign debug_wb_pc           = debug_commit_pc[31:0];
assign debug_wb_rf_we        = debug_commit_rf_wen[3:0];
assign debug_wb_rf_wnum      = debug_commit_rf_wnum[4:0];
assign debug_wb_rf_wdata     = debug_commit_rf_wdata[31:0];
//------------------------{调试与退休追踪端口映射（兼容原 core_top 契约）}end-------------------------//

// synthesis translate_off
always @(posedge clk) begin
    if (resetn) begin
        // F3 预译码保证直接 J 永不在后端误预测
        if (ex_br_res.valid && !ex_br_res.is_cond) begin
            assert (!ex_br_res.mispred)
                else $fatal(1, "OOO_JUMP_BACKEND_MISPRED");
        end
    end
end
// synthesis translate_on

endmodule
