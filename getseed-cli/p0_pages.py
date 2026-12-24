"""Bounded, read-only list evidence. No scanning, authentication or downloads.

The caller supplies freshly authenticated sessions bound to one device. Public
indexes are regenerated: a device's page-local index is not a recording ID.
"""
from dataclasses import dataclass,field
from p0_readonly import ListingObservation,ProbeStop,LIST_PAGE_SIZE,LIST_MAX_PAGES,LIST_MAX_COUNT
from validation import ValidationError


@dataclass(frozen=True)
class PagedObservation(ListingObservation):
    pagination_evidence: tuple = field(default=())
    coverage_proven: bool = False
    contradiction: bool = False
    stop_reason: str = ''
    first_page_samples: tuple = field(default=(), repr=False)

    def public(self):
        result=super().public()
        complete=self.coverage_proven and not self.contradiction
        result['complete_by_storage_count']=complete
        result['coverage']['conclusion']='bounded_count_verified' if complete else 'partial_or_contradictory_not_complete'
        result['coverage']['unknown_count']=max(0,self.storage_count-len(self.records))
        result['pagination']=dict(requests=list(self.pagination_evidence),
                                  page_size=LIST_PAGE_SIZE,max_pages=LIST_MAX_PAGES,
                                  count_limit=LIST_MAX_COUNT,
                                  request_limit=1 if self.storage_count<=5 or self.storage_count>LIST_MAX_COUNT else (self.storage_count+4)//5+1,
                                  hard_request_limit=LIST_MAX_PAGES+1,contradiction=self.contradiction,
                                  stop_reason=self.stop_reason,
                                  parameter_hypothesis='inclusive_start_end_max_five',
                                  index_scope='response_or_page_local_not_identity',
                                  alias_scope='current_result_only_no_target_authorization')
        result['pagination']['first_page']=dict(samples=list(self.first_page_samples),
                                                parsed_unique=len(self.first_page_samples),
                                                alias_scope='first_page_only')
        return result


def safe_page_reason(exc):
    if isinstance(exc,ProbeStop):return exc.code
    if isinstance(exc,ValidationError):return 'STRICT_PAGE_VALIDATION_FAILED'
    if isinstance(exc,TimeoutError):return 'PAGE_TIMEOUT'
    return 'PAGE_SESSION_FAILED'


async def collect_pages(session_factory,*,progress=None,first=None,device_binding=None):
    """At most four contiguous start/end windows plus one boundary comparison.

    An already captured <1,5> observation may be supplied for later A/B/C reuse;
    callers must preserve their same-device session factory/binding. This does
    not confer any download capability or modify a one-time grant.
    """
    progress=progress or (lambda stage:None)
    bound_device=device_binding
    evidence=[]
    merged={}
    storage_sizes=[]
    list_sizes=[]
    expected=None
    contradiction=False
    reason=''
    used_cards=[]
    first_samples=()

    async def request(pair):
        nonlocal bound_device
        progress(f'LIST_REQUEST_{pair[0]}_{pair[1]}_FRESH_SESSION')
        async with session_factory() as card:
            if any(card is old for old in used_cards):
                raise ProbeStop('PAGE_FRESH_SESSION_REQUIRED')
            used_cards.append(card)
            if not getattr(card,'authed',False) or card.firmware!='0.2.5':
                raise ProbeStop('PAGE_NORMAL_AUTH_OR_FIRMWARE_REQUIRED')
            device=getattr(card,'device',None)
            if device is None:
                raise ProbeStop('PAGE_DEVICE_BINDING_REQUIRED')
            if bound_device is None:bound_device=device
            if device is not bound_device:
                raise ProbeStop('PAGE_DEVICE_CHANGED_STOP')
            observed=await card.snapshot(list_request=pair)
            if card.err is not None or getattr(card,'device_error_seen',False):
                raise ProbeStop('PAGE_DEVICE_ERROR_STOP')
            return observed

    def note(pair,observed):
        storage_sizes.extend(observed.storage_response_sizes)
        list_sizes.extend(observed.list_response_sizes)
        item=dict(request=list(pair),fresh_session=True,same_device_binding=True,
                  firmware=observed.firmware,independent_device_count=observed.storage_count,
                  parsed_unique=len(observed.records),
                  list_response_count=len(observed.list_response_sizes),
                  list_response_sizes=sorted(set(observed.list_response_sizes)))
        item['window']=dict(start=pair[0],end=pair[1],inclusive=True)
        item['response_index_groups']=[list(group) for group in observed.response_index_groups]
        item['unique_numeric_indexes']=sorted({i for group in observed.response_index_groups for i in group})
        item['index_sequence']=list(dict.fromkeys(i for group in observed.response_index_groups for i in group))
        evidence.append(item)
        return item

    def merge(observed,item):
        nonlocal reason,contradiction
        proposed=dict(merged)
        duplicates=0
        for row in observed.records:
            old=proposed.get(row['name'])
            if old is not None:
                if (old['time'],old['size'])!=(row['time'],row['size']):
                    merged.pop(row['name'],None)
                    contradiction=True;reason='CROSS_PAGE_RECORD_CONFLICT'
                    item['error']=reason
                    return False
                duplicates+=1
            else:proposed[row['name']]=dict(row)
        item['duplicates_with_prior']=duplicates
        item['new_unique']=len(proposed)-len(merged)
        if len(proposed)>expected:
            contradiction=True;reason='UNION_EXCEEDS_INDEPENDENT_COUNT'
            item['error']=reason
            return False
        merged.clear();merged.update(proposed)
        return True

    def finish(proven=False):
        rows=tuple(dict(row,index=str(i)) for i,row in enumerate(merged.values(),1))
        return PagedObservation('0.2.5',expected,rows,
            storage_response_sizes=tuple(storage_sizes),list_response_sizes=tuple(list_sizes),
            pagination_evidence=tuple(evidence),coverage_proven=proven,
            contradiction=contradiction,stop_reason=reason,first_page_samples=first_samples)

    first=first if first is not None else await request((1,5))
    if first.firmware!='0.2.5':
        raise ProbeStop('PAGE_NORMAL_AUTH_OR_FIRMWARE_REQUIRED')
    expected=first.storage_count
    first_samples=tuple(first.public()['samples'])
    item=note((1,5),first)
    if len(first.records)>5 or len(first.records)>expected:
        contradiction=True;reason='FIRST_PAGE_LIMIT_OR_COUNT_CONTRADICTION'
        item['error']=reason
        # Strictly parsed candidates are reportable, but never complete.
        merged.update((r['name'],dict(r)) for r in first.records)
        return finish()
    merge(first,item)
    if len(merged)==expected:return finish(True)
    observer=getattr(progress,'observation',None)
    if callable(observer):observer(finish().public())
    if expected>LIST_MAX_COUNT:
        reason='INDEPENDENT_COUNT_EXCEEDS_BOUNDED_PAGE_SCOPE'
        return finish()
    if not first.records:
        reason='EMPTY_FIRST_PAGE_WITH_NONZERO_COUNT'
        return finish()
    indexes=item['index_sequence']
    if indexes==list(range(1,len(first.records)+1)):
        item['first_index_pattern']='one_based_contiguous'
    elif indexes==list(range(len(first.records))):
        item['first_index_pattern']='zero_based_contiguous'
    else:
        reason='FIRST_PAGE_INDEX_PATTERN_REQUIRES_REVIEW'
        item['first_index_pattern']='unverified_or_response_local'
        return finish()
    requests=[(start,min(start+LIST_PAGE_SIZE-1,expected))
              for start in range(LIST_PAGE_SIZE+1,expected+1,LIST_PAGE_SIZE)]
    comparison=None
    if requests:
        start,end=requests[-1]
        comparison=(start-1,min(end,start-1+LIST_PAGE_SIZE-1))
        if comparison not in requests and comparison!=(1,5):requests.append(comparison)
    for pair in requests:
        try:
            observed=await request(pair)
        except Exception as exc:
            contradiction=True;reason=safe_page_reason(exc)
            failed=dict(request=list(pair),fresh_session=True,error=reason)
            counts=getattr(exc,'p0_diagnostics',{}).get('storage_observation',{}).get('independent_counts',[])
            if len(counts)==1:failed['independent_device_count']=counts[0]
            evidence.append(failed)
            return finish()
        item=note(pair,observed)
        if observed.firmware!='0.2.5' or observed.storage_count!=expected:
            contradiction=True;reason='PAGE_DEVICE_COUNT_OR_FIRMWARE_CHANGED'
            item['error']=reason
            return finish()
        if len(observed.records)>pair[1]-pair[0]+1:
            contradiction=True;reason='PAGE_REPLY_EXCEEDS_REQUESTED_BOUND'
            item['error']=reason
            return finish()
        if not merge(observed,item):return finish()
        if callable(observer):observer(finish().public())
        item['boundary_comparison']=pair==comparison
        item['expected_window_maximum']=pair[1]-pair[0]+1
        item['exact_expected_remainder']=len(observed.records)==item['expected_window_maximum'] and item['duplicates_with_prior']==0
        if len(merged)==expected:
            return finish(True)
    reason='BOUNDED_REQUESTS_EXHAUSTED_PARTIAL'
    return finish()
