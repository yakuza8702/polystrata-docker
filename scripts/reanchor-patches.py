#!/usr/bin/env python3
"""Re-anchor this repository's patches onto a new upstream tag.

Usage: scripts/reanchor-patches.py <upstream tag> [workdir]

For each patch, every hunk that still matches is kept; a hunk whose context drifted is
re-anchored with the smallest context that still lands it on the right line (the changed
line itself, plus as many context lines as still match).  A hunk that cannot be re-anchored
at all is reported with its file and header -- that one needs a human, because the code
around it changed, not just its line number.  Nothing is written unless every hunk landed.

Why small context: a hunk anchored on a unique line survives the reorganisations upstream
keeps doing (server.py -> server_parts/, main.cpp CLI parsing -> cli_options.cpp); a 3-line
context hunk breaks as soon as one of those lines moves.
"""
import os, subprocess, sys

PATCHES = ('api-monitor-durable.patch', 'decensor-core.patch', 'decensor-hooks.patch')


def hunks(path):
    """[(file, diff header lines, hunk)] keeping the per-file header."""
    out, cur = [], None
    for line in open(path).read().split('\n'):
        if line.startswith('diff --git'):
            cur = {'file': line.split(' b/')[1], 'head': [line], 'hunks': []}
            out.append(cur)
        elif line.startswith(('index ', 'new file mode', '--- ', '+++ ')):
            if cur:
                cur['head'].append(line)
        elif line.startswith('@@') and cur:
            cur['hunks'].append([line])
        elif cur and cur['hunks']:
            cur['hunks'][-1].append(line)
    return out


def check(body, workdir):
    with open(os.path.join(workdir, 'one.patch'), 'w') as fh:
        fh.write(body + '\n')
    return subprocess.run(['git', 'apply', '--check', os.path.join(workdir, 'one.patch')],
                          capture_output=True, text=True, cwd=workdir).returncode == 0


def main(tag, work):
    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    subprocess.run(['git', '-c', 'advice.detachedHead=false', 'clone', '--depth', '1',
                    '--branch', tag, 'https://github.com/simplexai-labs/PolyStrata.git',
                    os.path.join(work, 'up')], check=True)
    up = os.path.join(work, 'up')
    rewritten, unresolved = {}, []
    for name in PATCHES:
        for block in hunks(os.path.join(repo, 'patches', name)):
            for hunk in block['hunks']:
                lines = hunk[1:]
                changes = [i for i, l in enumerate(lines) if l[:1] in '+-']
                if not changes:
                    continue
                ok = False
                for c in (3, 2, 1, 0):
                    lead, tail = lines[:min(c, changes[0])], lines[changes[-1] + 1:changes[-1] + 1 + c]
                    removed = sum(1 for l in lines if l[:1] == '-')
                    added = sum(1 for l in lines if l[:1] == '+')
                    hdr = '@@ -{},{} +{},{} @@'.format(
                        hunk[0].split(' ')[1].split(',')[0][1:], len(lead) + removed + len(tail),
                        hunk[0].split(' ')[2].split(',')[0][1:], len(lead) + added + len(tail))
                    changed = [lines[i] for i in range(changes[0], changes[-1] + 1)]
                    if check('\n'.join(block['head'] + [hdr] + lead + changed + tail), up):
                        rewritten.setdefault(name, []).append(block['head'] + [hdr] + lead + changed + tail)
                        ok = True
                        break
                if not ok:
                    unresolved.append((name, block['file'], hunk[0]))
    if unresolved:
        print('hunks that need hand placement (the code around them changed, not just the line):', file=sys.stderr)
        for name, f, h in unresolved:
            print('  {}  {}  {}'.format(name, f, h), file=sys.stderr)
        return 1
    for name, groups in rewritten.items():
        with open(os.path.join(work, name), 'w') as fh:
            fh.write('\n'.join('\n'.join(g) for g in groups) + '\n')
    print('re-anchored {} patches into {}'.format(len(rewritten), work))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else '/tmp/reanchor'))
