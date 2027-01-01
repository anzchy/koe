#!/usr/bin/env python3
"""Read-only heuristic for Swift test parent waits, not a Swift type proof.

Function-body hashes pin reviewed worker/actor/child/transaction boundaries.
No filename is blanket exempt. Changed boundaries need owner re-review. Strings
and comments are masked. Async gate.wait is not a semaphore. Aliasing, macros,
Swift interpolation and arbitrary transitive call graphs require native review.
"""
import argparse
import hashlib
import json
import re
from pathlib import Path


def mask(source):
    chars = list(source)
    i = 0
    while i < len(source):
        start = i
        if source.startswith("//", i):
            end = source.find("\n", i)
            i = len(source) if end < 0 else end
        elif source.startswith("/*", i):
            depth = 1
            i += 2
            while i < len(source) and depth:
                if source.startswith("/*", i): depth += 1; i += 2
                elif source.startswith("*/", i): depth -= 1; i += 2
                else: i += 1
        else:
            literal = re.match(r'(#+)?("""|")', source[i:])
            if not literal:
                i += 1
                continue
            hashes, quote = literal.group(1) or "", literal.group(2)
            i += len(literal.group(0))
            ending = quote + hashes
            while i < len(source):
                if source.startswith(ending, i): i += len(ending); break
                if not hashes and source[i] == "\\": i += 2
                else: i += 1
        for j in range(start, min(i, len(chars))):
            if chars[j] != "\n": chars[j] = " "
    return "".join(chars)


def functions(source):
    clean = mask(source)
    result = []
    for found in re.finditer(r'\b(?:func\s+(\w+)|(?P<special>init|deinit)\s*(?=[({]))', clean):
        begin = clean.find("{", found.end())
        if begin < 0: continue
        depth, end = 1, begin + 1
        while end < len(clean) and depth:
            if clean[end] == "{": depth += 1
            elif clean[end] == "}": depth -= 1
            end += 1
        if depth: continue
        name = found.group(1) or found.group("special")
        body = source[begin:end]
        result.append((name, found.start(), begin, end, hashlib.sha256(body.encode()).hexdigest()))
    return clean, result


RAW = re.compile(r'\bProcess\s*\(|\bwaitUntilExit\s*\(|\breadDataToEndOfFile\s*\(|\bavailableData\b|\breadToEnd\s*\(|\bThread\s*\.\s*sleep\s*\(|\b\w+\s*\.\s*wait\s*\(|\b(?:StoreParentProcessSupport|C3ChildProcessSupport)\s*\.\s*runBlocking\s*\(|\brunBlocking\s*\(|\bc1SQLBlocking\s*\(')


def observations(source):
    clean, scopes = functions(source)
    result = []
    for hit in RAW.finditer(clean):
        # Declarations are not calls. Continuation/actor gates suspend at await.
        if (hit.group().startswith("c1SQLBlocking") or hit.group().startswith("runBlocking")) and re.search(r'\bfunc\s*$', clean[max(0, hit.start()-12):hit.start()]): continue
        prefix = clean[max(0, clean.rfind("\n", 0, hit.start()) + 1, hit.start()-40):hit.start()]
        if "." in hit.group() and "wait" in hit.group() and re.search(r'\bawait\s+(?:\w+\s*\.\s*)?$', prefix): continue
        containing = [x for x in scopes if x[2] <= hit.start() < x[3]]
        scope = min(containing, key=lambda x: x[3]-x[2]) if containing else None
        if scope is None and hit.group().startswith("Process"):
            start = clean.rfind("\n", 0, hit.start()) + 1
            end = clean.find("\n", hit.end())
            if end < 0: end = len(clean)
            field = re.search(r'\b(?:let|var)\s+(\w+)', clean[start:hit.start()])
            if field:
                scope = ("field:" + field.group(1), start, start, end, hashlib.sha256(source[start:end].encode()).hexdigest())
        result.append((source.count("\n", 0, hit.start())+1, scope, hit.group().strip()))
    return result


# Replaced by the author from individually reviewed fixed-source boundaries.
REVIEWED = {'apps/apple/KoeKit/Tests/KoeKitTests/P1TimerDiagnosticLoadTests.swift::block::52720f1373e678b7cd13a9b87ca85085bd5787e6af11390eda6eddddd1b44a28': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeKitTests/P1TimerDiagnosticLoadTests.swift::start::e7b7592f2dcd5823c8b31e9e96d904ab9c2fc6dc62c4c3466d7b951f66c0d1a5': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeKitTests/P1TimerDiagnosticSupport.swift::sample::1817e1cfcbc390bfbed079c2a5dd208e58b322f8d18b943987f3ccb97a1902fc': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C3CandidateInventoryTests.swift::c3ReadInIndependentProcess::af7cc63a1b782779499ad23c84711521be5387b449b73f85b014ff32823a22c0': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C3ChildProcessSupport.swift::attach::9ca626782beed2d193a91ebd11a4c8b40cc6546af8178bbcc18ec91c5fda2fd5': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C3ChildProcessSupport.swift::runBlocking::aae540f0c738a094c3b5428ba4d5512de9ac7307393bca47e0ab1061180c416d': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C3ChildProcessSupport.swift::start::268b6f60247335332a65a4bb653841d7103191912ac9c010ce4d21475666c954': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C3ChildProcessSupport.swift::terminate::9c927b69d6360e53f4771ac35f0ab643c4a696fb85b4dce405afb09fb5aee535': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C3ChildProcessSupportTests.swift::controlledCLIRefusalRemainsARealNormalExit::a2e74353e92fa10089269c1425e225c7fd5a48ce5f450cc9e16d8953e2251718': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C3ChildProcessSupportTests.swift::ownReadyHoldTimesOutAndReapsWithoutKillingOtherHold::471f1d72797441440b132999e831c2d3811e90dd4f5494740de4baf2407ec946': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C3ChildProcessSupportTests.swift::realIndependentQueryPreservesRecordedFacts::e562eab917ef2d3ab84aba79461770a84c384804eb86b045f7f1ed42b6536ca4': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C3OwnedCoreTests.swift::c3OwnedReader::ab211cbabdff8de9d43f2a8c6de56049d1fedb7472ca397a2dddfa2931ee1591': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C7HeaderRefusalSupport.swift::launchAndWait::05e2fa1030ff15dfded005bed25987c35e867b4c1ed835c5e2ae914a805dadc4': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C7ProcessKillTests.swift::holdHere::a0194984b35e0f43b3b8cbf0e5e7d5e864493e65b73364a31144fbfd349b7d97': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/C7RecoverySupport.swift::c7SQLite::1f599989966c3a9379919919ab779a4afade33526f96a25b4f638f3238cd3edf': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/RetentionObservationProcessTests.swift::run::a9dac2c0399e3d5b8fb0b818f59eda0d742c2772a15691136b36c2311ebdba3a': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/RetentionObservationProcessTests.swift::sql::8531bc0313f41edbc0ae5bddbea7a64f579e424394b7b97967f998884025a933': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreParentProcessSupport.swift::attach::4312cdccafb53aa0280d46cfce78cae61d71ce0e447ec55fa4bad65efd7126d8': 'reviewed parent worker supervision / bounded stream callback', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreParentProcessSupport.swift::finishStreams::90f06a8ade1833337052f1486b4e876f1570e5c124d971d6e4ab08e6bb015691': 'reviewed parent worker supervision / bounded stream callback', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreParentProcessSupport.swift::joinOwned::5d914b2efd51eaba64456032a39944889b5edff83e3a3c9d4fafcce183b86bbb': 'reviewed parent worker supervision / bounded stream callback', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreParentProcessSupport.swift::run::bd5f76183042faeec31c985bfc15a3ea32c41fcfa607c39a5d44a92ae50a6420': 'reviewed parent worker supervision / bounded stream callback', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreParentProcessSupport.swift::runBlocking::4ffec3f2a0f43de85d11c143ff9619acb354c1f3b0663fb923bb8555e2fe5129': 'reviewed parent worker supervision / bounded stream callback', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreProcessTests.swift::field:process::82f78d83c81872597864e36ec4f5fb02e044e560c6faeffaa27ea30f12102af5': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreProcessTests.swift::finish::8826b8c854e5d21e0920a83d52f1ed19ec01be4e58c54810ccaded26eaa9009e': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreProcessTests.swift::init::ccf21dc4b97844769ea5a70a43da8ddc5de453edadb5aedaf9b77d7843595c0e': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreProcessTests.swift::ready::e86b1d2f2d264bcad23cb10e0cdf3b1d059abd2f994702f6fb2362a50e71ead7': 'reviewed pre-existing worker, dedicated actor/thread or child boundary', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreTransactionBoundaryTests.swift::actualGRDBTransactionKeepsSecondProcessBusyBeforeAndAfterValidation::b7a54014e6b4a494d4d57b4751a6feff81f42a2ece1715f05288f6c456c6caff': 'named transaction BUSY exception / ordinary worker wrapper', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreTransactionBoundaryTests.swift::c1SQL::09d1b78dbc0ea31b48e713861e395a989f2273760ee3fe2de76c316febd6d529': 'named transaction BUSY exception / ordinary worker wrapper', 'apps/apple/KoeKit/Tests/KoeStoreTests/StoreTransactionBoundaryTests.swift::c1SQLBlocking::150dceec7358a5d6b43b76311639c6bf43dbbadb6d4e58c69e40985b41a60b4c': 'named transaction BUSY exception / ordinary worker wrapper'}


def check_sources(sources):
    failures = []
    for path, source in sorted(sources.items()):
        for line, scope, token in observations(source):
            if scope is None:
                failures.append({"path": path, "line": line, "code": "UNSCOPED_PARENT_WAIT"})
                continue
            key = path + "::" + scope[0] + "::" + scope[4]
            if key not in REVIEWED:
                failures.append({"path": path, "line": line, "code": "UNREVIEWED_PARENT_WAIT", "function": scope[0]})
    return failures


# StoreTestExecutor's idle wait runs only on the plain threads it owns.
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/StoreTestExecutor.swift::take::0bd35fd3942b5167c0313989e119af89390abff376ffbbd5de7e8fcfb5cf57df'] = 'dedicated test executor thread waiting for its next job'
# C6 child-process helpers: the whole launch-and-wait is one StoreTestBlocking job.
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C6CleanupKillSupport.swift::child::57ffb13184e433db107a5517e87b4592dbfa9ad864dcb0f0ee2fe01ef0b197a1'] = 'runs on a StoreTestBlocking operation-queue thread in the test process; its availableData read runs on the FileHandle readability callback queue'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C6HarnessSafetyTests.swift::harnessOnWorker::8ac0ac1fbe5731321378f545ecc55dbdcf3aab0d23fd0e9659236804dc66539f'] = 'runs on a StoreTestBlocking operation-queue thread in the test process; waits up to 20 s for the helper, then reads the pipes of the exited helper'
# C4 and runtime-custody drivers: every parent wait is off the cooperative pool
# and the test executor. Each driver's queue runs one launch or wait at a time.
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C4ColdAuthorizationProcessSupport.swift::run::5878caf9fa368d04bcd38014aabe132b526e8a1292ba1d5097b0ef2d4b19304c'] = 'async caller only suspends; its blocking call runs on private serial queue koe.c4.cold-child'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C4ColdAuthorizationProcessSupport.swift::runBlocking::05e5bc30a08f4b9cdf8aac863ca3bb474d7d18f881ff85808b9269c4901f0d4d'] = 'parent waits on private serial queue koe.c4.cold-child; only run calls it; 30 s then 5 s reap limit'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C4ProcessRecoverySupport.swift::killAndReap::6ee347c9d48bdff7c710d10614d4ab50e87d4500781080a274a128f1d206535a'] = 'parent waits on private serial queue koe.c4.process-parent for its own killed child; 5 s limit'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C4ProcessRecoverySupport.swift::start::1ee0bf81bd21e8aa4061c99503ea64a0648680190cf930e7edda327b078d5140'] = 'launches its child on private serial queue koe.c4.process-parent; does not wait itself'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C4ProcessRecoverySupport.swift::produceBlocking::bf3a456f371a17a81d50819d414a9b14d02acd230405a1c6163121df5bfc15f3'] = 'parent waits on private serial queue koe.c4.process-parent in 20 ms steps; only produceAndKill calls it; 30 s limit'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C4ProcessRecoverySupport.swift::run::b2953bbb249316cf6975566cfd9db2483d07c24237fb4970cfa47ac273b22984'] = 'async caller only suspends; its blocking call runs on private serial queue koe.c4.process-parent'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C4ProcessRecoverySupport.swift::runBlocking::aa5e4dc1196fd46fcf5f9db2bd1a53abe85e39c31b1f81cbea4057cee972e38a'] = 'parent waits on private serial queue koe.c4.process-parent; only run calls it; 30 s limit'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/C4TaskJournalHistorySupport.swift::init::28a66006913d6eb50b192f641c4de0a3196d2bebd9a8a6221e8ee215495ee6de'] = 'body of c4ReadInSQLiteProcess (the scanner names it init): parent waits on a StoreTestBlocking worker, or on private serial queue koe.c4.process-parent when called by oracle'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/LibraryRuntimeCustodyTestSupport.swift::start::4f27879cb6753d96575bb4af5cd1ee41c65edd6c438e6634c01af3670f48c7b0'] = 'launches its child on private serial queue koe.runtime-custody-test-parent; availableData runs in the pipe readability callback on a Foundation queue'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/LibraryRuntimeCustodyTestSupport.swift::stop::58a6209fcb23ae9dc8e908f27230647d57465a89264636f8c4a918cc54710959'] = 'parent waits on private serial queue koe.runtime-custody-test-parent for its own killed child; 5 s limit'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/LibraryRuntimeCustodyTestSupport.swift::hold::1af91518c1d74839b4e332d55fe403790eebfdd689f97e543587ae4216dd29b0'] = 'parent waits on private serial queue koe.runtime-custody-test-parent through work for child readiness; 30 s limit'
REVIEWED['apps/apple/KoeKit/Tests/KoeStoreTests/LibraryRuntimeCustodyTestSupport.swift::reserve::17e05d5c076b53c3cee792022553cd52540428a5028a245a8e5027efa6fa2824'] = 'parent waits on private serial queue koe.runtime-custody-test-parent through work for child exit; 30 s limit'


def check_repo(repo):
    root = Path(repo)
    sources = {p.relative_to(root).as_posix(): p.read_text() for p in sorted((root / "apps/apple/KoeKit/Tests").rglob("*.swift"))}
    if not sources: return [{"code": "TEST_SOURCE_INVENTORY_EMPTY"}]
    return check_sources(sources)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path("."))
    args = parser.parse_args()
    errors = check_repo(args.repo)
    print(json.dumps({"schema": 1, "status": "blocked" if errors else "pass", "assurance": "static-heuristic", "failures": errors}, sort_keys=True))
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
