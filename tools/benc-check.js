// 独立校验 .torrent：解析 bencode，打印 info 字典原始字节的 SHA-1。
// 用来交叉验证 Delphi 端算出的 info_hash（两边实现不同，能对上才算对）。
// 用法：node benc-check.js <文件.torrent>

const fs = require('fs');
const crypto = require('crypto');

const buf = fs.readFileSync(process.argv[2]);
let pos = 0;

function parse() {
  const c = String.fromCharCode(buf[pos]);
  if (c === 'i') {
    pos++;
    const s = pos;
    while (buf[pos] !== 0x65) pos++;
    const v = Number(buf.slice(s, pos).toString());
    pos++;
    return v;
  }
  if (c === 'l') {
    pos++;
    const a = [];
    while (buf[pos] !== 0x65) a.push(parse());
    pos++;
    return a;
  }
  if (c === 'd') {
    pos++;
    const o = new Map();
    while (buf[pos] !== 0x65) {
      const k = parse();          // 键是 Buffer
      const start = pos;
      const v = parse();
      o.set(k.toString('latin1'), { value: v, start, end: pos });
    }
    pos++;
    return o;
  }
  // 字符串
  const s = pos;
  while (buf[pos] !== 0x3a) pos++;
  const len = Number(buf.slice(s, pos).toString());
  pos++;
  const v = buf.slice(pos, pos + len);
  pos += len;
  return v;
}

const root = parse();
if (!(root instanceof Map) || !root.has('info')) {
  console.error('不是种子文件或缺少 info');
  process.exit(1);
}
const info = root.get('info');
const raw = buf.slice(info.start, info.end);
console.log('info 原始长度 :', raw.length);
console.log('node info_hash:', crypto.createHash('sha1').update(raw).digest('hex'));

// 顺便核对块数与名字
const d = info.value;
const name = d.get('name').value.toString('utf8');
const pieceLen = d.get('piece length').value;
const pieces = d.get('pieces').value;
const length = d.has('length') ? d.get('length').value : -1;
console.log('name          :', name);
console.log('piece length  :', pieceLen);
console.log('piece count   :', pieces.length / 20);
console.log('total length  :', length);
