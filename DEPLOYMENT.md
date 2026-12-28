# Deployment Guide

Instructions for hosting the Dividia NVR API demo pages.

## Overview

The demo pages can be served over HTTP or HTTPS. Different streaming features are available depending on the protocol:

| Protocol | Supported Features | Use Case |
|----------|-------------------|----------|
| **HTTPS** | JPEG, MJPEG, WebSocket H.264 | Remote NVR access |
| **HTTP** | JPEG, MJPEG | Local network testing |

The pages auto-detect their protocol and configure accordingly - the same files work for both.

## Option 1: GitHub Pages (Recommended)

GitHub Pages provides free HTTPS hosting.

1. Fork or push this repository to GitHub
2. Go to **Settings** → **Pages**
3. Select **Deploy from a branch**
4. Choose **main** branch, **/ (root)** folder
5. Access at: `https://dividia-dev.github.io/api/`

**Note:** GitHub Pages only supports HTTPS. For HTTP testing, run locally.

## Option 2: Local Development Server

For testing with local IP addresses:

**Python:**
```bash
cd api
python3 -m http.server 8080
```

**Node.js (no install needed):**
```bash
cd api
npx serve -p 8080
# or: npx http-server -p 8080
```

Open: `http://localhost:8080/nvr-demo.html`

**Note:** `localhost` is a secure context, so WebSocket H.264 works even over HTTP.

## Option 3: Web Server (Nginx)

Deploy to your own web server:

```nginx
# HTTP (for local network access)
server {
    listen 80;
    server_name api-demo.example.com;
    root /var/www/api;
    index nvr-demo.html;
}

# HTTPS (for remote access)
server {
    listen 443 ssl;
    server_name api-demo.example.com;
    ssl_certificate /path/to/cert.pem;
    ssl_certificate_key /path/to/key.pem;
    root /var/www/api;
    index nvr-demo.html;
}
```

## Option 4: Node.js Server

**HTTP Server:**
```javascript
const http = require('http');
const fs = require('fs');
const path = require('path');

http.createServer((req, res) => {
    let filePath = path.join(__dirname, req.url === '/' ? 'nvr-demo.html' : req.url);
    fs.readFile(filePath, (err, data) => {
        if (err) {
            res.writeHead(404);
            res.end('Not found');
        } else {
            const ext = path.extname(filePath);
            const contentType = ext === '.html' ? 'text/html' :
                               ext === '.js' ? 'application/javascript' : 'text/plain';
            res.writeHead(200, { 'Content-Type': contentType });
            res.end(data);
        }
    });
}).listen(8080);
console.log('Server running at http://localhost:8080');
```

**HTTPS Server:**
```javascript
const https = require('https');
const fs = require('fs');
const path = require('path');

const options = {
    key: fs.readFileSync('server.key'),
    cert: fs.readFileSync('server.cert')
};

https.createServer(options, (req, res) => {
    let filePath = path.join(__dirname, req.url === '/' ? 'nvr-demo.html' : req.url);
    fs.readFile(filePath, (err, data) => {
        if (err) {
            res.writeHead(404);
            res.end('Not found');
        } else {
            const ext = path.extname(filePath);
            const contentType = ext === '.html' ? 'text/html' :
                               ext === '.js' ? 'application/javascript' : 'text/plain';
            res.writeHead(200, { 'Content-Type': contentType });
            res.end(data);
        }
    });
}).listen(8443);
console.log('Server running at https://localhost:8443');
```

## Protocol Auto-Detection

The demo pages automatically detect how they're being served:

| Page Protocol | Behavior |
|---------------|----------|
| **HTTPS** | Locks to HTTPS mode, enables WebSocket H.264 |
| **HTTP** | Locks to HTTP mode, disables WebSocket H.264 (unless localhost) |
| **file://** | Shows error - web server required |

## NVR Configuration

For the demo pages to communicate with NVRs, CORS headers must be configured:

```
Access-Control-Allow-Origin: *
Access-Control-Allow-Methods: POST, GET, OPTIONS
Access-Control-Allow-Headers: Content-Type
```

Without these headers, cross-origin requests will fail.

## Security Notes

- WebSocket H.264 requires a secure context (HTTPS or localhost)
- Self-signed certificates require manual browser acceptance
- Session tokens expire after 2 hours of inactivity
- Use `force=true` in `auth.loginUser` for API integrations

## Connecting to Local NVRs from HTTPS

HTTPS pages can connect to NVRs on local IP addresses. Before the demo page will work:

1. **Accept the NVR's certificate** - Visit `https://[NVR-IP]` directly in your browser and accept the security warning. This only needs to be done once per browser.

2. **Allow local network access** (Chrome only) - Chrome may show a permission prompt asking to access devices on your local network. Click "Allow" when prompted.

Without step 1, the browser will silently block connections to the NVR. The certificate acceptance persists until the browser data is cleared.

## Files

| File | Description |
|------|-------------|
| `nvr-demo.html` | Combined live + playback demo |
| `live-test.html` | Live video streaming demo |
| `playback-test.html` | Recorded video playback demo |
| `api-reference.html` | Complete API documentation |

## Troubleshooting

**CORS errors:**
- Verify NVR CORS headers are configured
- Check browser console for specific error

**WebSocket not working:**
- Ensure page is served over HTTPS (or localhost)
- Check browser supports WebCodecs (Chrome 94+, Safari 16.4+)

**Mixed content errors:**
- HTTPS pages cannot access HTTP NVRs
- Use HTTP version for local network access
- Use HTTPS version for remote access

## Build with the shared player

For a release, run `python3 build-demo.py staging dist-staging` or
`python3 build-demo.py production dist-production` with OpenSSL installed.
Choose a fresh destination each time. Publish the resulting directory as
the static site. The build verifies the signed channel and widget digest.
Existing pages still load WSPlayer.js from the same directory. The Command
Cloud server example is copied unchanged. Branch-based Pages hosting skips
the build and continues using the checked-in example widget.

### Verify an upgrade

Run `bash tests/browser.sh` on a Linux Docker builder. It runs the Command
server example tests and compares the copied files with the source. Chrome
then opens cloud-api-demo-v3.html twice, once from the checkout and once
from a fresh staging package. A simulated socket checks the connection URL,
a terminal server stop, restart and teardown without using credentials.

After deploying the generated directory, check
`globalThis.DividiaWebPlayerVersion` in the browser console. Confirm live
video with an authorized camera. To revert, redeploy the previous directory.
