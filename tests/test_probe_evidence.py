import concurrent.futures,json,socket,struct,subprocess,threading,time,unittest
from unittest.mock import Mock,patch
from ipv4_gateway import Gateway,ProbeTrace,exact
from resident import Resident
from health import CheckFailure
from support import make_resident

class ProbeEvidenceTests(unittest.TestCase):
    def test_health_explains_stage_without_claiming_exit_changed(self):
        from health import Health
        h=Health();h.begin()
        failure={'service':'www.cloudflare.com','code':28,'ip':None,'gatewayTrace':{'active':1,'peakActive':2,'rejected':0,'requests':[{'stage':'upstream_connect'}]}}
        h.samples([{'service':'api.ipify.org','code':0,'ip':'24.249.30.21'},failure],'24.249.30.21')
        # One service confirmed the exit: the row passes, and the stalled one is still explained.
        row=h.rows['exit'];self.assertEqual(row['status'],'passed');self.assertNotIn('实测出口与预期不符',row['detail'])
        self.assertTrue(any('目标连接回应' in e['value'] for e in row['evidence']))
        failure['gatewayTrace']['requests'][0]['stage']='dns';h.samples([failure],'24.249.30.21');self.assertEqual(h.rows['dns']['status'],'failed')
    def test_real_socks_stalls_distinguish_local_accept_auth_and_upstream_connect(self):
        # Real loopback TCP and the system curl, no Internet or packet filter changes.
        for stage in ('upstream_auth','upstream_connect'):
            with self.subTest(stage=stage),socket.socket() as upstream:
                upstream.bind(('127.0.0.1',0));upstream.listen();release=threading.Event();reached=threading.Event()
                def serve():
                    conn,_=upstream.accept()
                    with conn:
                        exact(conn,3)
                        if stage=='upstream_connect':
                            conn.sendall(b'\x05\x00');exact(conn,10)
                        reached.set();release.wait(3)
                server=threading.Thread(target=serve);server.start()
                with Gateway(0,upstream.getsockname()[1],resolver=lambda host:'1.1.1.1',trace_probes=True) as gw:
                    threading.Thread(target=gw.serve_forever,daemon=True).start()
                    started=time.monotonic()
                    try:
                        p=subprocess.run(['/usr/bin/curl','-q','-sS','--noproxy','','--proxy','socks5h://127.0.0.1:'+str(gw.server_address[1]),'--max-time','.3','-o','/dev/null','-w','%{json}','https://checkip.amazonaws.com/'],capture_output=True,text=True,timeout=2)
                        self.assertTrue(reached.is_set());self.assertEqual(p.returncode,28)
                        row=gw.trace.snapshot(started)['requests'][0]
                        self.assertEqual(row['stage'],stage);self.assertEqual(row['host'],'checkip.amazonaws.com');self.assertFalse(row['finished'])
                        # On this macOS curl, a zero connect metric does not disprove TCP accept.
                        self.assertEqual(json.loads(p.stdout)['time_connect'],0)
                    finally:release.set();gw.shutdown();server.join(2)

    def test_dns_failure_recorded_without_error_message_or_credentials(self):
        def fail(host):raise OSError('secret credential must not be saved')
        with Gateway(0,1,resolver=fail,trace_probes=True) as gw:
            threading.Thread(target=gw.serve_forever,daemon=True).start();started=time.monotonic()
            try:
                with socket.create_connection(gw.server_address) as client:
                    client.settimeout(2);client.sendall(b'\x05\x01\x00');exact(client,2)
                    host=b'api.ipify.org';client.sendall(b'\x05\x01\x00\x03'+bytes([len(host)])+host+struct.pack('!H',443))
                    self.assertNotEqual(exact(client,10)[1],0);self.assertEqual(client.recv(1),b'')
                trace=gw.trace.snapshot(started);row=trace['requests'][0]
                self.assertEqual(row['stage'],'dns');self.assertTrue(row['finished']);self.assertEqual(trace['active'],0)
                self.assertNotIn('secret',json.dumps(trace))
            finally:gw.shutdown()

    def test_trace_bounded_and_business_destinations_not_recorded(self):
        t=ProbeTrace(True)
        for i in range(100):
            r=t.begin(('127.0.0.1',1000+i));t.mark(r,'dns','private-business.example');t.end(r)
        d=t.snapshot(0);self.assertEqual(len(d['requests']),64);self.assertEqual(d['active'],0);self.assertEqual(d['peakActive'],1)
        self.assertNotIn('private-business',json.dumps(d));d['requests'][0]['stage']='mutated'
        self.assertNotEqual(t.snapshot(0)['requests'][0]['stage'],'mutated')
        off=ProbeTrace();self.assertIsNone(off.begin(('127.0.0.1',1)));self.assertEqual(off.snapshot(0)['requests'],[])

class ProbeSchedulingTests(unittest.TestCase):
    def resident(self):
        r=make_resident(self);r.state={};r.m={'expectedIP':'24.249.30.21'};r.ip_job=None;r.last_probe=0;r.exit_pool=Mock();r.probe=Mock();r.observed_samples=Mock();return r
    def test_slow_round_never_overlaps_and_next_waits_from_completion(self):
        from resident import EXIT_PROBE_INTERVAL
        r=self.resident();job=concurrent.futures.Future();r.exit_pool.submit.return_value=job
        t0=EXIT_PROBE_INTERVAL+1
        r.poll_exit_probe(t0)
        for at in (t0+1,t0+4,t0+7,t0+11):r.poll_exit_probe(at)
        r.exit_pool.submit.assert_called_once()
        job.set_result([{'ip':'24.249.30.21'},{'ip':'24.249.30.21'}])
        with patch('resident.continuous',return_value=t0+11):r.poll_exit_probe(t0+11)
        r.poll_exit_probe(t0+11+EXIT_PROBE_INTERVAL);r.exit_pool.submit.assert_called_once()
        r.exit_pool.submit.return_value=concurrent.futures.Future();r.poll_exit_probe(t0+11+EXIT_PROBE_INTERVAL+0.1)
        self.assertEqual(r.exit_pool.submit.call_count,2)
    def test_stalled_or_failed_round_raises_without_submitting_retry(self):
        from resident import EXIT_PROBE_INTERVAL,EXIT_PROBE_HUNG_AFTER
        t0=EXIT_PROBE_INTERVAL+1
        # A hung round fails closed; a round that returns only timeouts goes to the bounded
        # freeze-and-verify step instead of retrying.
        for completed in (False,True):
            r=self.resident();r._handle_transient_probe_timeout=Mock();job=concurrent.futures.Future();r.exit_pool.submit.return_value=job;r.poll_exit_probe(t0)
            r.ip_job[1]['started']=t0
            if completed:
                job.set_result([{'ip':None}]);r.poll_exit_probe(t0+EXIT_PROBE_HUNG_AFTER+1)
                r._handle_transient_probe_timeout.assert_called_once_with([{'ip':None}])
            else:
                with self.assertRaises((RuntimeError,CheckFailure)):r.poll_exit_probe(t0+EXIT_PROBE_HUNG_AFTER+1)
            r.exit_pool.submit.assert_called_once()

if __name__=='__main__':unittest.main()
