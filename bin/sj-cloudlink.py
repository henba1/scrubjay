#!/usr/bin/env python3
# SPDX-License-Identifier: FSL-1.1-ALv2
# Copyright (c) 2026 Hendrik Baacke. See LICENSE.
"""sj link PATH...: the Nextcloud address of a local file or folder, one line per path.

A folder opens in Nextcloud's Files app; a file opens its folder with the file picked out. Uses the
same settings as /sjview: SCRUBJAY_VIEW_NEXTCLOUD (the address) and SCRUBJAY_VIEW_NEXTCLOUD_MAP
(`local=remote` folder pairs, several split by `;`). A path outside every mapped folder prints an
empty line, so the lines stay paired with the arguments. Exit 1 when no path had an address.
--no-check maps the path as written, without looking at the disk: for a path on another machine.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "view"))
from sj_view import cloud_links, cloud_url  # noqa: E402
from urllib.parse import quote  # noqa: E402


def mapped_url(path):
    """The address of `path` by the folder map alone, for a file this machine can't see."""
    c = cloud_links()
    want = os.path.normpath(path)
    for loc, rem in (c["map"] if c else []):
        if want == loc or want.startswith(loc.rstrip("/") + "/"):
            shown = "/" + (rem.strip("/") + "/" + want[len(loc):].strip("/")).strip("/")
            parent, _, name = shown.rpartition("/")
            return f"{c['base']}/apps/files/files?dir={quote(parent or '/', safe='/')}&scrollto={quote(name, safe='')}"
    return None


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__.strip())
        return 0 if argv else 2
    check = "--no-check" not in argv
    argv = [a for a in argv if a != "--no-check"]
    found = False
    for p in argv:
        url = (cloud_url(os.path.abspath(os.path.expanduser(p))) if check else mapped_url(p)) or ""
        found = found or bool(url)
        print(url)
    return 0 if found else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
