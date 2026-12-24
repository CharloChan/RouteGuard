"""Paused-only configuration preparation. Secrets stay inside the daemon.
Candidates are immutable snapshots, probed separately, and require explicit commit.
"""
import copy,hashlib,ipaddress,json,re,secrets,socket,sys,tempfile,threading,time,urllib.parse
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent/'vendor'))
import yaml
import stat
from guardlib import BASE,EXIT_PROBE_HOSTS,RUN,active_physical_interface,api,cmd
from protected_apps import inspect_app,inventory,priority_rule_lines,catalog as app_catalog
from ipv4_gateway import Gateway

class LimitedLoader(yaml.SafeLoader):
    def __init__(self,stream):super().__init__(stream);self.depth=0;self.nodes=0
    def compose_node(self,parent,index):
        self.depth+=1;self.nodes+=1
        if self.depth>40 or self.nodes>100000 or self.check_event(yaml.AliasEvent):raise ValueError('YAML 超出限制或包含别名')
        try:return super().compose_node(parent,index)
        finally:self.depth-=1
    def construct_mapping(self,node,deep=False):
        keys=[self.construct_object(k,deep=deep) for k,_ in node.value]
        if len(set(keys))!=len(keys):raise ValueError('YAML 重复字段')
        return super().construct_mapping(node,deep=deep)
def read_yaml(path):
    data=path.read_bytes()
    if len(data)>8*1024*1024:raise ValueError('配置文件过大')
    try:value=yaml.load(data,Loader=LimitedLoader)
    except Exception:raise ValueError('配置解析失败；请检查 YAML 格式（详细内容未输出）') from None
    if not isinstance(value,dict):raise ValueError('配置必须为对象')
    return value,hashlib.sha256(data).hexdigest()
def digest(value):return hashlib.sha256(json.dumps(value,sort_keys=True,ensure_ascii=False).encode()).hexdigest()
def free_port():
    with socket.socket() as s:s.bind(('127.0.0.1',0));return s.getsockname()[1]
REALITY_TEXT_KEYS = ('public-key', 'short-id')
REALITY_BOOL_KEY = 'support-x25519mlkem768'

def supported(node,role="front"):
    if node.get('type')=='hysteria2':
        if role!='front':return 'Hysteria2 当前仅支持作为前置'
        allowed={'name','type','server','port','password','obfs','obfs-password','sni','skip-cert-verify','alpn','up','down','fingerprint','udp','interface-name','dialer-proxy'}
        if set(node)-allowed:return 'Hysteria2 含未支持选项；仅支持固定 IP / 单端口，不支持跳端口或 Realm'
        if node.get('obfs') not in (None,'','salamander'):return '当前仅支持 Salamander 混淆'
        if not isinstance(node.get('password'),str) or not node['password']:return 'Hysteria2 密码无效'
        if node.get('obfs') and (not isinstance(node.get('obfs-password'),str) or not node['obfs-password']):return 'Hysteria2 混淆凭证无效'
    elif node.get('type') not in ('ss','vless','vmess','trojan','socks5','http'):return '支持 TCP 型节点及固定端口 Hysteria2 前置'
    if node.get('network','tcp') not in ('tcp',''):return '本版暂不支持该传输层'
    if any(node.get(k) for k in ('plugin','smux','client-certificate','client-key','certificate')):return '节点包含尚未验证的插件、复用或证书配置'
    if node.get('skip-cert-verify'):return '节点关闭了证书验证，不能作为保护链路'
    if not isinstance(node.get('server'),str) or not isinstance(node.get('port'),int) or not 1<=node['port']<=65535:return '节点地址或端口无效'
    # Run the same allowlist in the node picker and before building the fixed chain.
    opts=node.get('reality-opts')
    if opts is not None:
        if not isinstance(opts,dict):return 'Reality 参数无效：reality-opts 应为对象'
        for key,value in opts.items():
            if key in REALITY_TEXT_KEYS:
                if not isinstance(value,str) or len(value)>=256:
                    return 'Reality 参数无效：公钥和短 ID 应为长度小于 256 的字符串'
            elif key==REALITY_BOOL_KEY:
                if not isinstance(value,bool):
                    return 'Reality 参数无效：support-x25519mlkem768 应为布尔值'
            else:
                return 'Reality 参数无效：包含不支持的选项'
    return ''
def provider_runtime(m):
    return Path('/Library/Application Support/clash-verge-service/users')/str(m['uid'])/'runtime'

def provider_runtime_dirs(m):
    """Ordered fallback directories for Clash/Mihomo provider caches across major macOS clients."""
    dirs=[]
    orig=m.get('originalConfig')
    if orig:
        dirs.append(Path(orig).parent)
    pr=provider_runtime(m)
    if pr not in dirs:dirs.append(pr)
    home=m.get('home') or (str(Path('/Users')/m['user']) if m.get('user') else None)
    if home:
        h=Path(home)
        for cand in (
            h/'Library/Application Support/io.github.clash-verge-rev.clash-verge-rev',
            h/'Library/Application Support/clash-party/work',
            h/'Library/Application Support/clash-party',
            h/'Library/Application Support/mihomo-party/work',
            h/'Library/Application Support/mihomo-party',
            h/'Library/Application Support/clash-nyanpasu',
            h/'Library/Application Support/com.follow.clash',
            h/'.config/mihomo',
            h/'.config/clash',
        ):
            if cand not in dirs:dirs.append(cand)
    return dirs

def read_source(m):
    path=Path(m['originalConfig']);original,sha=read_yaml(path);hashes={str(path):sha};entries=[];warnings=[]
    def add(nodes,provider):
        if not isinstance(nodes,list) or len(nodes)>20000:raise ValueError('节点列表无效或过大')
        for n in nodes:
            if not isinstance(n,dict) or not isinstance(n.get('name'),str):continue
            name=n['name']
            if len(name)>256 or any(ord(c)<32 for c in name):continue
            ident=digest([provider,n]);entries.append({'id':ident,'name':name,'kind':str(n.get('type','未知')),'provider':provider,'eligible':not supported(n),'reason':supported(n),'frontEligible':not supported(n,'front'),'landingEligible':not supported(n,'landing'),'landingReason':supported(n,'landing'),'private':n})
    add(original.get('proxies',[]),'本地配置')
    providers=original.get('proxy-providers',{})
    if not isinstance(providers,dict) or len(providers)>64:raise ValueError('订阅集合过多')
    for name,provider in providers.items():
        if not isinstance(provider,dict):continue
        if isinstance(provider.get('payload'),list):add(provider['payload'],str(name));continue
        raw=provider.get('path')
        if not isinstance(raw,str):warnings.append(str(name)+': 尚无本地缓存');continue
        cache=(path.parent/raw).resolve()
        if not cache.is_relative_to(path.parent.resolve()):warnings.append(str(name)+': 缓存路径越界，未读取');continue
        if not cache.is_file():
            for runtime in provider_runtime_dirs(m):
                try:
                    runtime_resolved=runtime.resolve()
                    alternative=(runtime/raw).resolve()
                    if alternative.is_relative_to(runtime_resolved) and alternative.is_file():
                        cache=alternative
                        break
                except OSError:
                    continue
        try:content,h=read_yaml(cache)
        except (OSError,ValueError):warnings.append(str(name)+': 缓存不可读，未下载订阅');continue
        hashes[str(cache)]=h;add(content.get('proxies',[]),str(name))
    return {'original':original,'hashes':hashes,'nodes':entries,'revision':digest(hashes),'warnings':warnings}
def diagnostic_browser_bundle_id(m=None):
    from chrome_probe import discover_diagnostic_browser
    home = (m or {}).get('home')
    if not home and (m or {}).get('user'):
        home = str(Path('/Users') / m['user'])
    found = discover_diagnostic_browser(home=home)
    return found['bundleID'] if found else 'com.google.Chrome'


def daily_capabilities(m=None):
    return {
        'diagnosticBrowserBundleID': diagnostic_browser_bundle_id(m),
        'maxApplications': 16,
        'realityOptionKeys': [*REALITY_TEXT_KEYS, REALITY_BOOL_KEY],
    }

def validate_daily_apps(apps, m=None):
    if not isinstance(apps,list) or len(apps)>16:raise ValueError('最多选择 16 个受保护应用')
    if len({a.get('path') for a in apps})!=len(apps):raise ValueError('应用不能重复')
    diag_id=diagnostic_browser_bundle_id(m)
    if any(a.get('bundleID')==diag_id for a in apps):raise ValueError('当前自检浏览器不能同时加入业务退出名单')

def public_catalog(m):
    source=read_source(m)
    apps=app_catalog(m)
    diag_id=diagnostic_browser_bundle_id(m)
    for app in apps:
        if app.get('bundleID')==diag_id:app.update(eligible=False,reason='独立检测组件，不加入业务退出名单')
    return {'revision':source['revision'],'nodes':[{k:v for k,v in x.items() if k!='private'} for x in source['nodes']],
            'apps':apps,'warnings':source['warnings'],'ruleCount':len(source['original'].get('rules',[]))}
def validate_protection_sources(m):
    """While protecting: pin the main config of this start and the selected node identities,
    not unrelated caches. Any main config change is a fault; before a start, refresh_bundle
    follows the current config instead (selected_nodes_unchanged).

    Node IDs digest the complete original node and provider name. No saved hashes
    or selected identities are refreshed by this check. Catalog revisions still
    cover all inputs, so editing a selection uses a fresh catalog transaction.
    """
    original=Path(m['originalConfig'])
    if not original.is_file() or hashlib.sha256(original.read_bytes()).hexdigest()!=m['originalHash']:
        raise ValueError('Clash 主配置或规则已变化，请暂停后重新检查配置')
    source=read_source(m)
    if source['hashes'].get(str(original))!=m['originalHash']:
        raise ValueError('读取期间 Clash 主配置发生变化，未接受新基准')
    check_selected_nodes(m,source)
    changed=[Path(path).name for path,sha in m.get('sourceHashes',{}).items() if source['hashes'].get(path)!=sha]
    return {'mainConfigMatches':True,'selectedNodesMatch':True,'scope':'main-config-and-selected-nodes','unrelatedCacheChanges':changed}

def selected_nodes_unchanged(m):
    """Before a start: the selected nodes, which fix the chain and the confirmed exit, are still in
    the current config unchanged. The user's rules, groups and DNS may have changed. Returns the
    current source hashes."""
    source=read_source(m)
    check_selected_nodes(m,source)
    return source['hashes']

def check_selected_nodes(m,source):
    ids=[m.get('frontNodeID'),m.get('landingNodeID')]
    if not all(ids):raise ValueError('尚未设定线路')
    for role,ident in zip(('front','landing'),ids):
        nodes=[n for n in source['nodes'] if n['id']==ident]
        if len(nodes)!=1 or supported(nodes[0]['private'],role):
            raise ValueError('所选前置或落地节点已变化或不可用，请重新检查线路')
    front=next(n['private'] for n in source['nodes'] if n['id']==ids[0])
    if m.get('frontTransport','tcp')!=('udp' if front['type']=='hysteria2' else 'tcp'):raise ValueError('前置传输与防火墙策略不一致')

class SourceValidationCache:
    """State-owner cache of a successful semantic proof, keyed by current bytes.

    Every call hashes the watched file contents. Timestamp/size alone never
    authorizes reuse. Watch both preferred and runtime provider paths so a newly
    appearing preferred cache cannot silently shadow an approved runtime cache.
    """
    def __init__(self):
        self.manifest_key=None;self.watches=[];self.signature=None;self.report=None
    @staticmethod
    def fingerprint(watches):
        result=[]
        for path,base in watches:
            try:
                resolved=path.resolve()
                if base is not None and not resolved.is_relative_to(base):
                    result.append((str(path),str(resolved),'outside'));continue
                info=resolved.stat()
                if not stat.S_ISREG(info.st_mode):
                    result.append((str(path),str(resolved),'not-file'));continue
                if info.st_size>8*1024*1024:
                    # Such a file cannot supply an accepted selected node. Record
                    # the invalid state without reading unbounded unrelated data.
                    result.append((str(path),str(resolved),'oversize',info.st_size,info.st_mtime_ns));continue
                data=resolved.read_bytes()
                if len(data)>8*1024*1024:raise ValueError('订阅文件在读取期间超出限制')
                result.append((str(path),str(resolved),hashlib.sha256(data).hexdigest()))
            except OSError as error:
                result.append((str(path),'unavailable',type(error).__name__,error.errno))
        return tuple(result)
    def check(self,m):
        key=digest({k:m.get(k) for k in ('originalConfig','originalHash','sourceHashes','frontNodeID','landingNodeID','frontTransport','uid')})
        if key!=self.manifest_key:
            path=Path(m['originalConfig']);original,sha=read_yaml(path)
            if sha!=m['originalHash']:raise ValueError('Clash 主配置或规则已变化，请暂停后重新检查配置')
            base=path.parent.resolve();runtimes=[r.resolve() for r in provider_runtime_dirs(m)]
            watches=[(path,None)]
            providers=original.get('proxy-providers',{})
            if not isinstance(providers,dict) or len(providers)>64:raise ValueError('订阅集合无效或过多')
            for provider in providers.values():
                if not isinstance(provider,dict) or isinstance(provider.get('payload'),list):continue
                raw=provider.get('path')
                if isinstance(raw,str):
                    watches.append((path.parent/raw,base))
                    for idx,runtime in enumerate(runtimes):
                        try:
                            exists = idx==0 or runtime.is_dir()
                        except OSError:
                            exists = False
                        if exists:
                            watches.append((runtime/raw,runtime))
            self.manifest_key=key;self.watches=watches;self.signature=None;self.report=None
        before=self.fingerprint(self.watches)
        if self.report is not None and before==self.signature:return copy.deepcopy(self.report)
        report=validate_protection_sources(m)
        if self.fingerprint(self.watches)!=before:
            raise ValueError('校验期间订阅文件发生变化，未接受缓存结果')
        self.signature=before;self.report=copy.deepcopy(report)
        return report

def candidate_samples(manifest,gateway):
    # Use the same concrete gateway for DNS, traffic and per-request diagnostics.
    from guard_service import probe_exit
    for host in EXIT_PROBE_HOSTS:gateway.resolve(host)
    return probe_exit(gateway,gateway.server_address[1],None)
def clean_node(n,name,address,role="front"):
    why=supported(n,role)
    if why:raise ValueError(why)
    scalar={'type','port','password','cipher','uuid','alterId','security','username','tls','servername','sni','client-fingerprint','fingerprint','flow','packet-encoding'}
    if n['type']=='hysteria2':scalar |= {'obfs','obfs-password','up','down'}
    out={k:v for k,v in n.items() if k in scalar and isinstance(v,(str,bool,int,float))}
    out.update(name=name,server=address,udp=False)
    if n['type']=='hysteria2':
        out['skip-cert-verify']=False
        if not out.get('sni'):out['sni']=n['server']
    if n.get('tls') and not n.get('servername') and not n.get('sni'):
        try:ipaddress.ip_address(n['server'])
        except ValueError:out['servername']=n['server']
    if n.get('type')=='trojan' and not n.get('sni'):out['sni']=n['server']
    if n.get('reality-opts'):
        out['reality-opts']=copy.deepcopy(n['reality-opts'])
    if n.get('alpn'):
        if not isinstance(n['alpn'],list) or not all(isinstance(x,str) and len(x)<100 for x in n['alpn']):raise ValueError('ALPN 无效')
        out['alpn']=n['alpn']
    return out

def endpoint_ip(host,original):
    try:ip=ipaddress.ip_address(host)
    except ValueError:
        if not re.fullmatch(r'[A-Za-z0-9._-]{1,253}',host):raise ValueError('节点域名格式无效')
        port=original.get('mixed-port') or original.get('port')
        if not isinstance(port,int) or not 1<=port<=65535:raise ValueError('需要 Clash 本机 HTTP 端口解析节点地址')
        qs=urllib.parse.urlencode({'name':host,'type':'A'})
        ip=None
        for url in (f'https://1.1.1.1/dns-query?{qs}',f'https://dns.google/resolve?{qs}'):
            p=cmd(['/usr/bin/curl','-q','-fsS','-H','Accept: application/dns-json','--noproxy','','--proxy',f'http://127.0.0.1:{port}','--max-time','8','--max-filesize','16384',url],timeout=10,check=False)
            if p.returncode:continue
            try:
                ip=next(ipaddress.ip_address(a['data']) for a in json.loads(p.stdout).get('Answer',[]) if a.get('type')==1 and ipaddress.ip_address(a['data']).is_global)
                break
            except (ValueError,StopIteration,KeyError):
                continue
        if ip is None:raise ValueError('通过当前 Clash 解析节点失败或无公网 IPv4；没有回退直连 DNS')
    if ip.version!=4 or not ip.is_global:raise ValueError('当前仅支持公网 IPv4 节点端点')
    return str(ip)

def build_bundle(m,source,front,landing,apps,front_ip,landing_ip,runtime,interface):
    if front['id']==landing['id']:raise ValueError('前置和落地不能为同一节点')
    if not re.fullmatch(r'en\d+',interface):raise ValueError('物理网络接口不受支持')
    tun=runtime.get('tun',{})
    if not tun.get('enable') or not re.fullmatch(r'utun\d+',tun.get('device','')):raise ValueError('请先在 Clash 开启 TUN')
    original=source['original'];frontnode=clean_node(front['private'],'GUARD_FRONT',front_ip);exitnode=clean_node(landing['private'],'GUARD_EXIT',landing_ip,role='landing');exitnode['dialer-proxy']='GUARD_FRONT'
    new=copy.deepcopy(m);new.update(apps=apps,app='、'.join(x['name'] for x in apps),frontIP=front_ip,frontPort=frontnode['port'],frontTransport='udp' if frontnode['type']=='hysteria2' else 'tcp',landingIP=landing_ip,
        interface=interface,tun=tun['device'],expectedChain=[front['name'],landing['name']],frontNodeID=front['id'],landingNodeID=landing['id'],sourceHashes=source['hashes'],originalHash=source['hashes'][m['originalConfig']],configurationRevision=secrets.token_hex(16))
    side={'mixed-port':new['sidecarPort'],'bind-address':'127.0.0.1','allow-lan':False,'mode':'rule','ipv6':False,'log-level':'warning','interface-name':interface,
          'external-controller-unix':str(RUN/'core.sock'),'tun':{'enable':False},'proxies':[frontnode,exitnode],'rules':['MATCH,GUARD_EXIT'],'sniffer':{'enable':False},
          'dns':{'enable':True,'ipv6':False,'nameserver':['https://1.1.1.1/dns-query#GUARD_EXIT','https://8.8.8.8/dns-query#GUARD_EXIT'],'proxy-server-nameserver':['https://1.1.1.1/dns-query#GUARD_EXIT','https://8.8.8.8/dns-query#GUARD_EXIT']}}
    return {'manifest':new,'sidecar':side,'overlay':overlay_from(original,new)}

def overlay_from(original,m):
    """The user's Clash config with the protected targets' rules on top."""
    overlay=copy.deepcopy(original)
    if any(x.get('name')=='GUARD_FIXED_V4' for x in original.get('proxies',[])):raise ValueError('原配置含保留节点名称')
    overlay.setdefault('proxies',[]).append({'name':'GUARD_FIXED_V4','type':'socks5','server':'127.0.0.1','port':m['gatewayPort'],'udp':False})
    overlay['rules']=priority_rule_lines(m)+original.get('rules',[]);overlay['find-process-mode']='always';overlay['ipv6']=False;overlay['mode']='rule'
    # Persist fake-ip mappings across overlay/restore reloads so non-protected long-lived
    # daemons (e.g. UURemoteServer) do not lose cached 198.18.x.x -> hostname entries.
    profile_cfg=overlay.get('profile')
    if not isinstance(profile_cfg,dict):
        profile_cfg={}
        overlay['profile']=profile_cfg
    profile_cfg['store-fake-ip']=True
    # Preserve original Clash DNS for non-protected split-tunnel traffic (e.g. domestic DIRECT apps),
    # while enforcing fake-ip + ipv6:false so protected targets hand raw hostnames to GUARD_FIXED_V4
    # without ever touching domestic DNS resolvers.
    dns_cfg=overlay.setdefault('dns',{})
    dns_cfg.update({'enable':True,'ipv6':False,'enhanced-mode':'fake-ip'})
    return overlay

def prepare_candidate(m,args,core=BASE/'mihomo',parent=BASE):
    if set(args)!={'revision','frontID','landingID','apps'}:raise ValueError('配置字段不完整')
    if not isinstance(args['apps'],list) or len(args['apps'])>16 or len(set(args['apps']))!=len(args['apps']) or not all(isinstance(x,str) for x in args['apps']):raise ValueError('请选择不重复的应用，最多 16 个')
    source=read_source(m)
    if source['revision']!=args['revision']:raise ValueError('Clash 配置已更新，请刷新节点列表')
    byid={x['id']:x for x in source['nodes']}
    if args['frontID'] not in byid or args['landingID'] not in byid:raise ValueError('所选节点已不在当前配置')
    front,landing=byid[args['frontID']],byid[args['landingID']]
    apps=[inspect_app(p,m) for p in args['apps']];validate_daily_apps(apps,m);inv=inventory({**m,'apps':apps})
    front_ip=endpoint_ip(front['private']['server'],source['original']);landing_ip=endpoint_ip(landing['private']['server'],source['original'])
    runtime=api(m,'/configs');interface=active_physical_interface()
    bundle=build_bundle(m,source,front,landing,apps,front_ip,landing_ip,runtime,interface)
    with tempfile.TemporaryDirectory(prefix='candidate-',dir=str(parent)) as folder:
        folder=Path(folder);folder.chmod(0o700);side=copy.deepcopy(bundle['sidecar']);side['mixed-port']=free_port();side['external-controller-unix']=str(folder/'core.sock')
        for name,value in [('sidecar.json',side),('overlay.json',bundle['overlay'])]:
            path=folder/name;path.write_text(json.dumps(value,ensure_ascii=False));path.chmod(0o600)
            p=cmd([str(core),'-t','-d',str(Path(m['originalConfig']).parent),'-f',str(path)],timeout=15,check=False)
            if p.returncode:raise ValueError('Mihomo 拒绝候选配置；原配置未修改')
        import subprocess
        with (folder/'core.log').open('w') as log:
            proc=subprocess.Popen([str(core),'-d',str(folder),'-f',str(folder/'sidecar.json')],stdout=log,stderr=log)
            try:
                end=time.monotonic()+12
                while time.monotonic()<end:
                    try:
                        from guardlib import IPC
                        conn=IPC(str(folder/'core.sock'),m['uid'])
                        try:
                            conn.request('GET','/version');res=conn.getresponse();res.read()
                            if res.status==200:break
                        finally:
                            conn.close()
                    except OSError:pass
                    if proc.poll() is not None:raise ValueError('候选链路核心启动失败')
                    time.sleep(.1)
                else:raise ValueError('候选链路核心就绪超时')
                with Gateway(0,side['mixed-port'],trace_probes=True) as gateway:
                    threading.Thread(target=gateway.serve_forever,daemon=True).start()
                    try:
                        # Reuse precisely the resident's DNS and fresh HTTPS probing behavior.
                        samples=candidate_samples(bundle['manifest'],gateway)
                    finally:gateway.shutdown()
            finally:
                if proc.poll() is None:proc.terminate()
                try:proc.wait(timeout=4)
                except subprocess.TimeoutExpired:proc.kill();proc.wait()
    ips={x.get('ip') for x in samples if x.get('code')==0}
    if len(ips)!=1 or not all(x.get('code')==0 for x in samples):
        if any(x.get('connectivity204') is True for x in samples):
            raise ValueError('节点本身连通（204 通过），但出口屏蔽了出口 IP 检测服务，未保存配置')
        raise ValueError('两个出口检测结果不一致或超时，未保存配置')
    ip=next(iter(ips))
    if not ip or not ipaddress.ip_address(ip).is_global or ipaddress.ip_address(ip).version!=4:raise ValueError('检测到不支持的出口地址')
    bundle['manifest']['expectedIP']=ip;bundle['manifest']['appInventoryDigest']=digest(inv)
    validate_protection_sources(bundle['manifest'])
    return {'bundle':bundle,'inventory':inv,'token':secrets.token_hex(24),'expiresAt':time.time()+300,'samples':samples}

def follow_interface(bundle, interface):
    """Point a saved configuration at the Mac's current physical interface: the fence rules and the
    fixed-chain core both bind to it. Returns whether anything changed."""
    if not re.fullmatch(r'en\d+', interface or ''):
        raise ValueError('物理网络接口不受支持')
    if bundle['manifest']['interface'] == interface and bundle['sidecar'].get('interface-name') == interface:
        return False
    bundle['manifest']['interface'] = interface
    bundle['sidecar']['interface-name'] = interface
    return True

def refresh_bundle(bundle, learned=None):
    """Before each start, rebuild the overlay from the current Clash config and refresh same-TeamID
    companion prefixes, signature-declared and learned domains. `learned` maps app path ->
    exclusive learned hosts.

    Trust anchors are kept: the selected nodes must be unchanged (else a new check is needed),
    and expectedIP and target TeamID/bundleID are never touched.
    Returns what changed ('baseline', 'apps', or only 'overlay'); empty when the saved bundle is current.
    """
    if not isinstance(bundle, dict) or not isinstance(bundle.get('manifest'), dict) or not isinstance(bundle.get('overlay'), dict):
        return []
    m = bundle['manifest']
    apps = m.get('apps')
    if not apps or not m.get('originalConfig') or not m.get('originalHash'):
        return []
    original, sha = read_yaml(Path(m['originalConfig']))
    rebased = sha != m['originalHash']
    if rebased:
        hashes = selected_nodes_unchanged(m)
        if hashes.get(m['originalConfig']) != sha:
            raise ValueError('读取期间 Clash 主配置发生变化，请重新启用')

    updated_apps = []
    companions_changed = False
    domains_changed = False
    for saved in apps:
        fresh = inspect_app(saved['path'], m, include_companions=True)
        if saved.get('kind') == 'cli':
            if fresh.get('teamID', '') != saved.get('teamID', '') or fresh.get('bundleID', '') != saved.get('bundleID', ''):
                raise ValueError('CLI 签名身份已变化，请暂停后重新检查配置')
        else:
            if any(fresh.get(k) != saved.get(k) for k in ('bundleID', 'teamID', 'executable')):
                raise ValueError('应用签名身份已变化，请暂停后重新检查配置')
        old_extra = list(saved.get('extraPrefixes') or [])
        new_extra = list(fresh.get('extraPrefixes') or [])
        item = copy.deepcopy(saved)
        if new_extra:
            item['extraPrefixes'] = new_extra
        else:
            item.pop('extraPrefixes', None)
        if new_extra != old_extra:
            companions_changed = True
        sources = (('declaredDomains', fresh.get('declaredDomains') or []),
                   ('learnedDomains', (learned or {}).get(saved['path'], saved.get('learnedDomains') or [])))
        for key, value in sources:
            value = list(value)
            if value:
                item[key] = value
            else:
                item.pop(key, None)
            if value != list(saved.get(key) or []):
                domains_changed = True
        updated_apps.append(item)

    apps_changed = companions_changed or domains_changed
    probe_manifest = {**m, 'apps': updated_apps}
    overlay = overlay_from(original, probe_manifest)
    if not apps_changed and not rebased and overlay == bundle['overlay']:
        return []

    if apps_changed:
        m['apps'] = updated_apps
    if companions_changed:
        m['appInventoryDigest'] = digest(inventory(probe_manifest))
    if rebased:
        m['originalHash'] = sha
        m['sourceHashes'] = hashes
    bundle['overlay'] = overlay
    return [name for name, flag in (('baseline', rebased), ('apps', apps_changed)) if flag] or ['overlay']


def public_candidate(candidate):
    m=candidate['bundle']['manifest']
    return {'state':'ready','token':candidate['token'],'expiresAt':candidate['expiresAt'],'expectedIP':m['expectedIP'],'frontIP':m['frontIP'],'landingIP':m['landingIP'],
            'chain':m['expectedChain'],'apps':m['apps'],'samples':candidate['samples']}
