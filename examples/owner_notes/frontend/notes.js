const shell = document.querySelector("main");
const styles = document.createElement("link");
styles.rel = "stylesheet";
styles.href = "/build/static/notes.css";
document.head.append(styles);

const page = "/account/notes";
const endpoints = Object.freeze({
  read: "/account/notes/data",
  create: "/account/notes/create",
  update: "/account/notes/update",
  remove: "/account/notes/delete",
});
const decimal = /^[1-9][0-9]{0,18}(?![\s\S])/;
const csrf = /^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048](?![\s\S])/;
const encoder = new TextEncoder();

function element(tag, text) {
  const node = document.createElement(tag);
  if (text !== undefined) node.textContent = text;
  return node;
}

function sameOrigin(path, options = {}) {
  return fetch(path, {
    cache: "no-store",
    redirect: "error",
    ...options,
    referrerPolicy: "same-origin",
    mode: "same-origin",
    credentials: "same-origin",
  });
}

class ClientError extends Error {}
class SessionUnavailable extends ClientError {}
class Reconcile extends ClientError {}

const unconfirmed = "Could not confirm the change. Reload notes to check their current state.";
const refused = "This change was refused. Reload notes before retrying.";

function changedSession() {
  return new SessionUnavailable("Sign-in changed. Reload notes to open the current workspace.");
}

function requireRead(response) {
  if (response.status === 403) throw new SessionUnavailable("Sign in again to access your notes.");
  if (!response.ok) throw new ClientError("Notes are unavailable. Reload to check their current state.");
}

function checkedMedia(response, expected) {
  if (response.headers.get("Content-Type")?.split(";")[0] !== expected) throw new Error("Unexpected media");
}

async function loadNotes() {
  const response = await sameOrigin(endpoints.read);
  requireRead(response);
  checkedMedia(response, "application/vnd.api+json");
  const { data } = await response.json();
  if (!Array.isArray(data) || data.length > 10) throw new Error("Unexpected notes collection");
  const ids = new Set();
  return data.map(({ type, id, attributes }) => {
    const { revision, body } = attributes ?? {};
    const bytes = typeof body === "string" ? encoder.encode(body).length : 0;
    if (type !== "owner-note" || typeof id !== "string" || typeof revision !== "string" ||
        !decimal.test(id) || !decimal.test(revision) || ids.has(id) || bytes < 1 || bytes > 160) {
      throw new Error("Unexpected note");
    }
    ids.add(id);
    return { id, revision, body };
  });
}

async function formToken() {
  try {
    const response = await sameOrigin(page);
    requireRead(response);
    checkedMedia(response, "text/html");
    const parsed = new DOMParser().parseFromString(await response.text(), "text/html");
    const forms = [...parsed.forms].filter(form =>
      form.getAttribute("action") === endpoints.create && form.getAttribute("method")?.toLowerCase() === "post");
    const tokens = forms.length === 1 ? forms[0].querySelectorAll('input[type="hidden"][name="_token"]') : [];
    const token = tokens.length === 1 ? tokens[0].value : "";
    if (!csrf.test(token)) throw new Error("Missing form token");
    return token;
  } catch (error) {
    if (error instanceof SessionUnavailable) throw error;
    throw new SessionUnavailable("Could not verify sign-in. Reload notes before continuing.");
  }
}

async function verifyToken(expected) {
  const token = await formToken();
  if (expected !== null && token !== expected) throw changedSession();
  return token;
}

async function readWorkspace(expected) {
  const initial = await verifyToken(expected);
  const notes = await loadNotes();
  await verifyToken(initial);
  return { token: initial, notes };
}

async function unconfirmedChange(token) {
  try {
    await verifyToken(token);
  } catch {
    throw new SessionUnavailable(unconfirmed);
  }
  throw new Reconcile(unconfirmed);
}

async function change(path, fields, token) {
  await verifyToken(token);
  let response;
  try {
    response = await sameOrigin(path, {
      method: "POST",
      // The server also compares this pinned value with the live cookie pair.
      body: new URLSearchParams({ ...fields, _token: token }),
      // The protected form endpoint returns a fixed same-origin 303.
      redirect: "follow",
    });
  } catch {
    return unconfirmedChange(token);
  }
  if ([403, 409, 422].includes(response.status)) {
    await verifyToken(token);
    throw new Reconcile(refused);
  }
  if (!response.ok || !response.redirected ||
      response.url !== new URL(page, location.origin).href ||
      response.headers.get("Content-Type")?.split(";")[0] !== "text/html") {
    return unconfirmedChange(token);
  }
  try {
    return await readWorkspace(token);
  } catch (error) {
    if (error instanceof SessionUnavailable) throw error;
    return unconfirmedChange(token);
  }
}

const reload = element("button", "Reload notes");
reload.type = "button";
const status = element("p");
status.setAttribute("role", "status");
status.setAttribute("aria-live", "polite");
const controls = element("div");
controls.className = "notes-controls";
controls.append(reload, status);

const items = element("div");
items.className = "notes-items";
const list = element("section");
list.setAttribute("aria-labelledby", "notes-heading");
const heading = element("h2", "Your notes");
heading.id = "notes-heading";
list.append(heading, items);
let busy = false;
let verifying = false;
let reloadOnly = false;
let token = null;
const editors = new Map();

function canWrite() {
  return token !== null && !busy && !verifying && !reloadOnly && !document.hidden;
}

function syncControls() {
  const show = token !== null && !verifying && !reloadOnly && !document.hidden;
  create.form.hidden = list.hidden = !show;
  create.field.disabled = create.form.querySelector("button").disabled = !canWrite();
  for (const { article } of editors.values()) {
    for (const control of article.querySelectorAll("button, textarea")) control.disabled = !canWrite();
  }
  reload.disabled = busy || verifying;
  shell.setAttribute("aria-busy", String(busy || verifying));
}

function clearWorkspace() {
  token = null;
  reloadOnly = false;
  create.field.value = "";
  items.replaceChildren();
  editors.clear();
}

function failed(error) {
  if (error instanceof SessionUnavailable) clearWorkspace();
  else reloadOnly = true;
  status.textContent = error instanceof ClientError
    ? error.message
    : "Could not load notes. Reload to check their current state.";
}

async function perform(task, success, discard = () => {}) {
  if (busy || verifying) return;
  busy = true;
  status.textContent = "Working…";
  syncControls();
  try {
    const dropped = await task();
    status.textContent = dropped ? success + " Drafts for changed notes were cleared." : success;
  } catch (error) {
    if (error instanceof Reconcile) discard();
    failed(error);
  } finally {
    busy = false;
    syncControls();
  }
}

function noteForm(label, buttonText, initial, action) {
  const form = element("form");
  const labelNode = element("label", label);
  const field = element("textarea");
  field.name = "body";
  field.value = initial;
  field.rows = 3;
  field.maxLength = 160;
  field.required = true;
  labelNode.append(field);
  const button = element("button", buttonText);
  button.type = "submit";
  form.append(labelNode, button);
  form.addEventListener("submit", event => {
    event.preventDefault();
    if (!canWrite()) return;
    const bytes = field.value.length > 160 ? 161 : encoder.encode(field.value).length;
    if (bytes < 1 || bytes > 160 || !/[^ ]/.test(field.value) || /[\x00-\x1f\x7f]/.test(field.value)) {
      status.textContent = "Enter a note between 1 and 160 printable UTF-8 bytes.";
      return;
    }
    action(field.value);
  });
  return { form, field };
}

function applyWorkspace(next, discardId = null) {
  const drafts = new Map();
  if (next.token === token) {
    for (const [id, { field, revision, body }] of editors) {
      if (id !== discardId && field.value !== body) drafts.set(id, { draft: field.value, revision });
    }
  }
  token = next.token;
  reloadOnly = false;
  items.replaceChildren();
  editors.clear();
  if (next.notes.length === 0) items.append(element("p", "No notes."));
  for (const { id, revision, body } of next.notes) {
    const article = element("article");
    article.dataset.noteId = id;
    const draft = drafts.get(id);
    const initial = draft?.revision === revision ? draft.draft : body;
    if (draft?.revision === revision) drafts.delete(id);
    const editor = noteForm("Note", "Save note", initial, nextBody =>
      mutate(endpoints.update, { id, revision, body: nextBody }, id, "Note saved."));
    const remove = element("button", "Delete note");
    remove.type = "button";
    remove.className = "notes-remove";
    remove.addEventListener("click", () =>
      mutate(endpoints.remove, { id, revision }, id, "Note deleted."));
    article.append(editor.form, remove);
    items.append(article);
    editors.set(id, { article, field: editor.field, body, revision });
  }
  return drafts.size > 0;
}

function mutate(path, fields, id, success) {
  if (!canWrite()) return;
  const expected = token;
  const discard = () => {
    if (id === null) create.field.value = "";
    else {
      const editor = editors.get(id);
      editor.field.value = editor.body;
    }
  };
  void perform(async () => {
    const next = await change(path, fields, expected);
    discard();
    return applyWorkspace(next, id);
  }, success, discard);
}

function reloadWorkspace() {
  void perform(async () => applyWorkspace(await readWorkspace(token)), "Notes loaded.");
}

async function recheckWorkspace() {
  if (token === null || busy || verifying || document.hidden) return;
  verifying = true;
  syncControls();
  try {
    await verifyToken(token);
  } catch (error) {
    failed(error);
  } finally {
    verifying = false;
    syncControls();
  }
}

const create = noteForm("New note", "Add note", "", body =>
  mutate(endpoints.create, { body }, null, "Note added."));

reload.addEventListener("click", reloadWorkspace);
document.addEventListener("visibilitychange", () => {
  if (document.hidden) syncControls();
  else void recheckWorkspace();
});
window.addEventListener("focus", recheckWorkspace);
window.addEventListener("pageshow", event => { if (event.persisted) void recheckWorkspace(); });
shell.append(controls, create.form, list);
reloadWorkspace();
