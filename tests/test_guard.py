import asyncio,io,json,socket,struct,threading,time,unittest
from unittest.mock import patch
from pathlib import Path
from tempfile import TemporaryDirectory
import guardlib as g
from ipv4_gateway import Gateway,public4,exact
from guard_service import Guard
from support import make_resident

class GatewayTests(unittest.TestCase):
    def test_relay_failure_after_connect_never_sends_second_socks_reply(self):
        async def failing_pipe(self, reader, writer, row, direction):
            raise OSError('relay failed')
        async def fake_connect(*args, **kwargs):
            r = unittest.mock.AsyncMock()
            w = unittest.mock.MagicMock()
            return r, w
        with patch('ipv4_gateway._async_socks_connect', side_effect=fake_connect), patch.object(Gateway, '_pipe', failing_pipe), Gateway(0, 1, lambda h: '1.1.1.1') as gw:
            threading.Thread(target=gw.serve_forever, daemon=True).start()
            try:
                with socket.create_connection(gw.server_address) as c:
                    c.settimeout(1); c.sendall(b'\x05\x01\x00'); exact(c, 2)
                    c.sendall(b'\x05\x01\x00\x01\x01\x01\x01\x01\x01\xbb')
                    self.assertEqual(exact(c, 10)[1], 0); self.assertEqual(c.recv(10), b'')
            finally:
                gw.shutdown()
    def test_shutdown_closes_active_connections_and_rebinds(self):
        remote=[]
        async def dial(*args,**kwargs):
            a,b=socket.socketpair();remote.append(b)
            return await asyncio.open_connection(sock=a)
        with patch('ipv4_gateway._async_socks_connect',side_effect=dial):
            gw=Gateway(0,1,lambda h:'1.1.1.1');port=gw.server_address[1];threading.Thread(target=gw.serve_forever,daemon=True).start()
            c=socket.create_connection(gw.server_address);c.settimeout(1);c.sendall(b'\x05\x01\x00');exact(c,2)
            c.sendall(b'\x05\x01\x00\x01\x01\x01\x01\x01\x01\xbb');self.assertEqual(exact(c,10)[1],0)
            gw.shutdown();gw.server_close()
            try:self.assertEqual(c.recv(1),b'')
            except ConnectionResetError:pass
            c.close()
            with Gateway(port,1,lambda h:'1.1.1.1'):pass
            for peer in remote:peer.close()
    def test_deny_private_v6(self):
        for value in ['::1','2606:4700::1111','127.0.0.1','192.168.0.1','198.18.0.1','not-an-ip']:
            with self.assertRaises(ValueError):public4(value)
    def test_forward_literal_never_domain(self):
        seen=[]
        async def dial(port,host,dst,auth=None,observe=None,timeout=5):
            seen.append((host,dst));a,b=socket.socketpair()
            def echo():
                b.sendall(b.recv(8));b.close()
            threading.Thread(target=echo,daemon=True).start()
            return await asyncio.open_connection(sock=a)
        with patch('ipv4_gateway._async_socks_connect',side_effect=dial),Gateway(0,1,lambda h:'1.1.1.1') as gw:
            threading.Thread(target=gw.serve_forever,daemon=True).start()
            with socket.create_connection(gw.server_address) as c:
                c.sendall(b'\x05\x01\x00');self.assertEqual(exact(c,2),b'\x05\x00')
                h=b'example.com';c.sendall(b'\x05\x01\x00\x03'+bytes([len(h)])+h+b'\x01\xbb')
                self.assertEqual(exact(c,10)[1],0);c.sendall(b'test');self.assertEqual(exact(c,4),b'test')
            gw.shutdown()
        self.assertEqual(seen,[('1.1.1.1',443)])
    def test_one_way_streaming_survives_idle_timeout_while_bidirectional_silence_reaps(self):
        peers = []
        async def dial(*args, **kwargs):
            a, b = socket.socketpair()
            peers.append(b)
            return await asyncio.open_connection(sock=a)
        with patch('ipv4_gateway._async_socks_connect', side_effect=dial), Gateway(0, 1, lambda h: '1.1.1.1', idle_timeout=0.50) as gw:
            threading.Thread(target=gw.serve_forever, daemon=True).start()
            try:
                # 1. Active server-to-client streaming while client sends nothing must stay alive well past idle_timeout
                with socket.create_connection(gw.server_address) as c:
                    c.settimeout(3)
                    c.sendall(b'\x05\x01\x00'); exact(c, 2)
                    c.sendall(b'\x05\x01\x00\x01\x01\x01\x01\x01\x01\xbb')
                    self.assertEqual(exact(c, 10)[1], 0)
                    remote = peers[-1]
                    received = b''
                    for i in range(6):
                        time.sleep(0.18)  # total 1.08s > 2x idle_timeout, client stays completely silent
                        remote.sendall(f'chunk{i}'.encode())
                        received += exact(c, 6)
                    self.assertEqual(received, b'chunk0chunk1chunk2chunk3chunk4chunk5')
                # 2. Bidirectional silence past idle_timeout reaps cleanly
                with socket.create_connection(gw.server_address) as c2:
                    c2.settimeout(3)
                    c2.sendall(b'\x05\x01\x00'); exact(c2, 2)
                    c2.sendall(b'\x05\x01\x00\x01\x01\x01\x01\x01\x01\xbb')
                    self.assertEqual(exact(c2, 10)[1], 0)
                    self.assertEqual(c2.recv(1), b'')
            finally:
                gw.shutdown()
                for p in peers:
                    p.close()

    def test_dns_failure_and_udp_fail_closed(self):
        for request in [b'\x05\x03\x00\x01'+b'\x01'*4+b'\x00\x35',b'\x05\x01\x00\x03\x01a\x01\xbb',b'\x05\x01\x00\x04'+b'\0'*18]:
            with patch('ipv4_gateway._async_socks_connect') as dial,Gateway(0,1,lambda h:(_ for _ in ()).throw(OSError())) as gw:
                threading.Thread(target=gw.serve_forever,daemon=True).start()
                with socket.create_connection(gw.server_address) as c:
                    c.sendall(b'\x05\x01\x00');exact(c,2);c.sendall(request);self.assertNotEqual(exact(c,10)[1],0)
                gw.shutdown();dial.assert_not_called()

class ResolverCacheTests(unittest.TestCase):
    def test_ttl_cache_and_no_stale_fallback(self):
        from ipv4_gateway import Resolver
        resolver = Resolver(1)
        payload = {'Status': 0, 'Answer': [{'type': 5, 'TTL': 1}, {'type': 1, 'TTL': 300, 'data': '1.1.1.1'}]}
        with patch.object(resolver, '_doh_request', return_value=payload) as doh, patch('ipv4_gateway.cache_clock', return_value=100):
            self.assertEqual(resolver('example.com'), '1.1.1.1')
            self.assertEqual(resolver('example.com'), '1.1.1.1')
            self.assertEqual(doh.call_count, 1)
        with patch('ipv4_gateway.cache_clock', return_value=102), patch.object(resolver, '_doh_request', side_effect=OSError('DNS unavailable')):
            with self.assertRaises(OSError):
                resolver('example.com')

    def test_failed_early_refresh_preserves_only_unexpired_answer(self):
        from ipv4_gateway import Resolver
        r = Resolver(1)
        r.cache['example.com'] = (150, '1.1.1.1')
        with patch('ipv4_gateway.cache_clock', return_value=100), patch.object(r, '_doh_request', side_effect=OSError('temporary DNS error')):
            with self.assertRaises(OSError):
                r('example.com', refresh=True)
            self.assertEqual(r('example.com'), '1.1.1.1')
        with patch('ipv4_gateway.cache_clock', return_value=151), patch.object(r, '_doh_request', side_effect=OSError('still down')):
            with self.assertRaises(OSError):
                r('example.com')

    def test_zero_ttl_not_cached(self):
        from ipv4_gateway import Resolver
        resolver = Resolver(1)
        payload = {'Status': 0, 'Answer': [{'type': 1, 'TTL': 0, 'data': '1.1.1.1'}]}
        with patch.object(resolver, '_doh_request', return_value=payload) as doh:
            resolver('example.com')
            resolver('example.com')
            self.assertEqual(doh.call_count, 2)

class GuardTests(unittest.TestCase):
    def test_only_protected_app_connections_closed(self):
        ident='12345678-1234-1234-1234-123456789012';m={'apps':[{'path':'/Applications/Business.app','name':'Business'}]}
        replies=[{'connections':[{'id':ident,'metadata':{'processPath':'/Applications/Business.app/Contents/MacOS/Business'}},{'id':'other','metadata':{'processPath':'/Applications/Other.app/a'}}]}, {}, {'connections':[]}]
        with patch('guardlib.api',side_effect=replies) as api:
            self.assertEqual(g.close_protected_connections(m),[ident]);self.assertEqual(api.call_args_list[1].args,(m,'/connections/'+ident,'DELETE'))
    def test_arbitrary_controller_delete_rejected(self):
        with self.assertRaises(ValueError):g.api({},'/configs','DELETE')
    def test_unknown_pf_topology_rejected(self):
        self.assertTrue(g.topology('scrub-anchor "com.apple/*" all\nanchor "com.apple/*" all\n'))
        self.assertFalse(g.topology('pass all\nanchor "com.apple/*" all'))
    def test_fence_rejects_injection(self):
        m={'frontIP':'1.1.1.1','frontPort':443,'interface':'en0','tun':'utun1024'}
        r=g.fence_rules(m);self.assertIn('user 0',r);self.assertIn('GUARD_UID0_OUT',r);self.assertIn('GUARD_TUN',r);self.assertIn('GUARD_BLOCK',r);self.assertNotIn('inet6',r)
        m['interface']='en0\npass all'
        with self.assertRaises(ValueError):g.fence_rules(m)
    def test_control_rejects_arbitrary_action(self):
        guard=make_resident(self)
        with self.assertRaises(ValueError):guard.action('exec /bin/sh')
    def test_failed_pause_keeps_pf(self):
        with TemporaryDirectory() as d,patch('guard_service.BASE',Path(d)),patch('guard_service.transition'),patch('guard_service.write_lease'),patch('guard_service.api',side_effect=RuntimeError('restore failed')):
            p=Path(d);(p/'armed').touch();(p/'orig').write_text('{}')
            guard=make_resident(self);guard.state={'phase':'GUARDED'};guard.emit=unittest.mock.Mock();guard.m={'originalConfig':str(p/'orig')};guard.fw=unittest.mock.Mock();guard.overlay=True
            with self.assertRaises(RuntimeError):guard.pause()
            self.assertTrue((p/'armed').exists());guard.fw.release.assert_called_once()
            self.assertEqual(guard.fw.load.call_args.args[0],g.BLOCK)
            self.assertEqual(guard.state['phase'],'ERROR');self.assertFalse(guard.state['networkReleased'])
    def test_pause_succeeds_when_main_core_is_completely_stopped(self):
        with TemporaryDirectory() as d,patch('guard_service.BASE',Path(d)),patch('guard_service.transition'),patch('guard_service.write_lease'),patch('guard_service.api',side_effect=FileNotFoundError('sock missing')),patch('guard_service.processes',return_value={1:'/sbin/launchd'}),patch('guard_service.cmd'):
            p=Path(d);(p/'armed').touch();(p/'orig').write_text('{}')
            guard=make_resident(self);guard.state={'phase':'WAITING_FOR_CORE'};guard.emit=unittest.mock.Mock();guard.m={'originalConfig':str(p/'orig')};guard.fw=unittest.mock.Mock();guard.overlay=True;guard.verify_ordinary_connectivity=unittest.mock.Mock()
            import guard_service as gs
            gs.Guard.pause(guard)
            self.assertFalse(guard.overlay);self.assertEqual(guard.state['phase'],'PAUSED')
            guard.fw.release.assert_called_once()
            guard.emit.assert_any_call('ORIGINAL_CONFIGURATION_SKIPPED_CORE_STOPPED')
    def test_pause_still_reblocks_when_main_core_is_alive_and_socket_refuses(self):
        with TemporaryDirectory() as d,patch('guard_service.BASE',Path(d)),patch('guard_service.transition'),patch('guard_service.write_lease'),patch('guard_service.api',side_effect=ConnectionRefusedError('refused')),patch('guard_service.processes',return_value={99:'/Library/Application Support/clash-verge-service/cores/verge-mihomo'}):
            p=Path(d);(p/'armed').touch();(p/'orig').write_text('{}')
            guard=make_resident(self);guard.state={'phase':'BLOCKED'};guard.emit=unittest.mock.Mock();guard.m={'originalConfig':str(p/'orig')};guard.fw=unittest.mock.Mock();guard.overlay=True
            import guard_service as gs
            with self.assertRaises(ConnectionRefusedError):gs.Guard.pause(guard)
            self.assertEqual(guard.state['phase'],'ERROR');self.assertTrue((p/'armed').exists())
            self.assertEqual(guard.fw.load.call_args.args[0],g.BLOCK)
    def test_pf_release_never_global_disable(self):
        with TemporaryDirectory() as d,patch('guardlib.BASE',Path(d)):
            fw=g.Firewall();fw.state=Path(d)/'state';fw.state.write_text('{"token":"123"}')
            calls=[]
            def command(args,*a,**k):calls.append(args);return type('Result',(),{'stdout':''})()
            with patch('guardlib.cmd',side_effect=command):fw.release()
            self.assertIn([g.PF,'-X','123'],calls);self.assertFalse(any('-d' in x for x in calls));self.assertFalse(fw.state.exists())
    def test_system_dns_no_third_party_vpn_allows_clash_and_scoped_resolvers(self):
        normal_dns = (
            'DNS configuration\n\n'
            'resolver #1\n'
            '  nameserver[0] : 198.18.0.2\n'
            '  flags    : Request A records\n'
            '  reach    : 0x00000002 (Reachable)\n\n'
            'resolver #2\n'
            '  domain   : tail83a568.ts.net\n'
            '  nameserver[0] : 100.100.100.100\n'
            '  flags    : Request A records\n'
        )
        def fake_cmd(args, **kwargs):
            if args[:2] == ['/usr/sbin/scutil', '--dns']:
                return type('R', (), {'stdout': normal_dns})()
            return type('R', (), {'stdout': '   route to: 198.18.0.2\n  interface: utun1024\n'})()
        with patch('guardlib.cmd', side_effect=fake_cmd):
            g.system_dns_no_third_party_vpn('utun1024')

    def test_system_dns_no_third_party_vpn_catches_tailscale_magicdns_hijack(self):
        hijacked_dns = (
            'DNS configuration\n\n'
            'resolver #1\n'
            '  search domain[0] : tail83a568.ts.net\n'
            '  nameserver[0] : 100.100.100.100\n'
            '  flags    : Request A records\n'
            '  reach    : 0x00000002 (Reachable)\n'
        )
        with patch('guardlib.cmd', return_value=type('R', (), {'stdout': hijacked_dns})()):
            with self.assertRaisesRegex(ValueError, 'Tailscale.*100\\.100\\.100\\.100'):
                g.system_dns_no_third_party_vpn('utun1024')

    def test_system_dns_no_third_party_vpn_catches_other_vpn_utun_dns(self):
        vpn_dns = (
            'DNS configuration\n\n'
            'resolver #1\n'
            '  nameserver[0] : 10.64.0.1\n'
            '  if_index : 22 (utun6)\n'
            '  flags    : Request A records\n'
        )
        with patch('guardlib.cmd', return_value=type('R', (), {'stdout': vpn_dns})()):
            with self.assertRaisesRegex(ValueError, '第三方 VPN 网卡（utun6 / 10\\.64\\.0\\.1）'):
                g.system_dns_no_third_party_vpn('utun1024')

        # Any IP range (RFC1918 10.x, CGNAT 100.64.x, 198.19.x, or IPv6 ULA) routed to another utun is caught.
        for ns, rif in (('10.64.0.1', 'utun7'), ('100.64.0.2', 'utun8'), ('198.19.0.2', 'utun9'), ('fd7a:115c:a1e0::53', 'utun6')):
            with self.subTest(ns=ns, rif=rif):
                dns_out = f'DNS configuration\n\nresolver #1\n  nameserver[0] : {ns}\n  flags    : Request A records\n'
                def fake_cmd(args, _dns=dns_out, _ns=ns, _rif=rif, **kwargs):
                    if args[:2] == ['/usr/sbin/scutil', '--dns']:
                        return type('R', (), {'stdout': _dns})()
                    expected = ['/sbin/route', '-n', 'get', '-inet6', _ns] if ':' in _ns else ['/sbin/route', '-n', 'get', _ns]
                    self.assertEqual(args, expected)
                    return type('R', (), {'stdout': f'   route to: {_ns}\n  interface: {_rif}\n'})()
                with patch('guardlib.cmd', side_effect=fake_cmd):
                    with self.assertRaisesRegex(ValueError, f'第三方 VPN 网卡 {rif}'):
                        g.system_dns_no_third_party_vpn('utun1024')
if __name__=='__main__':unittest.main()
