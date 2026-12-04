# SPDX-License-Identifier: GPL-3.0-only
# Run inside the existing Moto container, where botocore is already installed.
import base64
import json
import re
import sys
from botocore.auth import S3SigV4Auth
from botocore.awsrequest import AWSRequest
from botocore.credentials import Credentials

count = 0
for sample in json.load(sys.stdin):
    headers = {k.lower(): v for k, v in sample['headers'].items()}
    auth = headers['authorization']
    signed = re.search(r'SignedHeaders=([^, ]+)', auth)[1].split(';')
    expected = re.search(r'Signature=([0-9a-f]+)', auth)[1]
    url = sample['url']
    if url.startswith('/'):
        url = 'http://' + headers['host'] + url
    request = AWSRequest(method=sample['method'], url=url,
                         data=base64.b64decode(sample['body']),
                         headers={k: headers[k] for k in signed})
    request.context['timestamp'] = headers['x-amz-date']
    signer = S3SigV4Auth(Credentials('ceto-lab', 'ceto-development-only'), 's3', 'us-east-1')
    canonical = signer.canonical_request(request)
    actual = signer.signature(signer.string_to_sign(request, canonical), request)
    assert actual == expected, (sample['method'], url, canonical)
    count += 1
assert count > 0
print(json.dumps({'matched_signatures': count, 'reference': 'botocore.S3SigV4Auth'}))
