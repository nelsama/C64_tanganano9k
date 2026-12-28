// c64_pad.v : Sega Genesis 3/6 button pad (or Atari stick) as C64 joystick
// and keys, plus a small on-screen keyboard. Written small (the chip is full).
//   B fire   C second button (POTX)   A up (jump)
//   Start SPACE   Y RETURN   Y+Start RUN/STOP
//   Z open / close the keyboard (one cell: F1 F3 F5 F7 1 2 Y N): left and
//   right choose, B types.   X held 0.4 s: menu (as S1).
//   Y+Z held 2 s: leave the core.
// SELECT is pulsed in a burst every 2^17 clocks (4.2 ms at 31.5 MHz); every
// input is sampled once per burst, which also debounces it.
// Pins active low, outputs active high.
module c64_pad(
  input            clk,
  input            pin_up, pin_down, pin_left, pin_right, pin_6, pin_9,
  output reg       sel = 1'b1,
  // keyboard of the serial terminal, merged with the pad's keys
  input      [5:0] ukey,
  input            uon, ushift,
  output reg [5:0] kcode,
  output           kon, kshift,
  output     [4:0] joy,               // fire right left down up
  output           fire2,
  output           menu, leave,
  output           tick,              // one clock per burst
  output reg       kb_open = 1'b0,
  output reg [2:0] kb_idx = 3'd0
);
  reg [5:0]  d = 0;                   // sampled long after SELECT changes
  reg [16:0] t = 0;
  reg [3:0]  dir = 0;                 // right left down up
  reg [3:2]  old = 0;
  reg        b = 0, c = 0, a = 0, zold = 0, start = 0;
  reg        six = 0, x = 0, y = 0, z = 0;
  reg [9:0]  hold = 0;                // bursts with X or Y+Z
  wire [7:0] step = t[16:9];
  wire       in_burst = step[7:3] == 0;
  wire       yz = y && z;

  assign menu  = x && (hold[9:7] != 0 || &hold[6:5]);                  // 96
  assign leave = yz && hold[9];                                          // 512

  assign tick = &t;

  always @(posedge clk) begin
    d   <= ~{pin_9, pin_6, pin_right, pin_left, pin_down, pin_up};
    t   <= t + 1'b1;
    sel <= !(in_burst && step[0]);    // low in steps 1, 3, 5, 7
    if (&t[8:0] && in_burst) case (step[2:0])
      3'd0: {c, b, dir} <= d;
      3'd1: begin
        a     <= d[2] && d[3] && d[4];
        start <= d[2] && d[3] && d[5];
      end
      3'd5: six <= &d[3:0];
      3'd6: begin                     // pins up, down, left = Z, Y, X
        z <= six && d[0];
        y <= six && d[1];
        x <= six && d[2];
      end
      default: ;
    endcase
    if (tick) begin                    // once per burst
      if (!(x || yz)) hold <= 0;
      else if (!hold[9]) hold <= hold + 1'b1;
      old  <= dir[3:2];
      zold <= z;
      if (x) kb_open <= 1'b0;
      else if (z && !zold) kb_open <= !kb_open;
      if (kb_open) begin
        if (dir[3] && !old[3]) kb_idx <= kb_idx + 1'b1;      // right
        if (dir[2] && !old[2]) kb_idx <= kb_idx - 1'b1;      // left
      end
    end
  end

  assign joy = kb_open ? 5'd0 : {b, dir[3], dir[2], dir[1], dir[0] | a};
  assign fire2 = c && !kb_open;

  // matrix column & row
  wire typed = kb_open && b;
  wire pkey  = typed || start || y;
  always @* begin
    if (typed) case (kb_idx)
      3'd0: kcode = 6'o04;            // F1
      3'd1: kcode = 6'o05;            // F3
      3'd2: kcode = 6'o06;            // F5
      3'd3: kcode = 6'o03;            // F7
      3'd4: kcode = 6'o70;            // 1
      3'd5: kcode = 6'o73;            // 2
      3'd6: kcode = 6'o31;            // Y
      3'd7: kcode = 6'o47;            // N
    endcase
    else if (start && y) kcode = 6'o77;   // RUN/STOP
    else if (start)      kcode = 6'o74;   // SPACE
    else if (y)          kcode = 6'o01;   // RETURN
    else                 kcode = ukey;
  end
  assign kon    = pkey || uon;
  assign kshift = ushift && !pkey;
endmodule
