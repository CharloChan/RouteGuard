"""Narrow Santa adapter. No own ES entitlement; official signed Santa is required.
Never adopt an existing rule database. Journal owned identifiers before mutation.
"""
import errno,hashlib,json,os,subprocess,time,re,datetime
from pathlib import Path
from guardlib import BASE,RUN,CHROME,cmd,atomic
CTL=Path('/Applications/Santa.app/Contents/MacOS/santactl')
EXT='com.northpolesec.santa.daemon'
TEAM='ZMCG7MLDV9'

def key(rule):return (rule['rule_type'],rule['identifier'])

from protected_apps import inventory, inventory_stat_signature, sha256_file

FULL_INVENTORY_INTERVAL = 600.0
# santactl fileinfo hashes every binary it is given; a few at a time keeps one call well inside its timeout
# even for apps with dozens of helpers.
FILEINFO_BATCH = 6

class LaunchGate:
    def __init__(self,m):
        self.m=m;self.proofAt=None;self.lastEvidence=None;self.heartbeat=None;self.journal=BASE/'owned-santa-rules.json';self.catalog=BASE/'protected-executables.json'
        self._inventory_stat=None;self._last_full_inventory=0.0
    def cli(self,*args):return cmd([str(CTL),*args],timeout=8).stdout
    def available(self):
        if not CTL.is_file():raise RuntimeError('Santa 尚未安装')
        lines=cmd(['/usr/bin/systemextensionsctl','list'],timeout=4).stdout.splitlines()
        if not any(TEAM in x and EXT in x and '[activated enabled]' in x for x in lines):raise RuntimeError('Santa 系统扩展尚未批准或未运行')
        state=json.loads(self.cli('status','--json'))
        if state.get('daemon',{}).get('mode')!='Monitor':raise RuntimeError('Santa must be in Monitor mode; other policy is not modified')
        if state.get('daemon',{}).get('static_rules',0):raise RuntimeError('external Santa static rules present')
        return state
    def exported(self):
        target=BASE/'santa-rule-readback.json';target.unlink(missing_ok=True)
        result=cmd([str(CTL),'rule','--export',str(target)],timeout=8,check=False)
        if result.returncode:
            if result.returncode==1 and 'No rules to export.' in result.stdout+result.stderr:
                stats=json.loads(self.cli('status','--json'))
                if not any(stats.get('rule_types',{'unknown':1}).values()):return []
            raise RuntimeError('unable to read Santa rule database')
        return json.loads(target.read_text())['rules']
    def owned(self):return json.loads(self.journal.read_text()) if self.journal.exists() else []
    def check_foreign(self):
        own={key(r) for r in self.owned()}
        if any(key(r) not in own for r in self.exported()):raise RuntimeError('external Santa rules present; refusing to override them')
    def prepare(self):
        self.available();self.check_foreign()
        items=inventory(self.m);atomic(self.catalog,items)
        self._inventory_stat=inventory_stat_signature(self.m,items)
        self._last_full_inventory=time.monotonic()
        canary=RUN/'GuardExecCanary'
        if not canary.exists():raise RuntimeError('execution denial canary missing')
        rules=[{'rule_type':'BINARY','identifier':hashlib.sha256(canary.read_bytes()).hexdigest(),'policy':'SILENT_BLOCKLIST','custom_msg':'线路保护：执行拦截自检'}]
        # BINARY also covers the inspected bytes; SIGNINGID continues to deny the selected app identity across updates.
        for item in items:
            if item.get('scopedSigningID',False):
                rules.append({'rule_type':'SIGNINGID','identifier':item['signingID'],'policy':'BLOCKLIST'})
            rules.append({'rule_type':'BINARY','identifier':item['sha256'],'policy':'BLOCKLIST'})
        rules=list({key(r):r for r in rules}.values())
        # A changed application version requires a paused re-preparation, never automatic acceptance.
        old=self.owned();all_rules=list({key(r):r for r in old+rules}.values())
        atomic(self.journal,all_rules);self.block()
    def block(self):
        self.available();self.check_foreign()
        if not self.owned():raise RuntimeError('launch rules not prepared')
        payload=BASE/'santa-import.json';atomic(payload,{'rules':self.owned()})
        self.cli('rule','--import',str(payload));self.cli('flushcache');self.verify(True)
    def allow_apps(self):
        # Verify while the application is still blocked; never wait for evidence after allowing it.
        self.verify(True)
        # Retain the canary block so an active AUTH_EXEC denial can be tested continuously.
        payload=BASE/'santa-import.json';atomic(payload,{'rules':[{**r,'policy':'REMOVE'} for r in self.owned()[1:]]})
        self.cli('rule','--import',str(payload))
        self.cli('flushcache');self.verify(False,proof=False)
    def release(self):
        if not self.owned():return
        self.available();self.check_foreign()
        payload=BASE/'santa-import.json';atomic(payload,{'rules':[{**r,'policy':'REMOVE'} for r in self.owned()]})
        self.cli('rule','--import',str(payload))
        self.cli('flushcache')
        if self.exported():raise RuntimeError('owned launch rules remain')
        self.journal.unlink()
    @staticmethod
    def matching_denial(text,pid,path,digest):
        for line in text.splitlines():
            match=re.match(r'^\[[^\]]+\] I santad: (action=EXEC\|.*)$',line)
            if not match:continue
            payload=match[1].split('|args=',1)[0]
            fields=dict(x.split('=',1) for x in payload.split('|') if '=' in x)
            if (fields.get('decision')=='DENY' and fields.get('pid')==str(pid)
                    and fields.get('sha256')==digest and fields.get('path')==str(Path(path).resolve())):
                return {'pid':pid,'sha256':digest,'decision':'DENY','reason':fields.get('reason'),'path':str(Path(path).resolve())}
        return None
    def denial_test(self,path=None,log_path=Path('/var/db/santa/santa.log')):
        target=Path(path or RUN/'GuardExecCanary');digest=sha256_file(target)
        # Observe only new, bounded log data, seamlessly following newsyslog inode rotation.
        # A SIGKILL alone is never proof of AUTH_EXEC denial.
        log_path=Path(log_path)
        log=log_path.open('rb')
        try:
            log.seek(0,2)
            st=os.fstat(log.fileno());open_id=(st.st_dev,st.st_ino)
            proc=subprocess.Popen([str(target),'--version'],stdout=subprocess.PIPE,stderr=subprocess.PIPE,
                                  user=self.m['uid'],group=self.m['gid'])
            try:proc.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill();proc.communicate();raise RuntimeError('execution denial test timed out')
            if proc.returncode not in (-9,-15):raise RuntimeError('execution was not denied by the kernel (exit '+str(proc.returncode)+')')
            end=time.monotonic()+12;data=b''
            while time.monotonic()<end and len(data)<2*1024*1024:
                chunk=log.read(min(65536,2*1024*1024-len(data)))
                if chunk:
                    data+=chunk
                    evidence=self.matching_denial(data.decode('utf-8','replace'),proc.pid,target,digest)
                    if evidence:self.lastEvidence=evidence;self.proofAt=time.monotonic();return True
                else:
                    try:
                        cur=log_path.stat()
                        if (cur.st_dev,cur.st_ino)!=open_id or cur.st_size<log.tell():
                            log.close()
                            log=log_path.open('rb')
                            fst=os.fstat(log.fileno());open_id=(fst.st_dev,fst.st_ino)
                            continue
                    except FileNotFoundError:
                        pass
                if self.heartbeat:self.heartbeat()
                time.sleep(.1)
        finally:
            log.close()
        raise RuntimeError('kernel termination has no fresh Santa DENY event within 12s; pid='+str(proc.pid))
    def confirm_denied_processes(self,entries,since,timeout=12):
        wanted={int(pid):(path,sha256_file(Path(path))) for pid,path in entries.items()}
        end=time.monotonic()+timeout;confirmed={}
        while time.monotonic()<end:
            with Path('/var/db/santa/santa.log').open('rb') as log:
                log.seek(0,2);log.seek(max(0,log.tell()-512*1024));text=log.read().decode('utf-8','replace')
            recent=[]
            for line in text.splitlines():
                try:stamp=datetime.datetime.fromisoformat(line[1:25].replace('Z','+00:00')).timestamp()
                except (ValueError,TypeError):continue
                if stamp>=since-1:recent.append(line)
            text='\n'.join(recent)
            for pid,(path,digest) in wanted.items():
                item=self.matching_denial(text,pid,path,digest)
                if item:confirmed[pid]=item
            if len(confirmed)==len(wanted):return confirmed
            if self.heartbeat:self.heartbeat()
            time.sleep(.1)
        return None
    def verify(self,blocked,proof=True):
        self.available();self.check_foreign()
        wanted={key(r) for r in (self.owned() if blocked else self.owned()[:1])}
        actual=self.exported();policies={key(r):r['policy'] for r in self.owned()}
        if {key(r) for r in actual}!=wanted or any(r['policy']!=policies.get(key(r)) for r in actual):raise RuntimeError('launch gate rules differ')
        if proof and (self.proofAt is None or time.monotonic()-self.proofAt>15):self.denial_test()
        if blocked:
            paths=[x['path'] for x in json.loads(self.catalog.read_text())]
            values=self.effective_rules(paths)
            if len(values)!=len(paths) or any(not x.get('Rule','').startswith('Blocked') for x in values):raise RuntimeError('Application effective execution decision is not BLOCK')
        return True
    def effective_rules(self,paths):
        """Santa's effective rule for each path, asked in small batches. A batch that only timed out is
        asked once more (a slow answer is not a changed rule); a second timeout fails the check."""
        values=[]
        for i in range(0,len(paths),FILEINFO_BATCH):
            batch=paths[i:i+FILEINFO_BATCH]
            try:out=self.cli('fileinfo','--json','--key','Rule',*batch)
            except subprocess.TimeoutExpired:out=self.cli('fileinfo','--json','--key','Rule',*batch)
            values+=json.loads(out)
        return values
    def unchanged(self,force=False):
        old=json.loads(self.catalog.read_text())
        now=time.monotonic()
        if not force and self._inventory_stat is not None and now-self._last_full_inventory<FULL_INVENTORY_INTERVAL:
            current_stat=inventory_stat_signature(self.m,old)
            if current_stat is not None and current_stat==self._inventory_stat:
                return
        if inventory(self.m)!=old:raise RuntimeError('Application updated; pause and prepare the inspected binaries again')
        self._inventory_stat=inventory_stat_signature(self.m,old)
        self._last_full_inventory=now
