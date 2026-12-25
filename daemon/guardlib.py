#!/usr/bin/env python3
import ctypes,fcntl,hashlib,http.client,ipaddress,json,os,re,socket,stat,subprocess,time
from pathlib import Path
BASE=Path('/Library/Application Support/LocalRouteGuard')
RUN=Path('/var/run/local.routeguard')
ANCHOR='com.apple/000.local.routeguard'
PF='/sbin/pfctl'
BLOCK=(
    'pass out quick on ! lo0 inet proto tcp user 0 flags any keep state label "GUARD_UID0_OUT"\n'
    'pass out quick on ! lo0 inet proto { udp, icmp } user 0 keep state label "GUARD_UID0_OUT"\n'
    'block drop quick on ! lo0 all label "GUARD_BLOCK"\n'
)
CHROME='/Applications/Google Chrome.app/Contents/'
LABEL='local.routeguard'

class PowerInterruption(RuntimeError):
    """A trusted power interlock, kept distinct from a failed health check."""
    def __init__(self,reason):
        self.reason=reason
        super().__init__(reason)

# Exit-IP echo services on independent infrastructure (Cloudflare and AWS): an outage at one
# provider cannot make every probe fail at once and be mistaken for a broken chain.
EXIT_PROBES=(('https://api.ipify.org?format=json','api.ipify.org'),('https://checkip.amazonaws.com/','checkip.amazonaws.com'))
EXIT_PROBE_HOSTS=tuple(host for _,host in EXIT_PROBES)

def parse_probe_ip(body):
    """Exit IPv4 from an echo service body: JSON {"ip": ...}, an ip= line, or a bare address."""
    try:
        value=json.loads(body)
        candidate=value.get('ip') if isinstance(value,dict) else None
    except ValueError:
        candidate=next((x[3:] for x in body.splitlines() if x.startswith('ip=')),body.strip())
    try:return str(ipaddress.IPv4Address(str(candidate).strip()))
    except ValueError:return None

def exit_verdict(samples,expected):
    """'mismatch' if any service reports another IP; 'confirmed' if at least one reports the
    expected IP and none contradicts it; otherwise 'unconfirmed' (no service answered)."""
    ips=[s.get('ip') for s in samples]
    if any(ip is not None and ip!=expected for ip in ips):return 'mismatch'
    return 'confirmed' if expected in ips else 'unconfirmed'

class EnvironmentChange(RuntimeError):
    """The physical network changed or is not ready. Not a proxy fault: hold and recheck."""

class PauseRequested(RuntimeError):
    """An interactive user pause interrupted an in-flight start or recheck step."""

def cmd(args,data=None,timeout=8,check=True):
    p=subprocess.run(args,input=data,text=True,capture_output=True,timeout=timeout)
    if check and p.returncode:
        detail=(p.stderr or p.stdout or '').strip()[-300:]
        msg=f'rc={p.returncode}: {detail}' if detail else f'rc={p.returncode}'
        raise RuntimeError(Path(args[0]).name+' failed: '+msg)
    return p

def atomic(path,obj):
    tmp=path.with_name(path.name+'.tmp');tmp.write_text(json.dumps(obj,ensure_ascii=False,indent=2));tmp.chmod(0o600);tmp.replace(path)

class _Timebase(ctypes.Structure):_fields_=[('numer',ctypes.c_uint32),('denom',ctypes.c_uint32)]
_LIBC=ctypes.CDLL(None);_LIBC.mach_continuous_time.restype=ctypes.c_uint64
_TIMEBASE=_Timebase();_LIBC.mach_timebase_info(ctypes.byref(_TIMEBASE))
_LIBPROC=ctypes.CDLL('/usr/lib/libproc.dylib')
try:
    _RESPONSIBLE_PID=_LIBC.responsibility_get_pid_responsible_for_pid
    _RESPONSIBLE_PID.restype=ctypes.c_int
    _RESPONSIBLE_PID.argtypes=[ctypes.c_int]
except AttributeError:
    _RESPONSIBLE_PID=None
def continuous():
    return _LIBC.mach_continuous_time()*_TIMEBASE.numer/_TIMEBASE.denom/1e9

class IPC(http.client.HTTPConnection):
    def __init__(self,path,uid):super().__init__('localhost',timeout=2);self.path=Path(path);self.uid=uid
    def connect(self):
        st=self.path.lstat()
        if not stat.S_ISSOCK(st.st_mode) or st.st_uid not in (0,self.uid):raise ValueError('untrusted IPC')
        s=socket.socket(socket.AF_UNIX);s.settimeout(2)
        try:
            s.connect(str(self.path));peer=ctypes.c_uint();group=ctypes.c_uint()
            if ctypes.CDLL(None).getpeereid(s.fileno(),ctypes.byref(peer),ctypes.byref(group)) or peer.value not in (0,self.uid):raise ValueError('untrusted peer')
            end=self.path.lstat()
            if (end.st_ino,end.st_dev)!=(st.st_ino,st.st_dev):raise ValueError('IPC changed')
            self.sock=s
        except BaseException:s.close();raise

def _parse_loopback_controller(target):
    """Parse a strictly loopback HTTP controller (`127.0.0.1:PORT`, `localhost:PORT`, or `http://...`).

    Returns `(host, port)` or `None` if `target` is a Unix socket path. Rejects non-loopback hosts.
    """
    text=str(target or '').strip()
    if not text or text.startswith('/'):
        return None
    raw=text
    if '://' in raw:
        scheme,rest=raw.split('://',1)
        if scheme.lower()!='http':
            raise ValueError('仅支持本机 Unix Socket 或 http://127.0.0.1 控制接口')
        raw=rest.split('/',1)[0]
    m=re.fullmatch(r'(?:\[?([^\]:]+)\]?):(\d{1,5})',raw)
    if not m:
        raise ValueError('无效的代理控制接口地址')
    host,port=m.group(1).strip().lower(),int(m.group(2))
    if not 1<=port<=65535:
        raise ValueError('代理控制端口超出范围')
    if host in ('127.0.0.1','localhost','::1'):
        return ('127.0.0.1' if host!='::1' else '::1',port)
    try:
        addr=ipaddress.ip_address(host)
    except ValueError:
        raise ValueError('仅支持本机回环控制地址（127.0.0.1 / localhost）') from None
    if not addr.is_loopback:
        raise ValueError('拒绝连接非本机代理控制地址')
    return (str(addr),port)

def api(manifest,path,method='GET',body=None,sidecar=False):
    allowed={('GET','/version'),('GET','/configs'),('GET','/rules'),('GET','/connections'),('GET','/proxies'),('PUT','/configs?force=true'),('PATCH','/configs')}
    if (method,path) not in allowed and not (method=='DELETE' and re.fullmatch(r'/connections/[0-9a-fA-F-]{36}',path)):raise ValueError('unsupported operation')
    target=str(RUN/'core.sock') if sidecar else manifest['controller']
    headers={'Content-Type':'application/json'}
    loopback=None if sidecar else _parse_loopback_controller(target)
    if loopback is not None:
        secret=manifest.get('controllerSecret')
        if isinstance(secret,str) and secret:
            headers['Authorization']='Bearer '+secret
        c=http.client.HTTPConnection(loopback[0],loopback[1],timeout=2)
    else:
        c=IPC(target,manifest['uid'])
    try:
        c.request(method,path,json.dumps(body) if body is not None else None,headers)
        r=c.getresponse();b=r.read(16*1024*1024)
        if r.status not in (200,204):raise RuntimeError('core API status '+str(r.status))
        return json.loads(b) if b else {}
    finally:c.close()

def processes():
    lib=_LIBPROC;size=lib.proc_listallpids(None,0);pids=(ctypes.c_int*(size+256))();n=lib.proc_listallpids(pids,ctypes.sizeof(pids));out={}
    buf=ctypes.create_string_buffer(4096);cap=len(buf);raw=ctypes.addressof(buf)  # one buffer per scan
    for pid in pids[:n]:
        length=lib.proc_pidpath(pid,buf,cap)
        if length>0:out[pid]=ctypes.string_at(raw,length).decode('utf-8','replace')
    return out

def process_path(pid):
    b=ctypes.create_string_buffer(4096)
    return b.value.decode('utf-8','replace') if _LIBPROC.proc_pidpath(int(pid),b,len(b))>0 else None

class ProcessWatch:
    """Bind once per activation; read the kernel path on EVERY check, never cache liveness."""
    def __init__(self,path):self.path=str(path);self.pid=None
    def check(self):
        if self.pid is None:
            found=[pid for pid,path in processes().items() if path==self.path]
            if len(found)!=1:raise RuntimeError('power helper unavailable or ambiguous')
            self.pid=found[0]
        # A disappeared/replaced helper fails this round. Only an explicit new
        # activation may bind a replacement; there is no rediscovery retry.
        if process_path(self.pid)!=self.path:raise RuntimeError('power helper unavailable or changed')

def connections(manifest):
    response=api(manifest,'/connections')
    if not isinstance(response,dict) or 'connections' not in response:raise RuntimeError('invalid connections response')
    rows=response['connections']
    # Go encodes an empty nil slice as JSON null. It is not an API failure.
    if rows is None:return []
    if not isinstance(rows,list) or not all(isinstance(row,dict) for row in rows):raise RuntimeError('invalid connections list')
    return rows

TUI_RESET_SEQUENCE = (
    b'\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?1015l'
    b'\x1b[?1004l\x1b[?2004l\x1b[?1049l\x1b[?25h\x1b[0m'
)

def _process_ttys(pids):
    """Return controlling /dev/ttys* device paths for interactive terminal processes."""
    pid_list=[str(int(p)) for p in pids if int(p)>0]
    if not pid_list:return set()
    try:
        out=cmd(['/bin/ps','-o','tty=','-p',','.join(pid_list)],timeout=2,check=False).stdout
    except Exception:
        return set()
    ttys=set()
    for line in out.splitlines():
        name=line.strip()
        if re.fullmatch(r'ttys\d+',name):
            ttys.add('/dev/'+name)
    return ttys

def _reset_ttys(tty_paths):
    """Restore terminal mouse-tracking / bracketed-paste / alt-screen modes after killing TUI CLIs."""
    for path in sorted(tty_paths):
        if not re.fullmatch(r'/dev/ttys\d+',path):continue
        try:
            st=os.lstat(path)
            if not stat.S_ISCHR(st.st_mode):continue
            fd=os.open(path,os.O_WRONLY|os.O_NOCTTY|os.O_NONBLOCK)
            try:os.write(fd,TUI_RESET_SEQUENCE)
            finally:os.close(fd)
        except OSError:
            pass

_DESCENDANT_EXCLUDE_PREFIXES=(
    '/System/',
    '/usr/libexec/',
    '/usr/sbin/',
    '/sbin/',
    '/Library/Application Support/LocalRouteGuard/',
    '/Library/Application Support/clash-verge-service/',
    '/Library/SystemExtensions/',
    '/Applications/Clash Verge.app/',
    '/Applications/Clash Party.app/',
    '/Applications/Mihomo Party.app/',
    '/Applications/Clash Nyanpasu.app/',
    '/Applications/FlClash.app/',
    '/Applications/Santa.app/',
)

def _process_tree_meta():
    """Return {pid: (ppid, uid)} for active processes; degrades safely to {} on failure."""
    try:
        out=cmd(['/bin/ps','-axo','pid=,ppid=,uid='],timeout=2,check=False).stdout
    except Exception:
        return {}
    meta={}
    for line in out.splitlines():
        parts=line.split()
        if len(parts)!=3:continue
        try:
            pid,ppid,uid=int(parts[0]),int(parts[1]),int(parts[2])
        except ValueError:
            continue
        if pid>0:
            meta[pid]=(ppid,uid)
    return meta

def _responsible_pid(pid):
    if _RESPONSIBLE_PID is None:
        return -1
    try:
        return int(_RESPONSIBLE_PID(int(pid)))
    except Exception:
        return -1

def _self_ancestor_pids(meta):
    ancestors={os.getpid()}
    cur=os.getpid()
    for _ in range(64):
        info=meta.get(cur)
        if not info:break
        ppid=info[0]
        if ppid<=1 or ppid in ancestors:break
        ancestors.add(ppid)
        cur=ppid
    return ancestors

def _is_killable_descendant(pid,path,uid,target_uid,protected_ancestors):
    if pid<=1 or pid in protected_ancestors:
        return False
    if uid is not None:
        if uid==0:return False
        if target_uid is not None and uid!=target_uid:return False
    if not path or '/线路保护.app/' in path:
        return False
    return not any(path.startswith(pref) for pref in _DESCENDANT_EXCLUDE_PREFIXES)

def protected_descendants(root_pids,procs=None,m=None,meta=None):
    """Find non-system child/grandchild and macOS-responsible background processes spawned by protected PIDs.

    Catches orphaned MCP servers (node/python/uvx), private runtimes, and detached setsid helpers
    whose executable path lies outside the protected app bundle so they cannot survive kill as orphans.
    """
    roots={int(p) for p in root_pids if int(p)>1}
    if not roots:
        return {}
    procs=processes() if procs is None else procs
    meta=_process_tree_meta() if meta is None else meta
    target_uid=None
    if isinstance(m,dict) and m.get('uid') is not None:
        try:target_uid=int(m['uid'])
        except (TypeError,ValueError):target_uid=None
    ancestors=_self_ancestor_pids(meta)
    children={}
    for pid,(ppid,_) in meta.items():
        if pid in procs:
            children.setdefault(ppid,[]).append(pid)

    desc={}
    frontier=set(roots)
    visited=set(roots)
    while frontier:
        nxt=set()
        for parent in frontier:
            for child in children.get(parent,()):
                if child in visited:continue
                visited.add(child)
                path=procs.get(child,'')
                uid=meta.get(child,(None,None))[1]
                if _is_killable_descendant(child,path,uid,target_uid,ancestors):
                    desc[child]=path
                    nxt.add(child)
        frontier=nxt

    # Also catch double-forked / daemonized workers reparented to PID 1 while their responsible app still lives.
    for pid,path in procs.items():
        if pid in visited or pid in desc:
            continue
        uid=meta.get(pid,(None,None))[1]
        if not _is_killable_descendant(pid,path,uid,target_uid,ancestors):
            continue
        if _responsible_pid(pid) in roots:
            desc[pid]=path
    return desc

def protected_processes(m=None):
    from protected_apps import owning_app
    m=m or {}
    return {p:x for p,x in processes().items() if owning_app(x,m)}

def stop_protected_apps(m=None):
    import signal
    from protected_apps import owning_app
    killed=[];descendant_killed=[];touched_ttys=set();start=continuous();deadline=start+5;force_kill_at=start+2.6;force_kill_all_at=start+2.9;zeros=0;termed=set()
    tracked_descendants={};last_desc_scan=0.0;seen_roots=set()
    try:
        # Snapshot descendant processes BEFORE sending SIGTERM so MCP servers, private runtimes,
        # and detached setsid workers reparented to PID 1 are still tracked and cleaned up.
        while continuous()<deadline:
            now=continuous()
            found=protected_processes(m)
            procs=processes() if (found or tracked_descendants) else {}
            if tracked_descendants:
                tracked_descendants={p:path for p,path in tracked_descendants.items() if p not in found and procs.get(p)==path}
            root_set=set(found)|set(tracked_descendants)
            if root_set and (not seen_roots or (root_set-seen_roots) or now-last_desc_scan>=0.3):
                for dpid,dpath in protected_descendants(root_set,procs=procs,m=m).items():
                    if dpid not in found:
                        tracked_descendants[dpid]=dpath
                seen_roots|=root_set|set(tracked_descendants)
                last_desc_scan=now
            active={**tracked_descendants,**found}
            if not active:
                zeros+=1
                if zeros>=3:return {'signalled':sorted(set(killed)),'descendantsSignalled':sorted(set(descendant_killed)),'remaining':[],'stableZero':True}
            else:
                zeros=0
                touched_ttys.update(_process_ttys(active.keys()))
                main_paths={a['executable'] for a in (m or {}).get('apps',[])} or {CHROME+'MacOS/Google Chrome'}
                def _kill_rank(item):
                    pid,path=item
                    if pid in found:
                        return 0 if path in main_paths else 1
                    return 2
                # Never signal an Electron/Chromium app's GPU/Renderer helpers or descendants while its main
                # executable is still alive:
                # - Before force_kill_at (2.6s): main gets SIGTERM and shuts down its own helpers cleanly.
                # - At force_kill_at: SIGKILL main FIRST (macOS CrashReporter ignores SIGKILL); remaining helpers
                #   and descendants are killed on the very next 0.1s tick once main is gone (fallback at 2.9s).
                live_main_owners={o for pid,path in found.items() if path in main_paths for o in (owning_app(path,m),) if o}
                ordered=sorted(active.items(),key=_kill_rank)
                force_kill=now>=force_kill_at
                force_kill_all=now>=force_kill_all_at
                defer_helpers=(not force_kill_all) and bool(live_main_owners)
                for pid,path in ordered:
                    rank=_kill_rank((pid,path))
                    if defer_helpers:
                        if rank==1 and owning_app(path,m) in live_main_owners:
                            continue
                        if rank==2:
                            continue
                    if not force_kill and pid in termed:
                        continue
                    if processes().get(pid)==path:
                        try:
                            os.kill(pid,signal.SIGKILL if force_kill else signal.SIGTERM)
                            killed.append(pid)
                            if pid in tracked_descendants:
                                descendant_killed.append(pid)
                            termed.add(pid)
                        except ProcessLookupError:pass
            time.sleep(.1)
        procs_end=processes()
        rem_desc=[p for p,path in tracked_descendants.items() if procs_end.get(p)==path]
        return {'signalled':sorted(set(killed)),'descendantsSignalled':sorted(set(descendant_killed)),'remaining':sorted(set(protected_processes(m))|set(rem_desc)),'stableZero':False}
    finally:
        if killed and touched_ttys:
            _reset_ttys(touched_ttys)

def close_protected_connections(manifest):
    from protected_apps import owning_app
    closed=[]
    for _ in range(3):
        items=[c for c in connections(manifest) if owning_app(c.get('metadata',{}).get('processPath',''),manifest)]
        if not items:return closed
        for item in items:
            identifier=item['id']
            if not re.fullmatch(r'[0-9a-fA-F-]{36}',identifier):raise ValueError('invalid connection identifier')
            api(manifest,'/connections/'+identifier,'DELETE');closed.append(identifier)
        time.sleep(.05)
    raise RuntimeError('Protected application proxy connections did not drain')

def close_unrouted_service_connections(manifest):
    """Overlay rules only route new connections. Connections to service domains that were
    open before (from any app) stay on their old route; close them so they reconnect through
    the fixed path instead of being mistaken for a protected flow that escaped."""
    from protected_apps import matches_service_domain
    closed=[]
    for _ in range(3):
        items=[c for c in connections(manifest)
               if matches_service_domain(c.get('metadata',{}).get('host',''),manifest) and 'GUARD_FIXED_V4' not in c.get('chains',[])]
        if not items:return closed
        for item in items:
            identifier=item['id']
            if not re.fullmatch(r'[0-9a-fA-F-]{36}',identifier):raise ValueError('invalid connection identifier')
            api(manifest,'/connections/'+identifier,'DELETE');closed.append(identifier)
        time.sleep(.05)
    raise RuntimeError('Service-domain connections opened before activation did not drain')

def lan_rules(iface,policy):
    """Keep the local network usable for every app while guarded (NAS, printers, Bonjour,
    AirDrop, LAN-direct remote desktop). Internet-bound direct traffic stays blocked, and DNS
    to LAN resolvers stays blocked so nothing resolves names outside the tunnel."""
    network=ipaddress.IPv4Network(policy['network'])
    dhcp_rules(policy)  # same private/CGNAT and prefix validation as the maintenance rules
    if policy['interface']!=iface:raise ValueError('LAN policy is for another interface')
    return (f'block drop quick on {iface} inet proto {{ tcp, udp }} from ({iface}) to {network} port {{ 53, 853 }} label "GUARD_LAN_DNS"\n'
            f'pass out quick on {iface} inet from ({iface}) to {{ {network}, 224.0.0.0/4 }} keep state label "GUARD_LAN"\n'
            f'pass in quick on {iface} inet from {network} to {{ ({iface}), 224.0.0.0/4, 255.255.255.255 }} keep state label "GUARD_LAN"\n'
            'pass quick on { awdl0, llw0 } all label "GUARD_P2P"\n')

_MESH_LAN_NETS='{ 100.64.0.0/10, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 }'

def mesh_lan_rules(iface):
    """Allow peer-to-peer IPv4 mesh/VPN overlay traffic strictly within RFC 6598 + RFC 1918
    private ranges (Tailscale, Headscale, NetBird, ZeroTier, WireGuard, OpenVPN, corporate LANs)
    on non-physical interfaces while keeping DNS (53/853), IPv6, Exit Nodes, and all public IPs blocked."""
    if not re.fullmatch(r'en\d+',iface):raise ValueError('invalid mesh exclusion interface')
    return (f'block drop quick on ! {iface} inet proto {{ tcp, udp }} to {_MESH_LAN_NETS} port {{ 53, 853 }} label "GUARD_MESH_DNS"\n'
            f'pass out quick on ! {iface} inet from {_MESH_LAN_NETS} to {_MESH_LAN_NETS} keep state label "GUARD_MESH"\n'
            f'pass in quick on ! {iface} inet from {_MESH_LAN_NETS} to {_MESH_LAN_NETS} keep state label "GUARD_MESH"\n')

def fence_rules(m,lan=None,allow_mesh_lan=False):
    ipaddress.IPv4Address(m['frontIP']);port=int(m['frontPort']);iface=m['interface'];tun=m['tun']
    if not re.fullmatch(r'en\d+',iface) or not re.fullmatch(r'utun\d+',tun) or not 1<=port<=65535:raise ValueError('invalid fence inputs')
    transport=m.get('frontTransport','tcp')
    if transport not in ('tcp','udp'):raise ValueError('invalid front transport')
    return (f'pass out quick on {iface} inet proto tcp from ({iface}) to any user 0 flags any keep state label "GUARD_UID0_OUT"\n'
            f'pass out quick on {iface} inet proto {{ udp, icmp }} from ({iface}) to any user 0 keep state label "GUARD_UID0_OUT"\n'
            +(lan_rules(iface,lan) if lan else '')+
            f'pass quick on {tun} inet all no state label "GUARD_TUN"\n'
            +(mesh_lan_rules(iface) if allow_mesh_lan else '')+
            'block drop quick on ! lo0 all label "GUARD_BLOCK"\n')

def system_proxy_off_lan():
    """With the LAN reachable, a system proxy on another host would carry traffic around the
    fixed chain. Only loopback proxies (e.g. Clash's own) are acceptable; PAC cannot be verified."""
    out=cmd(['/usr/sbin/scutil','--proxy'],timeout=3).stdout
    # The global settings and per-interface __SCOPED__ dictionaries repeat the same keys;
    # every occurrence is considered, so a later scoped entry can never mask a global one.
    values={}
    for key,value in re.findall(r'^\s*(\w+)\s*:\s*(\S+)\s*$',out,re.M):values.setdefault(key,[]).append(value)
    def loopback(host):
        try:return ipaddress.ip_address(host).is_loopback
        except ValueError:return host=='localhost'
    if '1' in values.get('ProxyAutoConfigEnable',[]):
        # A PAC served by the local proxy itself (e.g. Clash's PAC mode) only names that proxy.
        urls=values.get('ProxyAutoConfigURLString',[])
        hosts=[re.match(r'^[a-z]+://\[?([^/\]:]+)',u,re.I) for u in urls]
        if not hosts or not all(h and loopback(h[1]) for h in hosts):raise RuntimeError('系统代理使用非本机 PAC，无法确认不经过区域网路代理')
    for kind in ('HTTP','HTTPS','SOCKS'):
        if '1' not in values.get(kind+'Enable',[]):continue
        for host in values.get(kind+'Proxy',[]) or ['']:
            if not loopback(host):raise RuntimeError(f'系统 {kind} 代理指向非本机地址 {host or "（未设置）"}，会绕过固定链路')

def system_dns_no_third_party_vpn(tun=None):
    """Detect when any third-party VPN (Tailscale MagicDNS 100.100.100.100, WireGuard, WARP,
    or another proxy TUN on any IPv4/IPv6 range) has hijacked macOS primary DNS resolver #1."""
    out=cmd(['/usr/sbin/scutil','--dns'],timeout=3,check=False).stdout
    if not out:return
    global_section=out.split('DNS configuration (for scoped queries)',1)[0]
    blocks=re.split(r'\n(?=resolver #\d+\b)',global_section)
    for block in blocks:
        if not re.match(r'^\s*resolver #\d+\b',block):continue
        # Scoped domain resolvers (e.g. local/mdns or split *.ts.net) do not hijack default DNS.
        if re.search(r'^\s*domain\s*:',block,re.M):continue
        if_match=re.search(r'^\s*if_index\s*:\s*\d+\s*\(([^)]+)\)',block,re.M)
        if_name=if_match.group(1).strip() if if_match else ''
        nameservers=[m.group(1).strip() for m in re.finditer(r'^\s*nameserver\[\d+\]\s*:\s*(\S+)',block,re.M)]
        for ns in nameservers:
            if ns=='100.100.100.100':
                raise ValueError(
                    '系统 DNS 正被 Tailscale 接管（100.100.100.100），会导致受保护应用无法解析域名；'
                    '请关闭 Tailscale 的「Use Tailscale DNS」（或执行 tailscale set --accept-dns=false）'
                )
        if if_name.startswith('utun') and tun and if_name!=tun:
            ns_label=nameservers[0] if nameservers else '未知 DNS'
            raise ValueError(
                f'系统 DNS 正被第三方 VPN 网卡（{if_name} / {ns_label}）接管，与 {tun} 冲突；'
                '请关闭该 VPN 的系统 DNS 接管功能'
            )
        if tun:
            for ns in nameservers:
                try:ip=ipaddress.ip_address(ns)
                except ValueError:continue
                if ip.is_loopback:continue
                route_args=['/sbin/route','-n','get']+( ['-inet6'] if ip.version==6 else [] )+[ns]
                route_out=cmd(route_args,timeout=3,check=False).stdout
                rm=re.search(r'^\s*interface:\s*(\S+)',route_out,re.M)
                rif=rm.group(1).strip() if rm else ''
                if rif.startswith('utun') and rif!=tun:
                    raise ValueError(
                        f'系统 DNS（{ns}）正路由至第三方 VPN 网卡 {rif}，与 {tun} 冲突；'
                        '请关闭该 VPN 的系统 DNS 接管功能'
                    )
        break

def dhcp_rules(policy):
    """RFC 2131 bootstrap replies across private/CGNAT networks; static IP returns empty rules."""
    iface=policy['interface'];network=ipaddress.IPv4Network(policy['network'])
    if not re.fullmatch(r'en\d+',iface):raise ValueError('invalid DHCP interface')
    private=[ipaddress.IPv4Network(x) for x in ('10.0.0.0/8','172.16.0.0/12','192.168.0.0/16')]
    cgnat=ipaddress.IPv4Network('100.64.0.0/10')
    in_private=any(network.subnet_of(n) for n in private)
    in_cgnat=network.subnet_of(cgnat)
    if (not in_private and not in_cgnat) or network.prefixlen>30:
        raise ValueError('DHCP server must be on the current private subnet')
    raw_server=policy.get('server')
    if raw_server is None or raw_server=='':
        return ''
    server=ipaddress.IPv4Address(raw_server)
    if server not in network or server in (network.network_address,network.broadcast_address):
        raise ValueError('DHCP server must be on the current private subnet')
    reply_nets='10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16'+(', 100.64.0.0/10' if in_cgnat else '')
    return (f'pass out quick on {iface} inet proto udp from {{ 0.0.0.0, ({iface}) }} port 68 to 255.255.255.255 port 67 no state label "GUARD_DHCP_DISCOVER"\n'
            f'pass out quick on {iface} inet proto udp from ({iface}) port 68 to {server} port 67 no state label "GUARD_DHCP_RENEW"\n'
            f'pass in quick on {iface} inet proto udp from {{ {reply_nets} }} port 67 to {{ 255.255.255.255, {reply_nets} }} port 68 no state label "GUARD_DHCP_REPLY"\n')

def _ifconfig_netmask(interface,address):
    out=cmd(['/sbin/ifconfig',interface],timeout=3,check=False).stdout
    m=re.search(r'\binet\s+'+re.escape(str(address))+r'\s+netmask\s+0x([0-9a-fA-F]{8})',out)
    if not m:return ''
    return str(ipaddress.IPv4Address(int(m.group(1),16)))

def current_dhcp(interface):
    """Read current IPv4 interface subnet and optional DHCP server (supports both DHCP and manual static IP)."""
    if not re.fullmatch(r'en\d+',interface):raise ValueError('invalid DHCP interface')
    addr_raw=cmd(['/usr/sbin/ipconfig','getifaddr',interface],timeout=3).stdout.strip()
    if not addr_raw:raise NetworkNotReady('系统 DHCP 字段尚未就绪: '+interface)
    address=ipaddress.IPv4Address(addr_raw)
    mask=cmd(['/usr/sbin/ipconfig','getoption',interface,'subnet_mask'],timeout=3,check=False).stdout.strip()
    if not mask:
        mask=_ifconfig_netmask(interface,address)
    if not mask:raise NetworkNotReady('系统子网掩码尚未就绪: subnet_mask')
    server=cmd(['/usr/sbin/ipconfig','getoption',interface,'server_identifier'],timeout=3,check=False).stdout.strip() or None
    policy={'interface':interface,'server':server,'network':str(ipaddress.IPv4Network(str(address)+'/'+mask,strict=False))}
    dhcp_rules(policy)
    return policy

def active_physical_interface():
    """Find the active physical en* IPv4 interface via scutil --nwi (unaffected by TUN default routes)."""
    nwi=cmd(['/usr/sbin/scutil','--nwi'],timeout=3,check=False).stdout
    ipv4=nwi.split('IPv4 network interface information',1)
    section=ipv4[1].split('IPv6 network interface information',1)[0] if len(ipv4)==2 else ''
    candidates=[]
    for m in re.finditer(r'^\s*(en\d+)\s*:\s*flags\s*:\s*[^\n]*\(([^)]*)\)\s*\n\s*address\s*:\s*([^\s]+)\s*\n\s*reach\s*:\s*[^\n]*\(([^)]*)\)',section,re.M):
        iface,raw_flags,_,reach=m.groups()
        flags={x.strip() for x in raw_flags.split(',')}
        if 'IPv4' in flags and reach.strip()=='Reachable':
            candidates.append((0 if 'DNS' in flags else 1,iface))
    if candidates:
        candidates.sort()
        return candidates[0][1]
    route=cmd(['/sbin/route','-n','get','default'],timeout=3,check=False).stdout
    iface=next((x.split(':',1)[1].strip() for x in route.splitlines() if 'interface:' in x),'')
    return iface

def physical_dns_servers(interface):
    """Return non-loopback/non-fake-ip IPv4 DNS servers configured on the physical interface."""
    if not re.fullmatch(r'en\d+',interface or ''):return []
    out=[]
    raw=cmd(['/usr/sbin/ipconfig','getoption',interface,'domain_name_server'],timeout=3,check=False).stdout
    for token in re.findall(r'\b(?:\d{1,3}\.){3}\d{1,3}\b',raw):
        try:
            ip=ipaddress.IPv4Address(token)
        except ValueError:
            continue
        if ip.is_loopback or ip in ipaddress.IPv4Network('198.18.0.0/15'):
            continue
        s=str(ip)
        if s not in out:out.append(s)
    return out

class NetworkNotReady(RuntimeError):pass

def physical_network(interface):
    """Read OS readiness, without DNS requests, lease refreshes or packet retries."""
    try:policy=current_dhcp(interface)
    except RuntimeError as error:raise NetworkNotReady('物理网络尚未取得 IPv4 / DHCP 配置') from error
    nwi=cmd(['/usr/sbin/scutil','--nwi'],timeout=3).stdout
    ipv4=nwi.split('IPv4 network interface information',1)
    section=ipv4[1].split('IPv6 network interface information',1)[0] if len(ipv4)==2 else ''
    match=re.search(r'^\s*'+re.escape(interface)+r'\s*:\s*flags\s*:\s*[^\n]*\(([^)]*)\)\s*\n\s*address\s*:\s*([^\s]+)\s*\n\s*reach\s*:\s*[^\n]*\(([^)]*)\)',section,re.M)
    if not match or not {'IPv4','DNS'}.issubset({x.strip() for x in match[1].split(',')}) or match[3]!='Reachable':
        raise NetworkNotReady('物理接口的 IPv4 / 系统 DNS 配置尚未就绪')
    if ipaddress.IPv4Address(match[2]) not in ipaddress.IPv4Network(policy['network']):
        raise NetworkNotReady('系统接口地址与 DHCP 配置尚未一致')
    route=cmd(['/sbin/route','-n','get','-ifscope',interface,'default'],timeout=3,check=False)
    iface=re.search(r'^\s*interface:\s*(\S+)',route.stdout,re.M)
    gateway=re.search(r'^\s*gateway:\s*(\S+)',route.stdout,re.M)
    if route.returncode or not iface or iface[1]!=interface or not gateway:
        raise NetworkNotReady('物理接口默认路由尚未就绪')
    try:valid=ipaddress.IPv4Address(gateway[1]) in ipaddress.IPv4Network(policy['network'])
    except ValueError:valid=False
    if not valid:raise NetworkNotReady('物理网关与当前地址不一致')
    return policy

def topology(text):
    lines=[x.strip() for x in text.splitlines() if x.strip() and not x.startswith('scrub')]
    return lines in [['anchor "com.apple/*" all'],['anchor "com.apple/*"']]

def boot_session():
    value=cmd(['/usr/sbin/sysctl','-n','kern.bootsessionuuid']).stdout.strip()
    if not re.fullmatch(r'[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}',value):
        raise RuntimeError('cannot identify current boot session')
    return value.upper()

class Firewall:
    def __init__(self):
        self.state=BASE/'pf-owner.json'
        # Present exactly while the anchor may pass protected traffic (fence rules).
        # SleepFence blocks on sleep / lease expiry only while it exists.
        self.fence_marker=BASE/'fence-active'
        path=BASE/'network-maintenance.json'
        self.maintenance=json.loads(path.read_text()) if path.exists() else None
        if self.maintenance:dhcp_rules(self.maintenance)
    def prepare_network(self,interface):
        policy=current_dhcp(interface);rules=dhcp_rules(policy)+BLOCK
        # Validate before publishing a single policy to both the resident and SleepFence.
        cmd([PF,'-n','-a',ANCHOR,'-f','-'],rules)
        atomic(BASE/'network-maintenance.json',policy)
        temp=BASE/'block.pf.new';temp.write_text(rules);temp.chmod(0o600);temp.replace(BASE/'block.pf')
        self.maintenance=policy
    def preflight(self):
        if not topology(cmd([PF,'-sr']).stdout):raise RuntimeError('unsupported PF main rules; nothing overwritten')
        names=cmd([PF,'-a','com.apple','-s','Anchors']).stdout.splitlines()
        for x in names:
            name=x.strip().split('/')[-1]
            if name and name<ANCHOR.split('/')[-1] and cmd([PF,'-a','com.apple/'+name,'-sr']).stdout.strip():raise RuntimeError('nonempty earlier PF anchor requires review')
    def load(self,rules):
        requested=rules
        # Publish the marker before any rule that can pass traffic, so SleepFence never
        # misses a fence; remove it only after BLOCK has been verified below.
        if requested!=BLOCK:
            self.fence_marker.touch(mode=0o600)
        if self.maintenance:
            maintenance=dhcp_rules(self.maintenance);rules=maintenance+rules
            # Repair the independent helper's copy after an interrupted publication/restart.
            block=maintenance+BLOCK;path=BASE/'block.pf'
            if not path.exists() or path.read_text()!=block:
                temp=BASE/'block.pf.new';temp.write_text(block);temp.chmod(0o600);temp.replace(path)
        self.preflight();cmd([PF,'-n','-a',ANCHOR,'-f','-'],rules)
        boot=boot_session()
        owner=json.loads(self.state.read_text()) if self.state.exists() else None
        if owner is None:
            if cmd([PF,'-a',ANCHOR,'-sr']).stdout.strip():raise RuntimeError('unowned anchor is not empty')
        enabled=bool(re.search(r'^Status:\s+Enabled',cmd([PF,'-s','info']).stdout,re.M))
        # Install the deny policy before enabling a fresh PF instance. Disk tokens
        # belong to one boot only and must never be reused across a restart.
        cmd([PF,'-a',ANCHOR,'-f','-'],rules);cmd([PF,'-F','states'])
        if owner is None or owner['bootSession']!=boot or not enabled:
            p=cmd([PF,'-E']);match=re.search(r'Token\s*:\s*(\d+)',p.stdout+p.stderr)
            if not match:raise RuntimeError('missing PF ownership token')
            owner={'token':match.group(1),'bootSession':boot}
        owner['ruleHash']=hashlib.sha256(cmd([PF,'-a',ANCHOR,'-sr']).stdout.encode()).hexdigest();atomic(self.state,owner)
        if not self.healthy(requested):raise RuntimeError('PF verification failed')
        if requested==BLOCK:
            self.fence_marker.unlink(missing_ok=True)
    def healthy(self,rules=None):
        if not re.search(r'^Status:\s+Enabled',cmd([PF,'-s','info']).stdout,re.M):return False
        self.preflight()
        actual=cmd([PF,'-a',ANCHOR,'-sr']).stdout
        if self.maintenance and self.maintenance.get('server') and not all(x in actual for x in ('GUARD_DHCP_DISCOVER','GUARD_DHCP_RENEW','GUARD_DHCP_REPLY')):return False
        if rules!=BLOCK and self.state.exists() and hashlib.sha256(actual.encode()).hexdigest()!=json.loads(self.state.read_text()).get('ruleHash'):return False
        if rules==BLOCK:return 'GUARD_BLOCK' in actual and 'GUARD_UID0_OUT' in actual and 'GUARD_TUN' not in actual and 'GUARD_MESH' not in actual
        mesh_ok=True if not (rules and 'GUARD_MESH' in rules) else ('GUARD_MESH_DNS' in actual and 'GUARD_MESH' in actual)
        return 'GUARD_BLOCK' in actual and 'GUARD_UID0_OUT' in actual and ('GUARD_TUN' in actual if rules else True) and mesh_ok
    def release(self):
        if not self.state.exists():return
        cmd([PF,'-a',ANCHOR,'-f','-'],'')
        if cmd([PF,'-a',ANCHOR,'-sr']).stdout.strip():raise RuntimeError('PF anchor not empty')
        owner=json.loads(self.state.read_text())
        token=owner.get('token')
        if owner.get('bootSession') and owner['bootSession']!=boot_session():token=None
        if token:
            if not re.fullmatch(r'\d+',token):raise ValueError('invalid PF token')
            cmd([PF,'-X',token])
        self.state.unlink()
        self.fence_marker.unlink(missing_ok=True)
