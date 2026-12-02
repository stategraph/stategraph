/**
 * The login page, returning to `path` (pathname and query) after sign-in. The query carries the
 * website's `ph_did`, `signup` and `start` parameters through the sign-in.
 */
export function loginHref(path: string): string {
  return path && path !== "/login" ? `/login?next=${encodeURIComponent(path)}` : "/login";
}
