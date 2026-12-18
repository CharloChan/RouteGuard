"""Protected target inspection for signed desktop .app bundles and native Mach-O CLIs.

App/CLI scope is validated by the daemon; IPC never accepts arbitrary executable commands.
"""
import fcntl
import getpass
import hashlib
import os
import platform
import plistlib
import re
import shlex
import subprocess
from pathlib import Path

from guardlib import cmd

CODESIGN_VERIFY_TIMEOUT = 30


def _codesign_verify(path, check=True):
    """Verify a binary's Mach-O code signature with generous large-binary budget and one retry on timeout."""
    argv = ['/usr/bin/codesign', '--verify', '--ignore-resources', str(path)]
    try:
        return cmd(argv, timeout=CODESIGN_VERIFY_TIMEOUT, check=check)
    except subprocess.TimeoutExpired:
        return cmd(argv, timeout=CODESIGN_VERIFY_TIMEOUT, check=check)

_GENERIC_BUNDLE_LEAVES = frozenset(
    {
        'app', 'mac', 'macos', 'osx', 'desktop', 'client', 'helper', 'main',
        'release', 'beta', 'dev', 'nightly', 'canary', 'gui', 'ui', 'core',
    }
)


def _canonical_path(path: Path) -> Path:
    """Resolve symlinks AND return real APFS on-disk casing on macOS (matching proc_pidpath & Mihomo)."""
    resolved = path.resolve()
    f_getpath = getattr(fcntl, 'F_GETPATH', None)
    if f_getpath is None:
        return resolved
    flags = os.O_RDONLY | getattr(os, 'O_CLOEXEC', 0)
    try:
        fd = os.open(str(resolved), flags)
    except OSError:
        return resolved
    try:
        raw = fcntl.fcntl(fd, f_getpath, b'\x00' * 1024)
        text = raw.split(b'\x00', 1)[0].decode('utf-8', 'surrogateescape')
        return Path(text) if text else resolved
    except OSError:
        return resolved
    finally:
        os.close(fd)

FORBIDDEN_BUNDLES = (
    'com.apple.',
    'com.northpolesec.santa',
    'local.guard.',
    'local.routeguard',
    'io.github.clash',
    'com.clash',
    'mihomo.party',
    'party.mihomo',
    'org.mihomo-party',
    'com.follow.clash',
    'moe.elaina.clash',
)
FORBIDDEN_APP_SUBSTRINGS = ('clash', 'mihomo', 'santa')

FORBIDDEN_CLI_PREFIXES = (
    '/System/',
    '/usr/bin/',
    '/usr/sbin/',
    '/bin/',
    '/sbin/',
    '/Library/Application Support/LocalRouteGuard/',
    '/Library/Application Support/clash-verge-service/',
    '/Applications/Santa.app/',
    '/Applications/Clash Verge.app/',
    '/Applications/Clash Party.app/',
    '/Applications/Mihomo Party.app/',
    '/Applications/Clash Nyanpasu.app/',
    '/Applications/FlClash.app/',
)

FORBIDDEN_CLI_NAMES = frozenset(
    {
        'sh', 'bash', 'zsh', 'fish', 'dash', 'csh', 'tcsh', 'ksh',
        'python', 'python2', 'python3', 'python3.9', 'python3.10', 'python3.11', 'python3.12', 'python3.13', 'python3.14',
        'pip', 'pip3', 'uv', 'uvx',
        'node', 'npm', 'npx', 'yarn', 'pnpm', 'pnpx', 'corepack', 'bun', 'bunx', 'deno',
        'ruby', 'perl', 'php', 'java', 'javac', 'go', 'gofmt', 'rustc', 'cargo', 'rustup',
        'swift', 'swiftc', 'clang', 'clang++', 'gcc', 'g++', 'make', 'cmake', 'ninja',
        'git', 'curl', 'wget', 'ssh', 'scp', 'sftp', 'rsync',
        'sudo', 'su', 'pfctl', 'santactl', 'mihomo', 'verge-mihomo',
        'scutil', 'osascript', 'open', 'launchctl', 'route', 'ifconfig', 'ipconfig',
        'brew', 'xattr', 'codesign', 'kill', 'killall', 'pkill', 'ps',
    }
)

DISCOVERABLE_CLI_NAMES = (
    'claude',
    'codex',
    'gemini',
    'opencode',
    'aider',
    'goose',
    'cursor-agent',
    'cline',
    'qwen',
    'kimi',
    'amp',
    'droid',
    'kiro',
)

MACHO_MAGICS = (
    b'\xcf\xfa\xed\xfe',
    b'\xfe\xed\xfa\xcf',
    b'\xca\xfe\xba\xbe',
    b'\xbe\xba\xfe\xca',
)


def _is_macho_executable(resolved: Path) -> bool:
    if not resolved.is_file() or not os.access(resolved, os.X_OK):
        return False
    try:
        with resolved.open('rb') as f:
            magic = f.read(4)
    except OSError:
        return False
    if magic not in MACHO_MAGICS:
        return False
    return 'executable' in cmd(['/usr/bin/file', '-b', str(resolved)], timeout=5).stdout


def _extract_shell_exec_target(resolved: Path, text: str):
    """Extract an absolute/relative Mach-O target from a simple POSIX shell wrapper (`exec ...`)."""
    first_line = text.splitlines()[0] if text else ''
    if not any(tok in first_line for tok in ('/sh', '/bash', '/zsh', 'env sh', 'env bash', 'env zsh')):
        return None
    for raw_line in text.splitlines()[1:40]:
        line = raw_line.strip()
        if not line or line.startswith('#'):
            continue
        if not line.startswith('exec '):
            continue
        try:
            tokens = shlex.split(line[5:])
        except ValueError:
            continue
        if not tokens:
            continue
        cand_raw = tokens[0]
        if cand_raw.startswith(('$', '`')) or cand_raw.lower() in FORBIDDEN_CLI_NAMES:
            continue
        cand = Path(cand_raw)
        if not cand.is_absolute():
            cand = (resolved.parent / cand).resolve()
        else:
            cand = cand.resolve()
        if cand.name.lower() not in FORBIDDEN_CLI_NAMES and _is_macho_executable(cand):
            return cand
    return None


def _matches_cli_binary_name(entry_name: str, cli_name: str) -> bool:
    if entry_name == cli_name:
        return True
    low = entry_name.lower()
    base = cli_name.lower()
    if not low.startswith(base + '-'):
        return False
    suffix = low[len(base) + 1:]
    return any(tok in suffix for tok in ('darwin', 'macos', 'osx', 'arm64', 'aarch64', 'x64', 'x86_64', 'bin'))


def _unwrap_native_cli(resolved: Path, cli_name: str):
    """Unwrap shell or package launcher shims to their bundled native Darwin Mach-O binary."""
    if _is_macho_executable(resolved):
        return resolved
    if not resolved.is_file():
        return None
    try:
        with resolved.open('rb') as handle:
            head = handle.read(8192)
    except OSError:
        return None
    if not head.startswith(b'#!'):
        return None

    shell_target = _extract_shell_exec_target(resolved, head.decode('utf-8', 'ignore'))
    if shell_target is not None:
        return shell_target

    # Candidate package roots for standard npm/pnpm/yarn/bun/libexec layouts (bin/<name>.js -> pkg root).
    pkg_root = resolved.parent.parent if resolved.parent.name == 'bin' else resolved.parent
    search_roots = []
    for base in (pkg_root / 'node_modules', pkg_root / 'vendor', pkg_root / 'libexec', pkg_root / 'bin', pkg_root.parent):
        if base.is_dir() and base not in search_roots:
            search_roots.append(base)

    arch = platform.machine().lower()
    preferred_tokens = ('arm64', 'aarch64') if arch in ('arm64', 'aarch64') else ('x64', 'x86_64')
    matches_found = []
    seen = set()

    def walk(root: Path, depth: int):
        if depth > 6 or len(matches_found) >= 12:
            return
        try:
            entries = list(root.iterdir())
        except OSError:
            return
        for entry in entries:
            if entry.is_symlink():
                continue
            name_low = entry.name.lower()
            if entry.is_dir():
                # Avoid unrelated huge subtrees when scanning sibling scope directory.
                if root == pkg_root.parent and cli_name.lower() not in name_low:
                    continue
                if name_low in ('.git', 'docs', 'test', 'tests', 'dist', 'src', 'types'):
                    continue
                walk(entry, depth + 1)
            elif entry.is_file() and _matches_cli_binary_name(entry.name, cli_name):
                real = entry.resolve()
                if real not in seen and real.name.lower() not in FORBIDDEN_CLI_NAMES and _is_macho_executable(real):
                    seen.add(real)
                    matches_found.append(real)

    for sr in search_roots:
        walk(sr, 0)
        if matches_found:
            break

    if not matches_found:
        return None
    if len(matches_found) == 1:
        return matches_found[0]

    def score(p: Path):
        s = str(p).lower()
        return (
            0 if p.name == cli_name else 1,
            0 if ('darwin' in s or 'macos' in s) else 1,
            0 if any(t in s for t in preferred_tokens) else 1,
            len(s),
        )

    matches_found.sort(key=score)
    return matches_found[0]


_VERSION_DIR_RE = re.compile(r'^(?:v?[0-9]+(?:\.[0-9A-Za-z._-]+)*|[0-9a-fA-F]{8,64}|(?:generation|build|rev)-[0-9A-Za-z._-]+)$')
_SEMVER_DIR_RE = re.compile(r'^v?[0-9]+\.[0-9]+(?:\.[0-9A-Za-z._-]+)*$')
_VERSION_CONTAINERS = ('versions', 'releases', 'runtime-generations', 'builds', 'revisions')


def _cli_match_prefix(resolved: Path) -> str:
    """Keep versioned CLI/helper layouts (versions/<ver-or-hash>, releases/<ver>, runtime-generations/<gen>, Cellar/<pkg>/<ver>) protected across updates."""
    if (
        resolved.parent.name == 'versions'
        and not resolved.parent.parent.name.endswith('.framework')
        and _VERSION_DIR_RE.fullmatch(resolved.name)
    ):
        return str(resolved.parent) + '/'
    parts = resolved.parts
    for container in _VERSION_CONTAINERS:
        if container in parts:
            idx = parts.index(container)
            if (
                idx > 0
                and not parts[idx - 1].endswith('.framework')
                and len(parts) > idx + 1
                and _VERSION_DIR_RE.fullmatch(parts[idx + 1])
            ):
                return str(Path(*parts[: idx + 1])) + '/'
    if 'Cellar' in parts:
        idx = parts.index('Cellar')
        if len(parts) > idx + 2 and parts[idx + 1]:
            return str(Path(*parts[: idx + 2])) + '/'
    return ''


def _companion_match_prefix(resolved: Path, data_root: Path) -> str:
    """Derive a stable update-resilient prefix for a companion binary inside a target's own data root."""
    res_str = str(resolved)
    root_prefix = str(data_root).rstrip('/') + '/'
    cli_pref = _cli_match_prefix(resolved)
    if cli_pref and cli_pref.startswith(root_prefix):
        return cli_pref
    try:
        rel_parts = resolved.relative_to(data_root).parts
    except ValueError:
        rel_parts = ()
    # Generalize versioned or atomic-swap slot subdirectories inside the target's own data root
    # (e.g. Claude/claude-code/2.1.334/.../claude.app/ or Claude/claude-code-fixed/a/claude.app/).
    for idx in range(1, max(1, len(rel_parts) - 1)):
        parent_seg = rel_parts[idx - 1]
        if parent_seg.endswith('.framework') or parent_seg.endswith('.app'):
            break
        if _SEMVER_DIR_RE.fullmatch(rel_parts[idx]):
            return str(data_root.joinpath(*rel_parts[:idx])) + '/'
        if (
            idx + 1 < len(rel_parts)
            and rel_parts[idx + 1].endswith('.app')
            and re.fullmatch(r'[a-zA-Z0-9]{1,2}|current|active|latest', rel_parts[idx])
        ):
            return str(data_root.joinpath(*rel_parts[:idx])) + '/'
    if '.app/Contents/' in res_str:
        return res_str.split('.app/Contents/', 1)[0] + '.app/Contents/'
    return cli_pref or res_str


_COMPANION_SKIP_DIRS = frozenset(
    {
        '.git',
        'aside',
        'logs',
        'log',
        'cache',
        'caches',
        'tmp',
        'temp',
        'sessions',
        'conversations',
        'history',
        'blobs',
        'blob_storage',
        'local storage',
        'indexeddb',
        'code cache',
        'gpucache',
        'crashpad',
        'service worker',
        'session storage',
        'shared dictionary',
        'shared_proto_db',
        'webstorage',
        'file system',
        'file-history',
        'paste-cache',
        'shell-snapshots',
        'telemetry',
        'dawngraphitecache',
        'graphitedawncache',
        'dawncache',
        'dawnv8cache',
    }
)
_CODESIGN_CACHE = {}


def _should_skip_companion_dir(name: str) -> bool:
    if name.startswith('.'):
        return True
    low = name.lower()
    if low in _COMPANION_SKIP_DIRS:
        return True
    if low.endswith('.noindex') and low[:-8] in _COMPANION_SKIP_DIRS:
        return True
    return False


def _has_macho_magic(path: Path) -> bool:
    try:
        if not path.is_file() or not os.access(path, os.X_OK):
            return False
        with path.open('rb') as handle:
            return handle.read(4) in MACHO_MAGICS
    except OSError:
        return False


def _cached_codesign_identity(path: Path):
    """Return (team_id, identifier) for a binary, cached by (path, st_dev, st_ino, st_mtime_ns)."""
    try:
        st = path.stat()
    except OSError:
        return '', ''
    key = (str(path), st.st_dev, st.st_ino, st.st_mtime_ns)
    if key in _CODESIGN_CACHE:
        return _CODESIGN_CACHE[key]
    detail = cmd(['/usr/bin/codesign', '-dv', '--verbose=4', str(path)], timeout=5, check=False).stderr
    fields = dict(x.split('=', 1) for x in detail.splitlines() if '=' in x)
    value = (fields.get('TeamIdentifier', ''), fields.get('Identifier', ''))
    if len(_CODESIGN_CACHE) >= 256:
        _CODESIGN_CACHE.clear()
    _CODESIGN_CACHE[key] = value
    return value


def _home_for_manifest(m):
    if not isinstance(m, dict):
        return None
    if m.get('home'):
        return Path(m['home'])
    if m.get('user'):
        return Path('/Users') / m['user']
    return None


def _target_data_roots(name: str, bundle_id: str, home):
    """Standard macOS per-target user data directories where apps/CLIs store self-updating helper daemons."""
    if not home:
        return []
    home = Path(home)
    roots_out = []
    seen = set()

    def add(p: Path):
        s = str(p)
        if s not in seen:
            seen.add(s)
            roots_out.append(p)

    clean_name = (name or '').strip()
    low_name = clean_name.lower()
    if re.fullmatch(r'[a-z0-9][a-z0-9._-]{1,63}', low_name):
        add(home / ('.' + low_name))
        add(home / '.local/share' / low_name)
    if clean_name and '/' not in clean_name and '..' not in clean_name:
        add(home / 'Library/Application Support' / clean_name)
    clean_bid = (bundle_id or '').strip()
    if clean_bid and '.' in clean_bid and not clean_bid.startswith('cli:') and '/' not in clean_bid and '..' not in clean_bid:
        add(home / 'Library/Application Support' / clean_bid)
        leaf = clean_bid.rsplit('.', 1)[-1].strip()
        low_leaf = leaf.lower()
        if (
            low_leaf
            and low_leaf != low_name
            and low_leaf not in _GENERIC_BUNDLE_LEAVES
            and re.fullmatch(r'[a-z0-9][a-z0-9._-]{1,63}', low_leaf)
        ):
            add(home / ('.' + low_leaf))
            add(home / '.local/share' / low_leaf)
            add(home / 'Library/Application Support' / leaf)
    canonical_out = []
    canonical_seen = set()
    for p in roots_out:
        cp = _canonical_path(p) if p.exists() else p
        cs = str(cp)
        if cs not in canonical_seen:
            canonical_seen.add(cs)
            canonical_out.append(cp)
    return canonical_out


def _discover_companion_binaries(name: str, bundle_id: str, team_id: str, main_exec: str, home, app_bundle_root: str = ''):
    """Discover same-TeamID (or same-name unsigned CLI) helper/daemon Mach-O binaries in a target's own user data roots."""
    if not home:
        return [], []
    binaries = []
    prefixes = []
    seen_bins = set()
    main_real = str(Path(main_exec).resolve()) if main_exec else ''

    def walk(folder: Path, data_root: Path, depth: int):
        if depth > 7 or len(binaries) >= 24:
            return
        try:
            with os.scandir(folder) as it:
                entries = sorted(it, key=lambda x: x.name)
        except OSError:
            return
        for entry in entries:
            try:
                if entry.is_symlink():
                    continue
                if entry.is_dir(follow_symlinks=False):
                    if _should_skip_companion_dir(entry.name):
                        continue
                    walk(Path(entry.path), data_root, depth + 1)
                    continue
                if not entry.is_file(follow_symlinks=False):
                    continue
                if not (entry.stat(follow_symlinks=False).st_mode & 0o111):
                    continue
            except OSError:
                continue
            entry_path = Path(entry.path)
            if not _has_macho_magic(entry_path):
                continue
            resolved = _canonical_path(entry_path)
            res_str = str(resolved)
            if res_str in seen_bins or res_str == main_real:
                continue
            if app_bundle_root and res_str.startswith(app_bundle_root):
                continue
            if any(res_str.startswith(pref) for pref in FORBIDDEN_CLI_PREFIXES):
                continue
            if not _is_macho_executable(resolved):
                continue
            if team_id:
                c_team, c_ident = _cached_codesign_identity(resolved)
                if c_team != team_id or c_ident.startswith(FORBIDDEN_BUNDLES):
                    continue
            else:
                if resolved.name.lower() in FORBIDDEN_CLI_NAMES or resolved.name != name:
                    continue
                c_team, c_ident = '', ''
            seen_bins.add(res_str)
            binaries.append({'path': resolved, 'teamID': c_team, 'identifier': c_ident})
            pref = _companion_match_prefix(resolved, data_root)
            if pref not in prefixes:
                prefixes.append(pref)

    for root in _target_data_roots(name, bundle_id, home):
        if root.is_dir() and not root.is_symlink():
            walk(root, root, 0)
    return binaries, sorted(prefixes)


def unmatched_companion_process(path: str, m) -> bool:
    """Fast runtime check catching newly-downloaded same-TeamID helper daemons inside a protected target's own data roots."""
    if not path or not isinstance(m, dict):
        return False
    home = _home_for_manifest(m)
    if not home:
        return False
    for a in m.get('apps', []):
        name = a.get('name', '')
        bundle_id = a.get('bundleID', '')
        team_id = a.get('teamID', '')
        data_roots = _target_data_roots(name, bundle_id, home)
        if not any(path.startswith(str(r) + '/') for r in data_roots):
            continue
        p = Path(path)
        if any(path.startswith(pref) for pref in FORBIDDEN_CLI_PREFIXES):
            continue
        if team_id:
            c_team, c_ident = _cached_codesign_identity(p)
            if c_team == team_id and not c_ident.startswith(FORBIDDEN_BUNDLES):
                return True
        elif p.name.lower() not in FORBIDDEN_CLI_NAMES and p.name == name:
            return True
    return False


def _target_patterns(a):
    """Yield (value, is_prefix) pairs covering a target's primary path plus any discovered companion prefixes."""
    if a.get('kind') == 'cli':
        prefix = a.get('matchPrefix') or ''
        if prefix:
            yield (prefix, True)
        elif a.get('executable'):
            yield (a['executable'], False)
    else:
        yield (a.get('matchPrefix') or (a['path'].rstrip('/') + '/Contents/'), True)
    for extra in a.get('extraPrefixes') or []:
        if not isinstance(extra, str) or not extra:
            continue
        yield (extra, extra.endswith('/'))


def roots(m):
    out = []
    for a in m['apps']:
        for value, _ in _target_patterns(a):
            if value not in out:
                out.append(value)
    return out


def matches(path, m):
    for a in m['apps']:
        for value, is_prefix in _target_patterns(a):
            if is_prefix:
                if path.startswith(value):
                    return True
            elif path == value:
                return True
    return False


class _Matcher:
    """Per-configuration path -> protected app lookup. Patterns and data roots are prepared once;
    results are memoised by path, except paths inside a target's data roots, whose answer depends
    on the binary's current signature (re-read through the stat-keyed codesign cache)."""

    MEMO_LIMIT = 8192

    def __init__(self, m):
        self.apps_ref = m.get('apps')
        home = _home_for_manifest(m)
        self.apps = []
        for a in m.get('apps', []):
            single = {**m, 'apps': [a]}
            roots = tuple(str(r) + '/' for r in _target_data_roots(a.get('name', ''), a.get('bundleID', ''), home)) if home else ()
            self.apps.append((a.get('path'), roots, single))
        self.memo = {}

    def owner(self, path):
        cached = self.memo.get(path, self)
        if cached is not self:
            return cached
        result, volatile = None, False
        for app_path, roots, single in self.apps:
            if matches(path, single):
                result = app_path
                break
            if any(path.startswith(root) for root in roots):
                volatile = True
                if unmatched_companion_process(path, single):
                    result = app_path
                    break
        if not volatile:
            if len(self.memo) >= self.MEMO_LIMIT:
                self.memo.clear()
            self.memo[path] = result
        return result


_MATCHERS = {}


def owning_app(path, m):
    """The protected app (its saved path) that a process path belongs to, or None."""
    if not path or not isinstance(m, dict):
        return None
    key = id(m.get('apps'))
    matcher = _MATCHERS.get(key)
    if matcher is None or matcher.apps_ref is not m.get('apps'):
        if len(_MATCHERS) >= 8:
            _MATCHERS.clear()
        matcher = _MATCHERS[key] = _Matcher(m)
    return matcher.owner(path)


def regexes(m):
    out = []
    for a in m['apps']:
        for value, is_prefix in _target_patterns(a):
            escaped = re.escape(value).replace(r'\ ', ' ')
            pattern = ('^' + escaped + '.*') if is_prefix else ('^' + escaped + '$')
            if pattern not in out:
                out.append(pattern)
    return out


_DOMAIN = re.compile(r'(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}')

# Service domains are found automatically: declared in the app's signature, or learned from
# the connections the app (or a system component working for it) actually makes.
DOMAIN_SOURCES = ('declaredDomains', 'learnedDomains')


def service_domains(m):
    """Signature-declared and learned domains of every protected app, in that order."""
    out = []
    for key in DOMAIN_SOURCES:
        for a in (m or {}).get('apps', []):
            for name in a.get(key) or []:
                if name not in out:
                    out.append(name)
    return out


def declared_domains(bundle_path):
    """Domains the developer ties to the app in its signature (associated domains)."""
    xml = cmd(['/usr/bin/codesign', '-d', '--entitlements', '-', '--xml', str(bundle_path)], timeout=5, check=False).stdout
    try:
        entitlements = plistlib.loads(xml.encode()) if xml.strip() else {}
    except (ValueError, plistlib.InvalidFileException):
        raise ValueError('无法读取应用签名权限') from None
    out = []
    for item in entitlements.get('com.apple.developer.associated-domains', []) or []:
        if not isinstance(item, str) or ':' not in item:
            continue
        host = item.split(':', 1)[1].split('?', 1)[0].strip().lower()
        if host.startswith('*.'):
            host = host[2:]
        if _DOMAIN.fullmatch(host) and host not in out:
            out.append(host)
    return out


def priority_rule_lines(m):
    """Top-of-config Mihomo rules for the protected scope: processes, then service domains."""
    lines = []
    for pattern in regexes(m):
        lines += [f'AND,((PROCESS-PATH-REGEX,{pattern}),(NETWORK,UDP)),REJECT', f'PROCESS-PATH-REGEX,{pattern},GUARD_FIXED_V4']
    for name in service_domains(m):
        lines += [f'AND,((DOMAIN-SUFFIX,{name}),(NETWORK,UDP)),REJECT', f'DOMAIN-SUFFIX,{name},GUARD_FIXED_V4']
    return lines


def priority_rule_api(m):
    """The same rules as the Mihomo /rules API reports them (format verified against Mihomo)."""
    expected = []
    for pattern in regexes(m):
        expected += [('AND', f'((ProcessPathRegex,{pattern}) && (Network,udp))', 'REJECT'), ('ProcessPathRegex', pattern, 'GUARD_FIXED_V4')]
    for name in service_domains(m):
        expected += [('AND', f'((DomainSuffix,{name}) && (Network,udp))', 'REJECT'), ('DomainSuffix', name, 'GUARD_FIXED_V4')]
    return expected


def matches_service_domain(host, m):
    host = (host or '').lower().rstrip('.')
    return bool(host) and any(host == name or host.endswith('.' + name) for name in service_domains(m))


def inspect_cli(path, m, include_companions=True):
    if not isinstance(path, str) or any(c in path for c in ',\n\r\x00') or len(path) > 512:
        raise ValueError('CLI 路径不支持')
    p = Path(path)
    if not p.is_absolute():
        raise ValueError('请选择绝对路径的可执行文件')
    if not p.exists():
        raise ValueError('找不到所选 CLI 文件')
    resolved = p.resolve()
    raw_str = str(p)
    res_str = str(resolved)
    if any(raw_str.startswith(pref) or res_str.startswith(pref) for pref in FORBIDDEN_CLI_PREFIXES):
        raise ValueError('系统、代理和保护组件不能加入退出名单')
    if p.name.lower() in FORBIDDEN_CLI_NAMES or resolved.name.lower() in FORBIDDEN_CLI_NAMES:
        raise ValueError('公共解释器或系统工具（如 python/node/zsh/curl）不能直接加入拦截名单')

    native = _unwrap_native_cli(resolved, p.name)
    if native is None:
        raise ValueError('仅支持独立原生可执行程序（Mach-O）；纯脚本型 CLI 共享解释器，暂不支持直接拦截')
    resolved = native
    res_str = str(resolved)
    if any(res_str.startswith(pref) for pref in FORBIDDEN_CLI_PREFIXES):
        raise ValueError('系统、代理和保护组件不能加入退出名单')
    if resolved.name.lower() in FORBIDDEN_CLI_NAMES:
        raise ValueError('公共解释器或系统工具（如 python/node/zsh/curl）不能直接加入拦截名单')

    detail = cmd(['/usr/bin/codesign', '-dv', '--verbose=4', str(resolved)], timeout=5, check=False).stderr
    fields = dict(x.split('=', 1) for x in detail.splitlines() if '=' in x)
    team = fields.get('TeamIdentifier', '')
    ident = fields.get('Identifier', '')
    if ident.startswith(FORBIDDEN_BUNDLES):
        raise ValueError('系统、代理和保护组件不能加入退出名单')
    if re.fullmatch(r'[A-Z0-9]{10}', team) and ident:
        _codesign_verify(resolved)
        bundle_id = ident
    else:
        team = ''
        bundle_id = 'cli:' + p.name
    match_prefix = _cli_match_prefix(resolved)
    extra_prefixes = []
    if include_companions:
        _, extra_prefixes = _discover_companion_binaries(
            p.name[:100], bundle_id, team, res_str, _home_for_manifest(m)
        )
        extra_prefixes = [ep for ep in extra_prefixes if ep != match_prefix and ep != res_str]
    info = {
        'kind': 'cli',
        'path': raw_str,
        'name': p.name[:100],
        'bundleID': bundle_id,
        'teamID': team,
        'executable': res_str,
        'matchPrefix': match_prefix,
    }
    if extra_prefixes:
        info['extraPrefixes'] = extra_prefixes
    return info


def _resolve_app_layout(p: Path):
    """Support both standard macOS (.app/Contents) and Apple Silicon iOS/iPadOS (.app/WrappedBundle -> Wrapper/*.app) bundles."""
    std_plist = p / 'Contents/Info.plist'
    if std_plist.is_file():
        return {
            'info_plist': std_plist,
            'exec_dir': p / 'Contents/MacOS',
            'scan_root': p / 'Contents',
            'match_prefix': str(p).rstrip('/') + '/Contents/',
            'wrapped': False,
        }
    wrapped_link = p / 'WrappedBundle'
    wrapper_dir = p / 'Wrapper'
    if wrapped_link.is_symlink() and wrapper_dir.is_dir():
        wrapped = wrapped_link.resolve()
        if wrapped.is_dir() and wrapped.parent == wrapper_dir.resolve() and (wrapped / 'Info.plist').is_file():
            return {
                'info_plist': wrapped / 'Info.plist',
                'exec_dir': wrapped,
                'scan_root': wrapper_dir,
                'match_prefix': str(p).rstrip('/') + '/Wrapper/',
                'wrapped': True,
            }
    raise ValueError('不是完整的应用包（缺少 Info.plist）')


def inspect_app(path, m, include_companions=True):
    if not isinstance(path, str) or any(c in path for c in ',\n\r\x00') or len(path) > 512:
        raise ValueError('应用路径不支持')
    p = Path(path)
    if p.suffix != '.app':
        return inspect_cli(path, m, include_companions=include_companions)
    allowed = [Path('/Applications'), Path('/Users') / m['user'] / 'Applications']
    in_allowed = (
        p.parent in allowed
        or (p.parent.parent in allowed and p.parent.suffix != '.app' and not p.parent.is_symlink())
    )
    if not in_allowed or p.resolve() != p:
        raise ValueError('请选择 Applications 中的实体应用，不能选择链接')
    layout = _resolve_app_layout(p)
    try:
        info = plistlib.loads(layout['info_plist'].read_bytes())
    except (OSError, ValueError, plistlib.InvalidFileException):
        raise ValueError('无法读取应用 Info.plist') from None
    bid = info.get('CFBundleIdentifier', '')
    ex = info.get('CFBundleExecutable', '')
    if not bid or bid.startswith(FORBIDDEN_BUNDLES) or any(x in p.name.lower() for x in FORBIDDEN_APP_SUBSTRINGS):
        raise ValueError('系统、代理和保护组件不能加入退出名单')
    if not re.fullmatch(r'[^/\x00\r\n]{1,200}', ex):
        raise ValueError('无效的应用主程序')
    main = layout['exec_dir'] / ex
    if not main.is_file() or not str(main.resolve()).startswith(str(p) + '/'):
        raise ValueError('应用主程序越界')
    if not _is_macho_executable(main.resolve()):
        raise ValueError('仅支持原生 Mach-O 独立应用')
    detail = cmd(['/usr/bin/codesign', '-dv', '--verbose=4', str(main)], timeout=5, check=False).stderr
    fields = dict(x.split('=', 1) for x in detail.splitlines() if '=' in x)
    raw_team = fields.get('TeamIdentifier', '')
    ident = fields.get('Identifier', '')
    if ident.startswith(FORBIDDEN_BUNDLES):
        raise ValueError('系统、代理和保护组件不能加入退出名单')
    if re.fullmatch(r'[A-Z0-9]{10}', raw_team) and ident == bid:
        team = raw_team
    else:
        # Self-signed / ad-hoc / re-signed standalone .app: verify local signature integrity if present
        # and lock every executable strictly by exact BINARY SHA-256 in Santa (same hash-lock model as CLIs).
        if fields.get('Format') or fields.get('Signature'):
            verify = _codesign_verify(main, check=False)
            if verify.returncode != 0:
                raise ValueError('应用主程序签名校验失败，暂不支持')
        team = ''
    display_name = str(info.get('CFBundleDisplayName') or info.get('CFBundleName') or p.stem)[:100]
    extra_prefixes = []
    if include_companions:
        _, extra_prefixes = _discover_companion_binaries(
            display_name, bid, team, str(main), _home_for_manifest(m), app_bundle_root=layout['match_prefix']
        )
    result = {
        'kind': 'app',
        'path': str(p),
        'name': display_name,
        'bundleID': bid,
        'teamID': team,
        'executable': str(main),
    }
    if layout['wrapped']:
        result['matchPrefix'] = layout['match_prefix']
    if extra_prefixes:
        result['extraPrefixes'] = extra_prefixes
    if include_companions:
        declared = declared_domains(p)
        if declared:
            result['declaredDomains'] = declared
    return result


def _cli_search_dirs(m):
    home = Path(m.get('home') or (Path('/Users') / m['user']))
    user_dirs = [
        home / '.local/bin',
        home / '.local/share/pnpm',
        home / '.npm-global/bin',
        home / '.bun/bin',
        home / '.cargo/bin',
        home / 'go/bin',
        home / 'bin',
        home / '.volta/bin',
        home / '.fnm/current/bin',
        home / '.local/share/mise/shims',
        home / '.asdf/shims',
    ]
    nvm_root = home / '.nvm/versions/node'
    if nvm_root.is_dir():
        for ver in sorted(nvm_root.iterdir(), reverse=True):
            if (ver / 'bin').is_dir():
                user_dirs.append(ver / 'bin')
    system_dirs = [
        Path('/opt/homebrew/bin'),
        Path('/opt/homebrew/sbin'),
        Path('/usr/local/bin'),
        Path('/usr/local/sbin'),
    ]
    return user_dirs, system_dirs


def _inside_app_bundle(resolved: Path) -> bool:
    s = str(resolved)
    return '.app/Contents/' in s


def _iter_application_bundles(root: Path):
    """Yield .app bundles at depth 1 or 2 under an Applications root without crossing symlinks or entering bundles."""
    if not root.is_dir():
        return
    try:
        top_entries = sorted(root.iterdir(), key=lambda x: x.name.lower())
    except OSError:
        return
    for entry in top_entries:
        if entry.is_symlink() or not entry.is_dir():
            continue
        if entry.suffix == '.app':
            yield entry
            continue
        try:
            sub_entries = sorted(entry.iterdir(), key=lambda x: x.name.lower())
        except OSError:
            continue
        for sub in sub_entries:
            if not sub.is_symlink() and sub.is_dir() and sub.suffix == '.app':
                yield sub


def catalog(m):
    result = []
    seen_paths = set()
    for root in [Path('/Applications'), Path('/Users') / m['user'] / 'Applications']:
        for p in _iter_application_bundles(root):
            seen_paths.add(str(p))
            try:
                result.append({**inspect_app(str(p), m, include_companions=False), 'eligible': True, 'reason': ''})
            except Exception as e:
                result.append(
                    {
                        'kind': 'app',
                        'path': str(p),
                        'name': p.stem,
                        'bundleID': '',
                        'teamID': '',
                        'executable': '',
                        'eligible': False,
                        'reason': str(e)[:160],
                    }
                )

    user_dirs, system_dirs = _cli_search_dirs(m)
    all_dirs = user_dirs + system_dirs
    known_names = set(DISCOVERABLE_CLI_NAMES)
    priority_candidates = []
    extra_candidates = []

    for saved in m.get('apps', []):
        if saved.get('kind') == 'cli' and saved.get('path'):
            priority_candidates.append(Path(saved['path']))
    for folder in all_dirs:
        if not folder.is_dir():
            continue
        for name in DISCOVERABLE_CLI_NAMES:
            candidate = folder / name
            if candidate.exists() or candidate.is_symlink():
                priority_candidates.append(candidate)

    # Also auto-discover any other native standalone CLIs installed in user-owned bin dirs and /usr/local/bin.
    for folder in user_dirs + [Path('/usr/local/bin')]:
        if not folder.is_dir():
            continue
        try:
            entries = sorted(folder.iterdir(), key=lambda x: x.name.lower())
        except OSError:
            continue
        for entry in entries:
            if entry.name.startswith('.') or entry.name.lower() in FORBIDDEN_CLI_NAMES or entry.name in known_names:
                continue
            if entry.is_dir():
                continue
            extra_candidates.append(entry)

    seen_cli_real = set()

    def register_cli(cand: Path, show_if_ineligible: bool):
        raw = str(cand)
        if raw in seen_paths:
            return
        seen_paths.add(raw)
        try:
            if cand.exists() and _inside_app_bundle(cand.resolve()):
                return
        except OSError:
            pass
        try:
            info = inspect_cli(raw, m, include_companions=False)
            if info['executable'] in seen_cli_real:
                return
            seen_cli_real.add(info['executable'])
            result.append({**info, 'eligible': True, 'reason': ''})
        except Exception as e:
            if show_if_ineligible:
                result.append(
                    {
                        'kind': 'cli',
                        'path': raw,
                        'name': cand.name[:100],
                        'bundleID': '',
                        'teamID': '',
                        'executable': '',
                        'eligible': False,
                        'reason': str(e)[:160],
                    }
                )

    for cand in priority_candidates:
        register_cli(cand, show_if_ineligible=True)
    for cand in extra_candidates:
        register_cli(cand, show_if_ineligible=False)
    return result


def sha256_file(path: Path) -> str:
    """Stream SHA-256 in 1 MiB chunks to avoid multi-hundred-MB RAM spikes on large binaries (e.g. codex/claude)."""
    digest = hashlib.sha256()
    with Path(path).open('rb') as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def inventory_stat_signature(m, items):
    """Cheap kernel stat snapshot for fast-path change detection without re-hashing unchanged binaries."""
    sig = []
    for saved in (m or {}).get('apps', []):
        p = Path(saved['path'])
        try:
            lst = p.lstat()
            sig.append(('l', str(p), lst.st_dev, lst.st_ino, lst.st_size, lst.st_mtime_ns))
        except OSError:
            return None
        if saved.get('kind') == 'cli':
            parent = Path(saved.get('executable') or saved['path']).parent
            try:
                pst = parent.stat()
                sig.append(('d', str(parent), pst.st_dev, pst.st_ino, pst.st_mtime_ns))
            except OSError:
                return None
        else:
            for sub in (p / 'Contents', p / 'Contents/MacOS', p / 'Wrapper'):
                if sub.exists():
                    try:
                        dst = sub.stat()
                        sig.append(('d', str(sub), dst.st_dev, dst.st_ino, dst.st_mtime_ns))
                    except OSError:
                        return None
        for extra in saved.get('extraPrefixes') or []:
            ep = Path(extra)
            watch_dir = ep if extra.endswith('/') else ep.parent
            if watch_dir.exists():
                try:
                    est = watch_dir.stat()
                    sig.append(('e', str(watch_dir), est.st_dev, est.st_ino, est.st_mtime_ns))
                except OSError:
                    return None
    for item in items:
        ip = Path(item['path'])
        try:
            st = ip.stat()
        except OSError:
            return None
        sig.append(('f', str(ip), st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns))
    return tuple(sig)


def _append_companion_inventory(item_info, m, result, seen):
    """Include verified same-TeamID companion daemons in Santa's launch-lock inventory."""
    app_root = (item_info.get('matchPrefix') or (item_info['path'].rstrip('/') + '/Contents/')) if item_info.get('kind') != 'cli' else ''
    companions, _ = _discover_companion_binaries(
        item_info.get('name', ''),
        item_info.get('bundleID', ''),
        item_info.get('teamID', ''),
        item_info.get('executable', ''),
        _home_for_manifest(m),
        app_bundle_root=app_root,
    )
    for comp in companions:
        resolved = comp['path']
        if resolved in seen:
            continue
        seen.add(resolved)
        c_team = comp['teamID']
        c_ident = comp['identifier']
        try:
            if c_team and c_ident:
                _codesign_verify(resolved)
                sha = sha256_file(resolved)
                result.append(
                    {
                        'path': str(resolved),
                        'signingID': c_team + ':' + c_ident,
                        'sha256': sha,
                        # For generic runtime names (e.g. a private vendor-signed `node`), lock strictly
                        # by exact BINARY SHA-256 rather than a broad TeamID:node SIGNINGID rule.
                        'scopedSigningID': resolved.name.lower() not in FORBIDDEN_CLI_NAMES,
                        'companion': True,
                    }
                )
            else:
                sha = sha256_file(resolved)
                result.append(
                    {
                        'path': str(resolved),
                        'signingID': '',
                        'sha256': sha,
                        'scopedSigningID': False,
                        'companion': True,
                    }
                )
        except (FileNotFoundError, RuntimeError):
            # Mutable app data roots can atomically swap/delete transient staging copies mid-walk.
            # If the file still exists, codesign failed on a real binary and must still raise.
            if not resolved.exists():
                continue
            raise


def inventory(m=None):
    m = m or {'user': os.environ.get('USER') or getpass.getuser()}
    apps = m['apps'] if 'apps' in m else [inspect_app('/Applications/Google Chrome.app', m)]
    result = []
    seen = set()
    inspected = []
    for saved in apps:
        item_info = inspect_app(saved['path'], m)
        inspected.append(item_info)
        if item_info.get('kind') == 'cli':
            # For signed CLIs with a TeamID, allow version-folder minor upgrades only if explicitly re-prepared;
            # while armed, executable path + TeamID + bundleID must remain consistent.
            if item_info['teamID'] != saved.get('teamID', '') or item_info['bundleID'] != saved.get('bundleID', ''):
                raise RuntimeError('CLI 签名身份已变化，请重新检查配置')
            resolved = Path(item_info['executable'])
            if resolved not in seen:
                seen.add(resolved)
                sha = sha256_file(resolved)
                has_team = bool(item_info['teamID'])
                result.append(
                    {
                        'path': str(resolved),
                        'signingID': (item_info['teamID'] + ':' + item_info['bundleID']) if has_team else '',
                        'sha256': sha,
                        'scopedSigningID': has_team,
                    }
                )
            continue

        if any(item_info[k] != saved.get(k) for k in ('bundleID', 'teamID', 'executable')):
            raise RuntimeError('应用签名身份已变化，请重新检查配置')
        layout = _resolve_app_layout(Path(item_info['path']))
        for p in layout['scan_root'].rglob('*'):
            if not p.is_file() or not os.access(p, os.X_OK):
                continue
            resolved = p.resolve()
            if not str(resolved).startswith(item_info['path'] + '/'):
                raise RuntimeError('应用包含包外可执行文件，暂不支持')
            if resolved in seen:
                continue
            seen.add(resolved)
            if not _is_macho_executable(resolved):
                continue
            # Verify executable code signatures; bundle resource/Finder metadata is not an execution identity.
            if item_info['teamID']:
                _codesign_verify(resolved)
                fields = dict(
                    x.split('=', 1)
                    for x in cmd(['/usr/bin/codesign', '-dv', '--verbose=4', str(resolved)], timeout=5).stderr.splitlines()
                    if '=' in x
                )
                if fields.get('TeamIdentifier') != item_info['teamID']:
                    raise RuntimeError('应用包含其他签名方的可执行组件，暂不支持')
                sid = fields.get('Identifier', '')
                if not sid:
                    raise RuntimeError('缺少可执行组件签名标识')
                result.append(
                    {
                        'path': str(resolved),
                        'signingID': item_info['teamID'] + ':' + sid,
                        'sha256': sha256_file(resolved),
                        'scopedSigningID': sid == item_info['bundleID'] or sid.startswith(item_info['bundleID'] + '.'),
                    }
                )
            else:
                detail = cmd(['/usr/bin/codesign', '-dv', '--verbose=4', str(resolved)], timeout=5, check=False).stderr
                fields = dict(x.split('=', 1) for x in detail.splitlines() if '=' in x)
                if fields.get('Identifier', '').startswith(FORBIDDEN_BUNDLES):
                    raise RuntimeError('系统、代理和保护组件不能加入退出名单')
                if fields.get('Format') or fields.get('Signature'):
                    _codesign_verify(resolved)
                result.append(
                    {
                        'path': str(resolved),
                        'signingID': '',
                        'sha256': sha256_file(resolved),
                        'scopedSigningID': False,
                    }
                )
        if not any(x['path'] == item_info['executable'] for x in result):
            raise RuntimeError('找不到应用主程序')
    # Collect companion daemons only after every primary target executable has been recorded so
    # an earlier app's data-root scan can never shadow a later primary CLI executable.
    for item_info in inspected:
        _append_companion_inventory(item_info, m, result, seen)
    return sorted(result, key=lambda x: x['path'])
