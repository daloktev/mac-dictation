#!/usr/bin/env bash
# Установка диктовки: всё нужное — в этой папке.
#   ./install.sh            — поставить или обновить, повторный запуск ничего не ломает
#   ./install.sh --dry-run  — только показать, что будет сделано
# Что делает: brew-пакеты whisper.cpp, sox, Hammerspoon → модель whisper (~570 МБ) →
# строка dofile(".../dictation.lua") в ~/.hammerspoon/init.lua → запуск Hammerspoon.
# Разрешения macOS (микрофон, Accessibility) выдаются руками — в конце подсказка.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODEL="$HOME/.local/share/whisper/ggml-large-v3-turbo-q5_0.bin"
MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin"
HS_INIT="$HOME/.hammerspoon/init.lua"
DRY=0
[[ "${1:-}" == "--dry-run" ]] && DRY=1

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
run() { if ((DRY)); then printf '    [dry-run] %s\n' "$*"; else "$@"; fi; }

[[ "$(uname)" == "Darwin" ]] || { echo "Только для macOS"; exit 1; }
command -v brew >/dev/null || { echo "Нужен Homebrew: https://brew.sh"; exit 1; }
# python3 нужен детектору речи; без Command Line Tools macOS предложит их поставить
python3 -c 'pass' 2>/dev/null || { echo "Нужен python3: xcode-select --install"; exit 1; }

log "Пакеты"
for f in whisper.cpp sox; do
  if brew list --formula "$f" >/dev/null 2>&1; then echo "    ok    $f"; else run brew install "$f"; fi
done
if [[ -d /Applications/Hammerspoon.app ]]; then echo "    ok    Hammerspoon"; else run brew install --cask hammerspoon; fi

log "Модель whisper"
if [[ -f "$MODEL" ]]; then
  echo "    ok    $MODEL"
else
  run mkdir -p "$(dirname "$MODEL")"
  run curl -fL --retry 5 -C - -o "$MODEL.part" "$MODEL_URL"
  run mv "$MODEL.part" "$MODEL"
fi

log "Подключение к Hammerspoon"
line="dofile(\"$DIR/dictation.lua\") -- диктовка"
if [[ -f "$HS_INIT" ]] && grep -q 'dictation\.lua' "$HS_INIT"; then
  echo "    ok    $HS_INIT уже подключает диктовку"
else
  run mkdir -p "$(dirname "$HS_INIT")"
  # Дописываем, а не заменяем: у человека может быть свой конфиг Hammerspoon
  if ((DRY)); then echo "    [dry-run] дописать в $HS_INIT: $line"; else printf '\n%s\n' "$line" >>"$HS_INIT"; fi
  echo "    add   $HS_INIT"
fi

log "Запуск Hammerspoon"
if pgrep -xq Hammerspoon; then
  run killall Hammerspoon
  run sleep 1
fi
run open -a Hammerspoon

cat <<EOF

Осталось руками:
  1. Нажать ⌃⌥D — macOS спросит доступ к микрофону для Hammerspoon, разрешить.
  2. Для автовставки: настройки Hammerspoon → Enable Accessibility → включить Hammerspoon,
     затем перезапустить Hammerspoon (без перезапуска доступ не виден).
  3. Свои термины — в $DIR/prompt.local.txt (формат как у prompt.txt, в git не попадает).

Пользоваться: клавиша микрофона (F5) или ⌃⌥D, говорить после звука Tink.
Подробно — $DIR/README.md
EOF
