import unittest
from run_app_child_test_core import validate_config

class IsolatedRootCoreScopeTests(unittest.TestCase):
    def fixture(self):
        return {'tun': {'enable': False}, 'proxies': [{'name': 'GoConnect', 'type': 'socks5', 'server': '127.0.0.1', 'port': 23456}],
                'dns': {'listen': '127.0.0.1:23457', 'nameserver': ['tcp://127.0.0.1:23458']},
                'external-controller': '127.0.0.1:23459', 'secret': 'fixture', 'rules': ['MATCH,GoConnect']}
    def test_loopback_only_and_no_mutation_api(self):
        cfg = self.fixture(); safe = validate_config(cfg)
        self.assertNotIn('external-controller', safe)
        self.assertNotIn('secret', safe)
        self.assertFalse(safe['tun']['enable'])
        self.assertEqual(safe['bind-address'], '127.0.0.1')
        self.assertIn('external-controller', cfg)
    def test_tun_and_real_egress_rejected(self):
        for field in ['tun', 'proxy', 'dns', 'transparent']:
            cfg = self.fixture()
            if field == 'tun': cfg['tun']['enable'] = True
            if field == 'proxy': cfg['proxies'][0]['server'] = '192.0.2.1'
            if field == 'dns': cfg['dns']['nameserver'] = ['https://example.com/dns-query']
            if field == 'transparent': cfg['redir-port'] = 23460
            with self.subTest(field=field), self.assertRaises(ValueError): validate_config(cfg)

    def test_no_system_network_controls(self):
        for field, value in [('auto-route', True), ('auto-detect-interface', True),
                             ('dns-hijack', ['any:53'])]:
            cfg = self.fixture()
            cfg['tun'][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate_config(cfg)
        for field in ('tproxy-port', 'interface-name', 'routing-mark'):
            cfg = self.fixture()
            cfg[field] = 23460
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate_config(cfg)

    def test_loopback_port_and_upstream_required(self):
        for value in ('127.0.0.1', '127.0.0.1:53', '127.0.0.1:65536',
                      'https://127.0.0.1:23458/query', 'udp://127.0.0.1:23458#other'):
            for key in ('nameserver', 'default-nameserver', 'fallback'):
                cfg = self.fixture()
                cfg['dns'][key] = [value]
                with self.subTest(value=value, key=key), self.assertRaises(ValueError):
                    validate_config(cfg)
        cfg = self.fixture()
        cfg['dns'].pop('nameserver')
        with self.assertRaises(ValueError):
            validate_config(cfg)

    def test_strips_control_and_normalizes_test_listeners(self):
        cfg = self.fixture()
        cfg.update({'allow-lan': True, 'bind-address': '*', 'listeners': [{}],
                    'external-controller-unix': '/tmp/ignored', 'proxy-providers': {'extra': {}}})
        cfg['tun']['device'] = 'utun99'
        safe = validate_config(cfg)
        for key in ('listeners', 'external-controller-unix', 'proxy-providers'):
            self.assertNotIn(key, safe)
        self.assertFalse(safe['allow-lan'])
        self.assertEqual(safe['bind-address'], '127.0.0.1')
        self.assertEqual(safe['tun'], {'enable': False})
        self.assertEqual(safe['dns']['default-nameserver'], ['tcp://127.0.0.1:23458'])

if __name__ == '__main__': unittest.main()
