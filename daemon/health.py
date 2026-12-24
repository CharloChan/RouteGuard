"""Evidence for existing checks. No networking, policy decisions or secret configuration."""
import subprocess,time
from pathlib import Path
from guardlib import EnvironmentChange,PauseRequested,PowerInterruption,exit_verdict

# TTLs are strictly sized above resident polling cadences (structure 3s, security 10s,
# exit 45s, leak 30s) so healthy steady-state checks never flash false `stale`.
SPECS=[
 ('firewall','防火墙',25),('main-core','Clash 核心响应',25),('core','固定链路核心',25),('power','后台与睡眠守护',25),
 ('configuration','配置完整性',25),('network','物理网络与 DHCP',25),('tun','TUN 与系统路由',25),('chain','前置 → 落地绑定',25),
 ('app-route','应用固定路由',25),('lan-proxy','系统代理不经区域网路',25),('udp','应用 UDP 防护',25),('ipv6-policy','IPv6 配置',25),
 ('privacy','浏览器策略变更',25),('dns','隧道 DNS 解析',120),('exit','最终出口 IP',120),
 ('tcp-leak','直连 TCP 探针',75),('dns-leak','直连 DNS 探针',75),('ipv6-leak','直连 IPv6 探针',75),
 ('launch','启动拦截组件',30),('launch-proof','执行拦截自检',60),('integrity','应用完整性',65),
 ('dns-tcp-leak','直连 DNS TCP / DoT 探针',75),('browser','浏览器检测组件',24),('browser-dns','浏览器 DNS 路径',24),('webrtc','浏览器 ICE 本机验证',24)]

def describe(error):
    """One readable line for a failure. A command that timed out is named by its tool, not by its
    full argument list (which can be thousands of characters of paths)."""
    if isinstance(error,subprocess.TimeoutExpired):
        tool=Path(str(error.cmd[0] if isinstance(error.cmd,(list,tuple)) else error.cmd)).name
        return '%s 在 %g 秒内没有完成'%(tool,error.timeout)
    return str(error)

class CheckFailure(RuntimeError):
    def __init__(self,check,reason):super().__init__(reason);self.check=check

class Health:
    def __init__(self):self.rows={};self.fault=None;self.active=False
    def begin(self):self.rows={};self.active=True
    def record(self,key,status='passed',detail='',evidence=None):
        if not self.active:return
        self.rows[key]={'id':key,'status':status,'checkedAt':time.time(),'detail':detail,'evidence':evidence or []}
    def run(self,key,fn,detail=''):
        try:value=fn()
        except (PowerInterruption,PauseRequested):raise
        except EnvironmentChange as e:
            # Not a proxy fault: surfaced unwrapped so the resident holds instead of tripping.
            self.record(key,'pending',str(e));raise
        except Exception as e:
            self.record(key,'failed',describe(e));raise CheckFailure(key,describe(e)) from e
        self.record(key,detail=detail);return value
    def samples(self,samples,expected):
        self.record('dns',detail='探测域名经固定链路解析，允许使用未过期缓存')
        evidence=[];mismatch=False;failed=len(samples)!=2
        for sample in samples:
            ip=sample.get('ip');code=sample.get('code')
            mismatch |= bool(ip and ip!=expected and code==0)
            failed |= code!=0 or not ip
            total=sample.get('timing',{}).get('time_total')
            evidence.append({'label':sample.get('service','探测服务'),'value':str(ip or {28:'探测超时',35:'TLS 连接失败',60:'TLS 证书校验失败',7:'链路连接失败',22:'探测服务返回 HTTP 错误'}.get(code,'未取得出口'))+(' · %.0f ms'%(total*1000) if isinstance(total,(int,float)) else '')})
            if code!=0 and sample.get('gatewayTrace'):
                trace=sample['gatewayTrace'];rows=trace.get('requests',[])
                stage=rows[0].get('stage') if len(rows)==1 else None
                text={'dns':'本机已收到请求，停在隧道 DNS 解析',
                      'upstream_tcp':'本机网关等待连接固定核心',
                      'upstream_auth':'本机已连接固定核心，停在 SOCKS 认证',
                      'upstream_connect':'本机认证已完成，等待固定核心的目标连接回应',
                      'relay':'本机 SOCKS 握手完成，后续固定链路、TLS 或 HTTP 未完成'}.get(stage,'未取得可归属到该探针的完整握手证据')
                evidence.append({'label':'失败阶段','value':text})
                evidence.append({'label':'本轮网关负载','value':'当前 %s · 累计峰值 %s · 容量拒绝 %s'%(trace.get('active'),trace.get('peakActive'),trace.get('rejected'))})
                if stage=='dns':self.record('dns','failed','本轮请求在隧道 DNS 解析阶段失败；未回退直连')
        verdict=exit_verdict(samples,expected) if samples else 'unconfirmed'
        mismatch=verdict=='mismatch'
        # One service confirming the expected exit, with none contradicting it, is a pass.
        status='passed' if verdict=='confirmed' else 'failed'
        has_204=any('connectivity204' in s for s in samples)
        ok_204=any(s.get('connectivity204') is True for s in samples)
        if verdict=='unconfirmed' and has_204:
            if ok_204:
                evidence.append({'label':'204 旁路诊断','value':'gstatic 204 已连通；节点可用，出口可能屏蔽了出口 IP 检测服务'})
                detail='出口检测服务全部失败，但 204 连通：节点可用，出口可能屏蔽了检测域名'
            else:
                evidence.append({'label':'204 旁路诊断','value':'gstatic 204 同样不可达；固定链路或落地节点已断连'})
                detail='出口探测与 204 诊断均失败，尚不能定位到前置或落地'
        else:
            single_ok=len(samples)==1 and samples[0].get('code')==0 and samples[0].get('ip')==expected
            detail=('实测出口与预期不符' if mismatch else '出口探测失败，尚不能定位到前置或落地' if verdict!='confirmed'
                    else '轮询检测服务返回预期出口' if single_ok
                    else '部分检测服务暂无回应，其余返回预期出口' if failed else '两个服务返回预期出口')
        self.record('exit',status,detail,[{'label':'预期出口','value':expected}]+evidence)
    def leaks(self,result):
        for key,field in [('tcp-leak','physicalTCPBlocked'),('dns-leak','physicalDNSBlocked'),('ipv6-leak','physicalIPv6Blocked')]:
            self.record(key,'passed' if result.get(field) is True else 'failed',
                        '已拦截：普通用户物理口直连尝试未收到响应（PF 拦截生效）' if result.get(field) is True else '探针收到了不允许的直连响应')
        if 'physicalDNSTCPBlocked' in result and 'physicalDoTBlocked' in result:
            self.record('dns-tcp-leak','passed' if result['physicalDNSTCPBlocked'] and result['physicalDoTBlocked'] else 'failed','已拦截：物理口 TCP 53 / 853 直连未建立连接（PF 拦截生效）' if result['physicalDNSTCPBlocked'] and result['physicalDoTBlocked'] else '不允许的 DNS TCP / DoT 直连已建立')
    def trip(self,reason):
        if isinstance(reason,CheckFailure):
            prev=self.rows.get(reason.check)
            ev=prev.get('evidence') if prev and prev.get('status')=='failed' else None
            self.record(reason.check,'failed',str(reason),ev)
        rows=self.export('GUARDED')
        if not self.active:
            # Checks stopped at the last fault, so every row is from before it. Only this failure is new:
            # never report an earlier failure as the cause of this one.
            rows=[dict(r,status='previous') if r['status'] in ('failed','passed','stale') else r for r in rows]
            if isinstance(reason,CheckFailure):
                rows=[dict(r,status='failed',detail=str(reason),checkedAt=time.time(),evidence=[]) if r['id']==reason.check else r for r in rows]
        failed=[r['id'] for r in rows if r['status']=='failed']
        self.fault={'at':time.time(),'reason':describe(reason),'checks':rows,'failedChecks':failed}
        self.active=False
    def export(self,phase,now=None):
        now=time.time() if now is None else now;rows=[]
        for key,title,ttl in SPECS:
            # Shallow copy: rows are replaced, never mutated in place, so evidence lists can be shared.
            r=dict(self.rows.get(key,{'id':key,'status':'pending','detail':'尚未取得检查结果','evidence':[]}))
            r['title']=title
            if phase=='PAUSED':r['status']='inactive'
            elif phase not in ('GUARDED','CHECKING','WAKE_CHECKING','BROWSER_CHECKING','WAKE_BROWSER_CHECKING') and r['status']=='passed':r['status']='previous'
            elif r['status']=='passed' and r.get('cadence')!='activation' and now-r.get('checkedAt',0)>ttl:r['status']='stale'
            rows.append(r)
        return rows
