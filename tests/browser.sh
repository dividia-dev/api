#!/bin/bash
set -eu
docker run --rm --ipc=host -v "$PWD:/src:ro" mcr.microsoft.com/playwright:v1.56.1-noble bash -ec '
  mkdir /work && cd /work
  cp -r /src/{tests,*.html,*.js,build-demo.py,command-cloud-server-example} .
  bash tests/check-demo.sh
  python3 build-demo.py staging site
  npm install --no-save --no-fund --no-audit playwright@1.56.1
  npx playwright install chrome
  node tests/browser.cjs'
