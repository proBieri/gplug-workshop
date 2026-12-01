#!/usr/bin/env python3
"""minify_be.py – Berry-Quelltext kompakt machen (für das .tapp und den Upload auf den gPlug).

  tools/minify_be.py <quelle.be> <ziel.be> [kopfzeile]

Entfernt Zeilenkommentare (# …), Blockkommentare (#- … -#), Leerzeilen, Einrückung und
mehrfache Leerzeichen.
Strings ("…", '…') bleiben unverändert, auch wenn sie # enthalten (z.B. Farben '#5bc8f5').
Zeilenumbrüche bleiben: eine Anweisung pro Zeile wie im Original.
Ob das Ergebnis gleich arbeitet, prüfen build_tapp.sh und geraet.py über den Bytecode.
"""
import sys


def minify(s):
    out, line, i, n = [], [], 0, len(s)
    while i < n:
        c = s[i]
        if c in "\"'":                                # String bis zum passenden Anführungszeichen
            j = i + 1
            while j < n and s[j] != c:
                j += 2 if s[j] == "\\" else 1
            line.append(s[i:j + 1])
            i = j + 1
        elif s.startswith("#-", i):                   # Blockkommentar
            j = s.find("-#", i + 2)
            i = n if j < 0 else j + 2
        elif c == "#":                                # Zeilenkommentar
            while i < n and s[i] != "\n":
                i += 1
        elif c == "\n":
            t = "".join(line).strip()
            if t:
                out.append(t)
            line = []
            i += 1
        elif c in " \t":                              # Leerraum ausserhalb von Strings: ein Leerzeichen
            if line and line[-1] != " ":
                line.append(" ")
            i += 1
        else:
            line.append(c)
            i += 1
    t = "".join(line).strip()
    if t:
        out.append(t)
    return "\n".join(out) + "\n"


if __name__ == "__main__":
    src, dst = sys.argv[1], sys.argv[2]
    head = sys.argv[3] + "\n" if len(sys.argv) > 3 else ""
    with open(src, encoding="utf-8") as f:
        text = minify(f.read())
    with open(dst, "w", encoding="utf-8") as f:
        f.write(head + text)
