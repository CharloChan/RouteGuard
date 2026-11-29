"""One-shot ordinary-network evidence. No retries, alternate routes, or policy changes."""
import concurrent.futures,ipaddress,json,time
from guardlib import EXIT_PROBES, cmd, parse_probe_ip

URLS=tuple(url for url,_ in EXIT_PROBES)

def probe(url):
    started=time.time()
    result=cmd(['/usr/bin/curl','-q','-fsS','--noproxy','*','--max-time','3',
                '--max-filesize','16384','--write-out','\n__METRICS__%{json}',url],timeout=4,check=False)
    body,_,raw=result.stdout.partition('\n__METRICS__')
    try:metrics=json.loads(raw)
    except ValueError:metrics={}
    ip=None
    if result.returncode==0:
        ip=parse_probe_ip(body)
        if ip and not ipaddress.ip_address(ip).is_global:ip=None
    code=result.returncode
    phase=('complete' if code==0 and ip else 'response' if code in (0,22) else
           'dns' if code==6 else 'connect' if code==7 else 'certificate' if code==60 else
           'tls' if code==35 else
           ('response' if metrics.get('time_appconnect',0)>0 else 'tls' if metrics.get('time_connect',0)>0 else 'connect') if code==28 else 'unknown')
    return {'service':url,'startedAt':started,'checkedAt':time.time(),'ok':code==0 and ip is not None,
            'ip':ip,'code':code,'stage':phase,
            'timing':{k:metrics.get(k) for k in ('time_namelookup','time_connect','time_appconnect','time_starttransfer','time_total')},
            'remoteIP':metrics.get('remote_ip')}

def check():
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:samples=list(pool.map(probe,URLS))
    count=sum(s['ok'] for s in samples)
    return {'status':'passed' if count==len(URLS) else 'partial' if count else 'failed',
            'checkedAt':time.time(),'samples':samples}

class Connectivity:
    """Ignore old jobs after a new protection transition; preserve every completed result."""
    def __init__(self):self.job=None;self.value={'status':'unknown','samples':[]};self.history=[]
    def invalidate(self):
        if self.job:self.job.cancel()
        self.job=None;self.value={'status':'unknown','samples':[]}
    def start(self,pool):
        self.invalidate();self.value={'status':'checking','startedAt':time.time(),'samples':[]}
        self.job=pool.submit(check)
    def poll(self):
        if self.job is None or not self.job.done():return False
        try:self.value=self.job.result()
        except Exception:self.value={'status':'failed','checkedAt':time.time(),'samples':[],'error':'联网验证任务未完成'}
        self.job=None;self.history=(self.history+[self.value])[-12:];return True
