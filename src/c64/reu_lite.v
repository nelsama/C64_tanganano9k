// reu_lite.v : Commodore 1750 REU (512 KB) for the TN9K C64, written for
// size. Registers at $DF00-$DF0A (mirrored every 32 bytes of IO2):
//   0 status (R): bit 7 IRQ, 6 end of block, 5 verify error, 4 = 1 (256K+)
//   1 command: bit 7 execute, 5 autoload, 4 no $FF00 trigger, 1:0 transfer
//              (0 C64->REU, 1 REU->C64, 2 swap, 3 verify)
//   2-3 C64 address, 4-6 REU address (bank: bits 2:0), 7-8 length (0 = 64K)
//   9 interrupt mask (bits 7:5), 10 address control (7: fix C64, 6: fix REU)
// Writing an address / length register also sets its autoload copy.
// One byte moves per C64 cycle on the bus (dma_cycle, as in C64Nano); the
// REU RAM is a request / done handshake (ram_req, ram_done).
module reu_lite (
	input             clk,
	input             reset,

	output reg        dma_req,      // CPU stopped, bus to the REU
	input             dma_cycle,    // C64 cycle on the bus for the REU
	output reg [15:0] dma_addr,
	output reg  [7:0] dma_dout,
	input       [7:0] dma_din,
	output            dma_we,

	output reg        ram_req,      // one clk: access ram_addr
	output reg        ram_we,
	input             ram_done,     // one clk: done (read data on ram_din)
	output     [18:0] ram_addr,
	output reg  [7:0] ram_dout,
	input       [7:0] ram_din,

	input       [4:0] cpu_addr,     // register
	input             cpu_cs,       // IO2 access (level, for one CPU cycle)
	input             cpu_we,
	input       [7:0] cpu_dout,
	output reg  [7:0] cpu_din,
	input             ff00_wr,      // one clk: the CPU wrote $FF00

	output            irq
);

	reg  [7:0] cmd;
	reg  [2:0] imask;               // interrupt mask bits 7:5
	reg  [1:0] fix;                 // address control bits 7:6
	reg  [1:0] st;                  // status bits 6:5
	reg [15:0] c64a, c64r;          // C64 address, autoload copy
	reg [18:0] reua, reur;          // REU address, autoload copy
	reg [15:0] len,  lenr;
	reg  [7:0] d0;                  // byte from the C64 side
	reg        old_cs, we_r;
	reg  [1:0] step;                // swap / verify: second half
	reg  [2:0] state;
	reg  [3:0] cnt;

	localparam S_IDLE = 0, S_C64 = 1, S_RAM = 2, S_NEXT = 3, S_WAIT = 4;

	assign ram_addr = reua;
	assign dma_we   = we_r & dma_cycle;
	assign irq      = imask[2] & |(st & imask[1:0]);

	wire [1:0] op = cmd[1:0];
	wire       last = (len == 16'd1);

	always @(posedge clk) begin
		ram_req <= 0;
		old_cs  <= cpu_cs;
		if (reset) begin
			cmd <= 8'h10; imask <= 0; fix <= 0; st <= 0;
			c64a <= 0; c64r <= 0; reua <= 0; reur <= 0; len <= 16'hFFFF; lenr <= 16'hFFFF;
			dma_req <= 0; we_r <= 0; ram_we <= 0; state <= S_IDLE; cpu_din <= 8'hFF;
		end else begin
			// registers, once per CPU access, not during a transfer
			if (cpu_cs && !old_cs && !dma_req) begin
				if (cpu_we)
					case (cpu_addr)
						1:  cmd <= cpu_dout;
						2:  begin c64a[7:0]   <= cpu_dout; c64r[7:0]   <= cpu_dout; end
						3:  begin c64a[15:8]  <= cpu_dout; c64r[15:8]  <= cpu_dout; end
						4:  begin reua[7:0]   <= cpu_dout; reur[7:0]   <= cpu_dout; end
						5:  begin reua[15:8]  <= cpu_dout; reur[15:8]  <= cpu_dout; end
						6:  begin reua[18:16] <= cpu_dout[2:0]; reur[18:16] <= cpu_dout[2:0]; end
						7:  begin len[7:0]    <= cpu_dout; lenr[7:0]   <= cpu_dout; end
						8:  begin len[15:8]   <= cpu_dout; lenr[15:8]  <= cpu_dout; end
						9:  imask <= cpu_dout[7:5];
						10: fix   <= cpu_dout[7:6];
						default: ;
					endcase
				else begin
					case (cpu_addr)
						0:  begin cpu_din <= {irq, st, 5'b10000}; st <= 0; end
						1:  cpu_din <= cmd;
						2:  cpu_din <= c64a[7:0];
						3:  cpu_din <= c64a[15:8];
						4:  cpu_din <= reua[7:0];
						5:  cpu_din <= reua[15:8];
						6:  cpu_din <= {5'b11111, reua[18:16]};
						7:  cpu_din <= len[7:0];
						8:  cpu_din <= len[15:8];
						9:  cpu_din <= {imask, 5'b11111};
						10: cpu_din <= {fix, 6'b111111};
						default: cpu_din <= 8'hFF;
					endcase
				end
			end

			case (state)
			S_IDLE:
				if (cmd[7] & (cmd[4] | ff00_wr)) begin
					dma_req <= 1;
					step    <= 0;
					// fetch starts on the REU side, the others on the C64 side
					state   <= (op == 1) ? S_RAM : S_C64;
				end

			// C64 side: read (stash, swap / verify first half) or write
			// (fetch, swap second half), one bus cycle
			S_C64: begin
				cnt <= 0;
				if (!dma_cycle) begin
					dma_addr <= c64a;
					dma_dout <= d0;
					we_r     <= (op == 1) | (op == 2 & step[0]);
					state    <= S_WAIT;
				end
			end
			S_WAIT:                                 // the bus cycle
				if (dma_cycle) begin
					cnt <= cnt + 1'd1;
					if (&cnt) begin
						dma_addr <= 0;
						we_r     <= 0;
						if (!we_r) d0 <= dma_din;   // a read: the C64 byte
						if (op == 1 | (op == 2 & step[0])) state <= S_NEXT;
						else state <= S_RAM;
					end
				end

			// REU side: write (stash, swap) or read (fetch, swap, verify)
			S_RAM:
				if (!ram_req && !step[1]) begin
					ram_we   <= (op == 0);
					ram_dout <= d0;
					ram_req  <= 1;
					step[1]  <= 1;
				end else if (ram_done) begin
					step[1] <= 0;
					ram_we  <= 0;
					if (!ram_we) d0 <= ram_din;     // a read: the REU byte
					if (op == 2 && !step[0]) begin  // swap: now the C64 byte
						step[0]  <= 1;              // to the REU
						ram_we   <= 1;
						ram_dout <= d0;
						ram_req  <= 1;
						step[1]  <= 1;
					end else if (op == 1 || op == 2) begin
						state <= S_C64;             // REU byte to the C64
					end else begin
						if (op == 3 && ram_din != d0) st[0] <= 1;   // verify error
						state <= S_NEXT;
					end
				end

			S_NEXT: begin
				step <= 0;
				if (!fix[1]) c64a <= c64a + 1'd1;
				if (!fix[0]) reua <= reua + 1'd1;
				if (last || st[0]) begin
					if (cmd[5]) begin c64a <= c64r; reua <= reur; len <= lenr; end
					else len <= 16'd1;
					st[1]   <= 1;                   // end of block
					cmd[7]  <= 0;
					cmd[4]  <= 1;
					dma_req <= 0;
					state   <= S_IDLE;
				end else begin
					len   <= len - 1'd1;
					state <= (op == 1) ? S_RAM : S_C64;
				end
			end
			default: state <= S_IDLE;
			endcase
		end
	end
endmodule
