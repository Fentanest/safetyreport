#!/usr/bin/env python3
"""Google Play 트랙 상태 확인·이동 보조 도구 (수동 워크플로 `.github/workflows/play-track.yml`).

  python3 tool/play_track_helper.py --mode inspect
  python3 tool/play_track_helper.py --mode validate --version-code 330 --to-track alpha
  python3 tool/play_track_helper.py --mode commit --version-code 330 --to-track internal
  python3 tool/play_track_helper.py --mode commit --version-code 330 --to-track production --confirm-production
  python3 tool/play_track_helper.py --mode clear --to-track internal

원칙
  * inspect: version_code 가 필요 없다. 모든 트랙·출시 수명주기·번들·generatedApks 인증서를 읽어
    JSON(stdout)과 읽기 쉬운 Markdown(`--summary-file`, 보통 `$GITHUB_STEP_SUMMARY`)으로 보여 준다.
    edit 는 반드시 DELETE 한다(비밀값·헤더는 절대 출력하지 않는다).
  * validate/commit: version_code 는 명시적 양의 정수만 받는다(VERSION 의 +N 기본값 금지).
    이미 올라간 번들에 그 versionCode 가 없으면 실패한다. internal 이동은 production·alpha 트랙이
    이동 전후 그대로인지 확인한다.
  * production commit 은 `--confirm-production`(워크플로에서는 confirm_production=true) 없이는 거부한다.
  * clear 는 production 트랙을 비우지 못한다.
  * HTTP 오류는 stage·method·http_status·error 의 안전한 필드만 stderr 에 남긴다.
"""
import argparse
import json
import os
import sys
import time

DEFAULT_PACKAGE = 'com.fentanest.mysafetyreport'
API_ROOT = 'https://androidpublisher.googleapis.com/androidpublisher/v3'
ALLOWED_TRACKS = ('internal', 'alpha', 'production')
READ_TRACKS = ('production', 'alpha', 'internal')
MAX_MESSAGE = 300

BOUNDARY_MD = """### API vs 웹 Play Console 경계
| 할 수 있는 일 | 어디서 |
|---|---|
| 트랙 조회·출시 수명주기·userFraction·번들 인증서 확인 (`mode=inspect`) | 이 워크플로(Play Developer API v3) |
| 이미 올라간 빌드를 트랙에 배정·검증·반영 (`mode=validate`/`commit`) | 이 워크플로 |
| 트랙 비우기(`mode=clear`, production 제외) | 이 워크플로 |
| Play production 업로드·검토 제출·출시 노트 | `production.yml`(Play Developer API v3) |
| 테스트 트랙 업로드 (alpha/internal) | `build-apk.yml`(Play Developer API v3) |
| 게시 관리(관리형 게시) ON/OFF | **웹 Play Console에서만** (API 미제공) |
| 「변경사항 게시」 버튼(게시 관리가 켜진 경우) | **웹 Play Console에서만** |
| 심사 진행 상태·거절 사유 상세 확인 | **웹 Play Console에서만** (API는 수명주기 상태까지만 제공) |
| 앱 콘텐츠·스토어 등록정보·정책 위반 대응 | **웹 Play Console에서만** |

API 로 트랙 상태를 바꾼 뒤에도 게시 관리가 켜져 있으면 콘솔에서 「변경사항 게시」를 눌러야 심사가 시작된다.
심사가 거절·보류되면 API 는 상태만 알려 주고 사유 상세는 콘솔에서 확인해야 한다.
"""


class PlayTrackError(RuntimeError):
    """The requested Play track operation is invalid or the API rejected it."""


class HttpStageError(PlayTrackError):
    def __init__(self, record):
        self.record = record
        super().__init__(
            f"HTTP {record.get('http_status')} at {record['stage']} ({record['method']})"
        )


def _clean_message(value):
    text = value if isinstance(value, str) else str(value)
    text = ''.join(' ' if ord(ch) < 32 or ord(ch) == 127 else ch for ch in text)
    return text[:MAX_MESSAGE]


def extract_safe_http_error(stage, method, response):
    """Allow-listed error fields only; no headers, tokens or raw body."""
    status = getattr(response, 'status_code', None)
    record = {
        'stage': stage,
        'method': method if method in ('GET', 'POST', 'PUT', 'DELETE') else 'UNKNOWN',
        'http_status': status,
    }
    try:
        payload = response.json()
    except Exception:  # noqa: BLE001
        payload = None
    if isinstance(payload, dict):
        error = payload.get('error')
        if isinstance(error, dict):
            code = error.get('code')
            if isinstance(code, (int, str)) and not isinstance(code, bool):
                record['error_code'] = code
            if isinstance(error.get('status'), str):
                record['error_status'] = error['status']
            if isinstance(error.get('message'), str):
                record['error_message'] = _clean_message(error['message'])
            reasons = []
            if isinstance(error.get('errors'), list):
                for item in error['errors']:
                    if not isinstance(item, dict):
                        continue
                    entry = {key: item[key] for key in ('domain', 'reason') if isinstance(item.get(key), str)}
                    if entry:
                        reasons.append(entry)
            if reasons:
                record['error_reasons'] = reasons
        elif isinstance(payload.get('message'), str):
            record['error_message'] = _clean_message(payload['message'])
    if 'error_message' not in record:
        record['error_message'] = 'non_json_error_response'
    return record


def raise_for_http_error(stage, method, response):
    status = getattr(response, 'status_code', None)
    if isinstance(status, int) and 200 <= status < 300:
        return response
    record = extract_safe_http_error(stage, method, response)
    sys.stderr.write(json.dumps(record, ensure_ascii=False) + '\n')
    raise HttpStageError(record)


class PlayClient:
    """Thin Play API client; tests inject a fake `http` module with request/response objects."""

    def __init__(self, http, package=DEFAULT_PACKAGE, headers=None, api_root=API_ROOT):
        self.http = http
        self.root = f'{api_root}/applications/{package}'
        self.headers = headers or {}

    def call(self, stage, method, path, body=None):
        url = path if path.startswith('http') else self.root + path
        for attempt in range(4):
            response = self.http.request(method, url, headers=self.headers, json=body, timeout=60)
            status = getattr(response, 'status_code', None)
            retryable = method == 'GET' and status in (429, 500, 502, 503, 504) and attempt < 3
            if not retryable:
                raise_for_http_error(stage, method, response)
                return response.json() if response.content else {}
            time.sleep(2 ** (attempt + 1))
        raise PlayTrackError('Play API 요청을 재시도하다 끝났습니다.')


def load_requests():
    import requests
    return requests


def load_credentials(sa_json):
    from google.oauth2 import service_account
    from google.auth.transport.requests import Request

    creds = service_account.Credentials.from_service_account_info(
        json.loads(sa_json), scopes=['https://www.googleapis.com/auth/androidpublisher'])
    creds.refresh(Request())
    return creds


def _positive_version_code(value):
    text = '' if value is None else str(value).strip()
    if not text.isdigit() or text.startswith('0'):
        raise PlayTrackError(
            f'version_code 는 명시적인 양의 정수여야 합니다(VERSION 의 +N 기본값 금지): {value!r}'
        )
    return int(text)


def _percent(fraction):
    if fraction is None:
        return 'N/A'
    try:
        number = float(fraction)
    except (TypeError, ValueError):
        return 'N/A'
    if number >= 1:
        return '100%'
    return f'{number * 100:g}%'


def _lifecycle_for(track, releases):
    if not releases:
        return None
    for row in releases:
        codes = {str(a.get('versionCode')) for a in (row.get('activeArtifacts') or [])}
        if codes and codes <= set(track.get('versionCodes', [])):
            return row
    return releases[0] if len(releases) == 1 else None


def _track_rows(tracks, lifecycles):
    rows = []
    for track in tracks:
        name = track.get('track')
        releases = track.get('releases') or []
        latest = releases[-1] if releases else {}
        codes = [str(code) for code in latest.get('versionCodes', [])]
        status = latest.get('status')
        fraction = latest.get('userFraction')
        lifecycle = _lifecycle_for({'versionCodes': codes}, lifecycles.get(name, []))
        lifecycle_state = lifecycle.get('releaseLifecycleState') if lifecycle else None
        if name == 'production':
            if status == 'completed' and (fraction is None or _percent(fraction) == '100%'):
                rollout = 'completed'
            elif status in ('inProgress', 'halted') or fraction not in (None, 1):
                rollout = 'inProgress'
            else:
                rollout = status or 'N/A'
        else:
            rollout = None
        rows.append({
            'track': name,
            'versionCodes': codes,
            'status': status,
            'userFraction': _percent(fraction),
            'releaseLifecycleState': lifecycle_state,
            'productionRollout': rollout,
        })
    return rows


def inspect(client):
    edit = client.call('play_edit_create', 'POST', '/edits')['id']
    try:
        tracks = client.call('play_tracks_list', 'GET', f'/edits/{edit}/tracks').get('tracks', [])
        bundles = client.call('play_bundles_list', 'GET', f'/edits/{edit}/bundles').get('bundles', [])
        bundle_codes = sorted({int(bundle['versionCode']) for bundle in bundles})
        names = list(dict.fromkeys([track.get('track') for track in tracks] + list(READ_TRACKS)))
        lifecycles = {
            name: client.call('play_release_lifecycle', 'GET', f'/tracks/{name}/releases').get('releases', [])
            for name in names if name
        }
        rows = _track_rows(tracks, lifecycles)
        active_codes = {int(code) for row in rows for code in row['versionCodes'] if str(code).isdigit()}
        generated = {}
        for code in sorted(active_codes | set(bundle_codes)):
            response = client.call('play_generated_apks', 'GET', f'/generatedApks/{code}')
            generated[str(code)] = sorted({
                item['certificateSha256Hash'] for item in response.get('generatedApks', [])
                if item.get('certificateSha256Hash')
            })
    finally:
        client.call('play_edit_delete', 'DELETE', f'/edits/{edit}')
    return {
        'mode': 'inspect',
        'tracks': rows,
        'bundles': bundle_codes,
        'generatedApks': generated,
    }


def render_summary(summary):
    lines = [
        '### Play 트랙 상태',
        '',
        '| 트랙 | 최신 versionCodes | status | userFraction | releaseLifecycleState | 프로덕션 단계적 배포 |',
        '|---|---|---|---|---|---|',
    ]
    for row in summary.get('tracks', []):
        codes = ', '.join(row.get('versionCodes') or []) or '-'
        lines.append(
            f"| {row.get('track')} | {codes} | {row.get('status') or '-'} | {row.get('userFraction')} | "
            f"{row.get('releaseLifecycleState') or '-'} | {row.get('productionRollout') or '-'} |"
        )
    lines += ['', f"번들: {', '.join(str(c) for c in summary.get('bundles', [])) or '-'}", '']
    for code, certs in sorted(summary.get('generatedApks', {}).items()):
        lines.append(f"- generatedApks {code}: {', '.join(certs) or '-'}")
    lines += ['', BOUNDARY_MD]
    return '\n'.join(lines)


def _guarded_tracks(client, edit):
    return {name: client.call('play_track_read', 'GET', f'/edits/{edit}/tracks/{name}')
            for name in ('production', 'alpha')}


def move(client, mode, version_code, to_track, automatic_commit=True, confirm_production=False,
         clear_internal=False):
    if mode not in ('validate', 'commit'):
        raise PlayTrackError(f'이동 모드는 validate/commit 만 지원합니다: {mode!r}')
    code = _positive_version_code(version_code)
    if to_track not in ALLOWED_TRACKS:
        raise PlayTrackError(f'to_track 은 {", ".join(ALLOWED_TRACKS)} 중 하나여야 합니다: {to_track!r}')
    if to_track == 'production' and mode == 'commit' and not confirm_production:
        raise PlayTrackError('production 트랙 commit 은 confirm_production=true(명시 확인) 없이는 거부합니다.')

    edit = client.call('play_edit_create', 'POST', '/edits')['id']
    committed = False
    try:
        bundles = client.call('play_bundles_list', 'GET', f'/edits/{edit}/bundles').get('bundles', [])
        if not any(int(bundle['versionCode']) == code for bundle in bundles):
            raise PlayTrackError(f'Play 에 올라간 번들에 versionCode {code} 가 없습니다. 먼저 업로드하세요.')
        before = _guarded_tracks(client, edit) if to_track == 'internal' else {}
        client.call('play_track_update', 'PUT', f'/edits/{edit}/tracks/{to_track}', {
            'track': to_track,
            'releases': [{'versionCodes': [str(code)], 'status': 'completed'}],
        })
        if clear_internal and to_track != 'internal':
            client.call('play_track_update', 'PUT', f'/edits/{edit}/tracks/internal',
                        {'track': 'internal', 'releases': []})
        if before:
            after = _guarded_tracks(client, edit)
            if before != after:
                raise PlayTrackError('internal 이동 중 production/alpha 트랙이 바뀌었습니다.')
        if mode == 'validate':
            client.call('play_edit_validate', 'POST', f'/edits/{edit}:validate')
            summary = {'mode': 'validate', 'to_track': to_track, 'version_code': code,
                       'production_unchanged': True, 'alpha_unchanged': True}
        else:
            query = '' if automatic_commit else '?changesNotSentForReview=true'
            client.call('play_edit_commit', 'POST', f'/edits/{edit}:commit{query}')
            committed = True
            summary = {'mode': 'commit', 'to_track': to_track, 'version_code': code,
                       'changes_not_sent_for_review': not automatic_commit,
                       'production_unchanged': True, 'alpha_unchanged': True}
        return summary
    finally:
        if not committed:
            client.call('play_edit_delete', 'DELETE', f'/edits/{edit}')


def clear(client, to_track):
    if to_track == 'production':
        raise PlayTrackError('production 트랙은 이 워크플로로 비우지 않습니다.')
    if to_track not in ALLOWED_TRACKS:
        raise PlayTrackError(f'to_track 은 {", ".join(ALLOWED_TRACKS)} 중 하나여야 합니다: {to_track!r}')
    edit = client.call('play_edit_create', 'POST', '/edits')['id']
    client.call('play_track_update', 'PUT', f'/edits/{edit}/tracks/{to_track}',
                {'track': to_track, 'releases': []})
    client.call('play_edit_commit', 'POST', f'/edits/{edit}:commit')
    return {'mode': 'clear', 'to_track': to_track, 'cleared': True}


def write_summary(path, text):
    if not path:
        return
    with open(path, 'a', encoding='utf-8') as handle:
        handle.write(text + '\n')


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mode', choices=('inspect', 'validate', 'commit', 'clear'), default='inspect')
    parser.add_argument('--version-code', default='', help='validate/commit 때 필수(양의 정수). inspect/clear 에서는 비운다')
    parser.add_argument('--to-track', choices=ALLOWED_TRACKS, default='alpha')
    parser.add_argument('--automatic-commit', action=argparse.BooleanOptionalAction, default=True,
                        help='commit 시 자동 검토 전송 모드(기본 true=query 생략)')
    parser.add_argument('--confirm-production', action='store_true', help='production commit 명시 확인')
    parser.add_argument('--clear-internal', action='store_true', help='to_track 이 internal 이 아닐 때 internal 트랙도 비운다')
    parser.add_argument('--summary-file', default=os.environ.get('GITHUB_STEP_SUMMARY', ''))
    parser.add_argument('--package', default=DEFAULT_PACKAGE)
    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    try:
        if args.mode in ('validate', 'commit', 'clear'):
            # Validate without network first so a bad dispatch fails before any Play edit.
            if args.mode != 'clear':
                _positive_version_code(args.version_code)
            if args.mode == 'clear' and args.to_track == 'production':
                raise PlayTrackError('production 트랙은 이 워크플로로 비우지 않습니다.')
            if args.mode == 'commit' and args.to_track == 'production' and not args.confirm_production:
                raise PlayTrackError('production 트랙 commit 은 confirm_production=true 없이는 거부합니다.')
        http = load_requests()
        creds = load_credentials(os.environ['SA_JSON'])
        client = PlayClient(http, package=args.package,
                            headers={'Authorization': 'Bearer ' + creds.token})
        if args.mode == 'inspect':
            summary = inspect(client)
            print(json.dumps(summary, ensure_ascii=False))
            write_summary(args.summary_file, render_summary(summary))
        elif args.mode == 'clear':
            print(json.dumps(clear(client, args.to_track), ensure_ascii=False))
        else:
            print(json.dumps(move(client, args.mode, args.version_code, args.to_track,
                                  automatic_commit=args.automatic_commit,
                                  confirm_production=args.confirm_production,
                                  clear_internal=args.clear_internal), ensure_ascii=False))
    except (PlayTrackError, KeyError) as error:
        print(f'Play 트랙 작업 중단: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
