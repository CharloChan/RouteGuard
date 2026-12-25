"""System components acting for a protected app (WebKit networking, login sheets).

macOS records a "responsible process" for every process (the attribution Activity Monitor
and privacy prompts use). A process under /System/ whose responsible process is a protected
app is that app's delegate: its connections are the app's traffic, but their process path is
the shared system component, so path rules cannot route them. Their sockets are mapped to
Clash connections by local address, so the resident can require (and learn) the fixed path.
"""
import ctypes
import re
import subprocess

from guardlib import cmd, processes
from protected_apps import owning_app

SYSTEM_PREFIX = '/System/'

_libsystem = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
try:
    _responsible = _libsystem.responsibility_get_pid_responsible_for_pid
    _responsible.restype = ctypes.c_int
    _responsible.argtypes = [ctypes.c_int]
except AttributeError:
    _responsible = None


def responsible_pid(pid):
    if _responsible is None:
        raise RuntimeError('系统未提供责任进程查询，无法确认系统组件代发的连接')
    return _responsible(int(pid))


def delegate_processes(m, procs=None):
    """{pid: protected app path} for system components working for a running protected app."""
    procs = processes() if procs is None else procs
    owners = {}
    for pid, path in procs.items():
        app = owning_app(path, m)
        if app:
            owners[pid] = app
    if not owners:
        return {}
    out = {}
    for pid, path in procs.items():
        if pid in owners or not path.startswith(SYSTEM_PREFIX):
            continue
        owner = owners.get(responsible_pid(pid))
        if owner:
            out[pid] = owner
    return out


_LSOF_NAME = re.compile(r'^n(?:\[?([0-9a-fA-F.:*]+?)\]?):(\d+)(?:->|$)')


def socket_owners(delegates, heartbeat=None):
    """{(local ip, local port as str): app path} for the delegates' open sockets."""
    if not delegates:
        return {}
    pids = ','.join(str(int(p)) for p in sorted(delegates))
    try:
        out = cmd(['/usr/sbin/lsof', '-nP', '-a', '-p', pids, '-i', '-Fpn'], timeout=3, check=False).stdout
    except subprocess.TimeoutExpired:
        if heartbeat:
            heartbeat()
        out = cmd(['/usr/sbin/lsof', '-nP', '-a', '-p', pids, '-i', '-Fpn'], timeout=5, check=False).stdout
    owners = {}
    current = None
    for line in out.splitlines():
        if line.startswith('p'):
            current = delegates.get(int(line[1:]))
        elif line.startswith('n') and current:
            match = _LSOF_NAME.match(line)
            if match:
                owners[(match[1], match[2])] = current
    return owners


def delegate_sockets(m, heartbeat=None):
    return socket_owners(delegate_processes(m), heartbeat=heartbeat)
