#!/usr/bin/env python3
"""
抓取本机 exporter 的认证和 TLS：basic auth、bearer token、从文件读密码/token、
https 的 CA、mTLS 客户端证书、跳过证书校验、TLS 版本。证书在 tests/certs，由 gen.sh 生成。
"""

import asyncio
import base64
import http.server
import logging
import os
import ssl
import tempfile
import threading
import unittest
import uuid

from test_prom_textfile import SAMPLE_METRICS, pt

CERTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'certs')
CA = os.path.join(CERTS, 'ca.pem')
OTHER_CA = os.path.join(CERTS, 'other-ca.pem')
CLIENT = os.path.join(CERTS, 'client.pem')
CLIENT_KEY = os.path.join(CERTS, 'client-key.pem')


def basic(user, password):
    return 'Basic ' + base64.b64encode('{}:{}'.format(user, password).encode()).decode()


class _AuthHandler(http.server.BaseHTTPRequestHandler):
    """auth 不为 None 时要求 Authorization 头等于 auth，否则 401；/redirect 重定向到 /metrics"""
    auth = None
    seen = []
    tls_versions = []

    def do_GET(self):
        _AuthHandler.seen.append((self.path, self.headers.get('Authorization')))
        if hasattr(self.connection, 'version'):
            _AuthHandler.tls_versions.append(self.connection.version())
        if self.path == '/redirect':
            self.send_response(302)
            self.send_header('Location', '/metrics')
            self.end_headers()
            return
        if _AuthHandler.auth is not None and self.headers.get('Authorization') != _AuthHandler.auth:
            self.send_response(401)
            self.send_header('WWW-Authenticate', 'Basic realm="test"')
            self.end_headers()
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(SAMPLE_METRICS.encode())

    def log_message(self, *args):
        pass


def start_server(tls=False, client_cert=False, min_version=None, max_version=None):
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), _AuthHandler)
    scheme = 'http'
    if tls:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(os.path.join(CERTS, 'server.pem'), os.path.join(CERTS, 'server-key.pem'))
        if max_version:
            context.maximum_version = max_version
        if min_version:
            context.minimum_version = min_version
        if client_cert:
            context.verify_mode = ssl.CERT_REQUIRED
            context.load_verify_locations(CA)
        server.socket = context.wrap_socket(server.socket, server_side=True)
        scheme = 'https'
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, '{}://127.0.0.1:{}'.format(scheme, server.server_address[1])


class ServersMixin:

    @classmethod
    def setUpClass(cls):
        cls.http, cls.http_url = start_server()
        cls.https, cls.https_url = start_server(tls=True)
        cls.mtls, cls.mtls_url = start_server(tls=True, client_cert=True)

    @classmethod
    def tearDownClass(cls):
        for s in (cls.http, cls.https, cls.mtls):
            s.shutdown()
            s.server_close()

    def setUp(self):
        logging.disable(logging.CRITICAL)
        _AuthHandler.auth = None
        _AuthHandler.seen = []
        _AuthHandler.tls_versions = []
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.tmp.cleanup()
        logging.disable(logging.NOTSET)

    def secret_file(self, content):
        path = os.path.join(self.tmp.name, uuid.uuid4().hex)
        with open(path, 'w') as f:
            f.write(content)
        return path

    def fetch(self, url, **conf):
        """按配置算出 Authorization 和 SSLContext 再抓取，返回状态码"""
        auth = pt.auth_header(conf, 'url_')
        context = pt.ssl_context(conf, 'url_')
        return asyncio.run(pt.get_url(url, auth, context))[1]


class TestSecrets(ServersMixin, unittest.TestCase):

    def test_read_secret_inline_wins_over_file(self):
        conf = {'url_password': 'inline', 'url_password_file': self.secret_file('file')}
        self.assertEqual(pt.read_secret(conf, 'url_password'), 'inline')

    def test_read_secret_file_strips_newline(self):
        conf = {'url_password_file': self.secret_file('p w\n')}
        self.assertEqual(pt.read_secret(conf, 'url_password'), 'p w')

    def test_read_secret_missing_file_raises(self):
        with self.assertRaises(OSError):
            pt.read_secret({'url_password_file': os.path.join(self.tmp.name, 'nope')}, 'url_password')

    def test_auth_header(self):
        self.assertIsNone(pt.auth_header({}, 'url_'))
        self.assertEqual(pt.auth_header({'url_username': 'u', 'url_password': 'p:w'}, 'url_'), basic('u', 'p:w'))
        self.assertEqual(pt.auth_header({'url_username': 'u'}, 'url_'), basic('u', ''))
        self.assertEqual(pt.auth_header({'url_username': 'u', 'url_bearer_token': 't'}, 'url_'), 'Bearer t')
        self.assertEqual(pt.auth_header({'url_bearer_token_file': self.secret_file('t\n')}, 'url_'), 'Bearer t')
        # 前缀分开：remote write 的配置不用于抓取
        self.assertIsNone(pt.auth_header({'prometheus_bearer_token': 't'}, 'url_'))

    def test_ssl_context_options(self):
        self.assertIsNone(pt.ssl_context({}, 'url_'))
        self.assertIsNone(pt.ssl_context({'url_insecure_skip_verify': 'false'}, 'url_'))
        self.assertEqual(pt.ssl_context({'url_insecure_skip_verify': 'True'}, 'url_').verify_mode, ssl.CERT_NONE)
        with self.assertRaises(ValueError):
            pt.ssl_context({'url_insecure_skip_verify': 'maybe'}, 'url_')
        with self.assertRaises(ValueError):
            pt.ssl_context({'url_key_file': CLIENT_KEY}, 'url_')
        with self.assertRaises(OSError):
            pt.ssl_context({'url_ca_file': os.path.join(self.tmp.name, 'nope')}, 'url_')


class TestScrapeAuth(ServersMixin, unittest.TestCase):

    def test_basic(self):
        _AuthHandler.auth = basic('u', 'p:w')
        self.assertEqual(self.fetch(self.http_url, url_username='u', url_password='p:w'), 200)
        self.assertEqual(self.fetch(self.http_url, url_username='u', url_password='wrong'), 401)
        self.assertEqual(self.fetch(self.http_url), 401)

    def test_basic_password_file(self):
        _AuthHandler.auth = basic('u', 'p')
        self.assertEqual(self.fetch(self.http_url, url_username='u', url_password_file=self.secret_file('p\n')), 200)

    def test_bearer(self):
        _AuthHandler.auth = 'Bearer tok'
        self.assertEqual(self.fetch(self.http_url, url_bearer_token='tok'), 200)
        self.assertEqual(self.fetch(self.http_url, url_bearer_token='wrong'), 401)
        self.assertEqual(self.fetch(self.http_url, url_bearer_token_file=self.secret_file('tok')), 200)

    def test_no_auth_sends_no_header(self):
        self.assertEqual(self.fetch(self.http_url), 200)
        self.assertEqual(_AuthHandler.seen, [('/', None)])

    def test_auth_not_sent_after_redirect(self):
        self.fetch(self.http_url + '/redirect', url_bearer_token='tok')
        self.assertEqual(_AuthHandler.seen, [('/redirect', 'Bearer tok'), ('/metrics', None)])


class TestScrapeTls(ServersMixin, unittest.TestCase):

    def test_ca_file(self):
        self.assertEqual(self.fetch(self.https_url, url_ca_file=CA), 200)

    def test_unknown_ca_fails(self):
        self.assertEqual(self.fetch(self.https_url), 500)
        self.assertEqual(self.fetch(self.https_url, url_ca_file=OTHER_CA), 500)

    def test_insecure_skip_verify(self):
        self.assertEqual(self.fetch(self.https_url, url_insecure_skip_verify='true'), 200)

    def test_mtls(self):
        self.assertEqual(self.fetch(self.mtls_url, url_ca_file=CA), 500)
        self.assertEqual(self.fetch(self.mtls_url, url_ca_file=CA, url_cert_file=CLIENT, url_key_file=CLIENT_KEY), 200)

    def test_mtls_with_basic(self):
        _AuthHandler.auth = basic('u', 'p')
        conf = dict(url_ca_file=CA, url_cert_file=CLIENT, url_key_file=CLIENT_KEY, url_username='u')
        self.assertEqual(self.fetch(self.mtls_url, url_password='p', **conf), 200)
        self.assertEqual(self.fetch(self.mtls_url, url_password='wrong', **conf), 401)


@unittest.skipUnless(ssl.HAS_TLSv1_2 and ssl.HAS_TLSv1_3, 'openssl without TLS 1.2 / 1.3')
class TestTlsVersions(ServersMixin, unittest.TestCase):
    """服务端只开 TLS 1.2 或只开 TLS 1.3，客户端按 url_tls_min_version / url_tls_max_version 连接"""

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.tls12, cls.tls12_url = start_server(tls=True, min_version=ssl.TLSVersion.TLSv1_2,
                                                max_version=ssl.TLSVersion.TLSv1_2)
        cls.tls13, cls.tls13_url = start_server(tls=True, min_version=ssl.TLSVersion.TLSv1_3)

    @classmethod
    def tearDownClass(cls):
        for s in (cls.tls12, cls.tls13):
            s.shutdown()
            s.server_close()
        super().tearDownClass()

    def test_default_connects_to_tls12_and_tls13(self):
        self.assertEqual(self.fetch(self.tls12_url, url_ca_file=CA), 200)
        self.assertEqual(self.fetch(self.tls13_url, url_ca_file=CA), 200)
        self.assertEqual(_AuthHandler.tls_versions, ['TLSv1.2', 'TLSv1.3'])

    def test_each_version(self):
        for version, url, name in (('TLS12', self.tls12_url, 'TLSv1.2'), ('TLS13', self.tls13_url, 'TLSv1.3')):
            with self.subTest(version=version):
                _AuthHandler.tls_versions = []
                self.assertEqual(self.fetch(url, url_ca_file=CA, url_tls_min_version=version,
                                            url_tls_max_version=version), 200)
                self.assertEqual(_AuthHandler.tls_versions, [name])

    def test_min_version_refuses_older_server(self):
        self.assertEqual(self.fetch(self.tls12_url, url_ca_file=CA, url_tls_min_version='TLS13'), 500)
        self.assertEqual(_AuthHandler.tls_versions, [])

    def test_max_version_refuses_newer_server(self):
        self.assertEqual(self.fetch(self.tls13_url, url_ca_file=CA, url_tls_max_version='tls12'), 500)

    def test_min_version_alone_creates_context(self):
        context = pt.ssl_context({'url_tls_min_version': 'TLS13'}, 'url_')
        self.assertEqual(context.minimum_version, ssl.TLSVersion.TLSv1_3)
        self.assertEqual(context.verify_mode, ssl.CERT_REQUIRED)

    def test_invalid_versions(self):
        for conf in ({'url_tls_min_version': 'SSL3'}, {'url_tls_max_version': '1.2'},
                     {'url_tls_min_version': 'TLS13', 'url_tls_max_version': 'TLS12'}):
            with self.subTest(conf=conf), self.assertRaises(ValueError):
                pt.ssl_context(conf, 'url_')


class TestScrapeAuthEndToEnd(ServersMixin, unittest.TestCase):
    """cron 模式完整跑一次 main()，job 的 url_* 配置和 [DEFAULT] 里的 url_* 配置"""

    def run_jobs(self, ini):
        conf_dir = os.path.join(self.tmp.name, 'conf')
        self.out_dir = os.path.join(self.tmp.name, 'out')
        os.mkdir(conf_dir)
        os.mkdir(self.out_dir)
        with open(os.path.join(conf_dir, 'a.ini'), 'w') as f:
            f.write(ini)
        asyncio.run(pt.main(os.path.join(conf_dir, '*.ini'), self.out_dir, False,
                            os.path.join(self.tmp.name, 'buffer'), os.path.join(self.tmp.name, 'state')))

    def job_up(self, job):
        with open(os.path.join(self.out_dir, 'a_{}.prom'.format(job))) as f:
            text = f.read()
        return [line.split()[-1] for line in text.splitlines() if line.startswith('prom_textfile_job_up{')]

    def test_jobs(self):
        _AuthHandler.auth = basic('u', 'p')
        self.run_jobs(
            '[DEFAULT]\nurl_ca_file : {ca}\nurl_cert_file : {cert}\nurl_key_file : {key}\nurl_username : u\n'
            '[ok]\nname : ok\nurl : {url}/metrics\ninterval : 30\nurl_password_file : {pw}\n'
            '[bad_password]\nname : bad\nurl : {url}/metrics\ninterval : 30\nurl_password : wrong\n'
            '[missing_file]\nname : missing\nurl : {url}/metrics\ninterval : 30\nurl_password_file : {tmp}/nope\n'
            '[bad_option]\nname : bad_option\nurl : {url}/metrics\ninterval : 30\nurl_password : p\n'
            'url_insecure_skip_verify : maybe\n'
            .format(ca=CA, cert=CLIENT, key=CLIENT_KEY, url=self.mtls_url, pw=self.secret_file('p\n'), tmp=self.tmp.name))
        self.assertEqual(self.job_up('ok'), ['1'])
        self.assertEqual(self.job_up('bad_password'), ['0'])
        self.assertEqual(self.job_up('missing_file'), ['0'])
        self.assertEqual(self.job_up('bad_option'), ['0'])
        with open(os.path.join(self.out_dir, 'a_ok.prom')) as f:
            self.assertIn('\nm{', f.read())

    def test_secrets_not_logged(self):
        logging.disable(logging.NOTSET)
        with self.assertLogs(level='DEBUG') as logs:
            self.run_jobs('[job]\nname : job\nurl : {}/metrics\ninterval : 30\n'
                          'url_username : u\nurl_password : s3cret-pw\nurl_bearer_token : s3cret-tok\n'
                          'prometheus_password : s3cret-rw\n'.format(self.http_url))
        text = '\n'.join(logs.output)
        self.assertIn('<secret>', text)
        self.assertNotIn('s3cret', text)


if __name__ == '__main__':
    unittest.main()
