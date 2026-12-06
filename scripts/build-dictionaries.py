#!/usr/bin/env python3
# coding: utf-8
"""Build the frequency dictionaries en.txt, de.txt, ru.txt and uk.txt of Sources/SwitchCore/Resources.

A list holds the 50,000 most common words of a language, one per line, the most common
first: the line number is the rank the app works with. A word written with capitals
beyond its first letter (USA, iPhone) is spelled that way; one in capitals is an abbreviation.

Two frequency sources are averaged, because each lacks what the other has:
  * FrequencyWords 2018 (OpenSubtitles): everyday speech, but no vocabulary of the web or
    the news, recognition errors of scanned subtitles, and for Ukrainian two fifths of
    the text are Russian;
  * wordfreq 3.1.1: Wikipedia, news, books, the web, Twitter and Reddit.
The Russian share of each Ukrainian source is measured on words only Russian has and
subtracted. A word enters a list when the Hunspell dictionary of the language accepts it,
or when it is common in wordfreq, has four letters or more and is neither a piece of a
word that a tokenizer split nor a word of the neighbouring language. Shorter words that
Hunspell lacks are listed by hand in scripts/dictionaries/allow-<language>.txt, and
drop-<language>.txt names what is left out whatever the sources say.

After the 50,000 come rare forms: words Hunspell accepts whose keys spell a listed word
in another layout, as мислі has the keys of мысли and туче those of next. Every line past
the 50,000th has the rank 50,000, and the app lets such a word be unless the other word is
an everyday one. Linux and the Mac would ask their spelling service; Windows has none.

Needs Python 3.9+, `pip install wordfreq==3.1.1` and the Hunspell library (libhunspell 1.7:
`apt install libhunspell-1.7-0` or `brew install hunspell`; --hunspell-lib names the file
when it is not found by itself). Sources are downloaded once into .build/dictionaries and
checked against the SHA-256 sums below. Run: python3 scripts/build-dictionaries.py
"""
import argparse
import ctypes
import ctypes.util
import hashlib
import importlib.metadata
import json
import statistics
import sys
from collections import defaultdict
from pathlib import Path
from urllib.request import urlretrieve

ROOT = Path(__file__).resolve().parent.parent
RESOURCES = ROOT / 'Sources' / 'SwitchCore' / 'Resources'
LISTS = ROOT / 'scripts' / 'dictionaries'
LANGUAGES = ['en', 'de', 'ru', 'uk']
SIZE = 50_000
WORDFREQ = '3.1.1'

FREQUENCY_WORDS = 'https://raw.githubusercontent.com/hermitdave/FrequencyWords/525f9b560de45753a5ea01069454e72e9aa541c6/content/2018/'
LIBREOFFICE = 'https://raw.githubusercontent.com/LibreOffice/dictionaries/589a31b2c7e8a592270012e111a51a80d0176f6e/'
SOURCES = {
    'en_full.txt': (FREQUENCY_WORDS + 'en/en_full.txt', '7fea67ab954e2c01df6c608c9826e594cf36f8823b3243554f88245fb75dc506'),
    'de_full.txt': (FREQUENCY_WORDS + 'de/de_full.txt', 'a5fc13f4efaaf70fd9226d11295fd3cd4c2264852ee1fad22c0abaf64acec8dc'),
    'ru_full.txt': (FREQUENCY_WORDS + 'ru/ru_full.txt', '32dfd94138aea2667ec455dcc8512029e39bd4b8ea70b09410d569b69d511a30'),
    'uk_full.txt': (FREQUENCY_WORDS + 'uk/uk_full.txt', 'bfa15b3512a41771ac8ecf47f5ef8314badb76f867fb9a6afbb409265b41709f'),
    'en_US.aff': (LIBREOFFICE + 'en/en_US.aff', 'e746c882dd6f303c2c46e7452804b9201115a6942cfeb15f18f8edf774d2e24e'),
    'en_US.dic': (LIBREOFFICE + 'en/en_US.dic', 'f0b1a234bd178bdd01875b2a392a9647f888b8fe879f79c52aae62c2759b3647'),
    'en_GB.aff': (LIBREOFFICE + 'en/en_GB.aff', '0fd6ed120ef28957847d98ba5149b117e27116cf81b5aa36208453f6755a36fd'),
    'en_GB.dic': (LIBREOFFICE + 'en/en_GB.dic', '04e90f34f5263bf26780e9c4a442e9ad16584e227af49ddd1b3b21b01df5b29c'),
    'de_DE_frami.aff': (LIBREOFFICE + 'de/de_DE_frami.aff', '646bf3333ac69c23e9d794533ee5241d6f755c359e8fe10a648f87613743d594'),
    'de_DE_frami.dic': (LIBREOFFICE + 'de/de_DE_frami.dic', '4ca3c958b0e5545910999bc246f668840bf8ede3df8e5e6790d05edd5a586c38'),
    'ru_RU.aff': (LIBREOFFICE + 'ru_RU/ru_RU.aff', '38ce7d4af78e211e9bafe4bf7e3d6a2c420591136cb738ec6648f8fdf6524cd7'),
    'ru_RU.dic': (LIBREOFFICE + 'ru_RU/ru_RU.dic', 'f6047416a0204adbecf3a451b874ec8a97ee37e2cbc714466ef04d8dbcc0d6fc'),
    'uk_UA.aff': (LIBREOFFICE + 'uk_UA/uk_UA.aff', '2219dd15e9802adebc45722c60943b1472640260491af38dd3e43b07e75585e6'),
    'uk_UA.dic': (LIBREOFFICE + 'uk_UA/uk_UA.dic', '2e5a9e67be63bdb089b3459addb5d71113319d13768e277bcae20f3cc1ad5a93'),
}
SPELLERS = {'en': ['en_US', 'en_GB'], 'de': ['de_DE_frami'], 'ru': ['ru_RU'], 'uk': ['uk_UA']}
# The language whose text turns up in the sources of another: Russian lines in Ukrainian
# subtitles and tweets, English ones in German subtitles. A word the dictionary lacks is
# taken for a word of that language, unless it is as common here as there.
NEIGHBOUR = {'de': 'en', 'uk': 'ru'}
# The subtitle corpus counts as at most this many times the frequency wordfreq gives: what
# only subtitles have is a recognition error (lf for If, iike for like) or a broken encoding.
SUBTITLES_OVER_WORDFREQ = 10
# The letters that are words by themselves; every other single letter is an initial.
ONE_LETTER = {'en': 'ai', 'de': '', 'ru': 'яиауксвзо', 'uk': 'яіауйвзсоє'}
APOSTROPHES = '’ʼ‘`'
# The layouts whose keys are compared for rare forms, by the end of their identifier in
# apple-layouts.json, with the languages each writes (KeyboardLayout.languages in the app).
# Windows and Linux have the letters where the PC layouts of the Mac have them. The
# phonetic layouts are left to the spelling service.
LAYOUTS = {
    'ABC': ['en', 'de'], 'US': ['en', 'de'], 'British': ['en', 'de'], 'USInternational-PC': ['en', 'de'],
    'ABC-QWERTZ': ['en', 'de'], 'German': ['de', 'en'], 'German-DIN-2137': ['de', 'en'], 'SwissGerman': ['de', 'en'],
    'Russian': ['ru'], 'RussianWin': ['ru'], 'Ukrainian': ['uk'], 'Ukrainian-PC': ['uk'],
}


def letters_of(language):
    """Whether a character is a letter of the language, as the app's Detector.hasNativeLetters."""
    if language in ('en', 'de'):
        return lambda c: 'a' <= c <= 'z' or 0xc0 <= ord(c) <= 0x24f or 0x1e00 <= ord(c) <= 0x1eff
    if language == 'ru':
        return lambda c: 'а' <= c <= 'я' or c == 'ё'
    return lambda c: ('а' <= c <= 'я' and c not in 'ыэъ') or c in 'іїєґ'


def is_word(text, letter):
    """Letters, with single apostrophes or hyphens between them."""
    if not text or len(text) > 32 or not letter(text[0]) or not letter(text[-1]):
        return False
    previous = True
    for c in text:
        if letter(c):
            previous = True
        elif c in "'-" and previous:
            previous = False
        else:
            return False
    return True


class Hunspell:
    library = None

    def __init__(self, directory, name):
        aff, dic = directory / (name + '.aff'), directory / (name + '.dic')
        self.encoding = 'utf-8'
        for line in aff.read_bytes().split(b'\n'):
            if line.startswith(b'SET '):
                self.encoding = line.split()[1].decode().lower()
                break
        self.handle = self.library.Hunspell_create(str(aff).encode(), str(dic).encode())
        # The dictionary's own spelling of entries with capitals inside: USA in capitals,
        # iPhone and GmbH with some.
        self.capitals, self.mixed = {}, {}
        for line in dic.read_bytes().split(b'\n')[1:]:
            stem = line.decode(self.encoding, 'replace').split('\t')[0].split('/')[0].strip()
            if stem and stem[1:] != stem[1:].lower() and stem.isalpha():
                (self.capitals if stem == stem.upper() else self.mixed).setdefault(stem.lower(), stem)

    @classmethod
    def load(cls, path):
        path = path or ctypes.util.find_library('hunspell') or ctypes.util.find_library('hunspell-1.7')
        if not path:
            sys.exit('libhunspell was not found: pass --hunspell-lib /path/to/libhunspell-1.7.so')
        library = ctypes.CDLL(path)
        library.Hunspell_create.restype = ctypes.c_void_p
        library.Hunspell_create.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        library.Hunspell_spell.restype = ctypes.c_int
        library.Hunspell_spell.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        cls.library = library

    def knows(self, word):
        try:
            return bool(self.library.Hunspell_spell(self.handle, word.encode(self.encoding)))
        except UnicodeEncodeError:
            return False


def fetch(cache):
    cache.mkdir(parents=True, exist_ok=True)
    for name, (url, digest) in SOURCES.items():
        path = cache / name
        if not path.exists():
            print('downloading', name, flush=True)
            urlretrieve(url, path)
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            sys.exit(f'{path} is not the pinned file: delete it and run again')


def normal(word):
    for mark in APOSTROPHES:
        word = word.replace(mark, "'")
    return word


def subtitle_frequencies(cache, language):
    counts = defaultdict(int)
    with open(cache / f'{language}_full.txt', encoding='utf-8') as lines:
        for line in lines:
            fields = line.split()
            if len(fields) == 2:
                counts[normal(fields[0])] += int(fields[1])
    total = sum(counts.values())
    return {word: count / total for word, count in counts.items()}


def wordfreq_frequencies(language):
    import wordfreq
    table = defaultdict(float)
    for word, frequency in wordfreq.get_frequency_dict(language, wordlist='large').items():
        table[normal(word)] += frequency
    return dict(table)


class Language:
    def __init__(self, code, cache):
        self.code = code
        self.letter = letters_of(code)
        self.subtitles = subtitle_frequencies(cache, code)
        self.wordfreq = wordfreq_frequencies(code)
        self.spellers = [Hunspell(cache, name) for name in SPELLERS[code]]
        self.cache = {}
        if code == 'de':
            self.restore_eszett()

    def restore_eszett(self):
        """wordfreq writes ss for every ß (strasse). Each of its counts goes to the spellings
        the subtitles have, straße and strasse, in the proportion they have them."""
        spellings = defaultdict(list)
        for word in self.subtitles:
            if 'ß' in word:
                spellings[word.replace('ß', 'ss')].append(word)
        for folded, group in spellings.items():
            total = self.wordfreq.get(folded, 0)
            if total:
                group = group + [folded]
                whole = sum(self.subtitles.get(word, 0) for word in group)
                for word in group:
                    self.wordfreq[word] = total * self.subtitles.get(word, 0) / whole

    def spelling(self, word):
        """The word as the dictionary has it: itself, in capitals (USA), with capitals
        inside (iPhone), or None. A name the dictionary has with a capital is written small."""
        if word not in self.cache:
            self.cache[word] = self.judge(word)
        return self.cache[word]

    def judge(self, word):
        if any(speller.knows(word) for speller in self.spellers):
            return word
        # Hunspell accepts any word in capitals: an abbreviation is what it lists that way.
        capitals = [speller for speller in self.spellers if speller.knows(word.upper())]
        # In capitals ß is SS: grossbritannien is the Swiss spelling of a word, sass of saß.
        # The spelling of before 1996 has ß where ss is written now: daß, mußte, Schluß.
        if self.code == 'de' and ('ss' in word or 'ß' in word):
            other = [word[:i] + 'ß' + word[i + 2:] for i in range(len(word) - 1) if word[i:i + 2] == 'ss']
            other += [word[:i] + 'ss' + word[i + 1:] for i in range(len(word)) if word[i] == 'ß']
            if any(speller.knows(form) or speller.knows(form[:1].upper() + form[1:])
                   for speller in self.spellers for form in other):
                return word
        for speller in capitals:
            if word in speller.capitals:
                return speller.capitals[word]
        # A name has a capital, and every part of a hyphenated one: Нью-Йорк, E-Mail.
        forms = [word[:1].upper() + word[1:]]
        if '-' in word:
            forms.append('-'.join(part[:1].upper() + part[1:] for part in word.split('-')))
        if any(speller.knows(form) for speller in self.spellers for form in forms):
            return word
        # DVDs is DVD with an ending, iPhones iPhone.
        for speller in capitals:
            for table in (speller.capitals, speller.mixed):
                for stem, ending in [(word, ''), (word[:-1], word[-1:]), (word[:-2], word[-2:])]:
                    if stem in table and ending in ('', 's', "'s"):
                        return table[stem] + ending
        return word if capitals else None

    def knows(self, word):
        return self.spelling(word) is not None

    def has_form(self, word):
        """A word or a form of one as it is written, or a name of four letters and more:
        not an abbreviation, which the dictionary has in capitals (Yb, kJ, CSV)."""
        forms = [word] + ([word[:1].upper() + word[1:]] if len(word) >= 4 else [])
        return any(speller.knows(form) for speller in self.spellers for form in forms)

    def finish(self):
        """After the sources are corrected: the merged frequency of every word."""
        # The subtitle tokenizer splits at the apostrophe and wordfreq at the hyphen, which
        # leaves pieces: don and 't, пам and ять, що and небудь. What the other source has
        # of the whole words tells how much of a piece's count they explain.
        self.apostrophe_pieces, self.hyphen_pieces = defaultdict(float), defaultdict(float)
        for word, frequency in self.wordfreq.items():
            if "'" in word:
                for piece in word.split("'"):
                    self.apostrophe_pieces[piece] += frequency
        for word, frequency in self.subtitles.items():
            if '-' in word:
                for piece in word.split('-'):
                    self.hyphen_pieces[piece] += frequency
        self.merged = {}
        for word in set(self.subtitles) | set(self.wordfreq):
            if not is_word(word, self.letter):
                continue
            first, second = self.subtitles.get(word, 0), self.wordfreq.get(word, 0)
            if "'" in word:
                value = second
            elif '-' in word:
                value = first
            elif self.apostrophe_pieces.get(word, 0) >= 0.2 * second:
                # Mostly a piece: let is counted with every let's, won with won't.
                value = second
            else:
                value = (min(first, SUBTITLES_OVER_WORDFREQ * second) + second) / 2
            if value > 0:
                self.merged[word] = value
        order = sorted((w for w in self.wordfreq if is_word(w, self.letter) and self.wordfreq[w] > 0),
                       key=lambda w: (-self.wordfreq[w], w))
        self.wordfreq_rank = {word: index + 1 for index, word in enumerate(order)}

    def is_piece(self, word):
        """Rarely written by itself where the tokenizer leaves the whole word alone."""
        return (self.apostrophe_pieces.get(word, 0) >= 5 * self.wordfreq.get(word, 0) > 0
                or self.hyphen_pieces.get(word, 0) >= 5 * self.subtitles.get(word, 0) > 0
                or (word in self.apostrophe_pieces and word not in self.wordfreq)
                or (word in self.hyphen_pieces and word not in self.subtitles))


def remove_russian(ukrainian, russian, report):
    """Subtract from each Ukrainian source the Russian text it contains."""
    def share(own, other, least_other, least_own):
        ratios = sorted(own[w] / other[w] for w in own
                        if other.get(w, 0) > least_other and own[w] > least_own and is_word(w, russian.letter)
                        and not ukrainian.knows(w) and russian.knows(w))
        return statistics.median(ratios), len(ratios)

    for name, least_other, least_own in [('subtitles', 3e-5, 1e-6), ('wordfreq', 2e-5, 3e-6)]:
        own, other = getattr(ukrainian, name), getattr(russian, name)
        part, sample = share(own, other, least_other, least_own)
        report.append(f'uk {name}: {part:.1%} of the text is Russian (median over {sample} Russian-only words)')
        cleaned = {}
        for word, frequency in own.items():
            foreign = part * other.get(word, 0)
            # Real use must exceed what the Russian text explains by half.
            cleaned[word] = 0.0 if frequency < 1.5 * foreign else (frequency - foreign) / (1 - part)
        setattr(ukrainian, name, cleaned)


class Layout:
    """The characters a layout types without Shift, by key position."""

    def __init__(self, entry):
        self.languages = LAYOUTS[entry['id'].rsplit('.', 1)[-1]]
        self.characters = {int(position): text for position, text in entry['keys'].items() if int(position) < 0x100}
        self.positions = {}
        for position in sorted(self.characters):
            self.positions.setdefault(self.characters[position], position)

    def typed(self, word, other):
        """What `other` shows when the keys that type `word` here are pressed there."""
        try:
            return ''.join(other.characters[self.positions[c]] for c in word)
        except KeyError:
            return None


def rare_forms(languages, lists, report):
    """For each language the words beyond its list that the dictionary accepts and that
    have the keys of a listed word of another layout."""
    table = json.loads((RESOURCES / 'apple-layouts.json').read_text(encoding='utf-8'))
    layouts = [Layout(entry) for entry in table if entry['id'].rsplit('.', 1)[-1] in LAYOUTS]
    listed = {code: {word.lower() for word in words} for code, words in lists.items()}
    found = {code: {} for code in lists}
    for other in layouts:
        targets = sorted(set().union(*(listed[code] for code in other.languages)))
        for layout in layouts:
            if set(layout.languages) == set(other.languages):
                continue
            for target in targets:
                word = other.typed(target, layout)
                if not word or word == target or any(word in listed[code] for code in layout.languages):
                    continue
                for code in layout.languages:
                    if word in found[code]:
                        break
                    if (len(word) > 1 and is_word(word, languages[code].letter) and '-' not in word
                            and languages[code].has_form(word)):
                        found[code][word] = target
                        break
    result = {}
    for code, forms in found.items():
        result[code] = sorted(forms, key=lambda word: (-languages[code].merged.get(word, 0), word))
        report.append(f'{code} rare forms with the keys of a listed word ({len(forms)}): '
                      + ' '.join(f'{word}>{forms[word]}' for word in result[code]))
    return result


def read_list(path):
    """The words of an authored list: any number on a line, # starts a comment."""
    if not path.exists():
        return []
    return [word for line in path.read_text(encoding='utf-8').splitlines() for word in line.split('#')[0].split()]


def build(language, neighbour, report):
    allowed = {entry.lower(): entry for entry in read_list(LISTS / f'allow-{language.code}.txt')}
    dropped = set(read_list(LISTS / f'drop-{language.code}.txt'))
    output, reasons = [], defaultdict(list)
    for word in sorted(language.merged, key=lambda w: (-language.merged[w], w)):
        if len(output) == SIZE:
            break
        frequency = language.merged[word]
        count = sum(1 for c in word if c not in "'-")

        def refuse(reason):
            if len(reasons[reason]) < 4000:
                reasons[reason].append(f'{word}:{len(output) + 1}')

        parts = word.split('-')
        if word in dropped:
            refuse('listed in drop')
        elif any(len(a) <= 2 and b.startswith(a) for a, b in zip(parts, parts[1:])):
            # Subtitles write a stutter with a hyphen: i-i, w-what, я-я.
            refuse('a stutter')
        elif word in allowed:
            output.append(allowed[word])
        elif count == 1:
            if word in ONE_LETTER[language.code]:
                output.append(word)
            else:
                refuse('one letter')
        elif language.knows(word):
            output.append(language.spelling(word))
        elif language.is_piece(word):
            refuse('a piece of a split word')
        elif language.code in ('en', 'uk') and any(
                language.wordfreq.get(word[:i] + "'" + word[i:], 0) >= 2 * frequency for i in range(1, len(word))):
            refuse('lacks its apostrophe')
        elif count < 4:
            refuse('short and unknown')
        elif neighbour and frequency < 0.5 * neighbour.merged.get(word, 0):
            refuse('a word of the neighbouring language')
        elif language.wordfreq_rank.get(word, SIZE + 1) > SIZE:
            refuse('unknown and rare in wordfreq')
        else:
            output.append(word)
            reasons['kept without the dictionary'].append(f'{word}:{len(output)}')
    report.append(f'{language.code}: {len(output)} words, the last one as frequent as {language.merged[word]:.2e}')
    for reason, words in sorted(reasons.items()):
        report.append(f'{language.code} {reason} ({len(words)}): ' + ' '.join(words))
    missing = [entry for key, entry in allowed.items() if entry not in output]
    if missing:
        report.append(f'{language.code} allowed but absent from both sources or too rare: ' + ' '.join(missing))
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--cache', type=Path, default=ROOT / '.build' / 'dictionaries')
    parser.add_argument('--hunspell-lib', help='path of libhunspell when it is not found by itself')
    parser.add_argument('--output', type=Path, default=RESOURCES)
    parser.add_argument('--languages', nargs='*', default=LANGUAGES)
    arguments = parser.parse_args()
    if importlib.metadata.version('wordfreq') != WORDFREQ:
        sys.exit(f'wordfreq {WORDFREQ} is required: pip install wordfreq=={WORDFREQ}')
    Hunspell.load(arguments.hunspell_lib)
    fetch(arguments.cache)
    report = []
    languages = {code: Language(code, arguments.cache) for code in LANGUAGES}
    remove_russian(languages['uk'], languages['ru'], report)
    for language in languages.values():
        language.finish()
    lists = {}
    for code in LANGUAGES:
        if code in arguments.languages:
            lists[code] = build(languages[code], languages.get(NEIGHBOUR.get(code)), report)
        else:
            lists[code] = (arguments.output / f'{code}.txt').read_text(encoding='utf-8').split('\n')[:SIZE]
    rare = rare_forms(languages, lists, report)
    for code in arguments.languages:
        (arguments.output / f'{code}.txt').write_text('\n'.join(lists[code] + rare[code]) + '\n', encoding='utf-8')
    (arguments.cache / 'report.txt').write_text('\n'.join(report) + '\n', encoding='utf-8')
    print('\n'.join(line[:300] for line in report))


if __name__ == '__main__':
    main()
