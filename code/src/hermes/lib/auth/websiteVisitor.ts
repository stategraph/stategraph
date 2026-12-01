// stategraph.com adds its PostHog id (`ph_did`) to its links to the console. AuthProvider reads it
// on the page the user lands on after signing in, so a link straight to /login must carry it into
// the return path. A sign-in that loses the URL, such as the Auth0 email verification or a failed
// sign-in, reads it from local storage instead.

const VISITOR_ID = /^[0-9A-Za-z-]{8,64}$/;

/** `value` when it has the shape of a PostHog distinct id, else null. */
export function websiteVisitorId(value: string | null): string | null {
  return value && VISITOR_ID.test(value) ? value : null;
}

/**
 * The return path `next` with the login page's `ph_did`. `next` is a same-origin path; an id it
 * already carries wins.
 */
export function withWebsiteVisitor(next: string, params: URLSearchParams): string {
  const distinctId = params.get("ph_did");
  if (!distinctId) return next;
  const base = "https://stategraph.invalid";
  const url = new URL(next, base);
  if (url.searchParams.has("ph_did")) return next;
  url.searchParams.set("ph_did", distinctId);
  return url.pathname + url.search + url.hash;
}

const KEY = "stategraph-website-visitor";
const MAX_AGE_MS = 7 * 24 * 60 * 60 * 1000;

type VisitorStore = Pick<Storage, "getItem" | "setItem" | "removeItem">;

function localStore(): VisitorStore | null {
  if (typeof window === "undefined") return null;
  try {
    return window.localStorage;
  } catch {
    return null;
  }
}

/** Keep the query's `ph_did`, replacing any kept before, for a sign-in in any tab of this browser. */
export function stashWebsiteVisitor(
  params: URLSearchParams,
  now: number,
  store = localStore()
): void {
  const id = websiteVisitorId(params.get("ph_did"));
  if (!id || !store) return;
  try {
    store.setItem(KEY, JSON.stringify({ id, at: now }));
  } catch {
    // Unavailable or full: the id travels in the URL only.
  }
}

/** The kept id if it is less than seven days old. The kept id is removed either way. */
export function takeWebsiteVisitor(now: number, store = localStore()): string | null {
  if (!store) return null;
  try {
    const raw = store.getItem(KEY);
    if (raw === null) return null;
    store.removeItem(KEY);
    const kept: unknown = JSON.parse(raw);
    if (typeof kept !== "object" || kept === null) return null;
    const { id, at } = kept as { id?: unknown; at?: unknown };
    if (typeof id !== "string" || typeof at !== "number") return null;
    if (now - at < 0 || now - at > MAX_AGE_MS) return null;
    return websiteVisitorId(id);
  } catch {
    return null;
  }
}
