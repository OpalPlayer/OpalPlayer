#!/usr/bin/env python3
"""Point Formula/opal.rb at a published release using its SHA256SUMS.txt.

    scripts/update-formula.py v0.9.10 SHA256SUMS.txt [--formula Formula/opal.rb]
"""
import argparse
from pathlib import Path
import re
import sys

REPO = 'OpalPlayer/OpalPlayer'


def asset_name(tag):
    if not re.fullmatch(r'v\d+\.\d+\.\d+', tag):
        raise ValueError('expected a stable release tag, vX.Y.Z')
    return f'Opal-{tag[1:]}-macos-arm64.app.zip'


def checksum(sums, name):
    for line in sums.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].lstrip('*') == name:
            if not re.fullmatch(r'[0-9a-f]{64}', parts[0]):
                raise ValueError(f'malformed checksum for {name}')
            return parts[0]
    raise ValueError(f'{name} is not listed in SHA256SUMS.txt')


def update(formula, tag, sums):
    name = asset_name(tag)
    digest = checksum(sums, name)
    url = f'https://github.com/{REPO}/releases/download/{tag}/{name}'
    text, urls = re.subn(r'^(\s*url\s+)"[^"]*"', lambda m: f'{m.group(1)}"{url}"', formula, count=1, flags=re.M)
    text, shas = re.subn(r'^(\s*sha256\s+)"[^"]*"', lambda m: f'{m.group(1)}"{digest}"', text, count=1, flags=re.M)
    if urls != 1 or shas != 1:
        raise ValueError('formula needs one url and one sha256 line')
    return text


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('tag')
    parser.add_argument('sums')
    parser.add_argument('--formula', default='Formula/opal.rb')
    args = parser.parse_args()
    path = Path(args.formula)
    try:
        path.write_text(update(path.read_text(), args.tag, Path(args.sums).read_text()))
    except (ValueError, OSError) as error:
        parser.exit(1, f'Formula update failed: {error}\n')
    print(f'{path}: {asset_name(args.tag)}')
