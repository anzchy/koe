"""Explicit local configuration only; no files, defaults, or credential logging."""
import os
import re
from validation import ValidationError


def explicit_auth_key(value=None,*,environ=None):
    environment=os.environ if environ is None else environ
    key=value if value is not None else environment.get('GETSEED_AUTH_KEY')
    if not isinstance(key,str) or not re.fullmatch(r'[0-9a-fA-F]{32}',key.strip()):
        raise ValidationError('Set GETSEED_AUTH_KEY explicitly (32 hex characters)')
    return key.strip()
