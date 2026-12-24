"""SwiftParser checks real syntax, not grep; all negative values stay private."""
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'tools/ci'))
from swift_credential_guard import build_guard,scan_file


@unittest.skipUnless(sys.platform=='darwin' and shutil.which('xcrun'),'SwiftParser host integration requires Xcode')
class SwiftCredentialPolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary=tempfile.TemporaryDirectory(prefix='koe-ci-syntax-')
        cls.root=Path(cls.temporary.name)
        cls.binary=build_guard(cls.root)
    @classmethod
    def tearDownClass(cls):cls.temporary.cleanup()
    def check(self,source,synthetic=False):
        path=self.root/'fixture.swift';path.write_text(source)
        return scan_file(self.binary,path,synthetic=synthetic)
    def test_literals_raw_strings_concat_and_interpolation_are_blocked(self):
        cases=['let authKey = "a" + "b"',
               'let apiKey = #"synthetic-private-marker"#',
               'let authKey = String(repeating: "ab", count: 16)',
               'let authKey: [UInt8] = [1, 2, 3]',
               'let key = ProcessInfo.processInfo.environment["GETSEED_AUTH_KEY"]\nlet copy = key\nprint("bad \\(copy)")',
               'func f(authKey: String) { logger.error("bad \\(authKey)") }']
        for source in cases:self.assertTrue(bool(self.check(source)),'Swift negative was not rejected')
    def test_comments_noncredential_strings_and_fixture_values_pass(self):
        for source in ('// let authKey="example"\nlet message = "auth_key=example"',
                       'let authKey: String? = nil',
                       'let key = ProcessInfo.processInfo.environment["GETSEED_AUTH_KEY"]\nprint(key?.isEmpty ?? true)'):
            self.assertEqual(self.check(source),[])
        self.assertEqual(self.check('let authKey = String(repeating: "ab", count: 16)',synthetic=True),[])
    def test_parse_failures_are_redacted(self):
        rows=self.check('let authKey = "synthetic-sensitive-marker')
        self.assertEqual([r['code'] for r in rows],['SOURCE_PARSE_FAILED'])


if __name__=='__main__':unittest.main()
