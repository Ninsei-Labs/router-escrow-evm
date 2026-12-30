// Minimal Ethereum Keccak-256 (original Keccak padding 0x01, not NIST SHA3-256) for the deploy tooling.
// No dependencies; used by the manifest checker and CreateX helpers on Linux and Windows alike.

const MASK = (1n << 64n) - 1n;
const ROT = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14];
const RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
  0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
  0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
  0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
  0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];

const rot = (value, shift) => shift === 0 ? value : ((value << BigInt(shift)) | (value >> BigInt(64 - shift))) & MASK;

function keccakF(state) {
  for (let round = 0; round < 24; round += 1) {
    const c = [0n, 0n, 0n, 0n, 0n];
    for (let x = 0; x < 5; x += 1) {
      c[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20];
    }
    for (let x = 0; x < 5; x += 1) {
      const d = c[(x + 4) % 5] ^ rot(c[(x + 1) % 5], 1);
      for (let y = 0; y < 5; y += 1) state[x + 5 * y] ^= d;
    }
    const b = new Array(25).fill(0n);
    for (let x = 0; x < 5; x += 1) {
      for (let y = 0; y < 5; y += 1) {
        const index = x + 5 * y;
        const nextX = y;
        const nextY = (2 * x + 3 * y) % 5;
        b[nextX + 5 * nextY] = rot(state[index], ROT[index]);
      }
    }
    for (let y = 0; y < 5; y += 1) {
      for (let x = 0; x < 5; x += 1) {
        state[x + 5 * y] = b[x + 5 * y] ^ ((~b[((x + 1) % 5) + 5 * y] & MASK) & b[((x + 2) % 5) + 5 * y]);
      }
    }
    state[0] ^= RC[round];
  }
}

function absorb(state, block) {
  for (let i = 0; i < block.length / 8; i += 1) {
    let lane = 0n;
    for (let j = 7; j >= 0; j -= 1) lane = (lane << 8n) | BigInt(block[i * 8 + j]);
    state[i] ^= lane;
  }
}

export function keccak256Bytes(input) {
  const bytes = input instanceof Uint8Array ? input : new Uint8Array(input);
  const rate = 136;
  const state = new Array(25).fill(0n);
  let offset = 0;
  while (bytes.length - offset >= rate) {
    absorb(state, bytes.subarray(offset, offset + rate));
    keccakF(state);
    offset += rate;
  }
  const block = new Uint8Array(rate);
  block.set(bytes.subarray(offset));
  block[bytes.length - offset] ^= 0x01;
  block[rate - 1] ^= 0x80;
  absorb(state, block);
  keccakF(state);
  const out = new Uint8Array(32);
  for (let i = 0; i < 4; i += 1) {
    let lane = state[i];
    for (let j = 0; j < 8; j += 1) {
      out[i * 8 + j] = Number(lane & 0xffn);
      lane >>= 8n;
    }
  }
  return out;
}

export function keccak256Hex(input) {
  // Accept a 0x-prefixed byte string, or raw UTF-8 text when the string is not hex.
  let bytes;
  if (input instanceof Uint8Array) bytes = input;
  else if (typeof input === "string" && /^0x([0-9a-fA-F]{2})*$/.test(input)) {
    bytes = Uint8Array.from(input.slice(2).match(/.{2}/g)?.map((pair) => parseInt(pair, 16)) || []);
  } else {
    bytes = new TextEncoder().encode(String(input));
  }
  return `0x${Buffer.from(keccak256Bytes(bytes)).toString("hex")}`;
}

export function keccak256Utf8(text) {
  return `0x${Buffer.from(keccak256Bytes(new TextEncoder().encode(String(text)))).toString("hex")}`;
}
