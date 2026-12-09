#!/usr/bin/env bash
# Локальная диктовка: микрофон → whisper.cpp → текст в буфер обмена. Звук не уходит с машины.
#   dictate.sh toggle  — начать запись или остановить и распознать (горячая клавиша в Hammerspoon)
#   dictate.sh start   — начать запись в фоне, печатает «recording»
#   dictate.sh record  — запись на переднем плане, в stderr индикатор уровня sox (для Hammerspoon)
#   dictate.sh stop    — остановить, распознать, положить текст в буфер и напечатать
#   dictate.sh cancel  — остановить без распознавания
#   dictate.sh file X  — распознать готовый файл X (wav/aiff/mp3), буфер не трогает
#   dictate.sh tokens  — сколько токенов занимает словарь (лимит модели 224)
# Модель лежит в ~/.local/share/whisper, её скачивает install.sh.
# Словарь терминов и стиль — prompt.local.txt рядом со скриптом (свой, не в git), иначе общий prompt.txt.
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" # Hammerspoon запускает без PATH из zsh
export LANG="${LANG:-en_US.UTF-8}" # без LANG pbcopy читает UTF-8 как Mac Cyrillic — в буфер попадают крокозябры

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODELS="$HOME/.local/share/whisper"
MODEL="${DICTATE_MODEL:-$MODELS/ggml-large-v3-turbo-q5_0.bin}"
LANGUAGE="${DICTATE_LANG:-ru}"
STATE="$HOME/Library/Caches/dictate"
PID="$STATE/rec.pid"
WAV="$STATE/rec.wav"

main() {
  case "${1:-toggle}" in
    toggle) if recording; then stop; else start; fi ;;
    start) start ;;
    record) record ;;
    stop) stop ;;
    cancel) cancel ;;
    file) transcribe "${2:?укажи файл}" && echo ;;
    tokens) tokens ;;
    *) sed -n '2,11p' "$0"; exit 1 ;;
  esac
}

# Страховка от забытой записи: rec сам останавливается через MAX_REC_SEC, даже если Hammerspoon
# завис (обычно его раньше останавливает Hammerspoon — на 5:00)
MAX_REC_SEC=330

start() {
  prepare
  nohup rec -q -c 1 -r 16000 -b 16 "$WAV" trim 0 "$MAX_REC_SEC" </dev/null >/dev/null 2>"$STATE/rec.log" &
  echo $! >"$PID"
  echo recording
}

# exec сохраняет PID, поэтому stop/cancel останавливают rec так же, как в фоновом режиме
record() {
  prepare
  echo $$ >"$PID"
  exec rec -S -c 1 -r 16000 -b 16 "$WAV" trim 0 "$MAX_REC_SEC" </dev/null
}

stop() {
  [[ -f "$PID" ]] || die "запись не идёт" # rec мог уже остановиться сам по MAX_REC_SEC
  halt_rec
  local text
  text="$(transcribe "$WAV")"
  [[ -n "$text" ]] || die "речь не распознана"
  printf '%s' "$text" | pbcopy
  printf '%s\n' "$text"
}

cancel() {
  [[ -f "$PID" ]] || die "запись не идёт"
  halt_rec
  rm -f "$WAV"
}

# Без речи whisper выдумывает фразы из субтитров («Продолжение следует», «Подпишись на канал»),
# поэтому сначала speechgate.py: есть ли речь и где. Silero VAD для этого не годится —
# шёпот он вырезает целиком. Нет речи — пустой вывод, whisper не запускается.
transcribe() {
  [[ -f "$1" ]] || die "нет файла $1"
  local raw="$STATE/raw.wav" input="$STATE/input.wav" span code=0
  mkdir -p "$STATE"
  sox "$1" -r 16000 -c 1 -b 16 "$raw"
  span="$(python3 -I "$DIR/speechgate.py" "$raw")" || code=$?
  ((code == 3)) && return 0
  ((code == 0)) || die "speechgate.py упал с кодом $code"
  # Только участок речи, громкость до -1 дБ: тихую речь и шёпот whisper разбирает хуже
  sox "$raw" "$input" trim "${span% *}" "=${span#* }" norm -1
  # Whisper разбирает звук кусками по 30 с; без --carry-initial-prompt словарь попадает только в первый,
  # и термины дальше 30-й секунды выходят кириллицей
  whisper-cli -m "$MODEL" -f "$input" -l "$LANGUAGE" -nt -np --prompt "$(prompt)" --carry-initial-prompt \
    2>"$STATE/whisper.log" |
    tr '\n' ' ' | drop_hallucinations | emojify | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//'
}

# «смайлик огонь» → 🔥 (emoji.py, словарь emoji.txt + названия из панели эмодзи macOS).
# Python запускается только если команда вообще прозвучала: его старт — лишние 0,1 с на каждую диктовку.
# Без grep -i: в окружении Hammerspoon нет локали, и регистр кириллицы он не сравнит
emojify() {
  local text
  text="$(cat)"
  if grep -qE '[Сс]майл|[Ээ]мод[зж]' <<<"$text"; then
    printf '%s' "$text" | python3 -I "$DIR/emoji.py"
  else
    printf '%s' "$text"
  fi
}

# Второй рубеж: известные выдумки whisper на паузах — титры и призывы с YouTube
drop_hallucinations() {
  perl -CSD -Mutf8 -pe '
    s/(Редактор субтитров|Субтитры (сделал|делал|создавал)|Корректор [[:upper:]]\.).*$//i;
    s/[^.!?]*(Продолжение следует|Спасибо за просмотр|Подпи(шись|сывайтесь) на канал|Ставьте лайк)[^.!?]*[.!?…]*//gi'
}

tokens() {
  local tok="$MODELS/multilingual.tiktoken"
  if [[ ! -f "$tok" ]]; then
    curl -fsSL -o "$tok.part" https://raw.githubusercontent.com/openai/whisper/main/whisper/assets/multilingual.tiktoken
    mv "$tok.part" "$tok"
  fi
  echo "словарь: $(prompt_file)"
  uvx -q --with tiktoken python -I "$DIR/count_tokens.py" "$tok" "$(prompt_file)"
}

# Свой словарь prompt.local.txt (в .gitignore) важнее общего prompt.txt из репозитория
prompt_file() {
  if [[ -f "$DIR/prompt.local.txt" ]]; then echo "$DIR/prompt.local.txt"; else echo "$DIR/prompt.txt"; fi
}

# Подсказка для whisper без строк-комментариев
prompt() {
  grep -v '^[[:space:]]*#' "$(prompt_file)" | tr '\n' ' '
}

# 16 кГц, моно, 16 бит — формат, который ждёт whisper; задаётся в вызовах rec
prepare() {
  recording && die "запись уже идёт"
  [[ -f "$MODEL" ]] || die "нет модели $MODEL — запусти install.sh"
  mkdir -p "$STATE"
  rm -f "$WAV"
}

recording() {
  [[ -f "$PID" ]] && kill -0 "$(cat "$PID")" 2>/dev/null
}

# sox по SIGINT дописывает заголовок wav и выходит; ждём, пока файл закроется
halt_rec() {
  local pid
  pid="$(cat "$PID")"
  kill -INT "$pid" 2>/dev/null || true # уже вышел сам — не ошибка
  while kill -0 "$pid" 2>/dev/null; do sleep 0.05; done
  rm -f "$PID"
}

die() {
  echo "$*" >&2
  exit 1
}

main "$@"
