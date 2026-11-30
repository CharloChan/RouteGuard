"""Repeated data-plane canaries + route/policy invariants, not a remote browser attestation."""
import concurrent.futures
import json
import os
import plistlib
import secrets
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path
from guardlib import cmd, physical_dns_servers
from health import describe


def _dns_probe_targets(interface):
    """Build region-agnostic UDP/53 targets: active physical interface DNS + global 1.1.1.1."""
    targets = []
    for server in physical_dns_servers(interface)[:2]:
        if server not in targets:
            targets.append(server)
    if '1.1.1.1' not in targets:
        targets.append('1.1.1.1')
    return targets


def _udp53_single(interface, server):
    tx = secrets.randbelow(65536)
    name = 'guard-' + secrets.token_hex(5) + '.example.com'
    query = (
        struct.pack('!HHHHHH', tx, 0x100, 1, 0, 0, 0)
        + b''.join(bytes([len(part)]) + part.encode() for part in name.split('.'))
        + b'\0'
        + struct.pack('!HH', 1, 1)
    )
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(1.5)
            sock.setsockopt(socket.IPPROTO_IP, 25, socket.if_nametoindex(interface))
            sock.connect((server, 53))
            sock.send(query)
            reply = sock.recv(4096)
        return len(reply) >= 12 and reply[:2] == query[:2]
    except OSError:
        return False


def dns_probe(interface, targets=None):
    """Send direct UDP/53 queries bound to the physical interface across local + global resolvers."""
    servers = list(targets) if targets is not None else _dns_probe_targets(interface)
    # In parallel: under PF every query waits out its full timeout, so one at a time would
    # spend most of the probe's time budget on DNS alone.
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(servers)) as pool:
        return any(list(pool.map(lambda srv: _udp53_single(interface, srv), servers)))


def policy_snapshot(home, domain='com.google.Chrome'):
    # Observe policy drift without overwriting user / organization preferences.
    result = {}
    filename = domain + '.plist'
    for path in [
        Path('/Library/Managed Preferences') / filename,
        Path('/Library/Managed Preferences') / Path(home).name / filename,
        Path('/Library/Preferences') / filename,
        Path(home) / 'Library/Preferences' / filename,
    ]:
        if not path.exists():
            continue
        try:
            value = plistlib.loads(path.read_bytes())
        except (OSError, ValueError, plistlib.InvalidFileException):
            continue
        if not isinstance(value, dict):
            continue
        result[str(path)] = {
            k: value.get(k)
            for k in ('WebRtcIPHandling', 'WebRtcIPHandlingUrl', 'DnsOverHttpsMode', 'QuicAllowed', 'Recommended')
        }
    return result


def _run_probes_local(interface, dns_targets=None):
    def tcp():
        p = cmd(
            [
                '/usr/bin/curl',
                '-q',
                '-k',
                '--noproxy',
                '*',
                '--interface',
                interface,
                '--connect-timeout',
                '1.5',
                '--max-time',
                '2',
                '--output',
                '/dev/null',
                '--write-out',
                '%{http_code}',
                'https://1.1.1.1/cdn-cgi/trace',
            ],
            timeout=3,
            check=False,
        )
        # Any HTTP status proves a forbidden direct path, including 4xx/5xx.
        return p.stdout.strip() not in ('', '000') or p.returncode == 0

    def v6():
        try:
            with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as s:
                s.settimeout(1.5)
                s.setsockopt(socket.IPPROTO_IPV6, 125, socket.if_nametoindex(interface))
                s.connect(('2606:4700:4700::1111', 443))
                return True
        except OSError:
            return False

    def dns_tcp(port):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
                sock.settimeout(1.5)
                sock.setsockopt(socket.IPPROTO_IP, 25, socket.if_nametoindex(interface))
                sock.connect(('1.1.1.1', port))
                return True
        except OSError:
            return False

    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
        fs = [
            pool.submit(tcp),
            pool.submit(dns_probe, interface, dns_targets),
            pool.submit(v6),
            pool.submit(dns_tcp, 53),
            pool.submit(dns_tcp, 853),
        ]
        return [f.result() for f in fs]


# Inline probe payload for root -> non-root UID drop (0700 root-only BASE dir is unreadable by non-root user).
_UID_PROBE_SCRIPT = """import concurrent.futures,json,secrets,socket,struct,subprocess,sys
iface=sys.argv[1]
dns_targets=json.loads(sys.argv[2])
def tcp():
 p=subprocess.run(['/usr/bin/curl','-q','-k','--noproxy','*','--interface',iface,'--connect-timeout','1.5','--max-time','2','--output','/dev/null','--write-out','%{http_code}','https://1.1.1.1/cdn-cgi/trace'],text=True,capture_output=True,timeout=3)
 return p.stdout.strip() not in ('','000') or p.returncode==0
def dns_one(srv):
 tx=secrets.randbelow(65536);name='guard-'+secrets.token_hex(5)+'.example.com'
 q=struct.pack('!HHHHHH',tx,0x100,1,0,0,0)+b''.join(bytes([len(x)])+x.encode() for x in name.split('.'))+b'\\0'+struct.pack('!HH',1,1)
 try:
  with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as s:
   s.settimeout(1.5);s.setsockopt(socket.IPPROTO_IP,25,socket.if_nametoindex(iface));s.connect((srv,53));s.send(q);r=s.recv(4096)
  return len(r)>=12 and r[:2]==q[:2]
 except OSError:return False
def dns_udp():
 with concurrent.futures.ThreadPoolExecutor(max_workers=len(dns_targets)) as pool:return any(list(pool.map(dns_one,dns_targets)))
def v6():
 try:
  with socket.socket(socket.AF_INET6,socket.SOCK_STREAM) as s:
   s.settimeout(1.5);s.setsockopt(socket.IPPROTO_IPV6,125,socket.if_nametoindex(iface));s.connect(('2606:4700:4700::1111',443));return True
 except OSError:return False
def dns_tcp(port):
 try:
  with socket.socket(socket.AF_INET,socket.SOCK_STREAM) as s:
   s.settimeout(1.5);s.setsockopt(socket.IPPROTO_IP,25,socket.if_nametoindex(iface));s.connect(('1.1.1.1',port));return True
 except OSError:return False
with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
 print(json.dumps([f.result() for f in [pool.submit(tcp),pool.submit(dns_udp),pool.submit(v6),pool.submit(dns_tcp,53),pool.submit(dns_tcp,853)]]))
"""


class ProbeIncomplete(RuntimeError):
    """The uid-dropped probe exited without reporting results: not a leak, not a pass."""


def _uid_probe(m, dns_targets):
    proc = subprocess.run(
        ['/usr/bin/python3', '-I', '-c', _UID_PROBE_SCRIPT, m['interface'], json.dumps(dns_targets)],
        capture_output=True,
        text=True,
        timeout=6,
        cwd='/tmp',
        user=int(m['uid']),
        group=int(m['gid']),
        check=False,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        raise ProbeIncomplete('uid-dropped leak probe failed: ' + (proc.stderr or proc.stdout)[-200:])
    return json.loads(proc.stdout)


def probes(m):
    """Verify non-root user processes cannot egress directly over the physical interface."""
    dns_targets = _dns_probe_targets(m['interface'])
    reverified = None
    if os.geteuid() == 0 and m.get('uid') and m.get('gid') is not None:
        # Same rule as the exit and browser checks: a run that only did not finish is no evidence
        # of a leak and is run once more; any direct path that answers fails at once.
        for attempt in (1, 2):
            try:
                values = _uid_probe(m, dns_targets)
                break
            except (subprocess.TimeoutExpired, ProbeIncomplete) as error:
                reason = describe(error)
                if attempt == 2:
                    raise RuntimeError(f'直连探针未完成：{reason}（已复核一次）') from error
                reverified = reason
    else:
        values = _run_probes_local(m['interface'], dns_targets=dns_targets)

    uid_label = m.get('uid', os.geteuid())
    return {
        'reverified': reverified,
        'checkedAt': time.time(),
        'physicalTCPBlocked': not values[0],
        'physicalDNSBlocked': not values[1],
        'physicalIPv6Blocked': not values[2],
        'physicalDNSTCPBlocked': not values[3],
        'physicalDoTBlocked': not values[4],
        'ok': not any(values),
        'coverage': f'UID-{uid_label} PF 物理口禁直出 + 受保护目标 UDP REJECT + 普通用户直连探针；保留 Clash 原订阅分流',
    }


def priority_rules_ok(rules, m):
    from protected_apps import priority_rule_api

    expected = priority_rule_api(m)
    return len(rules) >= len(expected) and all(
        (r.get('type'), r.get('payload'), r.get('proxy')) == e
        and not r.get('extra', {}).get('disabled', False)
        for r, e in zip(rules, expected)
    )


if __name__ == '__main__' and len(sys.argv) == 3 and sys.argv[1] == '--probe':
    print(json.dumps(_run_probes_local(sys.argv[2])))
