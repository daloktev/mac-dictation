# Считает токены словаря (prompt.local.txt или prompt.txt) токенизатором whisper (multilingual): модель видит только 224.
# Запуск: dictate.sh tokens
import sys, tiktoken
from tiktoken.load import load_tiktoken_bpe
ranks = load_tiktoken_bpe(sys.argv[1])
enc = tiktoken.Encoding(name="whisper-ml", explicit_n_vocab=len(ranks), mergeable_ranks=ranks, special_tokens={},
    pat_str=r"""'s|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+""")
lines = [l.rstrip("\n") for l in open(sys.argv[2], encoding="utf-8") if not l.lstrip().startswith("#")]
total = len(enc.encode(" " + " ".join(lines)))
for l in lines: print(f"{len(enc.encode(' ' + l)):4d}  {l[:70]}")
print(f"итого {total} из 224" + ("  — НЕ ВЛЕЗАЕТ, начало отбросится" if total > 224 else ""))
