"""Replay only historical receive functions, never import historical auth data.

Source stays in memory. AST selects receive functions; no source/diff or sensitive
literal is written or printed. Baseline is fixed to the authorized db87087.
"""
import ast
import asyncio
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT/'tests'))
from test_p0 import FakeCard, V, receiver

source = subprocess.run(['git','show','db87087:getseed-cli/getseed.py'],cwd=ROOT,
                        check=True,capture_output=True,text=True).stdout
module = ast.parse(source)
selected = []
methods = []
for node in module.body:
    if isinstance(node,ast.FunctionDef) and node.name in ('iter_frames','parse_list'):
        selected.append(node)
    if isinstance(node,ast.ClassDef) and node.name == 'Card':
        methods = [m for m in node.body if isinstance(m,(ast.FunctionDef,ast.AsyncFunctionDef))
                   and m.name in ('_on_notify','_dispatch','download','get_list')]
ns = dict(vars(receiver))
exec(compile(ast.Module(body=selected,type_ignores=[]),'<baseline-receive>','exec'),ns)
legacy = {}
for method in methods:
    exec(compile(ast.Module(body=[method],type_ignores=[]),'<baseline-receive>','exec'),ns)
    legacy[method.name] = ns[method.name]
Baseline = type('Baseline',(FakeCard,),legacy)


async def main():
    findings=[]
    for row_id in ('missing-crc','bad-crc'):
        row=next(r for r in V['downloads'] if r['id']==row_id)
        emitted=[]
        buf=bytearray()
        for part in row['notifications']:
            buf.extend(bytes.fromhex(part))
            emitted+=ns['iter_frames'](buf)
        if any(cmd==receiver.C_DONE for cmd,_ in emitted):
            findings.append(row_id)
    for row_id in ('hole-at-start','error-then-done','missing-completion'):
        row=next(r for r in V['downloads'] if r['id']==row_id)
        raw=await Baseline(row['notifications']).download('synthetic',timeout_s=0.01)
        if raw:
            findings.append(row_id)
    empty=await Baseline([]).get_list(timeout=0.01)
    if empty==[]:
        findings.append('list-timeout-reported-empty')
    multi=await Baseline(V['lists'][0]['notifications']).get_list(timeout=0.01)
    if len(multi)==1:
        findings.append('multi-response-lost-first')
    assert len(findings)==7, 'Historical reproduction did not match expected regressions'
    print('db87087 receive-only reproduction: 7 unsafe outcomes confirmed')
    for item in findings:
        print(item)


if __name__=='__main__':
    asyncio.run(main())
