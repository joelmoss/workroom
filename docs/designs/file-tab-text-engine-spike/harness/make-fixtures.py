# Builds the spike's fixtures from this repo's Swift sources. Run from the repo root:
#   python3 docs/designs/file-tab-text-engine-spike/harness/make-fixtures.py <out dir>
import glob
import sys

out = sys.argv[1]
files = sorted(glob.glob('macapp/**/*.swift', recursive=True))
src = ''.join(open(f, encoding='utf-8', errors='replace').read() for f in files)


def fill(n, base=src):
    s = base
    while len(s.encode()) < n:
        s += base
    return s.encode()[:n].decode('utf-8', 'ignore')


open(f'{out}/swift_1mb.swift', 'w').write(fill(1 << 20))
open(f'{out}/swift_8mb.swift', 'w').write(fill(8 << 20))
open(f'{out}/minified_4mb.js', 'w').write(fill(4 << 20).replace('\n', ' '))
lines = fill(700_000).split('\n')
open(f'{out}/nonascii_1mb.swift', 'w').write('\n'.join(
    l + ('  // 日本語のコメント 🚀 émigré Ελληνικά ✅' if i % 2 == 0 else '') for i, l in enumerate(lines)))
# Parse-error-free Swift for the tree-sitter numbers: one valid file repeated.
one = open('macapp/WorkroomApp/Core/VersionControl/FileTree.swift').read() + '\n'
for n, name in [(1 << 20, 'valid_1mb.swift'), (8 << 20, 'valid_8mb.swift')]:
    s = ''
    while len(s.encode()) < n:
        s += one
    open(f'{out}/{name}', 'w').write(s)
