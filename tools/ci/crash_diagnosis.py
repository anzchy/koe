"""Diagnosis only, never merged: what was running when the test process died, and where."""
import glob, json, os, re, sys, time
lines = open(sys.argv[1], errors='replace').read().splitlines()
for line in lines:
    if line.startswith('error:'): print('END', line[-160:])
# A parameterized test ends under its own name, so only whole tests are compared.
name = lambda line: re.search(r'Test ([A-Za-z0-9_]+)\(', line)
started, ended = set(), set()
for line in lines:
    found = name(line)
    if not found: continue
    if line.rstrip().endswith('started.') and 'Test case' not in line: started.add(found.group(1))
    elif ' passed after' in line or ' failed after' in line: ended.add(found.group(1))
print('RUNNING', sorted(started - ended))
for line in lines:
    if re.search(r'[Ff]atal|MISUSE|freed pointer|overflow|precondition|leaked', line): print('NOTE', line[:300])
time.sleep(20)
for path in sorted(glob.glob(os.path.expanduser('~/Library/Logs/DiagnosticReports/*.ips')), key=os.path.getmtime)[-3:]:
    text = open(path, errors='replace').read().split('\n', 1)[1]
    try: report = json.loads(text)
    except ValueError: continue
    images = report.get('usedImages', [])
    print('REPORT', report.get('procName'), report.get('exception', {}).get('type'), report.get('exception', {}).get('signal'), report.get('exception', {}).get('subtype', ''), json.dumps(report.get('asi', {}))[:600])
    for thread in report.get('threads', []):
        if thread.get('triggered'):
            for frame in thread.get('frames', [])[:45]:
                print('  ', images[frame['imageIndex']].get('name'), frame.get('symbol', '?'), frame.get('sourceFile', ''), frame.get('sourceLine', ''))
