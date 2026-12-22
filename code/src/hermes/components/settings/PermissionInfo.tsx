"use client";

import { Prism as SyntaxHighlighter } from "react-syntax-highlighter";
import { vs, vscDarkPlus } from "react-syntax-highlighter/dist/esm/styles/prism";
import { CopyButton } from "@/components/ui/copy-button";
import { useTheme } from "@/contexts";
import type { Capabilities } from "@/lib/api/capabilities";

/**
 * The signed-in session's raw capability record, for debugging.
 *
 * Rendered verbatim rather than through the {@link @/lib/api/capabilities} predicates on purpose:
 * when a screen or an endpoint refuses an action, what you need to see is exactly what the session
 * carries, not an interpretation of it. The shape matters as much as the keys — `{"admin": {}}` is
 * installation-wide, `{"admin": {"tenants": [...]}}` is scoped to those tenants, and an absent key
 * is no grant at all.
 *
 * For a browser sign-in these are exactly the user's current capabilities, so a change to them shows
 * here once the page reloads. An API token would get what it was minted with, bounded by what the
 * user holds today.
 */
export function PermissionInfo({ capabilities }: { capabilities: Capabilities | undefined }) {
  const json = JSON.stringify(capabilities ?? {}, null, 2);
  const { resolvedTheme } = useTheme();

  return (
    <div className="space-y-4">
      <div className="space-y-2">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div className="text-sm font-semibold text-[var(--sg-text)]">Session Capabilities</div>
          <CopyButton text={json} />
        </div>
        <div className="text-xs text-[var(--sg-text-muted)]">
          What this session is allowed to do, as the server resolved it.
        </div>
      </div>

      {capabilities === undefined ? (
        <div className="text-sm text-[var(--sg-text-muted)]">Loading...</div>
      ) : (
        <div className="bg-[var(--sg-bg-0)] border border-[var(--sg-border)] rounded overflow-x-auto">
          <SyntaxHighlighter
            language="json"
            style={resolvedTheme === "dark" ? vscDarkPlus : vs}
            wrapLongLines={false}
            customStyle={{
              margin: 0,
              padding: "0.75rem",
              border: "none",
              background: "transparent",
              backgroundColor: "transparent",
              fontSize: "0.75rem",
              lineHeight: "1.5",
            }}
            codeTagProps={{ style: { fontFamily: "var(--font-mono, ui-monospace, monospace)" } }}
          >
            {json}
          </SyntaxHighlighter>
        </div>
      )}
    </div>
  );
}
