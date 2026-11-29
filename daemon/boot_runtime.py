"""Reconstruct volatile runtime objects before either root daemon uses them."""
import fcntl,hashlib,os,stat,sys
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent))
from guardlib import BASE,RUN,Firewall,BLOCK

def prepare_runtime(base=BASE,run=RUN,owner=0):
    # /var/run is volatile. Both daemons independently establish this directory;
    # neither assumes launchd starts the other first.
    run.mkdir(mode=0o755,exist_ok=True)
    info=run.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid!=owner or info.st_mode&0o022:
        raise RuntimeError('unsafe runtime directory')
    run.chmod(0o755)
    if (base/'armed').exists():
        with (base/'transition.lock').open('a') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX)
            if (base/'armed').exists():Firewall().load(BLOCK)
    source=base/'GuardExecCanary';target=run/'GuardExecCanary'
    st=source.lstat()
    if not stat.S_ISREG(st.st_mode) or st.st_uid!=owner or st.st_mode&0o022:
        raise RuntimeError('unsafe installed execution canary')
    data=source.read_bytes()
    # Never run an existing untrusted object, or follow a link in the public directory.
    if target.is_symlink():raise RuntimeError('runtime canary symlink refused')
    if target.exists():
        st=target.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid!=owner or st.st_mode&0o022:
            raise RuntimeError('unsafe runtime canary')
        if target.read_bytes()==data and st.st_mode&0o777==0o755:return
    temp=run/('GuardExecCanary.'+str(os.getpid())+'.new')
    fd=os.open(temp,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
    try:
        with os.fdopen(fd,'wb') as out:out.write(data);out.flush();os.fsync(out.fileno())
        temp.chmod(0o755);temp.replace(target)
    finally:temp.unlink(missing_ok=True)
    if hashlib.sha256(target.read_bytes()).digest()!=hashlib.sha256(data).digest():
        raise RuntimeError('execution canary publication differs')

if __name__=='__main__':
    if os.geteuid()!=0:raise SystemExit('requires root')
    os.umask(0o077);prepare_runtime()
