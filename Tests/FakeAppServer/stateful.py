#!/usr/bin/env python3
"""Metadata-only fixtures for identity epochs, errors and out-of-order responses."""
import json
import pathlib
import sys
import time

root = pathlib.Path(sys.argv[1])
control = root / 'control.json'
log = root / 'calls.jsonl'
late_usage = None

def emit(value):
    print(json.dumps(value), flush=True)

def account(identifier, mode):
    return {'account': None if mode == 'signedOut' else {'type': mode, 'email': 'fixture@example.invalid', 'planType': 'pro'},
            'workspaceRouting': {'chatgptAccountId': identifier, 'backendOrigin': 'https://example.invalid', 'accountRoutingOverride': 'NO_CONSTRAINT'} if mode == 'chatgpt' else None}

def usage(identifier, tokens):
    return {'id': identifier, 'result': {'summary': {'lifetimeTokens': tokens}, 'dailyUsageBuckets': [{'startDate': '2026-10-26', 'tokens': tokens}]}}

for raw in sys.stdin:
    request = json.loads(raw)
    with log.open('a') as handle:
        handle.write(json.dumps({'method': request['method'], 'id': request.get('id')}) + '\n')
    c = json.loads(control.read_text())
    method = request['method']
    if method == 'initialize':
        emit({'id': request['id'], 'result': {'userAgent': 'fixture-controlled'}})
    elif method == 'account/read':
        if c.get('notifyBeforeSignOut'):
            emit({'method': 'account/rateLimits/updated', 'params': {}})
        emit({'id': request['id'], 'result': account(c.get('routing', 'A'), c.get('mode', 'chatgpt'))})
        if late_usage is not None:
            emit(usage(late_usage, 999999))
            late_usage = None
    elif method == 'account/rateLimits/read':
        if c.get('quota') == 'offline':
            emit({'id': request['id'], 'error': {'code': -32000, 'message': 'temporarily unavailable'}})
        else:
            emit({'id': request['id'], 'result': {'rateLimits': {'primary': {'usedPercent': 20, 'windowDurationMins': 10080, 'resetsAt': int(time.time()) + 3600}}}})
    elif method == 'account/usage/read':
        action = c.get('usage', 'ok')
        if action == 'switch-late':
            late_usage = request['id']
            c.update(usage='ok', routing='B', tokens=50)
            control.write_text(json.dumps(c))
            emit({'method': 'account/updated', 'params': {'authMode': 'chatgpt'}})
        elif action == 'silent':
            pass
        elif action == 'unsupported':
            emit({'id': request['id'], 'error': {'code': -32601, 'message': 'method not found'}})
        elif action == 'forbidden':
            emit({'id': request['id'], 'error': {'code': -32000, 'message': '403 forbidden'}})
        else:
            emit(usage(request['id'], c.get('tokens', 100)))
