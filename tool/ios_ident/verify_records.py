"""Check only synthetic loopback records, never accept production URLs."""
import json, sys
all_rows=[json.loads(line) for line in open(sys.argv[1])]
assert not any(row['path']=='/forbidden' for row in all_rows)
# Other lifecycle and player fixtures share this server. Select the captured-profile
# header matrix by its unique synthetic UA, without weakening any wire assertion.
rows=[r for r in all_rows if r['headers'].get('user-agent')=='MobileClient/2.1.5.5 CFNetwork/fixture Darwin/fixture']
assert len(rows)==10, len(rows)
for row in rows:
    headers=row['headers']
    assert headers['cookie']=='WMONID=selected', headers.get('cookie')
    assert headers['user-agent']=='MobileClient/2.1.5.5 CFNetwork/fixture Darwin/fixture'
    assert headers['accept-encoding']=='gzip, deflate, br'
    assert headers['accept-language']=='ko-KR,ko;q=0.9'
    assert headers['host']=='127.0.0.1:18443'
    expected={'user-agent','accept','accept-encoding','accept-language','cookie','host'}
    # Foundation owns HTTP framing. Host/Connection are never forced by product code.
    optional={'connection','content-length'}
    if row['path']=='/json':
        assert row['method']=='POST'
        assert headers['accept']=='application/json'
        assert headers['content-type']=='application/json; charset=utf-8'
        assert row['body']=='{"fixture":true}'
        expected.add('content-type')
    else:
        assert row['method']=='GET'
        assert headers['accept']=='*/*'
        assert 'content-type' not in headers and 'range' not in headers
    assert expected<=headers.keys() and headers.keys()<=expected|optional, sorted(headers)
print('PASS: 10 loopback requests, official JSON/file header sets, selected cookie only, redirects never followed')
