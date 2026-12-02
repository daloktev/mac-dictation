# Детектор речи для диктовки: есть ли в записи речь и где она.
# Silero VAD шёпот за речь не считает и вырезает целиком, поэтому здесь своя проверка:
# речь — кадры заметно громче фонового шума этой же записи. Шёпот на 20–30 дБ выше фона,
# а чистый шум или случайное нажатие ровные по громкости и речи не дают.
#   python3 -I speechgate.py in.wav  → «START END» в секундах (участок речи с запасом)
#                                      или код выхода 3, если речи нет
import array
import math
import sys
import wave

FRAME_SEC = 0.03
ABOVE_FLOOR_DB = 12  # кадр речи громче фона хотя бы на столько
MIN_SPEECH_SEC = 0.3  # меньше — считаем, что речи нет
ABS_MIN_DB = -65  # совсем тихие кадры не речь при любом фоне
PAD_SEC = 0.35


def main():
    with wave.open(sys.argv[1], "rb") as w:
        rate, width, channels = w.getframerate(), w.getsampwidth(), w.getnchannels()
        if width != 2 or channels != 1:
            sys.exit(f"нужен wav 16 бит моно, а не {width * 8} бит / {channels} кан.")
        samples = array.array("h", w.readframes(w.getnframes()))
    n = int(rate * FRAME_SEC)
    db = []
    for i in range(0, len(samples) - n + 1, n):
        frame = samples[i:i + n]
        rms = math.sqrt(sum(s * s for s in frame) / n) / 32768
        db.append(20 * math.log10(rms + 1e-9))
    if not db:
        sys.exit(3)
    floor = sorted(db)[len(db) // 10]  # 10-й перцентиль — фон комнаты
    speech = [i for i, d in enumerate(db) if d > floor + ABOVE_FLOOR_DB and d > ABS_MIN_DB]
    if len(speech) * FRAME_SEC < MIN_SPEECH_SEC:
        sys.exit(3)
    total = len(samples) / rate
    start = max(0.0, speech[0] * FRAME_SEC - PAD_SEC)
    end = min(total, (speech[-1] + 1) * FRAME_SEC + PAD_SEC)
    # Вниз до сотых: округление вверх выводит конец за пределы записи, и sox trim ругается
    print(f"{math.floor(start * 100) / 100:.2f} {math.floor(end * 100) / 100:.2f}")


if __name__ == "__main__":
    main()
