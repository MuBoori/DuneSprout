let code_points = [0x2024; 0x2025; 0x2026; 0xFE52; 0xFF0E; 0x2215; 0x2044; 0xFF0F; 0x29F5; 0xFE68; 0xFF3C; 0xFE30;
                   0xFE19]

let utf8 = List.map (fun c ->
  let b = Buffer.create 3 in
  Buffer.add_utf_8_uchar b (Uchar.of_int c); Buffer.contents b) code_points
