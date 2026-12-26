#!/usr/bin/env python3
"""Package the static demos with the verified browser widget. No network at playback time."""
import argparse
import base64
import hashlib
import json
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
from urllib.request import urlopen

BASE = 'https://files.dividia.net/software/libraries/web-player/'
ROOT = Path(__file__).resolve().parent
KEY = b"""
-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAtPKP1HhlH2eSxiimcf+d
I+X8gLOe3Bx6MWIntz5/VLCQQYCrqBsopEOsgL/wqoYNgk7/XKJkbOlA3/ssLd0G
ZLnBJtaMxUTcEkpsPStWkebRdBv0R4zAvume98Vrlw6A2O5KDQtK+Tgpo/cvKuU3
Mw9FvzpoaP9zIAq2tYQhfP+VokjyivbFMCtkUZBN9eWbgwAtOWYXw2c96UBmgV68
ClKsjBSvpyUEjavE7ugkg1aSPxNL/4ifjq97Ta2Ca4WAgwcgmd6dLzcHZwZzqDOl
BH7VvV6VS9BbuqS14k3tLBbdB/k2VnqdJTg4FIFI4R0aTqaUeWhdi5su1UFSNKC7
93weNxeTn/t0eQ1qV/uE58R2a6uiaph+T+nUz3X8w2vFpcC3F+6wy4CPKPRPdmDs
3nUIh0DWHaf579WsVYa3XP+POXm+R3MTbBOlS24RXrw7jGczLPK4wjcyaX9+X3Kv
jgMse+7jx/89dscuZi6psFmJ4GEQjLqaOb+a3larSHHpAgMBAAE=
-----END PUBLIC KEY-----
"""


def fetch(name):
    with urlopen(BASE + name, timeout=30) as response:
        return response.read(4194304)


def build(channel, dest):
    sig, payload = fetch(channel + '/manifest.signed').split(b'\n', 1)
    with tempfile.TemporaryDirectory() as tmp:
        key, signature = Path(tmp)/'pub', Path(tmp)/'sig'
        key.write_bytes(KEY)
        signature.write_bytes(base64.b64decode(sig, validate=True))
        subprocess.run(['openssl', 'dgst', '-sha256', '-verify', str(key),
                        '-signature', str(signature)], input=payload, check=True)
    manifest = json.loads(payload)
    version = manifest['version']
    if manifest['channel'] != channel or not re.fullmatch(r'20\d\d\.(?:[1-9]|1[012])\.[1-9]\d*', version):
        raise ValueError('Wrong widget channel or version')
    widget = fetch('releases/' + version + '/WSPlayer.min.js')
    if hashlib.sha256(widget).hexdigest() != manifest['files']['WSPlayer.min.js']:
        raise ValueError('Invalid widget digest')
    dest.mkdir()
    for page in ROOT.glob('*.html'):
        shutil.copy(page, dest)
    shutil.copy(ROOT/'messageQueue.js', dest)
    shutil.copytree(ROOT/'command-cloud-server-example', dest/'command-cloud-server-example')
    (dest/'WSPlayer.js').write_bytes(widget)
    print('Packaged', channel, version, dest)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('channel', choices=['staging', 'production'])
    parser.add_argument('destination', type=Path)
    args = parser.parse_args()
    build(args.channel, args.destination)
