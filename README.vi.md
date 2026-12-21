# Pet dự án

Một con pet theo dõi mọi session Claude Code bạn đang chạy song song trong Claude Desktop: session nào cần bạn, đang chạy, vừa xong, đang có subagent nào làm việc, model nào tốn token, và còn bao nhiêu hạn mức usage. Pet ở ngay trong Claude, và có thêm một con pet nổi trên desktop macOS.

[English](README.md)

![Bảng danh sách và pet nổi trên desktop](docs/screenshot.png)

## Tính năng

- **Mọi session ở một chỗ**: Cần bạn, Đang chạy, Vừa xong, Đang rảnh, có lùi dòng cho session con. Bấm một dòng để mở đúng session đó.
- **Con nhỏ cho mỗi subagent**: session nào tạo subagent thì có thêm một con pet nhỏ làm việc cạnh pet chính, và dòng của session đó đếm số subagent, cho đến khi chúng xong.
- **Usage luôn hiện**: hạn mức 5 giờ, tuần và Fable ngay dưới chân pet, không cần bấm.
- **Nhắc model tốn token**: đánh dấu session chạy Opus hoặc Fable, và đổi nhanh sang Sonnet ngay trong khung Pet dự án.
- **Thông báo macOS** khi một session cần bạn hoặc vừa chạy xong.
- **Hỏi pet và tạo phiên mới** ngay từ bảng trên desktop.
- **4 loại pet**: Gấu cam, Mèo xám, Slime xanh, Cua cam.
- **Tiếng Việt và tiếng Anh**, chọn trong cài đặt.

![Các subagent làm việc cạnh pet, và được đếm trên dòng của session](docs/subagents.png)

![Bốn loại pet ở các trạng thái ngủ, bận, vui, cần bạn](docs/species.png)

## Yêu cầu

- macOS 14 trở lên.
- **Claude Desktop, tab Code.** Plugin đọc danh sách session qua công cụ quản lý session của app Claude Desktop. Trong Claude Code chạy ở terminal không có công cụ này, nên pet chỉ báo lỗi. Pet không thấy được Cowork và các cuộc chat thường.
- Muốn có pet nổi trên desktop: Xcode Command Line Tools (để build app ngay trên máy). Cài bằng `xcode-select --install`.

## Cài đặt

### 1. Plugin (bắt buộc)

Trong Claude Desktop: bấm **+** cạnh ô nhập, chọn **Plugins**, **Add marketplace**, nhập `minhhaiphan/project-pet`, rồi **Add plugin** `project-pet`.

Hoặc gõ ở ô nhập của một session Claude Code:

```
/plugin install project-pet --marketplace minhhaiphan/project-pet
```

Hoặc từ Terminal:

```bash
claude plugin install project-pet --marketplace minhhaiphan/project-pet
```

Trả lời `y` khi được hỏi có thêm marketplace không, rồi chọn phạm vi user.

Sau đó mở một session mới trong tab Code. Session đầu tiên nạp plugin trở thành **nhà** của pet: nó đọc trạng thái mọi session mỗi 5 giây, và khung "Pet dự án" mở ở đó. Gõ `/pet` để mở lại khung, hoặc `/pet home` để chuyển nhà sang session khác. Nếu session nhà dừng, một session khác có plugin sẽ tiếp quản sau khoảng một phút.

### 2. Pet nổi trên desktop (tuỳ chọn)

Chạy một dòng trong Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/minhhaiphan/project-pet/main/desktop/install.sh | zsh
```

Hoặc, từ bản clone của repo: `zsh desktop/install.sh`.

Script tải mã nguồn, build app cho cả chip Apple lẫn Intel, cài vào `~/Applications/ProjectPet.app`, rồi mở app. Lần sau tìm bằng Spotlight, gõ "ProjectPet". Bật **Mở cùng máy** trong bảng để pet tự chạy khi khởi động máy. Chạy lại lệnh trên để cập nhật.

App được build ngay trên máy bạn vì nó chưa có chữ ký Developer ID của Apple. Một file `.app` tải sẵn về sẽ bị macOS chặn mở, còn app tự build thì không.

## Cách dùng pet nổi

- **Bấm vào pet**: mở bảng danh sách. Bấm một dòng để mở session đó trong Claude.
- **Kéo pet** để đặt ở chỗ khác. **Chuột phải**: mở chat với pet, chọn pet, đổi ngôn ngữ, đưa pet về góc màn hình, bật/tắt icon trên Dock, thoát.
- **Icon trên Dock**: bấm để đưa pet lên trên cùng và mở bảng danh sách, chuột phải để có các thao tác nhanh. Số trên icon là số session đang chờ bạn.
- **Hỏi pet**: gõ câu hỏi rồi Enter (⌥Enter để xuống dòng). Tin được gửi vào phiên **Chat với pet** riêng của pet, tạo ở lần dùng đầu với model rẻ (mặc định Sonnet), không bao giờ lọt vào session dự án của bạn. Bấm **Xem trả lời** để mở phiên đó.
- **Phiên mới**: mô tả việc (ghi kèm thư mục nếu cần). Pet tạo một session mới cho việc đó, và session này hiện trong danh sách.
- **Cài đặt**: menu ⚙︎ ở cuối bảng để đổi pet, ngôn ngữ và bật/tắt icon trên Dock.

## Ngôn ngữ

Pet có tiếng Việt và tiếng Anh. Mặc định là **Tự động**: theo ngôn ngữ của macOS. Đổi ở một trong các chỗ sau, chỗ này đổi thì chỗ kia theo:

- Bảng trên desktop: **⚙︎ Cài đặt → Ngôn ngữ**, hoặc chuột phải vào pet → **Ngôn ngữ / Language**.
- Khung Pet dự án trong Claude: nút chọn ngôn ngữ cạnh nút bật tắt thông báo.
- Gõ `/pet lang vi`, `/pet lang en` hoặc `/pet lang auto` ở một session.

## Cách hoạt động

- Session nhà gọi công cụ quản lý session của Claude Desktop mỗi 5 giây, rồi ghi kết quả vào `~/.claude/project-pet/status.json`.
- Mỗi session có plugin ghi các subagent đang chạy của mình vào `~/.claude/project-pet/agents/`.
- App desktop chỉ đọc các file đó. Khi bạn bấm Hỏi pet hay Phiên mới, app ghi một file yêu cầu vào `~/.claude/project-pet/inbox/`, và session nhà chuyển nó tới phiên chat của pet trong vài giây.

### Thư mục cấu hình khác

Nếu bạn để thư mục cấu hình của Claude ở chỗ khác `~/.claude`, chỉ cho app biết:

```bash
defaults write local.projectpet.app dataDir /đường/dẫn/thư-mục-cấu-hình/project-pet
```

## Quyền riêng tư

Pet không có server và không gửi gì ra ngoài máy. Các file trong `~/.claude/project-pet` chứa tên session, tên thư mục, model và hạn mức usage của bạn. Xoá thư mục đó là xoá hết.

## Gỡ cài đặt

1. Chuột phải vào pet, chọn **Thoát Pet dự án**, rồi xoá `~/Applications/ProjectPet.app`.
2. Gỡ plugin: `/plugin uninstall project-pet`, hoặc trong **+ → Plugins** của Claude Desktop.
3. Xoá dữ liệu nếu muốn: `rm -rf ~/.claude/project-pet` và `defaults delete local.projectpet.app`.

## Phát triển

- Plugin: `hooks/register.tsx`. Kiểm tra bằng `claude plugin validate .` và `claude plugin test .`.
- Chạy plugin từ thư mục khi đang sửa: `claude --plugin-dir .`.
- App: `desktop/main.swift`, build bằng `zsh desktop/build.sh [thư-mục-đích]`. Muốn build nhanh cho một loại chip: `ARCHS=arm64 zsh desktop/build.sh`.
- `ProjectPet --snapshot out.png [--dark] [--data-dir thư-mục] [--lang vi|en]` vẽ toàn bộ giao diện ra ảnh, tiện để xem thay đổi.

## Lưu ý

Đây là dự án cá nhân, không liên quan và không được Anthropic bảo trợ. "Claude" là thương hiệu của Anthropic.

## Giấy phép

[MIT](LICENSE)
