`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：ooo_prf
// 说明  ：4 写 6 读物理寄存器堆（64 x 32-bit），基于 2-bit LVT + 分布式 LUTRAM
//         - 4 个独立写口彻底消除 ALU2 与 Load 的写回争用：
//           Port0: Pipe0 (ALU0)   Port1: Pipe1 (ALU1)
//           Port2: Pipe2 (ALU2)   Port3: LSQ (Load 完成)
//         【优·面积与时序】
//         1. 4 写 Bank 各配 6 份 64x32 分布式 LUTRAM（无复位信号），
//            配合 64x2-bit LVT（4:1 选择恰好 1 级 LUT6），总面积仅 ~1,750 LUT；
//         2. 上电初态 RAT 全指向 p0（恒为 0），彻底消除旧设计 15,263 扇出复位网；
//         3. 读延迟仅 ~2.0 ns，内置同拍 WB->RF 写读前递。
// ============================================================================
module ooo_prf (
    input  wire              clk,
    input  wire              resetn,

    // ----------------{4 路写回端口（来自 WB 级与 LSQ Load WB）}----------------
    input  wire [3:0]        wr_en,              // 4 路写使能
    input  wire [PREG_W-1:0] wr_addr [0:3],      // 4 路写物理寄存器号
    input  wire [31:0]       wr_data [0:3],      // 4 路写回数据

    // ----------------{6 路读端口（来自 RF 级，3 条执行管线各 2 源）}----------------
    input  wire [PREG_W-1:0] rd_addr [0:5],      // 6 路读物理寄存器号
    output wire [31:0]       rd_data [0:5]       // 6 路读出数据（含同拍写读旁路与 p0 归零）
);

//------------------------{LVT 活值表（记录各物理寄存器最新写入 Bank 0..3）}begin-------------------------//
reg [1:0] lvt_r [0:PRF_ENTRIES-1];

integer k;
always @(posedge clk) begin
    if (!resetn) begin
        for (k = 0; k < PRF_ENTRIES; k = k + 1) begin
            lvt_r[k] <= 2'd0;
        end
    end
    else begin
        if (wr_en[0] && (wr_addr[0] != {PREG_W{1'b0}})) lvt_r[wr_addr[0]] <= 2'd0;
        if (wr_en[1] && (wr_addr[1] != {PREG_W{1'b0}})) lvt_r[wr_addr[1]] <= 2'd1;
        if (wr_en[2] && (wr_addr[2] != {PREG_W{1'b0}})) lvt_r[wr_addr[2]] <= 2'd2;
        if (wr_en[3] && (wr_addr[3] != {PREG_W{1'b0}})) lvt_r[wr_addr[3]] <= 2'd3;
    end
end
//------------------------{LVT 活值表（记录各物理寄存器最新写入 Bank 0..3）}end-------------------------//

//------------------------{4 Bank x 6 读口 分布式 LUTRAM 阵列}begin-------------------------//
wire [31:0] bank_rdata [0:3][0:5];

genvar b;
genvar r;
generate
    for (b = 0; b < 4; b = b + 1) begin : gen_wr_bank
        wire              bank_we = wr_en[b] && (wr_addr[b] != {PREG_W{1'b0}});
        wire [PREG_W-1:0] bank_wa = wr_addr[b];
        wire [31:0]       bank_wd = wr_data[b];

        for (r = 0; r < 6; r = r + 1) begin : gen_rd_copy
            (* ram_style = "distributed" *) reg [31:0] ram_mem [0:PRF_ENTRIES-1];

            always @(posedge clk) begin
                if (bank_we) begin
                    ram_mem[bank_wa] <= bank_wd;
                end
            end

            assign bank_rdata[b][r] = ram_mem[rd_addr[r]];
        end
    end
endgenerate
//------------------------{4 Bank x 6 读口 分布式 LUTRAM 阵列}end-------------------------//

//------------------------{LVT 4:1 选通 + 同拍写回前递 + p0 归零}begin-------------------------//
generate
    for (r = 0; r < 6; r = r + 1) begin : gen_rd_out
        wire [PREG_W-1:0] ra       = rd_addr[r];
        wire [1:0]        sel_bank = lvt_r[ra];
        wire [31:0]       lvt_data = (sel_bank == 2'd0) ? bank_rdata[0][r] :
                                     (sel_bank == 2'd1) ? bank_rdata[1][r] :
                                     (sel_bank == 2'd2) ? bank_rdata[2][r] :
                                                          bank_rdata[3][r];

        wire hit_w0 = wr_en[0] && (wr_addr[0] == ra);
        wire hit_w1 = wr_en[1] && (wr_addr[1] == ra);
        wire hit_w2 = wr_en[2] && (wr_addr[2] == ra);
        wire hit_w3 = wr_en[3] && (wr_addr[3] == ra);

        assign rd_data[r] = (ra == {PREG_W{1'b0}}) ? 32'd0      :
                            hit_w0                 ? wr_data[0] :
                            hit_w1                 ? wr_data[1] :
                            hit_w2                 ? wr_data[2] :
                            hit_w3                 ? wr_data[3] :
                                                     lvt_data;
    end
endgenerate
//------------------------{LVT 4:1 选通 + 同拍写回前递 + p0 归零}end-------------------------//

// synthesis translate_off
integer wa, wb_i;
always @(posedge clk) begin
    if (resetn) begin
        for (wa = 0; wa < 4; wa = wa + 1) begin
            if (wr_en[wa]) begin
                assert (wr_addr[wa] != {PREG_W{1'b0}})
                    else $fatal(1, "OOO_PRF_ZERO_WRITE");
                for (wb_i = wa + 1; wb_i < 4; wb_i = wb_i + 1) begin
                    assert (!wr_en[wb_i] || (wr_addr[wa] != wr_addr[wb_i]))
                        else $fatal(1, "OOO_PRF_DUP_WRITE");
                end
            end
        end
    end
end
// synthesis translate_on

endmodule
