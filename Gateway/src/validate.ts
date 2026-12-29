import { isKey, sha256Hex, utf8 } from "./encoding";
import { MAX_LEASE_SECONDS, TAG } from "./presence";

export type Environment = "sandbox" | "production";
/** The one APNs push type the gateway sends. */
export type PushType = "alert";

export type Parsed<T> = { ok: true; value: T } | { ok: false; status: 400 | 413; message: string };

export interface Registration {
  apnsToken: string;
  environment: Environment;
}

export interface PushRequest {
  /** The payload as it goes to Apple: `JSON.stringify` of what the caller sent, or of what `parseRootRequest` wrote. */
  payload: string;
  pushType: PushType;
  priority: 5 | 10;
  collapseId?: string;
  expiration?: number;
  /**
   * The desks whose presence holds this push (`hold_if_desk`), only when the field is well
   * formed. A field that is not is left out here and the push is sent, never refused: the
   * field may only ever hold a push back, so a fault in it must not stop one.
   */
  holdIfDesk?: string[];
}

/** The most desk tags one push may name. A server is shown by a handful of desks at most. */
export const MAX_HOLD_TAGS = 8;

/** Apple's limit for an alert payload. */
export const MAX_PAYLOAD_BYTES = 4096;
const MAX_COLLAPSE_ID_BYTES = 64;

/**
 * How long Apple may keep a push for a phone that is off: the helper asks for an hour
 * (Relay/src/gateway.rs, `KEEP_SECONDS`) by its own clock. `expiration` is accepted from
 * a minute before the gateway's clock to a minute past that hour, which is the room two
 * clocks that differ by up to a minute need.
 */
export const MAX_KEEP_SECONDS = 3600;
export const CLOCK_DIFFERENCE_SECONDS = 60;

/** A computer's request to run a command as root (`parseRootRequest`). */
const ROOT_REQUEST = "ROOT_REQUEST";
/** How long that computer waits for the phone. Apple keeps the push no longer. */
export const ROOT_KEEP_SECONDS = 90;

function invalid(message: string): { ok: false; status: 400; message: string } {
  return { ok: false, status: 400, message };
}

function isTooLarge(payload: string): boolean {
  return utf8(payload).byteLength > MAX_PAYLOAD_BYTES;
}

function tooLarge(): { ok: false; status: 413; message: string } {
  return { ok: false, status: 413, message: `payload is larger than ${MAX_PAYLOAD_BYTES} bytes.` };
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function parseRegistration(body: unknown): Parsed<Registration> {
  if (!isObject(body)) return invalid("The body must be a JSON object.");
  const { apns_token: token, environment } = body;
  if (typeof token !== "string" || !/^[0-9a-fA-F]{64,200}$/.test(token)) {
    return invalid("apns_token must be 64 to 200 hex characters.");
  }
  if (environment !== "sandbox" && environment !== "production") {
    return invalid('environment must be "sandbox" or "production".');
  }
  return { ok: true, value: { apnsToken: token.toLowerCase(), environment } };
}

const MAX_LABEL_CHARACTERS = 64;

/**
 * Checks the body that mints a secret. The label is the name the phone shows for the
 * computer, so it may hold any printable text, but nothing a list or a log line would trip
 * over: no control characters, no line or paragraph separators, no lone surrogates.
 */
export function parseLabel(body: unknown): Parsed<string> {
  if (!isObject(body)) return invalid("The body must be a JSON object.");
  const { label } = body;
  // The `u` flag makes the pattern count characters (code points), not UTF-16 units.
  if (typeof label !== "string" || !/^[^\p{Cc}\p{Zl}\p{Zp}\p{Cs}]{1,64}$/u.test(label) || label.trim() === "") {
    return invalid(`label must be 1 to ${MAX_LABEL_CHARACTERS} printable characters.`);
  }
  return { ok: true, value: label };
}

export interface ChosenSecret {
  label: string;
  pushSecret: string;
  /** Whether the secret's computer is one of the phone's own. Absent keeps what is stored. */
  presence?: boolean;
}

/** A secret id a phone chooses: 16 url-safe characters, the length of the ids the gateway makes. */
export function isSecretId(text: string): boolean {
  return /^[A-Za-z0-9_-]{16}$/.test(text);
}

/**
 * Checks the body that stores a secret the phone chose: the label as for a minted secret,
 * `push_secret`, 32 bytes as base64url, and the optional `presence`, true or false.
 */
export function parseChosenSecret(body: unknown): Parsed<ChosenSecret> {
  const label = parseLabel(body);
  if (!label.ok) return label;
  const { push_secret: pushSecret, presence } = body as Record<string, unknown>;
  if (typeof pushSecret !== "string" || !isKey(pushSecret)) {
    return invalid("push_secret must be 32 bytes as base64url, 43 characters.");
  }
  if (presence !== undefined && typeof presence !== "boolean") return invalid("presence must be true or false.");
  const value: ChosenSecret = { label: label.value, pushSecret };
  if (presence !== undefined) value.presence = presence;
  return { ok: true, value };
}

export interface PresenceLease {
  /** The desk's tag. */
  desk: string;
  /** Seconds the lease runs; 0 removes it. */
  ttl: number;
}

/** Checks `PUT /v1/presence`: `{"desk": tag, "ttl": 0 to MAX_LEASE_SECONDS}`. */
export function parsePresence(body: unknown): Parsed<PresenceLease> {
  if (!isObject(body)) return invalid("The body must be a JSON object.");
  const { desk, ttl } = body;
  if (typeof desk !== "string" || !TAG.test(desk)) return invalid("desk must be 22 url-safe characters.");
  if (typeof ttl !== "number" || !Number.isInteger(ttl) || ttl < 0 || ttl > MAX_LEASE_SECONDS) {
    return invalid(`ttl must be a whole number of seconds from 0 to ${MAX_LEASE_SECONDS}.`);
  }
  return { ok: true, value: { desk, ttl } };
}

/** The tags of `hold_if_desk` when the field is well formed: 1 to MAX_HOLD_TAGS tags. Otherwise none. */
function holdTags(field: unknown): string[] | undefined {
  if (!Array.isArray(field) || field.length === 0 || field.length > MAX_HOLD_TAGS) return undefined;
  for (const tag of field) if (typeof tag !== "string" || !TAG.test(tag)) return undefined;
  return field as string[];
}

/**
 * What a payload field may hold: a string of at most this many characters, one of these
 * words, or a string of this form.
 */
type Rule = number | readonly string[] | RegExp;

/*
 * The payload the helper sends (Relay/src/push.rs, `PushMessage::payload`), field by field.
 * A payload may hold these and nothing else, and every one of them is a string. The title
 * and body lengths are the ones the helper cuts its text to; the other fields are names and
 * ids. `record` and `fp` name the wait a blocked agent's push is about (the status record's
 * id and the wait's fingerprint), for the app's Enter and Interrupt, or the report of a
 * finished one, for its Reply; only a push of the category `AGENT_BLOCKED_ACT` or
 * `AGENT_DONE_ACT` carries them. `at` is the time of that report as Rex wrote it
 * (RFC 3339), which tells the same words asked again from the first time; the app compares the
 * text and reads no time from it, so only its form is checked here. A helper may leave it out.
 * `ask` is the id a helper made up for one open request, and says nothing about it: the app asks
 * that helper for the request by it. A push of a category in `ASKING` has it, and no other has.
 * `opens` says that a tap opens the pane and not the request: only the buttons can answer it.
 */
const PAYLOAD_FIELDS: Record<string, Rule> = {
  server: 512,
  session_id: 256,
  window_id: 256,
  block_id: 256,
  // The `u` flag makes the pattern count characters (code points), not UTF-16 units.
  record: /^[^\p{Cc}]{1,128}$/u,
  fp: /^[0-9a-f]{16}$/,
  // At most 35 characters: nanoseconds and an offset (Rex on Windows writes an offset, not `Z`).
  at: /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})$/,
  ask: /^[0-9a-f]{16}$/,
  opens: ["pane"],
};
/**
 * The categories of an open request: an agent's that the notification shows whole, so it can be
 * allowed or denied there, one to be answered in the app, and the question of an action in Rex.
 */
const ASKING = ["AGENT_CHOICE", "AGENT_PICK", "QUESTION"];
const APS_FIELDS: Record<string, Rule> = {
  sound: ["default"],
  "thread-id": 256,
  category: ["AGENT_BLOCKED", "AGENT_BLOCKED_ACT", "AGENT_DONE", "AGENT_DONE_ACT", "NOTICE", ...ASKING],
  "interruption-level": ["passive", "active", "time-sensitive"],
};
const ALERT_FIELDS: Record<string, Rule> = { title: 120, subtitle: 256, body: 1000 };

/** Characters (code points), which is how the helper counts when it cuts a text. */
function characters(text: string): number {
  let count = 0;
  for (const _ of text) count++;
  return count;
}

/**
 * Checks the fields of one object of the payload against its rules. `nested` is the one key
 * that holds an object and is checked by the caller. Returns what is wrong, or null.
 */
function fieldsProblem(object: Record<string, unknown>, rules: Record<string, Rule>, name: string, nested?: string): string | null {
  for (const key of Object.keys(object)) {
    if (key === nested) continue;
    const rule = Object.hasOwn(rules, key) ? rules[key] : undefined;
    if (rule === undefined) return `${name} holds a field the gateway does not pass on.`;
    const value = object[key];
    if (typeof value !== "string") return `${name}.${key} must be a string.`;
    if (typeof rule === "number") {
      if (value.length > rule && characters(value) > rule) return `${name}.${key} must be at most ${rule} characters.`;
    } else if (rule instanceof RegExp) {
      if (!rule.test(value)) return `${name}.${key} is not in the form the gateway passes on.`;
    } else if (!rule.includes(value)) {
      return `${name}.${key} must be one of: ${rule.join(", ")}.`;
    }
  }
  return null;
}

/** Checks that a push names its open request when its category is about one, and only then. */
function askProblem(payload: Record<string, unknown>, aps: Record<string, unknown>): string | null {
  if (payload.opens !== undefined && aps.category !== "AGENT_CHOICE") return "payload.opens does not go with this payload.aps.category.";
  const asking = typeof aps.category === "string" && ASKING.includes(aps.category);
  if (asking === (payload.ask !== undefined)) return null;
  return asking ? "payload.ask is needed for this payload.aps.category." : "payload.ask does not go with this payload.aps.category.";
}

/** Checks that a payload is one the helper sends: an alert with a title and a body, and the fields above. */
function payloadProblem(payload: Record<string, unknown>): string | null {
  const { aps } = payload;
  if (!isObject(aps)) return "payload.aps must be a JSON object.";
  const { alert } = aps;
  if (!isObject(alert)) return "payload.aps.alert must be a JSON object.";
  if (typeof alert.title !== "string" || typeof alert.body !== "string") {
    return "payload.aps.alert needs a title and a body.";
  }
  return (
    fieldsProblem(payload, PAYLOAD_FIELDS, "payload", "aps") ??
    fieldsProblem(aps, APS_FIELDS, "payload.aps", "alert") ??
    fieldsProblem(alert, ALERT_FIELDS, "payload.aps.alert") ??
    askProblem(payload, aps)
  );
}

/**
 * The first part of the host in a Rex server's address, by which people know the computer:
 * "https://studio.example.ts.net" reads "studio", as in the helper's own notifications
 * (`computer_name` in Relay/src/push.rs). Null for anything else. It goes into a title, so
 * nothing but a host's own characters gets through, and a bare IP address is no name: its
 * first part, "100", would read like one.
 */
function computerName(server: string): string | null {
  const host = /^https?:\/\/([a-z0-9.-]+)(?:[:/]|$)/i.exec(server)?.[1] ?? "";
  const name = /^[a-z0-9-]{1,63}(?=\.|$)/i.exec(host)?.[0] ?? null;
  // A host whose last part is a number is an address, in whatever way it is written.
  return /(^|\.)(\d+|0x[0-9a-f]*)\.?$/i.test(host) ? null : name;
}

/** What Apple gets for a computer's request, or a refusal when that is larger than Apple takes. */
export function rootNotification(server: string, isPrivate: boolean): Parsed<string> {
  const name = isPrivate ? null : computerName(server);
  const notification = JSON.stringify({
    aps: {
      alert: { title: `${name ?? "A computer"} asks for root`, body: "Open Pteron to see the command." },
      "interruption-level": "time-sensitive",
      // One stack for each computer, as the helper has it for its other pushes.
      "thread-id": Array.from(server).slice(0, 256).join(""),
      category: ROOT_REQUEST,
      sound: "default",
    },
    server,
  });
  return isTooLarge(notification) ? tooLarge() : { ok: true, value: notification };
}

/**
 * Checks a push that says that a computer asks to run a command as root, and writes the
 * notification itself: the helper is not trusted with a word of it. It names the category and the
 * server and, with `private`, that the computer's name stays out of the text. When it ends is the
 * gateway's to say.
 * Every other field is refused, also one that other pushes may have beside their payload: this
 * push is never held at a desk, never at the low priority and never kept for longer. A newer
 * one takes the place of the last of the same server, which leads to nothing any more.
 */
async function parseRootRequest(
  body: Record<string, unknown>,
  payload: Record<string, unknown>,
  aps: Record<string, unknown>,
  now: number,
): Promise<Parsed<PushRequest>> {
  const known: [Record<string, unknown>, string[], string][] = [
    [body, ["payload", "push_type", "priority", "expiration", "private"], "The body"],
    [payload, ["aps", "server"], "payload"],
    [aps, ["category"], "payload.aps"],
  ];
  for (const [object, fields, name] of known) {
    if (!Object.keys(object).every((key) => fields.includes(key))) {
      return invalid(`${name} holds a field that does not go with this payload.aps.category.`);
    }
  }
  const { server } = payload;
  if (typeof server !== "string" || !/^[^\p{Cc}\p{Cs}]{1,512}$/u.test(server)) {
    return invalid("payload.server must be 1 to 512 characters, with no control characters and no lone surrogates.");
  }
  if (body.push_type !== undefined && body.push_type !== "alert") return invalid('push_type must be "alert".');
  if (body.priority !== undefined && body.priority !== 10) return invalid("priority must be 10 for this payload.aps.category.");
  if (body.private !== undefined && typeof body.private !== "boolean") return invalid("private must be true or false.");
  if (!Number.isSafeInteger(body.expiration)) return invalid("expiration must be a unix time in seconds.");
  const notification = rootNotification(server, body.private === true);
  if (!notification.ok) return notification;
  // Never the helper's time: its clock may be wrong, and the push is sent the moment a command waits.
  const expiration = now + ROOT_KEEP_SECONDS;
  // A hash, because an address can be longer than Apple's limit for the id.
  const collapseId = `root-${(await sha256Hex(server)).slice(0, 32)}`;
  return { ok: true, value: { payload: notification.value, pushType: "alert", priority: 10, collapseId, expiration } };
}

/**
 * Checks a push. Only the fields named here are read: there is no way to name a token, a
 * topic or a host, so a caller can reach nothing but its own device through our app. The
 * payload is passed on only when it is the notification the helper sends. `now` is the
 * gateway's clock, which `expiration` is measured against.
 */
export async function parsePush(body: unknown, now: number): Promise<Parsed<PushRequest>> {
  if (!isObject(body)) return invalid("The body must be a JSON object.");

  if (!isObject(body.payload)) return invalid("payload must be a JSON object.");
  const payload = JSON.stringify(body.payload);
  if (isTooLarge(payload)) return tooLarge();
  if (isObject(body.payload.aps) && body.payload.aps.category === ROOT_REQUEST) {
    return parseRootRequest(body, body.payload, body.payload.aps, now);
  }
  const problem = payloadProblem(body.payload);
  if (problem) return invalid(problem);

  // The payload is always an alert, so that is the one type. Other types (background, voip,
  // liveactivity, location…) carry other payloads or need other topics and entitlements.
  const pushType = body.push_type ?? "alert";
  if (pushType !== "alert") return invalid('push_type must be "alert".');

  const priority = body.priority ?? 10;
  if (priority !== 5 && priority !== 10) return invalid("priority must be 5 or 10.");

  const value: PushRequest = { payload, pushType, priority };

  if (body.collapse_id !== undefined) {
    const id = body.collapse_id;
    // It becomes a header value, so it is kept to visible ASCII, where bytes equal characters.
    if (typeof id !== "string" || !/^[\x21-\x7e]+$/.test(id) || id.length > MAX_COLLAPSE_ID_BYTES) {
      return invalid(`collapse_id must be 1 to ${MAX_COLLAPSE_ID_BYTES} visible ASCII characters.`);
    }
    value.collapseId = id;
  }

  if (body.expiration !== undefined) {
    const at = body.expiration;
    if (
      typeof at !== "number" ||
      !Number.isSafeInteger(at) ||
      at < now - CLOCK_DIFFERENCE_SECONDS ||
      at > now + MAX_KEEP_SECONDS + CLOCK_DIFFERENCE_SECONDS
    ) {
      return invalid(`expiration must be a unix time in seconds, from now to ${MAX_KEEP_SECONDS} seconds from now.`);
    }
    value.expiration = at;
  }

  const holdIfDesk = holdTags(body.hold_if_desk);
  if (holdIfDesk) value.holdIfDesk = holdIfDesk;

  return { ok: true, value };
}
