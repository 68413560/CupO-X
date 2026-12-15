/// Self-contained ES6+ JavaScript runtime prelude injected into every CatVodOpen
/// spider sandbox (iOS/macOS `JavaScriptCore`, Android offscreen `WebView`, and
/// desktop `node` worker).
///
/// Provides 100% deterministic, zero-external-dependency implementations of:
/// - `req(url, options)` / `http(url, options)` bridged to Dart `Dio` + `DohResolver`
/// - `pdfh(html, rule)` / `pdfa(html, rule)` / `pd(html, rule, baseUrl)` + `cheerio.load`
/// - `CryptoJS` (`AES` CBC/ECB PKCS7/Zero/NoPadding, `MD5`, `SHA1`, `SHA256`,
///   `HmacSHA256`, `enc.Utf8/Base64/Hex/Latin1`)
/// - `base64Encode` / `base64Decode` / `md5X` / `aesX` / `joinUrl`
/// - `local.get(ns, key)` / `local.set(ns, key, val)` / `local.delete(ns, key)`
const String kCatVodJsPrelude = r'''
(function (global) {
  'use strict';

  if (global.__cupoPreludeLoaded) return;
  global.__cupoPreludeLoaded = true;

  // -------------------------------------------------------------------------
  // UTF-8 & Base64 helpers (works identically in JSC, WebView, Node, JXA)
  // -------------------------------------------------------------------------
  const B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  const B64_LOOKUP = new Int16Array(128).fill(-1);
  for (let i = 0; i < B64_CHARS.length; i++) B64_LOOKUP[B64_CHARS.charCodeAt(i)] = i;

  function utf8ToBytes(str) {
    const s = String(str == null ? '' : str);
    const out = [];
    for (let i = 0; i < s.length; i++) {
      let c = s.charCodeAt(i);
      if (c < 0x80) {
        out.push(c);
      } else if (c < 0x800) {
        out.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f));
      } else if ((c & 0xfc00) === 0xd800 && i + 1 < s.length && (s.charCodeAt(i + 1) & 0xfc00) === 0xdc00) {
        c = 0x10000 + ((c & 0x3ff) << 10) + (s.charCodeAt(++i) & 0x3ff);
        out.push(
          0xf0 | (c >> 18),
          0x80 | ((c >> 12) & 0x3f),
          0x80 | ((c >> 6) & 0x3f),
          0x80 | (c & 0x3f)
        );
      } else {
        out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
      }
    }
    return new Uint8Array(out);
  }

  function bytesToUtf8(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length;) {
      const b0 = bytes[i++];
      if (b0 < 0x80) {
        out += String.fromCharCode(b0);
      } else if ((b0 & 0xe0) === 0xc0 && i < bytes.length) {
        const b1 = bytes[i++];
        out += String.fromCharCode(((b0 & 0x1f) << 6) | (b1 & 0x3f));
      } else if ((b0 & 0xf0) === 0xe0 && i + 1 < bytes.length) {
        const b1 = bytes[i++], b2 = bytes[i++];
        out += String.fromCharCode(((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f));
      } else if ((b0 & 0xf8) === 0xf0 && i + 2 < bytes.length) {
        const b1 = bytes[i++], b2 = bytes[i++], b3 = bytes[i++];
        let cp = ((b0 & 0x07) << 18) | ((b1 & 0x3f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f);
        cp -= 0x10000;
        out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff));
      } else {
        out += String.fromCharCode(b0);
      }
    }
    return out;
  }

  function bytesToBase64(bytes) {
    let out = '';
    const len = bytes.length;
    for (let i = 0; i < len; i += 3) {
      const a = bytes[i];
      const b = i + 1 < len ? bytes[i + 1] : 0;
      const c = i + 2 < len ? bytes[i + 2] : 0;
      const n = (a << 16) | (b << 8) | c;
      out += B64_CHARS[(n >> 18) & 63];
      out += B64_CHARS[(n >> 12) & 63];
      out += i + 1 < len ? B64_CHARS[(n >> 6) & 63] : '=';
      out += i + 2 < len ? B64_CHARS[n & 63] : '=';
    }
    return out;
  }

  function base64ToBytes(str) {
    const clean = String(str == null ? '' : str)
      .replace(/[\r\n\s]/g, '')
      .replace(/-/g, '+')
      .replace(/_/g, '/');
    const out = [];
    for (let i = 0; i < clean.length; i += 4) {
      const c0 = clean.charCodeAt(i);
      const c1 = clean.charCodeAt(i + 1);
      const c2 = clean.charCodeAt(i + 2);
      const c3 = clean.charCodeAt(i + 3);
      const v0 = c0 < 128 ? B64_LOOKUP[c0] : -1;
      const v1 = c1 < 128 ? B64_LOOKUP[c1] : -1;
      const v2 = c2 < 128 ? B64_LOOKUP[c2] : -1;
      const v3 = c3 < 128 ? B64_LOOKUP[c3] : -1;
      if (v0 < 0 || v1 < 0) break;
      out.push((v0 << 2) | (v1 >> 4));
      if (v2 >= 0) {
        out.push(((v1 & 15) << 4) | (v2 >> 2));
        if (v3 >= 0) out.push(((v2 & 3) << 6) | v3);
      }
    }
    return new Uint8Array(out);
  }

  function bytesToHex(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length; i++) {
      out += (bytes[i] < 16 ? '0' : '') + bytes[i].toString(16);
    }
    return out;
  }

  function hexToBytes(hex) {
    const clean = String(hex == null ? '' : hex).replace(/[^0-9a-fA-F]/g, '');
    const out = new Uint8Array(Math.floor(clean.length / 2));
    for (let i = 0; i < out.length; i++) {
      out[i] = parseInt(clean.substr(i * 2, 2), 16);
    }
    return out;
  }

  function latin1ToBytes(str) {
    const s = String(str == null ? '' : str);
    const out = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i) & 0xff;
    return out;
  }

  function bytesToLatin1(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  }

  global.base64Encode = function (str) {
    return bytesToBase64(utf8ToBytes(str));
  };
  global.base64Decode = function (str) {
    return bytesToUtf8(base64ToBytes(str));
  };
  if (typeof global.btoa !== 'function') {
    global.btoa = function (s) { return bytesToBase64(latin1ToBytes(s)); };
  }
  if (typeof global.atob !== 'function') {
    global.atob = function (s) { return bytesToLatin1(base64ToBytes(s)); };
  }

  // -------------------------------------------------------------------------
  // CryptoJS (WordArray, enc, MD5, SHA1, SHA256, HmacSHA256, AES CBC/ECB)
  // -------------------------------------------------------------------------
  function WordArray(words, sigBytes) {
    this.words = words || [];
    this.sigBytes = sigBytes != null ? sigBytes : this.words.length * 4;
  }
  WordArray.fromBytes = function (bytes) {
    const words = [];
    for (let i = 0; i < bytes.length; i++) {
      words[i >>> 2] = (words[i >>> 2] || 0) | ((bytes[i] & 0xff) << (24 - (i % 4) * 8));
    }
    return new WordArray(words, bytes.length);
  };
  WordArray.prototype.toBytes = function () {
    const out = new Uint8Array(this.sigBytes);
    for (let i = 0; i < this.sigBytes; i++) {
      out[i] = ((this.words[i >>> 2] || 0) >>> (24 - (i % 4) * 8)) & 0xff;
    }
    return out;
  };
  WordArray.prototype.clone = function () {
    return new WordArray(this.words.slice(), this.sigBytes);
  };
  WordArray.prototype.toString = function (encoder) {
    return (encoder || encHex).stringify(this);
  };

  const encHex = {
    parse: function (s) { return WordArray.fromBytes(hexToBytes(s)); },
    stringify: function (wa) { return bytesToHex(wa.toBytes()); }
  };
  const encUtf8 = {
    parse: function (s) { return WordArray.fromBytes(utf8ToBytes(s)); },
    stringify: function (wa) { return bytesToUtf8(wa.toBytes()); }
  };
  const encBase64 = {
    parse: function (s) { return WordArray.fromBytes(base64ToBytes(s)); },
    stringify: function (wa) { return bytesToBase64(wa.toBytes()); }
  };
  const encLatin1 = {
    parse: function (s) { return WordArray.fromBytes(latin1ToBytes(s)); },
    stringify: function (wa) { return bytesToLatin1(wa.toBytes()); }
  };

  function toInputBytes(msg) {
    if (msg instanceof WordArray) return msg.toBytes();
    if (msg instanceof Uint8Array) return msg;
    return utf8ToBytes(msg);
  }

  // MD5
  const MD5_S = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
  ];
  const MD5_K = new Uint32Array(64);
  for (let i = 0; i < 64; i++) MD5_K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 0x100000000) >>> 0;

  function md5Bytes(data) {
    const len = data.length;
    const bitLen = len * 8;
    const padLen = ((56 - ((len + 1) % 64)) + 64) % 64;
    const buf = new Uint8Array(len + 1 + padLen + 8);
    buf.set(data);
    buf[len] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setUint32(buf.length - 8, bitLen >>> 0, true);
    dv.setUint32(buf.length - 4, Math.floor(bitLen / 0x100000000) >>> 0, true);

    let a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
    const M = new Uint32Array(16);
    for (let o = 0; o < buf.length; o += 64) {
      for (let j = 0; j < 16; j++) M[j] = dv.getUint32(o + j * 4, true);
      let A = a0, B = b0, C = c0, D = d0;
      for (let i = 0; i < 64; i++) {
        let F, g;
        if (i < 16) { F = (B & C) | ((~B) & D); g = i; }
        else if (i < 32) { F = (D & B) | ((~D) & C); g = (5 * i + 1) % 16; }
        else if (i < 48) { F = B ^ C ^ D; g = (3 * i + 5) % 16; }
        else { F = C ^ (B | (~D)); g = (7 * i) % 16; }
        const sum = (A + F + MD5_K[i] + M[g]) >>> 0;
        A = D; D = C; C = B;
        B = (B + (((sum << MD5_S[i]) | (sum >>> (32 - MD5_S[i]))) >>> 0)) >>> 0;
      }
      a0 = (a0 + A) >>> 0;
      b0 = (b0 + B) >>> 0;
      c0 = (c0 + C) >>> 0;
      d0 = (d0 + D) >>> 0;
    }
    const out = new Uint8Array(16);
    const odv = new DataView(out.buffer);
    odv.setUint32(0, a0, true);
    odv.setUint32(4, b0, true);
    odv.setUint32(8, c0, true);
    odv.setUint32(12, d0, true);
    return out;
  }

  // SHA-1
  function sha1Bytes(data) {
    const len = data.length;
    const bitLen = len * 8;
    const padLen = ((56 - ((len + 1) % 64)) + 64) % 64;
    const buf = new Uint8Array(len + 1 + padLen + 8);
    buf.set(data);
    buf[len] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setUint32(buf.length - 8, Math.floor(bitLen / 0x100000000) >>> 0, false);
    dv.setUint32(buf.length - 4, bitLen >>> 0, false);

    let h0 = 0x67452301, h1 = 0xefcdab89, h2 = 0x98badcfe, h3 = 0x10325476, h4 = 0xc3d2e1f0;
    const W = new Uint32Array(80);
    for (let o = 0; o < buf.length; o += 64) {
      for (let i = 0; i < 16; i++) W[i] = dv.getUint32(o + i * 4, false);
      for (let i = 16; i < 80; i++) {
        const v = W[i - 3] ^ W[i - 8] ^ W[i - 14] ^ W[i - 16];
        W[i] = ((v << 1) | (v >>> 31)) >>> 0;
      }
      let a = h0, b = h1, c = h2, d = h3, e = h4;
      for (let i = 0; i < 80; i++) {
        let f, k;
        if (i < 20) { f = (b & c) | ((~b) & d); k = 0x5a827999; }
        else if (i < 40) { f = b ^ c ^ d; k = 0x6ed9eba1; }
        else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8f1bbcdc; }
        else { f = b ^ c ^ d; k = 0xca62c1d6; }
        const tmp = ((((a << 5) | (a >>> 27)) >>> 0) + f + e + k + W[i]) >>> 0;
        e = d; d = c; c = ((b << 30) | (b >>> 2)) >>> 0; b = a; a = tmp;
      }
      h0 = (h0 + a) >>> 0; h1 = (h1 + b) >>> 0; h2 = (h2 + c) >>> 0;
      h3 = (h3 + d) >>> 0; h4 = (h4 + e) >>> 0;
    }
    const out = new Uint8Array(20);
    const odv = new DataView(out.buffer);
    odv.setUint32(0, h0, false); odv.setUint32(4, h1, false);
    odv.setUint32(8, h2, false); odv.setUint32(12, h3, false);
    odv.setUint32(16, h4, false);
    return out;
  }

  // SHA-256
  const SHA256_K = new Uint32Array([
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
  ]);

  function sha256Bytes(data) {
    const len = data.length;
    const bitLen = len * 8;
    const padLen = ((56 - ((len + 1) % 64)) + 64) % 64;
    const buf = new Uint8Array(len + 1 + padLen + 8);
    buf.set(data);
    buf[len] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setUint32(buf.length - 8, Math.floor(bitLen / 0x100000000) >>> 0, false);
    dv.setUint32(buf.length - 4, bitLen >>> 0, false);

    let h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
    let h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;
    const W = new Uint32Array(64);
    for (let o = 0; o < buf.length; o += 64) {
      for (let i = 0; i < 16; i++) W[i] = dv.getUint32(o + i * 4, false);
      for (let i = 16; i < 64; i++) {
        const w15 = W[i - 15], w2 = W[i - 2];
        const s0 = (((w15 >>> 7) | (w15 << 25)) ^ ((w15 >>> 18) | (w15 << 14)) ^ (w15 >>> 3)) >>> 0;
        const s1 = (((w2 >>> 17) | (w2 << 15)) ^ ((w2 >>> 19) | (w2 << 13)) ^ (w2 >>> 10)) >>> 0;
        W[i] = (W[i - 16] + s0 + W[i - 7] + s1) >>> 0;
      }
      let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
      for (let i = 0; i < 64; i++) {
        const S1 = (((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7))) >>> 0;
        const ch = ((e & f) ^ ((~e) & g)) >>> 0;
        const t1 = (h + S1 + ch + SHA256_K[i] + W[i]) >>> 0;
        const S0 = (((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10))) >>> 0;
        const maj = ((a & b) ^ (a & c) ^ (b & c)) >>> 0;
        const t2 = (S0 + maj) >>> 0;
        h = g; g = f; f = e; e = (d + t1) >>> 0;
        d = c; c = b; b = a; a = (t1 + t2) >>> 0;
      }
      h0 = (h0 + a) >>> 0; h1 = (h1 + b) >>> 0; h2 = (h2 + c) >>> 0; h3 = (h3 + d) >>> 0;
      h4 = (h4 + e) >>> 0; h5 = (h5 + f) >>> 0; h6 = (h6 + g) >>> 0; h7 = (h7 + h) >>> 0;
    }
    const out = new Uint8Array(32);
    const odv = new DataView(out.buffer);
    odv.setUint32(0, h0, false); odv.setUint32(4, h1, false);
    odv.setUint32(8, h2, false); odv.setUint32(12, h3, false);
    odv.setUint32(16, h4, false); odv.setUint32(20, h5, false);
    odv.setUint32(24, h6, false); odv.setUint32(28, h7, false);
    return out;
  }

  function hmacSha256Bytes(msgBytes, keyBytes) {
    let k = keyBytes.length > 64 ? sha256Bytes(keyBytes) : keyBytes;
    const ipad = new Uint8Array(64 + msgBytes.length);
    const opad = new Uint8Array(64 + 32);
    for (let i = 0; i < 64; i++) {
      const kb = i < k.length ? k[i] : 0;
      ipad[i] = kb ^ 0x36;
      opad[i] = kb ^ 0x5c;
    }
    ipad.set(msgBytes, 64);
    opad.set(sha256Bytes(ipad), 64);
    return sha256Bytes(opad);
  }

  // AES-128 / AES-192 / AES-256 (CBC & ECB, PKCS7 / ZeroPadding / NoPadding)
  const AES_SBOX = new Uint8Array([
    0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
    0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
    0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
    0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
    0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
    0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
    0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
    0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
    0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
    0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
    0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
    0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
    0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
    0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
    0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
    0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16
  ]);
  const AES_INV_SBOX = new Uint8Array(256);
  for (let i = 0; i < 256; i++) AES_INV_SBOX[AES_SBOX[i]] = i;
  const AES_RCON = [0x00,0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1b,0x36];

  function xtime(a) { return ((a << 1) ^ ((a & 0x80) ? 0x1b : 0)) & 0xff; }
  function gmul(a, b) {
    let p = 0;
    for (let i = 0; i < 8; i++) {
      if (b & 1) p ^= a;
      a = xtime(a);
      b >>>= 1;
    }
    return p;
  }

  function normalizeAesKey(keyBytes) {
    if (keyBytes.length === 16 || keyBytes.length === 24 || keyBytes.length === 32) return keyBytes;
    const target = keyBytes.length <= 16 ? 16 : (keyBytes.length <= 24 ? 24 : 32);
    const out = new Uint8Array(target);
    out.set(keyBytes.subarray(0, Math.min(keyBytes.length, target)));
    return out;
  }

  function expandAesKey(rawKey) {
    const key = normalizeAesKey(rawKey);
    const nk = key.length >>> 2;
    const nr = nk + 6;
    const w = new Uint8Array(16 * (nr + 1));
    w.set(key);
    for (let i = nk; i < 4 * (nr + 1); i++) {
      let t0 = w[(i - 1) * 4], t1 = w[(i - 1) * 4 + 1], t2 = w[(i - 1) * 4 + 2], t3 = w[(i - 1) * 4 + 3];
      if (i % nk === 0) {
        const tmp = t0;
        t0 = AES_SBOX[t1] ^ AES_RCON[i / nk];
        t1 = AES_SBOX[t2];
        t2 = AES_SBOX[t3];
        t3 = AES_SBOX[tmp];
      } else if (nk > 6 && i % nk === 4) {
        t0 = AES_SBOX[t0]; t1 = AES_SBOX[t1]; t2 = AES_SBOX[t2]; t3 = AES_SBOX[t3];
      }
      w[i * 4]     = w[(i - nk) * 4]     ^ t0;
      w[i * 4 + 1] = w[(i - nk) * 4 + 1] ^ t1;
      w[i * 4 + 2] = w[(i - nk) * 4 + 2] ^ t2;
      w[i * 4 + 3] = w[(i - nk) * 4 + 3] ^ t3;
    }
    return { w, nr };
  }

  function aesEncryptBlock(block, w, nr) {
    const s = new Uint8Array(block);
    for (let i = 0; i < 16; i++) s[i] ^= w[i];
    for (let round = 1; round <= nr; round++) {
      for (let i = 0; i < 16; i++) s[i] = AES_SBOX[s[i]];
      // ShiftRows
      let t = s[1]; s[1] = s[5]; s[5] = s[9]; s[9] = s[13]; s[13] = t;
      t = s[2]; s[2] = s[10]; s[10] = t; t = s[6]; s[6] = s[14]; s[14] = t;
      t = s[15]; s[15] = s[11]; s[11] = s[7]; s[7] = s[3]; s[3] = t;
      // MixColumns
      if (round < nr) {
        for (let c = 0; c < 4; c++) {
          const i = c * 4;
          const a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3];
          const x = a0 ^ a1 ^ a2 ^ a3;
          s[i]     ^= x ^ xtime(a0 ^ a1);
          s[i + 1] ^= x ^ xtime(a1 ^ a2);
          s[i + 2] ^= x ^ xtime(a2 ^ a3);
          s[i + 3] ^= x ^ xtime(a3 ^ a0);
        }
      }
      const rk = round * 16;
      for (let i = 0; i < 16; i++) s[i] ^= w[rk + i];
    }
    return s;
  }

  function aesDecryptBlock(block, w, nr) {
    const s = new Uint8Array(block);
    const rkLast = nr * 16;
    for (let i = 0; i < 16; i++) s[i] ^= w[rkLast + i];
    for (let round = nr - 1; round >= 0; round--) {
      // InvShiftRows
      let t = s[13]; s[13] = s[9]; s[9] = s[5]; s[5] = s[1]; s[1] = t;
      t = s[2]; s[2] = s[10]; s[10] = t; t = s[6]; s[6] = s[14]; s[14] = t;
      t = s[3]; s[3] = s[7]; s[7] = s[11]; s[11] = s[15]; s[15] = t;
      for (let i = 0; i < 16; i++) s[i] = AES_INV_SBOX[s[i]];
      const rk = round * 16;
      for (let i = 0; i < 16; i++) s[i] ^= w[rk + i];
      if (round > 0) {
        for (let c = 0; c < 4; c++) {
          const i = c * 4;
          const a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3];
          s[i]     = gmul(a0, 14) ^ gmul(a1, 11) ^ gmul(a2, 13) ^ gmul(a3, 9);
          s[i + 1] = gmul(a0, 9)  ^ gmul(a1, 14) ^ gmul(a2, 11) ^ gmul(a3, 13);
          s[i + 2] = gmul(a0, 13) ^ gmul(a1, 9)  ^ gmul(a2, 14) ^ gmul(a3, 11);
          s[i + 3] = gmul(a0, 11) ^ gmul(a1, 13) ^ gmul(a2, 9)  ^ gmul(a3, 14);
        }
      }
    }
    return s;
  }

  function applyPadding(bytes, padName) {
    if (padName === 'NoPadding') {
      if (bytes.length % 16 === 0) return bytes;
      const out = new Uint8Array(bytes.length + (16 - (bytes.length % 16)));
      out.set(bytes);
      return out;
    }
    if (padName === 'ZeroPadding') {
      const rem = bytes.length % 16;
      const pad = rem === 0 ? 0 : 16 - rem;
      const out = new Uint8Array(bytes.length + pad);
      out.set(bytes);
      return out;
    }
    // PKCS7
    const pad = 16 - (bytes.length % 16);
    const out = new Uint8Array(bytes.length + pad);
    out.set(bytes);
    out.fill(pad, bytes.length);
    return out;
  }

  function removePadding(bytes, padName) {
    if (bytes.length === 0) return bytes;
    if (padName === 'NoPadding') return bytes;
    if (padName === 'ZeroPadding') {
      let end = bytes.length;
      while (end > 0 && bytes[end - 1] === 0) end--;
      return bytes.subarray(0, end);
    }
    // PKCS7
    const pad = bytes[bytes.length - 1];
    if (pad < 1 || pad > 16 || pad > bytes.length) return bytes;
    for (let i = bytes.length - pad; i < bytes.length; i++) {
      if (bytes[i] !== pad) return bytes;
    }
    return bytes.subarray(0, bytes.length - pad);
  }

  function aesCrypt(isEncrypt, dataBytes, keyBytes, cfg) {
    const mode = (cfg && cfg.mode && cfg.mode.name) || 'CBC';
    const padName = (cfg && cfg.padding && cfg.padding.name) || 'Pkcs7';
    const { w, nr } = expandAesKey(keyBytes);
    const ivRaw = cfg && cfg.iv ? toInputBytes(cfg.iv) : new Uint8Array(16);
    const iv = new Uint8Array(16);
    iv.set(ivRaw.subarray(0, Math.min(16, ivRaw.length)));

    if (isEncrypt) {
      const padded = applyPadding(dataBytes, padName);
      const out = new Uint8Array(padded.length);
      let prev = iv;
      for (let off = 0; off < padded.length; off += 16) {
        const block = padded.slice(off, off + 16);
        if (mode === 'CBC') {
          for (let i = 0; i < 16; i++) block[i] ^= prev[i];
        }
        const enc = aesEncryptBlock(block, w, nr);
        out.set(enc, off);
        prev = enc;
      }
      return out;
    } else {
      const len = dataBytes.length - (dataBytes.length % 16);
      const out = new Uint8Array(len);
      let prev = iv;
      for (let off = 0; off < len; off += 16) {
        const block = dataBytes.subarray(off, off + 16);
        const dec = aesDecryptBlock(block, w, nr);
        if (mode === 'CBC') {
          for (let i = 0; i < 16; i++) dec[i] ^= prev[i];
          prev = block;
        }
        out.set(dec, off);
      }
      return removePadding(out, padName);
    }
  }

  function CipherParams(ciphertext) {
    this.ciphertext = ciphertext;
  }
  CipherParams.prototype.toString = function (formatter) {
    if (formatter && typeof formatter.stringify === 'function') {
      return formatter.stringify(this.ciphertext);
    }
    return encBase64.stringify(this.ciphertext);
  };

  const CryptoJS = {
    lib: { WordArray, CipherParams },
    enc: { Utf8: encUtf8, Base64: encBase64, Hex: encHex, Latin1: encLatin1 },
    mode: { CBC: { name: 'CBC' }, ECB: { name: 'ECB' } },
    pad: {
      Pkcs7: { name: 'Pkcs7' },
      NoPadding: { name: 'NoPadding' },
      ZeroPadding: { name: 'ZeroPadding' }
    },
    MD5: function (msg) { return WordArray.fromBytes(md5Bytes(toInputBytes(msg))); },
    SHA1: function (msg) { return WordArray.fromBytes(sha1Bytes(toInputBytes(msg))); },
    SHA256: function (msg) { return WordArray.fromBytes(sha256Bytes(toInputBytes(msg))); },
    HmacSHA256: function (msg, key) {
      return WordArray.fromBytes(hmacSha256Bytes(toInputBytes(msg), toInputBytes(key)));
    },
    AES: {
      encrypt: function (message, key, cfg) {
        const encBytes = aesCrypt(true, toInputBytes(message), toInputBytes(key), cfg || {});
        return new CipherParams(WordArray.fromBytes(encBytes));
      },
      decrypt: function (ciphertext, key, cfg) {
        let ctBytes;
        if (ciphertext && ciphertext.ciphertext instanceof WordArray) {
          ctBytes = ciphertext.ciphertext.toBytes();
        } else if (ciphertext instanceof WordArray) {
          ctBytes = ciphertext.toBytes();
        } else {
          ctBytes = base64ToBytes(String(ciphertext == null ? '' : ciphertext));
        }
        const decBytes = aesCrypt(false, ctBytes, toInputBytes(key), cfg || {});
        return WordArray.fromBytes(decBytes);
      }
    }
  };
  global.CryptoJS = CryptoJS;
  global.md5X = function (text) {
    return bytesToHex(md5Bytes(utf8ToBytes(text)));
  };
  global.aesX = function (mode, encrypt, input, inBase64, key, iv, outBase64) {
    const m = String(mode || 'AES/CBC/PKCS7').toUpperCase();
    const isEcb = m.indexOf('ECB') >= 0;
    const isZero = m.indexOf('ZERO') >= 0;
    const isNoPad = m.indexOf('NOPAD') >= 0;
    const inBytes = inBase64 ? base64ToBytes(input) : utf8ToBytes(input);
    const cfg = {
      mode: isEcb ? CryptoJS.mode.ECB : CryptoJS.mode.CBC,
      padding: isNoPad ? CryptoJS.pad.NoPadding : (isZero ? CryptoJS.pad.ZeroPadding : CryptoJS.pad.Pkcs7),
      iv: iv ? WordArray.fromBytes(utf8ToBytes(iv)) : undefined
    };
    const out = aesCrypt(Boolean(encrypt), inBytes, utf8ToBytes(key), cfg);
    return outBase64 ? bytesToBase64(out) : bytesToUtf8(out);
  };

  // -------------------------------------------------------------------------
  // URL Join helper
  // -------------------------------------------------------------------------
  function joinUrl(base, rel) {
    const r = String(rel == null ? '' : rel).trim();
    if (!r) return '';
    if (/^(https?:|magnet:|ed2k:|push:|ftp:|data:|javascript:)/i.test(r)) return r;
    const b = String(base == null ? '' : base).trim();
    if (!b) return r;
    const m = b.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/([^\/?#]+)(\/[^?#]*)?/);
    if (!m) return r;
    const scheme = m[1], auth = m[2], basePath = m[3] || '/';
    if (r.startsWith('//')) return scheme + ':' + r;
    let combined;
    if (r.startsWith('/')) {
      combined = r;
    } else if (r.startsWith('?')) {
      combined = basePath + r;
    } else {
      const dir = basePath.substring(0, basePath.lastIndexOf('/') + 1);
      combined = dir + r;
    }
    const qIdx = combined.indexOf('?');
    const pathOnly = qIdx >= 0 ? combined.substring(0, qIdx) : combined;
    const queryPart = qIdx >= 0 ? combined.substring(qIdx) : '';
    const segs = [];
    for (const seg of pathOnly.split('/')) {
      if (seg === '' || seg === '.') continue;
      if (seg === '..') { if (segs.length) segs.pop(); }
      else segs.push(seg);
    }
    return scheme + '://' + auth + '/' + segs.join('/') + queryPart;
  }
  global.joinUrl = joinUrl;

  // -------------------------------------------------------------------------
  // Pure-JS HTML5-tolerant DOM Parser & TVBox/drpy/CatVod pdfa / pdfh / pd
  // -------------------------------------------------------------------------
  const VOID_TAGS = new Set([
    'area','base','br','col','embed','hr','img','input','link','meta','param','source','track','wbr'
  ]);
  const HTML_ENTITIES = {
    '&amp;': '&', '&lt;': '<', '&gt;': '>', '&quot;': '"', '&#39;': "'", '&apos;': "'", '&nbsp;': ' '
  };
  function decodeEntities(s) {
    if (!s || s.indexOf('&') < 0) return s || '';
    return s.replace(/&(?:#x([0-9a-fA-F]+)|#(\d+)|([a-zA-Z]+));/g, function (m, hex, dec) {
      if (hex) return String.fromCodePoint(parseInt(hex, 16));
      if (dec) return String.fromCodePoint(parseInt(dec, 10));
      return HTML_ENTITIES[m] || m;
    });
  }

  function parseHtmlDom(html) {
    const src = String(html == null ? '' : html);
    const root = { type: 'root', tag: '#root', attrs: {}, children: [], parent: null };
    const stack = [root];
    let i = 0;
    const len = src.length;
    while (i < len) {
      const lt = src.indexOf('<', i);
      if (lt < 0) {
        if (i < len) stack[stack.length - 1].children.push({ type: 'text', text: src.substring(i) });
        break;
      }
      if (lt > i) {
        stack[stack.length - 1].children.push({ type: 'text', text: src.substring(i, lt) });
      }
      if (src.startsWith('<!--', lt)) {
        const end = src.indexOf('-->', lt + 4);
        i = end < 0 ? len : end + 3;
        continue;
      }
      if (src.startsWith('<!', lt) || src.startsWith('<?', lt)) {
        const gt = src.indexOf('>', lt + 2);
        i = gt < 0 ? len : gt + 1;
        continue;
      }
      if (src[lt + 1] === '/') {
        const gt = src.indexOf('>', lt + 2);
        const closeTag = (gt < 0 ? src.substring(lt + 2) : src.substring(lt + 2, gt)).trim().toLowerCase();
        for (let k = stack.length - 1; k >= 1; k--) {
          if (stack[k].tag === closeTag) {
            stack.length = k;
            break;
          }
        }
        i = gt < 0 ? len : gt + 1;
        continue;
      }
      // Opening tag
      let p = lt + 1;
      while (p < len && /[A-Za-z0-9:-]/.test(src[p])) p++;
      const tag = src.substring(lt + 1, p).toLowerCase();
      if (!tag) {
        stack[stack.length - 1].children.push({ type: 'text', text: '<' });
        i = lt + 1;
        continue;
      }
      const attrs = {};
      let selfClose = false;
      while (p < len) {
        while (p < len && /\s/.test(src[p])) p++;
        if (p >= len) break;
        if (src[p] === '>') { p++; break; }
        if (src[p] === '/' && src[p + 1] === '>') { selfClose = true; p += 2; break; }
        let aStart = p;
        while (p < len && !/[\s=\/>]/.test(src[p])) p++;
        const aName = src.substring(aStart, p).toLowerCase();
        while (p < len && /\s/.test(src[p])) p++;
        let aVal = '';
        if (src[p] === '=') {
          p++;
          while (p < len && /\s/.test(src[p])) p++;
          if (src[p] === '"' || src[p] === "'") {
            const q = src[p++];
            const vStart = p;
            const vEnd = src.indexOf(q, p);
            if (vEnd < 0) { aVal = src.substring(vStart); p = len; }
            else { aVal = src.substring(vStart, vEnd); p = vEnd + 1; }
          } else {
            const vStart = p;
            while (p < len && !/[\s>]/.test(src[p])) p++;
            aVal = src.substring(vStart, p);
          }
        }
        if (aName) attrs[aName] = decodeEntities(aVal);
      }
      const node = { type: 'el', tag, attrs, children: [], parent: stack[stack.length - 1] };
      stack[stack.length - 1].children.push(node);
      if (tag === 'script' || tag === 'style') {
        const closeRe = new RegExp('</' + tag + '\\s*>', 'i');
        const rest = src.substring(p);
        const m = closeRe.exec(rest);
        if (m) {
          node.children.push({ type: 'text', text: rest.substring(0, m.index) });
          i = p + m.index + m[0].length;
        } else {
          node.children.push({ type: 'text', text: rest });
          i = len;
        }
        continue;
      }
      if (!selfClose && !VOID_TAGS.has(tag)) {
        stack.push(node);
      }
      i = p;
    }
    return root;
  }

  function serializeInnerHtml(node) {
    let out = '';
    for (const c of node.children || []) {
      if (c.type === 'text') out += c.text;
      else out += serializeOuterHtml(c);
    }
    return out;
  }

  function serializeOuterHtml(node) {
    if (node.type === 'root') return serializeInnerHtml(node);
    if (node.type === 'text') return node.text;
    let out = '<' + node.tag;
    for (const k of Object.keys(node.attrs || {})) {
      const v = String(node.attrs[k] == null ? '' : node.attrs[k]).replace(/"/g, '&quot;');
      out += ' ' + k + '="' + v + '"';
    }
    if (VOID_TAGS.has(node.tag)) return out + '>';
    return out + '>' + serializeInnerHtml(node) + '</' + node.tag + '>';
  }

  function extractText(node, excludeSet) {
    if (excludeSet && excludeSet.has(node)) return '';
    if (node.type === 'text') return decodeEntities(node.text);
    let out = '';
    for (const c of node.children || []) out += extractText(c, excludeSet);
    return out;
  }

  function parseSimpleSelector(sel) {
    const out = { tag: null, id: null, classes: [], attrs: [], eq: null, first: false, last: false };
    let s = sel.trim();
    const eqMatch = s.match(/:eq\(\s*(-?\d+)\s*\)/i);
    if (eqMatch) { out.eq = parseInt(eqMatch[1], 10); s = s.replace(eqMatch[0], ''); }
    if (/:first\b/i.test(s)) { out.first = true; s = s.replace(/:first\b/i, ''); }
    if (/:last\b/i.test(s)) { out.last = true; s = s.replace(/:last\b/i, ''); }
    // Attribute selectors
    s = s.replace(/\[\s*([A-Za-z0-9_:-]+)\s*(?:([*^$|~]?=)\s*(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\s*\]/g,
      function (_, name, op, q1, q2, q3) {
        out.attrs.push({ name: name.toLowerCase(), op: op || '', val: q1 ?? q2 ?? (q3 ? q3.trim() : '') });
        return '';
      });
    // ID & classes & tag
    const idMatch = s.match(/#([A-Za-z0-9_-]+)/);
    if (idMatch) { out.id = idMatch[1]; s = s.replace(idMatch[0], ''); }
    s = s.replace(/\.([A-Za-z0-9_-]+)/g, function (_, cls) { out.classes.push(cls); return ''; });
    const tag = s.trim().toLowerCase();
    if (tag && tag !== '*') out.tag = tag;
    return out;
  }

  function matchesSimple(node, spec) {
    if (node.type !== 'el') return false;
    if (spec.tag && node.tag !== spec.tag) return false;
    if (spec.id && node.attrs.id !== spec.id) return false;
    if (spec.classes.length) {
      const clsList = (node.attrs.class || '').split(/\s+/).filter(Boolean);
      for (const c of spec.classes) {
        if (clsList.indexOf(c) < 0) return false;
      }
    }
    for (const a of spec.attrs) {
      if (!(a.name in node.attrs)) return false;
      const v = String(node.attrs[a.name] || '');
      if (a.op === '=' && v !== a.val) return false;
      if (a.op === '*=' && v.indexOf(a.val) < 0) return false;
      if (a.op === '^=' && !v.startsWith(a.val)) return false;
      if (a.op === '$=' && !v.endsWith(a.val)) return false;
    }
    return true;
  }

  function collectDescendants(roots, directOnly) {
    const out = [];
    function walk(node, depth) {
      for (const c of node.children || []) {
        if (c.type !== 'el') continue;
        out.push(c);
        if (!directOnly) walk(c, depth + 1);
      }
    }
    for (const r of roots) walk(r, 0);
    return out;
  }

  function querySelectorNodes(roots, selector) {
    const trimmed = String(selector || '').trim();
    if (!trimmed) return roots;
    const unionGroups = trimmed.split(/\s*,\s*/);
    const resultSet = new Set();
    const results = [];
    for (const group of unionGroups) {
      if (!group) continue;
      // Split combinators preserving '>'
      const tokens = group.replace(/\s*>\s*/g, ' > ').split(/\s+/).filter(Boolean);
      let current = roots.slice();
      let directNext = false;
      let firstToken = true;
      for (const tok of tokens) {
        if (tok === '>') { directNext = true; continue; }
        const spec = parseSimpleSelector(tok);
        const candidates = [];
        // Include self if firstToken & root is an element matching spec (common in pdfh on card snippets)
        if (firstToken && !directNext) {
          for (const r of current) {
            if (r.type === 'el' && matchesSimple(r, spec)) candidates.push(r);
          }
        }
        const desc = collectDescendants(current, directNext);
        for (const d of desc) {
          if (matchesSimple(d, spec) && candidates.indexOf(d) < 0) candidates.push(d);
        }
        if (spec.eq != null) {
          const idx = spec.eq < 0 ? candidates.length + spec.eq : spec.eq;
          current = (idx >= 0 && idx < candidates.length) ? [candidates[idx]] : [];
        } else if (spec.first) {
          current = candidates.length ? [candidates[0]] : [];
        } else if (spec.last) {
          current = candidates.length ? [candidates[candidates.length - 1]] : [];
        } else {
          current = candidates;
        }
        directNext = false;
        firstToken = false;
      }
      for (const n of current) {
        if (!resultSet.has(n)) { resultSet.add(n); results.push(n); }
      }
    }
    return results;
  }

  function applyRuleChain(roots, steps) {
    let nodes = roots;
    let excludeSet = null;
    for (const rawStep of steps) {
      const step = rawStep.trim();
      if (!step) continue;
      if (/^-?\d+$/.test(step)) {
        const idx = parseInt(step, 10);
        const realIdx = idx < 0 ? nodes.length + idx : idx;
        nodes = (realIdx >= 0 && realIdx < nodes.length) ? [nodes[realIdx]] : [];
        continue;
      }
      const eqOnly = step.match(/^eq\(\s*(-?\d+)\s*\)$/i);
      if (eqOnly) {
        const idx = parseInt(eqOnly[1], 10);
        const realIdx = idx < 0 ? nodes.length + idx : idx;
        nodes = (realIdx >= 0 && realIdx < nodes.length) ? [nodes[realIdx]] : [];
        continue;
      }
      const exclParts = step.split('--');
      const mainSel = exclParts[0].trim();
      if (mainSel) {
        nodes = querySelectorNodes(nodes, mainSel);
      }
      if (exclParts.length > 1 && nodes.length) {
        excludeSet = excludeSet || new Set();
        for (let k = 1; k < exclParts.length; k++) {
          const exSel = exclParts[k].trim();
          if (exSel) {
            for (const exNode of querySelectorNodes(nodes, exSel)) excludeSet.add(exNode);
          }
        }
      }
    }
    return { nodes, excludeSet };
  }

  function pdfa(html, rule) {
    if (!html || !rule) return [];
    const doc = parseHtmlDom(html);
    const branches = String(rule).split('||');
    for (const branch of branches) {
      const steps = branch.split('&&').map(s => s.trim()).filter(Boolean);
      if (!steps.length) continue;
      const { nodes } = applyRuleChain([doc], steps);
      if (nodes.length) {
        return nodes.map(serializeOuterHtml);
      }
    }
    return [];
  }

  function pdfh(html, rule) {
    if (!html || !rule) return '';
    const doc = parseHtmlDom(html);
    // Support both full-branch `a&&href||b&&href` AND trailing attr fallback `img&&data-src||src`
    const rawRule = String(rule).trim();
    const topBranches = rawRule.split('||');
    // If branch 0 has && and branch 1 does NOT have && and looks like an attr/Text/Html, treat as attr fallback on branch 0's prefix
    let expandedBranches = [];
    if (topBranches.length > 1 && topBranches[0].indexOf('&&') >= 0) {
      const firstParts = topBranches[0].split('&&');
      const prefix = firstParts.slice(0, -1).join('&&');
      expandedBranches.push(topBranches[0]);
      for (let i = 1; i < topBranches.length; i++) {
        const b = topBranches[i].trim();
        if (b.indexOf('&&') < 0 && !/[\s.#\[\]>:]/.test(b)) {
          expandedBranches.push(prefix + '&&' + b);
        } else {
          expandedBranches.push(b);
        }
      }
    } else {
      expandedBranches = topBranches;
    }

    for (const branch of expandedBranches) {
      const parts = branch.split('&&').map(s => s.trim()).filter(Boolean);
      if (!parts.length) continue;
      const last = parts[parts.length - 1];
      const lastLower = last.toLowerCase();
      let selectorSteps = parts;
      let extractMode = 'text';
      let attrName = '';

      if (parts.length >= 2) {
        if (lastLower === 'text') {
          selectorSteps = parts.slice(0, -1);
          extractMode = 'text';
        } else if (lastLower === 'html') {
          selectorSteps = parts.slice(0, -1);
          extractMode = 'html';
        } else if (lastLower === 'outerhtml') {
          selectorSteps = parts.slice(0, -1);
          extractMode = 'outerhtml';
        } else if (!/[\s.#\[\]>:]/.test(last) && !/^-?\d+$/.test(last) && !/^eq\(/i.test(last)) {
          selectorSteps = parts.slice(0, -1);
          extractMode = 'attr';
          attrName = lastLower;
        }
      } else {
        if (lastLower === 'text') { selectorSteps = []; extractMode = 'text'; }
        else if (lastLower === 'html') { selectorSteps = []; extractMode = 'html'; }
        else if (lastLower === 'outerhtml') { selectorSteps = []; extractMode = 'outerhtml'; }
      }

      const startNodes = doc.children.filter(c => c.type === 'el').length === 1 && selectorSteps.length === 0
        ? [doc.children.find(c => c.type === 'el')]
        : [doc];
      const { nodes, excludeSet } = selectorSteps.length
        ? applyRuleChain([doc], selectorSteps)
        : { nodes: startNodes, excludeSet: null };

      if (!nodes.length) continue;
      const target = nodes[0];
      let val = '';
      if (extractMode === 'text') {
        val = extractText(target, excludeSet).replace(/\s+/g, ' ').trim();
      } else if (extractMode === 'html') {
        val = serializeInnerHtml(target).trim();
      } else if (extractMode === 'outerhtml') {
        val = serializeOuterHtml(target).trim();
      } else if (extractMode === 'attr') {
        val = String((target.attrs && target.attrs[attrName]) || '').trim();
      }
      if (val) return val;
    }
    return '';
  }

  function pd(html, rule, baseUrl) {
    const val = pdfh(html, rule);
    if (!val) return '';
    return joinUrl(baseUrl || '', val);
  }

  global.pdfa = pdfa;
  global.pdfh = pdfh;
  global.pd = pd;

  // Lightweight cheerio-compatible shim built on the same DOM parser
  function wrapCheerio(nodes, docRoot) {
    const list = nodes || [];
    const obj = {
      length: list.length,
      each: function (fn) {
        for (let i = 0; i < list.length; i++) fn.call(list[i], i, list[i]);
        return obj;
      },
      map: function (fn) {
        const res = [];
        for (let i = 0; i < list.length; i++) res.push(fn.call(list[i], i, list[i]));
        return { get: function () { return res; } };
      },
      toArray: function () { return list.slice(); },
      get: function (i) { return i == null ? list.slice() : list[i]; },
      eq: function (i) {
        const idx = i < 0 ? list.length + i : i;
        return wrapCheerio(idx >= 0 && idx < list.length ? [list[idx]] : [], docRoot);
      },
      first: function () { return wrapCheerio(list.length ? [list[0]] : [], docRoot); },
      last: function () { return wrapCheerio(list.length ? [list[list.length - 1]] : [], docRoot); },
      find: function (sel) { return wrapCheerio(querySelectorNodes(list, sel), docRoot); },
      children: function (sel) {
        const kids = collectDescendants(list, true);
        if (!sel) return wrapCheerio(kids, docRoot);
        const spec = parseSimpleSelector(sel);
        return wrapCheerio(kids.filter(n => matchesSimple(n, spec)), docRoot);
      },
      text: function () {
        return list.map(n => extractText(n)).join('').trim();
      },
      html: function () {
        return list.length ? serializeInnerHtml(list[0]) : '';
      },
      attr: function (name) {
        if (!list.length || !list[0].attrs) return undefined;
        return list[0].attrs[String(name).toLowerCase()];
      }
    };
    for (let i = 0; i < list.length; i++) obj[i] = list[i];
    return obj;
  }

  const cheerioShim = {
    load: function (html) {
      const root = parseHtmlDom(html);
      const $ = function (sel) {
        if (typeof sel === 'string') return wrapCheerio(querySelectorNodes([root], sel), root);
        if (sel && sel.type) return wrapCheerio([sel], root);
        return wrapCheerio([], root);
      };
      $.html = function (el) { return el ? serializeOuterHtml(el) : serializeInnerHtml(root); };
      $.root = function () { return wrapCheerio([root], root); };
      return $;
    }
  };
  global.cheerio = cheerioShim;

  // -------------------------------------------------------------------------
  // Synchronous `local` KV storage (per-call dirty tracking, concurrent-safe)
  // -------------------------------------------------------------------------
  global.__cupoLocal = global.__cupoLocal || {};
  global.__cupoLocalDirty = global.__cupoLocalDirty || {};
  let localTrackSeq = 1;
  const activeLocalTracks = Object.create(null);

  global.__cupoBeginLocalTrack = function () {
    const id = 'lt_' + (localTrackSeq++);
    activeLocalTracks[id] = {};
    return id;
  };
  global.__cupoEndLocalTrack = function (id) {
    const bucket = activeLocalTracks[id] || {};
    delete activeLocalTracks[id];
    return bucket;
  };

  function recordLocalMutation(k, v) {
    global.__cupoLocalDirty[k] = v;
    for (const id in activeLocalTracks) {
      activeLocalTracks[id][k] = v;
    }
  }

  function localKey(ns, key) {
    if (key === undefined) return String(ns == null ? '' : ns);
    return (ns ? String(ns) + ':' : '') + String(key == null ? '' : key);
  }

  global.local = {
    get: function (ns, key) {
      const k = localKey(ns, key);
      const v = global.__cupoLocal[k];
      return v == null ? '' : String(v);
    },
    set: function (ns, key, val) {
      const k = val === undefined ? localKey(ns) : localKey(ns, key);
      const v = val === undefined ? String(key == null ? '' : key) : String(val == null ? '' : val);
      global.__cupoLocal[k] = v;
      recordLocalMutation(k, v);
    },
    delete: function (ns, key) {
      const k = localKey(ns, key);
      delete global.__cupoLocal[k];
      recordLocalMutation(k, null);
    }
  };

  // -------------------------------------------------------------------------
  // Async `req(url, options)` bridge -> Dart Dio + DohResolver
  // -------------------------------------------------------------------------
  let nextReqSeq = 1;
  const pendingReqs = Object.create(null);

  global.__cupoResolveReq = function (reqId, responseJson) {
    const entry = pendingReqs[reqId];
    if (!entry) return;
    delete pendingReqs[reqId];
    try {
      const parsed = typeof responseJson === 'string' ? JSON.parse(responseJson) : responseJson;
      entry.resolve(parsed || { code: 0, content: '', headers: {} });
    } catch (e) {
      entry.resolve({ code: 0, content: '', headers: {} });
    }
  };

  function req(url, options) {
    const opts = options && typeof options === 'object' ? options : {};
    const completeCb = typeof opts.complete === 'function' ? opts.complete : null;
    const cleanOpts = {};
    for (const k of Object.keys(opts)) {
      if (k !== 'complete') cleanOpts[k] = opts[k];
    }
    const promise = new Promise(function (resolve) {
      const reqId = 'r_' + (nextReqSeq++);
      pendingReqs[reqId] = { resolve: resolve };
      if (typeof global.__cupoNativeReq === 'function') {
        try {
          global.__cupoNativeReq(reqId, String(url == null ? '' : url), JSON.stringify(cleanOpts));
        } catch (err) {
          delete pendingReqs[reqId];
          resolve({ code: 0, content: '', headers: {}, error: String(err) });
        }
      } else {
        delete pendingReqs[reqId];
        resolve({ code: 0, content: '', headers: {} });
      }
    });
    if (completeCb) {
      promise.then(function (res) { completeCb(res); });
    }
    return promise;
  }

  global.req = req;
  global.http = req;
  global._http = req;

  // Built-in virtual modules for `import ... from 'assets://js/lib/...'`
  global.__cupoBuiltins = {
    'crypto-js': Object.assign({ default: CryptoJS }, CryptoJS),
    'cheerio': Object.assign({ default: cheerioShim }, cheerioShim),
    'cat': {
      default: { _: { isEmpty: (v) => !v || (Array.isArray(v) ? v.length === 0 : Object.keys(v).length === 0) } },
      _: {
        isEmpty: (v) => !v || (Array.isArray(v) ? v.length === 0 : Object.keys(v).length === 0),
        each: (col, fn) => {
          if (Array.isArray(col)) col.forEach(fn);
          else if (col && typeof col === 'object') Object.keys(col).forEach(k => fn(col[k], k));
        },
        map: (col, fn) => Array.isArray(col) ? col.map(fn) : [],
        trim: (s) => String(s == null ? '' : s).trim()
      }
    }
  };

  // Module registry for bundled relative ESM modules
  global.__cupoModules = global.__cupoModules || {};
  global.__cupoRequire = function (id) {
    if (global.__cupoModules[id]) return global.__cupoModules[id];
    if (global.__cupoBuiltins[id]) return global.__cupoBuiltins[id];
    return {};
  };

  // Async evaluation envelope used by iOS JSC / macOS JSC / Android WebView
  global.__cupoRunAsync = function (callId, asyncFn) {
    const trackId = global.__cupoBeginLocalTrack();
    Promise.resolve()
      .then(asyncFn)
      .then(function (val) {
        const dirty = global.__cupoEndLocalTrack(trackId);
        const payload = JSON.stringify({
          ok: true,
          value: val === undefined ? null : val,
          localDirty: dirty
        });
        if (typeof global.__cupoFinish === 'function') {
          global.__cupoFinish(callId, payload);
        }
      })
      .catch(function (err) {
        const dirty = global.__cupoEndLocalTrack(trackId);
        const msg = err && err.stack ? String(err.stack) : String(err);
        const payload = JSON.stringify({
          ok: false,
          error: msg,
          localDirty: dirty
        });
        if (typeof global.__cupoFinish === 'function') {
          global.__cupoFinish(callId, payload);
        }
      });
  };
})(typeof globalThis !== 'undefined' ? globalThis : this);
''';
