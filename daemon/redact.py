"""Unified redaction pipeline for exported diagnostic reports.

Strips ANSI escapes, PEM keys/certs, HTTP credentials, API/JWT tokens, emails,
and local macOS usernames (`/Users/<name>/...` -> `~/...`) while preserving
structural fields and diagnostic usefulness.
"""
import re

_SENSITIVE_KEYS = frozenset(
    {
        'password',
        'passwd',
        'pwd',
        'secret',
        'controllersecret',
        'controller_secret',
        'token',
        'access_token',
        'refresh_token',
        'apikey',
        'api_key',
        'authorization',
        'proxy-authorization',
        'cookie',
        'set-cookie',
        'obfs-password',
        'private',
        'privatekey',
        'credential',
    }
)

_PATTERNS = (
    (re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]'), ''),
    (re.compile(r'-----BEGIN [^-]*(?:PRIVATE KEY|CERTIFICATE)-----.*?(?:-----END [^-]+-----|$)', re.I | re.S), '[redacted key]'),
    (re.compile(r'(?im)^(\s*(?:cookie|set-cookie|authorization|proxy-authorization)\s*[:=]).*$'), r'\1 [redacted]'),
    (re.compile(r'(?i)\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+'), '[redacted authorization]'),
    (
        re.compile(
            r'(?i)(["\']?(?:password|passwd|pwd|token|access[_-]?token|refresh[_-]?token|id[_-]?token|'
            r'api[_-]?key|apikey|secret|client[_-]?secret|obfs-password|subscription[_-]?url)["\']?\s*[:=]\s*)'
            r'(?:"[^"\r\n]*"|\'[^\'\r\n]*\'|[^\s,;}]+)'
        ),
        r'\1[redacted]',
    ),
    (
        re.compile(r'\b(?:sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9_]{12,}|github_pat_[A-Za-z0-9_]+|eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)\b'),
        '[redacted token]',
    ),
    (re.compile(r'\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b'), '[email]'),
    (re.compile(r'/(?:Users|home)/[^/\s"\']+'), '~'),
)


def redact_text(value: str) -> str:
    if not isinstance(value, str) or not value:
        return value
    out = value
    for pattern, repl in _PATTERNS:
        out = pattern.sub(repl, out)
    return out


def redact_data(obj):
    """Recursively redact a JSON-serializable diagnostic object."""
    if isinstance(obj, str):
        return redact_text(obj)
    if isinstance(obj, list):
        return [redact_data(item) for item in obj]
    if isinstance(obj, tuple):
        return [redact_data(item) for item in obj]
    if isinstance(obj, dict):
        cleaned = {}
        for k, v in obj.items():
            key_str = str(k)
            clean_key = redact_text(k) if isinstance(k, str) else k
            if key_str.lower() in _SENSITIVE_KEYS:
                cleaned[clean_key] = '[redacted]'
            else:
                cleaned[clean_key] = redact_data(v)
        return cleaned
    return obj
