#!/usr/bin/env python3
"""End-to-end tests: real driver binary against a fake MFC-7360N. No hardware needed."""
import http.client, os, re, socket, struct, subprocess, sys, tempfile, threading, time, unittest

BIN = os.path.join(os.path.dirname(__file__), '..', 'build', 'brother-scanner')
def jpeg(w, h, dnl=None): return b'\xff\xd8\xff\xe0\0\x04ab\xff\xc0\0\x11\x08' + struct.pack('>HH', h, w) + bytes(range(256)) * 600 + (b'\xff\xdc\0\x04' + struct.pack('>H', dnl) if dnl else b'') + b'\xff\xd9'
JPEG = jpeg(826, 1145)

def record(kind, data): return bytes([kind]) + b'\x07\0' + b'\x01\0\x84\0\0\0\0' + struct.pack('<H', len(data)) + data
PAGE_END = b'\x82\x03\0\x01\0\x84'

class FakeScanner:
    def __init__(self, feeder=0xC2, pages=1, fail=None, between=b'', slow=0, busy=0, hang=False):
        self.feeder, self.pages, self.fail, self.between, self.slow, self.busy = feeder, pages, fail, between, slow, busy
        self.hang = hang
        self.replay = []   # captured color pages to send instead of synthetic ones
        self.commands, self.cancelled = [], threading.Event()
        self.s = socket.create_server(('127.0.0.1', 0)); self.port = self.s.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()
    def serve(self):
        while True:
            try: c, _ = self.s.accept()
            except OSError: return
            threading.Thread(target=self.client, args=(c,), daemon=True).start()
    def client(self, c):
        try:
            if self.hang: time.sleep(30)
            if self.busy: self.busy -= 1; c.sendall(b'-NG 401\r\n'); c.close(); return
            c.sendall(b'+OK 200\r\n'); buf = b''; left = self.pages; adf = self.feeder == 0x80   # loaded paper always wins, as on the real device
            while True:
                d = c.recv(4096)
                if not d: return
                buf += d
                if buf.startswith(b'\x1bR'): self.cancelled.set(); return
                while b'\x80' in buf:
                    cmd, buf = buf.split(b'\x80', 1); cmd = cmd.decode(); self.commands.append(cmd)
                    if cmd.startswith('\x1bD\nADF'): c.sendall(bytes([self.feeder]))
                    elif cmd.startswith('\x1bD\nFB'): c.sendall(b'\x80')
                    elif cmd.startswith('\x1bI'):
                        r = int(re.search(r'R=(\d+)', cmd)[1])
                        t = f'{r},{r},{1 if adf else 2},209,{r*2480//300},{0 if adf else 291},{0 if adf else r*3437//300},\0'.encode(); c.sendall(b'\0' + struct.pack('<H', len(t)) + t)
                    elif cmd.startswith('\x1bX'):
                        while left:
                            left -= 1; self.page(c, cmd, adf)
                            if self.fail: c.sendall(self.fail) ; c.close(); return
                            if left and self.between: c.sendall(self.between); break
                        else: c.sendall(b'\x80')
        except OSError: self.cancelled.set()
    def page(self, c, cmd, adf):
        x0, y0, x1, y1 = map(int, re.search(r'A=([\d,]+)', cmd)[1].split(','))
        if 'M=GRAY256' in cmd:   # horizontal ramp; one row short, as the real device does
            good = (x1 - x0) // 16 * 16   # the device leaves junk past a multiple of 16
            line = bytes(min(255, x * 255 // 825) for x in range(good)) + b'\xaa' * (x1 - x0 - good)
            c.sendall((record(0x40, line)) * (1073 if adf else y1 - y0 - 1))
        else:
            data = self.replay.pop(0) if self.replay else jpeg(x1 - x0, y1 - y0, 1073 if adf else None)
            for i in range(0, len(data), 60000): c.sendall(record(0x64, data[i:i+60000])); time.sleep(self.slow)
        if not self.fail: c.sendall(PAGE_END)

def settings(source='Platen', color='RGB24', dpi=100, x=0, y=0, w=2480, h=3437):
    return f'''<?xml version="1.0"?><scan:ScanSettings xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm" xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03">
<pwg:ScanRegions><pwg:ScanRegion><pwg:XOffset>{x}</pwg:XOffset><pwg:YOffset>{y}</pwg:YOffset><pwg:Width>{w}</pwg:Width><pwg:Height>{h}</pwg:Height></pwg:ScanRegion></pwg:ScanRegions>
<pwg:InputSource>{source}</pwg:InputSource><scan:ColorMode>{color}</scan:ColorMode><scan:XResolution>{dpi}</scan:XResolution><scan:YResolution>{dpi}</scan:YResolution></scan:ScanSettings>'''

class DriverTest(unittest.TestCase):
    def launch(self, **kw):
        self.dev = FakeScanner(**kw)
        self.p = subprocess.Popen([BIN, '--verbose', '--no-advertise', '--host', '127.0.0.1', '--port', str(self.dev.port)], stderr=subprocess.PIPE, text=True)
        self.port = int(self.p.stderr.readline().rsplit(':', 1)[1])
        threading.Thread(target=self.p.stderr.read, daemon=True).start()
        self.addCleanup(self.p.wait); self.addCleanup(self.p.kill); self.addCleanup(self.dev.s.close)
        time.sleep(0.2)
    def req(self, method, path, body=None):
        c = http.client.HTTPConnection('127.0.0.1', self.port, timeout=20); c.request(method, path, body); r = c.getresponse()
        return r.status, r.read(), r.headers
    def job(self, **kw):
        s, _, h = self.req('POST', '/eSCL/ScanJobs', settings(**kw)); self.assertEqual(s, 201)
        return re.sub(r'http://[^/]+', '', h['Location'])

    def test_capabilities_and_status(self):
        self.launch(feeder=0xC2)
        import xml.dom.minidom as m
        s, b, _ = self.req('GET', '/eSCL/ScannerCapabilities'); m.parseString(b); self.assertIn(b'RGB24', b)
        s, b, _ = self.req('GET', '/eSCL/ScannerStatus'); m.parseString(b); self.assertIn(b'ScannerAdfEmpty', b); self.assertIn(b'>Idle<', b)
    def test_status_never_waits_long_for_the_scanner(self):
        self.launch(hang=True)
        for _ in range(3):
            t = time.time(); self.assertEqual(self.req('GET', '/eSCL/ScannerStatus')[0], 200); self.assertLess(time.time() - t, 3.5)
    def test_paper_in_feeder_is_noticed(self):
        self.launch(feeder=0x80)   # the very first answer has to be right
        self.assertIn(b'ScannerAdfLoaded', self.req('GET', '/eSCL/ScannerStatus')[1])
    def test_color_flatbed(self):
        self.launch(busy=2)
        j = self.job(x=300, y=600, w=900, h=1200, dpi=200)
        s, b, h = self.req('GET', j + '/NextDocument'); self.assertEqual((s, b), (200, jpeg(600, 800))); self.assertEqual(h['Content-Type'], 'image/jpeg')
        self.assertIn('A=200,400,808,1200', self.dev.commands[-1])
        self.assertEqual(self.req('GET', j + '/NextDocument')[0], 404)
        self.assertIn(b'Completed', self.req('GET', '/eSCL/ScannerStatus')[1])
    def test_region_is_clamped(self):
        self.launch(); j = self.job(w=9000, h=9000); self.req('GET', j + '/NextDocument')
        self.assertIn('A=0,0,832,1145', self.dev.commands[-1])
    def test_gray_is_a_valid_jpeg(self):
        self.launch(); j = self.job(color='Grayscale8'); s, b, _ = self.req('GET', j + '/NextDocument'); self.assertEqual(s, 200)
        with tempfile.TemporaryDirectory() as d:
            src, dst = d + '/g.jpg', d + '/g.bmp'; open(src, 'wb').write(b)
            subprocess.run(['sips', '-s', 'format', 'bmp', src, '--out', dst], check=True, capture_output=True); p = open(dst, 'rb').read()
        off, = struct.unpack_from('<I', p, 10); w, h = struct.unpack_from('<ii', p, 18); bpp, = struct.unpack_from('<H', p, 28)
        self.assertEqual((w, abs(h)), (826, 1145)); stride = (w * bpp // 8 + 3) & ~3
        row = p[off + stride * 500: off + stride * 501][::bpp // 8][:w]
        self.assertLess(max(abs(v - x * 255 // 825) for x, v in enumerate(row)), 6)
    def test_feeder_pages_continuous(self):
        self.launch(feeder=0x80, pages=3); self.feeder_pages()
    def test_feeder_pages_requested_one_by_one(self):
        self.launch(feeder=0x80, pages=3, between=b'\x81'); self.feeder_pages()
    def feeder_pages(self):
        j = self.job(source='Feeder', h=4200)
        self.assertEqual([self.req('GET', j + '/NextDocument')[:2] for _ in range(3)], [(200, jpeg(826, 1073))] * 3)
        self.assertIn('A=0,0,832,1400', self.dev.commands[-1])
        self.assertEqual(self.req('GET', j + '/NextDocument')[0], 404)
    def test_gray_feeder_page_states_its_real_height(self):
        self.launch(feeder=0x80); j = self.job(source='Feeder', color='Grayscale8', h=4200); b = self.req('GET', j + '/NextDocument')[1]
        self.assertIn(b'\xff\xc0\0\x0b\x08' + struct.pack('>HH', 1073, 826), b); self.assertNotIn(b'\xff\xdc', b)
    def test_slow_feeder_page_keeps_the_client_alive(self):
        self.launch(feeder=0x80, pages=1, slow=3); j = self.job(source='Feeder', h=4200); b = self.req('GET', j + '/NextDocument')[1]
        self.assertEqual(b[8:12], b'\xff\xfe\0\x02'); self.assertEqual(b.replace(b'\xff\xfe\0\x02', b''), jpeg(826, 1073))
    def test_glass_refusal_is_an_error_and_moves_no_paper(self):
        self.launch(feeder=0x80); self.req('GET', '/eSCL/ScannerStatus'); time.sleep(0.5)
        self.assertEqual(self.req('POST', '/eSCL/ScanJobs', settings())[0], 409)
        self.assertFalse([c for c in self.dev.commands if c.startswith('\x1bX')])
    def test_feeder_empty(self):
        self.launch(feeder=0xC2); self.assertEqual(self.req('POST', '/eSCL/ScanJobs', settings(source='Feeder'))[0], 409)
    def test_jam_mid_page_is_not_reported_as_success(self):
        self.launch(fail=b'\xc3'); j = self.job()
        with self.assertRaises(http.client.IncompleteRead): self.req('GET', j + '/NextDocument')
        self.assertIn(b'Aborted', self.req('GET', '/eSCL/ScannerStatus')[1]); self.job()
    def test_cancel(self):
        self.launch(slow=1.0); j = self.job(); t = threading.Thread(target=lambda: self.swallow(j)); t.start(); time.sleep(0.6)
        self.assertEqual(self.req('POST', '/eSCL/ScanJobs', settings())[0], 503)
        self.assertEqual(self.req('DELETE', j)[0], 200); t.join(5); self.assertFalse(t.is_alive()); self.assertTrue(self.dev.cancelled.wait(5)); self.job()
    def swallow(self, j):
        try: self.req('GET', j + '/NextDocument')
        except http.client.IncompleteRead: pass
    def test_bad_requests(self):
        self.launch()
        self.assertEqual(self.req('POST', '/eSCL/ScanJobs', 'junk')[0], 400); self.assertEqual(self.req('GET', '/nope')[0], 404)
        self.assertEqual(self.req('GET', '/eSCL/ScanJobs/none/NextDocument')[0], 404)

if __name__ == '__main__': unittest.main(verbosity=2)
