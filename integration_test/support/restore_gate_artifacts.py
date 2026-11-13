"""Read-only recovery of one run's public-file evidence after an interruption."""
import re
import shlex


def backup_filename(run):
    if not isinstance(run, str) or not re.fullmatch(r'[0-9a-f]{32}', run):
        raise ValueError('invalid run nonce')
    return f'backup_data_gate_{run}.db'


def cleanup_record(device, request, current_events, *, may_continue):
    expected = backup_filename(request['run']) if request['phase'] == 'suite' else None
    published = []
    for event in current_events:
        if event.get('event') == 'backup-published' and isinstance(event.get('filename'), str):
            published.append(event['filename'])
        # Compatibility with older harness APKs which only logged this message.
        match = re.match(r'published (\S+) uri ', event.get('message', ''))
        if match and match[1] != 'null':
            published.append(match[1])
    return {'run': request['run'], 'phase': request['phase'], 'package': device.package,
            'serial': device.serial, 'expected_filename': expected,
            'published': sorted(set(published)), 'app_may_continue': may_continue}


def collect_command(device, request, out):
    return shlex.join(['env', f'SR_GATE_SERIAL={device.serial}', 'bash', 'integration_test/support/restore_gate_device.sh',
                      'collect', device.package, request['run'], request['phase'], str(out), '--stop'])
