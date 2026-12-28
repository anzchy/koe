"""Literal, allowlisted tool environment; never shell-evaluate workflow inputs."""
import os
from pathlib import Path


class EnvironmentFailure(Exception):pass


def tool_environment():
    result={key:os.environ[key] for key in ('PATH','DEVELOPER_DIR','SDKROOT','LANG','LC_ALL','TMPDIR') if key in os.environ}
    selected=os.environ.get('KOE_DEVELOPER_DIR','')
    if selected:
        if any(c in selected for c in ('\0','\r','\n')) or not Path(selected).is_absolute() or not Path(selected).is_dir():
            raise EnvironmentFailure('INVALID_DEVELOPER_DIRECTORY')
        result['DEVELOPER_DIR']=selected
        result.pop('SDKROOT',None)  # Do not mix a previous SDK with selected Xcode.
    return result
