"""Run offline with python3 -B scripts/test_delegator.py."""
import unittest

from gate import AUDITORS, check
from plan import REPO, plan


def nodes(items):
    return dict(totalCount=len(items), nodes=items)


def fixture(edges, closed=()):
    def ref(n):
        return dict(number=n, state="CLOSED" if n in closed else "OPEN",
                    url=f"https://github.com/{REPO}/issues/{n}")
    rows = []
    for n in [10, *edges]:
        rows.append(dict(**ref(n), parent=None if n == 10 else ref(10),
                         labels=[dict(name="ready-for-agent")], assignees=[],
                         blockedBy=nodes([ref(k) for k in edges.get(n, [])]),
                         subIssues=nodes([ref(k) for k in edges] if n == 10 else [])))
    return rows


class Planner(unittest.TestCase):
    graph = {11: [], 12: [11], 13: [11], 14: [11], 15: [12, 13], 16: [14, 15], 17: [16]}

    def run_plan(self, closed=(), **options):
        return plan(fixture(self.graph, closed), 10, list(self.graph), **options)

    def test_parallel(self):
        self.assertEqual(self.run_plan()["dependency_waves_only"],
                         [[11], [12, 13, 14], [15], [16], [17]])
        self.assertEqual(self.run_plan()["candidates"], [11])
        self.assertEqual(self.run_plan(active=[11])["candidates"], [])
        self.assertEqual(self.run_plan([11])["candidates"], [12, 13, 14])
        self.assertEqual(self.run_plan([11, 12, 13], active=[14])["candidates"], [15])
        self.assertEqual(self.run_plan([11, 12, 13], holds=[15])["candidates"], [14])

    def test_partial_scope_and_external_blockers(self):
        p = plan(fixture(self.graph), 10, [12])
        self.assertEqual(p["candidates"], [])
        self.assertEqual(p["cycle_or_external_wait"], [12])

    def test_cycle_does_not_block_independent_work(self):
        rows = fixture({11: [12], 12: [11], 13: [20], 14: []})
        self.assertEqual(plan(rows, 10, [11, 12, 13, 14])["candidates"], [14])

    def test_not_available(self):
        rows = fixture({11: [], 12: [], 13: []})
        rows[1]["assignees"] = [{"login": "other"}]
        rows[2]["labels"].append({"name": "needs-info"})
        rows[3]["labels"] = []
        self.assertEqual(plan(rows, 10, [11, 12, 13])["candidates"], [])

    def test_closed_but_unverified(self):
        for opts in (dict(active=[11]), dict(holds=[11])):
            self.assertEqual(self.run_plan([11], **opts)["candidates"], [])
        self.assertEqual(self.run_plan([11, 12, 13], holds=[11])["candidates"], [])
        self.assertEqual(self.run_plan([11, 12, 13], holds=[12])["candidates"], [14])
        self.assertEqual(self.run_plan([12, 13])["candidates"], [11])

    def test_cross_repository(self):
        rows = fixture(self.graph)
        for target in (rows[1]["parent"], rows[0]["subIssues"]["nodes"][0]):
            old = target["url"]
            target["url"] = old.replace(REPO, "someone/else")
            with self.assertRaises(ValueError):
                plan(rows, 10, [11])
            target["url"] = old

    def test_invalid_sources(self):
        for key, value in (("url", "other"), ("parent", None),
                           ("blockedBy", dict(nodes=[], totalCount=1))):
            rows = fixture(self.graph)
            rows[1][key] = value
            with self.assertRaises(ValueError):
                plan(rows, 10, [11])


class Audit(unittest.TestCase):
    args = (18, "a" * 40, "b" * 40, "r2")

    def record(self):
        pr, base, head, attempt = self.args
        return {name: dict(pr=pr, base=base, head=head, attempt=attempt,
                           verdict="PASS", unresolved=[], identity=name, evidence=name + ".md")
                for name in ("verification", *AUDITORS)}

    def test_complete(self):
        self.assertEqual(check(self.record(), *self.args), [])

    def test_incomplete(self):
        for role in self.record():
            rec = self.record()
            del rec[role]
            self.assertTrue(check(rec, *self.args))

    def test_independent_identity(self):
        for key in ("identity", "evidence"):
            rec = self.record()
            rec[AUDITORS[1]][key] = rec[AUDITORS[0]][key] + " "
            self.assertTrue(check(rec, *self.args))
        rec = self.record()
        del rec["verification"]["identity"]
        self.assertTrue(check(rec, *self.args))

    def test_fail_closed(self):
        for key, val in (("base", "f" * 40), ("head", "c" * 40), ("attempt", "r1"),
                         ("pr", 19), ("unresolved", ["F1"]), ("verdict", "BLOCKED"),
                         ("evidence", ""), ("identity", AUDITORS[0]),
                         ("evidence", AUDITORS[0] + ".md")):
            rec = self.record()
            rec[AUDITORS[1]][key] = val
            self.assertTrue(check(rec, *self.args), key)


if __name__ == "__main__":
    unittest.main()
