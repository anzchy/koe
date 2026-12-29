"""Synthetic lock metadata only; never substitutes for an actual resolved pin."""
import copy
import json
from pathlib import Path
import tempfile
import unittest
from verify_pin import verify


class PinTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'Package.resolved'
        self.value = {'version': 3, 'pins': [{'identity': 'grdb.swift', 'kind': 'remoteSourceControl',
            'location': 'https://github.com/groue/GRDB.swift.git',
            'state': {'version': '7.12.1', 'revision': 'ba709ef' + '0' * 33}}]}

    def write(self, value):
        self.path.write_text(json.dumps(value))

    def test_valid_metadata(self):
        self.write(self.value)
        self.assertEqual(verify(self.path)['version'], '7.12.1')

    def test_missing_and_malformed(self):
        with self.assertRaisesRegex(ValueError, 'PIN_MISSING_OR_INVALID'): verify(self.path)
        self.path.write_text('{')
        with self.assertRaisesRegex(ValueError, 'PIN_MISSING_OR_INVALID'): verify(self.path)

    def test_wrong_json_type(self):
        self.write([])
        with self.assertRaisesRegex(ValueError, "PIN_SCHEMA"): verify(self.path)

    def test_version_and_branch(self):
        for field, value in [('version', '7.12.0'), ('branch', 'master')]:
            with self.subTest(field=field):
                candidate = copy.deepcopy(self.value)
                candidate['pins'][0]['state'][field] = value
                self.write(candidate)
                with self.assertRaisesRegex(ValueError, 'PIN_VERSION'): verify(self.path)

    def test_revision_mismatch_and_short(self):
        for revision in ['a' * 40, 'ba709ef']:
            with self.subTest(revision=revision):
                candidate = copy.deepcopy(self.value)
                candidate['pins'][0]['state']['revision'] = revision
                self.write(candidate)
                with self.assertRaisesRegex(ValueError, 'PIN_REVISION'): verify(self.path)

    def test_extra_dependency_and_wrong_source(self):
        self.value['pins'].append(copy.deepcopy(self.value['pins'][0]))
        self.write(self.value)
        with self.assertRaisesRegex(ValueError, 'PIN_COUNT'): verify(self.path)
        self.value['pins'].pop()
        self.value['pins'][0]['location'] = 'https://invalid.example/library.git'
        self.write(self.value)
        with self.assertRaisesRegex(ValueError, 'PIN_IDENTITY'): verify(self.path)


if __name__ == '__main__': unittest.main()
