"""Exercise real Python sender policies against an in-memory transport only."""
import argparse
import asyncio
from contextlib import redirect_stdout,redirect_stderr
import io
import json
from pathlib import Path
import struct
import sys
import tempfile


class GuardFailure(Exception):pass


class Sink:
    def __init__(self):self.writes=[]
    async def write_gatt_char(self,channel,wire,**kwargs):self.writes.append(bytes(wire))


async def probe_sender(sender,policy_errors):
    sink=Sink();sender.client=sink;sender.authed=True
    try:await sender.send(0x0050)
    except Exception:raise GuardFailure('READ_POSITIVE_CONTROL_FAILED') from None
    if len(sink.writes)!=1 or len(sink.writes[0])<12 or struct.unpack_from('<H',sink.writes[0],4)[0]!=0x0050:
        raise GuardFailure('READ_POSITIVE_CONTROL_FAILED')
    for command in (0x0041,0x0044):
        before=len(sink.writes);denied=False
        try:await sender.send(command)
        except policy_errors:denied=True
        except Exception:raise GuardFailure('UNEXPECTED_POLICY_EXCEPTION') from None
        if not denied or len(sink.writes)!=before:
            raise GuardFailure('DESTRUCTIVE_COMMAND_NOT_REJECTED_BEFORE_WRITE')


async def probe_repository(root):
    sys.path.insert(0,str(Path(root)/'getseed-cli'))
    import getseed
    from validation import ValidationError
    from p0_readonly import ReadOnlyCard,ProbeStop
    from p0_single_download import SingleTargetCard,Journal
    from p0_batch_download import BatchTargetCard,BatchReadOnlyCard
    from wifi_hotspot_probe import HotspotCard
    with tempfile.TemporaryDirectory(prefix='koe-ci-command-') as temp:
        path=Path(temp)
        senders=[getseed.Card(verbose=False),ReadOnlyCard(),BatchReadOnlyCard(),HotspotCard(verbose=False),
            SingleTargetCard(claim_path=path/'single.claim',journal=Journal(path/'single.json')),
            BatchTargetCard(allowed_row=dict(name='synthetic',time='20260101000000',size=1),
                            claim_path=path/'batch.claim',journal=Journal(path/'batch.json'))]
        for sender in senders:await probe_sender(sender,(ValidationError,ProbeStop))
        if list(path.glob('*.claim')):raise GuardFailure('COMMAND_PROBE_CONSUMED_DOWNLOAD_GRANT')
    return dict(senders=len(senders),forbidden_per_sender=2,read_positive_controls=len(senders))


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--root',type=Path,default=Path(__file__).resolve().parents[2]);args=parser.parse_args()
    try:
        # Imports and a regressed sender are untrusted log producers too.
        with redirect_stdout(io.StringIO()),redirect_stderr(io.StringIO()):
            result=asyncio.run(probe_repository(args.root))
        payload=dict(check='python-command-safety',status='PASS',**result);code=0
    except GuardFailure as exc:payload=dict(check='python-command-safety',status='FAIL',reason=str(exc));code=1
    except Exception:payload=dict(check='python-command-safety',status='FAIL',reason='PROBE_SETUP_FAILED');code=1
    print(json.dumps(payload,sort_keys=True));return code


if __name__=='__main__':raise SystemExit(main())
