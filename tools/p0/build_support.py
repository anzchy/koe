"""Source/worktree and private-output checks shared by the three P0 builders."""
from pathlib import Path
import os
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
