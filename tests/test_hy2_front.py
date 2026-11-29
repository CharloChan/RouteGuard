import copy,unittest
import test_configuration as fixtures
from guardlib import fence_rules,BLOCK
import configuration as c
class Hy2Tests(unittest.TestCase):
 def node(self):return {'name':'HY2','type':'hysteria2','server':'front.example','port':443,'password':'secret','obfs':'salamander','obfs-password':'obfs-secret','sni':'front.example','skip-cert-verify':False,'alpn':['h3']}
 def test_front_only_and_certificate_verification_kept(self):
  n=self.node();self.assertEqual(c.supported(n),'');self.assertIn('前置',c.supported(n,'landing'))
  n['skip-cert-verify']=True;self.assertIn('证书',c.supported(n))
 def test_no_port_hopping_realm_or_unknown_settings(self):
  for key,value in [('ports','443-8443'),('realm-opts',{'enable':True}),('handshake-timeout',100),('obfs','gecko')]:
   n=self.node();n[key]=value;self.assertTrue(c.supported(n))
 def test_obfuscation_and_tls_identity_survive_numeric_endpoint(self):
  n=self.node();out=c.clean_node(n,'GUARD_FRONT','1.1.1.1')
  for key in ('password','obfs','obfs-password','sni','alpn'):self.assertEqual(out[key],n[key])
  self.assertFalse(out['skip-cert-verify']);self.assertFalse(out['udp']);self.assertEqual(out['server'],'1.1.1.1')
  del n['sni'];self.assertEqual(c.clean_node(n,'GUARD_FRONT','1.1.1.1')['sni'],'front.example')
 def test_udp_front_does_not_enable_business_udp(self):
  f=fixtures.ConfigurationTests();front=f.node('Front');front['private']=self.node()
  b=c.build_bundle(f.manifest(),f.source(),front,f.node('Exit'),[{'path':'/Applications/A.app','name':'A'}],'1.1.1.1','8.8.8.8',{'tun':{'enable':True,'device':'utun9'}},'en0')
  self.assertEqual(b['manifest']['frontTransport'],'udp');self.assertIn('(NETWORK,UDP)),REJECT',b['overlay']['rules'][0]);self.assertEqual(b['sidecar']['proxies'][1]['dialer-proxy'],'GUARD_FRONT')
  self.assertNotIn('secret',str(b['manifest']))
  b['manifest']['frontTransport']='tcp';rules=fence_rules(b['manifest']);self.assertIn('user 0',rules);self.assertIn('GUARD_TUN',rules)
 def test_uid_fence_and_block_rules(self):
  m={'frontIP':'1.1.1.1','frontPort':443,'interface':'en0','tun':'utun9','frontTransport':'udp'};r=fence_rules(m)
  self.assertIn('user 0',r);self.assertIn('GUARD_UID0_OUT',r);self.assertIn('GUARD_TUN',r);self.assertIn('GUARD_BLOCK',r)
  self.assertNotIn('inet6',r);self.assertNotIn('GUARD_TUN',BLOCK);self.assertIn('GUARD_UID0_OUT',BLOCK);self.assertIn('GUARD_BLOCK',BLOCK)
  m['frontTransport']='udp proto tcp'
  with self.assertRaises(ValueError):fence_rules(m)
 def test_hy2_as_landing_refused(self):
  with self.assertRaises(ValueError):c.clean_node(self.node(),'GUARD_EXIT','8.8.8.8',role='landing')
if __name__=='__main__':unittest.main()
