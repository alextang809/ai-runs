const { JSDOM } = require("jsdom");
const assert = require("assert");
const path = require("path");
const AIRuns = require(path.join(__dirname, "../../BrowserExtension/content.js"));

function page(url, html, title) {
  const dom = new JSDOM(`<!doctype html><html><head><title>${title}</title></head><body>${html}</body></html>`, { url });
  // jsdom has no layout: treat every element as visible.
  dom.window.Element.prototype.getClientRects = function () { return [1]; };
  global.getComputedStyle = dom.window.getComputedStyle;
  return dom.window;
}

// ChatGPT, writing.
let w = page("https://chatgpt.com/c/6650aa11-2222-3333", `
  <div data-message-author-role="user">Why does login fail?</div>
  <div data-message-author-role="assistant">Looking…</div>
  <button data-testid="stop-button" aria-label="Stop streaming">■</button>`, "Login bug - ChatGPT");
let s = AIRuns.read(w.document, w.location);
assert.equal(s.site, "chatgpt"); assert.equal(s.conversation, "6650aa11-2222-3333");
assert.equal(s.title, "Login bug"); assert.equal(s.generating, true);
assert.equal(s.lastUser(), "Why does login fail?");

// Tracker: start, then stop only after the page settles.
const sent = [];
const observe = AIRuns.createTracker((m) => sent.push(m), 1500);
observe(s, 0);
assert.deepEqual(sent.map((m) => m.event), ["start", "title"]);
w = page("https://chatgpt.com/c/6650aa11-2222-3333", `
  <div data-message-author-role="user">Why does login fail?</div>
  <div data-message-author-role="assistant">The cookie expires. Fixed it; all tests pass.</div>`, "Login bug - ChatGPT");
s = AIRuns.read(w.document, w.location);
assert.equal(s.generating, false);
observe(s, 1000); assert.equal(sent.length, 2, "not yet settled");
observe(s, 2600); assert.equal(sent.at(-1).event, "stop");
assert.match(sent.at(-1).reply, /all tests pass/);
observe(s, 4000); assert.equal(sent.length, 3, "no repeats");

// New chat without an address yet: nothing is sent.
w = page("https://chatgpt.com/", `<button data-testid="stop-button">■</button>`, "ChatGPT");
s = AIRuns.read(w.document, w.location);
assert.equal(s.conversation, null); assert.equal(s.title, null);
observe(s, 5000); assert.equal(sent.length, 3);

// Claude, streaming.
w = page("https://claude.ai/chat/0f9e8d7c-1111-2222", `
  <div data-testid="user-message">Plan the release</div>
  <div class="font-claude-response" data-is-streaming="true">Step one…</div>`, "Release plan - Claude");
s = AIRuns.read(w.document, w.location);
assert.equal(s.site, "claude"); assert.equal(s.conversation, "0f9e8d7c-1111-2222");
assert.equal(s.title, "Release plan"); assert.equal(s.generating, true);
assert.equal(s.lastReply(), "Step one…");
// A stop button that is still in the page but hidden is not writing.
w = page("https://chatgpt.com/c/6650aa11-2222-3333", `
  <div data-message-author-role="assistant">Done.</div>
  <button data-testid="stop-button" style="visibility: hidden">■</button>`, "Login bug - ChatGPT");
assert.equal(AIRuns.read(w.document, w.location).generating, false);

// The old ChatGPT address is still ChatGPT.
w = page("https://chat.openai.com/c/abcdef12-3456", "", "Notes - ChatGPT");
s = AIRuns.read(w.document, w.location);
assert.equal(s.site, "chatgpt"); assert.equal(s.conversation, "abcdef12-3456");

// A renamed conversation sends one title event, and only once.
const titles = [];
const watch = AIRuns.createTracker((m) => titles.push(m), 1500);
w = page("https://claude.ai/chat/0f9e8d7c-1111-2222", "", "Release plan - Claude");
watch(AIRuns.read(w.document, w.location), 0);
w = page("https://claude.ai/chat/0f9e8d7c-1111-2222", "", "Release checklist - Claude");
watch(AIRuns.read(w.document, w.location), 1000);
watch(AIRuns.read(w.document, w.location), 2000);
assert.deepEqual(titles.map((m) => [m.event, m.title]),
  [["title", "Release plan"], ["title", "Release checklist"]]);

// Long messages: the prompt keeps its start, the reply keeps its end.
w = page("https://claude.ai/chat/0f9e8d7c-1111-2222", `
  <div data-testid="user-message">${"a".repeat(1500)}END</div>
  <div data-testid="assistant-message">START${"b".repeat(5000)}</div>`, "Release plan - Claude");
s = AIRuns.read(w.document, w.location);
assert.equal(s.lastUser().length, 1000); assert.ok(s.lastUser().startsWith("aaa"));
assert.equal(s.lastReply().length, 4000); assert.ok(!s.lastReply().includes("START"));

console.log("content.js: all checks passed");
