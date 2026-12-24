"""Private independent result copies, safe even when the source is overwritten in place."""
import os
from pathlib import Path
import shutil
import stat
import uuid


def archive_copy(source,directory,prefix):
    source=Path(source);directory=Path(directory)
    if directory.is_symlink():raise OSError('Unsafe result history directory')
    directory.mkdir(mode=0o700,exist_ok=True)
    info=directory.stat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid!=os.getuid() or info.st_mode & 0o077:
        raise OSError('Result history directory must be private')
    final=directory/(prefix+uuid.uuid4().hex+'.json')
    temporary=final.with_suffix('.part')
    descriptor=os.open(source,os.O_RDONLY|getattr(os,'O_NOFOLLOW',0))
    try:
        with os.fdopen(descriptor,'rb') as original:
            info=os.fstat(original.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid!=os.getuid() or info.st_mode & 0o077:
                raise OSError('Result must be a private regular owner file')
            with open(temporary,'xb') as copy:
                os.chmod(temporary,0o600)
                shutil.copyfileobj(original,copy)
                copy.flush();os.fsync(copy.fileno())
        os.link(temporary,final)  # Publish the new copy, never link the original.
        temporary.unlink()
        directory_fd=os.open(directory,os.O_RDONLY)
        try:os.fsync(directory_fd)
        finally:os.close(directory_fd)
        return final
    finally:
        if temporary.exists():temporary.unlink()
