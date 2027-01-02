#!/usr/bin/env python3
"""The data of the Bulgarian voice's text step (app/Sources/Resources/BulgarianSounds), from two downloads:
  scripts/bulgarian-sounds.py <demo> <cmudict>
demo:    https://huggingface.co/spaces/monydochev/bgmtts3-fast-demo at a7919267f9e8157b58b8cc5f0ffd721c71bd1351
cmudict: https://github.com/cmusphinx/cmudict at 74790861f652b15e4ac49015a90074ad62a27690
The author's JavaScript is copied as it is. The word lists are packed with LZMA, which iOS unpacks itself."""
import gzip, lzma, re, shutil, sys
from pathlib import Path

demo, cmu = map(Path, sys.argv[1:3])
out = Path(__file__).resolve().parent.parent / "app/Sources/Resources/BulgarianSounds"
out.mkdir(parents=True, exist_ok=True)

# CMU's sounds in the signs the voice was taught with; a mark of stress stands right before its vowel.
SIGN = dict(zip("AA AE AH AO AW AY EH ER EY IH IY OW OY UH UW".split(), "ɑː æ ʌ ɔː aʊ aɪ ɛ ɜː eɪ ɪ iː oʊ ɔɪ ʊ uː".split()))
WEAK = {"AH": "ə", "ER": "ɚ", "IY": "i"}
SIGN.update(zip("B CH D DH F G HH JH K L M N NG P R S SH T TH V W Y Z ZH".split(), "b ʧ d ð f ɡ h ʤ k l m n ŋ p ɹ s ʃ t θ v w j z ʒ".split()))


def sounds(phones):
    o = ""
    for p in phones:
        sign, stress = p.rstrip("012"), p[-1]
        o += {"1": "ˈ", "2": "ˌ"}.get(stress, "") + (WEAK.get(sign, SIGN[sign]) if stress == "0" else SIGN[sign])
    return o


words = {}
for line in (cmu / "cmudict.dict").read_text().splitlines():
    word, phones = line.split("#")[0].split(" ", 1)
    if re.fullmatch(r"[a-z]+('[a-z]+)*", word):  # no second ways to say a word, "a(2)", and nothing the rules never look up
        words[word] = sounds(phones.split())
# The author's own table spells English words in Bulgarian letters; only what CMU does not have.
for line in gzip.decompress((demo / "g2p/en_bg.tsv.gz").read_bytes()).decode().splitlines():
    word, tab, spelling = line.partition("\t")
    if tab and word not in words:
        words[word] = spelling


def pack(name, text):
    (out / name).write_bytes(lzma.compress(text.encode(), preset=9 | lzma.PRESET_EXTREME))


pack("english.lzma", "\n" + "".join(f"{w}\t{s}\n" for w, s in sorted(words.items())))
pack("vocab.lzma", (demo / "stress/vocab.txt").read_text())
pack("multi-stress.lzma", gzip.decompress((demo / "g2p/multi_stress.tsv.gz").read_bytes()).decode())
for name in "js/g2p/g2p_bg.js js/g2p/lexicon.js js/g2p/normalize.js js/g2p/text.js js/stress.js g2p/acronyms.json g2p/num_stress.json".split():
    shutil.copyfile(demo / name, out / Path(name).name)
