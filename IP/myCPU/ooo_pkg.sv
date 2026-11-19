`timescale 1ns / 1ps

// ============================================================================
// 文件名：ooo_pkg.sv
// 说明  ：三发射乱序核心的通用微架构常量、枚举与结构体定义
//         与具体 ISA（当前为 18 指令无延迟槽 MIPS）解耦，便于未来迁移 LoongArch
// ============================================================================
package ooo_pkg;

//------------------------{核心规模参数}begin-------------------------//
localparam integer FETCH_W     = 4;   // 前端单拍最大取指宽度（对应 16B Cache Line）
localparam integer DECODE_W    = 3;   // 译码 / 重命名 / 派遣宽度
localparam integer ISSUE_W     = 3;   // 发射 / 执行宽度（Pipe0:ALU0+BR, Pipe1:ALU1, Pipe2:ALU2+AGU）
localparam integer RETIRE_W    = 3;   // ROB 顺序退休宽度

localparam integer ROB_ENTRIES = 64;  // ROB 表项数（64 项支持多迭代跨访存延迟重叠，消除 ROB 饱和）
localparam integer ROB_W       = 6;   // ROB 索引位宽（log2(64)）
localparam integer ROB_PTR_W   = 7;   // 带回绕标志的 ROB 指针位宽

localparam integer PRF_ENTRIES = 64;  // 物理寄存器总数（p0 恒为 0，p1..p63 进入环形 FreeList）
localparam integer PREG_W      = 6;   // 物理寄存器索引位宽（log2(64)）

localparam integer IQ_ENTRIES  = 12;  // 单条分布式发射队列深度（3 条合计 36 项，消除 IQ 饱和停顿）
localparam integer IQ_W        = 4;   // 单条发射队列索引位宽

localparam integer LSQ_ENTRIES = 16;  // 统一顺序分配的 Load/Store Queue 深度（消除访存密集型 LSQ 停顿）
localparam integer LSQ_W       = 4;   // LSQ 索引位宽
localparam integer LSQ_PTR_W   = 5;   // 带回绕标志的 LSQ 指针位宽

localparam integer SBUF_ENTRIES = 4;  // 已退休 Store Buffer 深度
localparam integer SBUF_W       = 2;  // Store Buffer 索引位宽

localparam integer CP_ENTRIES  = 4;   // 分支检查点数量（支持 4 个未解析分支在途）
localparam integer CP_W        = 2;   // 检查点索引位宽

localparam integer FB_ENTRIES  = 16;  // 前端 Fetch Buffer 深度
localparam integer FB_W        = 4;   // Fetch Buffer 索引位宽

localparam integer GHR_W       = 8;   // 全局分支历史寄存器位宽（Gshare）
//------------------------{核心规模参数}end-------------------------//

//------------------------{异常编码（兼容现有验证契约）}begin-------------------------//
localparam logic [7:0] EX_NONE = 8'h00;
localparam logic [7:0] EX_INT  = 8'h00;
localparam logic [7:0] EX_ADE  = 8'h08; // 取指地址错（未对齐或越出可执行 RAM 窗口）
localparam logic [7:0] EX_ALE  = 8'h09; // 访存地址未对齐（LW/SW 需 4 字节对齐）
localparam logic [7:0] EX_INE  = 8'h0d; // 非法指令编码
//------------------------{异常编码（兼容现有验证契约）}end-------------------------//

//------------------------{功能单元与操作码枚举}begin-------------------------//
// 通用执行单元分类（后端调度只依赖此分类，不依赖 MIPS opcode）
typedef enum logic [2:0] {
    FU_ALU   = 3'd0, // 单周期整数运算（可分派至 IQ0/IQ1/IQ2）
    FU_BR    = 3'd1, // 分支/跳转单元（固定分派至 IQ0 / Pipe0）
    FU_LOAD  = 3'd2, // 读访存（固定分派至 IQ2 / Pipe2 AGU + LSQ）
    FU_STORE = 3'd3, // 写访存地址计算 STA（固定分派至 IQ2 / Pipe2 AGU + LSQ）
    FU_STD   = 3'd4  // 写访存数据搬运 STD（解耦分派至 IQ0/IQ1，释放年轻 Load 乱序绕过）
} fu_type_e;

// 轻量纯整数 ALU 操作码（剥离无用乘除法，降低执行级延迟与面积）
typedef enum logic [3:0] {
    ALU_ADD = 4'd0,  // ADDU / ADDIU / 地址加法
    ALU_SUB = 4'd1,  // SUBU
    ALU_SLT = 4'd2,  // 有符号小于置 1（SLT）
    ALU_AND = 4'd3,  // AND / ANDI
    ALU_OR  = 4'd4,  // OR / ORI
    ALU_XOR = 4'd5,  // XOR / XORI
    ALU_SLL = 4'd6,  // 逻辑左移（SLL，含 NOP）
    ALU_SRL = 4'd7,  // 逻辑右移（SRL）
    ALU_LUI = 4'd8   // 立即数高 16 位直接透传（LUI）
} alu_op_e;

// 分支比较类型
typedef enum logic [1:0] {
    BR_NONE = 2'd0,  // 非分支指令
    BR_BEQ  = 2'd1,  // 相等跳转（BEQ）
    BR_BNE  = 2'd2,  // 不等跳转（BNE）
    BR_JUMP = 2'd3   // 无条件直接跳转（J）
} br_op_e;
//------------------------{功能单元与操作码枚举}end-------------------------//

//------------------------{级间核心数据包结构}begin-------------------------//
// Fetch Buffer 输出给译码级的单条取指项
typedef struct packed {
    logic              valid;          // 本槽有效
    logic [31:0]       pc;             // 指令 PC
    logic [31:0]       inst;           // 原始 32 位指令码
    logic              ex_adef;        // 前端取指地址异常（ADE）
    logic              pred_taken;     // BPU/预译码预测是否跳转
    logic [31:0]       pred_target;    // 预测跳转目标地址
    logic [GHR_W-1:0]  ghr_snap;       // 取指时刻的投机 GHR 快照（供误预测恢复与 BHT 训练）
} fetch_entry_t;

// 译码级输出给重命名级的 ISA 无关通用微操作
typedef struct packed {
    logic              valid;          // 微操作有效
    logic [31:0]       pc;             // 指令 PC
    fu_type_e          fu_type;        // 目标功能单元类别
    alu_op_e           alu_op;         // ALU 操作类型
    br_op_e            br_op;          // 分支比较类型
    logic              src0_used;      // 是否使用源操作数 0
    logic              src1_used;      // 是否使用源操作数 1
    logic [4:0]        src0_arch;      // 源 0 逻辑寄存器号
    logic [4:0]        src1_arch;      // 源 1 逻辑寄存器号
    logic              dst_valid;      // 是否写回目的寄存器（且 dst != 0）
    logic [4:0]        dst_arch;       // 目的逻辑寄存器号
    logic              use_imm;        // ALU 第二操作数是否选用立即数
    logic [31:0]       imm;            // 扩展后的 32 位立即数（或偏移/跳转目标）
    logic              is_branch;      // 是否控制转移指令（BEQ/BNE/J）
    logic              is_cond_br;     // 是否条件分支（BEQ/BNE，需分配检查点）
    logic              pred_taken;     // 前端预测方向
    logic [31:0]       pred_target;    // 前端预测目标（若 pred_taken=0 则有效预测后继为 pc+4）
    logic [GHR_W-1:0]  ghr_snap;       // 预测时 GHR 快照
    logic              ex_valid;       // 译码/取指阶段已产生异常
    logic [7:0]        ex_code;        // 异常码
    logic [31:0]       ex_info;        // 异常附加信息（如 badvaddr）
} decode_uop_t;

// 发射队列（IQ）内部存储的紧凑微操作载荷（不含 32 位操作数，压低面积与扇出）
typedef struct packed {
    fu_type_e          fu_type;        // 功能单元类别
    alu_op_e           alu_op;         // ALU 操作码
    br_op_e            br_op;          // 分支操作码
    logic [PREG_W-1:0] src0_preg;      // 源 0 物理寄存器号
    logic [PREG_W-1:0] src1_preg;      // 源 1 物理寄存器号
    logic              dst_valid;      // 是否写目的物理寄存器
    logic [PREG_W-1:0] dst_preg;       // 目的物理寄存器号
    logic              use_imm;        // ALU 操作数 B 是否取立即数
    logic [31:0]       imm;            // 立即数 / 访存偏移 / 分支目标
    logic [31:0]       pc;             // 指令 PC（分支计算顺序后继 pc+4 与调试用）
    logic              pred_taken;     // 预测方向
    logic [31:0]       pred_target;    // 预测目标
    logic [GHR_W-1:0]  ghr_snap;       // GHR 快照
    logic [ROB_W-1:0]  rob_idx;        // 归属 ROB 项号
    logic [LSQ_W-1:0]  lsq_idx;        // 归属 LSQ 项号（仅 Load/Store 有效）
    logic              cp_valid;       // 是否拥有分支检查点
    logic [CP_W-1:0]   cp_idx;         // 分支检查点编号
} iq_uop_t;

// 执行管线提交给 ROB / PRF / Bypass 的单路完成信息
typedef struct packed {
    logic              valid;          // 完成有效
    logic [ROB_W-1:0]  rob_idx;        // 归属 ROB 项号
    logic              dst_valid;      // 是否写目的物理寄存器
    logic [PREG_W-1:0] dst_preg;       // 目的物理寄存器号
    logic [31:0]       result;         // 32 位运算/访存结果
    logic              ex_valid;       // 执行阶段是否产生异常（如 ALE）
    logic [7:0]        ex_code;        // 异常码
    logic [31:0]       ex_info;        // 异常地址/信息
} wb_pkt_t;

// 分支执行结果与 1 拍快速冲刷控制包（由 Pipe0 EX 级产生）
typedef struct packed {
    logic              valid;          // 本拍解析了一条分支指令
    logic              mispred;        // 发生预测错误（需立即冲刷年轻指令）
    logic [ROB_W-1:0]  rob_idx;        // 该分支的 ROB 项号
    logic              cp_valid;       // 是否关联检查点
    logic [CP_W-1:0]   cp_idx;         // 检查点编号（用于 1 拍恢复 RAT/FreeList/LSQ）
    logic [31:0]       br_pc;          // 分支自身 PC（用于训练 BTB/BHT）
    logic              is_cond;        // 是否条件分支（用于训练 BHT 与更新 GHR）
    logic              actual_taken;   // 实际是否跳转
    logic [31:0]       actual_target;  // 实际跳转目标（用于训练 BTB）
    logic [31:0]       redirect_pc;    // 正确的下一条 PC（taken ? target : pc+4）
    logic [GHR_W-1:0]  ghr_snap;       // 该分支取指时的 GHR 快照
} br_resolve_t;

// ROB 单路退休输出（用于更新 RRAT、释放 FreeList 与调试追踪）
typedef struct packed {
    logic              valid;          // 本槽正常退休
    logic [31:0]       pc;             // 退休指令 PC
    logic [ROB_W-1:0]  rob_idx;        // 退休 ROB 项号
    logic              dst_valid;      // 是否写逻辑寄存器
    logic [4:0]        dst_arch;       // 目的逻辑寄存器号
    logic [PREG_W-1:0] pnew;           // 新物理寄存器号
    logic [PREG_W-1:0] pold;           // 旧物理寄存器号（非 0 时归还 FreeList）
    logic [31:0]       value;          // 写回结果值（用于调试口观测）
    logic              is_store;       // 是否写内存指令（退休时授权推入 Store Buffer）
    logic              is_mem;         // 是否访存指令（退休时推进 LSQ head）
    logic [LSQ_W-1:0]  lsq_idx;        // 关联 LSQ 项号
    logic              cp_valid;       // 是否释放检查点
    logic [CP_W-1:0]   cp_idx;         // 检查点编号
} retire_pkt_t;
//------------------------{级间核心数据包结构}end-------------------------//

//------------------------{公共辅助函数}begin-------------------------//
// 判断物理地址是否落在 SoC 允许缓存/执行的 5 个普通 RAM 窗口内（与原平台契约一致）
function automatic logic is_ram_window(input logic [31:0] pa);
    is_ram_window = (pa[31:28] == 4'h0)  ||
                    (pa[31:24] == 8'h1c) ||
                    (pa[31:30] == 2'b01) ||
                    (pa[31:29] == 3'b100)||
                    (pa[31:30] == 2'b11);
endfunction

// 环形队列年龄比较：判断 cand 是否严格年轻于 pivot（相对当前 rob_head）
function automatic logic is_strictly_younger(
    input logic [ROB_W-1:0] cand,
    input logic [ROB_W-1:0] pivot,
    input logic [ROB_W-1:0] head
);
    logic [ROB_W-1:0] age_cand;
    logic [ROB_W-1:0] age_pivot;
    begin
        age_cand  = cand  - head;
        age_pivot = pivot - head;
        is_strictly_younger = (age_cand > age_pivot);
    end
endfunction
//------------------------{公共辅助函数}end-------------------------//

endpackage
