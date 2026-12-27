#!/bin/sh
set -eu
tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
python3 build-demo.py staging "$tmp/site"
test -s "$tmp/site/WSPlayer.js"
node --check "$tmp/site/WSPlayer.js"
for file in ./*.html; do cmp "$file" "$tmp/site/$file"; done
diff -r command-cloud-server-example "$tmp/site/command-cloud-server-example"
node --test "$tmp/site/command-cloud-server-example/server.test.js"
for doc in api-reference cloud-api-reference cloud-api-reference-v2; do
  grep -q 'WSPlayer.js</code> is minified' "$tmp/site/$doc.html"
done
