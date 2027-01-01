"""Swift tests may not decide order by sleeping, nor wait for a signal without a time limit.

Every Swift sample here is synthetic text. Nothing is compiled and no test sleeps.
"""
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import swift_test_waits as waits

APP = 'apps/apple/KoeApp/Tests/'
KIT = 'apps/apple/KoeKit/Tests/KoeKitTests/'
STORE = 'apps/apple/KoeKit/Tests/KoeStoreTests/'
SHARED = 'apps/apple/KoeKit/Sources/KoeTestSupport/'
GATE = '''actor Gate {
    private var held: CheckedContinuation<Void, Never>?
    func pass() async { await withCheckedContinuation { held = $0 } }
    func open() { held?.resume() }
}
'''


def found(sources):
    if isinstance(sources, str):
        sources = {APP + 'ATests.swift': sources}
    return [(f.code, f.scope) for f in waits.scan_sources(sources)]


class SleepTests(unittest.TestCase):
    def codes(self, statement):
        return [code for code, _ in found('func helper() {\n    ' + statement + '\n}\n')]

    def test_the_historical_sleep_that_decided_an_order_is_found(self):
        # The shape of `dropLinksBeforeTheModelHearsOfIt`: start work elsewhere, then
        # hope that a fixed time is enough for it to happen first.
        source = '''@MainActor struct CardFixture {
    let radio: DemoRadio
    func dropLinksBeforeTheModelHearsOfIt() {
        let radio = radio
        Task.detached { await radio.dropLinks() }
        Thread.sleep(forTimeInterval: 0.3)
    }
}
'''
        findings = waits.scan_sources({APP + 'CardTestSupport.swift': source})
        self.assertEqual([(f.line, f.code, f.scope) for f in findings],
                         [(6, 'FIXED_SLEEP', 'CardFixture.dropLinksBeforeTheModelHearsOfIt')])

    def test_each_blocking_sleep_is_found(self):
        for statement in ('Thread.sleep(forTimeInterval: 1)', 'Thread . sleep(until: later)', 'Foundation.Thread.sleep(forTimeInterval: 1)',
                          'usleep(300_000)', 'sleep(1)', 'Darwin.sleep(1)', '_ = Darwin.usleep(5)', 'nanosleep(&time, nil)',
                          'let pause = Thread.sleep', 'while !done { sleep(1) }', 'while true { sleep(1); check() }'):
            with self.subTest(statement=statement):
                self.assertEqual(self.codes(statement), ['FIXED_SLEEP'])

    def test_suspending_sleeps_and_own_clocks_are_not_blocking_sleeps(self):
        for statement in ('try await Task.sleep(for: .milliseconds(10))', 'try await ContinuousClock().sleep(for: .seconds(5))',
                          'try await clock.sleep(until: deadline)', 'try await sleep(until: deadline)', 'sleepers.removeAll()',
                          'func sleep(until deadline: Duration) async throws {}', 'let usleepCount = 1'):
            with self.subTest(statement=statement):
                self.assertEqual(self.codes(statement), [])

    def test_a_child_process_parked_until_it_is_killed_is_accepted(self):
        # Nothing can run after it, so it cannot decide an order.
        self.assertEqual(self.codes('while true { _ = Darwin.sleep(60) }'), [])
        self.assertEqual(self.codes('while true {\n        sleep(60)\n    }'), [])

    def test_comments_and_text_are_not_code(self):
        for statement in ('// Thread.sleep(forTimeInterval: 1)', '/* a /* nested */ usleep(1) */', 'run("sleep(1)")',
                          'run("""\n  Thread.sleep(forTimeInterval: 1)\n  """)', 'run(#"a " sleep(1)"#)',
                          r'run("\(name("a")) sleep(1)")', r'run("quote \" sleep(1)")', r'run(#"\#(name("b")) sleep(1)"#)'):
            with self.subTest(statement=statement):
                self.assertEqual(self.codes(statement), [])

    def test_code_after_text_and_comments_is_still_read(self):
        self.assertEqual(self.codes('run("\\(name("a"))"); /* b */ sleep(1) // c'), ['FIXED_SLEEP'])


class TimeLimitTests(unittest.TestCase):
    def test_the_historical_suite_that_hung_without_a_limit_is_found(self):
        # A hand-made gate in the same file. If nobody opens it, the test never ends.
        source = GATE + '''@Suite struct LibraryAccessTests {
    @Test func callDuringTheCheckWaits() async throws {
        let gate = Gate()
        await gate.pass()
    }
    @Test func unrelated() { #expect(1 == 1) }
}
'''
        findings = waits.scan_sources({APP + 'LibraryAccessTests.swift': source})
        self.assertEqual([(f.line, f.code, f.scope, f.test) for f in findings],
                         [(7, 'NO_TIME_LIMIT', 'LibraryAccessTests', 'callDuringTheCheckWaits')])
        limited = source.replace('@Suite struct', '@Suite(.timeLimit(.minutes(1))) struct')
        self.assertEqual(found(limited), [])

    def test_a_gate_in_a_shared_support_file_is_followed(self):
        support = GATE + 'struct Fixture {\n    let gate = Gate()\n}\nfunc makeFixture() -> Fixture { Fixture() }\n'
        tests = '@Suite struct ATests {\n    @Test func a() async { let f = makeFixture(); await f.gate.pass() }\n}\n'
        self.assertEqual(found({APP + 'Support.swift': support, APP + 'ATests.swift': tests}), [('NO_TIME_LIMIT', 'ATests')])
        shared = {SHARED + 'Gate.swift': support, STORE + 'ATests.swift': tests}
        self.assertEqual(found(shared), [('NO_TIME_LIMIT', 'ATests')])

    def test_each_target_sees_only_its_own_and_the_shared_support(self):
        tests = '@Suite struct ATests {\n    @Test func a() async { await Gate().pass() }\n}\n'
        self.assertEqual(found({KIT + 'Support.swift': GATE, STORE + 'ATests.swift': tests}), [])

    def test_private_helpers_belong_to_their_file(self):
        private = 'private ' + GATE
        tests = '@Suite struct ATests {\n    @Test func a() async { await Gate().pass() }\n}\n'
        self.assertEqual(found({APP + 'Other.swift': private, APP + 'ATests.swift': 'struct Gate {}\n' + tests}), [])
        self.assertEqual(found(private + tests), [('NO_TIME_LIMIT', 'ATests')])

    def test_an_extension_neither_hides_a_helper_nor_is_hidden_by_it(self):
        tests = '@Suite struct ATests {\n    @Test func a() async { await Gate().pass() }\n}\n'
        for name, sources in {
            'private extension beside the suite': {APP + 'Gate.swift': GATE, APP + 'A.swift': 'private extension Gate { func name() {} }\n' + tests},
            'wait in the extension of a private type': {APP + 'A.swift': 'private actor Gate {}\nextension Gate { func pass() async { for await _ in entered {} } }\n' + tests},
            'wait in an extension elsewhere': {APP + 'Gate.swift': 'actor Gate {}\n', APP + 'More.swift': 'extension Gate { func pass() async { for await _ in entered {} } }\n', APP + 'A.swift': tests},
        }.items():
            with self.subTest(name=name):
                self.assertEqual(found(sources), [('NO_TIME_LIMIT', 'ATests')])
        # An extension of a system type is not a reason to report every use of that type.
        self.assertEqual(found({APP + 'More.swift': 'extension Data { func send() async { for await _ in entered {} } }\n',
                                APP + 'A.swift': '@Suite struct ATests {\n    @Test func a() { _ = Data() }\n}\n'}), [])

    def test_a_folder_inside_a_flat_target_belongs_to_it(self):
        tests = '@Suite struct ATests {\n    @Test func a() async { await Gate().pass() }\n}\n'
        self.assertEqual(found({APP + 'Support/Gate.swift': GATE, APP + 'ATests.swift': tests}), [('NO_TIME_LIMIT', 'ATests')])

    def test_waits_reached_through_the_suite_itself_are_found(self):
        helper = GATE + '''@Suite struct ATests {
    let gate = Gate()
    @Test func usesTheProperty() {}
}
@Suite struct BTests {
    private func ready() async { await Gate().pass() }
    @Test func callsAHelper() async { await ready() }
    @Test func other() {}
}
extension CTests {
    func ready() async { await Gate().pass() }
}
@Suite struct CTests {
    @Test func callsAHelperInAnExtension() async { await ready() }
}
@Suite struct DTests {
    struct Window { let gate = Gate() }
    @Test func usesANestedType() { _ = Window() }
    @Test func other() {}
}
'''
        self.assertEqual([(f.scope, f.test) for f in waits.scan_sources({APP + 'A.swift': helper})],
                         [('ATests', 'usesTheProperty'), ('BTests', 'callsAHelper'),
                          ('CTests', 'callsAHelperInAnExtension'), ('DTests', 'usesANestedType')])

    def test_every_kind_of_unlimited_wait_is_found(self):
        for statement in ('await withCheckedContinuation { held = $0 }', 'try await withCheckedThrowingContinuation { held = $0 }',
                          'await withUnsafeContinuation { held = $0 }', 'for await _ in entered {}', 'for try await event in stream {}',
                          '_ = await iterator.next()', '_ = try await iterator.next()', 'ended.wait()', 'process.waitUntilExit()'):
            with self.subTest(statement=statement):
                self.assertEqual(found('@Suite struct ATests {\n    @Test func a() async throws { ' + statement + ' }\n}\n'),
                                 [('NO_TIME_LIMIT', 'ATests')])

    def test_waits_that_end_by_themselves_are_accepted(self):
        for statement in ('guard ended.wait(timeout: .now() + 5) == .success else { return }', 'var names = list.makeIterator(); _ = names.next()',
                          'guard let value = try await group.next() else { return }', 'try await Task.sleep(for: .seconds(1))',
                          '// await withCheckedContinuation { held = $0 }', 'run("for await _ in entered {}")'):
            with self.subTest(statement=statement):
                self.assertEqual(found('@Suite struct ATests {\n    @Test func a() async throws { ' + statement + '\n    }\n}\n'), [])

    def test_handing_work_to_a_queue_is_not_waiting_for_a_signal(self):
        # The continuation is used only to return the result of the work submitted right there.
        def codes(closure):
            return [code for code, _ in found('enum Blocking {\n    static func run() async { await withCheckedContinuation ' + closure + ' }\n}\n'
                                              '@Suite struct ATests {\n    @Test func a() async { await Blocking.run() }\n}\n')]
        for closure in ('{ continuation in\n queue.addOperation { continuation.resume(with: Result { try work() }) }\n}',
                        '{ (c: CheckedContinuation<Void, Never>) in Self.queue.async { c.resume() } }'):
            with self.subTest(closure=closure):
                self.assertEqual(codes(closure), [])
        for closure in ('{ c in queue.async { self.held = c } }', '{ c in held = c; queue.async { c.resume() } }',
                        '{ c in listener.handler = { c.resume() } }', '{ c in queue.async { if ready { c.resume() } else { waiting.append(c) } } }',
                        '{ c in queue.async { work() } }', '{ held = $0 }'):
            with self.subTest(closure=closure):
                self.assertEqual(codes(closure), ['NO_TIME_LIMIT'])

    def test_where_a_time_limit_counts(self):
        body = ' func a() async { await withCheckedContinuation { held = $0 } }'
        for source in ('@Suite struct ATests {\n    @Test(.timeLimit(.minutes(1)))' + body + '\n}\n',
                       '@Suite("name", .serialized, .timeLimit(.minutes(1)))\n@MainActor\nstruct ATests {\n    @Test' + body + '\n}\n',
                       '@Suite(.timeLimit(.minutes(1))) struct Outer {\n    @Suite struct Inner {\n        @Test' + body + '\n    }\n}\n',
                       '@Suite(.timeLimit(.minutes(1))) struct ATests {}\nextension ATests {\n    @Test' + body + '\n}\n',
                       '@Test(.timeLimit(.minutes(1)))' + body + '\n'):
            with self.subTest(source=source):
                self.assertEqual(found(source), [])
        for source, scope in (('@Test(.timeLimit(.minutes(1))) func b() {}\n@Test' + body + '\n', 'a'),
                              ('// .timeLimit(.minutes(1))\n@Suite("timeLimit(1)") struct ATests {\n    @Test' + body + '\n}\n', 'ATests'),
                              ('struct ATests {\n    @Test(arguments: [1].map { $0 }, [2])' + body + '\n}\n', 'ATests'),
                              ('@Suite struct Outer {\n    @Suite(.timeLimit(.minutes(1))) struct Inner {}\n    @Test' + body + '\n}\n', 'Outer')):
            with self.subTest(source=source):
                self.assertEqual(found(source), [('NO_TIME_LIMIT', scope)])

    def test_suites_of_the_same_name_do_not_share_a_limit(self):
        wait = ' func a() async { await withCheckedContinuation { held = $0 } }'
        limited, test = '@Suite(.timeLimit(.minutes(1))) ', '{\n    @Test' + wait + '\n}\n'
        for name, sources, expected in (
            ('nested in two suites', {'A': 'struct First {\n' + limited + 'struct Cases {}\n}\nstruct Second {\nstruct Cases ' + test + '}\n'}, 1),
            ('in two files', {'A': 'struct First {\n' + limited + 'struct Cases {}\n}\n', 'B': 'struct Second {\nstruct Cases ' + test + '}\n'}, 1),
            ('nested and not nested', {'A': limited + 'struct Cases {}\nstruct Second {\nstruct Cases ' + test + '}\n'}, 1),
            ('extension of the other one', {'A': 'struct First {\n' + limited + 'struct Cases {}\n}\nstruct Second {\nstruct Cases {}\n}\n',
                                            'B': 'extension Second.Cases ' + test}, 1),
            ('private in two files', {'A': limited + 'private struct Cases {}\n', 'B': 'private struct Cases ' + test}, 1),
            ('private beside one for all', {'A': limited + 'struct Cases {}\n', 'B': 'private struct Cases {}\nextension Cases ' + test}, 1),
            ('in two private extensions', {'A': 'struct First {}\nprivate extension First {\n' + limited + 'struct Cases {}\n}\n',
                                           'B': 'private extension First {\nstruct Cases ' + test + '}\n'}, 1),
            ('extension of the limited one', {'A': 'struct First {\n' + limited + 'struct Cases {}\n}\n', 'B': 'extension First.Cases ' + test}, 0),
            ('extension below a limited one', {'A': limited + 'struct First {\nstruct Cases {}\n}\n', 'B': 'extension First.Cases ' + test}, 0),
            ('extension of a limited private one', {'A': limited + 'private struct Cases {}\nextension Cases ' + test, 'B': 'struct Cases {}\n'}, 0),
            ('private one declared in an extension', {'A': 'struct First {}\nextension First.Cases ' + test
                                                      + 'extension First {\n' + limited + 'private struct Cases {}\n}\n'}, 0),
        ):
            with self.subTest(name=name):
                self.assertEqual(found({APP + file + '.swift': text for file, text in sources.items()}), [('NO_TIME_LIMIT', 'Cases')] * expected)

    def test_helpers_come_from_the_suite_itself_not_from_its_namesake(self):
        helper = 'func ready() async { await withCheckedContinuation { held = $0 } }'
        source = ('struct First {\nstruct Cases {\n    %s\n}\n}\nstruct Second {\nstruct Cases {\n    %s\n    @Test func a() async { await ready() }\n}\n}\n')
        self.assertEqual(found(source % (helper, 'func ready() {}')), [])
        self.assertEqual(found(source % ('func ready() {}', helper)), [('NO_TIME_LIMIT', 'Cases')])

    def test_unbalanced_source_is_reported_not_skipped(self):
        for source in ('@Suite struct ATests {', 'struct A {}\n}\n', 'let text = """\nnever closed\n'):
            with self.subTest(source=source):
                self.assertEqual([code for code, _ in found(source)], ['SOURCE_NOT_READ'])


class Repository:
    """A temporary checkout with one wait in the baseline."""
    TESTS = GATE + '@Suite struct ATests {\n    @Test func a() async { await Gate().pass() }\n}\n'

    def __init__(self, folder):
        self.root = Path(folder)
        self.write(APP + 'ATests.swift', self.TESTS)

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')

    def run(self, *arguments):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = waits.main([*arguments, '--root', str(self.root)])
        text = output.getvalue()
        return code, text, json.loads(text.splitlines()[-1])

    def baseline(self):
        return json.loads((self.root / waits.BASELINE).read_text())['counts']

    def git(self, *arguments):
        environment = {name: value for name, value in os.environ.items() if not name.startswith('GIT_')}
        environment.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM='1')
        return subprocess.run(['git', '-c', 'user.name=synthetic', '-c', 'user.email=synthetic@example.invalid',
                               '-c', 'commit.gpgsign=false', *arguments], cwd=self.root, env=environment,
                              check=True, capture_output=True, text=True).stdout.strip()

    def commit(self):
        self.git('add', '-A')
        self.git('commit', '-q', '-m', 'synthetic')
        return self.git('rev-parse', 'HEAD')


class BaselineTests(unittest.TestCase):
    KEY = APP + 'ATests.swift::ATests::NO_TIME_LIMIT'
    SECOND = Repository.TESTS + '@Suite struct BTests {\n    @Test func b() async { await Gate().pass() }\n}\n'

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repository = Repository(folder.name)

    def accept(self):
        self.assertEqual(self.repository.run('update', '--accept-new')[0], 0)

    def test_known_waits_pass_and_new_ones_fail_with_the_code_to_fix(self):
        self.accept()
        self.assertEqual(self.repository.baseline(), {self.KEY: 1})
        self.assertEqual(self.repository.run('check')[0], 0)
        self.repository.write(APP + 'ATests.swift', self.SECOND)
        code, text, result = self.repository.run('check')
        self.assertEqual((code, result['status'], len(result['new'])), (1, 'FAIL', 1))
        self.assertIn('ATests.swift:10', text)
        self.assertIn('.timeLimit(.minutes(1))', text)
        self.assertIn('Fix the code', text)

    def test_one_more_wait_in_a_known_suite_is_new(self):
        self.accept()
        self.repository.write(APP + 'ATests.swift',
            GATE + '@Suite struct ATests {\n    @Test func a() async { await Gate().pass() }\n'
                   '    @Test func second() async { await Gate().pass() }\n}\n')
        self.assertEqual(self.repository.run('check')[0], 1)

    def test_fewer_waits_ask_for_the_update_and_the_update_lowers(self):
        self.accept()
        self.repository.write(APP + 'ATests.swift', Repository.TESTS.replace('@Suite struct', '@Suite(.timeLimit(.minutes(1))) struct'))
        code, text, result = self.repository.run('check')
        self.assertEqual((code, result['new'], len(result['stale'])), (1, [], 1))
        self.assertIn('python3 tools/ci/swift_test_waits.py update', text)
        self.assertNotIn('Fix the code', text)
        self.assertEqual(self.repository.run('update')[0], 0)
        self.assertEqual(self.repository.baseline(), {})
        self.assertEqual(self.repository.run('check')[0], 0)

    def test_the_plain_update_never_adds(self):
        self.accept()
        before = (self.repository.root / waits.BASELINE).read_bytes()
        self.repository.write(APP + 'ATests.swift', self.SECOND)
        self.assertEqual(self.repository.run('update')[0], 1)
        self.assertEqual((self.repository.root / waits.BASELINE).read_bytes(), before)

    def test_a_baseline_raised_by_hand_or_by_command_fails_against_its_base(self):
        self.accept()
        self.repository.git('init', '-q')
        base = self.repository.commit()
        self.assertEqual(self.repository.run('check', '--base', base)[0], 0)
        self.repository.write(APP + 'ATests.swift', self.SECOND)
        self.accept()
        self.assertEqual(self.repository.run('check')[0], 0)
        code, text, result = self.repository.run('check', '--base', base)
        self.assertEqual((code, len(result['raised'])), (1, 1))
        self.assertIn('BTests', text)

    def test_the_first_baseline_and_changed_rules_have_nothing_to_compare(self):
        self.repository.git('init', '-q')
        first = self.repository.commit()
        self.accept()
        self.assertEqual(self.repository.run('check', '--base', first)[0], 0)
        path = self.repository.root / waits.BASELINE
        path.write_text(json.dumps({'version': waits.VERSION - 1, 'counts': {}}))
        older = self.repository.commit()
        self.assertEqual(self.repository.run('check')[0], 1)
        self.accept()
        self.assertEqual(self.repository.run('check', '--base', older)[0], 0)

    def test_an_unknown_base_fails_and_an_empty_one_is_mentioned(self):
        self.accept()
        self.repository.git('init', '-q')
        self.repository.commit()
        for base in ('f' * 40, '--all', 'HEAD:x'):
            with self.subTest(base=base):
                code, _, result = self.repository.run('check', '--base=' + base)
                self.assertEqual((code, result['reason']), (1, 'BASE_NOT_AVAILABLE'))
        code, text, _ = self.repository.run('check', '--base', '')
        self.assertEqual(code, 0)
        self.assertIn('not compared', text)

    def test_missing_or_damaged_inputs_fail(self):
        self.assertEqual(self.repository.run('check')[2]['reason'], 'BASELINE_NOT_READ')
        for text in ('{', '[]', '{"version": 1}', json.dumps({'version': waits.VERSION, 'counts': {'a': 0}}),
                     json.dumps({'version': waits.VERSION, 'counts': {'a': True}})):
            with self.subTest(text=text):
                self.repository.write(waits.BASELINE, text)
                code, _, result = self.repository.run('check')
                self.assertEqual((code, result['reason']), (1, 'BASELINE_NOT_READ'))
        with tempfile.TemporaryDirectory() as empty:
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                self.assertEqual(waits.main(['check', '--root', empty]), 1)
            self.assertIn('NO_TEST_SOURCES', output.getvalue())

    def test_unreadable_source_never_enters_the_baseline(self):
        self.repository.write(APP + 'Broken.swift', 'struct A {')
        self.assertEqual(self.repository.run('update', '--accept-new')[0], 1)
        self.assertFalse((self.repository.root / waits.BASELINE).exists())


class ThisRepositoryTests(unittest.TestCase):
    def test_the_repository_matches_its_baseline(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = waits.main(['check'])
        self.assertEqual(code, 0, output.getvalue())

    def test_every_test_target_and_the_shared_support_are_read(self):
        names = waits.source_names(ROOT)
        for folder in (APP, KIT, STORE, SHARED, 'apps/apple/KoeProbe/Tests/', 'apps/apple/KoeCLI/Tests/KoeCLITests/'):
            self.assertTrue(any(name.startswith(folder) for name in names), folder)

    def test_ci_runs_the_check_against_the_pull_request_base(self):
        job = json.loads((ROOT / '.github/workflows/koe-p1.yml').read_text())['jobs']['python-contracts']
        step = next(s for s in job['steps'] if 'swift_test_waits.py' in s.get('run', ''))
        self.assertEqual(step['run'], 'python tools/ci/swift_test_waits.py check --base "$CI_BASE"')
        self.assertEqual(step['env'], {'CI_BASE': "${{ github.event.pull_request.base.sha || '' }}"})
        self.assertEqual(job['steps'][0]['with']['fetch-depth'], 0)  # the base commit must be present


if __name__ == '__main__':
    unittest.main()
