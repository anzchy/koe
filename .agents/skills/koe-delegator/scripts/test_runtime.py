import concurrent.futures
import contextlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).with_name('runtime.py')
spec = importlib.util.spec_from_file_location('runtime', SCRIPT)
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
SCOPE = dict(repo='anzchy/getseed-app', spec=26, issues=[27], integration_branch='spec/retro', default_branch='master')
AUTH = dict(merge_spec=True, close_tasks=True, merge_default=False, device=False)

class Runtime(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.store = m.RunStore(Path(self.temp.name)/'state')
        self.store.initialize('retro', SCOPE, AUTH)
        self.store.register_task('task27', {'issue':27, 'attempt':'r1', 'head':'a'*40})
    def action(self, key='verify', kind='verify', **kwargs):
        return dict(id=key, task_id='task27', kind=kind, payload={}, **kwargs)
    def event(self, key='done'):
        return dict(id=key, task_id='task27', attempt='r1', head='a'*40)
    def accept(self, *actions):
        return self.store.accept_event(self.event(), list(actions or [self.action()]))
    def test_task_update_is_cas_and_does_not_change_identity(self):
        revision=self.store.load()['revision']
        self.store.update_task('task27',{'pr':24,'status':'ready'},expected_revision=revision)
        self.assertEqual(self.store.load()['tasks']['task27']['pr'],24)
        with self.assertRaises(m.StateError):self.store.update_task('task27',{'status':'working'},expected_revision=revision)
        for key in ['head','base','source','issue','attempt']:
            with self.assertRaises(m.StateError):self.store.update_task('task27',{key:'changed'})
    def test_required_ci_is_mutable_with_cas_and_exact_names(self):
        revision=self.store.load()['revision']
        updated=self.store.update_task('task27',{'required_ci':['KoeKit tests','Probe build']},expected_revision=revision)
        self.assertEqual(updated['required_ci'],['KoeKit tests','Probe build'])
        self.assertEqual(self.store.load()['tasks']['task27']['required_ci'],updated['required_ci'])
        with self.assertRaises(m.StateError):self.store.update_task('task27',{'required_ci':['other']},expected_revision=revision)
    def test_required_ci_rejects_invalid_lists_without_mutation(self):
        before=self.store.load()
        for value in [True, False, None, '', [], [''], [' '], [True], [1], [['nested']], ['unit','unit']]:
            with self.subTest(value=value):
                with self.assertRaises(m.StateError):self.store.update_task('task27',{'required_ci':value})
                self.assertEqual(self.store.load(),before)
    def test_status_is_canonical_and_phase_is_not_mutable(self):
        self.store.update_task('task27',{'status':'ready'})
        self.assertEqual(self.store.load()['tasks']['task27']['status'],'ready')
        with self.assertRaises(m.StateError):self.store.update_task('task27',{'phase':'completed'})
    def test_sent_dispatch_configuration_cannot_be_rewritten(self):
        self.store.update_task('task27',{'dispatch':{'pane':'w2:p1'}})
        self.accept(self.action('send','dispatch'))
        self.store.claim('send','one')
        with self.assertRaises(m.StateError):self.store.update_task('task27',{'dispatch':{'pane':'w3:p1'}})
        self.store.complete('send','one',{'queued':True})
        with self.assertRaises(m.StateError):self.store.update_task('task27',{'dispatch':{'pane':'w3:p1'}})
    def test_dispatch_cannot_override_frozen_head(self):
        with self.assertRaises(m.StateError):self.store.update_task('task27',{'dispatch':{'head':'b'*40}})
    def test_completion_retry_is_idempotent_only_for_same_owner_and_result(self):
        self.accept();self.store.claim('verify','one');first=self.store.complete('verify','one',{'exit_code':0})
        revision=self.store.load()['revision']
        self.assertEqual(self.store.complete('verify','one',{'exit_code':0}),first)
        self.assertEqual(self.store.load()['revision'],revision)
        with self.assertRaises(m.StateError):self.store.complete('verify','two',{'exit_code':0})
        with self.assertRaises(m.StateError):self.store.complete('verify','one',{'exit_code':1})
    def test_producer_event_can_enqueue_registered_audit_child_idempotently(self):
        self.store.register_task('audit27',{'issue':27,'attempt':'audit-r1','head':'a'*40})
        action=dict(id='audit-next',task_id='audit27',kind='audit',payload={})
        first=self.store.accept_event(self.event(),[action])
        self.assertTrue(first['ack_ready'])
        self.assertEqual(self.store.pending_actions()[0]['task_id'],'audit27')
        revision=self.store.load()['revision']
        self.assertTrue(self.store.accept_event(self.event(),[action])['duplicate'])
        self.assertEqual(self.store.load()['revision'],revision)
        self.assertEqual(len(self.store.pending_actions()),1)
    def test_unregistered_child_and_rebound_child_action_are_rejected(self):
        action=dict(id='audit-next',task_id='missing-child',kind='audit',payload={})
        with self.assertRaises(m.StateError):self.store.accept_event(self.event(),[action])
        self.store.register_task('audit27',{'issue':27})
        self.store.register_task('audit-other',{'issue':27})
        action['task_id']='audit27';self.store.accept_event(self.event(),[action])
        rebound=dict(action,task_id='audit-other')
        with self.assertRaises(m.StateError):self.store.accept_event(self.event(),[rebound])
        with self.assertRaises(m.StateError):self.store.accept_event(self.event('other-event'),[rebound])
        self.assertEqual(self.store.pending_actions()[0]['task_id'],'audit27')
        with self.assertRaises(m.StateError):self.store.register_task('audit27',{'issue':28})
    def test_empty_next_step_cannot_ack(self):
        with self.assertRaises(m.StateError):self.store.accept_event(self.event(),[])
    def test_recovered_action_owner_cannot_be_reused(self):
        self.accept()
        with patch.object(m.time,'time',return_value=10):self.store.claim('verify','one',1)
        with patch.object(m.time,'time',return_value=12):self.store.recover()
        with self.assertRaises(m.StateError):self.store.claim('verify','one')
        self.store.claim('verify','two')
        with self.assertRaises(m.StateError):self.store.complete('verify','one',{})
    def test_ack_has_durable_next_step_after_restart(self):
        result=self.accept()
        self.assertTrue(result['ack_ready'])
        restarted=m.RunStore(self.store.root)
        self.assertEqual([a['id'] for a in restarted.pending_actions()], ['verify'])
        self.assertEqual(restarted.load()['events']['done']['identity']['event'], self.event())
    def test_same_event_and_action_do_not_duplicate(self):
        self.accept(); revision=self.store.load()['revision']
        self.assertTrue(self.accept()['duplicate'])
        self.assertEqual(self.store.load()['revision'], revision)
        self.assertEqual(len(self.store.pending_actions()),1)
    def test_event_and_action_identity_are_immutable(self):
        self.accept()
        with self.assertRaises(m.StateError): self.accept(self.action(kind='audit'))
        with self.assertRaises(m.StateError): self.store.accept_event(dict(self.event(), head='b'*40), [])
        with self.assertRaises(m.StateError): self.store.accept_event(self.event(), [dict(self.action(), status='completed')])
    def test_atomic_failure_never_returns_ack_or_partial_actions(self):
        before=self.store.load()
        with patch.object(m.os,'replace',side_effect=OSError('injected')):
            with self.assertRaises(OSError): self.accept()
        self.assertEqual(self.store.load(),before)
        self.assertEqual(list(self.store.root.glob('.run-*')),[])
    def test_concurrent_claim_has_one_winner(self):
        self.accept()
        def claim(owner):
            try: return m.RunStore(self.store.root).claim('verify',owner)['owner']
            except m.StateError:return None
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            values=list(pool.map(claim,['one','two']))
        self.assertEqual(sum(v is not None for v in values),1)
    def test_read_only_expired_action_can_resume(self):
        self.accept()
        with patch.object(m.time,'time',return_value=10): self.store.claim('verify','one',1)
        with patch.object(m.time,'time',return_value=12): self.assertEqual(self.store.recover(),['verify'])
        self.assertEqual(self.store.pending_actions()[0]['status'],'pending')
    def test_external_effect_after_crash_requires_readback(self):
        self.accept(self.action('merge','merge'),self.action('next','schedule',depends_on=['merge']))
        marker=Path(self.temp.name)/'external-effect'
        code='''import importlib.util,os,sys\nfrom pathlib import Path\ns=importlib.util.spec_from_file_location("runtime",sys.argv[1]);m=importlib.util.module_from_spec(s);s.loader.exec_module(m)\nr=m.RunStore(Path(sys.argv[2]));m.time.time=lambda:10;r.claim("merge","worker",1)\nPath(sys.argv[3]).write_text("applied once")\nos._exit(9)'''
        p=subprocess.run([sys.executable,'-B','-c',code,str(SCRIPT),str(self.store.root),str(marker)],capture_output=True)
        self.assertEqual(p.returncode,9);self.assertTrue(marker.exists())
        with patch.object(m.time,'time',return_value=12):self.assertEqual(self.store.recover(),['merge'])
        self.assertEqual(self.store.pending_actions(),[])
        with self.assertRaises(m.StateError):self.store.claim('merge','two')
        with self.assertRaises(m.StateError):self.store.reconcile('merge','applied',{})
        self.store.reconcile('merge','applied',{'evidence':dict(action_id='merge',kind='merge',outcome='applied',source='gh',observed_at=12,attempt_number=1,definition_sha256=m.definition_digest(self.store.load()['actions']['merge']['definition']))})
        self.assertEqual([a['id'] for a in self.store.pending_actions()],['next'])
    def test_crash_before_effect_is_conservatively_uncertain(self):
        self.accept(self.action('dispatch','dispatch'))
        with patch.object(m.time,'time',return_value=10):self.store.claim('dispatch','one',1)
        with patch.object(m.time,'time',return_value=12):self.store.recover()
        self.assertEqual(self.store.load()['actions']['dispatch']['status'],'uncertain')
        self.store.reconcile('dispatch','not_applied',{'evidence':dict(action_id='dispatch',kind='dispatch',outcome='not_applied',source='herdr',observed_at=12,attempt_number=1,definition_sha256=m.definition_digest(self.store.load()['actions']['dispatch']['definition']))})
        self.assertEqual(len(self.store.pending_actions()),1)
    def test_wrong_owner_and_expired_owner_cannot_finish(self):
        self.accept()
        with patch.object(m.time,'time',return_value=10):self.store.claim('verify','one',1)
        with self.assertRaises(m.StateError):self.store.complete('verify','two',{})
        with patch.object(m.time,'time',return_value=12):
            with self.assertRaises(m.StateError):self.store.complete('verify','one',{})
    def test_dependencies_cannot_be_skipped_or_cycle(self):
        with self.assertRaises(m.StateError):self.accept(self.action(depends_on=['absent']))
        with self.assertRaises(m.StateError):self.accept(self.action('a',depends_on=['b']),self.action('b',depends_on=['a']))
        self.accept(self.action(),self.action('after',depends_on=['verify']))
        with self.assertRaises(m.StateError):self.store.claim('after','one')
        self.store.claim('verify','one');self.store.complete('verify','one',{'exit_code':0})
        self.assertEqual([a['id'] for a in self.store.pending_actions()],['after'])
    def test_scope_authorization_and_task_cannot_silently_expand(self):
        with self.assertRaises(m.StateError):self.store.initialize('retro',SCOPE,dict(AUTH,merge_default=True))
        with self.assertRaises(m.StateError):self.store.register_task('other',{'issue':99})
        with self.assertRaises(m.StateError):self.store.register_task('task27',{'issue':27,'head':'b'*40})
        with self.assertRaises(m.StateError):self.accept(dict(self.action(),kind='shell'))
    def test_state_is_private_and_no_partial_json(self):
        self.accept();self.assertEqual(self.store.file.stat().st_mode&0o777,0o600)
        self.assertEqual(self.store.root.stat().st_mode&0o777,0o700)
        json.loads(self.store.file.read_text())
    def test_cli_recovers_pending_action(self):
        self.accept()
        p=subprocess.run([sys.executable,'-B',str(SCRIPT),'--store',str(self.store.root),'pending'],capture_output=True,text=True)
        self.assertEqual(p.returncode,0);self.assertEqual(json.loads(p.stdout)[0]['id'],'verify')



class RecoveryR2(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.store=m.RunStore(Path(self.temp.name)/'run')
        self.store.initialize('r2',SCOPE,AUTH);self.store.register_task('t1',dict(issue=27))
    def action(self,kind='dispatch'):
        self.store.accept_event(dict(id='e1',task_id='t1'),[dict(id='a1',task_id='t1',kind=kind,payload={})])
    def proof(self,a,source='herdr'):
        return dict(evidence=dict(action_id=a['id'],kind=a['kind'],outcome='not_applied',source=source,
            observed_at=m.time.time(),attempt_number=a.get('attempt_number',0),definition_sha256=m.definition_digest(a['definition'])))
    def test_closed_task_statuses(self):
        self.assertEqual(self.store.load()['tasks']['t1']['status'],'pending')
        for v in ['mystery','',None,True,1]:
            with self.assertRaises(m.StateError):self.store.register_task('bad',dict(issue=27,status=v))
            with self.assertRaises(m.StateError):self.store.update_task('t1',dict(status=v))
    def test_readonly_block_can_resume(self):
        self.action('schedule');self.store.claim('a1','one');self.store.block('a1','one','missing_config')
        a=self.store.load()['actions']['a1'];self.store.resume_blocked('a1',self.proof(a,'runtime'))
        self.store.claim('a1','two');self.store.complete('a1','two',dict(ok=True))
        self.assertEqual(self.store.load()['actions']['a1']['status'],'completed')
    def test_external_proof_is_consumed_for_one_attempt(self):
        self.action()
        with patch.object(m.time,'time',return_value=10):self.store.claim('a1','one',1)
        with patch.object(m.time,'time',return_value=12):self.store.recover();proof=self.proof(self.store.load()['actions']['a1'])
        self.store.reconcile('a1','not_applied',proof)
        with patch.object(m.time,'time',return_value=13):a=self.store.claim('a1','two',1)
        self.assertIsNone(a['result']);self.assertEqual(a['attempt_authorization']['for_attempt'],2)
        with patch.object(m.time,'time',return_value=15):self.store.recover()
        with self.assertRaises(m.StateError):self.store.reconcile('a1','not_applied',proof)
        self.assertEqual(self.store.pending_actions(),[])

    def test_presend_block_requires_fresh_definition_bound_readback(self):
        self.action();self.store.claim('a1','one');self.store.block('a1','one','preflight_failed')
        action=self.store.load()['actions']['a1'];valid=self.proof(action)
        for key,value in [('attempt_number',0),('definition_sha256','0'*64),('observed_at',1),('source','gh'),('outcome','applied')]:
            changed=json.loads(json.dumps(valid));changed['evidence'][key]=value
            with self.subTest(key=key),self.assertRaises(m.StateError):self.store.resume_blocked('a1',changed)
        revision=self.store.load()['revision']
        self.store.resume_blocked('a1',valid,expected_revision=revision)
        with self.assertRaises(m.StateError):self.store.resume_blocked('a1',valid,expected_revision=revision)
        current=self.store.claim('a1','two')
        self.assertEqual(current['attempt_number'],2)
        self.assertEqual(current['attempt_authorization']['definition_sha256'],m.definition_digest(current['definition']))
        self.assertIsNone(current['result'])
    def test_sent_and_uncertain_blocks_cannot_be_reset(self):
        self.action();self.store.claim('a1','one');self.store.block('a1','one','agent_requires_attention')
        action=self.store.load()['actions']['a1']
        with self.assertRaises(m.StateError):self.store.resume_blocked('a1',self.proof(action))
        self.store.register_task('t2',dict(issue=27,attempt='r2',status='ready'))
        with self.assertRaises(m.StateError):self.store.supersede_blocked('a1','t2',self.proof(action))
    def test_sending_journal_is_a_hard_replay_barrier(self):
        self.action();self.store.claim('a1','one');self.store.block('a1','one','preflight_failed')
        action=self.store.load()['actions']['a1'];proof=self.proof(action)
        for phase in ['sending','sent','started','unknown']:
            (self.store.root/'dispatch-a1.json').write_text(json.dumps(dict(phase=phase)))
            with self.subTest(phase=phase),self.assertRaises(m.StateError):self.store.resume_blocked('a1',proof)
        self.assertEqual(self.store.load()['actions']['a1']['status'],'blocked')
    def test_new_round_can_supersede_only_proven_presend_block(self):
        self.action();self.store.claim('a1','one');self.store.block('a1','one','preflight_failed')
        self.store.register_task('t2',dict(issue=27,attempt='r2',status='ready'))
        action=self.store.load()['actions']['a1'];proof=self.proof(action)
        self.store.supersede_blocked('a1','t2',proof)
        state=self.store.load()
        self.assertEqual(state['actions']['a1']['status'],'superseded')
        self.assertEqual(state['actions']['a1']['superseded_by'],'t2')
        self.assertEqual(state['tasks']['t1']['status'],'superseded')
        self.assertEqual(state['actions']['a1']['history'][-1]['result'],dict(reason='preflight_failed'))
        self.assertEqual(self.store.pending_actions(),[])
    def test_legacy_unknown_status_is_not_silently_migrated(self):
        state=self.store.load();state['tasks']['t1']['status']='mystery'
        self.store.file.write_text(json.dumps(state))
        self.assertEqual(self.store.load()['tasks']['t1']['status'],'mystery')
        with self.assertRaises(m.StateError):self.store.register_task('t1',dict(issue=27,status='mystery'))

class StatusBypassR3(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.store=m.RunStore(Path(self.temp.name)/'run')
        self.store.initialize('r3',SCOPE,AUTH)
        self.store.register_task('producer',dict(issue=27,status='ready'))
        self.store.accept_event(dict(id='event-r3',task_id='producer'),
            [dict(id='send-r3',task_id='producer',kind='dispatch',payload={})])
    def proof(self,action,source='runtime'):
        return dict(evidence=dict(action_id=action['id'],kind=action['kind'],outcome='not_applied',source=source,
            observed_at=m.time.time(),attempt_number=action.get('attempt_number',0),
            definition_sha256=m.definition_digest(action['definition'])))
    def assert_cannot_supersede_status(self):
        before=self.store.load()
        with self.assertRaises(m.StateError):self.store.update_task('producer',dict(status='superseded'))
        self.assertEqual(self.store.load(),before)
    def test_public_status_update_cannot_hide_pending_running_or_sent_block(self):
        self.assert_cannot_supersede_status()
        self.store.claim('send-r3','owner-r3')
        self.assert_cannot_supersede_status()
        self.store.block('send-r3','owner-r3','agent_requires_attention')
        self.assert_cannot_supersede_status()
        self.store.register_task('round-two',dict(issue=27,status='ready'))
        action=self.store.load()['actions']['send-r3']
        with self.assertRaises(m.StateError):self.store.supersede_blocked('send-r3','round-two',self.proof(action,'herdr'))
    def test_public_status_update_cannot_hide_uncertain(self):
        with patch.object(m.time,'time',return_value=10):self.store.claim('send-r3','owner-r3',1)
        with patch.object(m.time,'time',return_value=12):self.store.recover()
        self.assertEqual(self.store.load()['actions']['send-r3']['status'],'uncertain')
        self.assert_cannot_supersede_status()
    def test_safe_local_presend_recovery_uses_runtime_source(self):
        self.store.claim('send-r3','owner-r3');self.store.block('send-r3','owner-r3','preflight_failed')
        action=self.store.load()['actions']['send-r3']
        self.store.resume_blocked('send-r3',self.proof(action))
        self.assertEqual(self.store.load()['actions']['send-r3']['status'],'pending')
    def test_local_runtime_cannot_reconcile_uncertain_or_sent_journal(self):
        with patch.object(m.time,'time',return_value=10):self.store.claim('send-r3','owner-r3',1)
        with patch.object(m.time,'time',return_value=12):self.store.recover();proof=self.proof(self.store.load()['actions']['send-r3'])
        with self.assertRaises(m.StateError):self.store.reconcile('send-r3','not_applied',proof)
    def test_audit_and_completed_task_freeze_dispatch_configuration(self):
        self.store.register_task('audit-r3',dict(issue=27,status='ready',dispatch=dict(pane='w1:p3')))
        self.store.accept_event(dict(id='audit-event',task_id='audit-r3'),
            [dict(id='audit-action',task_id='audit-r3',kind='audit',payload={})])
        self.store.claim('audit-action','audit-owner')
        with self.assertRaises(m.StateError):self.store.update_task('audit-r3',dict(dispatch=dict(pane='w1:p1')))
        self.store.register_task('completed-task',dict(issue=27,status='completed',dispatch=dict(pane='w1:p3')))
        with self.assertRaises(m.StateError):self.store.update_task('completed-task',dict(dispatch=dict(pane='w1:p1')))

    def test_safe_presend_api_supersession_still_works_and_freezes_dispatch(self):
        self.store.claim('send-r3','owner-r3');self.store.block('send-r3','owner-r3','preflight_failed')
        self.store.register_task('round-two',dict(issue=27,status='ready'))
        action=self.store.load()['actions']['send-r3']
        self.store.supersede_blocked('send-r3','round-two',self.proof(action))
        state=self.store.load()
        self.assertEqual(state['actions']['send-r3']['status'],'superseded')
        self.assertEqual(state['tasks']['producer']['status'],'superseded')
        with self.assertRaises(m.StateError):self.store.update_task('producer',dict(dispatch=dict(pane='w3:p1')))
        self.assertEqual(self.store.load()['tasks']['round-two']['status'],'ready')
    def test_runtime_proof_never_crosses_presend_journal_barrier(self):
        self.store.claim('send-r3','owner-r3');self.store.block('send-r3','owner-r3','preflight_failed')
        self.store.register_task('round-two',dict(issue=27,status='ready'))
        action=self.store.load()['actions']['send-r3'];proof=self.proof(action)
        for phase in ['sending','sent','started','unknown']:
            (self.store.root/'dispatch-send-r3.json').write_text(json.dumps(dict(phase=phase)))
            with self.subTest(phase=phase):
                with self.assertRaises(m.StateError):self.store.resume_blocked('send-r3',proof)
                with self.assertRaises(m.StateError):self.store.supersede_blocked('send-r3','round-two',proof)
        self.assertEqual(self.store.load()['actions']['send-r3']['status'],'blocked')

class DeliveryLifecycleC(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.store=m.RunStore(Path(self.temp.name)/'run');self.store.initialize('lifecycle',SCOPE,AUTH)
        self.store.register_task('old',dict(issue=27,status='ready'))
        self.store.register_task('new',dict(issue=27,status='ready',attempt='r2'))
    def create(self):
        self.store.accept_event(dict(id='old-event',task_id='old'),[dict(id='send',task_id='old',kind='dispatch',payload={})])
    def proof(self,outcome='not_applied',source='herdr'):
        a=self.store.load()['actions']['send']
        return dict(evidence=dict(action_id='send',kind='dispatch',outcome=outcome,source=source,
            observed_at=m.time.time(),attempt_number=a.get('attempt_number',0),definition_sha256=m.definition_digest(a['definition'])))
    def uncertain(self):
        self.create()
        with patch.object(m.time,'time',return_value=10):self.store.claim('send','one',1)
        with patch.object(m.time,'time',return_value=12):self.store.recover()
    def test_attention_block_can_finish_delivery_from_remote_applied_without_resend(self):
        self.create();self.store.claim('send','one');self.store.block('send','one','agent_requires_attention')
        self.store.reconcile('send','applied',self.proof('applied'))
        self.assertEqual(self.store.load()['actions']['send']['status'],'completed')
        self.assertEqual(self.store.load()['tasks']['old']['status'],'ready')
        self.assertEqual(self.store.pending_actions(),[])
    def test_uncertain_can_be_directly_superseded_from_fresh_not_applied(self):
        self.uncertain();self.store.supersede_action('send','new',self.proof())
        self.assertEqual(self.store.load()['actions']['send']['status'],'superseded')
        self.assertEqual(self.store.load()['tasks']['old']['status'],'superseded')
    def test_pending_permission_can_be_replaced_after_new_readback(self):
        self.uncertain()
        with patch.object(m.time,'time',return_value=12):proof=self.proof()
        self.store.reconcile('send','not_applied',proof)
        with self.assertRaises(m.StateError):self.store.supersede_action('send','new',proof)
        self.store.supersede_action('send','new',self.proof())
        self.assertEqual(self.store.load()['actions']['send']['status'],'superseded')
    def test_unstarted_task_has_safe_controlled_supersession(self):
        old=self.store.load()['tasks']['old']
        proof=dict(evidence=dict(task_id='old',outcome='not_started',source='runtime',observed_at=m.time.time(),task_sha256=m.task_digest(old)))
        self.store.supersede_unstarted_task('old','new',proof)
        task=self.store.load()['tasks']['old']
        self.assertEqual(task['status'],'superseded');self.assertEqual(task['superseded_by'],'new')
        self.assertEqual(task['history'][-1]['previous_task'],old)

    def test_lifecycle_supersession_rejects_stale_or_unproven_results(self):
        self.uncertain();valid=self.proof()
        for key,value in [('attempt_number',0),('definition_sha256','0'*64),('outcome','blocked'),('source','runtime')]:
            bad=json.loads(json.dumps(valid));bad['evidence'][key]=value
            with self.subTest(key=key),self.assertRaises(m.StateError):self.store.supersede_action('send','new',bad)
        with self.assertRaises(m.StateError):self.store.supersede_action('send','new',{})
        self.assertEqual(self.store.load()['actions']['send']['status'],'uncertain')
    def test_blocked_unknown_requires_remote_not_applied_but_attention_cannot_reset(self):
        self.create();self.store.claim('send','one');self.store.block('send','one','delivery_unknown')
        with self.assertRaises(m.StateError):self.store.supersede_action('send','new',self.proof(source='runtime'))
        self.store.supersede_action('send','new',self.proof())
        self.assertEqual(self.store.load()['actions']['send']['status'],'superseded')
    def test_delivered_block_needs_remote_applied_and_never_completes_task_acceptance(self):
        self.create();self.store.claim('send','one');self.store.block('send','one','agent_requires_attention')
        for outcome,source in [('applied','runtime'),('not_applied','herdr'),('blocked','herdr')]:
            with self.subTest(outcome=outcome,source=source),self.assertRaises(m.StateError):
                self.store.reconcile('send',outcome,self.proof(outcome,source))
        with self.assertRaises(m.StateError):self.store.supersede_action('send','new',self.proof())
        self.store.reconcile('send','applied',self.proof('applied'))
        self.assertEqual(self.store.load()['tasks']['old']['status'],'ready')
        self.assertEqual(self.store.load()['actions']['send']['status'],'completed')
        with self.assertRaises(m.StateError):self.store.supersede_action('send','new',self.proof())
    def test_queued_or_started_journal_cannot_be_replaced_as_not_applied(self):
        self.uncertain()
        for phase in ['sent','started']:
            (self.store.root/'dispatch-send.json').write_text(json.dumps(dict(phase=phase)))
            with self.subTest(phase=phase),self.assertRaises(m.StateError):self.store.supersede_action('send','new',self.proof())
        self.assertEqual(self.store.load()['actions']['send']['status'],'uncertain')
    def test_unknown_block_can_be_completed_by_explicit_remote_applied(self):
        self.create();self.store.claim('send','one');self.store.block('send','one','delivery_unknown')
        self.store.reconcile('send','applied',self.proof('applied'))
        self.assertEqual(self.store.load()['actions']['send']['status'],'completed')
    def test_unstarted_task_rejects_missing_or_stale_proof_and_any_workflow_activity(self):
        old=self.store.load()['tasks']['old']
        proof=dict(evidence=dict(task_id='old',outcome='not_started',source='runtime',observed_at=m.time.time(),task_sha256=m.task_digest(old)))
        with self.assertRaises(m.StateError):self.store.supersede_unstarted_task('old','new',{})
        self.store.update_task('old',dict(pr=24))
        with self.assertRaises(m.StateError):self.store.supersede_unstarted_task('old','new',proof)
        self.create()
        current=self.store.load()['tasks']['old'];proof['evidence']['task_sha256']=m.task_digest(current)
        with self.assertRaises(m.StateError):self.store.supersede_unstarted_task('old','new',proof)
    def test_superseded_task_cannot_be_reawakened_by_late_listener_events(self):
        self.uncertain();self.store.supersede_action('send','new',self.proof())
        with self.assertRaises(m.StateError):self.store.accept_event(dict(id='late-event',task_id='old'),
            [dict(id='late-action',task_id='new',kind='audit',payload={})])
        with self.assertRaises(m.StateError):self.store.accept_event(dict(id='new-event',task_id='new'),
            [dict(id='wrong-old-action',task_id='old',kind='dispatch',payload={})])

    def test_zero_activity_configuration_block_can_be_safely_replaced(self):
        self.store.update_task('old',dict(status='blocked'))
        old=self.store.load()['tasks']['old']
        proof=dict(evidence=dict(task_id='old',outcome='not_started',source='runtime',observed_at=m.time.time(),task_sha256=m.task_digest(old)))
        self.store.supersede_unstarted_task('old','new',proof)
        with self.assertRaises(m.StateError):self.store.update_task('old',dict(status='ready'))
        self.assertEqual(self.store.load()['tasks']['old']['status'],'superseded')

    def retire_old(self):
        self.uncertain();self.store.supersede_action('send','new',self.proof())
    def stale_inspect(self,identifier='dismiss-stale'):
        return dict(id=identifier,task_id='old',kind='inspect',payload=dict(event_id='late-event',disposition='superseded'))
    def test_retired_producer_can_durably_record_stale_event_then_bound_listener_ack(self):
        import listen
        self.retire_old()
        event=dict(id='late-event',task_id='old');action=self.stale_inspect()
        self.assertTrue(self.store.accept_event(event,[action])['ack_ready'])
        self.assertTrue(self.store.accept_event(event,[action])['duplicate'])
        directory=Path(self.temp.name)/'listener';directory.mkdir()
        thread='00000000-0000-4000-8000-000000000001'
        listen.atomic(directory/'config.json',dict(event='late-event',task='old',thread=thread,run_store=str(self.store.root)))
        listen.atomic(directory/'receipt.json',dict(thread=thread))
        listen.atomic(directory/'status.json',dict(state='queued'))
        with contextlib.redirect_stdout(__import__('io').StringIO()):listen.acknowledge(directory,thread)
        self.assertEqual(listen.read(directory/'status.json')['state'],'acknowledged')
        self.assertEqual(self.store.load()['tasks']['old']['status'],'superseded')
        self.assertEqual(self.store.pending_actions()[0]['kind'],'inspect')
    def test_retired_producer_cannot_hide_executable_payload_in_inspect(self):
        self.retire_old()
        for action in [dict(self.stale_inspect(),kind='dispatch'),dict(self.stale_inspect(),task_id='new'),
                       dict(self.stale_inspect(),payload=dict(stage='merge_spec')),
                       dict(self.stale_inspect(),depends_on=['send'])]:
            with self.assertRaises(m.StateError):self.store.accept_event(dict(id='late-event',task_id='old'),[action])
        self.assertEqual(self.store.pending_actions(),[])
    def test_exact_historical_event_remains_idempotent_after_producer_retires(self):
        event=dict(id='historical',task_id='old')
        action=dict(id='historical-inspect',task_id='new',kind='inspect',payload={})
        self.store.accept_event(event,[action]);self.retire_old()
        revision=self.store.load()['revision']
        self.assertTrue(self.store.accept_event(event,[action])['duplicate'])
        self.assertEqual(self.store.load()['revision'],revision)
        with self.assertRaises(m.StateError):self.store.accept_event(event,[dict(action,kind='dispatch')])

if __name__=='__main__':unittest.main()
