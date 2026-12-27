#!/usr/bin/env python3
import json
import os
import sys
import time

quota_reads = 0
usage_reads = 0

def fragmented_send(message):
    payload = (json.dumps(message, separators=(',', ':')) + '\n').encode()
    midpoint = max(1, len(payload) // 2)
    sys.stdout.buffer.write(payload[:midpoint]); sys.stdout.buffer.flush()
    time.sleep(0.03)
    sys.stdout.buffer.write(payload[midpoint:]); sys.stdout.buffer.flush()

for line in sys.stdin:
    request = json.loads(line)
    method = request['method']
    with open(os.environ['CODEX_QUOTA_FAKE_AUDIT'], 'a', encoding='utf-8') as audit:
        audit.write(method + '\n')
    if method == 'initialize':
        fragmented_send({'id': request['id'], 'result': {'userAgent': 'fake-app-server 2.0'}})
    elif method == 'account/read':
        fragmented_send({'id': request['id'], 'result': {'account': {'type': 'chatgpt', 'email': None, 'planType': 'pro'}, 'workspaceRouting': None}})
    elif method == 'account/usage/read':
        usage_reads += 1
        fragmented_send({'id': request['id'], 'result': {'summary': {'lifetimeTokens': 10000000000}, 'dailyUsageBuckets': [{'startDate': '2026-10-26', 'tokens': 0}]}})
    elif method == 'account/rateLimits/read':
        quota_reads += 1
        if quota_reads == 1:
            print(json.dumps({'method': 'account/rateLimits/updated', 'params': {}}), flush=True)
            # Keep the first read in flight past the notification's 500 ms debounce.
            time.sleep(0.6)
        fragmented_send({'id': request['id'], 'result': {'rateLimits': {'limitId': 'codex', 'primary': {'usedPercent': 71-quota_reads, 'windowDurationMins': 10080, 'resetsAt': int(time.time()) + 3600}}}})
    if quota_reads >= 2 and usage_reads >= 1:
        break
