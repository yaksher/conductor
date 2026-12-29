"use strict";

function takePairingCode() {
  if (!location.hash && !location.search) return "";
  const match = !location.search && /^#code=([0-9A-HJKMNP-TV-Z]{26})$/.exec(location.hash);
  history.replaceState(null, "", "/");
  return match ? match[1] : "";
}

// All server strings, including command lines and agent reports, are text.
const $ = id => document.getElementById(id);
function el(tag, className, ...children) {
  const element = document.createElement(tag);
  element.className = className;
  element.append(...children);
  return element;
}
function button(label, handler, cls = "") {
  const b = el("button", cls, label);
  b.type = "button";
  b.onclick = event => { if (b.isConnected) handler(event); };
  return b;
}
const paths = {
  Chats: "M21 14a4 4 0 0 1-4 4H9l-6 4V7a4 4 0 0 1 4-4h10a4 4 0 0 1 4 4ZM8 9h8m-8 4h5",
  Tickets: "M4 4h16v5a3 3 0 0 0 0 6v5H4v-5a3 3 0 0 0 0-6ZM14 5v2m0 4v2m0 4v2",
  Board: "M3 4h18v7H3zM3 15h8v5H3zm12 0h6v5h-6z",
  Review: "M12 2 3 6v5q0 7 9 11 9-4 9-11V6ZM8 12l3 3 5-6",
  attach: "M3 5q0-2 2-2h14q2 0 2 2v14q0 2-2 2H5q-2 0-2-2ZM3 17l6-6 6 6m-2-2 3-3 5 5M16 8h.1",
  back: "m15 5-7 7 7 7", close: "m6 6 12 12M6 18 18 6", next: "m9 6 6 6-6 6",
  search: "M18 10.5a7.5 7.5 0 1 1-15 0 7.5 7.5 0 1 1 15 0ZM16 16l5 5",
  connection: "M2 4h20v13H2zM12 17v3m-5 0h10", controls: "M4 6h4m4 0h8M4 18h8m4 0h4M4 12h10m4 0h2M9 4v4m6 2v4m-2 2v4",
  agent: "M16 8a4 4 0 1 1-8 0 4 4 0 1 1 8 0ZM4 21q0-7 8-7t8 7"
};
function icon(name, size = 22) {
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  const path = document.createElementNS(svg.namespaceURI, "path");
  for (const [key, value] of Object.entries({
    viewBox: "0 0 24 24", fill: "none", stroke: "currentColor", "stroke-width": 1.8,
    "stroke-linecap": "round", "stroke-linejoin": "round", width: size, height: size, "aria-hidden": true
  })) svg.setAttribute(key, value);
  path.setAttribute("d", paths[name]);
  svg.append(path);
  return svg;
}

const sheet = document.querySelector("dialog");
const viewport = $("screen");
const content = $("content");
const drafts = new Map();
const replyDrafts = new Map();
let sourcePage;
const encoder = new TextEncoder();
const bytes = text => encoder.encode(text).length;
const title = text => text === "todo" ? "To do" : text.charAt(0).toUpperCase() + text.slice(1).replace(/([a-z])([A-Z])/g, "$1 $2");
const dateTime = time => new Date(time * 1000).toLocaleString([], {dateStyle:"short", timeStyle:"short"});
const sessionLock = "conductor-mobile-session";
const unconfirmed = "Couldn’t confirm revocation. Revoke this device on the Mac.";
const clearSite = unconfirmed + " Clear this site’s data before using this browser again.";
// The origin-wide Web Lock serializes cookie changes with this nonsecret
// ownership record. Preserve the previous "1" marker for uncertain logout.
const pairingState = "conductor-mobile-disconnected";
const owner = id => "device:" + id;
function sharedPairing() {
  try { return localStorage.getItem(pairingState); } catch { return null; }
}
function disconnected(state = sharedPairing()) {
  return state === "1" || state?.startsWith("disconnect:") === true;
}
function recordPairing(state) {
  try {
    if (state === null) localStorage.removeItem(pairingState);
    else localStorage.setItem(pairingState, state);
    return true;
  } catch { return false; }
}
let projectID, projectSuffix, listedProjects, accessUntil, renewal, nextAttempt = 0;
let deviceID, durationHours, snapshot, expiresAt, selected, reviewed, pollTimer, expiryTimer, latestPage;
let tab = "Chats", audience = "forYou", entries = [], before, connected = false, busy = false;
let generation = 0, failures = 0;

function thread(id = selected) {
  return snapshot?.threads.find(item => item.id === id);
}
function present(heading, ...nodes) {
  $("dialog-title").textContent = heading;
  $("detail").replaceChildren(...nodes);
  sheet.showModal();
  sheet.scrollTop = 0;
  $("close").focus();
}
function dismiss() {
  reviewed = null;
  sheet.close();
  $("detail").replaceChildren();
}
function notice(message) {
  $("notice").hidden = !message;
  $("notice").replaceChildren();
  if (message) $("notice").append(el("span", "grow", message), button("Dismiss", () => notice("")));
}

// Each HTTP request gets a fresh nonce. Mutations are never retried automatically.
class Rejected extends Error {}
const browserRoutes = new Set(["/pair", "/session", "/renew", "/logout", "/forget", "/projects", "/api", "/api/images"]);
async function post(path, data = {}, project, device = deviceID, disconnectToken) {
  if (!browserRoutes.has(path)) throw new Rejected("Unavailable in the browser.");
  const current = generation;
  if (path !== "/forget") await waitForAttempt();
  if (generation !== current) throw new Error("Navigation changed");
  const shared = sharedPairing();
  if (path !== "/pair" && path !== "/forget" &&
      (disconnectToken ? shared !== disconnectToken :
        disconnected(shared) || (device && shared && shared !== owner(device)))) {
    throw Object.assign(new Rejected(unconfirmed), {status:401});
  }
  const body = JSON.stringify(data);
  if (bytes(body) > (path === "/api/images" ? 6 * 1024 * 1024 : 16384)) throw new Rejected("Shorten this message before sending.");
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 15000);
  try {
    // A lost pair response may still replace the cookies. Invalidate any
    // previous owner's cleanup rights before dispatch, under the same lock.
    if (path === "/pair" && !recordPairing(disconnected(shared) ? "1" : null)) {
      throw new Rejected("Allow site storage to pair safely across tabs.");
    }
    const response = await fetch(path, {
      method: "POST", credentials: "same-origin", cache: "no-store", redirect: "error",
      headers: { "Content-Type": "application/json", "X-Request-ID": crypto.randomUUID(),
        ...(project ? {"X-Mobile-Project": project} : {}),
        ...(device ? {"X-Mobile-Device": device} : {}) },
      body, signal: controller.signal
    });
    if (!response.ok) {
      const error = new Rejected(response.status === 429 ? "Too many attempts. Wait a second and try again."
        : response.status === 413 ? "Upload too large. Choose smaller images or check your proxy’s upload limit."
        : response.status === 401 ? "This pairing has ended. Get a new code in Conductor."
        : "Conductor refused the request. Check Mobile Control and try again.");
      error.status = response.status;
      if ([401, 429].includes(error.status)) {
        // Explicit refusal leaves the previous cookies intact.
        if (path === "/pair" && shared) recordPairing(shared);
        const seconds = Math.min(3600, Math.max(1, Number(response.headers.get("Retry-After")) || 1));
        nextAttempt = Math.max(nextAttempt, performance.now() + seconds * 1000);
      }
      throw error;
    }
    const result = await response.json();
    if (["/pair", "/session", "/renew"].includes(path) &&
        (!result || typeof result.deviceID !== "string" || !result.deviceID ||
         !Number.isFinite(result.expiresAt) || !Number.isFinite(result.expires_in) ||
         !(result.durationHours > 0) || result.expires_in < 0 || (path !== "/session" && result.expires_in === 0))) {
      throw new Rejected("Invalid session response.");
    }
    if (path === "/pair" || (path === "/session" && !disconnectToken && (!device || device === result.deviceID))) {
      recordPairing(owner(result.deviceID));
    }
    if (path === "/logout") {
      if (!result || Array.isArray(result) || typeof result !== "object" || Object.keys(result).length) {
        throw new Error("Missing logout confirmation");
      }
      if (disconnectToken && sharedPairing() === disconnectToken) recordPairing(null);
    }
    if (path === "/pair" || path === "/renew" || (path === "/session" && result.expires_in === 0)) {
      // Stay inside the exclusive Web Lock until another tab can safely
      // present these cookies. A valid access bootstrap has no charge.
      nextAttempt = Math.max(nextAttempt, performance.now() + 1000);
      await waitForAttempt();
    }
    return result;
  } finally {
    clearTimeout(timeout);
  }
}
// Hold a shared lock through each ordinary request. A rotation in another tab
// would invalidate the old access cookie even for an in-flight submission.
async function authorizedPost(path, data, project) {
  const current = generation;
  await ensureAccess();
  return navigator.locks.request(sessionLock, {mode: "shared"}, () => {
    if (generation !== current) throw new Error("Navigation changed");
    return post(path, data, project);
  });
}
async function api(action, fields) {
  const id = crypto.randomUUID();
  const project = projectID;
  if (!project) throw new Rejected("Choose a project first.");
  const result = await authorizedPost(fields?.images ? "/api/images" : "/api", {id, action, ...fields}, project);
  if (result.id !== id) throw new Error("Unexpected response");
  if (!result.ok) throw new Rejected(result.error || "The request was declined.");
  return result;
}
function clearProject() {
  generation++;
  clearTimeout(pollTimer);
  dismiss();
  notice("");
  drafts.clear();
  replyDrafts.clear();
  sourcePage = null;
  $("reply-draft").replaceChildren();
  preparing = pickerChat = null;
  for (const id of imageDrafts.keys()) discardImages(id);
  $("picker").value = "";
  $("previews").replaceChildren();
  projectSuffix = "";
  listedProjects = projectID = snapshot = selected = before = latestPage = null;
  $("projects").hidden = true;
  $("choices").replaceChildren();
  $("dialog-title").replaceChildren();
  $("composer").classList.remove("editing");
  entries = [];
  connected = busy = false;
  failures = 0;
  tab = "Chats";
  audience = "forYou";
  for (const id of ["project", "subtitle", "network", "content", "hint", "badge"]) $(id).replaceChildren();
  for (const id of ["message", "code", "search"]) $(id).value = "";
  $("message").placeholder = "";
  $("show-completed").checked = false;
  $("pair").reset();
  $("pair-button").disabled = false;
  $("other-project").hidden = true;
  $("workspace").hidden = $("retry").hidden = $("pair").hidden = true;
  $("start").hidden = $("connecting").hidden = false;
  $("connecting").textContent = "Connecting to Conductor…";
}
function reset() {
  clearProject();
  clearTimeout(expiryTimer);
  deviceID = expiresAt = accessUntil = renewal = null;
}
function showPair(message = "") {
  reset();
  $("connecting").hidden = true;
  $("pair").hidden = false;
  pairError(message);
}
function pairError(text) {
  $("pair-error").textContent = text;
  $("pair-error").hidden = !text;
}
async function connect(pairing = false, scannedCode = "") {
  const current = ++generation;
  const code = $("code").value.replace(/[\s-]/g, "").toUpperCase();
  const name = $("name").value.trim();
  if (pairing) {
    if (!name || bytes(name) > 64) return pairError("Enter a device name up to 64 bytes.");
    if (!/^[A-Z0-9]{26}$/.test(code)) return pairError("Enter all 26 characters of the pairing code.");
    pairError("");
  }
  $("retry").hidden = true;
  $("pair-button").disabled = true;
  $("connecting").textContent = "Connecting to Conductor…";
  try {
    const response = await navigator.locks.request(sessionLock, async () => {
      if (generation !== current) throw new Error("Navigation changed");
      if (pairing) return post("/pair", {name, code});
      const session = await post("/session");
      if (generation !== current || session.expires_in > 60) return session;
      // We already hold the lock. Renew directly without a second
      // refresh-only bootstrap, which would consume another second.
      if (deviceID && session.deviceID !== deviceID) throw new Rejected("Pairing changed.");
      deviceID = session.deviceID;
      return post("/renew");
    });
    if (generation !== current) return;
    if (deviceID && response.deviceID !== deviceID) return showPair("Pairing changed. Reload to reconnect.");
    deviceID = response.deviceID;
    setExpiry(response);
    $("code").value = "";
    $("pair").hidden = true;
    await refresh();
  } catch (error) {
    if (generation !== current) return;
    $("pair-button").disabled = false;
    if (error.status === 401 && !pairing) {
      if (deviceID) return forgetPairing();
      if (disconnected()) return showPair(unconfirmed);
      showPair();
      if (scannedCode) {
        $("code").value = scannedCode;
        return connect(true);
      }
      return;
    }
    if (error.status === 429 && pairing) return showPair(error.message);
    const reason = error instanceof Rejected ? error.message : "Can’t reach Conductor on your Mac. Check that it’s awake and Mobile Control is on.";
    if (pairing) {
      pairError(error.status === 401 ? "That code is invalid or expired. Get a new code in Conductor." : reason);
    } else {
      $("connecting").textContent = reason;
      $("retry").hidden = false;
    }
  }
}
function forgetPairing(disconnectToken) {
  // HttpOnly cookies cannot be cleared by JavaScript. Suppress automatic
  // restore even offline, and ask the origin to expire both cookies without
  // repeating logout or attempting another credential check.
  const previous = deviceID;
  showPair(unconfirmed);
  const current = generation;
  navigator.locks.request(sessionLock, async () => {
    if (current !== generation || !previous) return;
    // A different tab may have paired while this cleanup waited for the
    // lock. Without positive ownership, reset only this tab's local view.
    const shared = sharedPairing();
    if (shared && shared !== (disconnectToken || owner(previous))) return;
    if (!shared || !recordPairing("1")) {
      pairError(clearSite);
      return;
    }
    await post("/forget", {}, undefined, previous);
  }).catch(() => {});
}
async function signOut() {
  if (busy) return;
  busy = true;
  const current = ++generation;
  dismiss();
  updateComposer();
  const device = deviceID;
  const token = "disconnect:" + device + ":" + crypto.randomUUID();
  try {
    await navigator.locks.request(sessionLock, async () => {
      if (!device || sharedPairing() !== owner(device)) throw new Error("Pairing changed");
      if (current !== generation) {
        // A page restored from the back/forward cache may still have this
        // lock request queued. Suppress restore without touching cookies.
        recordPairing("1");
        return;
      }
      // Persist intent before the first await. Even a lost renewal response
      // or pagehide during logout must leave automatic restore disabled.
      if (!recordPairing(token)) {
        // Storage may still be readable when quota prevents writes.
        showPair(clearSite);
        return;
      }
      if (Date.now() + 60000 >= accessUntil) {
        await rotateAccess(device, false, token);
        if (current !== generation) throw new Error("Navigation changed");
      }
      await post("/logout", {}, undefined, device, token);
    });
    if (current === generation) showPair("Disconnected. Use a new code to pair again.");
  } catch {
    // Only this operation knows the token. A stale tab cannot use a generic
    // disconnected marker to erase a replacement pairing's cookies.
    if (current === generation) forgetPairing(token);
  }
}
function setExpiry(response) {
  clearTimeout(expiryTimer);
  accessUntil = Date.now() + response.expires_in * 1000;
  expiresAt = response.expiresAt;
  durationHours = response.durationHours;
  // Clear the screen even when disconnected. The Mac enforces its own deadline.
  expiryTimer = setTimeout(() => showPair("Pairing expired. Get a new code in Conductor."),
    expiresAt * 1000 - Date.now());
}
async function waitForAttempt() {
  while (performance.now() < nextAttempt) {
    await new Promise(resolve => setTimeout(resolve, Math.ceil(nextAttempt - performance.now())));
  }
}

// Cookies are shared across tabs. Recheck inside the origin-wide lock so a
// second tab uses the first tab’s new access cookie, never its spent refresh.
async function ensureAccess(manual = false) {
  if (renewal) return renewal;
  if (!manual && Date.now() + 60000 < accessUntil) return;
  const device = deviceID;
  const pending = renewal = navigator.locks.request(sessionLock, () => rotateAccess(device, manual));
  try {
    await pending;
  } finally {
    if (renewal === pending) renewal = null;
  }
}
async function rotateAccess(device, manual, disconnectToken) {
  if (device !== deviceID) return;
  const session = await post("/session", {}, undefined, device, disconnectToken);
  if (device !== deviceID) return;
  if (session.deviceID !== device) return showPair("Pairing changed. Reload to reconnect.");
  if (!manual && session.expires_in > 60) return setExpiry(session);
  const response = await post("/renew", {}, undefined, device, disconnectToken);
  if (device !== deviceID) return;
  if (response.deviceID !== device) return forgetPairing();
  setExpiry(response);
}
async function renewSession() {
  if (busy || !expiresAt) return;
  busy = true;
  const current = ++generation;
  clearTimeout(pollTimer);
  dismiss();
  updateComposer();
  try {
    await ensureAccess(true);
    if (current !== generation) return;
    notice("Session renewed until " + dateTime(expiresAt) + ".");
  } catch (error) {
    if (current !== generation) return;
    if (error.status === 401) return forgetPairing();
    notice("Couldn’t confirm renewal. Check your connection and try again before expiry.");
  } finally {
    if (current === generation) {
      busy = false;
      updateComposer();
      refresh();
    }
  }
}
function connectionInfo() {
  const duration = durationHours === 12 ? "12 hours" : durationHours === 24 ? "1 day" : durationHours / 24 + " days";
  present("Connection", el("strong", "", projectLabel()), el("p", "", location.host),
    el("p", "", "This pairing expires " + dateTime(expiresAt) + "."),
    button("Switch project", switchProject),
    button("Renew session for " + duration, renewSession),
    el("h3", "", "Add to Home Screen"),
    el("p", "", "On iPhone, use Share in Safari. On Android, open Chrome’s menu. Choose Add to Home Screen and pair again if prompted."),
    button("Refresh now", () => { dismiss(); refresh(); }),
    button("Disconnect this phone", signOut, "error"));
}

function chooseProject() {
  if (busy) return;
  clearProject();
  refresh();
}
function switchProject() {
  if (busy) return;
  if (preparing || imageDrafts.size || replyDrafts.size || [...drafts.values()].some(Boolean)) {
    present("Switch project?", el("p", "", "Switching clears all unsent messages and attachments in this project."),
      button("Discard drafts and switch", chooseProject, "error"), button("Cancel", dismiss));
  } else chooseProject();
}
function projectLabel() {
  return snapshot.project + projectSuffix;
}
function renderProjects(projects) {
  $("connecting").hidden = $("retry").hidden = true;
  $("projects").hidden = false;
  if (equal(listedProjects, projects)) return;
  listedProjects = projects;
  const choices = $("choices");
  const items = projects.map(project => {
    const duplicates = projects.filter(other => other.name === project.name && other.id !== project.id);
    let length = 8;
    while (length < project.id.length && duplicates.some(other => other.id.startsWith(project.id.slice(0, length)))) length++;
    const suffix = duplicates.length ? " · " + project.id.slice(0, length) : "";
    const item = button(el("strong", "", project.name + suffix), () => {
      if (busy || !choices.contains(item)) return;
      clearProject();
      projectID = project.id;
      projectSuffix = suffix;
      refresh();
    });
    item.append(el("small", "", project.ready ? "Ready" : "Waiting for Codex"), icon("next", 16));
    return item;
  });
  choices.replaceChildren(...(items.length ? items : [el("p", "", "Open a project in this Conductor app to see it here.")]));
}
function schedule() {
  clearTimeout(pollTimer);
  if (!document.hidden && expiresAt) {
    pollTimer = setTimeout(() => refresh(), Math.min(30000, 3000 * 2 ** failures));
  }
}
function offline(error) {
  if (error.status === 403 && projectID) return chooseProject();
  if (error.status === 401) return forgetPairing();
  connected = false;
  failures++;
  if (reviewed) dismiss();
  const message = error instanceof Rejected ? error.message : "Connection lost. Reconnecting…";
  if (!snapshot) {
    listedProjects = null;
    $("projects").hidden = true;
    $("choices").replaceChildren();
    $("connecting").hidden = false;
    $("pair").hidden = true;
    $("other-project").hidden = !projectID;
    $("connecting").textContent = message;
    $("retry").hidden = false;
  } else {
    $("network").hidden = false;
    $("network").replaceChildren(el("span", "grow", message), button("Retry", () => refresh()));
    $("connection").classList.add("offline");
    renderHeader();
  }
  schedule();
}

// Ignore reads that return after navigation, sign-out or a newer request.
async function refresh(older = false) {
  if (busy || !expiresAt) return;
  clearTimeout(pollTimer);
  const current = ++generation;
  try {
    if (!projectID) {
      const {projects} = await authorizedPost("/projects");
      if (current !== generation) return;
      failures = 0;
      renderProjects(projects);
      return schedule();
    }
    const {snapshot: next} = await api("snapshot");
    if (current !== generation) return;
    const changed = !equal(snapshot, next);
    snapshot = next;
    if (selected && !thread()) {
      navigate("Chats");
      notice("This chat is no longer available.");
      return;
    }
    if (reviewed && !stillValid(reviewed)) {
      dismiss();
      notice("This request changed on your Mac. Review the latest state.");
    }
    let page;
    if (selected || tab === "Board") {
      page = await api(selected ? "history" : "board", {
        agentID: selected || undefined, before: older ? before : sourcePage?.before,
        audience: selected === "main" ? audience : undefined
      });
      if (current !== generation) return;
    }
    failures = 0;
    connected = true;
    $("workspace").hidden = false;
    $("start").hidden = $("network").hidden = true;
    $("connection").classList.remove("offline");
    renderHeader();
    if (page) renderFeed(page, older);
    else if (changed || !content.childElementCount) renderList();
    schedule();
  } catch (error) {
    if (current === generation) offline(error);
  }
}

function navigate(section, id, source) {
  sourcePage = source;
  dismiss();
  tab = section;
  selected = id;
  preparing = pickerChat = null;
  renderImages();
  $("search").value = "";
  $("message").value = drafts.get(id) || "";
  entries = [];
  before = latestPage = null;
  viewport.scrollTop = 0;
  content.replaceChildren();
  renderHeader();
  if (selected || tab === "Board") content.append(el("p", "card", "Loading…"));
  else renderList();
  viewport.focus({preventScroll:true});
  refresh();
}
function renderHeader() {
  const agent = thread();
  renderReplyDraft();
  $("mark").hidden = $("heading").hidden = document.querySelector("nav").hidden = !!agent;
  $("controls").hidden = $("back").hidden = $("composer").hidden = !agent;
  $("audience").hidden = selected !== "main";
  for (const option of $("audience").children) option.setAttribute("aria-pressed", String(audience === option.id));
  $("project").textContent = agent?.name || projectLabel();
  $("subtitle").textContent = agent ? [projectLabel(), agent.status, agent.queued ? agent.queued + " queued" : ""].filter(Boolean).join(" · ")
    : failures ? "Offline" : snapshot.paused ? "Project paused" : snapshot.ready ? "Connected to Conductor" : "Waiting for Codex";
  $("title").textContent = tab;
  const search = $("search");
  search.parentElement.hidden = !["Chats", "Tickets"].includes(tab);
  search.placeholder = tab === "Chats" ? "Find an agent" : "Find a ticket";
  search.setAttribute("aria-label", search.placeholder);
  $("ticket-filter").hidden = tab !== "Tickets";
  for (const item of document.querySelectorAll("nav button")) {
    if (item.dataset.tab === tab) item.setAttribute("aria-current", "page");
    else item.removeAttribute("aria-current");
  }
  $("badge").textContent = snapshot.approvals.length;
  $("badge").hidden = !snapshot.approvals.length;
  updateComposer();
}
function empty(symbol, heading, description) {
  return el("div", "empty", icon(symbol), el("h2", "", heading), el("p", "", description));
}
function row(name, description, select, leading, trailing) {
  const text = el("div", "grow", el("strong", "", name), el("small", "", description));
  const item = select ? button(text, select, "row") : el("div", "row", text);
  if (leading) item.prepend(leading);
  if (trailing) item.append(trailing);
  if (select) item.append(icon("next", 16));
  return item;
}
function renderList() {
  const query = $("search").value.trim().toLocaleLowerCase();
  const matches = (...parts) => parts.join(" ").toLocaleLowerCase().includes(query);
  const groups = new Map();
  let hiddenMatches = false;
  function add(heading, node) {
    if (!groups.has(heading)) groups.set(heading, el("div", "group"));
    groups.get(heading).append(node);
  }
  content.replaceChildren();
  if (tab === "Chats") {
    for (const agent of snapshot.threads) {
      if (!matches(agent.name, agent.role, agent.status)) continue;
      const main = agent.role === "conductor";
      const avatar = main ? $("mark").cloneNode() : el("span", "avatar", icon("agent"));
      avatar.removeAttribute("id");
      const info = [main ? "Project lead" : title(agent.role), agent.queued ? agent.queued + " queued" : "", drafts.get(agent.id) || imageDrafts.has(agent.id) ? "Draft" : ""];
      const status = el("span", "status" + (agent.paused ? " waiting" : agent.running ? " active" : ""), agent.status);
      add(main ? "Main chat" : "Agents", row(agent.name, info.filter(Boolean).join(" · "),
        () => navigate("Chats", agent.id), avatar, status));
    }
  } else if (tab === "Tickets") {
    const showCompleted = $("show-completed").checked;
    for (const ticket of snapshot.tickets) {
      const owner = ticket.assignee && thread(ticket.assignee);
      const author = owner?.name || ticket.assignee || "Unassigned";
      if (!matches(ticket.id, ticket.title, author, title(ticket.status))) continue;
      if (ticket.status === "done" && !showCompleted) {
        hiddenMatches = true;
        continue;
      }
      add(title(ticket.status), row(ticket.title, ticket.id + " · " + author,
        owner ? () => navigate("Chats", owner.id) : null));
    }
  } else {
    for (const request of snapshot.approvals) {
      const agent = thread(request.agentID);
      if (!agent) continue;
      const item = row(agent.name, request.command, () => review(agent, request), el("span", "avatar", icon("Review")));
      item.querySelector("small").className = "preview";
      add("Pending commands", item);
    }
  }
  const order = tab === "Chats" ? ["Main chat", "Agents"] : [...groups.keys()];
  for (const label of order) {
    const group = groups.get(label);
    if (group) content.append(el("h3", "", label === "Main chat" ? label : label + " · " + group.childElementCount), group);
  }
  if (!groups.size) {
    const words = hiddenMatches
      ? [query ? "Matching tickets are completed" : "Completed tickets are hidden", "Turn on Show completed to see them."]
      : query ? ["No matches", "Try another search or clear the search field."]
      : tab === "Review" ? ["Nothing to review", "Only eligible commands appear here when approvals are enabled. Check your Mac for other requests."]
      : tab === "Chats" ? ["No chats yet", "Open a project chat on your Mac to get started."]
      : ["No tickets yet", "New tickets will appear here as the team plans its work."];
    content.append(empty(tab, ...words));
  }
  if (snapshot.truncated) content.append(el("p", "card", "Only part of this project is shown. Open Conductor on your Mac for the full list."));
}

function focusSource(id) {
  const row = Array.from(content.querySelectorAll("article")).find(node => node.dataset.itemId === id);
  if (!row) return false;
  row.focus({preventScroll:true});
  row.scrollIntoView({block:"center"});
  return true;
}
function quote(reply, draft = false) {
  const label = el("strong", "", (draft ? "Replying to " : "") + reply.authorName);
  const preview = button(label, () => {
    if (!busy && !focusSource(reply.itemID)) navigate("Chats", selected, reply);
  }, "quote");
  preview.append(el("span", "", reply.excerpt));
  preview.title = "Show original message";
  return preview;
}
function beginReply(entry, author) {
  if (busy || !thread() || $("message").readOnly) return;
  replyDrafts.set(selected, {
    itemID: entry.itemID, authorName: author, excerpt: entry.text.slice(0, 512) || "Attachment",
    before: String(BigInt(entry.id) + 1n), audience: selected === "main" ? audience : undefined
  });
  renderReplyDraft();
  updateComposer();
  $("message").focus();
}
function hiddenReply() {
  const reply = replyDrafts.get(selected);
  return reply?.audience && reply.audience !== audience;
}
function renderReplyDraft() {
  const box = $("reply-draft");
  const reply = replyDrafts.get(selected);
  box.hidden = !reply;
  if (!reply) return box.replaceChildren();
  const cancel = button(icon("close"), () => {
    if (busy) return;
    replyDrafts.delete(selected);
    renderReplyDraft();
    updateComposer();
    $("message").focus();
  }, "icon");
  cancel.setAttribute("aria-label", "Cancel reply");
  // Never preview Full Stream content in For You, or submit without the selected context.
  const preview = hiddenReply() ? button("Return to the selected message", () => $(reply.audience).click(), "quote")
    : quote(reply, true);
  box.replaceChildren(preview, cancel);
}

// Preserve the scroll anchor while paging back and follow new messages only
// when already at the bottom. Replace overlapping history to pick up streams.
function renderFeed(page, older) {
  const batch = page.history || page.board;
  const first = entries.length === 0 && !before;
  const bottom = viewport.scrollHeight - viewport.scrollTop - viewport.clientHeight < 60;
  const height = viewport.scrollHeight;
  const top = viewport.scrollTop;
  let next, cursor = page.before;
  if (older) {
    next = [...batch, ...entries];
  } else {
    // A page containing only tool activity can have a cursor and zero visible
    // messages. A repeat poll must not erase earlier pages the user opened.
    if (latestPage && equal(latestPage.batch, batch) && latestPage.before === cursor) return;
    latestPage = {batch, before: cursor};
    const overlap = batch.length ? entries.findIndex(entry => entry.id === batch[0].id) : -1;
    if (overlap > 0 || (overlap === 0 && !before)) {
      next = [...entries.slice(0, overlap), ...batch];
      cursor = before;
    } else next = batch;
  }
  if (!first && before === cursor && equal(entries, next)) return;
  entries = next;
  before = cursor;
  content.replaceChildren();
  if (before) content.append(button("Load earlier " + (selected ? "messages" : "posts"), () => refresh(true), "more"));
  if (!entries.length) {
    content.append(selected ? empty("Chats", "No messages here", "Only conversation text appears on your phone. Check your Mac for tools and files.")
      : empty("Board", "No posts yet", "Public updates between agents will appear here."));
  }
  for (const entry of entries) {
    const author = selected ? (entry.kind === "user" ? "You" : entry.kind === "assistant" ? thread().name : title(entry.kind))
      : (thread(entry.sender)?.name || entry.sender) + (entry.recipient ? " → " + (thread(entry.recipient)?.name || entry.recipient) : "");
    const heading = el("div", "bubble-head",
      el("small", "", author + " · " + dateTime(entry.timestamp) + (entry.streaming ? " · Writing…" : "")));
    const item = el("article", selected ? "bubble " + entry.kind : "card", heading);
    if (selected && entry.itemID) {
      item.dataset.itemId = entry.itemID;
      item.tabIndex = -1;
      const action = button("Reply", () => beginReply(entry, author), "reply-action");
      action.disabled = busy || $("message").readOnly;
      heading.append(action);
    }
    if (selected && entry.reply) item.append(quote(entry.reply));
    item.append(el("div", "copy", entry.text));
    if (entry.truncated) item.append(el("small", "", "Open on your Mac for the full text."));
    if (entry.tags?.length) item.append(el("div", "tags", entry.tags.map(tag => "#" + tag).join(" ")));
    content.append(item);
  }
  if (sourcePage) {
    content.append(button("Back to latest messages", () => navigate("Chats", selected), "more"));
    if (first) {
      if (!focusSource(sourcePage.itemID)) notice("The original message is no longer available.");
      return;
    }
  }
  if (older) viewport.scrollTop = top + viewport.scrollHeight - height;
  else viewport.scrollTop = first || bottom ? viewport.scrollHeight : top;
}

// JSONEncoder need not preserve property order.
function equal(a, b) {
  const stable = (_, value) => value && typeof value === "object" && !Array.isArray(value)
    ? Object.fromEntries(Object.keys(value).sort().map(key => [key, value[key]])) : value;
  return JSON.stringify(a, stable) === JSON.stringify(b, stable);
}
function stillValid({agent, approval}) {
  return thread(agent.id)?.revision === agent.revision &&
    (!approval || snapshot.approvals.some(item => equal(item, approval)));
}
async function perform(action, agent, fields = {}) {
  if (busy || !connected) return;
  if (!stillValid({agent}) || !agent.actions.includes(action)) {
    dismiss();
    return notice("This chat changed. Review it and try again.");
  }
  if (action === "send" || action === "steer") {
    if (agent.id !== selected || hiddenReply()) return;
    fields.replyingTo = replyDrafts.get(agent.id)?.itemID;
  }
  const current = ++generation;
  busy = true;
  clearTimeout(pollTimer);
  dismiss();
  notice("");
  updateComposer();
  try {
    await api(action, {agentID: agent.id, revision: agent.revision, ...fields});
    if (current !== generation) return;
    if (fields.images) {
      discardImages(agent.id);
      renderImages();
    }
    if (fields.replyingTo && replyDrafts.get(agent.id)?.itemID === fields.replyingTo) {
      replyDrafts.delete(agent.id);
      renderReplyDraft();
    }
    if ((action === "send" || action === "steer") && selected === agent.id && sourcePage) {
      sourcePage = before = latestPage = null;
      entries = [];
      content.replaceChildren();
    }
    if (fields.text && drafts.get(agent.id) === fields.text) {
      drafts.delete(agent.id);
      if (selected === agent.id) $("message").value = "";
    }
  } catch (error) {
    if (current !== generation) return;
    if (error.status === 401) return forgetPairing();
    if (error.status === 403) {
      busy = false;
      return chooseProject();
    }
    notice(error instanceof Rejected ? error.message : "No confirmation from your Mac. Check the latest activity before trying again.");
  } finally {
    if (current === generation) {
      busy = connected = false;
      updateComposer();
      refresh();
    }
  }
}
// Keep prepared images local to this page and chat until an explicit send.
// Each navigation or session reset cancels pending picker and decode callbacks.
const imageDrafts = new Map();
let preparing, pickerChat;
const imageBytes = images => images.reduce((total, image) => total + image.size, 0);
function discardImages(id) {
  for (const image of imageDrafts.get(id) || []) URL.revokeObjectURL(image.preview);
  imageDrafts.delete(id);
}
function renderImages() {
  const tray = $("previews");
  tray.replaceChildren();
  for (const [index, image] of (imageDrafts.get(selected) || []).entries()) {
    const preview = el("img", "");
    preview.alt = "Attached image " + (index + 1);
    preview.src = image.preview;
    const remove = button(icon("close", 16), () => {
      if (busy || preparing) return;
      const images = imageDrafts.get(selected);
      images.splice(index, 1);
      URL.revokeObjectURL(image.preview);
      if (!images.length) imageDrafts.delete(selected);
      renderImages();
      updateComposer();
    }, "icon");
    remove.setAttribute("aria-label", "Remove image " + (index + 1));
    tray.append(el("div", "thumbnail", preview, remove));
  }
}
async function prepareImage(file) {
  if (!/^image\/(png|jpeg|webp|heic|heif)$/.test(file.type)) {
    throw new Rejected("Choose a JPEG, PNG, WebP or supported HEIC image.");
  }
  if (!file.size || file.size > 20 * 1024 * 1024) throw new Rejected("Choose an image up to 20 MiB.");
  const image = new Image();
  const canvas = document.createElement("canvas");
  image.src = URL.createObjectURL(file);
  try {
    await image.decode();
    const w = image.naturalWidth, h = image.naturalHeight;
    if (!w || !h || w * h > 32000000) throw new Rejected("Choose an image up to 32 megapixels.");
    const scale = Math.min(1, 2048 / Math.max(w, h));
    canvas.width = Math.max(1, Math.round(w * scale));
    canvas.height = Math.max(1, Math.round(h * scale));
    const context = canvas.getContext("2d");
    const type = file.type === "image/png" ? "image/png" : "image/jpeg";
    if (type === "image/jpeg") {
      context.fillStyle = "white";
      context.fillRect(0, 0, canvas.width, canvas.height);
    }
    context.drawImage(image, 0, 0, canvas.width, canvas.height);
    const blob = await new Promise(resolve => canvas.toBlob(resolve, type, .88));
    if (!blob) throw new Error();
    if (blob.size > 4 * 1024 * 1024) throw new Rejected("Choose a smaller image or a JPEG.");
    const data = await new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(reader.result);
      reader.onerror = reject;
      reader.readAsDataURL(blob);
    });
    return {data, blob, size: blob.size};
  } finally {
    URL.revokeObjectURL(image.src);
    canvas.width = canvas.height = 0;
  }
}
async function addImages(files) {
  if (preparing || busy || !thread() || $("message").readOnly || !files.length) return;
  const prior = imageDrafts.get(selected) || [];
  if (prior.length + files.length > 3) return notice("Attach up to three images per message.");
  const pending = preparing = {};
  updateComposer();
  try {
    const added = [];
    for (const file of files) {
      added.push(await prepareImage(file));
      if (pending !== preparing) return;
      if (imageBytes(prior) + imageBytes(added) > 4 * 1024 * 1024) {
        throw new Rejected("Prepared images exceed 4 MiB. Choose smaller or fewer images.");
      }
    }
    if (imageBytes([...imageDrafts.values()].flat()) + imageBytes(added) > 12 * 1024 * 1024) {
      throw new Rejected("Send or remove images from other chat drafts first.");
    }
    imageDrafts.set(selected, prior.concat(added.map(({data, blob, size}) =>
      ({data, size, preview: URL.createObjectURL(blob)}))));
    renderImages();
  } catch (error) {
    if (pending === preparing) notice(error instanceof Rejected ? error.message : "Couldn’t read this image. Try a JPEG or PNG.");
  } finally {
    if (pending === preparing) {
      preparing = null;
      updateComposer();
    }
  }
}
function sendDraft(action, agent) {
  if (preparing || agent.id !== selected || $("send").disabled) return;
  const images = imageDrafts.get(selected)?.map(image => image.data);
  perform(action, agent, {text: $("message").value, images});
}

function updateComposer() {
  const agent = thread();
  if (!agent) return;
  const can = action => agent.actions.includes(action);
  const input = $("message");
  const steering = can("steer");
  const allowed = steering || can("send");
  const tooLong = bytes(input.value) > 8192;
  $("send").textContent = steering ? "Steer" : agent.running ? "Queue" : "Send";
  const count = imageDrafts.get(selected)?.length || 0;
  for (const action of content.querySelectorAll(".reply-action")) action.disabled = busy || !allowed;
  $("send").disabled = busy || !!hiddenReply() || !!preparing || !connected || !allowed || (!input.value.trim() && !count) || tooLong;
  $("attach").disabled = busy || !!preparing || !allowed || count >= 3;
  for (const remove of $("previews").querySelectorAll("button")) remove.disabled = busy || !!preparing;
  $("controls").disabled = busy || !!preparing || !connected;
  input.placeholder = allowed ? "Message " + agent.name : "Read-only chat";
  input.readOnly = !allowed;
  $("hint").classList.toggle("tip", allowed && !preparing && !tooLong);
  $("hint").textContent = preparing ? "Preparing images…" : tooLong ? "Shorten your message to 8,192 bytes or less."
    : !allowed ? can("resume") ? "Use chat controls to resume this agent." : "Chat unavailable. Check the project on your Mac."
    : steering ? "Steer the current turn or queue a follow-up in chat controls."
    : agent.running ? "Queued messages start after this turn." : "";
}
function controls() {
  const agent = thread();
  reviewed = {agent};
  const nodes = [el("strong", "", agent.name), el("p", "", agent.status + " · " + agent.queued + " queued")];
  const can = action => agent.actions.includes(action);
  if (can("send") && can("steer") && !$("send").disabled) {
    nodes.push(button("Queue as a new turn", () => sendDraft("send", agent)));
  }
  if (can("resume")) nodes.push(button("Resume agent", () => perform("resume", agent)));
  if (can("pause")) nodes.push(button("Pause agent", () => perform("pause", agent)));
  if (can("stop")) nodes.push(button("Stop turn…", () => {
    present("Stop this turn?", el("strong", "", agent.name), el("p", "", "Interrupt this agent and discard the active request. Changes already made will remain."),
      button("Stop turn", () => perform("stop", agent), "error"), button("Cancel", dismiss));
  }, "error"));
  for (const approval of snapshot.approvals.filter(item => item.agentID === agent.id)) {
    nodes.push(button("Review command", () => review(agent, approval)));
  }
  if (nodes.length === 2) nodes.push(el("p", "", "No actions are available for this agent."));
  present("Chat controls", ...nodes);
}
function review(agent, approval) {
  if (!connected || busy) return notice("Wait for a connection before reviewing.");
  reviewed = {agent, approval};
  const nodes = [el("strong", "", agent.name), el("small", "", projectLabel() + " · " + agent.id)];
  if (approval.reason) nodes.push(el("h3", "", "Reason"), el("div", "copy", approval.reason));
  if (approval.cwd) nodes.push(el("h3", "", "Working directory"), el("pre", "", approval.cwd));
  nodes.push(el("h3", "", "Command"), el("pre", "", approval.command),
    el("p", "", "Allowing this request lets the agent run this command once on your Mac."));
  for (const action of ["approve", "decline"]) {
    if (agent.actions.includes(action)) {
      nodes.push(button(action === "approve" ? "Allow once" : "Decline",
        () => perform(action, agent, {approvalID: approval.id}), action === "approve" ? "primary" : "error"));
    }
  }
  present("Review command", ...nodes);
}

for (const section of ["Chats", "Tickets", "Board", "Review"]) {
  const item = button(section, () => navigate(section));
  item.dataset.tab = section;
  item.prepend(icon(section));
  if (section === "Review") {
    const badge = el("span", "badge");
    badge.id = "badge";
    item.append(badge);
  }
  document.querySelector("nav").append(item);
}
for (const id of ["back", "controls", "connection", "close", "attach"]) $(id).append(icon(id));
$("search").parentElement.prepend(icon("search", 18));
$("search").oninput = renderList;
$("show-completed").onchange = renderList;
for (const option of $("audience").children) {
  option.onclick = () => {
    if (audience === option.id) return;
    audience = option.id;
    navigate("Chats", selected);
  };
}
$("back").onclick = () => navigate("Chats");
$("connection").onclick = connectionInfo;
$("switch").onclick = switchProject;
$("other-project").onclick = chooseProject;
$("disconnect").onclick = signOut;
$("reload-projects").onclick = () => refresh();
$("controls").onclick = controls;
$("close").onclick = dismiss;
sheet.oncancel = dismiss;
$("attach").onclick = () => {
  pickerChat = selected;
  $("picker").click();
};
$("picker").onchange = event => {
  const files = Array.from(event.target.files);
  event.target.value = "";
  if (pickerChat === selected) addImages(files);
  pickerChat = null;
};
$("message").onpaste = event => {
  const data = event.clipboardData;
  if (!data) return;
  const files = Array.from(data.files);
  if (!files.length) {
    for (const item of data.items || []) {
      if (item.kind === "file") files.push(item.getAsFile());
    }
  }
  if (!files.length) return;
  event.preventDefault();
  if (files.includes(null)) return notice("Couldn’t read this image. Use Attach images instead.");
  addImages(files);
};
$("message").onfocus = () => $("composer").classList.add("editing");
$("message").onblur = () => $("composer").classList.remove("editing");
$("message").oninput = () => {
  drafts.set(selected, $("message").value);
  updateComposer();
};
$("composer").onsubmit = event => {
  event.preventDefault();
  if (!$("send").disabled) {
    const agent = thread();
    sendDraft(agent.actions.includes("steer") ? "steer" : "send", agent);
  }
};
$("pair").onsubmit = event => { event.preventDefault(); connect(true); };
$("retry").onclick = () => expiresAt ? refresh() : connect();
window.addEventListener("online", () => { if (expiresAt) refresh(); });
document.addEventListener("visibilitychange", () => {
  if (document.hidden) clearTimeout(pollTimer);
  else if (expiresAt) refresh();
});
window.addEventListener("pagehide", reset);
window.addEventListener("pageshow", event => { if (event.persisted) start(); });
function start() {
  const scanned = takePairingCode();
  if (disconnected()) return showPair(unconfirmed);
  if (location.protocol === "https:" && window.isSecureContext && crypto.randomUUID && navigator.locks) connect(false, scanned);
  else $("connecting").textContent = "Open the HTTPS address shown on your Mac in a current version of Safari or Chrome.";
}
start();
