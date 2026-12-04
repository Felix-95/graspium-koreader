// graspium.koplugin test mock: the plugin HTTP contract (v1) in one file, no dependencies.
// Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later
//
//   node tests/mock/server.mjs [port]        (default 8787; prints "mock listening on <url>")
//
// Valid pairing codes: K7M2Q9XA and TESTCODE (each works once), or MOCK_CODES=A,B,... in the env.
// Known book: fingerprint "0123456789abcdef0123456789abcdef" ("Known Book"), ready at once.
// Any uploaded book becomes ready after MOCK_READY_AFTER resolve calls (default 2).
// Follows the plugin API v1 (auth header X-Graspium-Token, limit_reached = 429,
// SSE reset events, POST /books may be ready at once, full-list highlight sync with server_id).
// Triggers: question "RATE_LIMIT" -> 429 rate_limited with Retry-After; "LIMIT" -> 429
// limit_reached; "FAIL" -> 503 answer_failed; "SLOW" -> answers after 3 s.
// MOCK_UPLOAD_READY=1 (or POST /__mock/config {"upload_ready": true}): POST /books answers ready: true.
// Streaming: send "Accept: text/event-stream" to /ask to get SSE deltas (with one reset event).
// Test hooks (not part of the contract): POST /__mock/highlights {fingerprint, highlights} seeds
// Graspium-made highlights (position dropped, near_xpointer kept), POST /__mock/edit
// {fingerprint, server_id, note?, color?, deleted?} changes one in "Graspium", POST /__mock/readd
// {fingerprint} deletes the book in "Graspium" and adds it again: its highlights go (no tombstones)
// and it gets a new book_id, which the next sync reply carries; POST /__mock/drop {fingerprint,
// server_id} removes one row of the same book;
// POST /__mock/config {"account_id": "..."} changes the account id /pair and /me answer;
// GET /__mock/state dumps the state.
// v0.2: GET/PUT /position (PUT records word = round(percent * 100000) with a fresh updated_at_ms),
// POST /__mock/position {fingerprint, xpointer, word, updated_at_ms?, position: null?} sets
// Graspium's position ("read on the phone"); GET /library and GET /library/:id/file serve the books
// added with POST /__mock/library {books: [{id, title, author, path, fingerprint?}]} (the file at
// `path` is read and served unchanged; its partial MD5 is computed like KOReader's).
// v0.4: QR pairing, POST /device/code and POST /device/token (RFC 8628 errors with `interval`);
// POST /__mock/device {action: "approve" | "deny" | "expire" | "slow_down", user_code?} decides the
// newest request (or the named one) as the owner would on the phone. The paired download's claim,
// POST /claim: POST /__mock/claim {claim, state: "valid" | "used" | "expired"} registers one;
// POST /__mock/config {"claim_down": true} makes /claim answer 503 (the reader keeps its file).
// v0.5: /ask with format "rich" adds answer_html (<p>, <b>, <i> only, like the server's richToHtml);
// without format the reply is the 0.4.0 one. GET /__mock/state has the last /ask body as last_ask.
// Question "LONG" -> an answer of many paragraphs (the panel scrolls); "SLOW:<seconds>" -> answers
// after that many seconds (the waiting state, at most 120).
// v0.6: POST /wait-animation {fingerprint, version} -> for a known book {ready:true, version, motif,
// size:144, frames: 4 base64 PNGs} (a stick figure waving: arm down, out, up, overhead), or
// {ready:true, version, unchanged:true} when `version` is the current one; an unknown book is
// {ready:false, status:"none"}. POST /__mock/config {"wait_status": "queued"} (or generating,
// skipped, capped, none) answers {ready:false, status} instead, {"wait_version": "..."} changes the
// version, {"wait_bad": true} sends a frame that is not a PNG. MOCK_WAIT_FRAMES_DIR=<dir> serves
// <dir>/frame-1.png … frame-4.png instead of the drawn figure. GET /__mock/state has the count as
// wait_requests and the last body as last_wait.

import http from "node:http";
import crypto from "node:crypto";
import fs from "node:fs";
import zlib from "node:zlib";

const BASE = "/api/koreader/plugin/v1";
const port = Number(process.argv[2] || process.env.PORT || 8787);
const READY_AFTER = Number(process.env.MOCK_READY_AFTER || 2);
const codes = new Set((process.env.MOCK_CODES || "K7M2Q9XA,TESTCODE").split(","));

const tokens = new Map(); // token -> { account_label, device_name, device_model, plugin_version }
const books = new Map([
  ["0123456789abcdef0123456789abcdef", { book_id: "book_known", title: "Known Book", ready: true, polls: 0 }],
]);
const uploads = []; // { fingerprint, size, md5, title, authors, content_length }
const highlights = new Map(); // fingerprint -> Map(server_id -> record)
let seq = 0;
let serverIdSeq = 100;
const mockConfig = { upload_ready: false, account_id: "acct-mock-1", claim_down: false }; // POST /__mock/config changes it
const deviceRequests = []; // { device_code, user_code, status, slow_down_next, expired, device_name, device_model }
const claims = new Map(); // claim -> "valid" | "used" | "expired"
const syncTimes = new Map(); // ISO sync_time handed out -> seq at that moment
const requests = []; // log of { method, path, status }
const positions = new Map(); // fingerprint -> { word, xpointer, updated_at_ms, source }
const library = []; // { id, title, author, path, fingerprint, size }
let lastAsk = null; // the last /ask body, for the tests
let waitRequests = 0; // POST /wait-animation calls
let lastWait = null;
mockConfig.wait_status = null;
mockConfig.wait_version = "2026-12-01T09:00:00.000Z";
mockConfig.wait_bad = false;

// ── The wait animation's frames: real greyscale PNGs, drawn here (no dependency) ─────────────
const CRC_TABLE = Array.from({ length: 256 }, (_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});
function crc32(buf) {
  let c = 0xffffffff;
  for (const b of buf) c = CRC_TABLE[(c ^ b) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}
function pngChunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length);
  const td = Buffer.concat([Buffer.from(type, "ascii"), data]);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(td));
  return Buffer.concat([len, td, crc]);
}
/** An 8-bit greyscale PNG of size x size from ink(x, y) -> true for black. */
function greyPng(size, ink) {
  const rows = [];
  for (let y = 0; y < size; y++) {
    const row = Buffer.alloc(size + 1); // filter byte 0, then the pixels
    for (let x = 0; x < size; x++) row[x + 1] = ink(x, y) ? 0 : 255;
    rows.push(row);
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(size, 0);
  ihdr.writeUInt32BE(size, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 0; // greyscale
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    pngChunk("IHDR", ihdr),
    pngChunk("IDAT", zlib.deflateSync(Buffer.concat(rows))),
    pngChunk("IEND", Buffer.alloc(0)),
  ]);
}
function nearSegment(x, y, [ax, ay], [bx, by], r) {
  const dx = bx - ax, dy = by - ay;
  const t = Math.max(0, Math.min(1, ((x - ax) * dx + (y - ay) * dy) / (dx * dx + dy * dy)));
  const px = ax + t * dx - x, py = ay + t * dy - y;
  return px * px + py * py <= r * r;
}
/** Frame n (0..3) of a stick figure waving its right arm: down, out, up, overhead; legs step. */
function figureFrame(n) {
  const size = 144;
  const shoulder = [76, 54];
  const angle = [-1.15, -0.1, 0.6, 1.05][n]; // radians above the horizontal
  const hand = [shoulder[0] + 40 * Math.cos(angle), shoulder[1] - 40 * Math.sin(angle)];
  const stride = [14, 20, 14, 7][n];
  return greyPng(size, (x, y) => {
    const head = (x - 72) ** 2 + (y - 30) ** 2;
    if (head <= 14 * 14 && head >= 9 * 9) return true; // head ring
    if (nearSegment(x, y, [72, 44], [72, 92], 4)) return true; // body
    if (nearSegment(x, y, shoulder, hand, 4)) return true; // waving arm
    if (nearSegment(x, y, [68, 54], [48, 82], 4)) return true; // other arm, still
    if (nearSegment(x, y, [72, 92], [72 - stride, 128], 4)) return true; // legs
    if (nearSegment(x, y, [72, 92], [72 + stride, 128], 4)) return true;
    return y >= 132 && y <= 135 && x >= 30 && x <= 114; // the ground
  });
}
const waitFrames = (() => {
  const dir = process.env.MOCK_WAIT_FRAMES_DIR;
  if (dir) return [1, 2, 3, 4].map((n) => fs.readFileSync(`${dir}/frame-${n}.png`).toString("base64"));
  return [0, 1, 2, 3].map((n) => figureFrame(n).toString("base64"));
})();
let lastPositionMs = 0;
function nextMs() {
  lastPositionMs = Math.max(Date.now(), lastPositionMs + 1);
  return lastPositionMs;
}

// KOReader's partial MD5 (util.partialMD5): 1 KiB samples at 1024 << 2i, i = -1..10 (i = -1 wraps to 0).
function partialMd5(buf) {
  const h = crypto.createHash("md5");
  for (let k = 0; k < 12; k++) {
    const off = (1024 << (2 * (k - 1))) >>> 0;
    if (off >= buf.length) break;
    h.update(buf.subarray(off, off + 1024));
  }
  return h.digest("hex");
}

function send(res, status, body, headers = {}) {
  const data = body === undefined ? "" : JSON.stringify(body);
  res.writeHead(status, { "Content-Type": "application/json; charset=utf-8", ...headers });
  res.end(data);
}

function fail(res, status, error, message, headers) {
  send(res, status, { error, message }, headers);
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => resolve(Buffer.concat(chunks)));
    req.on("error", reject);
  });
}

function auth(req) {
  // The device token is in X-Graspium-Token; a Bearer header is a web session.
  if (req.headers.authorization) return null;
  const t = req.headers["x-graspium-token"];
  return t && tokens.has(t) ? t : null;
}

function isPosition(p) {
  return p && typeof p === "object" && (p.percent === null || (typeof p.percent === "number" && p.percent >= 0 && p.percent <= 1));
}

function parseMultipart(buf, contentType) {
  const m = /boundary=(.+)$/.exec(contentType || "");
  if (!m) throw new Error("no boundary");
  const boundary = Buffer.from("--" + m[1]);
  const parts = {};
  let pos = buf.indexOf(boundary);
  if (pos !== 0) throw new Error("body does not start with the boundary");
  while (true) {
    pos += boundary.length;
    if (buf.slice(pos, pos + 2).toString() === "--") break;
    pos += 2; // CRLF
    const headEnd = buf.indexOf("\r\n\r\n", pos);
    const head = buf.slice(pos, headEnd).toString();
    const next = buf.indexOf(boundary, headEnd);
    if (next < 0) throw new Error("unterminated part");
    const content = buf.slice(headEnd + 4, next - 2); // strip CRLF before boundary
    const name = /name="([^"]*)"/.exec(head)[1];
    const filename = /filename="([^"]*)"/.exec(head);
    parts[name] = { content, filename: filename ? filename[1] : null, head };
    pos = next;
  }
  return parts;
}

const LONG_PARAGRAPH =
  "The **old man** keeps the line across his back and lets the fish pull the skiff north-west through the night. " +
  "He talks to the fish and to the bird, remembers *the lions on the beach* and the boy, and counts what he has left: " +
  "two bottles of water, a little tuna, the strength in his left hand.";

function escapeHtml(text) {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}

// The mock's rich answer: **x** and *x* to <b>/<i>, every paragraph a <p>, the rest escaped.
function richHtml(markdown) {
  return markdown
    .split(/\n{2,}/)
    .map((p) => `<p>${escapeHtml(p).replace(/\*\*([^*]+)\*\*/g, "<b>$1</b>").replace(/\*([^*]+)\*/g, "<i>$1</i>")}</p>`)
    .join("");
}

function plainOf(markdown) {
  return markdown.replace(/\*\*([^*]+)\*\*/g, "$1").replace(/\*([^*]+)\*/g, "$1");
}

function answerFor(body, book) {
  const pct = body.position && typeof body.position.percent === "number" ? Math.round(body.position.percent * 100) : null;
  const where = pct === null ? "your position" : `${pct} %`;
  if (body.question === "LONG") return Array.from({ length: 8 }, (_, i) => `${i + 1}. ${LONG_PARAGRAPH}`).join("\n\n");
  if (body.mode === "recap") return `Up to ${where} of ${book.title}: the mock story so far. Nothing after your position is used.`;
  if (body.mode === "explain") return `Here "${body.selection}" means what the mock says it means, at ${where}.`;
  if (body.question === "RICH") return `**Santiago** has gone *eighty-four days* without a fish.\n\nThe boy **Manolin** still helps him, at ${where}.`;
  return `Mock answer to "${body.question}"${body.selection ? ` about "${body.selection}"` : ""}, without spoilers past ${where}.`;
}

async function handle(req, res) {
  const url = new URL(req.url, "http://localhost");
  const path = url.pathname;
  const raw = await readBody(req);
  const log = { method: req.method, path };
  requests.push(log);
  const origEnd = res.end.bind(res);
  res.end = (...a) => { log.status = res.statusCode; return origEnd(...a); };

  if (path === "/__mock/state") {
    return send(res, 200, {
      tokens: [...tokens.values()], books: Object.fromEntries(books), uploads,
      highlights: Object.fromEntries([...highlights].map(([k, v]) => [k, [...v.values()]])), requests, last_ask: lastAsk,
      positions: Object.fromEntries(positions), library: library.map(({ bytes: _b, ...b }) => b),
      deviceRequests, claims: Object.fromEntries(claims), wait_requests: waitRequests, last_wait: lastWait,
    });
  }
  if (path === "/__mock/device" && req.method === "POST") {
    const b = JSON.parse(raw.toString());
    const r = b.user_code ? deviceRequests.find((x) => x.user_code === b.user_code) : deviceRequests.at(-1);
    if (!r) return fail(res, 404, "bad_request", "no such request");
    if (b.action === "approve") r.status = "approved";
    else if (b.action === "deny") r.status = "denied";
    else if (b.action === "expire") r.expired = true;
    else if (b.action === "slow_down") r.slow_down_next = true;
    return send(res, 200, { ok: true, user_code: r.user_code, status: r.status });
  }
  if (path === "/__mock/claim" && req.method === "POST") {
    const b = JSON.parse(raw.toString());
    claims.set(b.claim, b.state || "valid");
    return send(res, 200, { ok: true });
  }
  if (path === "/__mock/highlights" && req.method === "POST") {
    const b = JSON.parse(raw.toString());
    const map = highlights.get(b.fingerprint) || new Map();
    const ids = [];
    for (const h of b.highlights) {
      const server_id = String(serverIdSeq++);
      ids.push(server_id);
      map.set(server_id, { text: h.text, note: h.note ?? null, chapter: h.chapter ?? null, color: h.color ?? "yellow",
        near_xpointer: h.near_xpointer ?? null, created_at: h.created_at, updated_at: h.updated_at,
        client_id: null, server_id, deleted: false, seq: ++seq, origin: "graspium" });
    }
    highlights.set(b.fingerprint, map);
    return send(res, 200, { ok: true, server_ids: ids });
  }
  if (path === "/__mock/position" && req.method === "POST") {
    const b = JSON.parse(raw.toString());
    if (b.position === null) positions.delete(b.fingerprint);
    else positions.set(b.fingerprint, { word: b.word ?? 1, xpointer: b.xpointer, updated_at_ms: b.updated_at_ms ?? nextMs(), source: "graspium" });
    return send(res, 200, { ok: true, position: positions.get(b.fingerprint) ?? null });
  }
  if (path === "/__mock/library" && req.method === "POST") {
    const b = JSON.parse(raw.toString());
    library.length = 0;
    for (const book of b.books) {
      const bytes = fs.readFileSync(book.path);
      library.push({ ...book, size: bytes.length, fingerprint: book.fingerprint === null ? null : partialMd5(bytes) });
    }
    return send(res, 200, { ok: true, books: library });
  }
  if (path === "/__mock/config" && req.method === "POST") {
    Object.assign(mockConfig, JSON.parse(raw.toString()));
    return send(res, 200, mockConfig);
  }
  if (path === "/__mock/drop" && req.method === "POST") {
    // One row gone from the same book without a tombstone: the server answers its id deleted.
    const b = JSON.parse(raw.toString());
    highlights.get(b.fingerprint)?.delete(String(b.server_id));
    return send(res, 200, { ok: true });
  }
  if (path === "/__mock/readd" && req.method === "POST") {
    const b = JSON.parse(raw.toString());
    highlights.delete(b.fingerprint);
    const book = books.get(b.fingerprint);
    if (book) book.book_id = `${book.book_id.replace(/-re\d+$/, "")}-re${++seq}`;
    return send(res, 200, { ok: true, book_id: book?.book_id ?? null });
  }
  if (path === "/__mock/edit" && req.method === "POST") {
    const b = JSON.parse(raw.toString());
    const rec = highlights.get(b.fingerprint)?.get(String(b.server_id));
    if (!rec) return fail(res, 404, "bad_request", "no such highlight");
    for (const k of ["note", "color", "deleted"]) if (k in b) rec[k] = b[k];
    rec.seq = ++seq;
    rec.edited_in_graspium = true;
    return send(res, 200, { ok: true });
  }

  if (!path.startsWith(BASE)) return fail(res, 404, "bad_request", "Unknown path.");
  const route = path.slice(BASE.length);
  let body = null;
  const ctype = req.headers["content-type"] || "";
  if (ctype.startsWith("application/json") && raw.length) {
    try { body = JSON.parse(raw.toString()); } catch { return fail(res, 400, "bad_request", "The request was not valid JSON."); }
  }

  if (route === "/device/code" && req.method === "POST") {
    const device_code = "grd_" + crypto.randomBytes(32).toString("base64url");
    const letters = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";
    let user_code = "";
    for (let i = 0; i < 8; i++) user_code += letters[crypto.randomInt(letters.length)];
    user_code = `${user_code.slice(0, 4)}-${user_code.slice(4)}`;
    deviceRequests.push({ device_code, user_code, status: "pending", slow_down_next: false, expired: false,
      device_name: body?.device_name ?? null, device_model: body?.device_model ?? null, language: body?.language ?? null });
    const uri = `http://${req.headers.host}/koreader/connect`;
    return send(res, 200, { device_code, user_code, verification_uri: uri,
      verification_uri_complete: `${uri}?user_code=${user_code}`, expires_in: 600, interval: 5 });
  }
  if (route === "/device/token" && req.method === "POST") {
    const r = deviceRequests.find((x) => x.device_code === body?.device_code);
    if (!r || r.expired || r.status === "consumed") return fail(res, 400, "expired_token", "This QR code has expired. Start again with a new one.");
    if (r.status === "denied") return fail(res, 400, "access_denied", "Connecting was refused on your phone. Nothing was connected.");
    if (r.slow_down_next) {
      r.slow_down_next = false;
      return send(res, 400, { error: "slow_down", message: "Checking a little less often.", interval: 10 });
    }
    if (r.status !== "approved") return send(res, 400, { error: "authorization_pending", message: "Waiting.", interval: 5 });
    r.status = "consumed";
    const token = "tok_" + crypto.randomBytes(16).toString("hex");
    tokens.set(token, { account_label: "f***@example.com", device_name: r.device_name, device_model: r.device_model, plugin_version: "qr" });
    return send(res, 200, { token, account_label: "f***@example.com", account_id: mockConfig.account_id });
  }
  if (route === "/claim" && req.method === "POST") {
    if (mockConfig.claim_down) return fail(res, 503, "server_error", "Graspium had a problem answering. Please try again later.");
    const state = claims.get(body?.claim);
    if (state === "used") return fail(res, 400, "invalid_claim", "This plugin download was already used to connect a reader.");
    if (state === "expired") return fail(res, 400, "invalid_claim", "This plugin download is older than 7 days and cannot connect any more.");
    if (state !== "valid") return fail(res, 400, "invalid_claim", "This plugin download cannot connect (it was removed in Graspium).");
    claims.set(body.claim, "used");
    const token = "tok_" + crypto.randomBytes(16).toString("hex");
    tokens.set(token, { account_label: "f***@example.com", device_name: body.device_name, device_model: body.device_model, plugin_version: body.plugin_version });
    return send(res, 200, { token, account_label: "f***@example.com", account_id: mockConfig.account_id });
  }

  if (route === "/pair" && req.method === "POST") {
    if (!body || typeof body.code !== "string") return fail(res, 400, "bad_request", "A code is required.");
    if (!codes.has(body.code)) return fail(res, 400, "invalid_code", "That code is not valid. Create a new one in Graspium > Settings > KOReader.");
    codes.delete(body.code);
    const token = "tok_" + crypto.randomBytes(16).toString("hex");
    tokens.set(token, { account_label: "f***@example.com", device_name: body.device_name, device_model: body.device_model, plugin_version: body.plugin_version });
    return send(res, 200, { token, account_label: "f***@example.com", account_id: mockConfig.account_id });
  }

  const token = auth(req);
  if (!token) return fail(res, 401, "unauthorized", "This reader is not connected to Graspium any more. Connect it again in the plugin menu.");

  if (route === "/me" && req.method === "GET") {
    return send(res, 200, { account_label: tokens.get(token).account_label, account_id: mockConfig.account_id, plan: "free", asks_left_today: 5 });
  }
  if (route === "/session" && req.method === "DELETE") {
    tokens.delete(token);
    res.writeHead(204);
    return res.end();
  }
  if (route === "/book/resolve" && req.method === "POST") {
    if (!body || typeof body.fingerprint !== "string" || !isPosition(body.position)) return fail(res, 400, "bad_request", "fingerprint and position are required.");
    const book = books.get(body.fingerprint);
    if (!book) return send(res, 200, { known: false });
    book.polls += 1;
    if (!book.ready && book.polls >= READY_AFTER) book.ready = true;
    return send(res, 200, { known: true, book_id: book.book_id, title: book.title, ready: book.ready });
  }
  if (route === "/position" && req.method === "GET") {
    const fp = url.searchParams.get("fingerprint") || "";
    if (!/^[0-9a-f]{32}$/.test(fp)) return fail(res, 400, "bad_request", "fingerprint is required.");
    const book = books.get(fp);
    if (!book) return send(res, 200, { known: false });
    const p = positions.get(fp);
    return send(res, 200, { known: true, book_id: book.book_id,
      position: p ? { ...p, percent: p.word / 100000, updated_at: new Date(p.updated_at_ms).toISOString() } : null });
  }
  if (route === "/position" && req.method === "PUT") {
    if (!body || typeof body.fingerprint !== "string" || !isPosition(body.position) || typeof body.position.percent !== "number") {
      return fail(res, 400, "bad_request", "fingerprint and position are required.");
    }
    const book = books.get(body.fingerprint);
    if (!book) return send(res, 200, { known: false });
    const p = { word: Math.round(body.position.percent * 100000), xpointer: body.position.xpointer, updated_at_ms: nextMs(), source: "koreader",
      age_s: typeof body.age_s === "number" ? body.age_s : null };
    positions.set(body.fingerprint, p);
    return send(res, 200, { known: true, book_id: book.book_id, status: "moved", word: p.word, updated_at_ms: p.updated_at_ms,
      updated_at: new Date(p.updated_at_ms).toISOString() });
  }
  if (route === "/library" && req.method === "GET") {
    return send(res, 200, { books: library.map(({ path: _p, bytes: _b, ...b }) => ({ ...b, filename: `${b.title}${b.author ? ` - ${b.author}` : ""}.epub`,
      updated_at: "2026-11-24T00:00:00.000Z" })), total: library.length, truncated: false });
  }
  const fileMatch = /^\/library\/([^/]+)\/file$/.exec(route);
  if (fileMatch && req.method === "GET") {
    const book = library.find((b) => b.id === decodeURIComponent(fileMatch[1]));
    if (!book) return fail(res, 404, "book_unknown", "This book is not in your Graspium library.");
    // POST /__mock/config {"file_limit": n}: after n more downloads the route answers 429 like the
    // server's per-minute limit, until the config is set again.
    if (typeof mockConfig.file_limit === "number") {
      if (mockConfig.file_limit <= 0) return fail(res, 429, "rate_limited", "Too many downloads. Try again in a minute.", { "Retry-After": "40" });
      mockConfig.file_limit -= 1;
    }
    const bytes = book.bytes ?? fs.readFileSync(book.path);
    // Like the real server: the served bytes' key is registered, so the book is known from then on.
    if (book.fingerprint && !books.has(book.fingerprint)) books.set(book.fingerprint, { book_id: book.id, title: book.title, ready: true, polls: 0 });
    res.writeHead(200, { "Content-Type": "application/epub+zip", "Content-Length": String(bytes.length),
      "Content-Disposition": `attachment; filename="${book.title} - ${book.author}.epub"` });
    return res.end(bytes);
  }
  if (route === "/ask" && req.method === "POST") {
    lastAsk = body;
    if (!body || typeof body.fingerprint !== "string" || !isPosition(body.position)) return fail(res, 400, "bad_request", "fingerprint and position are required.");
    if (!["ask", "explain", "recap"].includes(body.mode)) return fail(res, 400, "bad_request", "Unknown mode.");
    if (body.mode === "explain" && (typeof body.selection !== "string" || body.question !== null)) return fail(res, 400, "bad_request", "explain needs a selection and no question.");
    if (body.mode === "ask" && typeof body.question !== "string") return fail(res, 400, "bad_request", "ask needs a question.");
    if (body.mode === "recap" && (body.selection !== null || body.question !== null)) return fail(res, 400, "bad_request", "recap takes no selection and no question.");
    if (body.question === "RATE_LIMIT") return fail(res, 429, "rate_limited", "Slow down: one question every few seconds.", { "Retry-After": "7" });
    if (body.question === "LIMIT") return send(res, 429, { error: "limit_reached", message: "You have used your 10 questions for today on the Free plan.", limit: 10, used: 10 });
    if (body.question === "FAIL") return fail(res, 503, "answer_failed", "Graspium could not answer just now. The question was not counted.");
    const book = books.get(body.fingerprint);
    if (!book) return fail(res, 404, "book_unknown", "Graspium does not have this book yet.");
    if (!book.ready) return fail(res, 409, "book_not_ready", "Graspium is still reading this book.");
    const markdown = answerFor(body, book);
    const answer = plainOf(markdown);
    const label = body.position.page && body.position.pages ? `page ${body.position.page} of ${body.position.pages}` : null;
    if (body.question === "SLOW") await new Promise((r) => setTimeout(r, 3000));
    const slow = /^SLOW:(\d+)$/.exec(body.question || "");
    if (slow) await new Promise((r) => setTimeout(r, Math.min(120, Number(slow[1])) * 1000));
    if ((req.headers.accept || "").includes("text/event-stream")) {
      res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache" });
      res.write(`data: ${JSON.stringify({ delta: "Let me look that up… " })}\n\n`);
      res.write(`data: ${JSON.stringify({ reset: true })}\n\n`);
      for (const word of answer.split(/(?<= )/)) {
        res.write(`data: ${JSON.stringify({ delta: word })}\n\n`);
        await new Promise((r) => setTimeout(r, 5));
      }
      res.write("data: [DONE]\n\n");
      return res.end();
    }
    const reply = { answer, book_title: book.title, position_page_label: label };
    if (body.format === "rich") reply.answer_html = richHtml(markdown);
    return send(res, 200, reply);
  }
  if (route === "/wait-animation" && req.method === "POST") {
    waitRequests += 1;
    lastWait = body;
    if (!body || typeof body.fingerprint !== "string" || !/^[0-9a-fA-F]{32}$/.test(body.fingerprint)) {
      return fail(res, 400, "bad_request", "The request was not understood. Update the Graspium plugin.");
    }
    if (!books.has(body.fingerprint.toLowerCase())) return send(res, 200, { ready: false, status: "none" });
    if (mockConfig.wait_status) return send(res, 200, { ready: false, status: mockConfig.wait_status });
    const version = mockConfig.wait_version;
    if (body.version === version) return send(res, 200, { ready: true, version, unchanged: true });
    const frames = mockConfig.wait_bad ? [waitFrames[0], Buffer.from("not a png at all").toString("base64"), waitFrames[2], waitFrames[3]] : waitFrames;
    return send(res, 200, { ready: true, version, motif: "waving figure", size: 144, frames });
  }
  if (route === "/books" && req.method === "POST") {
    if (!ctype.startsWith("multipart/form-data")) return fail(res, 400, "bad_request", "Send the book as multipart/form-data.");
    const declared = Number(req.headers["content-length"]);
    if (declared !== raw.length) return fail(res, 400, "bad_request", `Content-Length ${declared} does not match ${raw.length} bytes.`);
    let parts;
    try { parts = parseMultipart(raw, ctype); } catch (e) { return fail(res, 400, "bad_request", "Bad multipart body: " + e.message); }
    if (!parts.file || !parts.fingerprint) return fail(res, 400, "bad_request", "file and fingerprint are required.");
    const file = parts.file.content;
    if (file.slice(0, 2).toString() !== "PK") return fail(res, 400, "bad_request", "Only EPUB files.");
    if (file.length > 30 * 1024 * 1024) return fail(res, 413, "too_large", "This book is too large to send from the reader (30 MB at most).");
    const fingerprint = parts.fingerprint.content.toString();
    const md5 = crypto.createHash("md5").update(file).digest("hex");
    uploads.push({ fingerprint, size: file.length, md5, title: parts.title?.content.toString(), authors: parts.authors?.content.toString(), filename: parts.file.filename, content_length: declared });
    const book_id = "book_" + md5.slice(0, 8);
    const readyNow = process.env.MOCK_UPLOAD_READY === "1" || mockConfig.upload_ready === true;
    books.set(fingerprint, { book_id, title: parts.title?.content.toString() || "Uploaded", ready: readyNow, polls: 0 });
    // Like the real server: an uploaded book is in the library, served unchanged.
    if (!library.some((b) => b.id === book_id)) {
      library.push({ id: book_id, title: parts.title?.content.toString() || "Uploaded", author: parts.authors?.content.toString() || null,
        bytes: file, size: file.length, fingerprint: partialMd5(file) });
    }
    return send(res, 201, { book_id, ready: readyNow });
  }
  if (route === "/highlights/sync" && req.method === "POST") {
    if (!body || typeof body.fingerprint !== "string" || !Array.isArray(body.highlights)) return fail(res, 400, "bad_request", "fingerprint and highlights are required.");
    const map = highlights.get(body.fingerprint) || new Map();
    const covered = new Set(); // server_ids the reader has (the full list)
    const goneIds = [];
    const lastSeq = body.last_sync ? (syncTimes.get(body.last_sync) ?? 0) : 0;
    let accepted = 0;
    for (const h of body.highlights) {
      for (const k of ["client_id", "text", "pos0", "pos1", "created_at", "updated_at", "deleted"]) {
        if (!(k in h)) return fail(res, 400, "bad_request", `highlight is missing ${k}`);
      }
      if (!/^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$/.test(h.client_id)) return fail(res, 400, "bad_request", `client_id must be the annotation datetime, got ${h.client_id}`);
      if (!/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d$/.test(h.created_at || "")) return fail(res, 400, "bad_request", `created_at needs the device UTC offset, got ${h.created_at}`);
      let rec = h.server_id ? map.get(String(h.server_id)) : null;
      if (h.server_id && !rec) {
        // Like the real server: a server_id this book has no row for is answered deleted.
        if (!h.deleted) goneIds.push({ server_id: String(h.server_id), client_id: h.client_id, deleted: true });
        accepted += 1;
        continue;
      }
      if (!rec) rec = [...map.values()].find((r) => r.client_id === h.client_id);
      if (!rec) {
        rec = { server_id: String(serverIdSeq++), origin: "reader" };
        map.set(rec.server_id, rec);
      }
      if (rec.edited_in_graspium && rec.seq > lastSeq && !h.deleted) {
        // Changed in Graspium since the reader's last sync: Graspium's note/colour win and go back.
        Object.assign(rec, { client_id: h.client_id, pos0: h.pos0, pos1: h.pos1, page: h.page });
      } else {
        Object.assign(rec, { client_id: h.client_id, text: h.text, note: h.note, chapter: h.chapter, color: h.color,
          pos0: h.pos0, pos1: h.pos1, page: h.page, created_at: h.created_at, updated_at: h.updated_at, deleted: h.deleted,
          seq: ++seq, edited_in_graspium: false });
      }
      covered.add(rec.server_id);
      accepted += 1;
    }
    highlights.set(body.fingerprint, map);
    const server_highlights = [];
    for (const r of map.values()) {
      if (r.deleted) {
        // Deleted in Graspium after the reader had it: tell the reader (by client_id when set).
        if (r.edited_in_graspium && r.seq > lastSeq && (r.client_id || r.origin === "graspium"))
          server_highlights.push({ server_id: r.server_id, client_id: r.client_id, deleted: true });
        continue;
      }
      // Like the real server: a highlight the reader does not have goes out once, when it is new
      // or changed since last_sync, like the real server.
      const graspiumOnly = r.origin === "graspium" && !covered.has(r.server_id) && r.seq > lastSeq;
      const changedInGraspium = r.edited_in_graspium && r.seq > lastSeq;
      if (graspiumOnly || changedInGraspium) {
        server_highlights.push({ server_id: r.server_id, client_id: r.client_id, text: r.text, note: r.note ?? null,
          chapter: r.chapter ?? null, pos0: null, pos1: null, near_xpointer: r.near_xpointer ?? null, page: null,
          color: r.color ?? "yellow", created_at: r.created_at, updated_at: r.updated_at, deleted: false });
      }
    }
    server_highlights.push(...goneIds);
    let sync_time = new Date().toISOString();
    while (syncTimes.has(sync_time)) sync_time = new Date(Date.parse(sync_time) + 1).toISOString();
    syncTimes.set(sync_time, seq);
    const book_id = books.get(body.fingerprint)?.book_id ?? "book_" + body.fingerprint.slice(0, 8);
    return send(res, 200, { book_id, accepted, server_highlights, sync_time });
  }
  return fail(res, 404, "bad_request", "Unknown route.");
}

http.createServer((req, res) => {
  handle(req, res).catch((e) => { console.error(e); fail(res, 500, "server", "Mock crashed: " + e.message); });
}).listen(port, "127.0.0.1", () => {
  console.log(`mock listening on http://127.0.0.1:${port}`);
});
