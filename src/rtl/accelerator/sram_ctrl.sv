// Shared WB/UB/ACC controller. Logical addresses are 16-bit row indices.
// Region 0=UB, 1=ACC, 2=WB. A physical word holds one or more logical rows.
// Round-robin arbitration with two shared tagged response slots. Narrow
// writes and accumulations read the old word before committing the update.
module sram_controller
    import tpu_pkg::*;
#(
    parameter int SRAM_BYTES = DEFAULT_SRAM_BYTES,
    parameter int CLIENTS = 12,
    parameter int COMPUTE_WIDTH = 2,
    parameter int UB_ROWS = SRAM_BYTES / (2*COMPUTE_WIDTH),
    parameter int ACC_ROWS = SRAM_BYTES / (4*COMPUTE_WIDTH),
    parameter int WB_ROWS = SRAM_BYTES / (4*COMPUTE_WIDTH),
    parameter int AW = $clog2(SRAM_BYTES / 8),
    parameter int CW = $clog2(CLIENTS)
)(
    input logic clk, rst,
    input logic [CLIENTS-1:0] req_valid, req_write, req_accumulate,
    input logic [CLIENTS-1:0][1:0] req_region,
    input logic [CLIENTS-1:0][23:0] req_addr,
    input logic [CLIENTS-1:0][COMPUTE_WIDTH*8-1:0] req_data,
    output logic [CLIENTS-1:0] req_ready,
    output logic [CLIENTS-1:0] rsp_valid,
    output logic [CLIENTS-1:0][COMPUTE_WIDTH*8-1:0] rsp_data,
    input logic [CLIENTS-1:0] rsp_ready,
    output logic busy, error
);
    localparam int ROW_BITS = COMPUTE_WIDTH*8;
    localparam int ROWS_PER_WORD = 64/ROW_BITS;
    localparam int SLOT_SHIFT = $clog2(ROWS_PER_WORD);
    localparam int SLOT_WIDTH = SLOT_SHIFT > 0 ? SLOT_SHIFT : 1;
    localparam int HALF_BITS = ROW_BITS/2;

    typedef enum logic [2:0] {IDLE, READ_RESULT, ACC_LOWER, ACC_UPPER, WRITE_COMMIT} state_t;
    state_t state;
    logic [CW-1:0] next_client, selected;
    logic selected_valid, address_ok;
    logic [AW-1:0] mapped_addr, saved_addr;
    logic [SLOT_WIDTH-1:0] selected_slot, saved_row_slot;
    logic saved_write, saved_accumulate;
    logic [COMPUTE_WIDTH*8-1:0] saved_data, old_row, buffered_row;
    logic [63:0] write_word, macro_data, macro_wdata;
    logic macro_enable, macro_write;
    logic [AW-1:0] macro_addr;
    logic [CLIENTS-1:0] eligible, upper_eligible, grant;
    logic [AW+1:0] selected_row, row_limit, row_base;
    logic selected_address_high;
    logic [1:0] selected_region;
    logic [COMPUTE_WIDTH*8-1:0] selected_data;
    logic selected_write, selected_accumulate;
    logic launch_access, launch_direct_write;
    logic [HALF_BITS-1:0] add_a, add_b, add_result;

    typedef struct packed {
        logic valid, address_ok;
        logic [CW-1:0] client;
        logic [AW-1:0] addr;
        logic [SLOT_WIDTH-1:0] row_slot;
        logic write, accumulate;
        logic [ROW_BITS-1:0] data;
    } request_t;
    request_t selected_request, issued_request;

    logic [1:0] slot_valid;
    logic [1:0][CW-1:0] slot_owner;
    logic [1:0][COMPUTE_WIDTH*8-1:0] slot_data;
    logic free_slot, saved_slot, slot_available;
    assign slot_available = !(&slot_valid);
    assign free_slot = slot_valid[0];

    // Independent slots: a stalled response does not block the other slot.
    always_comb begin
        rsp_valid = '0;
        rsp_data = '0;
        for (int i=0; i<CLIENTS; i++) begin
            for (int j=0; j<2; j++) begin
                if (slot_valid[j] && slot_owner[j] == CW'(i)) begin
                    rsp_valid[i] = 1;
                    rsp_data[i] = slot_data[j];
                end
            end
        end
    end

    always_comb begin
        // Full response slots block reads only. Writes can still make progress.
        eligible = req_valid & ~rsp_valid & (req_write | {CLIENTS{slot_available}});
        for (int i=0;i<CLIENTS;i++) upper_eligible[i] = eligible[i] && (CW'(i) >= next_client);
        grant = '0;
        selected = '0;
        selected_valid = 0;
        for (int i=0;i<CLIENTS;i++) begin
            if (!selected_valid && ((|upper_eligible) ? upper_eligible[i] : eligible[i])) begin
                grant[i] = 1;
                selected = CW'(i);
                selected_valid = 1;
            end
        end
        // Mux only the physical row bits. Keep a separate high-bit flag so
        // invalid architectural addresses never alias into a legal region.
        selected_row = '0;
        selected_address_high = 0;
        selected_region = '0;
        selected_data = '0;
        selected_write = 0;
        selected_accumulate = 0;
        for (int i=0;i<CLIENTS;i++) begin
            selected_row |= req_addr[i][AW+1:0] & {(AW+2){grant[i]}};
            selected_address_high |= grant[i] && (|req_addr[i][23:AW+2]);
            selected_region |= req_region[i] & {2{grant[i]}};
            selected_data |= req_data[i] & {ROW_BITS{grant[i]}};
            selected_write |= req_write[i] && grant[i];
            selected_accumulate |= req_accumulate[i] && grant[i];
        end
        row_limit = '0;
        row_base = '0;
        case (selected_region)
            SRAM_REGION_UB: begin row_limit = (AW+2)'(UB_ROWS); row_base = 0; end
            SRAM_REGION_ACC: begin row_limit = (AW+2)'(ACC_ROWS); row_base = (AW+2)'(UB_ROWS); end
            SRAM_REGION_WB: begin row_limit = (AW+2)'(WB_ROWS); row_base = (AW+2)'(UB_ROWS+ACC_ROWS); end
            default: ;
        endcase
        address_ok = !selected_address_high && selected_row < row_limit;
        mapped_addr = AW'((row_base + selected_row) >> SLOT_SHIFT);
        selected_slot = ROWS_PER_WORD == 1 ? '0 : selected_row[SLOT_WIDTH-1:0];
    end

    assign selected_request = {selected_valid, address_ok, selected, mapped_addr,
                               selected_slot, selected_write, selected_accumulate, selected_data};
    always_comb begin
        req_ready = '0;
        if (!rst && state == IDLE && issued_request.valid)
            req_ready[issued_request.client] = 1'b1;
    end

    assign launch_access = state == IDLE && selected_valid && address_ok;
    assign launch_direct_write = ROWS_PER_WORD == 1 && launch_access &&
                                 selected_write && !selected_accumulate;

    assign busy = (state != IDLE) || (|req_valid) || (|rsp_valid);
    assign old_row = macro_data[saved_row_slot*ROW_BITS+:ROW_BITS];
    assign buffered_row = write_word[saved_row_slot*ROW_BITS+:ROW_BITS];
    assign add_a = state == ACC_UPPER ? buffered_row[ROW_BITS-1:HALF_BITS] :
                   SRAM_BYTES == 1024 ? buffered_row[HALF_BITS-1:0] : old_row[HALF_BITS-1:0];
    assign add_b = state == ACC_UPPER ? saved_data[ROW_BITS-1:HALF_BITS] : saved_data[HALF_BITS-1:0];
    for (genvar lane = 0; lane < COMPUTE_WIDTH/2; ++lane) begin : acc_lanes
        assign add_result[lane*8+:8] = fp8_add(add_a[lane*8+:8], add_b[lane*8+:8]);
    end
    if (SRAM_BYTES == 1024) begin : falling_edge_sram
        logic launch_enable;

        // Freeze the arbitration result together with the physical SRAM pins.
        // An arrival in the second half of the cycle waits for the next launch.
        always_ff @(negedge clk) begin
            if (rst) begin
                issued_request <= '0;
                launch_enable <= 1'b0;
                macro_write <= 1'b0;
                macro_addr <= '0;
                macro_wdata <= '0;
            end else begin
                if (state == IDLE)
                    issued_request <= selected_request;
                else
                    issued_request.valid <= 1'b0;
                launch_enable <= state == WRITE_COMMIT || launch_access;
                macro_write <= state == WRITE_COMMIT || launch_direct_write;
                if (state == WRITE_COMMIT) begin
                    macro_addr <= saved_addr;
                    macro_wdata <= write_word;
                end else if (launch_access) begin
                    macro_addr <= mapped_addr;
                    if (launch_direct_write) macro_wdata <= 64'(selected_data);
                end
            end
        end
        assign macro_enable = !rst && launch_enable;
    end else begin : rising_edge_sram
        assign issued_request = selected_request;
        assign macro_enable = !rst && (launch_access || state == WRITE_COMMIT);
        assign macro_write = state == WRITE_COMMIT || launch_direct_write;
        assign macro_addr = state == WRITE_COMMIT ? saved_addr : mapped_addr;
        assign macro_wdata = launch_direct_write ? 64'(selected_data) : write_word;
    end
    sram_macro #(.SRAM_BYTES(SRAM_BYTES)) memory (
        .clk(clk), .enable(macro_enable), .write(macro_write),
        .addr(macro_addr), .wdata(macro_wdata), .rdata(macro_data)
    );

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= IDLE;
            next_client <= '0;
            saved_slot <= 0;
            slot_valid <= '0;
            slot_owner <= '0;
            slot_data <= '0;
            saved_addr <= '0;
            saved_row_slot <= 0;
            saved_write <= 0;
            saved_accumulate <= 0;
            saved_data <= '0;
            write_word <= '0;
            error <= 0;
        end else begin
            for (int j=0; j<2; j++)
                if (slot_valid[j] && rsp_ready[slot_owner[j]]) slot_valid[j] <= 0;
            case (state)
                IDLE: if (issued_request.valid) begin
                    next_client <= issued_request.client == CW'(CLIENTS-1) ? '0 : issued_request.client + 1'b1;
                    if (!issued_request.write) begin
                        saved_slot <= free_slot;
                        slot_owner[free_slot] <= issued_request.client;
                    end
                    if (!issued_request.address_ok) begin
                        // Never truncate an out-of-range address into another region.
                        error <= 1;
                        if (!issued_request.write) begin
                            slot_valid[free_slot] <= 1;
                            slot_data[free_slot] <= '0;
                        end
                    end else if (ROWS_PER_WORD != 1 || !issued_request.write || issued_request.accumulate) begin
                        saved_addr <= issued_request.addr;
                        saved_row_slot <= issued_request.row_slot;
                        saved_write <= issued_request.write;
                        saved_accumulate <= issued_request.accumulate;
                        saved_data <= issued_request.data;
                        state <= READ_RESULT;
                    end
                end
                READ_RESULT: begin
                    if (saved_write) begin
                        if (saved_accumulate) begin
                            write_word <= macro_data;
                            if (SRAM_BYTES == 1024) state <= ACC_LOWER;
                            else begin
                                write_word[saved_row_slot*ROW_BITS +: HALF_BITS] <= add_result;
                                state <= ACC_UPPER;
                            end
                        end else begin
                            write_word <= macro_data;
                            write_word[saved_row_slot*ROW_BITS +: ROW_BITS] <= saved_data;
                            state <= WRITE_COMMIT;
                        end
                    end else begin
                        slot_valid[saved_slot] <= 1;
                        slot_data[saved_slot] <= old_row;
                        state <= IDLE;
                    end
                end
                ACC_LOWER: begin
                    write_word[saved_row_slot*ROW_BITS +: HALF_BITS] <= add_result;
                    state <= ACC_UPPER;
                end
                ACC_UPPER: begin
                    write_word[saved_row_slot*ROW_BITS+HALF_BITS +: HALF_BITS] <= add_result;
                    state <= WRITE_COMMIT;
                end
                WRITE_COMMIT: state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end
`ifndef SYNTHESIS
    initial begin
        if (CLIENTS < 2) $fatal(1,"sram_controller requires at least two clients");
        if (UB_ROWS < 2 || ACC_ROWS < 2 || WB_ROWS < 2 ||
            (UB_ROWS % ROWS_PER_WORD != 0) || (ACC_ROWS % ROWS_PER_WORD != 0) || (WB_ROWS % ROWS_PER_WORD != 0) ||
            ((UB_ROWS+ACC_ROWS+WB_ROWS)*COMPUTE_WIDTH > SRAM_BYTES))
            $fatal(1,"Invalid or overlapping shared SRAM partition sizes");
    end
`endif
endmodule
