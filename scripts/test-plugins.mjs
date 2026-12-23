// node scripts/test-plugins.mjs: paging and song matching of the bundled plugins, against made-up answers.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const store = {}, ls = { getItem: k => store[k] || null, setItem: (k, v) => (store[k] = String(v)), removeItem: k => delete store[k] };
const load = (f, names, env) => new Function(...Object.keys(env), readFileSync(new URL(`../Plugins/${f}`, import.meta.url), "utf8") + `;return {plugin,${names}}`)(...Object.values(env));

// Spotify: every page is read, whatever else is in the list
store.tok = JSON.stringify({ t: "x", exp: Date.now() + 1e9 }); store.sp_dc = "x";
const songs = n => Array.from({ length: n }, (_, i) => ({ uri: i % 60 === 40 ? "spotify:local:x" + i : "spotify:track:t" + i, name: "n" + i }));
let calls = 0, all = songs(2505), count = true, busy = [], slept = [];
const sp = load("spotify.js", "", { sleep: async ms => slept.push(ms), localStorage: ls, crypto: null, webview: null, fetch: async (u, o) => {
  if (busy.length) return { ok: false, text: async () => "no", ...busy.shift() };
  calls++; const { operationName: op, variables: v } = JSON.parse(o.body), cut = l => ({ items: l.slice(v.offset, v.offset + v.limit), ...(count && { totalCount: l.length }) });
  const data = op === "fetchPlaylist" ? { playlistV2: { name: "P", images: { items: [{ sources: [] }] }, content: cut(all) } }
    : op === "fetchLibraryTracks" ? { me: { library: { tracks: cut(all) } } }
    : { me: { libraryV3: cut(Array.from({ length: 120 }, (_, i) => ({ item: { data: { uri: "spotify:playlist:p" + i, name: "L" + i } } }))) } };
  return { ok: true, status: 200, text: async () => JSON.stringify({ data }) };
} }).plugin;
const ids = (await sp.details("spotify:playlist:p")).tracks.map(t => t.id);
assert.deepEqual(ids, all.filter(x => x.uri.includes("track")).map(x => x.uri.split(":")[2]), "all of it, in order"); assert.equal(calls, 26);
assert.equal((await sp.details("liked")).tracks.length, ids.length);
assert.equal((await sp.library()).length, 121);
calls = 0; assert.ok((await sp.home()).length > 90); assert.equal(calls, 2, "Home doesn't read the whole library");
busy = [{ status: 429, retryAfter: 7 }, { status: 502 }]; assert.equal((await sp.details("liked")).tracks.length, ids.length, "asked too often: the page is read later");
assert.deepEqual(slept, [7000, 2000]);
busy = [1, 2, 3].map(() => ({ status: 500 })); await assert.rejects(sp.home(), /HTTP 500/); busy = [{ status: 429, retryAfter: 3600 }]; await assert.rejects(sp.home(), /HTTP 429/); slept = [];
count = false; all = songs(30); assert.equal((await sp.details("spotify:playlist:p")).tracks.length, 30, "no count: a short page is the last");

// YouTube: scores, and which matches are kept
let results = [], offline = false, broken = {};
const row = v => ({ musicResponsiveListItemRenderer: { playlistItemData: { videoId: v.id }, flexColumns: [v.title, null].map((t, i) => ({
  musicResponsiveListItemFlexColumnRenderer: { text: { runs: i ? [{ text: v.channel }, { text: " • " }, { text: v.len }] : [{ text: t }] } } })) } });
const y = load("youtube.js", "score,norm,gone", { localStorage: ls, fetch: async u => {
  if (offline) throw new Error("offline");
  return { ok: true, status: 200, json: async () => (u.includes("music.youtube") ? results.map(row) : u.includes("visitor_id") ? { responseContext: { visitorData: "v" } } : {}) };
} });
const yt = y.plugin;
globalThis.server = { available: () => true, audio: async id => { if (broken[id]) throw new Error(broken[id]); return { url: "https://s/" + id }; } };
assert.equal(y.norm("Beyoncé – Halo (Live!)"), "beyonce halo live"); assert.equal(y.norm("سُلطان قلبها"), y.norm("سلطان قلبها")); assert.equal(y.norm("كي"), y.norm("کی"));
const fa = { id: "fa", title: "سلطان قلبها", artist: "عارف", duration: 200 };
assert.ok(y.score(fa, { title: "سلطان قلبها", channel: "عارف", len: 203, music: true }) < y.score(fa, { title: "گل سنگم", channel: "هایده", len: 200, music: true }));

const good = { id: "good", title: "Come Together", channel: "The Beatles", len: "4:19" }, other = { id: "other", title: "Something", channel: "The Beatles", len: "4:19" };
const t = { id: "a", title: "Come Together - Remastered 2009", artist: "The Beatles", duration: 259 };
results = [other, good]; await yt.stream(t); assert.equal(store["m2:a"], "good");
results = [other]; const b = { ...t, id: "b" };
assert.match((await yt.stream(b)).url, /other/); assert.ok(!store["m2:b"], "a doubtful match plays but isn't for good"); assert.equal(await yt.matched(b), "other");
store["w2:b"] = JSON.stringify({ id: "other", at: Date.now() - 8 * 864e5 }); results = [good]; await yt.stream(b); assert.equal(store["m2:b"], "good");
// the video was removed: the next one, once and for good; a bot check or a rate limit changes nothing
results = [good, { ...good, id: "second" }]; broken = { good: "ERROR: [youtube] good: Video unavailable. This video has been removed by the uploader" };
assert.match((await yt.stream(t)).url, /second/); assert.equal(store["m2:a"], "second");
broken = { second: "ERROR: [youtube] second: Sign in to confirm you're not a bot" }; await assert.rejects(yt.stream(t)); assert.equal(store["m2:a"], "second");
assert.ok(!y.gone("Video unavailable. This content isn't available, try again later."));
broken = { second: "Private video" }; await assert.rejects(yt.stream(t), /Private/); assert.equal(store["m2:a"], "second", "nothing else to play: kept");
offline = true; await assert.rejects(yt.rematch(t)); assert.equal(store["m2:a"], "second", "offline: kept");
console.log("plugins ok");
