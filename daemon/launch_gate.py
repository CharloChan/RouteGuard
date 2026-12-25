"""Narrow Santa adapter. No own ES entitlement; official signed Santa is required.
Never adopt an existing rule database. Journal owned identifiers before mutation.
"""
import errno,hashlib,json,os,subprocess,threading,time,re,datetime
from pathlib import Path
from guardlib import BASE,RUN,CHROME,cmd,atomic
CTL=Path('/Applications/Santa.app/Contents/MacOS/santactl')
EXT='com.northpolesec.santa.daemon'
TEAM='ZMCG7MLDV9'

def key(rule):return (rule['rule_type'],rule['identifier'])

from protected_apps import inventory, inventory_stat_signature, matches, sha256_file

FULL_INVENTORY_INTERVAL = 600.0
# Periodic full santactl fileinfo re-verification while locked (stat changes trigger immediate re-check).
EFFECTIVE_RULES_INTERVAL = 600.0
# santactl fileinfo hashes every binary it is given; cap both count and total bytes per batch so large
# binaries (e.g. 300+ MB CLIs) run individually inside their own timeout window.
FILEINFO_BATCH = 6
FILEINFO_MAX_BYTES = 128 * 1024 * 1024
FILEINFO_TIMEOUT = 25


class LaunchGateInventoryDrift(RuntimeError):
    """Protected binaries on disk changed (e.g. Sparkle on-quit update) since rules were prepared."""


class LaunchGate:
    def __init__(self,m):
        self.m=m;self.proofAt=None;self.lastEvidence=None;self.heartbeat=None;self.journal=BASE/'owned-santa-rules.json';self.catalog=BASE/'protected-executables.json'
        self._inventory_stat=None;self._last_full_inventory=0.0
        self._verified_stat=None;self._last_effective_check=0.0
    def _cmd_retry(self,argv,timeout=10,check=True,retry_nonzero=False):
        """Retry once on TimeoutExpired (and optionally on a single transient non-zero read-only query)."""
        try:
            res=cmd(argv,timeout=timeout,check=check)
            if retry_nonzero and not check and res.returncode and 'No rules to export.' not in (res.stdout+res.stderr):
                time.sleep(0.3)
                return cmd(argv,timeout=timeout,check=check)
            return res
        except subprocess.TimeoutExpired:
            return cmd(argv,timeout=timeout,check=check)
        except RuntimeError:
            if not retry_nonzero:raise
            time.sleep(0.3)
            return cmd(argv,timeout=timeout,check=check)
    def cli(self,*args,retry_nonzero=False):
        timeout=FILEINFO_TIMEOUT if args and args[0]=='fileinfo' else 10
        return self._cmd_retry([str(CTL),*args],timeout=timeout,retry_nonzero=retry_nonzero).stdout
    def inventory_drifted(self):
        """Fast stat-only check for whether protected binaries changed on disk since prepare()."""
        if not self.catalog.exists():return False
        try:old=json.loads(self.catalog.read_text())
        except (OSError,ValueError):return True
        if self._inventory_stat is None:return False
        current=inventory_stat_signature(self.m,old)
        return current is None or current!=self._inventory_stat
    def available(self):
        if not CTL.is_file():raise RuntimeError('Santa 尚未安装')
        lines=self._cmd_retry(['/usr/bin/systemextensionsctl','list'],timeout=6,retry_nonzero=True).stdout.splitlines()
        if not any(TEAM in x and EXT in x and '[activated enabled]' in x for x in lines):raise RuntimeError('Santa 系统扩展尚未批准或未运行')
        state=json.loads(self.cli('status','--json',retry_nonzero=True))
        if state.get('daemon',{}).get('mode') is None:
            time.sleep(0.2)
            state=json.loads(self.cli('status','--json',retry_nonzero=True))
        if state.get('daemon',{}).get('mode')!='Monitor':raise RuntimeError('Santa must be in Monitor mode; other policy is not modified')
        if state.get('daemon',{}).get('static_rules',0):raise RuntimeError('external Santa static rules present')
        return state
    def exported(self):
        target=BASE/f'santa-rule-readback.{os.getpid()}.{threading.get_ident()}.json';target.unlink(missing_ok=True)
        try:
            result=self._cmd_retry([str(CTL),'rule','--export',str(target)],timeout=10,check=False,retry_nonzero=True)
            if result.returncode:
                if result.returncode==1 and 'No rules to export.' in result.stdout+result.stderr:
                    stats=json.loads(self.cli('status','--json',retry_nonzero=True))
                    if not any(stats.get('rule_types',{'unknown':1}).values()):return []
                raise RuntimeError('unable to read Santa rule database')
            return json.loads(target.read_text())['rules']
        finally:
            target.unlink(missing_ok=True)
    def owned(self):return json.loads(self.journal.read_text()) if self.journal.exists() else []
    def check_foreign(self,rules=None):
        own={key(r) for r in self.owned()}
        actual=self.exported() if rules is None else rules
        if any(key(r) not in own for r in actual):raise RuntimeError('external Santa rules present; refusing to override them')
        return actual
    def prepare(self):
        self.available();self.check_foreign()
        items=inventory(self.m);atomic(self.catalog,items)
        self._inventory_stat=inventory_stat_signature(self.m,items)
        self._last_full_inventory=time.monotonic()
        canary=RUN/'GuardExecCanary'
        if not canary.exists():raise RuntimeError('execution denial canary missing')
        rules=[{'rule_type':'BINARY','identifier':hashlib.sha256(canary.read_bytes()).hexdigest(),'policy':'SILENT_BLOCKLIST','custom_msg':'线路保护：执行拦截自检'}]
        # BINARY also covers the inspected bytes; SIGNINGID continues to deny the selected app identity across updates.
        # SILENT_BLOCKLIST enforces identical kernel AUTH_EXEC denial and santa.log decision=DENY audit events
        # without interrupting the user with repetitive Santa alert dialogs during automatic teardown/lock.
        for item in items:
            if item.get('scopedSigningID',False):
                rules.append({'rule_type':'SIGNINGID','identifier':item['signingID'],'policy':'SILENT_BLOCKLIST'})
            rules.append({'rule_type':'BINARY','identifier':item['sha256'],'policy':'SILENT_BLOCKLIST'})
        rules=list({key(r):r for r in rules}.values())
        # A changed application version requires a paused re-preparation, never automatic acceptance.
        old=[{**r,'policy':'SILENT_BLOCKLIST'} if r.get('policy')=='BLOCKLIST' else r for r in self.owned()]
        all_rules=list({key(r):r for r in old+rules}.values())
        atomic(self.journal,all_rules);self.block()
    def block(self):
        self.available();self.check_foreign()
        if not self.owned():raise RuntimeError('launch rules not prepared')
        self._verified_stat=None
        payload=BASE/'santa-import.json';atomic(payload,{'rules':self.owned()})
        self.cli('rule','--import',str(payload));self.cli('flushcache');self.verify(True,force_fileinfo=True)
    def allow_apps(self):
        # Verify while the application is still blocked; never wait for evidence after allowing it.
        self.verify(True)
        self._verified_stat=None
        # Retain the canary block so an active AUTH_EXEC denial can be tested continuously.
        payload=BASE/'santa-import.json';atomic(payload,{'rules':[{**r,'policy':'REMOVE'} for r in self.owned()[1:]]})
        self.cli('rule','--import',str(payload))
        self.cli('flushcache');self.verify(False,proof=False)
    def release(self):
        self._verified_stat=None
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
    def _diagnose_block_failure(self,items,values):
        paths=[x['path'] for x in items]
        missing=[p for p in paths if not Path(p).is_file()]
        if missing:
            raise LaunchGateInventoryDrift(f'Application effective execution decision is not BLOCK: 文件已变更或不存在（{Path(missing[0]).name} 等 {len(missing)} 项）')
        changed=[]
        for item in items:
            try:
                if sha256_file(Path(item['path']))!=item.get('sha256'):
                    changed.append(item['path'])
                    break
            except OSError:
                changed.append(item['path'])
                break
        if changed:
            raise LaunchGateInventoryDrift(f'Application effective execution decision is not BLOCK: 应用文件已更新（{Path(changed[0]).name}）')
        if len(values)!=len(paths):
            raise RuntimeError(f'Application effective execution decision is not BLOCK: santactl 返回数量不符（{len(values)}/{len(paths)}）')
        bad_rules=sorted({str(x.get('Rule','None')) for x in values if not x.get('Rule','').startswith('Blocked')})
        raise RuntimeError(f'Application effective execution decision is not BLOCK: {", ".join(bad_rules[:3])}')
    def verify(self,blocked,proof=True,force_fileinfo=False):
        self.available()
        actual=self.exported()
        self.check_foreign(actual)
        owned=self.owned()
        wanted={key(r) for r in (owned if blocked else owned[:1])}
        policies={key(r):r['policy'] for r in owned}
        if {key(r) for r in actual}!=wanted or any(r['policy']!=policies.get(key(r)) for r in actual):raise RuntimeError('launch gate rules differ')
        if proof and (self.proofAt is None or time.monotonic()-self.proofAt>15):self.denial_test()
        if blocked:
            items=json.loads(self.catalog.read_text())
            paths=[x['path'] for x in items]
            current_stat=inventory_stat_signature(self.m,items)
            if current_stat is None or (self._inventory_stat is not None and current_stat!=self._inventory_stat):
                self._verified_stat=None
                missing=[p for p in paths if not Path(p).is_file()]
                if missing:
                    raise LaunchGateInventoryDrift(f'Application effective execution decision is not BLOCK: 文件已变更或不存在（{Path(missing[0]).name} 等 {len(missing)} 项）')
                if current_stat is not None:
                    try:
                        same_inventory=inventory(self.m)==items
                    except Exception as exc:
                        raise LaunchGateInventoryDrift(f'Application effective execution decision is not BLOCK: {exc}') from exc
                    if same_inventory:
                        self._inventory_stat=current_stat
                    else:
                        raise LaunchGateInventoryDrift('Application effective execution decision is not BLOCK: 应用目录或组件在锁定期间发生变化')
                else:
                    raise LaunchGateInventoryDrift('Application effective execution decision is not BLOCK: 应用目录或组件在锁定期间发生变化')
            now=time.monotonic()
            need_fileinfo=(
                force_fileinfo
                or self._verified_stat is None
                or current_stat!=self._verified_stat
                or now-self._last_effective_check>=EFFECTIVE_RULES_INTERVAL
            )
            if need_fileinfo:
                values=self.effective_rules(paths)
                if len(values)!=len(paths) or any(not x.get('Rule','').startswith('Blocked') for x in values):
                    self._verified_stat=None
                    self._diagnose_block_failure(items,values)
                self._verified_stat=current_stat
                self._last_effective_check=now
        return True
    @staticmethod
    def _fileinfo_batches(paths):
        batches=[];batch=[];batch_bytes=0
        for p in paths:
            try:size=os.path.getsize(p)
            except OSError:size=0
            if batch and (len(batch)>=FILEINFO_BATCH or batch_bytes+size>FILEINFO_MAX_BYTES):
                batches.append(batch);batch=[];batch_bytes=0
            batch.append(p);batch_bytes+=size
            if size>=FILEINFO_MAX_BYTES:
                batches.append(batch);batch=[];batch_bytes=0
        if batch:batches.append(batch)
        return batches
    def effective_rules(self,paths):
        """Santa's effective rule for each path, asked in size- and count-bounded batches. A batch that only
        timed out is asked once more (a slow answer is not a changed rule); a second timeout fails the check."""
        values=[]
        for batch in self._fileinfo_batches(paths):
            try:out=self.cli('fileinfo','--json','--key','Rule',*batch)
            except subprocess.TimeoutExpired:out=self.cli('fileinfo','--json','--key','Rule',*batch)
            values+=json.loads(out)
        return values
    def _safe_companion_rotation(self,old,current):
        """Accept background runtime rotation of signed companion binaries only when:
        - every primary app/CLI executable is strictly unchanged,
        - every added or removed companion carries a scoped SIGNINGID already enforced in Santa's owned rules, and
        - every new/changed companion path is already covered by active Clash routing prefixes.
        """
        old_primary=[x for x in old if not x.get('companion')]
        cur_primary=[x for x in current if not x.get('companion')]
        if old_primary!=cur_primary:return False
        def _sig(item):return (item['path'],item.get('sha256'),item.get('signingID'),bool(item.get('scopedSigningID')))
        old_map={_sig(x):x for x in old if x.get('companion')}
        cur_map={_sig(x):x for x in current if x.get('companion')}
        if set(old_map)==set(cur_map):return True
        owned_signing_ids={r['identifier'] for r in self.owned() if r.get('rule_type')=='SIGNINGID'}
        for key_removed in set(old_map)-set(cur_map):
            item=old_map[key_removed]
            if not item.get('scopedSigningID') or item.get('signingID') not in owned_signing_ids:
                return False
        for key_added in set(cur_map)-set(old_map):
            item=cur_map[key_added]
            if not item.get('scopedSigningID') or item.get('signingID') not in owned_signing_ids:
                return False
            if not matches(item['path'],self.m):
                return False
        return True
    def unchanged(self,force=False):
        old=json.loads(self.catalog.read_text())
        now=time.monotonic()
        if not force and self._inventory_stat is not None and now-self._last_full_inventory<FULL_INVENTORY_INTERVAL:
            current_stat=inventory_stat_signature(self.m,old)
            if current_stat is not None and current_stat==self._inventory_stat:
                return
        current=inventory(self.m)
        if current!=old:
            if not self._safe_companion_rotation(old,current):
                raise RuntimeError('Application updated; pause and prepare the inspected binaries again')
            atomic(self.catalog,current)
        self._inventory_stat=inventory_stat_signature(self.m,current)
        self._last_full_inventory=now
