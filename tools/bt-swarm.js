// 本地 BitTorrent 测试 swarm：HTTP tracker + 一个只做种的 peer。
// 用独立实现（Node）来验证 Delphi 端的解析与协议，避免两边用同一套代码自说自话。
//
// 用法：node bt-swarm.js <工作目录> [trackerPort] [seederPort] [--size 512] [--piece 64]
// 第一次运行会生成 <工作目录>/payload.bin 和 payload.torrent。

const net = require('net');
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const dir = path.resolve(process.argv[2] || '.');
const trackerPort = parseInt(process.argv[3] || '8801', 10);
const seederPort = parseInt(process.argv[4] || '6882', 10);
const sizeArg = process.argv.indexOf('--size');
const sizeKB = sizeArg > 0 ? parseInt(process.argv[sizeArg + 1], 10) : 512;
const pieceArg = process.argv.indexOf('--piece');
const pieceKB = pieceArg > 0 ? parseInt(process.argv[pieceArg + 1], 10) : 64;
const slowArg = process.argv.indexOf('--slow');
const slowMs = slowArg > 0 ? parseInt(process.argv[slowArg + 1], 10) : 0;

fs.mkdirSync(dir, { recursive: true });
const payloadPath = path.join(dir, 'payload.bin');
const torrentPath = path.join(dir, 'payload.torrent');

// ---- 生成载荷 ----
if (!fs.existsSync(payloadPath) || fs.statSync(payloadPath).size !== sizeKB * 1024) {
  const buf = Buffer.alloc(sizeKB * 1024);
  let seed = 12345;
  for (let i = 0; i < buf.length; i++) {
    seed = (seed * 1103515245 + 12345) & 0x7fffffff;
    buf[i] = seed & 0xff;
  }
  fs.writeFileSync(payloadPath, buf);
}
const payload = fs.readFileSync(payloadPath);
const pieceLen = pieceKB * 1024;
const pieceCount = Math.ceil(payload.length / pieceLen);

// ---- bencode ----
function benc(v) {
  if (Buffer.isBuffer(v)) return Buffer.concat([Buffer.from(v.length + ':'), v]);
  if (typeof v === 'string') { const b = Buffer.from(v, 'utf8'); return Buffer.concat([Buffer.from(b.length + ':'), b]); }
  if (typeof v === 'number') return Buffer.from('i' + v + 'e');
  if (Array.isArray(v)) return Buffer.concat([Buffer.from('l'), ...v.map(benc), Buffer.from('e')]);
  if (typeof v === 'object') {
    const keys = Object.keys(v).sort();
    const parts = [Buffer.from('d')];
    for (const k of keys) parts.push(benc(k), benc(v[k]));
    parts.push(Buffer.from('e'));
    return Buffer.concat(parts);
  }
  throw new Error('bencode: 不支持的类型');
}

// ---- 建种子 ----
const pieces = [];
for (let i = 0; i < pieceCount; i++) {
  const slice = payload.subarray(i * pieceLen, Math.min((i + 1) * pieceLen, payload.length));
  pieces.push(crypto.createHash('sha1').update(slice).digest());
}
const piecesBuf = Buffer.concat(pieces);
const announce = `http://127.0.0.1:${trackerPort}/announce`;
const info = { length: payload.length, name: 'payload.bin', 'piece length': pieceLen, pieces: piecesBuf };
const torrent = benc({ announce, info });
fs.writeFileSync(torrentPath, torrent);
const infoHash = crypto.createHash('sha1').update(benc(info)).digest();
// 给 E2E 脚本用的 magnet 链接（magnet 里没有 tracker 就找不到 peer，所以带上 announce）
const magnetLink = 'magnet:?xt=urn:btih:' + infoHash.toString('hex') +
  '&dn=payload.bin&tr=' + encodeURIComponent(announce);
fs.writeFileSync(path.join(dir, 'magnet.txt'), magnetLink);
console.log('payload      :', payloadPath, payload.length, 'bytes');
console.log('torrent      :', torrentPath);
console.log('info_hash    :', infoHash.toString('hex'));
console.log('pieces       :', pieceCount, 'x', pieceLen, 'bytes');

// ---- tracker ----
const tracker = http.createServer((req, res) => {
  const u = new URL(req.url, 'http://127.0.0.1');
  const peerIp = Buffer.from([127, 0, 0, 1]);
  const port = Buffer.alloc(2);
  port.writeUInt16BE(seederPort);
  const compact = Buffer.concat([peerIp, port]);
  const body = benc({ interval: 30, 'min interval': 10, peers: compact });
  res.writeHead(200, { 'Content-Type': 'text/plain', 'Content-Length': body.length });
  res.end(body);
  console.log(`[tracker] ${u.pathname} left=${u.searchParams.get('left')} -> 1 peer`);
});
tracker.listen(trackerPort, '127.0.0.1', () => {
  console.log(`[tracker] http://127.0.0.1:${trackerPort}/announce`);
});

// ---- seeder ----
function u32(n) { const b = Buffer.alloc(4); b.writeUInt32BE(n >>> 0); return b; }

const seeder = net.createServer((sock) => {
  let buf = Buffer.alloc(0);
  let handshaked = false;
  let peerIdHex = '';

  sock.on('error', () => {});

  sock.on('data', (chunk) => {
    buf = Buffer.concat([buf, chunk]);

    if (!handshaked) {
      if (buf.length < 68) return;
      const hs = buf.subarray(0, 68);
      buf = buf.subarray(68);
      if (hs.subarray(1, 20).toString() !== 'BitTorrent protocol') { sock.end(); return; }
      peerIdHex = hs.subarray(48, 68).toString('hex').slice(0, 8);
      handshaked = true;

      console.log(`[seeder] 握手 <- ${peerIdHex}`);
      const r = Buffer.alloc(8); r[5] = 0x10;       // 支持扩展
      sock.write(Buffer.concat([
        Buffer.from([19]), Buffer.from('BitTorrent protocol'), r,
        hs.subarray(28, 48), Buffer.from('-TS0001-123456789012'),
      ]));
      // 位图：全都有
      const bytes = Math.ceil(pieceCount / 8);
      const bits = Buffer.alloc(bytes);
      for (let i = 0; i < pieceCount; i++) bits[i >> 3] |= 0x80 >> (i & 7);
      sock.write(Buffer.concat([u32(1 + bits.length), Buffer.from([5]), bits]));
    }

    while (buf.length >= 4) {
      const len = buf.readUInt32BE(0);
      if (len === 0) { buf = buf.subarray(4); continue; }
      if (buf.length < 4 + len) break;
      const msg = buf.subarray(4, 4 + len);
      buf = buf.subarray(4 + len);
      const id = msg[0];

      if (id === 2) {                      // interested
        sock.write(Buffer.concat([u32(1), Buffer.from([1])]));   // unchoke
      } else if (id === 6) {               // request
        const index = msg.readUInt32BE(1);
        const begin = msg.readUInt32BE(5);
        const length = msg.readUInt32BE(9);
        const start = index * pieceLen + begin;
        const data = payload.subarray(start, start + length);
        const reply = Buffer.concat([u32(9 + data.length), Buffer.from([7]), u32(index), u32(begin), data]);
        // --slow：每个块延迟一会儿，给「暂停/续传」测试留出时间
        if (slowMs > 0) setTimeout(() => { try { sock.write(reply); } catch (e) {} }, slowMs);
        else sock.write(reply);
      } else if (id === 20) {              // extended
        const extId = msg[1];
        if (extId === 0) {
          const dict = benc({ m: { ut_metadata: 1 }, metadata_size: benc(info).length });
          sock.write(Buffer.concat([u32(2 + dict.length), Buffer.from([20, 0]), dict]));
        } else if (extId === 1) {
          // ut_metadata 请求：{msg_type:0, piece:n}
          const text = msg.subarray(2).toString('latin1');
          const m = /\d+:piecei(\d+)e/.exec(text);
          const p = m ? parseInt(m[1], 10) : 0;
          const meta = benc(info);
          const slice = meta.subarray(p * 16384, Math.min((p + 1) * 16384, meta.length));
          const head = benc({ msg_type: 1, piece: p, total_size: meta.length });
          sock.write(Buffer.concat([u32(2 + head.length + slice.length), Buffer.from([20, 1]), head, slice]));
          console.log(`[seeder] 元数据分片 ${p} (${slice.length} 字节)`);
        }
      }
    }
  });
});
seeder.listen(seederPort, '127.0.0.1', () => {
  console.log(`[seeder] 127.0.0.1:${seederPort}，共 ${pieceCount} 块`);
});

console.log('');
console.log('magnet:', `magnet:?xt=urn:btih:${infoHash.toString('hex')}&dn=payload.bin&tr=${encodeURIComponent(announce)}`);
