"use client";

import { useEffect, useState } from "react";

/**
 * `value`, once it has held still for `delayMs`: a search box drives its query
 * with this, so the list is fetched when the typing pauses rather than on every
 * keystroke. The first render returns `value` itself, so a search read from the
 * URL on load is used at once.
 */
export function useDebouncedValue<T>(value: T, delayMs: number): T {
  const [debounced, setDebounced] = useState(value);
  useEffect(() => {
    const timer = setTimeout(() => setDebounced(value), delayMs);
    return () => clearTimeout(timer);
  }, [value, delayMs]);
  return debounced;
}
