// 测试用的最小 DHT 节点（BEP-5 / KRPC，UDP）：
// 对 ping / find_node / get_peers 都有回应，get_peers 直接返回「做种 peer」的地址。
// 目的：验证 Delphi 端的 DHT 客户端能按 info_hash 找到 peer（不依赖真实网络）。
//
// 用法：node dht-node.js <监听端口> <做种 peer 的端口> [info_hash 十六进制]

const dgram = require('dgram');
const path = require('path');

const listenPort = parseInt(process.argv[2] || '6881', 10);
const peerPort = parseInt(process.argv[3] || '6882', 10);
const wantHash = (process.argv[4] || '').toLowerCase();
const nextArg = process.argv.indexOf('--next');
const nextPort = nextArg > 0 ? parseInt(process.argv[nextArg + 1], 10) : 0;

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

function bdec(buf) {
  let i = 0;
  function val() {
    const c = String.fromCharCode(buf[i]);
    if (c === 'i') { i++; const s = i; while (buf[i] !== 0x65) i++; const n = Number(buf.slice(s, i).toString()); i++; return n; }
    if (c === 'l') { i++; const a = []; while (buf[i] !== 0x65) a.push(val()); i++; return a; }
    if (c === 'd') {
      i++; const o = {};
      while (buf[i] !== 0x65) { const k = val(); o[k.toString('latin1')] = val(); }
      i++; return o;
    }
    const s = i; while (buf[i] !== 0x3a) i++;
    const len = Number(buf.slice(s, i).toString());
    i++;
    const v = buf.slice(i, i + len);
    i += len;
    return v;
  }
  return val();
}

// 本节点 ID：20 字节
const myId = Buffer.alloc(20);
for (let i = 0; i < 20; i++) myId[i] = i * 7 + 3;

// 把自己（或 --next 指定的下一跳）作为「邻居」返回，模拟多跳 DHT
function selfNode() {
  const n = Buffer.alloc(26);
  myId.copy(n, 0);
  n[20] = 127; n[21] = 0; n[22] = 0; n[23] = 1;
  n.writeUInt16BE(nextPort > 0 ? nextPort : listenPort, 24);
  return n;
}

const sock = dgram.createSocket('udp4');

sock.on('message', (msg, rinfo) => {
  let req;
  try { req = bdec(msg); } catch (e) { return; }
  if (!req || !req.y || req.y.toString() !== 'q') return;   // 注意：bencode 解出来是 Buffer

  const q = req.q ? req.q.toString() : '';
  const t = req.t;
  const args = req.a || {};
  const senderId = args.id ? args.id.toString('hex').slice(0, 8) : '?';

  let r;
  if (q === 'ping') {
    r = { id: myId };
  } else if (q === 'find_node') {
    r = { id: myId, nodes: selfNode() };
  } else if (q === 'get_peers') {
    const ih = args.info_hash ? args.info_hash.toString('hex').toLowerCase() : '';
    console.log(`[dht] get_peers ${ih} <- ${senderId}`);
    if (nextPort > 0) {
      // 链式模式：只给邻居，不给 peer，逼客户端继续往下问
      r = { id: myId, token: Buffer.from('tok'), nodes: selfNode() };
      console.log(`[dht]   -> 只给邻居 127.0.0.1:${nextPort}`);
    } else if (wantHash && ih !== wantHash) {
      // 不是我们要的 hash：只回节点，不给 peer
      r = { id: myId, token: Buffer.from('tok'), nodes: selfNode() };
    } else {
      const peer = Buffer.alloc(6);
      peer[0] = 127; peer[1] = 0; peer[2] = 0; peer[3] = 1;
      peer.writeUInt16BE(peerPort, 4);
      r = { id: myId, token: Buffer.from('tok'), values: [peer] };
      console.log(`[dht]   -> 给出 peer 127.0.0.1:${peerPort}`);
    }
  } else {
    return;
  }

  const reply = benc({ t: t || Buffer.from('aa'), y: 'r', r });
  sock.send(reply, rinfo.port, rinfo.address);
});

sock.bind(listenPort, '127.0.0.1', () => {
  console.log(`[dht] 监听 127.0.0.1:${listenPort}，做种 peer 端口 ${peerPort}`);
});
