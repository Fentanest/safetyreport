"""optlink-4.9.1 (D248/D249) SharedPreferences key inventory.

Scans the app code for every SharedPreferences key the app reads or writes:
- Dart: calls on a prefs receiver (get*/set*/remove/containsKey) under lib/ and packages/*/lib.
  The key argument is resolved as a string literal, an interpolated literal (-> prefix pattern), or
  a constant identifier declared anywhere in the scanned tree (`const`/`final`/`static const`).
  Anything else is an UNRESOLVED call site (file + method + argument text), which the
  classification table must list explicitly. getKeys() prefix filters are captured as patterns.
- Kotlin: `getSharedPreferences("<file>")` names (whole prefs files) and literal keys read from
  FlutterSharedPreferences as "flutter.<key>".

This is a static inventory, not a runtime reader. It never decides shared/personal; the
classification lives in contracts/campaign-control-v2/prefs-key-classification.json.

Usage:
  python3 tool/prefs_key_inventory.py                       # scan this working tree, print JSON
  python3 tool/prefs_key_inventory.py --root <worktree>     # scan another working tree (e.g. the release branch)
  python3 tool/prefs_key_inventory.py --rev <rev>...        # scan git revisions (union)
  ... --check                                               # exit 1 unless every finding is classified (Q2 gate)
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

RECEIVER = r'(?:_?[A-Za-z0-9_]*[Pp]refs?[A-Za-z0-9_]*|preferences|sp|p|\(await SharedPreferences\.getInstance\(\)\)|SharedPreferences\.getInstance\(\)\)?)'
METHODS = 'getString|getBool|getInt|getDouble|getStringList|get|setString|setBool|setInt|setDouble|setStringList|remove|containsKey'
CALL = re.compile(r'(?<![A-Za-z0-9_])(' + RECEIVER + r')\s*[?!]?\s*\.\s*(' + METHODS + r')\s*\(\s*', re.S)
KEYS_FILTER = re.compile(r'getKeys\(\)[\s\S]{0,200}?startsWith\(\s*([^)]+?)\s*\)')
CONST = re.compile(r'(?:static\s+)?(?:const|final)\s+(?:String\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*((?:\'[^\'\n]*\'|"[^"\n]*")(?:\s*\+?\s*(?:\'[^\'\n]*\'|"[^"\n]*"))*)\s*;')
KT_FILE = re.compile(r'getSharedPreferences\(\s*(?:"([^"]+)"|([A-Za-z_][A-Za-z0-9_]*))\s*,')
KT_CONST = re.compile(r'(?:const\s+)?val\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*String)?\s*=\s*"([^"$]+)"')
KT_FLUTTER_KEY = re.compile(r'"flutter\.([A-Za-z0-9_.:\-]+)(\$|"\s*\+)?')
DART_ROOTS = ('lib/', 'packages/')
KT_ROOTS = ('android/app/src/main/', 'packages/')


def _strip_comments(text):
    text = re.sub(r'/\*[\s\S]*?\*/', lambda m: '\n' * m.group(0).count('\n'), text)
    return re.sub(r'(?m)(^|[^:\'"])//.*$', r'\1', text)


def _literal_value(expr):
    parts = re.findall(r'\'([^\'\n]*)\'|"([^"\n]*)"', expr)
    if not parts:
        return None
    joined = ''.join(a or b for a, b in parts)
    rest = re.sub(r'\'[^\'\n]*\'|"[^"\n]*"|\s|\+', '', expr)
    return joined if rest == '' else None


def _argument(text, start):
    depth, i = 0, start
    while i < len(text):
        c = text[i]
        if c in '([{':
            depth += 1
        elif c in ')]}':
            if depth == 0:
                break
            depth -= 1
        elif c == ',' and depth == 0:
            break
        elif c in '\'"':
            q = c
            i += 1
            while i < len(text) and text[i] != q:
                i += 2 if text[i] == '\\' else 1
        i += 1
    return text[start:i].strip()


def _classify_arg(arg, consts):
    """-> ('exact', key) | ('prefix', prefix) | ('unresolved', arg)."""
    lit = _literal_value(arg)
    if lit is not None and lit.startswith('$'):
        m = re.match(r'\$\{?([A-Za-z_][A-Za-z0-9_.]*)', lit)
        name = m.group(1).split('.')[-1] if m else None
        if name in consts and len(consts[name]) == 1:
            head = next(iter(consts[name]))
            return ('prefix', head.split('$', 1)[0])
        return ('unresolved', re.sub(r'\s+', ' ', arg))
    if lit is not None:
        if '$' in lit:
            return ('prefix', lit.split('$', 1)[0])
        return ('exact', lit)
    m = re.fullmatch(r'(?:[A-Za-z_][A-Za-z0-9_]*\.)?([A-Za-z_][A-Za-z0-9_]*)', arg)
    if m and m.group(1) in consts and len(consts[m.group(1)]) == 1:
        value = next(iter(consts[m.group(1)]))
        return ('prefix', value.split('$', 1)[0]) if '$' in value else ('exact', value)
    # '<const>$x' / '${CONST}...' / CONST + x
    m = re.fullmatch(r'\'\$\{?([A-Za-z_][A-Za-z0-9_.]*)\}?[^\']*\'', arg) or re.fullmatch(r'([A-Za-z_][A-Za-z0-9_.]*)\s*\+[\s\S]+', arg)
    if m:
        name = m.group(1).split('.')[-1]
        if name in consts and len(consts[name]) == 1:
            return ('prefix', next(iter(consts[name])).split('$', 1)[0])
    if lit is None:
        m = re.fullmatch(r'\'([^\'$]+)\$[\s\S]*\'', arg)
        if m:
            return ('prefix', m.group(1))
    return ('unresolved', re.sub(r'\s+', ' ', arg))


def scan_sources(sources):
    """sources: iterable of (label, path, text). Returns the inventory dict."""
    sources = list(sources)
    consts = {}
    for _, path, text in sources:
        if path.endswith('.dart'):
            for name, expr in CONST.findall(_strip_comments(text)):
                value = _literal_value(expr)
                if value is not None:
                    consts.setdefault(name, set()).add(value)
    # const aliases: `static const _key = AppPrefsKeys.foo;`
    alias = re.compile(r'(?:static\s+)?(?:const|final)\s+(?:String\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?:[A-Za-z_][A-Za-z0-9_]*\.)?([A-Za-z_][A-Za-z0-9_]*)\s*;')
    for _ in range(3):
        for _, path, text in sources:
            if path.endswith('.dart'):
                for name, target in alias.findall(_strip_comments(text)):
                    if target in consts and name not in consts:
                        consts[name] = set(consts[target])
    # key-producing functions: `String name(String x) => 'prefix.$x';`
    funcs = {}
    fn = re.compile(r'String\s+([A-Za-z_][A-Za-z0-9_]*)\s*\([^)]*\)\s*=>\s*(\'[^\'\n]*\'|"[^"\n]*")\s*;')
    for _, path, text in sources:
        if path.endswith('.dart'):
            for name, expr in fn.findall(_strip_comments(text)):
                value = _literal_value(expr)
                if value is not None:
                    funcs.setdefault(name, set()).add(value.split('$', 1)[0] if '$' in value else value)
    local = re.compile(r'(?:final|var|const)\s+(?:String\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(\'[^\'\n]*\'|"[^"\n]*")\s*;')
    conditional_const = re.compile(
        r"\bconst\s+(?:String\s+)?(\w+)\s*=\s*[^;?]+\?\s*'([^'$]+)'\s*:\s*'([^'$]+)'\s*;"
    )
    keys, unresolved, kt_files = {}, {}, {}
    for label, path, text in sources:
        if path.endswith('.dart'):
            if 'SharedPreferences' not in text and 'shared_preferences' not in text:
                continue
            clean = _strip_comments(text)
            # Resolve a local flavor choice before falling back to a same-named
            # constant in an unrelated class, such as the SQL auth pending key.
            local_choices = {
                name: {first, second}
                for name, first, second in conditional_const.findall(clean)
            }
            hits = [(m.end(), m.group(2), m.start()) for m in CALL.finditer(clean)]
            hits += [(m.start(1), 'getKeys.startsWith', m.start()) for m in KEYS_FILTER.finditer(clean)]
            for start, method, at in hits:
                arg = _argument(clean, start) if method != 'getKeys.startsWith' else clean[start:clean.index(')', start)].strip()
                if not arg:
                    continue
                kind, value = _classify_arg(arg, consts)
                line = clean.count('\n', 0, at) + 1
                site = f'{path}:{line}@{label}'
                resolved = []
                if arg in local_choices:
                    resolved = [('exact', value) for value in sorted(local_choices[arg])]
                elif kind == 'unresolved':
                    m = re.fullmatch(r'(?:[A-Za-z_][A-Za-z0-9_]*\.)?([A-Za-z_][A-Za-z0-9_]*)\([^()]*\)', value)
                    if m and m.group(1) in funcs:
                        resolved = [('prefix', v) for v in funcs[m.group(1)]]
                    elif re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', value):
                        # file-local literal assignments to this name (all of them: conservative superset)
                        values = {_literal_value(e) for n, e in local.findall(clean) if n == value}
                        values.discard(None)
                        resolved = [('prefix', v.split('$', 1)[0]) if '$' in v else ('exact', v) for v in values]
                else:
                    resolved = [(kind, value)]
                if method == 'getKeys.startsWith':
                    resolved = [('prefix', v) for _, v in resolved]
                resolved = [(k, v) for k, v in resolved if v != '']  # '$x...' heads stay unresolved
                if not resolved:
                    unresolved.setdefault(f"{path}|{method}|{re.sub(r'\s+', ' ', arg)}", []).append(site)
                for k, v in resolved:
                    keys.setdefault(f'{k}:{v}', []).append(site)
        elif path.endswith('.kt'):
            clean = _strip_comments(text)
            kconsts = dict(KT_CONST.findall(clean))
            for m in KT_FILE.finditer(clean):
                name = m.group(1) or kconsts.get(m.group(2))
                if name is None:
                    unresolved.setdefault(f'{path}|getSharedPreferences|{m.group(2)}', []).append(f'{path}:{clean.count(chr(10), 0, m.start()) + 1}@{label}')
                    continue
                kt_files.setdefault(name, []).append(f'{path}:{clean.count(chr(10), 0, m.start()) + 1}@{label}')
            if 'FlutterSharedPreferences' in clean:
                for m in KT_FLUTTER_KEY.finditer(clean):
                    keys.setdefault(f"{'prefix' if m.group(2) else 'exact'}:{m.group(1)}", []).append(f'{path}:{clean.count(chr(10), 0, m.start()) + 1}@{label}')
    return {'keys': keys, 'unresolvedSites': unresolved, 'nativePrefsFiles': kt_files}


def _wanted(path):
    if path.endswith('.dart'):
        return path.startswith(DART_ROOTS) and ('/lib/' in path or path.startswith('lib/')) and not path.endswith('.g.dart')
    if path.endswith('.kt'):
        return path.startswith(KT_ROOTS) and '/src/main/' in path
    return False


def worktree_sources(root=ROOT):
    for f in sorted(root.rglob('*')):
        rel = f.relative_to(root).as_posix()
        if f.is_file() and _wanted(rel) and '/build/' not in rel and '/.dart_tool/' not in rel and not rel.startswith(('.', 'build/')):
            yield ('worktree', rel, f.read_text(errors='replace'))


def rev_sources(rev, repo=ROOT):
    names = subprocess.run(['git', '-C', str(repo), 'ls-tree', '-r', '--name-only', rev], capture_output=True, text=True, check=True).stdout.split('\n')
    for rel in names:
        if rel and _wanted(rel) and '/build/' not in rel:
            text = subprocess.run(['git', '-C', str(repo), 'show', f'{rev}:{rel}'], capture_output=True, check=True).stdout.decode(errors='replace')
            yield (rev, rel, text)


def merge(inventories):
    out = {'keys': {}, 'unresolvedSites': {}, 'nativePrefsFiles': {}}
    for inv in inventories:
        for section in out:
            for k, v in inv[section].items():
                out[section].setdefault(k, []).extend(v)
    return out


def unclassified(inv, table):
    """Everything the scan found that the classification table does not list (must be empty)."""
    listed = {f"{e['match']}:{e['key']}" for e in table['flutterKeys']}
    return {
        'keys': sorted(set(inv['keys']) - listed),
        'unresolvedSites': sorted(set(inv['unresolvedSites']) - {e['site'] for e in table['unresolvedSites']}),
        'nativePrefsFiles': sorted(set(inv['nativePrefsFiles']) - {e['file'] for e in table['nativePrefsFiles']}),
    }


if __name__ == '__main__':
    args = sys.argv[1:]
    def option(name):
        if name not in args:
            return None
        i = args.index(name)
        values = []
        for a in args[i + 1:]:
            if a.startswith('--'):
                break
            values.append(a)
        return values
    revs = option('--rev') or []
    root = option('--root')
    if revs:
        inv = merge(scan_sources(rev_sources(r)) for r in revs)
    else:
        inv = scan_sources(worktree_sources(Path(root[0]).resolve() if root else ROOT))
    if '--check' in args:
        # Q2 release gate: the actual release code (a release worktree or rev) against the contract table.
        table = json.loads((ROOT / 'contracts/campaign-control-v2/prefs-key-classification.json').read_text())
        missing = unclassified(inv, table)
        if any(missing.values()):
            print('UNCLASSIFIED prefs inventory ' + json.dumps(missing, ensure_ascii=False))
            sys.exit(1)
        print('PASS prefs inventory: unclassified 0')
    else:
        print(json.dumps(inv, indent=1, sort_keys=True, ensure_ascii=False))
