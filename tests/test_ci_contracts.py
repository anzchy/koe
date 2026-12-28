"""CI contract checks compare independently rebuilt bytes, not decoded text."""
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'tools/ci'))
from check_contracts import verify_contract,CheckFailure


class ContractCITests(unittest.TestCase):
    def fixture(self,root):
        (root/'tools/p0').mkdir(parents=True)
        (root/'contracts/p0/v1').mkdir(parents=True)
        shutil.copyfile(ROOT/'tools/p0/build_vectors.py',root/'tools/p0/build_vectors.py')
        shutil.copyfile(ROOT/'contracts/p0/v1/receive.json',root/'contracts/p0/v1/receive.json')
        return root/'contracts/p0/v1/receive.json'

    def test_repository_contract_rebuilds_without_modifying_source(self):
        path=ROOT/'contracts/p0/v1/receive.json';before=path.read_bytes()
        result=verify_contract(ROOT)
        self.assertEqual(result,dict(lists=9,downloads=36,ogg=8,total=53))
        self.assertEqual(path.read_bytes(),before)

    def test_crlf_and_whitespace_changes_rejected_byte_for_byte(self):
        for change in (lambda b:b.replace(b'\n',b'\r\n'),lambda b:b+b' '):
            with tempfile.TemporaryDirectory() as temp:
                root=Path(temp);path=self.fixture(root);path.write_bytes(change(path.read_bytes()))
                before=path.read_bytes()
                with self.assertRaises(CheckFailure) as caught:verify_contract(root)
                self.assertEqual(caught.exception.code,'CONTRACT_BYTES_DIFFER')
                self.assertEqual(path.read_bytes(),before)

    def test_generator_failure_is_redacted(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);self.fixture(root)
            (root/'tools/p0/build_vectors.py').write_text("raise RuntimeError('synthetic-sensitive-marker')\n")
            with self.assertRaises(CheckFailure) as caught:verify_contract(root)
            self.assertEqual(str(caught.exception),'CONTRACT_REBUILD_FAILED')


if __name__=='__main__':unittest.main()
