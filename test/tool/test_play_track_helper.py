"""Offline tests for tool/play_track_helper.py (issue 160).

No Play credentials: a fake HTTP module records the calls and returns canned Play API JSON.
"""
import contextlib
import io
import json
import sys
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parents[2] / 'tool'
sys.path.insert(0, str(TOOL))

from play_track_helper import (  # noqa: E402
    BOUNDARY_MD,
    HttpStageError,
    PlayClient,
    PlayTrackError,
    clear,
    inspect,
    move,
    render_summary,
)

SECRET = 'SECRET_TOKEN_XYZ'
PKG = 'com.fentanest.mysafetyreport'
ROOT = f'https://androidpublisher.googleapis.com/androidpublisher/v3/applications/{PKG}'


class FakeResponse:
    def __init__(self, status=200, payload=None, text=None, headers=None):
        self.status_code = status
        self._payload = payload
        self.text = text if text is not None else (json.dumps(payload) if payload is not None else '')
        self.content = self.text.encode('utf-8')
        self.headers = headers or {}

    def json(self):
        if self._payload is None:
            raise ValueError('not json')
        return self._payload


class FakeHttp:
    def __init__(self, route):
        self.route = route
        self.calls = []

    def request(self, method, url, headers=None, json=None, timeout=None):
        self.calls.append({'method': method, 'url': url, 'headers': headers or {}, 'body': json})
        return self.route(method, url)


def _client(route):
    http = FakeHttp(route)
    return http, PlayClient(http, headers={'Authorization': 'Bearer ' + SECRET})


def _inspect_routes():
    tracks = [
        {'track': 'production', 'releases': [{'versionCodes': ['330'], 'status': 'inProgress',
                                               'userFraction': 0.1}]},
        {'track': 'alpha', 'releases': [{'versionCodes': ['331'], 'status': 'completed'}]},
        {'track': 'internal', 'releases': [{'versionCodes': ['332'], 'status': 'completed'}]},
    ]

    def route(method, url):
        if method == 'POST' and url == ROOT + '/edits':
            return FakeResponse(payload={'id': 'edit-1'})
        if method == 'DELETE' and url.endswith('/edits/edit-1'):
            return FakeResponse(payload={})
        if method == 'GET' and url.endswith('/edits/edit-1/tracks'):
            return FakeResponse(payload={'tracks': tracks})
        if method == 'GET' and url.endswith('/edits/edit-1/bundles'):
            return FakeResponse(payload={'bundles': [{'versionCode': '330'}, {'versionCode': '332'}]})
        if method == 'GET' and '/edits/edit-1/tracks/' in url:
            name = url.rsplit('/', 1)[1]
            return FakeResponse(payload=next(t for t in tracks if t['track'] == name))
        if method == 'GET' and url.endswith('/tracks/production/releases'):
            return FakeResponse(payload={'releases': [{
                'releaseName': 'prod', 'track': 'production',
                'releaseLifecycleState': 'RELEASE_LIFECYCLE_STATE_IN_PROGRESS',
                'activeArtifacts': [{'versionCode': '330'}],
            }]})
        if method == 'GET' and url.endswith('/tracks/alpha/releases'):
            return FakeResponse(payload={'releases': [{
                'releaseName': 'alpha', 'track': 'alpha',
                'releaseLifecycleState': 'RELEASE_LIFECYCLE_STATE_PUBLISHED',
                'activeArtifacts': [{'versionCode': '331'}],
            }]})
        if method == 'GET' and url.endswith('/tracks/internal/releases'):
            return FakeResponse(payload={'releases': [{
                'releaseName': 'internal', 'track': 'internal',
                'releaseLifecycleState': 'RELEASE_LIFECYCLE_STATE_PUBLISHED',
                'activeArtifacts': [{'versionCode': '332'}],
            }]})
        if method == 'GET' and '/generatedApks/' in url:
            return FakeResponse(payload={'generatedApks': [{'certificateSha256Hash': 'CERT-SHA'}]})
        raise AssertionError(f'unrouted {method} {url}')

    return route


class Inspect(unittest.TestCase):
    def test_inspect_needs_no_version_code_and_summarizes_tracks(self):
        http, client = _client(_inspect_routes())
        summary = inspect(client)
        rows = {row['track']: row for row in summary['tracks']}
        self.assertEqual(rows['production']['userFraction'], '10%')
        self.assertEqual(rows['production']['productionRollout'], 'inProgress')
        self.assertEqual(rows['production']['versionCodes'], ['330'])
        self.assertEqual(rows['alpha']['userFraction'], 'N/A')
        self.assertEqual(rows['production']['releaseLifecycleState'],
                         'RELEASE_LIFECYCLE_STATE_IN_PROGRESS')
        self.assertEqual(summary['bundles'], [330, 332])
        self.assertEqual(summary['generatedApks']['330'], ['CERT-SHA'])
        deletes = [c for c in http.calls if c['method'] == 'DELETE']
        self.assertEqual(len(deletes), 1)
        markdown = render_summary(summary)
        self.assertIn('| production | 330 | inProgress | 10% |', markdown)
        self.assertIn(BOUNDARY_MD, markdown)
        self.assertIn('웹 Play Console', markdown)
        self.assertNotIn(SECRET, markdown)

    def test_production_completed_reports_completed(self):
        def route(method, url):
            if method == 'POST' and url == ROOT + '/edits':
                return FakeResponse(payload={'id': 'edit-1'})
            if method == 'DELETE':
                return FakeResponse(payload={})
            if method == 'GET' and url.endswith('/tracks'):
                return FakeResponse(payload={'tracks': [
                    {'track': 'production', 'releases': [{'versionCodes': ['1'], 'status': 'completed'}]},
                ]})
            if method == 'GET' and url.endswith('/bundles'):
                return FakeResponse(payload={'bundles': [{'versionCode': '1'}]})
            if method == 'GET' and '/releases' in url:
                return FakeResponse(payload={'releases': []})
            if method == 'GET' and '/generatedApks/' in url:
                return FakeResponse(payload={'generatedApks': []})
            raise AssertionError(f'unrouted {method} {url}')

        _, client = _client(route)
        summary = inspect(client)
        self.assertEqual(summary['tracks'][0]['productionRollout'], 'completed')


class Move(unittest.TestCase):
    def setUp(self):
        self.tracks = {
            'production': [{'versionCodes': ['300'], 'status': 'completed'}],
            'alpha': [{'versionCodes': ['299'], 'status': 'completed'}],
            'internal': [],
        }

    def _routes(self, bundles=('330',), fail=None):
        def route(method, url):
            if method == 'POST' and url == ROOT + '/edits':
                return FakeResponse(payload={'id': 'edit-1'})
            if method == 'DELETE':
                return FakeResponse(payload={})
            if method == 'GET' and url.endswith('/edits/edit-1/bundles'):
                return FakeResponse(payload={'bundles': [{'versionCode': code} for code in bundles]})
            if method == 'GET' and '/edits/edit-1/tracks/' in url:
                name = url.rsplit('/', 1)[1]
                return FakeResponse(payload={'track': name, 'releases': self.tracks[name]})
            if method == 'PUT' and '/edits/edit-1/tracks/' in url:
                return FakeResponse(payload={})
            if method == 'POST' and ':validate' in url:
                return FakeResponse(payload={})
            if method == 'POST' and ':commit' in url:
                if fail:
                    return fail
                return FakeResponse(payload={})
            raise AssertionError(f'unrouted {method} {url}')
        return route

    def test_empty_version_code_is_rejected_before_network(self):
        http, client = _client(lambda method, url: self.fail('must not call the API'))
        with self.assertRaisesRegex(PlayTrackError, '양의 정수'):
            move(client, 'validate', '', 'alpha')
        self.assertEqual(http.calls, [])

    def test_internal_move_keeps_production_and_alpha_unchanged(self):
        http, client = _client(self._routes())
        summary = move(client, 'commit', '330', 'internal')
        self.assertEqual(summary['to_track'], 'internal')
        puts = [c for c in http.calls if c['method'] == 'PUT']
        self.assertEqual(len(puts), 1)
        self.assertTrue(puts[0]['url'].endswith('/tracks/internal'))
        guarded_gets = [c['url'].rsplit('/', 1)[1] for c in http.calls
                        if c['method'] == 'GET' and '/edits/edit-1/tracks/' in c['url']]
        self.assertEqual(sorted(guarded_gets), ['alpha', 'alpha', 'production', 'production'])
        self.assertTrue(summary['production_unchanged'])
        self.assertTrue(summary['alpha_unchanged'])

    def test_unknown_version_code_is_rejected(self):
        http, client = _client(self._routes(bundles=('331',)))
        with self.assertRaisesRegex(PlayTrackError, '없습니다'):
            move(client, 'validate', '330', 'alpha')

    def test_production_commit_requires_explicit_confirmation(self):
        http, client = _client(lambda method, url: self.fail('must not call the API'))
        with self.assertRaisesRegex(PlayTrackError, 'confirm_production'):
            move(client, 'commit', '330', 'production')
        self.assertEqual(http.calls, [])

    def test_production_commit_with_confirmation_commits(self):
        http, client = _client(self._routes())
        summary = move(client, 'commit', '330', 'production', confirm_production=True)
        self.assertEqual(summary['to_track'], 'production')
        self.assertTrue(any(':commit' in c['url'] for c in http.calls))

    def test_automatic_commit_omits_the_review_query(self):
        http, client = _client(self._routes())
        move(client, 'commit', '330', 'alpha', automatic_commit=True)
        commit = next(c['url'] for c in http.calls if ':commit' in c['url'])
        self.assertTrue(commit.endswith(':commit'), commit)
        http2, client2 = _client(self._routes())
        move(client2, 'commit', '330', 'alpha', automatic_commit=False)
        commit2 = next(c['url'] for c in http2.calls if ':commit' in c['url'])
        self.assertTrue(commit2.endswith(':commit?changesNotSentForReview=true'), commit2)

    def test_clear_never_clears_production(self):
        http, client = _client(lambda method, url: self.fail('must not call the API'))
        with self.assertRaisesRegex(PlayTrackError, 'production'):
            clear(client, 'production')
        self.assertEqual(http.calls, [])

    def test_clear_internal_puts_an_empty_release(self):
        http, client = _client(self._routes())
        summary = clear(client, 'internal')
        self.assertTrue(summary['cleared'])
        put = next(c for c in http.calls if c['method'] == 'PUT')
        self.assertEqual(put['body']['releases'], [])


class SafeHttpErrors(unittest.TestCase):
    def test_http_400_keeps_only_safe_fields(self):
        response = FakeResponse(status=400, headers={'Authorization': 'Bearer ' + SECRET}, payload={
            'error': {'code': 400, 'status': 'INVALID_ARGUMENT',
                      'message': 'Changes are sent for review automatically.',
                      'errors': [{'reason': 'invalid', 'domain': 'androidpublisher'}]}})
        http, client = _client(lambda method, url: response)
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            with self.assertRaises(HttpStageError):
                client.call('play_edit_commit', 'POST', '/edits/edit-1:commit')
        self.assertIn('"http_status": 400', stderr.getvalue())
        self.assertIn('INVALID_ARGUMENT', stderr.getvalue())
        self.assertNotIn(SECRET, stderr.getvalue())


if __name__ == '__main__':
    unittest.main()
