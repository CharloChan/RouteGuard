import json,os,socket,tempfile,threading,unittest
from pathlib import Path
from unittest.mock import Mock,patch
from guard_service import Guard
from resident import Resident
from lifecycle import Cooldown
from support import make_resident

class BootRestoreDependencies(unittest.TestCase):
    def test_missing_and_not_listening_socket_are_dependencies_not_restores(self):
        with tempfile.TemporaryDirectory() as folder:
            path=Path(folder)/'core.sock';g=make_resident(self);g.overlay=True;g.m={'controller':str(path),'uid':os.getuid()}
            self.assertFalse(g.restoration_ready())
            with socket.socket(socket.AF_UNIX) as sock:
                sock.bind(str(path));self.assertFalse(g.restoration_ready())
    def test_real_local_http_readiness_and_bad_reply(self):
        for body in ({'version':'test-core'},{'version':''}):
            with self.subTest(body=body),tempfile.TemporaryDirectory() as folder:
                path=Path(folder)/'core.sock'
                with socket.socket(socket.AF_UNIX) as server:
                    server.bind(str(path));server.listen(1)
                    def serve():
                        conn,_=server.accept()
                        with conn:
                            self.assertIn(b'GET /version ',conn.recv(8192))
                            raw=json.dumps(body).encode();conn.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: '+str(len(raw)).encode()+b'\r\nConnection: close\r\n\r\n'+raw)
                    thread=threading.Thread(target=serve);thread.start()
                    g=make_resident(self);g.overlay=True;g.m={'controller':str(path),'uid':os.getuid()}
                    if body['version']:self.assertTrue(g.restoration_ready())
                    else:
                        with self.assertRaisesRegex(RuntimeError,'就绪响应'):g.restoration_ready()
                    thread.join(3);self.assertFalse(thread.is_alive())
    def resident(self):
        g=make_resident(self);g.state={'phase':'COOLDOWN'};g.m={};g.cooldown=Cooldown(90)
        g.gatecheck=Mock();g.emit=Mock();g.fw=Mock();g.release_and_restore=Mock();g.verify_ordinary_connectivity=Mock();g.recovery_network_ready=Mock(return_value=True)
        return g
    def test_dependency_wait_never_releases_or_resets_original_deadline(self):
        g=self.resident();g.restoration_ready=Mock(side_effect=[False,False,True])
        with patch('resident.protected_processes',return_value={}),patch('resident.continuous',return_value=100),patch('resident.write_lease'):
            g.restore_ordinary();g.restore_ordinary()
            self.assertEqual(g.state['phase'],'WAITING_FOR_CORE');self.assertEqual(g.cooldown.deadline,90)
            g.release_and_restore.assert_not_called();g.verify_ordinary_connectivity.assert_not_called()
            self.assertEqual([c.args[0] for c in g.emit.call_args_list],['RECOVERY_WAITING_FOR_CORE'])
            g.restore_ordinary();g.release_and_restore.assert_called_once();g.verify_ordinary_connectivity.assert_called_once()
            self.assertEqual(g.state['phase'],'ORDINARY_LOCKED')
    def test_malformed_dependency_is_terminal_not_a_new_cooldown(self):
        g=self.resident();g.restoration_ready=Mock(side_effect=RuntimeError('invalid peer'));g.trip=Mock()
        with patch('resident.protected_processes',return_value={}),patch('resident.continuous',return_value=100):
            with self.assertRaises(RuntimeError) as error:g.restore_ordinary()
        g.tick_failure(error.exception)
        self.assertEqual(g.state['phase'],'ERROR');g.trip.assert_not_called();g.release_and_restore.assert_not_called()
    def test_restore_failure_cannot_enter_another_automatic_cycle(self):
        g=make_resident(self);g.state={'phase':'ERROR','recoveryFailure':{'reason':'first restore failed'}};g.trip=Mock();g.emit=Mock()
        g.tick_failure(RuntimeError('first restore failed'))
        g.trip.assert_not_called();g.emit.assert_called_once_with('RECOVERY_STOPPED_NO_RETRY')
        self.assertEqual(g.state['phase'],'ERROR')
    def test_ordinary_fault_still_trips_once(self):
        g=make_resident(self);g.state={'phase':'GUARDED'};g.trip=Mock();error=RuntimeError('core failed')
        g.tick_failure(error);g.trip.assert_called_once_with(error)

if __name__=='__main__':unittest.main()
