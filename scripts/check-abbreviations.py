#!/usr/bin/env python3
# coding: utf-8
"""List the words of two or three letters whose keys spell a word in another layout too.

Such a pair is decided by rank alone (Detector.suggest): a typed word that ranks within
5,000 stays; a rarer one is switched to a word of the other layout that ranks within
2,000 and is 40 times as common (20 times for three letters); text that is no word is
switched to a word within 2,000 (two letters) or 4,000 (three). Run this after the
frequency lists or the supplemental lists change and read what each pair comes to:
a rank in <language>-supplemental.txt moves a word to the other side of a limit.

  python3 scripts/check-abbreviations.py            every pair, by layout
  python3 scripts/check-abbreviations.py pdf ок     only these words
"""
import json
import sys
from pathlib import Path

RESOURCES = Path(__file__).resolve().parent.parent / 'Sources' / 'SwitchCore' / 'Resources'
LATIN, CYRILLIC = ['en', 'de'], {'Russian': ['ru'], 'RussianWin': ['ru'], 'Ukrainian': ['uk'], 'Ukrainian-PC': ['uk']}


def native(word, language):
    letters = [c for c in word.lower() if c.isalpha()]
    if language in ('en', 'de'):
        return bool(letters) and all('a' <= c <= 'z' or 0xc0 <= ord(c) <= 0x24f or 0x1e00 <= ord(c) <= 0x1eff for c in letters)
    if language == 'ru':
        return bool(letters) and all('а' <= c <= 'я' or c == 'ё' for c in letters)
    return bool(letters) and all(('а' <= c <= 'я' and c not in 'ыэъ') or c in 'іїєґ' for c in letters)


def load(language):
    """Ranks and the abbreviations, read as Detector.loadStorage reads them."""
    ranks, capitals = {}, set()
    for index, listed in enumerate(line for line in (RESOURCES / f'{language}.txt').read_text(encoding='utf-8').split('\n') if line):
        word = listed.lower()
        if native(word, language) and word not in ranks:
            ranks[word] = min(index + 1, 50_000)
            if listed != word and listed == listed.upper():
                capitals.add(word)
    for line in (RESOURCES / f'{language}-supplemental.txt').read_text(encoding='utf-8').split('\n'):
        fields = line.split()
        if not fields or line.startswith('#'):
            continue
        listed = fields[0]
        if listed.startswith('-'):
            ranks.pop(listed[1:], None)
            capitals.discard(listed[1:])
            continue
        if not native(listed, language):
            continue
        word, rank = listed.lower(), int(fields[1]) if len(fields) > 1 and fields[1].isdigit() else None
        if rank is not None and listed == listed.upper() and listed != word:
            capitals.add(word)
        if rank is not None:
            ranks[word] = min(ranks.get(word, rank), rank)
        else:
            ranks.setdefault(word, 10_000)
    return ranks, capitals


class Layout:
    def __init__(self, entry):
        keys = {int(code): text for code, text in entry['keys'].items()}
        # Key codes 0...50 are the typing keys; 256 more is the same key with Shift.
        self.plain = {code: text for code, text in keys.items() if code <= 50 and code not in (36, 48, 49)}
        self.where = {}
        for code, text in self.plain.items():
            self.where.setdefault(text, code)

    def typed_on(self, word, other):
        """What the keys of `word` give in the layout `other`, or None."""
        output = ''
        for character in word:
            code = self.where.get(character)
            if code is None or code not in other.plain:
                return None
            output += other.plain[code]
        return output


def verdict(typed_rank, other_rank, length):
    limit = 2_000 if length <= 2 else 4_000
    if other_rank is None or other_rank > limit:
        return None
    if typed_rank is None:
        return 'switches'
    if typed_rank <= 5_000:
        return 'stays'
    return 'switches' if other_rank <= 2_000 and typed_rank / other_rank >= (40 if length == 2 else 20) else 'stays'


def main():
    only = {word.lower() for word in sys.argv[1:]}
    layouts = {entry['id'].split('.')[-1]: Layout(entry)
               for entry in json.loads((RESOURCES / 'apple-layouts.json').read_text(encoding='utf-8'))}
    lists = {language: load(language) for language in ['en', 'de', 'ru', 'uk']}

    def rank(word, languages):
        found = [lists[language][0][word] for language in languages if word in lists[language][0]]
        return min(found) if found else None

    def abbreviation(word, languages):
        return any(word in lists[language][1] for language in languages)

    abc = layouts['ABC']
    for name, languages in CYRILLIC.items():
        cyrillic = layouts[name]
        rows = []
        for typed_layout, typed_languages, other_layout, other_languages in [
                (cyrillic, languages, abc, LATIN), (abc, LATIN, cyrillic, languages)]:
            words = {word for language in other_languages for word in lists[language][0]}
            for other in sorted(words):
                if not 2 <= len(other) <= 3 or not other.isalpha():
                    continue
                typed = other_layout.typed_on(other, typed_layout)
                if typed is None or typed == other or (only and other not in only and typed not in only):
                    continue
                typed_rank, other_rank = rank(typed, typed_languages), rank(other, other_languages)
                result = verdict(typed_rank, other_rank, len(typed))
                # Text that is no word and switches is the ordinary case; a pair of words is what to read.
                if result is None or (typed_rank is None and not only):
                    continue
                mark = lambda word, langs: word.upper() if abbreviation(word, langs) else word
                rows.append((other_rank, f'  {mark(typed, typed_languages):>5} {typed_rank or "-":>6}  {result:8}  '
                                         f'{mark(other, other_languages):<5} {other_rank:>6}'))
        print(f'{name}: typed, its rank, what happens, the word of the other layout, its rank')
        for _, row in sorted(rows):
            print(row)


if __name__ == '__main__':
    main()
