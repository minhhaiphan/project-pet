#!/bin/zsh
# Cài (hoặc cập nhật) app Pet dự án, pet nổi trên desktop, vào ~/Applications rồi mở nó.
#
#   curl -fsSL https://raw.githubusercontent.com/minhhaiphan/project-pet/main/desktop/install.sh | zsh
#
# Hoặc từ bản clone của repo: zsh desktop/install.sh
# App được build ngay trên máy bạn từ mã nguồn, nên không cần chữ ký của Apple.
set -euo pipefail

repo=${PROJECT_PET_REPO:-minhhaiphan/project-pet}
ref=${PROJECT_PET_REF:-main}

if [[ $(uname) != Darwin ]]; then
  echo "Pet dự án chỉ chạy trên macOS." >&2
  exit 1
fi
macos=$(sw_vers -productVersion)
if (( ${macos%%.*} < 14 )); then
  echo "Cần macOS 14 trở lên (máy đang chạy $macos)." >&2
  exit 1
fi
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Cần Xcode Command Line Tools để build app." >&2
  echo "Chạy: xcode-select --install   rồi chạy lại lệnh cài này." >&2
  exit 1
fi

here=${0:A:h}
if [[ -f "$here/main.swift" && -f "$here/build.sh" ]]; then
  src=$here # run from a clone
else
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  echo "Tải mã nguồn $repo ($ref)…"
  curl -fsSL "https://codeload.github.com/$repo/tar.gz/$ref" | tar -xz -C "$tmp" --strip-components=1
  src=$tmp/desktop
fi

echo "Build app (mất khoảng một phút)…"
pkill -x ProjectPet 2>/dev/null || true
app=$(zsh "$src/build.sh" "$HOME/Applications")
open "$app"
echo "Đã cài: $app"
echo "Pet đọc dữ liệu từ plugin project-pet trong Claude Desktop; cài plugin nếu chưa có (xem README)."
