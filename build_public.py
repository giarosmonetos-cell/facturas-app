#!/usr/bin/env python3
"""Build the public index.html from a personal copy.

Replaces the block between PERSONAL-DATA-START and PERSONAL-DATA-END with
empty defaults, so no names, tax numbers, IBANs or client data reach the repo.

    python3 tools/build_public.py personal.html index.html
"""
import re, sys

EMPTY = """/* PERSONAL-DATA-START — your own details; the GitHub build replaces this block with empty values */
const CLIENTS=[];
const SELLER_ME={};
const KNOWN=[];
const SEED=[];
/* PERSONAL-DATA-END */"""

def main(src, dst):
    html = open(src, encoding="utf-8").read()
    pat = re.compile(r"/\* PERSONAL-DATA-START.*?/\* PERSONAL-DATA-END \*/", re.S)
    if len(pat.findall(html)) != 1:
        sys.exit("expected exactly one PERSONAL-DATA block")
    out = pat.sub(lambda m: EMPTY, html)
    open(dst, "w", encoding="utf-8").write(out)
    print(f"{dst}: personal block emptied ({len(html) - len(out)} bytes removed)")

if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
