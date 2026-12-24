"""Structured Python/JSON credential policy; findings never retain source values."""
import argparse
import ast
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
import subprocess

UNKNOWN=object()
NAMES={'authkey','authkeyhex','defaultauthkeyhex','sampleauthkey','getseedauthkey',
       'apikey','accesstoken','refreshtoken','password','passwd','clientsecret'}


def sensitive(name):return re.sub(r'[^a-z0-9]','',str(name).lower()) in NAMES

def fixture_path(path):
    p=Path(path)
    return 'tests' in p.parts or 'Tests' in p.parts or 'KoeTestSupport' in p.parts

def allowed(value,fixture):
    if value in ('<REDACTED>','REDACTED','<redacted>'):return True
    if not fixture:return False
    return value in ('','invalid','private-invalid-value','z'*32,' '*32,'ab'*16,bytes(16))


@dataclass(frozen=True)
class Finding:
    line:int
    code:str


def constant(node,constants):
    if isinstance(node,ast.Constant):return node.value
    if isinstance(node,ast.Name):return constants.get(node.id,UNKNOWN)
    if isinstance(node,(ast.List,ast.Tuple)):
        values=[constant(n,constants) for n in node.elts]
        return values if not any(v is UNKNOWN for v in values) else UNKNOWN
    if isinstance(node,ast.BinOp):
        a,b=constant(node.left,constants),constant(node.right,constants)
        if isinstance(node.op,ast.Add) and type(a)==type(b) and isinstance(a,(str,bytes)) and len(a)+len(b)<=4096:return a+b
        if isinstance(node.op,ast.Mult):
            if isinstance(a,int) and isinstance(b,(str,bytes)):a,b=b,a
            if isinstance(a,(str,bytes)) and type(b) is int and 0<=b<=4096 and len(a)*b<=4096:return a*b
    if isinstance(node,ast.Call):
        args=[constant(n,constants) for n in node.args]
        try:
            if isinstance(node.func,ast.Attribute) and node.func.attr=='fromhex' and isinstance(node.func.value,ast.Name) and node.func.value.id=='bytes' and len(args)==1 and isinstance(args[0],str):return bytes.fromhex(args[0])
            if isinstance(node.func,ast.Name) and node.func.id in ('bytes','bytearray') and len(args)==1:
                value=args[0]
                if type(value) is int and 0<=value<=4096:return bytes(value)
                if isinstance(value,list) and len(value)<=4096 and all(type(v) is int and 0<=v<=255 for v in value):return bytes(value)
            if isinstance(node.func,ast.Attribute) and node.func.attr=='join' and len(args)==1:
                separator=constant(node.func.value,constants)
                if isinstance(separator,str) and isinstance(args[0],list) and all(isinstance(v,str) for v in args[0]):return separator.join(args[0])
        except (ValueError,TypeError):return UNKNOWN
    return UNKNOWN


class PythonPolicy(ast.NodeVisitor):
    def __init__(self,fixture):self.fixture=fixture;self.findings=[];self.scopes=[({},set())]
    @property
    def constants(self):return self.scopes[-1][0]
    @property
    def taints(self):return self.scopes[-1][1]
    def emit(self,node,code):self.findings.append(Finding(getattr(node,'lineno',0),code))
    def material(self,node,name):
        value=constant(node,self.constants)
        if sensitive(name) and isinstance(value,(str,bytes)) and not allowed(value,self.fixture):self.emit(node,'CREDENTIAL_LITERAL')
    def tainted(self,node):
        if node is None:return False
        if isinstance(node,ast.Name):return sensitive(node.id) or node.id in self.taints
        if isinstance(node,ast.Attribute):
            if node.attr in ('is_empty','count','length'):return False
            return sensitive(node.attr) or self.tainted(node.value)
        if isinstance(node,ast.Call):
            name=node.func.id if isinstance(node.func,ast.Name) else ''
            if name in ('len','bool'):return False
            if name in ('owner_credential','explicit_auth_key'):return True
            if isinstance(node.func,ast.Attribute) and node.func.attr=='get' and node.args and sensitive(constant(node.args[0],self.constants)):return True
        if isinstance(node,ast.Subscript):
            key=node.slice.value if isinstance(node.slice,ast.Index) else node.slice
            if sensitive(constant(key,self.constants)):return True
        return any(self.tainted(child) for child in ast.iter_child_nodes(node))
    def defaults(self,args):
        positional=[*args.posonlyargs,*args.args]
        for argument,default in zip(positional[len(positional)-len(args.defaults):],args.defaults):
            self.material(default,argument.arg);self.visit(default)
        for argument,default in zip(args.kwonlyargs,args.kw_defaults):
            if default is not None:self.material(default,argument.arg);self.visit(default)
    def visit_FunctionDef(self,node):
        self.defaults(node.args)
        self.scopes.append((dict(self.constants),{a.arg for a in (*node.args.posonlyargs,*node.args.args,*node.args.kwonlyargs) if sensitive(a.arg)}))
        for statement in node.body:self.visit(statement)
        self.scopes.pop()
    visit_AsyncFunctionDef=visit_FunctionDef
    def visit_Lambda(self,node):
        self.defaults(node.args)
        self.scopes.append((dict(self.constants),{a.arg for a in (*node.args.posonlyargs,*node.args.args,*node.args.kwonlyargs) if sensitive(a.arg)}))
        self.visit(node.body);self.scopes.pop()
    def assignment(self,target,value):
        name=target.id if isinstance(target,ast.Name) else target.attr if isinstance(target,ast.Attribute) else ''
        self.material(value,name)
        if isinstance(target,ast.Name):
            self.constants[name]=constant(value,self.constants)
            if sensitive(name) or self.tainted(value):self.taints.add(name)
            else:self.taints.discard(name)
    def visit_Assign(self,node):
        for target in node.targets:self.assignment(target,node.value)
        self.generic_visit(node)
    def visit_AnnAssign(self,node):
        if node.value is not None:self.assignment(node.target,node.value)
        self.generic_visit(node)
    def visit_Dict(self,node):
        for key,value in zip(node.keys,node.values):
            if key is not None:self.material(value,constant(key,self.constants))
        self.generic_visit(node)
    def visit_Call(self,node):
        for keyword in node.keywords:
            if keyword.arg:self.material(keyword.value,keyword.arg)
        name=node.func.id if isinstance(node.func,ast.Name) else node.func.attr if isinstance(node.func,ast.Attribute) else ''
        sinks={'print','debugPrint','log','debug','info','warning','error','critical','exception'}
        stdout_write=name=='write' and isinstance(node.func,ast.Attribute) and isinstance(node.func.value,ast.Attribute) and node.func.value.attr in ('stdout','stderr')
        if (name in sinks or stdout_write) and any(self.tainted(a) for a in node.args):self.emit(node,'CREDENTIAL_LOG_FLOW')
        self.generic_visit(node)


def scan_python(source,*,fixture=False):
    try:tree=ast.parse(source)
    except (SyntaxError,UnicodeError):return [Finding(0,'SOURCE_PARSE_FAILED')]
    visitor=PythonPolicy(fixture);visitor.visit(tree)
    return sorted(set(visitor.findings),key=lambda f:(f.line,f.code))


def scan_json(payload,*,fixture=False):
    findings=[]
    def visit(value):
        if isinstance(value,dict):
            for key,child in value.items():
                if sensitive(key) and isinstance(child,str) and not allowed(child,fixture):findings.append(Finding(0,'CREDENTIAL_LITERAL'))
                visit(child)
        elif isinstance(value,list):
            for child in value:visit(child)
    visit(payload);return findings


def repository_paths(root):
    result=subprocess.run(['git','-C',str(root),'ls-files','--cached','--others','--exclude-standard','-z'],capture_output=True,check=True)
    return sorted(set(Path(name.decode('utf-8')) for name in result.stdout.split(b'\0') if name))


def scan_repository(root):
    findings=[]
    for relative in repository_paths(root):
        identity=hashlib.sha256(str(relative).encode()).hexdigest()[:12]
        if any(part=='.env' or part.startswith('.env.') for part in relative.parts):
            findings.append(dict(source_id=identity,line=0,code='ENV_FILE_NOT_ALLOWED'));continue
        if relative.suffix not in ('.py','.json') and relative!=Path('.github/workflows/koe-p1.yml'):continue
        path=Path(root)/relative
        if path.is_symlink() or Path(root).resolve() not in path.resolve().parents:
            findings.append(dict(source_id=identity,line=0,code='UNSAFE_SOURCE_PATH'));continue
        try:
            source=path.read_text(encoding='utf-8')
            rows=scan_python(source,fixture=fixture_path(relative)) if relative.suffix=='.py' else scan_json(json.loads(source),fixture=fixture_path(relative))
        except Exception:rows=[Finding(0,'SOURCE_PARSE_FAILED')]
        findings.extend(dict(source_id=identity,line=f.line,code=f.code) for f in rows)
    return findings


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--root',type=Path,default=Path(__file__).resolve().parents[2]);args=parser.parse_args()
    try:
        findings=scan_repository(args.root)
        print(json.dumps(dict(check='python-json-credential-policy',status='FAIL' if findings else 'PASS',findings=findings),sort_keys=True))
        return 1 if findings else 0
    except Exception:
        print(json.dumps(dict(check='python-json-credential-policy',status='FAIL',reason='SOURCE_ENUMERATION_FAILED')));return 1


if __name__=='__main__':raise SystemExit(main())
