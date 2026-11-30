// Share QPI PSRAM between DMA, program fetch, and UART input writes.
module qpi_ctrl #(
    parameter int INGRESS_BYTES = 2, FETCH_DEPTH = 2
) (
    input wire clk, rst_n,
    input wire [31:0] dma_cmd_addr,
    input wire [7:0] dma_cmd_len,
    input wire dma_cmd_write, dma_cmd_valid,
    output wire dma_cmd_ready,
    input wire [63:0] dma_write_data,
    input wire [7:0] dma_write_strb,
    input wire dma_write_data_valid,
    output wire dma_write_data_ready,
    output wire [63:0] dma_rsp_data,
    output wire dma_rsp_valid,
    input wire dma_rsp_ready,
    input wire input_valid,
    input wire [22:0] input_addr,
    input wire [8*INGRESS_BYTES-1:0] input_data,
    output wire input_ready, input_done,
    input wire fetch_req, fetch_take, fetch_probe, fetch_wide_probe,
    input wire [22:0] fetch_addr,
    input wire [2:0] fetch_words,
    output wire fetch_valid,
    output wire [63:0] fetch_data,
    output wire sck, cs_n,
    input wire [3:0] dq_in,
    output wire [3:0] dq_out, dq_oe
);
    localparam [2:0] IDLE=0, READ_REQ=1, READ_WAIT=2, WRITE_BEAT=3,
        WRITE_REQ=4, WRITE_WAIT=5, WRITE_RESPONSE=6, CACHED_RESPONSE=7;
    reg [2:0] state;
    reg [63:0] beat;
    localparam int FETCH_INDEX_BITS = $clog2(FETCH_DEPTH);
    reg [63:0] fetch_buffer [FETCH_DEPTH];
    reg [22:0] fetch_base;
    reg [2:0] received_words, consumed_words;
    reg buffered_probe, buffered_wide_probe, buffered_stream;
    wire [22:0] fetch_offset = fetch_addr - fetch_base;
    wire [2:0] fetch_index = fetch_offset[5:3];
    wire [FETCH_INDEX_BITS-1:0] buffer_read = FETCH_INDEX_BITS'(fetch_index);
    wire [FETCH_INDEX_BITS-1:0] buffer_write = FETCH_INDEX_BITS'(received_words);
    wire fetch_hit = buffered_probe == fetch_probe &&
                     (!fetch_probe || buffered_wide_probe == fetch_wide_probe) &&
                     (buffered_stream ?
                        (fetch_words > 1 && fetch_addr >= fetch_base &&
                         fetch_offset < 23'(FETCH_DEPTH*8) && fetch_offset[2:0] == 0 &&
                         fetch_index >= consumed_words && fetch_index < received_words) :
                        (fetch_addr == fetch_base && received_words != 0));
    reg [2:0] fetch_length;
    wire [7:0] fetch_page_beats = 8'd128-{1'b0,fetch_addr[9:3]};
    reg [22:0] addr;
    reg [7:0] remaining;
    reg [2:0] byte_index;
    reg fetching, probe_fetching, scalar_alias, broadcast_lane;
    reg [3:0] write_bytes;
    reg pending, chunk_done, last_sent, input_write;
    wire [7:0] byte_data;
    wire byte_valid, done, ready;
    // Keep one tagged block for sparse scans and scalar DMA. x uses two bytes,
    // while y can be read a full word at a time.
    reg probe_valid, probe_wide;
    reg [21:0] probe_tag;
    reg [63:0] probe_data;
    wire [22:0] scalar_read_addr = {4'b0,dma_cmd_addr[21:3]};
    wire [23:0] write_limit = {1'b0,addr} + {20'b0,write_bytes};
    wire [23:0] probe_last = {1'b0,probe_tag[21:2],
                              probe_wide ? 2'b11 : probe_tag[1:0],1'b1};
    wire probe_write_overlap = probe_last >= {1'b0,addr} &&
                               {1'b0,probe_tag,1'b0} < write_limit;
    wire [21:0] scalar_tag = probe_wide ? {scalar_read_addr[22:3],2'b0} :
                                                       scalar_read_addr[22:1];
    wire [2:0] scalar_lane = probe_wide ? scalar_read_addr[2:0] :
                                                       {2'b0,scalar_read_addr[0]};
    wire [7:0] cached_scalar = probe_data[8*scalar_lane+:8];
    wire reuse_probe = dma_cmd_addr[22] && dma_cmd_len == 0 && probe_valid && probe_tag == scalar_tag;
    wire short_probe = probe_fetching && !buffered_wide_probe;
    wire issue = state==READ_REQ || state==WRITE_REQ;
    wire [2:0] last_byte = fetching && short_probe ? 3'd1 :
                           !fetching && scalar_alias ? 3'd0 : 3'd7;
    wire complete_beat = byte_valid && byte_index==last_byte;
    wire read_data_valid = state==READ_WAIT && !fetching && pending;
    wire read_fire = read_data_valid && dma_rsp_ready;
    wire stalled = read_data_valid && !dma_rsp_ready;
    // End the physical chunk if the consumer blocks. Retain the assembled
    // beat until DMA takes it, then issue another header at the next address.
    wire read_hold = state==READ_WAIT && complete_beat;
    // A prefetched instruction can outlive its QPI transaction so a stalled
    // instruction FIFO can never block a DMA transfer needed to drain it.
    wire fetch_cut = fetching && byte_index == 0 && !byte_valid &&
                     received_words != 0 && (dma_cmd_valid || input_valid);
    wire read_cut = state==READ_WAIT && (stalled || fetch_cut);

    // Split ordinary reads at 64 bytes and at the next PSRAM page. The alias
    // and instruction paths are single reads; their existing format is kept.
    wire [3:0] requested_beats = remaining>=7 ? 4'd8 : {1'b0,remaining[2:0]}+4'd1;
    wire [7:0] page_beats = 8'd128-{1'b0,addr[9:3]};
    wire [3:0] burst_beats = page_beats<{4'b0,requested_beats} ?
                             page_beats[3:0] : requested_beats;
    wire [6:0] transfer_bytes = state==WRITE_REQ ? {3'b0,write_bytes} :
                                (fetching ? (short_probe ? 7'd2 : {1'b0,fetch_length,3'b0}) : scalar_alias ? 7'd1 : {burst_beats,3'b0});

    assign input_ready=rst_n && state==IDLE;
    assign input_done=state==WRITE_WAIT && input_write && done;
    assign dma_cmd_ready=input_ready && !input_valid;
    assign dma_write_data_ready=state==WRITE_BEAT;
    assign dma_rsp_valid=read_data_valid || state==WRITE_RESPONSE || state==CACHED_RESPONSE;
    wire final_read_beat = remaining==0;
    assign dma_rsp_data=beat;
    assign fetch_valid=fetch_hit;
    assign fetch_data=fetch_valid ?
        (buffered_probe ? probe_data : fetch_buffer[buffered_stream ? buffer_read : '0]) : 64'b0;

    qpi_burst_engine serial_memory (
        .clk(clk), .rst_n(rst_n), .req_valid(issue), .req_ready(ready),
        .req_write(state==WRITE_REQ), .req_addr(addr), .req_bytes(transfer_bytes),
        .req_data(beat), .read_hold(read_hold), .read_cut(read_cut),
        .read_data(byte_data), .byte_valid(byte_valid), .done(done),
        .sck(sck), .cs_n(cs_n), .dq_in(dq_in), .dq_out(dq_out), .dq_oe(dq_oe)
    );

    always @(posedge clk) begin
        if (!rst_n) begin
            state<=IDLE; beat<=0; addr<=0; remaining<=0; byte_index<=0;
            fetching<=0; probe_fetching<=0; scalar_alias<=0; broadcast_lane<=0; write_bytes<=0;
            pending<=0; chunk_done<=0; last_sent<=0; input_write<=0;
            fetch_base<=0; received_words<=0; consumed_words<=0; fetch_length<=0;
            buffered_probe<=0; buffered_wide_probe<=0; buffered_stream<=0;
            probe_valid<=0; probe_wide<=0;
        end else begin
            if(fetch_take && fetch_valid) begin
                if(buffered_stream) consumed_words<=fetch_index+1'b1;
                else received_words<=0;
            end
            case(state)
                IDLE: if(input_valid) begin
                    addr<=input_addr;
                    beat<=64'(input_data);
                    write_bytes<=4'(INGRESS_BYTES);
                    input_write<=1;
                    state<=WRITE_REQ;
                end else if(dma_cmd_valid && dma_cmd_ready) begin
                    remaining<=dma_cmd_len;
                    if (dma_cmd_write) begin
                        received_words<=0;
                        addr<=dma_cmd_addr[22:0];
                        state<=WRITE_BEAT;
                    end else if(reuse_probe) begin
                        beat<={dma_cmd_addr[23] ? {7{cached_scalar}} : 56'b0,cached_scalar};
                        fetching<=0;
                        state<=CACHED_RESPONSE;
                    end else begin
                        addr<=dma_cmd_addr[22] ? scalar_read_addr : dma_cmd_addr[22:0];
                        fetching<=0;
                        scalar_alias<=dma_cmd_addr[22]; broadcast_lane<=dma_cmd_addr[23];
                        last_sent<=0; state<=READ_REQ;
                    end
                end else if(fetch_req && !fetch_valid) begin
                    addr<=fetch_addr; fetching<=1; probe_fetching<=fetch_probe; broadcast_lane<=0;
                    fetch_base<=fetch_addr; received_words<=0; consumed_words<=0;
                    buffered_probe<=fetch_probe; buffered_wide_probe<=fetch_wide_probe;
                    buffered_stream<=fetch_words>1 && !fetch_probe;
                    fetch_length<=fetch_page_beats<{5'b0,fetch_words} ?
                                  fetch_page_beats[2:0] : fetch_words;
                    state<=READ_REQ;
                end

                READ_REQ: if(ready) begin
                    byte_index<=0;
                    pending<=0;
                    chunk_done<=0;
                    state<=READ_WAIT;
                end
                READ_WAIT: begin
                    if(byte_valid) begin
                        beat[8*byte_index+:8]<=byte_data;
                        byte_index<=byte_index+1'b1;
                        if(complete_beat) begin
                            if(fetching)begin
                                if(probe_fetching) begin
                                    probe_valid<=1;
                                    probe_tag<=fetch_base[22:1];
                                    probe_wide<=buffered_wide_probe;
                                    probe_data<=short_probe ? {48'b0,byte_data,beat[7:0]} :
                                                              {byte_data,beat[55:0]};
                                end else begin
                                    fetch_buffer[buffer_write]<={byte_data,beat[55:0]};
                                end
                                byte_index<=0;
                                received_words<=received_words+1'b1;
                            end else begin
                                if (scalar_alias) begin
                                    beat<={broadcast_lane ? {7{byte_data}} : 56'b0,byte_data};
                                    byte_index<=0;
                                end else if(broadcast_lane) beat[63:8]<={7{beat[7:0]}};
                                pending<=1;
                            end
                        end
                    end
                    if(read_fire) begin
                        pending<=0;
                        if(final_read_beat)last_sent<=1;
                        else begin
                            remaining<=remaining-1'b1;
                            addr<=addr+23'd8;
                        end
                    end
                    if(done)chunk_done<=1;
                    if((chunk_done || done) && !byte_valid) begin
                        if(fetching)state<=IDLE;
                        else if(!pending || read_fire) begin
                            if(last_sent || (read_fire && final_read_beat))state<=IDLE;
                            else state<=READ_REQ;
                        end
                    end
                end

                WRITE_BEAT: if(dma_write_data_valid) begin
                    beat<=dma_write_data;
                    case(dma_write_strb)
                        8'h03: write_bytes<=2;
                        8'h0f: write_bytes<=4;
                        8'h3f: write_bytes<=6;
                        default: write_bytes<=8;
                    endcase
                    state<=WRITE_REQ;
                end
                WRITE_REQ: if(ready) begin
                    // UART and DMA use this same physical write path.
                    if (probe_valid && probe_write_overlap)
                        probe_valid<=0;
                    if (buffered_probe && probe_write_overlap)
                        received_words<=0;
                    state<=WRITE_WAIT;
                end
                WRITE_WAIT: if(done) begin
                    if(input_write) begin
                        input_write<=0;
                        state<=IDLE;
                    end else if(remaining==0)state<=WRITE_RESPONSE;
                    else begin
                        addr<=addr+23'd8; remaining<=remaining-1'b1; state<=WRITE_BEAT;
                    end
                end
                WRITE_RESPONSE, CACHED_RESPONSE: if(dma_rsp_ready)state<=IDLE;
                default: state<=IDLE;
            endcase
        end
    end

`ifndef SYNTHESIS
    always @(posedge clk) if(rst_n) begin
        if(dma_cmd_valid && dma_cmd_ready && !dma_cmd_write) begin
            if(dma_cmd_addr[2:0]!=0)$fatal(1,"DMA read address must be beat-aligned");
            if(dma_cmd_addr[22] && dma_cmd_len!=0)$fatal(1,"scalar view requires one beat");
        end
        if(dma_write_data_valid && dma_write_data_ready) begin
            if(dma_write_strb!=8'hff && dma_write_strb!=8'h3f && dma_write_strb!=8'h0f && dma_write_strb!=8'h03)$fatal(1,"unexpected write strobe");
        end
        if(byte_valid && pending)$fatal(1,"PSRAM overwrote a pending DMA beat");
        if(fetching && complete_beat && received_words>=3'(FETCH_DEPTH))
            $fatal(1,"PSRAM overwrote the instruction fetch buffer");
        if(state==IDLE && !input_valid && !dma_cmd_valid && fetch_req && !fetch_valid &&
           (fetch_words==0 || fetch_words>3'(FETCH_DEPTH) ||
            (fetch_probe && fetch_words!=1) ||
            ((fetch_probe && !fetch_wide_probe) ? fetch_addr[0]!=0 : fetch_addr[2:0]!=0)))
            $fatal(1,"invalid instruction batch");
        if(done && state==READ_WAIT && byte_index!=0)$fatal(1,"incomplete 8B beat");
    end
`endif
endmodule
