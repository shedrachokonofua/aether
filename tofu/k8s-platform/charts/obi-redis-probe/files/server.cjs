'use strict';

const fs = require('node:fs');
const https = require('node:https');

const PORT = 8443;
const HOST = '0.0.0.0';
const KEY_PATH = '/tls/tls.key';
const CERT_PATH = '/tls/tls.crt';

const options = {
  key: fs.readFileSync(KEY_PATH),
  cert: fs.readFileSync(CERT_PATH),
};

const server = https.createServer(options, (req, res) => {
  if (req.method === 'GET') {
    res.writeHead(200, {
      'Content-Type': 'text/plain',
      'Content-Length': 2,
    });
    res.end('ok');
    return;
  }

  res.writeHead(405, {
    'Content-Type': 'text/plain',
    'Content-Length': 18,
  });
  res.end('method not allowed');
});

server.listen(PORT, HOST, () => {
  process.stdout.write(`obi-redis-probe-https listening on ${HOST}:${PORT}\n`);
});
