`timescale 1ns/1ps
module physical_regfile (
    input wire clk, resetn,
    input wire [2:0] write_valid,
    input wire [5:0] write_addr[0:2],
    input wire [31:0] write_data[0:2],
    input wire [5:0] read_addr[0:5],
    output wire [31:0] read_data[0:5]
);
    reg [31:0] data[0:63];
    genvar g;
    generate for(g=0;g<6;g=g+1) begin: reads
        assign read_data[g] = read_addr[g]==0 ? 32'd0 : data[read_addr[g]];
    end endgenerate
    integer p,w;
    always @(posedge clk) begin
        if(!resetn) begin
            for(p=0;p<64;p=p+1) data[p]<=0;
        end else begin
            for(w=0;w<3;w=w+1)
                if(write_valid[w] && write_addr[w]!=0)
                    data[write_addr[w]]<=write_data[w];
        end
    end
    // synthesis translate_off
    integer a,b;
    always @(posedge clk) if(resetn) begin
        for(a=0;a<3;a=a+1) if(write_valid[a]) begin
            assert(write_addr[a]!=0) else $fatal(1,"L1_PRF_ZERO_WRITE");
            for(b=a+1;b<3;b=b+1)
                assert(!write_valid[b] || write_addr[a]!=write_addr[b])
                    else $fatal(1,"L1_PRF_DUPLICATE_WRITE");
        end
    end
    // synthesis translate_on
endmodule
