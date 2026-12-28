"""Standard shell failure visibility RED. Pure classes never launch native tools.

The root-only native class forwards shared build/test to a real Swift executable.
Its metadata/CLI adapters are explicit: that causal pair is not platform-26 or
production end-to-end acceptance. No production file is modified by this module.
"""
from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'tools/ci'), str(ROOT / 'tests')]
import apple_check_diagnostics as diagnostics

HEAD = 'f' * 40
PRIVATE = 'SYNTHETIC_PRIVATE_SHARED_EXPECTATION'
CLI_REPLACEMENT = 'SYNTHETIC_CLI_LOG_REPLACEMENT'
FORGED = 'forgedPrivateMethod'
METHOD = 'standardSharedFailure'


SWIFT_ADAPTER = r'''
cfg=json.loads(Path(CONFIG).read_text())
args=sys.argv[1:]
package=args[args.index('--package-path')+1] if '--package-path' in args else ''
shared=package.endswith('KoeKit')
if cfg.get('native') and shared and args[0] in ('build','test'):
 import subprocess,xml.etree.ElementTree as ET
 real_env=dict(os.environ);real_env.update(cfg['native_environment'])
 command=[cfg['real_swift'],*args,'--disable-sandbox']
 p=subprocess.run(command,env=real_env,capture_output=True,text=True)
 row={'action':args[0],'exit_code':p.returncode,'raw':p.stdout+p.stderr,'cases':[]}
 if args[0]=='test' and '--xunit-output' in args:
  requested=Path(args[args.index('--xunit-output')+1])
  for report in requested.parent.glob('*.xml'):
   for case in ET.parse(report).getroot().iter('testcase'):
    row['cases'].append({'classname':case.get('classname'),'name':case.get('name'),
      'failed':any(n.tag in ('failure','error') for n in case),'skipped':any(n.tag=='skipped' for n in case)})
 with open(cfg['native_ledger'],'a') as stream:stream.write(json.dumps(row)+'\n')
 sys.stdout.write(p.stdout);sys.stderr.write(p.stderr);raise SystemExit(p.returncode)
if args[0]=='test' and shared:
 scenario=cfg['scenario'];source=Path(cfg['source'])
 if scenario=='success':print('✔ Test run with 1 test in 1 suite passed after 0.01 seconds.');raise SystemExit(0)
 if scenario=='compile':print(str(source)+':1:8: error: no such module "'+cfg['private']+'"');raise SystemExit(7)
 if scenario=='summary-only':print('✘ Test run with 1 test in 1 suite failed after 0.01 seconds.');raise SystemExit(7)
 if scenario=='forged':
  print('✘ Test '+cfg['forged']+'() recorded an issue at /private/ForgedPayload.swift:9:1: Expectation failed: '+cfg['private']);raise SystemExit(7)
 if scenario=='oversize':print(cfg['private']*50000);raise SystemExit(7)
 print('◇ Test standardSharedFailure() started.')
 print('✘ Test standardSharedFailure() recorded an issue at SharedFailureProbe.swift:3:9: Expectation failed: '+cfg['private'])
 print('✘ Test run with 1 test in 1 suite failed after 0.01 seconds.')
 raise SystemExit(7)
if args[0]=='test' and not shared:
 if '--cache-path' in args:
  previous=Path(args[args.index('--cache-path')+1]).parent/'command.log'
  if previous.is_file():
   with previous.open('rb') as source:data=source.read(1024*1024+1)
   fd=os.open(cfg['previous_log'],os.O_WRONLY|os.O_CREAT|os.O_TRUNC,0o600)
   with os.fdopen(fd,'wb') as target:target.write(data)
 print(cfg['cli_replacement'])
 print('✔ Test run with 1 test in 1 suite passed after 0.01 seconds.')
'''


DIAGNOSTIC_OBSERVER = r'''
import contextlib,importlib.util,io,json,os,stat,sys
from pathlib import Path
cfg=json.loads(Path(CONFIG).read_text());args=sys.argv[1:]
observed={'argv_has_summary':'--summary' in args,'before_cli':True,'safe_private':False}
calls=Path(cfg['calls'])
if calls.exists():
 observed['before_cli']=not any(a[0]=='test' and 'KoeCLI' in a[a.index('--package-path')+1] for a in map(json.loads,calls.read_text().splitlines()) if '--package-path' in a)
summary=None
if '--summary' in args:
 root=Path(args[args.index('--repo')+1]) if '--repo' in args else Path.cwd()
 root=root if root.is_absolute() else Path.cwd()/root
 summary=Path(args[args.index('--summary')+1]);summary=summary if summary.is_absolute() else root/summary
 observed['summary_path']=str(summary)
 try:
  rel=summary.relative_to(root);chain=[root.joinpath(*rel.parts[:i]) for i in range(1,len(rel.parts)+1)]
  safe=rel.parts[0]=='.koe-evidence' and all(not p.is_symlink() for p in chain)
  if safe and summary.stat().st_size<=65536:
   value=json.loads(summary.read_text());observed['summary']=value
   row=next(r for r in value['checks'] if r.get('name')=='koekit-tests')
   log=Path(row['evidence']);log=log if log.is_absolute() else root/log
   lr=log.relative_to(root);lp=[root.joinpath(*lr.parts[:i]) for i in range(1,len(lr.parts)+1)]
   safe=safe and lr.parts[0]=='.koe-evidence' and all(not p.is_symlink() for p in lp)
   if safe:
    info=log.stat();observed['log_path']=str(log);observed['log_bytes']=info.st_size
    observed['before_text']=log.read_text() if info.st_size<=1024*1024 else ''
    observed['safe_private']=(stat.S_IMODE(summary.parent.stat().st_mode)==0o700 and stat.S_IMODE(log.parent.stat().st_mode)==0o700 and stat.S_IMODE(summary.stat().st_mode)==0o600 and stat.S_IMODE(info.st_mode)==0o600 and info.st_nlink==1 and summary.stat().st_nlink==1)
    if cfg['tamper']=='log-link':
     log.unlink();log.symlink_to(Path(cfg['outside'])/'forged.log')
    elif cfg['tamper']=='escape':
     row['evidence']='.koe-evidence/../outside/forged.log';summary.write_text(json.dumps(value))
    elif cfg['tamper']=='bad-head':
     value['environment']['head']=cfg['private'];summary.write_text(json.dumps(value))
 except (OSError,ValueError,KeyError,TypeError,StopIteration):pass
if cfg['consumer_error']:
 if '--summary' in args:args[args.index('--summary')+1]='.koe-evidence/nonexistent-diagnostic-control.json'
spec=importlib.util.spec_from_file_location('actual_shared_diagnostics',IMPLEMENTATION)
module=importlib.util.module_from_spec(spec);sys.modules[spec.name]=module;spec.loader.exec_module(module)
buffer=io.StringIO()
with contextlib.redirect_stdout(buffer):code=module.main(args)
observed['consumer_exit']=code;observed['consumer_output']=buffer.getvalue()
with open(cfg['observer'],'a') as stream:stream.write(json.dumps(observed)+'\n')
sys.stdout.write(buffer.getvalue());raise SystemExit(code)
'''


class StandardEntryFixture:
    def __init__(self, scenario='expectation', *, tamper='', consumer_error=False, evidence='regular', native=False):
        from test_ci_workflow import AppleScriptOrchestrationTests
        self.temp = tempfile.TemporaryDirectory(prefix='shared-failure-entry-')
        self.root = Path(self.temp.name).resolve()
        self.environment, self.calls = AppleScriptOrchestrationTests().fixture(self.root)
        (self.root / 'bin/python3').symlink_to(sys.executable)
        self.ci = self.root / 'tools/ci'; self.ci.mkdir(parents=True)
        # Keep the actual CI Python import closure, including a future minimal
        # producer helper, instead of making a missing copied module a fake RED.
        for source in (ROOT / 'tools/ci').iterdir():
            if source.is_file() and (source.suffix == '.py' or source.name == 'apple_ci.sh'):
                (self.ci / source.name).write_bytes(source.read_bytes())
        scripts = self.root / '.agents/skills/koe-delegator/scripts'; scripts.mkdir(parents=True)
        for name in ('check.py', 'preflight.py'):
            (scripts / name).write_bytes((ROOT / '.agents/skills/koe-delegator/scripts' / name).read_bytes())
        original = self.ci / '_actual_shared_diagnostics.py'
        original.write_bytes((ROOT / 'tools/ci/apple_check_diagnostics.py').read_bytes())
        assert hashlib.sha256(original.read_bytes()).digest() == hashlib.sha256((ROOT / 'tools/ci/apple_check_diagnostics.py').read_bytes()).digest()
        self.source = self.root / 'apps/apple/KoeKit/Tests/SharedFailureTests/SharedFailureProbe.swift'
        self.source.parent.mkdir(parents=True)
        self.write_expectation(False)
        (self.root / 'apps/apple/KoeKit/Package.swift').write_text(
            '// swift-tools-version: 6.0\nimport PackageDescription\n'
            'let package=Package(name:"SharedFailureFixture",platforms:[.macOS("26.0")],'
            'targets:[.testTarget(name:"SharedFailureTests")])\n')
        self.outside = self.root / 'outside'; self.outside.mkdir()
        (self.outside / 'forged.log').write_text(PRIVATE + '\n✘ Test forgedPrivateMethod() recorded an issue\n')
        self.outside_entries = {str(p.relative_to(self.outside)) for p in self.outside.rglob('*')}
        evidence_path = self.root / '.koe-evidence'
        if evidence == 'link':evidence_path.symlink_to(self.outside, target_is_directory=True)
        elif evidence == 'file':evidence_path.write_text('SYNTHETIC_EXISTING_USER_FILE')
        else:
            evidence_path.mkdir(mode=0o700)
            (evidence_path / 'ci-apple.json').write_text('SYNTHETIC_EXISTING_USER_FILE')
            (evidence_path / 'user-sentinel').write_text('SYNTHETIC_EXISTING_USER_FILE')
        self.sentinels = {p: (p.read_bytes(), p.stat().st_ino) for p in (self.outside / 'forged.log',)
                          if p.is_file()}
        if evidence in ('file', 'regular'):
            paths = [evidence_path] if evidence == 'file' else [evidence_path / 'ci-apple.json', evidence_path / 'user-sentinel']
            self.sentinels.update({p: (p.read_bytes(), p.stat().st_ino) for p in paths})
        self.head = HEAD
        self.config = self.root / 'fixture-settings.json'
        self.observer = self.root / 'consumer-observer.jsonl'
        self.native_ledger = self.root / 'native-producer.jsonl'
        self.previous_log = self.root / 'observed-before-cli.log'
        self.settings = dict(scenario=scenario, tamper=tamper, consumer_error=consumer_error,
                             source=str(self.source), private=PRIVATE, forged=FORGED,
                             cli_replacement=CLI_REPLACEMENT, calls=str(self.calls), observer=str(self.observer),
                             outside=str(self.outside), native=native, native_ledger=str(self.native_ledger),
                             previous_log=str(self.previous_log))
        self.actual_native_metadata = None
        if native:
            # Executed only by the explicit root-only native class, never pure discovery.
            from apple_environment import tool_environment
            env = tool_environment()
            real_swift = subprocess.check_output(['xcrun', '--find', 'swift'], text=True, env=env).strip()
            sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, env=env).strip()
            developer = env.get('DEVELOPER_DIR') or subprocess.check_output(['xcode-select', '-p'], text=True).strip()
            self.head = subprocess.check_output(['git', '-C', str(ROOT), 'rev-parse', 'HEAD'], text=True).strip()
            self.settings.update(real_swift=real_swift, native_environment=dict(
                SDKROOT=sdk, DEVELOPER_DIR=developer, PATH=str(Path(real_swift).parent) + ':' + env.get('PATH', '/usr/bin:/bin')))
            self.actual_native_metadata = dict(source_head=self.head,
                os_version=subprocess.check_output(['sw_vers', '-productVersion'], text=True, env=env).strip(),
                xcode_version=subprocess.check_output(['xcodebuild', '-version'], text=True, env=env).splitlines()[0],
                swift_version=subprocess.check_output([real_swift, '--version'], text=True, env=env).splitlines()[0],
                sdk_version=subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-version'], text=True, env=env).strip(),
                scope='Only shared build/test use real Swift; metadata/CLI adapters are synthetic; not target26/e2e.')
            (self.root / 'bin/git').write_text('#!/bin/bash\nprintf "%s\\n" ' + self.head + '\n')
        if scenario == 'helper-failure':
            import prepare_pr46_host as host
            for name in host.INPUTS:
                path = self.root / name; path.parent.mkdir(parents=True, exist_ok=True); path.write_text('// synthetic host source')
            adapter = self.root / 'bin/python3'; adapter.unlink()
            adapter.write_text('#!' + sys.executable + '\nimport os,sys\n'
                              'if sys.argv[1].endswith("prepare_pr46_host.py"):raise SystemExit(23)\n'
                              'os.execv(' + repr(sys.executable) + ',[' + repr(sys.executable) + ',"-B",*sys.argv[1:]])\n')
            adapter.chmod(0o700)
        self.config.write_text(json.dumps(self.settings))
        with (self.root / 'bin/swift').open('a') as stream:
            stream.write('\nCONFIG=' + repr(str(self.config)) + '\n' + SWIFT_ADAPTER)
        (self.ci / 'apple_check_diagnostics.py').write_text(
            'CONFIG=' + repr(str(self.config)) + '\nIMPLEMENTATION=' + repr(str(original)) + '\n' + DIAGNOSTIC_OBSERVER)

    def write_expectation(self, succeeds):
        self.source.write_text('import Testing\n@Suite struct SharedFailureProbe {\n'
                               '@Test func standardSharedFailure() { #expect(' + ('true' if succeeds else 'false') + ', "' + PRIVATE + '") }\n}\n')

    def run(self):
        if self.calls.exists():self.calls.unlink()
        if self.observer.exists():self.observer.unlink()
        if self.native_ledger.exists():self.native_ledger.unlink()
        process = subprocess.run(['bash', str(self.ci / 'apple_ci.sh'), 'macos'], cwd=self.root,
                                 env=self.environment, capture_output=True, text=True)
        calls = [json.loads(s) for s in self.calls.read_text().splitlines()] if self.calls.exists() else []
        observers = [json.loads(s) for s in self.observer.read_text().splitlines()] if self.observer.exists() else []
        frames = []
        for line in process.stdout.splitlines():
            if line.startswith('{'):
                value = json.loads(line)
                if 'checkout_head' in value and isinstance(value.get('failures'), list):frames.append(value)
        timing = [json.loads(s[len('koe-ci-timing '):]) for s in process.stdout.splitlines() if s.startswith('koe-ci-timing ')]
        native = [json.loads(s) for s in self.native_ledger.read_text().splitlines()] if self.native_ledger.exists() else []
        return dict(process=process, calls=calls, observers=observers, frames=frames, timing=timing, native=native)

    def __enter__(self):return self
    def __exit__(self, *args):self.temp.cleanup()


class SharedFailureSummaryTests(unittest.TestCase):
    def assert_safe(self, run):
        text = run['process'].stdout + run['process'].stderr
        for forbidden in (PRIVATE, CLI_REPLACEMENT, FORGED, '/private/', 'Traceback'):
            self.assertNotIn(forbidden, text)
        self.assertLessEqual(len(text.encode()), diagnostics.MAX_SUMMARY_BYTES)
        for frame in run['frames']:
            self.assertLessEqual(len(frame.get('failures', [])), diagnostics.MAX_FAILURES)
            for row in frame.get('failures', []):self.assertLessEqual(len(row['records']), diagnostics.MAX_RECORDS)

    def shared_frame(self, run):
        self.assert_safe(run)
        self.assertEqual(len(run['frames']), 1, 'standard shell must emit actual bounded diagnostics before CLI overwrites its log')
        frame = run['frames'][0]
        self.assertEqual(frame['checkout_head'], HEAD)
        self.assertEqual([r['check'] for r in frame['failures']], ['koekit-tests'])
        return frame

    def test_shared_failure_is_diagnosed_before_cli_overwrite_and_scratch_cleanup(self):
        with StandardEntryFixture() as fixture:
            run = fixture.run()
            self.assertEqual(run['process'].returncode, 1)
            self.assertIn('PASS: cli-macos-tests', run['process'].stdout)
            frame = self.shared_frame(run)
            self.assertTrue(any(r.get('test_id') == METHOD and r.get('issue_kind') == 'expectation'
                                for r in frame['failures'][0]['records']))
            self.assertEqual(len(run['observers']), 1)
            observed = run['observers'][0]
            self.assertTrue(observed['before_cli']); self.assertTrue(observed['safe_private'])
            self.assertNotEqual(Path(observed['summary_path']).parent, fixture.root / '.koe-evidence',
                                'failure evidence must use a fresh private child directory')
            self.assertTrue(observed['argv_has_summary'])
            self.assertEqual(observed['summary']['environment']['head'], HEAD)
            self.assertIn(PRIVATE, observed['before_text'])
            self.assertNotIn(CLI_REPLACEMENT, observed['before_text'])
            log = Path(observed['log_path'])
            self.assertTrue(log.is_file(), 'fresh private failure copy must survive original scratch cleanup')
            self.assertIn(PRIVATE, log.read_text()); self.assertNotIn(CLI_REPLACEMENT, log.read_text())
            self.assertFalse(list((fixture.root / 'tmp').glob('koe-apple-ci.*')))
            tests = [t for t in run['timing'] if t['stage'] == 'test']
            self.assertEqual([t['exit_code'] for t in tests], [7, 0])

    def test_same_entry_success_has_no_invented_failure_diagnostic(self):
        with StandardEntryFixture('success') as fixture:
            run = fixture.run(); self.assert_safe(run)
            self.assertEqual(run['process'].returncode, 0)
            self.assertEqual(run['frames'], []); self.assertEqual(run['observers'], [])
            self.assertTrue(all(t['exit_code'] == 0 for t in run['timing']))

    def test_real_diagnostic_consumer_failure_keeps_original_failure_and_cli_checks(self):
        with StandardEntryFixture(consumer_error=True) as fixture:
            run = fixture.run(); self.assert_safe(run)
            self.assertEqual(run['process'].returncode, 1)
            self.assertIn('PASS: cli-macos-tests', run['process'].stdout)
            self.assertEqual(len(run['observers']), 1, 'actual consumer must run, not a fake error dictionary')
            self.assertEqual(run['observers'][0]['consumer_exit'], 1)
            self.assertEqual(run['frames'][0]['status'], 'unavailable')

    def test_compile_or_only_run_summary_never_claims_an_executed_swift_method(self):
        for scenario in ('compile', 'summary-only'):
            with self.subTest(scenario=scenario), StandardEntryFixture(scenario) as fixture:
                run = fixture.run(); frame = self.shared_frame(run)
                self.assertEqual(run['process'].returncode, 1)
                self.assertFalse(any('test_id' in r for r in frame['failures'][0]['records']))
                if scenario == 'compile':self.assertTrue(any(r['reason'] == 'SWIFT_COMPILE_ERROR' for r in frame['failures'][0]['records']))

    def test_helper_setup_failure_never_impersonates_shared_method_failure(self):
        with StandardEntryFixture('helper-failure') as fixture:
            run = fixture.run(); self.assert_safe(run)
            self.assertEqual(run['process'].returncode, 78)
            self.assertIn('PR46_HOST_PREREQUISITE_FAILED', run['process'].stdout)
            self.assertFalse(any(c[0] == 'test' for c in run['calls']))
            self.assertEqual(run['frames'], [])

    def test_forged_method_and_path_are_not_attributed_or_leaked(self):
        with StandardEntryFixture('forged') as fixture:
            run = fixture.run(); frame = self.shared_frame(run)
            self.assertFalse(any('test_id' in r or 'source' in r for r in frame['failures'][0]['records']))

    def test_consumer_rejects_link_escape_or_bad_head_on_produced_input(self):
        for tamper in ('log-link', 'escape', 'bad-head'):
            with self.subTest(tamper=tamper), StandardEntryFixture(tamper=tamper) as fixture:
                run = fixture.run(); self.assert_safe(run)
                self.assertEqual(run['process'].returncode, 1)
                self.assertEqual(len(run['observers']), 1)
                self.assertEqual(len(run['frames']), 1)
                self.assertFalse(any('test_id' in record for row in run['frames'][0]['failures'] for record in row['records']))
                for p, (content, inode) in fixture.sentinels.items():
                    self.assertEqual((p.read_bytes(), p.stat().st_ino), (content, inode))
                self.assertEqual({str(p.relative_to(fixture.outside)) for p in fixture.outside.rglob('*')},
                                 fixture.outside_entries, 'producer must not create files through an evidence-parent link')

    def test_existing_evidence_file_or_link_is_not_overwritten_or_followed(self):
        for evidence in ('file', 'link'):
            with self.subTest(evidence=evidence), StandardEntryFixture(evidence=evidence) as fixture:
                run = fixture.run(); self.assert_safe(run)
                self.assertEqual(run['process'].returncode, 1)
                self.assertIn('PASS: cli-macos-tests', run['process'].stdout)
                for frame in run['frames']:
                    self.assertFalse(any('test_id' in r for row in frame['failures'] for r in row['records']))
                for p, (content, inode) in fixture.sentinels.items():
                    self.assertEqual((p.read_bytes(), p.stat().st_ino), (content, inode))
                self.assertEqual({str(p.relative_to(fixture.outside)) for p in fixture.outside.rglob('*')},
                                 fixture.outside_entries, 'evidence-parent link must not permit new outside files')

    def test_repeated_failures_create_fresh_private_leaves_and_preserve_user_files(self):
        with StandardEntryFixture() as fixture:
            first = fixture.run(); self.shared_frame(first)
            self.assertEqual(len(first['observers']), 1)
            path = Path(first['observers'][0]['summary_path']); before = path.read_bytes()
            log = Path(first['observers'][0]['log_path']); original = log.read_bytes()
            second = fixture.run(); self.shared_frame(second)
            self.assertNotEqual(second['observers'][0]['summary_path'], str(path))
            self.assertNotEqual(Path(second['observers'][0]['summary_path']).parent, path.parent,
                                'each failure needs a new private directory, not just a new filename')
            self.assertEqual(path.read_bytes(), before); self.assertEqual(log.read_bytes(), original)
            for p, (content, inode) in fixture.sentinels.items():
                self.assertEqual((p.read_bytes(), p.stat().st_ino), (content, inode))

    def test_oversized_producer_input_is_bounded_and_not_misattributed(self):
        with StandardEntryFixture('oversize') as fixture:
            run = fixture.run(); frame = self.shared_frame(run)
            self.assertTrue(frame['truncated'] or any(r['reason'] == 'LOG_TOO_LARGE' for r in frame['failures'][0]['records']))
            self.assertFalse(any('test_id' in r for r in frame['failures'][0]['records']))
            self.assertLessEqual(run['observers'][0]['log_bytes'], diagnostics.MAX_LOG_BYTES + 1)


class ExistingConsumerControlTests(unittest.TestCase):
    def snapshot(self, fixture):
        # Consumer control only, not a replacement implementation for the shell.
        # Bytes originate in the actual timed producer's scratch/command.log and
        # were observed by the CLI tool before ci_timing overwrote that same file.
        folder = Path(tempfile.mkdtemp(prefix='consumer-control-', dir=fixture.root / '.koe-evidence'))
        log = folder / 'shared.log'
        fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'wb') as stream:stream.write(fixture.previous_log.read_bytes())
        summary = folder / 'summary.json'
        value = dict(schema=1, status='failed', environment={'head': HEAD},
                     checks=[dict(name='koekit-tests', status='failed', evidence=str(log.relative_to(fixture.root)))])
        fd = os.open(summary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w') as stream:json.dump(value, stream)
        return summary, log, value

    def consume(self, fixture, summary):
        process = subprocess.run([sys.executable, '-B', str(fixture.ci / '_actual_shared_diagnostics.py'),
                                  '--repo', str(fixture.root), '--summary', str(summary)],
                                 capture_output=True, text=True)
        for forbidden in (PRIVATE, '/private/', FORGED):self.assertNotIn(forbidden, process.stdout + process.stderr)
        return process.returncode, json.loads(process.stdout)

    def test_actual_consumer_localizes_observed_producer_log_independently_of_missing_hook(self):
        with StandardEntryFixture() as fixture:
            run = fixture.run()
            self.assertEqual(run['process'].returncode, 1)
            self.assertIn('PASS: cli-macos-tests', run['process'].stdout)
            self.assertIn(PRIVATE, fixture.previous_log.read_text())
            self.assertNotIn(CLI_REPLACEMENT, fixture.previous_log.read_text())
            summary, _, _ = self.snapshot(fixture)
            code, frame = self.consume(fixture, summary)
            self.assertEqual(code, 0); self.assertEqual(frame['checkout_head'], HEAD)
            self.assertTrue(any(r.get('test_id') == METHOD and r.get('issue_kind') == 'expectation'
                                for r in frame['failures'][0]['records']))

    def test_existing_descriptor_reader_rejects_link_escape_and_bad_head_on_observed_input(self):
        with StandardEntryFixture() as fixture:
            fixture.run()
            for fault in ('link', 'escape', 'head'):
                with self.subTest(fault=fault):
                    summary, log, value = self.snapshot(fixture)
                    if fault == 'link':
                        log.unlink(); log.symlink_to(fixture.outside / 'forged.log')
                    elif fault == 'escape':value['checks'][0]['evidence'] = '.koe-evidence/../outside/forged.log'
                    else:value['environment']['head'] = PRIVATE
                    summary.write_text(json.dumps(value))
                    _, frame = self.consume(fixture, summary)
                    self.assertFalse(any('test_id' in r for row in frame['failures'] for r in row['records']))
                    self.assertTrue(frame['status'] == 'unavailable' or any(r['reason'] == 'LOG_PATH_REJECTED'
                                    for row in frame['failures'] for r in row['records']))


# Match the existing Swift report fixture: supported Macs run by default. Pure
# implementor checks must explicitly select the non-native classes, not an env opt-in.
@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('swift'), 'host Swift shared failure fixture requires Swift')
class NativeSharedFailureIntegrationTests(unittest.TestCase):
    def test_real_expectation_failure_then_reverted_source_same_standard_entry(self):
        type(self).last_pair_evidence = None
        self.assertEqual(sys.platform, 'darwin', 'native causal control requires a real macOS Swift toolchain')
        with StandardEntryFixture(native=True) as fixture:
            failed = fixture.run()
            producer = [r for r in failed['native'] if r['action'] == 'test']
            self.assertEqual(len(producer), 1)
            self.assertNotEqual(producer[0]['exit_code'], 0)
            cases = producer[0]['cases']
            witness = [c for c in cases if c['classname'].startswith('SharedFailureTests.') and METHOD in c['name']]
            self.assertEqual(len(witness), 1, 'real compile/discovery must reach the named case; import/setup/zero-match is not proof')
            self.assertTrue(witness[0]['failed']); self.assertFalse(witness[0]['skipped'])
            self.assertRegex(producer[0]['raw'], r'Test standardSharedFailure\(\) started\.')
            self.assertEqual(failed['process'].returncode, 1)
            self.assertIn('PASS: cli-macos-tests', failed['process'].stdout)
            self.assertEqual([t['exit_code'] for t in failed['timing'] if t['stage'] == 'test'],
                             [producer[0]['exit_code'], 0])
            SharedFailureSummaryTests().assert_safe(failed)
            fixture.write_expectation(True)  # Only false -> true changes in the same package.
            passed = fixture.run()
            producer = [r for r in passed['native'] if r['action'] == 'test']
            self.assertEqual(len(producer), 1); self.assertEqual(producer[0]['exit_code'], 0)
            witness = [c for c in producer[0]['cases'] if c['classname'].startswith('SharedFailureTests.') and METHOD in c['name']]
            self.assertEqual(len(witness), 1); self.assertFalse(witness[0]['failed'] or witness[0]['skipped'])
            self.assertEqual(passed['process'].returncode, 0)
            self.assertEqual(passed['frames'], [])
            self.assertEqual([t['exit_code'] for t in passed['timing'] if t['stage'] == 'test'], [0, 0])
            type(self).last_pair_evidence = dict(metadata=fixture.actual_native_metadata,
                real_failed_method_witness=True, real_reverted_method_witness=True,
                failed_shell_exit=failed['process'].returncode, passed_shell_exit=passed['process'].returncode,
                bounded_failure_summaries=len(failed['frames']), native_scope='shared producer only')
            # Assert the new behavior after both real phases so the RED run also
            # executes the reverted positive control. No setup/import substitute.
            self.assertEqual(len(failed['frames']), 1, 'actual Swift failure must be diagnosed before overwrite')
            frame = failed['frames'][0]
            self.assertEqual(frame['checkout_head'], fixture.head)
            self.assertTrue(any(r.get('test_id') == METHOD and r.get('issue_kind') == 'expectation'
                                for row in frame['failures'] if row['check'] == 'koekit-tests' for r in row['records']))


if __name__ == '__main__':
    unittest.main()
