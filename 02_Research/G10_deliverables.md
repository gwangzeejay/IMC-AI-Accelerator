# G10 — Tile DW–PW hoàn chỉnh bằng RTL

Ngày: **22/12/2026**. Trạng thái: **G10_TILE_RTL_VERIFIED** trong phạm vi một tile
1×2 pixel × 64 kênh vào × 16 kênh ra. Đã mô phỏng RTL và place-and-route cho ECP5.
Chưa nạp lên board, chưa có macro SRAM-CIM, chưa đo năng lượng.

## 1. Có gì mới

Trước G10, MAC, requantize và controller checkpoint chỉ được kiểm riêng; phần tính DW–PW
nằm trong testbench. Nay toàn bộ tile là RTL tổng hợp được:

| Tệp (`04_RTL/g10`) | Vai trò |
|---|---|
| `recap_tile_dwpw.sv` | Tile: SRAM toán hạng, FSM DW → PW theo chunk, phục hồi, xuất kết quả |
| `recap_checkpoint_ctrl_ram.sv` | Controller viết lại cho block RAM; giữ nguyên định dạng NVM và thứ tự ghi của G4 |
| `recap_requantize_pipe.sv` | Requantize pipeline 6 tầng, cùng kết quả với lõi G4 |
| `recap_ram.sv` | RAM đồng bộ một cổng ghi, một cổng đọc |

MAC dùng lại nguyên `g4/recap_int8_mac.sv`. Sau mỗi lần mất nguồn, host nạp lại toán hạng
qua cổng `load_*` rồi phát `start`; tile tự quét NVM và chạy tiếp từ bản ghi mới nhất.

## 2. Kiểm chứng

Đợt chính: [tile-20261222](../10_Experiments/g10/tile-20261222/report.json).

| Nhóm | Số ca | Nội dung |
|---|---:|---|
| Cắt tại từng byte ghi | 3.108 | Mọi byte NVM của chính sách ghi nhiều nhất, byte đã bền vững hoặc chưa |
| Cắt theo chu kỳ | 720 | Thời điểm ngẫu nhiên, gồm cả giữa phép tính |
| Cắt hai lần | 720 | Có ca đổi chính sách sau khi khởi động lại |
| Trọn tầng DW–PW đầu của KWS | 600 | 300 tile phủ đủ 8.000 output; một lượt thường, một lượt có mất nguồn |
| Tensor ngẫu nhiên | 96 | 48 bộ trọng số/lượng tử hóa, gồm giá trị cực trị |
| Ma trận chính sách | 32 | SAVE_DW × KEEP_PS × chunk {1, 16, 24, 64} × stall |
| Ảnh NVM dựng sẵn và cấu hình sai | 34 | Hỏng CRC, bản ghi của model/input/tile khác, frontier mồ côi, tràn generation |
| **Tổng** | **5.310** | **0 sai lệch**, 5.276 lần mất nguồn, 7.119.002 byte ghi được đối chiếu |

- Byte ghi kỳ vọng do codec Python G4 sinh từ tensor chuẩn, không lấy từ RTL.
- Mọi RAM trên tile bị ghi đè bằng X khi mất nguồn, nên dùng nhầm dữ liệu cũ sẽ lộ ra.
- Requantize mới khớp lõi G4 trên 1.749.923 bộ toán hạng.
- [Kiểm tra đột biến](../10_Experiments/g10/mutants-20261222-v2/mutants.json): 12/12 lỗi cài cắm bị phát hiện.
  [Lượt đầu](../10_Experiments/g10/mutants-20261222/mutants.json) chỉ bắt 10/12. Lỗi bỏ qua định danh cho thấy
  thiếu ca bản ghi hợp lệ nhưng thuộc đối tượng khác (đã thêm); lỗi làm tròn cần chạy kèm bench requantize.

Đây là kiểm thử hữu hạn, không phải chứng minh hình thức.

## 3. Kết quả FPGA (ước lượng của công cụ)

[fpga-20261222](../10_Experiments/g10/fpga-20261222/fpga.json): Yosys + nextpnr, LFE5U-25F, speed grade 6.

| Chỉ số | Giá trị |
|---|---:|
| Fmax ba seed | 64,77 / 64,88 / 66,63 MHz (mục tiêu 50) |
| TRELLIS_COMB | 4.108 / 24.288 (17%) |
| Flip-flop | 1.431 / 24.288 (6%) |
| Block RAM DP16KD | 7 / 56 |
| DSP MULT18X18D | 6 / 28 |

Controller G4 đủ cỡ trước đây không xong bước kiểm generic trong 180 s; hai flow khác nhau nên đây
không phải phép so diện tích. Chân được đặt tự động, chưa ràng buộc timing I/O. Bản đầu đạt khoảng 47 MHz;
thêm một tầng thanh ghi trước bộ nhân đưa lên mức trên.

## 4. Số chu kỳ

NVM giả lập đáp ứng ngay, không tính thời gian nạp toán hạng. Mỗi lượt gồm 3.200 MAC và 1.025 byte quét boot.

| Chính sách | Chu kỳ | Byte ghi NVM | So với không lưu, cùng chunk |
|---|---:|---:|---:|
| Không lưu, chunk 64 | 7.463 | 158 | — |
| SAVE_DW, chunk 64 | 8.465 | 411 | +13% |
| Không lưu, chunk 16 | 8.135 | 158 | — |
| SAVE_DW, chunk 16 | 9.137 | 411 | +12% |
| KEEP_PS, chunk 16 | 11.141 | 917 | +37% |
| SAVE_DW + KEEP_PS, chunk 16 | 13.679 | 1.554 | +68% |

Lưu trạng thái tốn thêm đáng kể khi không mất nguồn, cùng chiều với G9. Với NVM nối tiếp thật, phần ghi
sẽ chiếm tỷ lệ lớn hơn. Không quy đổi các chu kỳ này thành joule.

## 5. Giới hạn

- MAC vô hướng, một phép mỗi chu kỳ; không phải SRAM-CIM và không đại diện cho hiệu năng CIM.
- Một tile cho một cửa sổ NVM. Chưa có bộ điều phối nhiều tile; host phải xóa cửa sổ khi đổi input.
- Kích thước tile là tham số lúc tổng hợp, mới kiểm một hình dạng. Padding do host chuẩn bị.
- NVM là mô hình byte với marker nguyên tử và ACK bền vững; chưa có SPI/FRAM.
- Trọn tầng được chạy bằng 300 lượt tile độc lập trong testbench, không phải một lượt liên tục.

## 6. Tái lập

```powershell
py -3.12 10_Experiments/verify_g10_tile.py --run-id my-tile
py -3.12 10_Experiments/verify_g10_tile.py --run-id my-mutants --mutants
py -3.12 10_Experiments/synth_g10_tile.py --run-id my-fpga
```

Lượt đầy đủ mất khoảng 8 phút trên máy 16 luồng; thêm `--quick` để chạy thử nhanh (không dùng làm bằng chứng).
