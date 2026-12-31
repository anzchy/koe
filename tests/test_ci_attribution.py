"""Frozen-wire consumer/runner controls. All private fixture values are synthetic.

File/CLI tests use the actual consumer and actual descriptor operations. Synthetic
Swift output is explicitly transport coverage, not producer/native calibration.
"""
import contextlib
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import shlex
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'tools/ci'), str(ROOT / 'tests')]
import ci_attribution as consumer
import realclock_observation as original
import run_timer_diagnostics as runner
from test_realclock_observation import RealClockRoundCase, window as old_window, HEAD, SOURCE
from test_timer_diagnostics_ci import output, xml, INVENTORY, METHODS, FILES, PREPARED

SYNTHETIC_NONCE = '1' * 32
SYNTHETIC_SID = 31415
SYNTHETIC_PID = 27182  # deliberately different from SID/driver
CANARY = 'SYNTHETIC_PRIVATE_ATTRIBUTION_CANARY'


def original_data(outcome='watchdog', *, reordered=False):
    body = json.dumps(old_window(outcome), sort_keys=reordered, separators=(', ', ': ') if reordered else (',', ':')).encode()
    log = b'\nKOE_REALCLOCK_WINDOW ' + body + b'\n'
    return body, log, original.project(log, HEAD, SOURCE)


def private_data(body, outcome='watchdog'):
    # Independent finite fixture: arithmetic expectations below use explicit
    # bounds/bytes; no copied Swift queue, capture or counter algorithm.
    records = [dict(label='txn_before', kind='sync', begin=1800, end=8000, acquired=None, stamp=None, rightCensored=False),
               dict(label='recorder_sleep', kind='recorder', begin=2200, end=5000, acquired=2500, stamp=2600, rightCensored=False)]
    aggregates = [dict(label=label, requests=1 if label in ('txn_before','recorder_sleep') else 0,
                       begins=1 if label in ('txn_before','recorder_sleep') else 0,
                       finishes=1 if label in ('txn_before','recorder_sleep') else 0, lost=0,
                       intersecting=1 if label in ('txn_before','recorder_sleep') else 0,
                       selected=1 if label in ('txn_before','recorder_sleep') else 0,
                       omitted=0, openAtCutoff=0) for label in consumer.LABELS]
    return dict(schema=1, nonce=SYNTHETIC_NONCE, writerPID=SYNTHETIC_PID, writerSessionID=SYNTHETIC_SID,
                windowSha256=hashlib.sha256(body).hexdigest(), outcome=outcome, clock='mach_continuous_time',
                timebase=dict(numer=1000, denom=1), window=dict(armLo=2000, armHi=2100, cutoff=12000),
                initialization=dict(gateBegin=1000, gateReady=1100, begin=1200, ready=1300,
                                    coverage='first_selected_call_earlier_work_unknown'),
                counts=dict(requested=2, stored=2, finished=2, lockDropped=0, fullDropped=0, finishDropped=0,
                            afterFreeze=0, clockFailures=0, activeAtCutoff=0, omitted=0, openAtCutoff=0,
                            unstartedReservations=0, selectedRecords=2, counterOverflow=False),
                observer=dict(calls=9, totalTicks=900, meaning=consumer.MEANING),capture='available',flags=[],aggregates=aggregates,records=records)


def partial_data(body, outcome='passed'):
    value = private_data(body, outcome)
    value['records'][0].update(end=None, rightCensored=True)
    value['counts'].update(openAtCutoff=1, finished=1)
    value['aggregates'][0].update(openAtCutoff=1, finishes=0)
    value.update(capture='partial', flags=['OPEN_AT_CUTOFF'])
    return value


def honest_no_arm(body, outcome='passed'):
    value = partial_data(body, outcome)
    value['window'].update(armLo=None, armHi=None)
    value['counts'].update(lockDropped=1, unstartedReservations=1, stored=3)
    value.update(capture='unavailable', flags=['ARM_UNAVAILABLE','LOCK_DROP','OPEN_AT_CUTOFF','UNSTARTED_RESERVATION','ORDER_UNAVAILABLE'])
    return value


class SidecarCase(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='ci60-consumer-synthetic-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.directory = self.root / 'round'; self.directory.mkdir(mode=0o700)
        self.path = self.directory / consumer.NAME
        self.body, self.log, self.envelope = original_data()

    def save(self, value=None, raw=None):
        if self.path.exists() or self.path.is_symlink(): self.path.unlink()
        data = json.dumps(private_data(self.body) if value is None else value, separators=(',', ':')).encode() if raw is None else raw
        fd = os.open(self.path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'wb') as stream: stream.write(data)

    def read(self, **changes):
        options = dict(nonce=SYNTHETIC_NONCE, expected_session=SYNTHETIC_SID, raw_window_log=self.log,
                       original_envelope=self.envelope, cleanup_complete=True)
        options.update(changes)
        value = consumer.read(self.directory, **options)
        consumer.validate_public(value)
        text = json.dumps(value)
        self.assertFalse(any(token in text for token in ('nonce','writerPID','writerSessionID','windowSha256','gateBegin','armLo',SYNTHETIC_NONCE,CANARY,str(self.root))))
        return value


class AttributionFileTests(SidecarCase):
    def test_actual_read_binds_raw_window_and_session_not_helper_pid(self):
        self.save()
        value = self.read()
        self.assertEqual((value['status'], value['reason'], value['outcome'], value['interpretation']), ('available','NONE','watchdog','SELECTED_OVERLAP'))
        self.assertEqual(value['window'], dict(durationUs=10000, armUncertaintyUs=100))
        self.assertEqual(value['records'][0]['beginUs'], 0)
        self.assertTrue(value['records'][0]['leftCensored'])
        self.assertEqual(value['records'][0]['endUs'], 6000)
        self.assertEqual(value['records'][1]['acquiredUs'], 500)
        self.assertEqual(SYNTHETIC_PID == SYNTHETIC_SID, False)

    def test_integer_timebase_conversion_has_independent_exact_expectation(self):
        value = private_data(self.body); value['timebase'] = dict(numer=125,denom=3)
        self.save(value)
        result = self.read()
        self.assertEqual(result['window'], dict(durationUs=416,armUncertaintyUs=4))
        self.assertEqual(result['records'][0]['endUs'], 250)
        self.assertEqual(result['observer']['totalUs'], 37)

    def test_whitespace_and_key_order_are_hashed_as_actual_bytes(self):
        body, log, envelope = original_data(reordered=True)
        self.assertNotEqual(body, self.body)
        self.save(private_data(body))
        self.assertEqual(self.read(raw_window_log=log,original_envelope=envelope)['status'],'available')
        self.save(private_data(self.body))
        self.assertEqual(self.read(raw_window_log=log,original_envelope=envelope)['reason'],'BINDING_MISMATCH')

    def test_prefix_lf_dict_redump_and_outcome_cannot_replace_byte_binding(self):
        for digest in (hashlib.sha256(self.log).hexdigest(), hashlib.sha256(json.dumps(old_window(),sort_keys=True).encode()).hexdigest()):
            value=private_data(self.body);value['windowSha256']=digest;self.save(value)
            self.assertEqual(self.read()['reason'],'BINDING_MISMATCH')
        value=private_data(self.body);value['outcome']='passed';self.save(value)
        self.assertEqual(self.read()['reason'],'BINDING_MISMATCH')

    def test_wrong_nonce_sid_and_bad_original_are_safe_unavailable(self):
        self.save()
        for changes in (dict(nonce='2'*32),dict(expected_session=SYNTHETIC_SID+1),dict(expected_session=None),
                        dict(expected_session=True),dict(raw_window_log=self.log+self.log),dict(raw_window_log=b'')):
            with self.subTest(fields=list(changes)):
                self.assertEqual(self.read(**changes)['status'],'unavailable')

    def test_cleanup_unknown_never_reads_even_an_existing_sidecar(self):
        self.save()
        with mock.patch.object(consumer,'_read_sidecar',side_effect=AssertionError('must not read')) as reader:
            value=self.read(cleanup_complete=False)
        reader.assert_not_called()
        self.assertEqual(value['reason'],'UNSAFE_FILE')

    def test_missing_file_does_not_reuse_another_round(self):
        old=self.root/'old';old.mkdir(mode=0o700)
        (old/consumer.NAME).write_text('{}')
        self.assertEqual(self.read()['reason'],'MISSING')
        self.assertFalse(self.path.exists())

    def test_actual_link_hardlink_directory_fifo_and_mode_are_refused(self):
        outside=self.root/'outside';outside.write_bytes(b'SYNTHETIC');before=outside.read_bytes()
        self.path.symlink_to(outside)
        self.assertEqual(self.read()['reason'],'UNSAFE_FILE');self.path.unlink()
        os.link(outside,self.path)
        self.assertEqual(self.read()['reason'],'UNSAFE_FILE');self.path.unlink()
        self.path.mkdir()
        self.assertEqual(self.read()['reason'],'UNSAFE_FILE');self.path.rmdir()
        os.mkfifo(self.path,0o600)
        self.assertEqual(self.read()['reason'],'UNSAFE_FILE');self.path.unlink()
        self.save();self.path.chmod(0o644)
        self.assertEqual(self.read()['reason'],'UNSAFE_FILE')
        self.assertEqual(outside.read_bytes(),before)

    def test_private_directory_alias_mode_and_conflicting_file_are_refused(self):
        self.save()
        alias=self.root/'alias';alias.symlink_to(self.directory,target_is_directory=True)
        value=consumer.read(alias,nonce=SYNTHETIC_NONCE,expected_session=SYNTHETIC_SID,raw_window_log=self.log,original_envelope=self.envelope,cleanup_complete=True)
        self.assertEqual(value['reason'],'UNSAFE_FILE')
        conflict=self.directory/(consumer.NAME+'.copy');conflict.write_text('SYNTHETIC')
        self.assertEqual(self.read()['reason'],'UNSAFE_FILE');conflict.unlink()
        self.directory.chmod(0o755)
        self.assertEqual(self.read()['reason'],'UNSAFE_FILE')

    def test_empty_oversized_partial_utf8_and_duplicate_keys_are_unavailable(self):
        raws=[b'',b'x'*65537,b'{',b'\xff',json.dumps(private_data(self.body)).encode().replace(b'"schema": 1',b'"schema": 1,"schema": 1')]
        for raw in raws:
            self.save(raw=raw)
            self.assertEqual(self.read()['status'],'unavailable')

    def test_wrong_owner_stat_is_refused_without_privileged_chown(self):
        self.save();real_stat=os.fstat
        def owner(fd):
            value=real_stat(fd)
            if not stat.S_ISREG(value.st_mode):return value
            return SimpleNamespace(**{name:getattr(value,name) for name in ('st_mode','st_dev','st_ino','st_nlink','st_size','st_mtime_ns','st_ctime_ns')},st_uid=value.st_uid+1)
        with mock.patch.object(consumer.os,'fstat',side_effect=owner):
            self.assertEqual(self.read()['reason'],'UNSAFE_FILE')

    def test_read_before_after_change_is_detected(self):
        self.save();real_read=os.read;changed=[]
        def mutate(fd,size):
            data=real_read(fd,size)
            if not changed:
                changed.append(True)
                with self.path.open('ab') as stream:stream.write(b' ')
            return data
        with mock.patch.object(consumer.os,'read',side_effect=mutate):
            self.assertEqual(self.read()['reason'],'UNSAFE_FILE')


class AttributionSemanticTests(SidecarCase):
    def test_honest_arm_unavailable_lock_drop_open_unstarted_is_not_invalid(self):
        body,log,envelope=original_data('passed')
        self.save(honest_no_arm(body,'passed'))
        value=self.read(raw_window_log=log,original_envelope=envelope)
        self.assertEqual((value['status'],value['reason'],value['interpretation']),('unavailable','CAPTURE_UNAVAILABLE','NOT_REPRODUCED'))
        self.assertIsNone(value['window']);self.assertIsNone(value['counters']);self.assertEqual(value['records'],[])

    def test_general_valid_arm_is_not_assumed_to_always_drop(self):
        self.save()
        self.assertEqual(self.read()['status'],'available')

    def test_open_is_honest_partial_and_does_not_hide_original_failure(self):
        value=partial_data(self.body,'watchdog');self.save(value)
        result=self.read()
        self.assertEqual((result['status'],result['reason'],result['interpretation']),('partial','PARTIAL_CAPTURE','INCOMPLETE'))
        row=result['records'][0]
        self.assertIsNone(row['endUs']);self.assertTrue(row['rightCensored'])
        self.assertEqual(row['observedThroughUs'],10000)

    def test_unstarted_reservation_can_be_partial_without_open_record(self):
        value=private_data(self.body);value['counts'].update(stored=3,unstartedReservations=1)
        value.update(capture='partial',flags=['UNSTARTED_RESERVATION']);self.save(value)
        self.assertEqual(self.read()['status'],'partial')

    def test_marker_clipping_is_explicit_and_not_missing_zero(self):
        value=private_data(self.body)
        value['records'][1].update(begin=1500,acquired=1600,stamp=1700,end=3000)
        self.save(value);row=self.read()['records'][1]
        self.assertEqual((row['beginUs'],row['acquiredUs'],row['stampUs']),(0,0,0))
        self.assertTrue(row['leftCensored'] and row['acquiredCensored'] and row['stampCensored'])

    def test_reservation_order_is_not_falsely_required_to_be_timestamp_sorted(self):
        value=private_data(self.body);value['records'].reverse();self.save(value)
        self.assertEqual(self.read()['status'],'available')

    def test_atomic_totals_are_not_forced_into_unpromised_exact_equalities(self):
        value=private_data(self.body);value['counts'].update(requested=17,finished=23,afterFreeze=7)
        value['observer'].update(calls=99,totalTicks=17000);self.save(value)
        result=self.read()
        self.assertEqual(result['status'],'available')
        self.assertEqual(result['observer']['totalUs'],17000)  # may exceed window; sum, not union/CPU

    def test_failed_window_with_only_point_labels_is_unexplained_not_not_reproduced(self):
        value=private_data(self.body);value['records']=[dict(label='sampler_pulse',kind='point',begin=5000,end=5000,acquired=None,stamp=None,rightCensored=False)]
        value['counts'].update(stored=1,selectedRecords=1)
        for row in value['aggregates']:
            row.update(intersecting=1 if row['label']=='sampler_pulse' else 0,selected=1 if row['label']=='sampler_pulse' else 0)
        self.save(value)
        self.assertEqual(self.read()['interpretation'],'UNEXPLAINED_UNOBSERVED_PATH')

    def test_bad_order_clock_counter_range_and_flag_claims_fail_closed(self):
        variants=[]
        for path,replacement in [(['timebase','denom'],0),(['clock'],'unsupported'),(['counts','requested'],True),
                                  (['counts','requested'],-1),(['counts','stored'],2049),(['records',0,'end'],13000),
                                  (['records',1,'stamp'],2000),(['records',0,'rightCensored'],True),(['capture'],'partial'),
                                  (['counts','counterOverflow'],0),(['initialization','coverage'],CANARY)]:
            value=private_data(self.body);node=value
            for key in path[:-1]:node=node[key]
            node[path[-1]]=replacement;variants.append(value)
        value=private_data(self.body);value['flags']=['LOCK_DROP','LOCK_DROP'];variants.append(value)
        value=private_data(self.body);value['raw']=CANARY;variants.append(value)
        value=private_data(self.body);del value['records'][0]['acquired'];variants.append(value)
        for value in variants:
            self.save(value);self.assertEqual(self.read()['status'],'unavailable')

    def test_large_public_counter_or_time_never_saturates_to_an_exact_claim(self):
        value=private_data(self.body);value['counts']['requested']=1000001;self.save(value)
        self.assertEqual(self.read()['reason'],'OVERFLOW')
        value=private_data(self.body);value['window']['cutoff']=10**15;self.save(value)
        self.assertEqual(self.read()['reason'],'OVERFLOW')

    def test_every_nested_object_is_closed_and_required(self):
        paths=[(),('timebase',),('window',),('initialization',),('counts',),('observer',),('aggregates',0),('records',0)]
        for path in paths:
            for missing in (False,True):
                value=private_data(self.body);node=value
                for key in path:node=node[key]
                if missing:del node[next(iter(node))]
                else:node['private_raw']=CANARY
                self.save(value)
                self.assertEqual(self.read()['status'],'unavailable')

    def test_snapshot_unavailable_null_counts_are_legal_not_fake_zero(self):
        value=private_data(self.body)
        value['window'].update(armLo=None,armHi=None)
        value['counts'].update(stored=None,omitted=None,openAtCutoff=None,unstartedReservations=None,selectedRecords=0)
        value['records']=[]
        for row in value['aggregates']:row.update(intersecting=None,selected=0,omitted=None,openAtCutoff=None)
        value.update(capture='unavailable',flags=['SNAPSHOT_UNAVAILABLE','ARM_UNAVAILABLE','ORDER_UNAVAILABLE'])
        self.save(value)
        self.assertEqual(self.read()['reason'],'CAPTURE_UNAVAILABLE')

    def test_honestly_reported_bad_order_and_clock_failure_remain_unavailable(self):
        value=private_data(self.body);value['window']['armHi']=13000
        value.update(capture='unavailable',flags=['ORDER_UNAVAILABLE']);self.save(value)
        self.assertEqual(self.read()['reason'],'ORDER')
        value=private_data(self.body);value['counts']['clockFailures']=1
        value.update(capture='unavailable',flags=['CLOCK_FAILURE']);self.save(value)
        self.assertEqual(self.read()['reason'],'CAPTURE_UNAVAILABLE')

    def test_public_envelope_is_closed_and_censoring_and_interpretation_are_checked(self):
        self.save();valid=self.read()
        variants=[]
        for mutate in [lambda v:v.update(raw=CANARY),lambda v:v.update(cause='SOLVED'),
                       lambda v:v['records'][0].update(stampUs=0,stampCensored=True,acquiredUs=None,acquiredCensored=None),
                       lambda v:v.update(interpretation='NOT_REPRODUCED'),lambda v:v['counters'].update(requested=True)]:
            value=copy.deepcopy(valid);mutate(value);variants.append(value)
        for value in variants:
            with self.assertRaises(consumer.Invalid):consumer.validate_public(value)


class AttributionRunnerTests(RealClockRoundCase):
    def document5(self, row):
        value=self.document4(copy.deepcopy(row));value['schema']=5
        for item in value['rounds']:
            item.setdefault('attribution',consumer.unavailable('MISSING',consumer.original_outcome(item['realclock'])))
        return value

    def cli(self, value, *, workflow=False, require=None):
        with tempfile.TemporaryDirectory() as temp:
            folder=Path(temp).resolve();(folder/runner.REPORT_NAME).write_text(json.dumps(value,sort_keys=True,indent=1)+'\n')
            if workflow:
                config=json.loads((ROOT/'.github/workflows/koe-timer-diagnostics.yml').read_text())
                command=shlex.split(next(s['run'] for s in config['jobs']['timer-diagnostics']['steps'] if s.get('id')=='safe'))
                argv=command[command.index('tools/ci/run_timer_diagnostics.py')+1:]
                argv[argv.index('--output')+1]=str(folder)
                argv=[HEAD if x=='$GITHUB_SHA' else SOURCE if x=='$SOURCE_HEAD' else x for x in argv]
            else:
                argv=['validate','--output',str(folder),'--expected-head',HEAD,'--source-head',SOURCE]
                if require is not None:argv+=['--require-version',str(require)]
            with contextlib.redirect_stdout(io.StringIO()) as out,contextlib.redirect_stderr(io.StringIO()) as err:
                code=runner.main(argv)
            self.assertFalse(CANARY in out.getvalue()+err.getvalue() or 'Traceback' in err.getvalue())
            return code

    def test_schema_choices_defaults_and_actual_workflow_require5(self):
        v4=self.document4(self.round4());v5=self.document5(self.round4())
        self.assertEqual(self.cli(v4,require=4),0)
        self.assertEqual(self.cli(v4,workflow=True),1)
        self.assertEqual(self.cli(v5,require=5),0)
        self.assertEqual(self.cli(v5,workflow=True),0)
        legacy=self.document(self.read());legacy.update(checkoutHead=HEAD,sourceHead=SOURCE)
        self.assertEqual(self.cli(legacy,require=3),0);self.assertEqual(self.cli(legacy,workflow=True),1)

    def test_missing_envelope_or_stripped_schema_downgrade_cannot_pass_workflow(self):
        value=self.document5(self.round4());del value['rounds'][0]['attribution']
        self.assertEqual(self.cli(value,workflow=True),1)
        value=self.document5(self.round4());value['schema']=4
        for row in value['rounds']:del row['attribution']
        self.assertEqual(self.cli(value,require=4),0)
        self.assertEqual(self.cli(value,workflow=True),1)

    def test_partial_envelope_does_not_add_an_all_spans_closed_business_gate(self):
        row=self.round4();body,_,_=original_data('passed')
        row['attribution']=consumer.project(partial_data(body,'passed'),'passed')
        value=self.document5(row)
        self.assertEqual(value['rounds'][0]['attribution']['status'],'partial')
        self.assertTrue(runner.row_passed(row));self.assertTrue(row['passed'])
        runner.check_report(value,METHODS,FILES)
        self.assertEqual(self.cli(value,workflow=True),0)

    def test_failed_original_and_later_load_failure_are_never_fixed_by_attribution(self):
        row=self.round4();row.update(exitCode=1,passed=False,reason='TESTS_FAILED')
        row['attribution']=consumer.unavailable('CAPTURE_UNAVAILABLE','passed')
        value=self.document5(row)
        self.assertEqual(value['rounds'][0]['attribution']['reason'],'CAPTURE_UNAVAILABLE')
        self.assertFalse(runner.row_passed(row))
        self.assertEqual(row['attribution']['interpretation'],'NOT_REPRODUCED')  # THAT earlier realClock only
        runner.check_report(value,METHODS,FILES)
        self.assertEqual(self.cli(value,workflow=True),0)  # safe failure artifact, not functional green

    def test_raw_window_outcome_and_public_outcome_cannot_disagree(self):
        value=self.document5(self.round4());value['rounds'][0]['attribution']=consumer.unavailable('MISSING','watchdog')
        self.assertEqual(self.cli(value,workflow=True),1)

    def test_round_environment_filters_nonce_and_arbitrary_caller_data(self):
        dirty={'PATH':'/usr/bin:/bin','SDKROOT':'/SYNTHETIC','GITHUB_TOKEN':CANARY,consumer.NONCE_KEY:'2'*32,'UNKNOWN':CANARY}
        env=runner.round_environment(dirty,Path('/synthetic-round'),attribution_nonce=SYNTHETIC_NONCE)
        self.assertEqual(env[consumer.NONCE_KEY],SYNTHETIC_NONCE)
        self.assertNotIn('GITHUB_TOKEN',env);self.assertNotIn('UNKNOWN',env)
        self.assertEqual(set(runner.round_environment({'PATH':'x'},Path('/x'))),{'PATH','TMPDIR','KOE_TIMER_DIAGNOSTIC_SECONDS'})

    def test_real_launch_callback_retains_sid_while_helper_pid_is_different(self):
        child='import os;print(str(os.getpid())+" "+str(os.getsid(0)))'
        driver='import subprocess,sys;sys.stdout.write(subprocess.check_output([sys.executable,"-c",'+repr(child)+']).decode())'
        with tempfile.TemporaryDirectory() as temp:
            directory=Path(temp).resolve();seen=[]
            result=runner.execute([sys.executable,'-c',driver],cwd=ROOT,env={'PATH':os.defpath},directory=directory,deadline=10,on_launch=seen.append)
            pid,sid=map(int,(directory/'stdout').read_text().split())
        self.assertEqual(len(seen),1);self.assertTrue(sid==seen[0]);self.assertFalse(pid==sid)
        self.assertEqual((result.code,result.cleanup.surviving,result.cleanup.verified),(0,0,True))

    def test_launch_observer_error_does_not_overwrite_real_exit(self):
        def fail(_):raise ValueError(CANARY)
        with tempfile.TemporaryDirectory() as temp:
            result=runner.execute([sys.executable,'-c','raise SystemExit(7)'],cwd=ROOT,env={'PATH':os.defpath},directory=Path(temp).resolve(),deadline=10,on_launch=fail)
        self.assertEqual(result.code,7);self.assertTrue(result.cleanup.verified)


class AttributionSessionTests(unittest.TestCase):
    def run_session(self, modes, *, attribution_mode=True, interrupt_at=None):
        seen=[];read_after=[];state={'complete':False};actual_reader=consumer._read_sidecar;actual_round_reader=runner.read_round
        def prepare(session):
            session.report.update(dict(PREPARED,checkoutHead=HEAD),prepareSteps=7,prepareStepsCleaned=7,inventory=len(INVENTORY))
            session.scratch=scratch;session.inventory=INVENTORY
            session.env={'PATH':os.defpath,'SDKROOT':'/SYNTHETIC_SDK'}
            if attribution_mode:session.env.update(UNKNOWN_CALLER_KEY=CANARY,**{consumer.NONCE_KEY:'9'*32})
            session.test=['SYNTHETIC_SWIFT_NOT_EXECUTED']
        def execute(argv,*,directory,env,on_launch=None,**kwargs):
            state['complete']=False;index=len(seen)+1
            seen.append(dict(env=env,has_callback=on_launch is not None))
            if on_launch is not None:on_launch(SYNTHETIC_SID)
            if index==interrupt_at:raise KeyboardInterrupt()
            mode=modes[index-1];outcome='watchdog' if mode=='realclock_failure' else 'passed'
            body,log,_=original_data(outcome)
            text=output(failed=mode in ('realclock_failure','load_failure')).encode()+log
            (directory/'stdout').write_bytes(text);(directory/'stderr').write_bytes(b'')
            Path(argv[argv.index('--xunit-output')+1]).write_text(xml())
            if attribution_mode and mode!='missing':
                value=(honest_no_arm(body,outcome) if mode=='no_arm' else partial_data(body,outcome) if mode=='partial' else private_data(body,outcome))
                value['nonce']=env[consumer.NONCE_KEY]
                if mode=='foreign_sid':value['writerSessionID']=SYNTHETIC_SID+1
                path=Path(env['TMPDIR'])/consumer.NAME
                fd=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600)
                with os.fdopen(fd,'wb') as stream:stream.write(json.dumps(value).encode())
            state['complete']=True
            cleanup=runner.Cleanup(None,None,False) if mode=='cleanup_unknown' else runner.Cleanup(0,0,True)
            return runner.Outcome(1 if mode in ('realclock_failure','load_failure') else 0,'NONE',0,cleanup)
        def read(directory):
            self.assertTrue(state['complete'])
            read_after.append(True)
            return actual_reader(directory)
        def round_reader(*args,**kwargs):
            # Existing shared-summary transport has its own retained controls;
            # keep synthetic failed runs inside this owned sandbox. All actual
            # attribution/read_round/canonical gates below still execute.
            kwargs['summarise']=lambda *_:dict(available=False,truncated=False,records=[])
            return actual_round_reader(*args,**kwargs)
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(runner.Session,'prepare',prepare), \
                mock.patch.object(runner,'execute',execute), mock.patch.object(consumer,'_read_sidecar',side_effect=read), \
                mock.patch.object(runner,'read_round',side_effect=round_reader), \
                mock.patch.object(runner.secrets,'token_hex',side_effect=['a'*32,'b'*32,'c'*32]), \
                contextlib.redirect_stdout(io.StringIO()):
            root=Path(temp).resolve();folder=root/'safe';folder.mkdir();scratch=root/'scratch';scratch.mkdir()
            session=runner.Session(ROOT,folder,target=False,expected_head=HEAD,source_head=SOURCE,report_version=5 if attribution_mode else 4)
            code=session.run()
            value=runner.validate(ROOT,folder,HEAD,SOURCE,require_version=5 if attribution_mode else 4)
            self.assertEqual([p.name for p in folder.iterdir()],[runner.REPORT_NAME])
        self.assertFalse(CANARY in json.dumps(value) or SYNTHETIC_NONCE in json.dumps(value))
        return code,value,seen,read_after

    def test_real_round_path_generates_fresh_filtered_nonce_and_reads_after_cleanup(self):
        code,value,seen,reads=self.run_session(['available']*3)
        self.assertEqual((code,value['schema'],value['status']),(0,5,'ALL_ROUNDS_PASSED'))
        self.assertEqual(len(reads),3)
        self.assertEqual(len({item['env'][consumer.NONCE_KEY] for item in seen}),3)
        self.assertTrue(all(item['has_callback'] for item in seen))
        self.assertTrue(all('UNKNOWN_CALLER_KEY' not in item['env'] for item in seen))
        self.assertTrue(all(row['attribution']['status']=='available' for row in value['rounds']))

    def test_legal_unavailable_partial_missing_capture_preserves_functional_pass(self):
        code,value,_,_=self.run_session(['no_arm','partial','missing'])
        self.assertEqual((code,value['status']),(0,'ALL_ROUNDS_PASSED'))
        self.assertEqual([row['attribution']['status'] for row in value['rounds']],['unavailable','partial','unavailable'])
        self.assertTrue(all(row['passed'] for row in value['rounds']))
        self.assertTrue(all(row['attribution']['interpretation']=='NOT_REPRODUCED' for row in value['rounds']))

    def test_foreign_session_is_never_available_even_when_functional_tests_pass(self):
        code,value,_,_=self.run_session(['available','foreign_sid','available'])
        self.assertEqual(code,0)
        self.assertEqual(value['rounds'][1]['attribution']['reason'],'BINDING_MISMATCH')

    def test_original_failure_and_separate_load_failure_keep_nonzero_exit(self):
        for mode,interpretation in [('realclock_failure','SELECTED_OVERLAP'),('load_failure','NOT_REPRODUCED')]:
            with self.subTest(mode=mode):
                code,value,_,_=self.run_session(['available',mode,'available'])
                self.assertEqual((code,value['status']),(1,'ROUND_FAILED'))
                row=value['rounds'][1]
                self.assertEqual((row['exitCode'],row['reason'],row['passed']),(1,'TESTS_FAILED',False))
                self.assertEqual(row['attribution']['interpretation'],interpretation)

    def test_unknown_cleanup_blocks_private_read_and_stops_later_round(self):
        code,value,seen,reads=self.run_session(['available','cleanup_unknown','available'])
        self.assertEqual((code,len(seen),len(reads)),(1,2,1))
        self.assertEqual(value['rounds'][1]['attribution']['reason'],'UNSAFE_FILE')
        self.assertFalse(value['rounds'][2]['started'])

    def test_partial_interruption_keeps_earlier_round_and_honest_missing_envelope(self):
        code,value,seen,reads=self.run_session(['available'],interrupt_at=2)
        self.assertEqual((code,value['setupReason'],len(seen),len(reads)),(78,'INTERRUPTED',2,1))
        self.assertTrue(value['rounds'][0]['passed'])
        self.assertEqual(value['rounds'][0]['attribution']['status'],'available')
        self.assertFalse(value['rounds'][1]['passed'])
        self.assertEqual(value['rounds'][1]['attribution']['status'],'unavailable')
        self.assertFalse(value['rounds'][2]['started'])

    def test_legacy4_execute_has_no_callback_nonce_or_attribution_field(self):
        code,value,seen,reads=self.run_session(['available']*3,attribution_mode=False)
        self.assertEqual((code,value['schema'],len(reads)),(0,4,0))
        self.assertTrue(all(not item['has_callback'] for item in seen))
        self.assertTrue(all(consumer.NONCE_KEY not in item['env'] for item in seen))
        self.assertTrue(all('attribution' not in row for row in value['rounds']))

    def test_cli_attribution_is_explicit_and_normal_run_stays4(self):
        def prepare(session):
            session.report.update(dict(PREPARED,checkoutHead=HEAD),prepareSteps=1,prepareStepsCleaned=1)
            raise runner.SetupFailure('KOEKIT_BUILD')
        with tempfile.TemporaryDirectory() as temp,mock.patch.object(runner.Session,'prepare',prepare),contextlib.redirect_stdout(io.StringIO()):
            for flag,version in [([],4),(['--attribution'],5)]:
                folder=Path(temp).resolve()/str(version)
                code=runner.main(['run','--local','--output',str(folder),'--expected-head',HEAD,'--source-head',SOURCE,*flag])
                value=runner.validate(ROOT,folder,HEAD,SOURCE,require_version=version)
                self.assertEqual((code,value['schema']),(78,version))


if __name__=='__main__':
    unittest.main()
