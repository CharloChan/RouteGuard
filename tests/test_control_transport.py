import concurrent.futures,json,os,queue,socket,tempfile,threading,time,unittest
from pathlib import Path
from unittest.mock import patch
from guard_service import Guard,ControlReply
from support import make_resident

class ControlTransportTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.path=str(Path(self.tmp.name)/'control')
        self.server=socket.socket(socket.AF_UNIX);self.server.bind(self.path);self.server.listen(32)
        self.guard=make_resident(self);self.guard.m={'uid':os.getuid()};self.guard.q=queue.Queue()
        self.guard._status_lock=threading.Lock();self.guard._cached_status=None
        self.stop=threading.Event();self.listener=threading.Thread(target=self.guard.accept_controls,args=(self.server,self.stop));self.listener.start()
    def tearDown(self):
        self.stop.set();self.listener.join(2);self.server.close();self.tmp.cleanup()
    def send(self,obj):
        s=socket.socket(socket.AF_UNIX);s.settimeout(3);s.connect(self.path);s.sendall(json.dumps(obj).encode()+b'\n');return s
    def read(self,s):
        data=b''
        while b'\n' not in data:data+=s.recv(65536)
        return json.loads(data)
    def test_slow_action_does_not_stop_accepting_twelve_other_clients(self):
        clients=[self.send({'action':'status','sequence':i}) for i in range(13)]
        try:
            # Do not process any action yet. The previous serial accept loop
            # could enqueue only one and refused connects beyond its backlog.
            pending=[self.guard.q.get(timeout=2) for _ in clients]
            self.assertEqual({obj['sequence'] for obj,_ in pending},set(range(13)))
            for obj,reply in pending:reply.put({'sequence':obj['sequence']})
            self.assertEqual([self.read(c)['sequence'] for c in clients],list(range(13)))
        finally:
            for c in clients:c.close()
    def test_wrong_user_cannot_enqueue_action(self):
        self.guard.m={'uid':os.getuid()+1}
        with self.send({'action':'arm'}) as c:self.assertIn('error',self.read(c))
        self.assertTrue(self.guard.q.empty())
    def test_invalid_input_does_not_stop_following_client(self):
        with self.send({'action':False}) as c:self.assertIn('error',self.read(c))
        with self.send({'action':'status'}) as c:
            obj,reply=self.guard.q.get(timeout=2);reply.put({'phase':'PAUSED'})
            self.assertEqual(self.read(c)['phase'],'PAUSED')
    def test_expired_or_cancelled_action_is_not_eligible_to_execute(self):
        reply=ControlReply();self.assertFalse(reply.expired())
        reply.deadline=time.monotonic()-1;self.assertTrue(reply.expired())
        reply=ControlReply();reply.cancelled.set();self.assertTrue(reply.expired())

if __name__=='__main__':unittest.main()
