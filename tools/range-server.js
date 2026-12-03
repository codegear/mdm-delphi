// 本地测试用 HTTP 服务器：支持 Range / 206、ETag、If-Range，
// 也能模拟「不支持分段」和「慢速」的服务器。
//
// 用法：
//   node range-server.js <目录> <端口> [--no-range] [--cap 字节] [--slow 毫秒]
//
// 请求日志逐行写到 stdout：REQ <range> -> <status> <字节数>

const http = require('http');
const fs = require('fs');
const path = require('path');

const dir = process.argv[2] || '.';
const port = parseInt(process.argv[3] || '8731', 10);
const noRange = process.argv.includes('--no-range');
const capIdx = process.argv.indexOf('--cap');
const cap = capIdx > 0 ? parseInt(process.argv[capIdx + 1], 10) : 0;
const slowIdx = process.argv.indexOf('--slow');
const chunkDelay = slowIdx > 0 ? parseInt(process.argv[slowIdx + 1], 10) : 0;

function etagOf(st) {
  return '"' + st.size + '-' + Math.floor(st.mtimeMs) + '"';
}

function sendSlice(res, file, start, end, total, etag) {
  // [start, end] 闭区间
  const len = end - start + 1;
  res.writeHead(206, {
    'Content-Type': 'application/octet-stream',
    'Content-Length': len,
    'Content-Range': `bytes ${start}-${end}/${total}`,
    'Accept-Ranges': 'bytes',
    'ETag': etag,
  });
  writeBody(res, file, start, end);
}

function writeBody(res, file, start, end) {
  if (chunkDelay <= 0) {
    const stream = fs.createReadStream(file, { start, end });
    stream.pipe(res);
    stream.on('error', () => res.destroy());
    return;
  }
  const CHUNK = 64 * 1024;
  let pos = start;
  const readNext = () => {
    if (pos > end) { res.end(); return; }
    if (res.destroyed) return;
    const n = Math.min(CHUNK, end - pos + 1);
    const buf = Buffer.alloc(n);
    fs.open(file, 'r', (err, fd) => {
      if (err) { res.destroy(); return; }
      fs.read(fd, buf, 0, n, pos, (err2, read) => {
        fs.close(fd, () => {});
        if (err2 || read === 0) { res.end(); return; }
        res.write(buf.subarray(0, read));
        pos += read;
        setTimeout(readNext, chunkDelay);
      });
    });
  };
  readNext();
}

const server = http.createServer((req, res) => {
  const p = decodeURIComponent(req.url.split('?')[0]);
  const file = path.join(dir, p);

  fs.stat(file, (err, st) => {
    if (err || !st.isFile()) {
      res.writeHead(404, { 'Content-Type': 'text/plain' });
      res.end('not found\n');
      console.log(`REQ ${req.headers.range || '-'} -> 404`);
      return;
    }

    const total = st.size;
    const etag = etagOf(st);
    const rangeHeader = req.headers.range;
    const ifRangeHeader = req.headers['if-range'];
    // 带 If-Range 且校验器不匹配 → 必须回整份 200（RFC 9110 §13.1.5）
    const ifRangeOk = !ifRangeHeader || ifRangeHeader === etag;

    if (req.method === 'HEAD') {
      res.writeHead(200, {
        'Content-Length': total,
        'Accept-Ranges': noRange ? 'none' : 'bytes',
        'ETag': etag,
      });
      res.end();
      return;
    }

    if (!noRange && rangeHeader && ifRangeOk) {
      const m = /^bytes=(\d+)-(\d*)$/.exec(rangeHeader);
      if (m) {
        let start = parseInt(m[1], 10);
        let end = m[2] === '' ? total - 1 : parseInt(m[2], 10);
        if (end > total - 1) end = total - 1;
        if (start >= total || start > end) {
          res.writeHead(416, { 'Content-Range': `bytes */${total}` });
          res.end();
          console.log(`REQ ${rangeHeader} -> 416`);
          return;
        }
        if (cap > 0 && end - start + 1 > cap) end = start + cap - 1;
        sendSlice(res, file, start, end, total, etag);
        console.log(`REQ ${rangeHeader} -> 206 ${end - start + 1}`);
        return;
      }
    }

    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'Content-Length': total,
      'Accept-Ranges': noRange ? 'none' : 'bytes',
      'ETag': etag,
    });
    writeBody(res, file, 0, total - 1);
    console.log(`REQ ${rangeHeader || '-'} -> 200 ${total}`);
  });
});

server.on('error', (e) => {
  console.error('server error: ' + e.message);
  process.exit(1);
});

server.listen(port, '127.0.0.1', () => {
  console.log(`listening on http://127.0.0.1:${port}/ dir=${dir} noRange=${noRange} cap=${cap} slow=${chunkDelay}`);
});
