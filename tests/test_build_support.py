"""Pure embedding-layout tests; synthetic files, no compiler or native execution."""
import ast
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/p0'))
import build_support


class PythonLibraryLayoutTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()

    def framework(self):
        prefix = self.root / 'Frameworks'
        framework = prefix / 'Python.framework'
        base = framework / 'Versions/3.12'
        library = base / 'Python'
        library.parent.mkdir(parents=True)
        library.write_text('synthetic framework library; never loaded')
        (base / 'lib').mkdir()
        return dict(base=str(base), include=str(base / 'include/python3.12'), site=str(self.root / 'owner/site'),
                    lib=str(base / 'lib'), dylib='Python.framework/Versions/3.12/Python', framework='Python',
                    framework_prefix=str(prefix), framework_dir='Python.framework', framework_install=str(framework),
                    version='3.12', shared=0), library

    def test_framework_relative_ldlibrary_is_not_appended_to_libdir(self):
        config, expected = self.framework()
        selected = build_support.resolve_python_library(config)
        self.assertEqual(selected, expected)
        self.assertTrue(selected.is_file())


    def standalone(self):
        base=self.root/'standalone';lib=base/'lib';lib.mkdir(parents=True)
        library=lib/'libpython3.12.dylib';library.write_text('synthetic standalone library; never loaded')
        return dict(base=str(base),include=str(base/'include'),site=str(base/'site'),lib=str(lib),
                    dylib=library.name,framework='',version='3.12',shared=1),library

    def test_framework_bare_name_and_missing_optional_prefix_use_versioned_owner_base(self):
        config,expected=self.framework();config.update(dylib='Python',framework_prefix=None,framework_install=None)
        self.assertEqual(build_support.resolve_python_library(config),expected)

    def test_framework_install_root_and_prefix_support_relocated_or_missing_base(self):
        config,expected=self.framework();config['base']=None
        self.assertEqual(build_support.resolve_python_library(config),expected)
        config['framework_install']=None
        self.assertEqual(build_support.resolve_python_library(config),expected)
        config['framework_prefix']=None;config['framework_install']=str(expected.parent)
        self.assertEqual(build_support.resolve_python_library(config),expected)

    def test_standalone_and_explicit_absolute_library_paths(self):
        config,expected=self.standalone()
        self.assertEqual(build_support.resolve_python_library(config),expected)
        config.update(dylib=str(expected),lib=None)
        self.assertEqual(build_support.resolve_python_library(config),expected)

    def test_owner_runtime_base_wins_over_a_stale_existing_framework_prefix(self):
        config,expected=self.framework()
        stale=self.root/'stale/Frameworks';wrong=stale/'Python.framework/Versions/3.12/Python'
        wrong.parent.mkdir(parents=True);wrong.write_text('another distribution, never select')
        config.update(framework_prefix=str(stale),framework_install=str(wrong.parent.parent.parent))
        self.assertEqual(build_support.resolve_python_library(config),expected)

    def test_missing_version_does_not_use_current_alias_or_libdir_decoy(self):
        config,expected=self.framework();expected.unlink()
        other=expected.parent.parent/'3.13/Python';other.parent.mkdir();other.write_text('wrong ABI')
        (expected.parent.parent/'Current').symlink_to(other.parent,target_is_directory=True)
        (expected.parent.parent.parent/'Python').symlink_to(other)
        (Path(config['lib'])/'Python').write_text('wrong duplicate libdir candidate')
        with self.assertRaisesRegex(build_support.PythonEmbeddingError,'^PYTHON_LIBRARY_MISSING$'):
            build_support.resolve_python_library(config)

    def test_framework_version_mismatch_is_rejected_even_if_another_version_exists(self):
        config,expected=self.framework();config['dylib']='Python.framework/Versions/3.11/Python'
        with self.assertRaisesRegex(build_support.PythonEmbeddingError,'^PYTHON_CONFIG_INVALID$'):
            build_support.resolve_python_library(config)

    def test_missing_library_directory_or_absolute_target_never_falls_back(self):
        config,expected=self.standalone();expected.unlink()
        with self.assertRaisesRegex(build_support.PythonEmbeddingError,'^PYTHON_LIBRARY_MISSING$'):
            build_support.resolve_python_library(config)
        expected.mkdir()
        with self.assertRaisesRegex(build_support.PythonEmbeddingError,'^PYTHON_LIBRARY_MISSING$'):
            build_support.resolve_python_library(config)
        config['dylib']=str(self.root/'missing/libpython3.12.dylib')
        with self.assertRaisesRegex(build_support.PythonEmbeddingError,'^PYTHON_LIBRARY_MISSING$'):
            build_support.resolve_python_library(config)

    def test_invalid_configuration_has_only_safe_static_reasons(self):
        for config in (None,{},dict(lib='/synthetic',dylib=None),dict(lib='relative',dylib='Python'),
                       dict(lib='/synthetic',dylib='../secret'),dict(lib='/synthetic',dylib='bad\x00name'),
                       dict(lib='/synthetic',dylib='Python',framework='Python',version=None)):
            with self.subTest(kind=type(config).__name__):
                with self.assertRaisesRegex(build_support.PythonEmbeddingError,'^PYTHON_CONFIG_INVALID$'):
                    build_support.resolve_python_library(config)

    def test_malformed_optional_framework_metadata_cannot_silently_fall_back(self):
        config,_=self.framework()
        for key,value in [('framework_dir',[]),('framework_dir',False),('framework_prefix',{}),('framework_install','relative')]:
            invalid=dict(config);invalid[key]=value
            with self.subTest(key=key):
                with self.assertRaisesRegex(build_support.PythonEmbeddingError,'^PYTHON_CONFIG_INVALID$'):
                    build_support.resolve_python_library(invalid)

    def test_framework_rpaths_match_selected_file_and_bundle_parent_not_libdir(self):
        config,library=self.framework()
        flags=build_support.python_link_arguments(config)
        self.assertEqual(flags,[str(library),'-Xlinker','-rpath','-Xlinker',str(library.parent),
            '-Xlinker','-rpath','-Xlinker',config['framework_prefix']])
        self.assertNotIn(config['lib'],flags)

    def test_standalone_symlink_rpath_uses_actual_target_and_preserves_comma_prefix(self):
        config,library=self.standalone()
        target=self.root/'real owner, with spaces/libpython3.12.dylib';target.parent.mkdir();target.write_text('synthetic')
        library.unlink();library.symlink_to(target)
        flags=build_support.python_link_arguments(config)
        self.assertEqual(flags,[str(target),'-Xlinker','-rpath','-Xlinker',str(target.parent)])


class OwnerInterpreterIsolationTests(unittest.TestCase):
    setUp=PythonLibraryLayoutTests.setUp
    framework=PythonLibraryLayoutTests.framework
    standalone=PythonLibraryLayoutTests.standalone

    def test_only_explicit_owner_is_queried_and_venv_symlink_is_not_resolved(self):
        config,library=self.framework()
        base_python=self.root/'base-python';base_python.write_text('not executable; mocked query only')
        owner=self.root/'owner/bin/python';owner.parent.mkdir(parents=True);owner.symlink_to(base_python)
        calls=[]
        def query(argv,**kwargs):
            calls.append((argv,kwargs));return subprocess.CompletedProcess(argv,0,json.dumps(config),'')
        with patch('sysconfig.get_config_var',side_effect=AssertionError('invoker sysconfig must not be queried')):
            actual=build_support.owner_python_config(owner,run=query)
        self.assertEqual(calls[0][0],[str(owner),'-I','-B','-c',build_support.OWNER_CONFIG_QUERY])
        self.assertEqual(len(calls),1)
        self.assertEqual(actual['library'],str(library));self.assertEqual(actual['site'],config['site'])
        self.assertEqual(actual['link_args'],build_support.python_link_arguments(config))
        self.assertEqual(calls[0][1]['timeout'],10)

    def test_owner_failure_and_malformed_or_incomplete_metadata_do_not_leak_output(self):
        secret='SYNTHETIC_OWNER_PRIVATE_PAYLOAD'
        owner=self.root/'owner/bin/python'
        outcomes=[subprocess.CompletedProcess([],1,secret,secret),subprocess.CompletedProcess([],0,secret,''),
                  subprocess.CompletedProcess([],0,'{}',''),subprocess.CompletedProcess([],0,'[]','')]
        for result in outcomes:
            with self.subTest(returncode=result.returncode):
                with self.assertRaises(build_support.PythonEmbeddingError) as failure:
                    build_support.owner_python_config(owner,run=lambda *args,**kwargs:result)
                self.assertIn(str(failure.exception),('OWNER_PYTHON_QUERY_FAILED','OWNER_PYTHON_CONFIG_INVALID','PYTHON_CONFIG_INVALID'))
                self.assertNotIn(secret,str(failure.exception))
        def unavailable(*args,**kwargs): raise OSError(secret)
        with self.assertRaisesRegex(build_support.PythonEmbeddingError,'^OWNER_PYTHON_QUERY_FAILED$'):
            build_support.owner_python_config(owner,run=unavailable)

    def test_owner_query_requires_bootstrap_metadata_and_never_swaps_to_invoker(self):
        config,library=self.standalone()
        for missing in ('base','site','include'):
            broken=dict(config);broken[missing]=None
            with self.assertRaisesRegex(build_support.PythonEmbeddingError,'^PYTHON_CONFIG_INVALID$'):
                build_support.owner_python_config(self.root/'owner/python',run=lambda *args,**kwargs:subprocess.CompletedProcess([],0,json.dumps(broken),''))

    def test_all_four_callers_share_query_and_link_flags_without_local_resolvers(self):
        callers=['tools/p0/build_macos_list_app.py','tools/p0/build_single_download_app.py',
                 'tools/p0/build_batch_download_app.py','tests/test_pr7_native.py']
        for name in callers:
            with self.subTest(caller=name):
                text=(ROOT/name).read_text();tree=ast.parse(text)
                imported=[alias.name for node in ast.walk(tree) if isinstance(node,ast.ImportFrom) and node.module=='build_support' for alias in node.names]
                self.assertIn('owner_python_config',imported)
                calls=[node for node in ast.walk(tree) if isinstance(node,ast.Call) and isinstance(node.func,ast.Name) and node.func.id=='owner_python_config']
                self.assertEqual(len(calls),1)
                self.assertNotIn('LDLIBRARY',text);self.assertNotIn('get_config_var',text)
                self.assertFalse(any(isinstance(node,ast.Subscript) and isinstance(node.slice,ast.Constant)
                    and node.slice.value in ('lib','dylib') for node in ast.walk(tree)))
                self.assertTrue(any(isinstance(node,ast.Starred) and isinstance(node.value,ast.Subscript)
                    and isinstance(node.value.slice,ast.Constant) and node.value.slice.value=='link_args' for node in ast.walk(tree)))
                argument=ast.unparse(calls[0].args[0])
                self.assertEqual(argument,'sys.executable' if name.startswith('tests/') else "OWNER_VENV / 'bin/python'")


if __name__ == '__main__': unittest.main()
