#!/usr/bin/env python3
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.
"""art: show an artefact right in the terminal.

    art FILE...            images, SVG, PDF, Markdown (with its images), CSV, text
    art -p 2 doc.pdf       one PDF page (default: up to the first 3 pages)
    art -f symbols x.png   force a chafa format: kitty | sixels | symbols

The pixels travel inside the terminal stream (Kitty graphics, in terminals that draw them: Herdr,
Ghostty, Kitty, WezTerm), so an artefact on a remote machine shows in that machine's pane over the
SSH link it already uses: no copying, no file server. Elsewhere chafa falls back to text symbols.

claude-sync.sh links this as ~/.local/bin/art. Needs chafa (images); pdfinfo/pdftoppm (PDF,
poppler-utils); ImageMagick's convert or magick (SVG); python3-rich for formatted Markdown, CSV and
code (without it they print plain). A missing tool says so and the other files still show.
"""
import argparse
import csv
import io
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

try:
    from rich.console import Console
    from rich.markdown import Markdown
    from rich.syntax import Syntax
    from rich.table import Table
except ImportError:  # plain output; everything still shows
    Console = None

RASTER = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".tif", ".tiff", ".ico"}
IMG_MD = re.compile(r"!\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
KITTY_TERMS = ("ghostty", "kitty", "WezTerm")

con = Console() if Console else None


def say(msg, style=None):
    if con:
        con.print(f"[{style}]{msg}[/]" if style else msg, highlight=False)
    else:
        print(msg)


def rule(title):
    if con:
        con.rule(title)
    else:
        print(f"── {title} ──")


def missing(tool, what):
    say(f"{what} needs `{tool}`, which isn't installed here", "red")


def fmt(args):
    if args.format:
        return args.format
    if os.environ.get("TERM_PROGRAM") in KITTY_TERMS or "kitty" in os.environ.get("TERM", ""):
        return "kitty"
    return "symbols"


_still = None


def still():
    """Show a GIF's first frame and return: `--animate off` where chafa has it (1.10+); older chafa
    (Ubuntu 22.04 ships 1.8) refuses that option, so there `-d 0`, which plays an animation once."""
    global _still
    if _still is None:
        out = subprocess.run(["chafa", "--help"], capture_output=True, text=True).stdout
        _still = ["--animate", "off"] if "--animate" in out else ["-d", "0"]
    return _still


def image(path, args, rows_frac=0.6):
    if not shutil.which("chafa"):
        return missing("chafa", "showing images")
    cols, rows = shutil.get_terminal_size((100, 30))
    size = f"{cols}x{max(8, int(rows * rows_frac))}"
    sys.stdout.flush()
    r = subprocess.run(["chafa", "-f", fmt(args), "--size", size, *still(), str(path)])
    if r.returncode:
        say(f"could not decode {path}", "red")


def svg(path, args):
    tool = shutil.which("magick") or shutil.which("convert")
    if not tool:
        return missing("convert", "showing SVG")
    with tempfile.TemporaryDirectory() as d:
        png = Path(d) / "svg.png"
        r = subprocess.run([tool, "-background", "none", "-density", "150", str(path), str(png)], capture_output=True)
        if r.returncode:
            return say(f"could not render SVG: {r.stderr.decode(errors='replace').strip()[:200]}", "red")
        image(png, args)


def pdf(path, args):
    if not (shutil.which("pdfinfo") and shutil.which("pdftoppm")):
        return missing("pdftoppm", "showing PDF")
    info = subprocess.run(["pdfinfo", str(path)], capture_output=True, text=True)
    m = re.search(r"^Pages:\s+(\d+)", info.stdout, re.M)
    if not m:
        return say(f"not a readable PDF: {path}", "red")
    n = int(m.group(1))
    pages = [args.page] if args.page else list(range(1, min(n, 3) + 1))
    with tempfile.TemporaryDirectory() as d:
        for p in pages:
            if not 1 <= p <= n:
                say(f"no page {p} (1..{n})", "red")
                continue
            out = Path(d) / f"p{p}"
            subprocess.run(["pdftoppm", "-png", "-r", "90", "-f", str(p), "-l", str(p), "-singlefile", str(path), str(out)], check=False)
            rule(f"{path.name} · page {p} of {n}")
            image(out.with_suffix(".png"), args, rows_frac=0.85)
    if not args.page and n > 3:
        say(f"… {n - 3} more pages: art -p N {path}", "dim")


def markdown(path, args):
    text = path.read_text(errors="replace")

    def prose(chunk):
        if chunk.strip():
            con.print(Markdown(chunk)) if con else print(chunk.strip("\n"))

    pos = 0
    for m in IMG_MD.finditer(text):
        prose(text[pos:m.start()])
        ref = m.group(1)
        if re.match(r"^[a-z]+://", ref):
            say(f"🔗 {ref}", "dim")
        else:
            show((path.parent / ref).resolve(), args, inline=True)
        pos = m.end()
    prose(text[pos:])


def table(path, args):
    raw = path.read_text(errors="replace")
    try:
        dialect = csv.Sniffer().sniff(raw[:4096], delimiters=",;\t|")
    except csv.Error:
        dialect = csv.excel
    rows = list(csv.reader(io.StringIO(raw), dialect))
    if not rows:
        return
    if not con:
        widths = [max(len(r[i]) if i < len(r) else 0 for r in rows) for i in range(len(rows[0]))]
        for r in rows:
            print("  ".join(c.ljust(w) for c, w in zip(r, widths)).rstrip())
        return
    t = Table(title=f"{path.name} · {len(rows) - 1} rows", header_style="bold cyan", row_styles=["", "dim"])
    for h in rows[0]:
        t.add_column(h, overflow="fold")
    for r in rows[1:]:
        t.add_row(*r)
    con.print(t)


def text(path):
    body = path.read_text(errors="replace")
    if not con:
        return print(body, end="")
    lexer = Syntax.guess_lexer(str(path), body[:2000])
    con.print(Syntax(body, lexer, line_numbers=True, word_wrap=True))


def show(path, args, inline=False):
    path = Path(path)
    if not path.is_file():
        return say(f"no such file: {path}", "red")
    ext = path.suffix.lower()
    if not inline:
        rule(f"{path} · {path.stat().st_size / 1024:.0f} KiB")
    if ext in RASTER:
        image(path, args, rows_frac=0.45 if inline else 0.6)
    elif ext == ".svg":
        svg(path, args)
    elif ext == ".pdf":
        pdf(path, args)
    elif inline:
        say(f"(not an image: {path.name})", "dim")
    elif ext in (".md", ".markdown"):
        markdown(path, args)
    elif ext in (".csv", ".tsv"):
        table(path, args)
    else:
        text(path)


def main():
    ap = argparse.ArgumentParser(prog="art", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("files", nargs="+")
    ap.add_argument("-p", "--page", type=int, help="PDF page to show")
    ap.add_argument("-f", "--format", choices=["kitty", "sixels", "symbols"])
    args = ap.parse_args()
    try:
        for f in args.files:
            show(f, args)
    except BrokenPipeError:  # `art x | head`: the reader left, stop quietly
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())


if __name__ == "__main__":
    main()
