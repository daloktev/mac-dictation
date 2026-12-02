# Смайлики голосом: в распознанном тексте «смайлик <название>» заменяется на смайлик.
#   python3 -I emoji.py < текст > текст
# Названия: сначала короткие из emoji.txt, затем полные из панели эмодзи macOS (AppleName.strings).
# Whisper пишет команду по-разному («Смайлик, спасибо», «Смайлик-единорог», «смайлик праздник»),
# поэтому между словами допускаются запятые и дефисы, регистр не важен. Сравнение сначала точное,
# потом терпимое к окончаниям («флаг Японии» → «флаг: Япония»). Неизвестное название остаётся текстом.
# Любая ошибка — текст проходит как есть: смайлики не должны ломать диктовку.
import os
import plistlib
import re
import sys

DIR = os.path.dirname(os.path.abspath(__file__))
APPLE_NAMES = "/System/Library/PrivateFrameworks/CoreEmoji.framework/Versions/A/Resources/ru.lproj/AppleName.strings"
MAX_WORDS = 10  # самое длинное название, которое имеет смысл ловить
TRIGGER = re.compile(r"(смайлик|смайл|эмодзи|эмоджи|эмодз|эмодж)(\w*)", re.IGNORECASE)
# Хвост после «смайлик» в том же слове: окончание («смайлики», «смайликом») или прилипшее короткое
# название — whisper склеивает «смайлик ой» в «смайликой»
ENDINGS = {"", "а", "у", "е", "и", "ы", "ом", "ов", "ам", "ами", "ах"}
WORD = re.compile(r"[\s,:\-—]*([\w]+)")  # следующее слово названия; . ! ? ; его обрывают


def norm(text):
    text = text.lower().replace("ё", "е")
    return re.findall(r"\w+", text)


def load_names():
    entries = []  # (слова названия, смайлик, приоритет)
    with open(os.path.join(DIR, "emoji.txt"), encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            emoji, _, names = line.partition(" ")
            for name in names.split("|"):
                if norm(name):
                    entries.append((tuple(norm(name)), emoji, 0))
    if os.path.exists(APPLE_NAMES):
        with open(APPLE_NAMES, "rb") as f:
            for emoji, name in plistlib.load(f).items():
                words = norm(name)
                if 0 < len(words) <= MAX_WORDS:
                    entries.append((tuple(words), emoji, 1))
    return entries


def same(a, b, fuzzy):
    if a == b:
        return True
    if not fuzzy or len(a) < 5 or len(b) < 5 or abs(len(a) - len(b)) > 2:
        return False
    k = min(len(a), len(b)) - 2
    return a[:k] == b[:k]


def find(entries, words):
    # Длинные названия раньше коротких; на каждой длине — сначала точно, потом с окончаниями;
    # внутри — сначала короткие названия из emoji.txt
    for n in range(min(len(words), MAX_WORDS), 0, -1):
        cand = words[:n]
        for fuzzy in (False, True):
            hits = [e for e in entries if len(e[0]) == n and all(same(a, b, fuzzy) for a, b in zip(e[0], cand))]
            if hits:
                return n, min(hits, key=lambda e: e[2])[1]
    return 0, None


def replace(text, entries):
    out, pos = [], 0
    for m in TRIGGER.finditer(text):
        if m.start() < pos:
            continue
        # Слова после триггера с их концами в тексте; прилипший хвост — первое слово названия
        words, ends, at = [], [], m.end()
        tail = m.group(2).lower()
        if tail not in ENDINGS:
            words.append(tail.replace("ё", "е"))
            ends.append(m.end())
        while len(words) < MAX_WORDS:
            w = WORD.match(text, at)
            if not w:
                break
            words.append(w.group(1).lower().replace("ё", "е"))
            ends.append(w.end())
            at = w.end()
        n, emoji = find(entries, words)
        if not emoji:
            continue
        start = m.start()
        while start > pos and text[start - 1] in " ,":  # запятая и пробел перед командой
            start -= 1
        end = ends[n - 1]
        if end < len(text) and text[end] in ".,":  # точка или запятая, которую whisper поставил после
            end += 1
        sep = " " if start > 0 else ""
        out.append(text[pos:start] + sep + emoji)
        pos = end
    out.append(text[pos:])
    return re.sub(r"[ ]{2,}", " ", "".join(out)).strip()


def main():
    text = sys.stdin.read()
    try:
        if TRIGGER.search(text):
            text = replace(text, load_names())
    except Exception as e:  # noqa: BLE001 — смайлики не должны ломать диктовку
        print(f"emoji.py: {e}", file=sys.stderr)
    sys.stdout.write(text)


if __name__ == "__main__":
    main()
