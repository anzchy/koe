"""Source/worktree and private-output checks shared by the three P0 builders."""
from pathlib import Path
import os
import json
import re
import subprocess
import tempfile


def validate_source_root(root):
    root=Path(root).resolve()
    inside=subprocess.run(['git','-C',str(root),'rev-parse','--is-inside-work-tree'],capture_output=True,text=True)
    top=subprocess.run(['git','-C',str(root),'rev-parse','--show-toplevel'],capture_output=True,text=True)
    if inside.returncode or inside.stdout.strip()!='true' or top.returncode or Path(top.stdout.strip()).resolve()!=root:
        raise SystemExit('Build requires a consistent source worktree')
    required=('getseed-cli/getseed.py','getseed-cli/getseed_auth.py','getseed-cli/validation.py','getseed-cli/credentials.py','getseed-cli/result_history.py',
              'getseed-cli/p0_readonly.py','getseed-cli/p0_pages.py','getseed-cli/p0_single_download.py',
              'getseed-cli/p0_batch_download.py','tools/p0/ReadOnlyLauncher.m')
    for relative in required:
        path=root/relative
        if not path.is_file() or root not in path.resolve().parents:
            raise SystemExit('Build requires all implementation files inside the source worktree')


def private_build_directory(parent,prefix):
    parent=Path(parent).resolve(strict=True)
    path=Path(tempfile.mkdtemp(prefix=prefix,dir=parent))
    os.chmod(path,0o700)
    return path


class PythonEmbeddingError(ValueError):
    """A fixed safe reason, never owner stdout/stderr or a private path."""


# Query the exact owner executable without resolving its venv symlink: argv[0]
# is part of how CPython discovers pyvenv.cfg and the owner's purelib directory.
OWNER_CONFIG_QUERY = """import json,sys,sysconfig
print(json.dumps(dict(base=sys.base_prefix,include=sysconfig.get_config_var('INCLUDEPY'),
lib=sysconfig.get_config_var('LIBDIR'),dylib=sysconfig.get_config_var('LDLIBRARY'),
site=sysconfig.get_path('purelib'),framework=sysconfig.get_config_var('PYTHONFRAMEWORK'),
framework_prefix=sysconfig.get_config_var('PYTHONFRAMEWORKPREFIX'),
framework_dir=sysconfig.get_config_var('PYTHONFRAMEWORKDIR'),
framework_install=sysconfig.get_config_var('PYTHONFRAMEWORKINSTALLDIR'),
version=str(sys.version_info.major)+'.'+str(sys.version_info.minor),
shared=sysconfig.get_config_var('Py_ENABLE_SHARED'))))
"""


def _absolute_config_path(value, optional=False):
    if optional and value in (None, ''):
        return None
    if not isinstance(value,str) or not value or any(ord(char)<32 for char in value) or '..' in Path(value).parts or not Path(value).is_absolute():
        raise PythonEmbeddingError('PYTHON_CONFIG_INVALID')
    return Path(value)


def resolve_python_library(config):
    """Select an existing owner-declared file, never an invoker/global fallback.

    Framework LDLIBRARY is commonly relative to PYTHONFRAMEWORKPREFIX, not
    LIBDIR. Do not use an unversioned framework/Current alias as a fallback.
    Py_ENABLE_SHARED=0 does not mean a Framework build has no linkable library.
    """
    if not isinstance(config,dict):
        raise PythonEmbeddingError('PYTHON_CONFIG_INVALID')
    declared=config.get('dylib')
    if not isinstance(declared,str) or not declared or any(ord(char)<32 for char in declared) or '..' in Path(declared).parts:
        raise PythonEmbeddingError('PYTHON_CONFIG_INVALID')
    library=Path(declared)
    candidates=[]
    if library.is_absolute():
        candidates.append(library)
    else:
        framework=config.get('framework')
        if framework in (None,''):
            candidates.append(_absolute_config_path(config.get('lib'))/library)
        else:
            if not isinstance(framework,str) or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*',framework):
                raise PythonEmbeddingError('PYTHON_CONFIG_INVALID')
            version=config.get('version')
            if not isinstance(version,str) or not re.fullmatch(r'[0-9]+\.[0-9]+',version):
                raise PythonEmbeddingError('PYTHON_CONFIG_INVALID')
            directory=config.get('framework_dir')
            if directory in (None,''):directory=framework+'.framework'
            if not isinstance(directory,str) or directory != framework+'.framework':
                raise PythonEmbeddingError('PYTHON_CONFIG_INVALID')
            if library.parts not in ((framework,), (directory,'Versions',version,framework), ('Versions',version,framework)):
                raise PythonEmbeddingError('PYTHON_CONFIG_INVALID')
            base=_absolute_config_path(config.get('base'),optional=True)
            prefix=_absolute_config_path(config.get('framework_prefix'),optional=True)
            installed=_absolute_config_path(config.get('framework_install'),optional=True)
            # Runtime owner base wins over stale build-time installation paths.
            if base and base.name==version and base.parent.name=='Versions' and base.parent.parent.name==directory:
                candidates.append(base/framework)
            if installed:
                if installed.name==directory:
                    candidates.append(installed/'Versions'/version/framework)
                elif installed.name==version and installed.parent.name=='Versions' and installed.parent.parent.name==directory:
                    candidates.append(installed/framework)
            if prefix:
                candidates.append(prefix/directory/'Versions'/version/framework)
            if not candidates:
                raise PythonEmbeddingError('PYTHON_CONFIG_INVALID')
    for candidate in dict.fromkeys(candidates):
        try:
            if candidate.is_file():
                selected=candidate.resolve(strict=True)
                if selected.is_file():return selected
        except (OSError,RuntimeError):
            continue
    raise PythonEmbeddingError('PYTHON_LIBRARY_MISSING')


def python_link_arguments(config):
    """Use rpaths derived from the selected real file, never the wrong LIBDIR."""
    library=resolve_python_library(config)
    paths=[library.parent]
    for ancestor in library.parents:
        if ancestor.suffix=='.framework':
            paths.append(ancestor.parent)
            break
    flags=[str(library)]
    for path in dict.fromkeys(paths):
        # Separate linker arguments preserve commas/spaces in an owner prefix.
        flags.extend(('-Xlinker','-rpath','-Xlinker',str(path)))
    return flags


def owner_python_config(owner_python, *, run=None):
    """Query only the owner, then validate/select its embedding configuration."""
    executable=_absolute_config_path(str(owner_python))
    invoke=subprocess.run if run is None else run
    try:
        result=invoke([str(executable),'-I','-B','-c',OWNER_CONFIG_QUERY],capture_output=True,text=True,timeout=10,check=False)
    except (OSError,subprocess.SubprocessError):
        raise PythonEmbeddingError('OWNER_PYTHON_QUERY_FAILED') from None
    if result.returncode:
        raise PythonEmbeddingError('OWNER_PYTHON_QUERY_FAILED')
    try:
        if not isinstance(result.stdout,str) or len(result.stdout)>65536:raise ValueError()
        config=json.loads(result.stdout)
    except (ValueError,TypeError,RecursionError):
        raise PythonEmbeddingError('OWNER_PYTHON_CONFIG_INVALID') from None
    if not isinstance(config,dict):raise PythonEmbeddingError('PYTHON_CONFIG_INVALID')
    for key in ('base','include','site'):
        _absolute_config_path(config.get(key))
    config['link_args']=python_link_arguments(config)
    config['library']=config['link_args'][0]
    return config
