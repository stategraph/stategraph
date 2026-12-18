"use client";

import { RefreshCw } from "lucide-react";
import { Button } from "@/components/ui/button";
import { BANNER_TONES } from "@/components/ui/dismissible-banner";
import { cn } from "@/lib/utils";

/**
 * Asks for a reload after the user's rights changed: the console read them when the page loaded,
 * so its pages and controls follow the old rights until the reload. It cannot be dismissed, since
 * the page stays misleading until then. It must not be missed: it takes the warning tone at full
 * strength, slides in, and its icon pulses three times.
 */
export function RightsChangedBanner() {
  const { role, Icon, iconClassName } = BANNER_TONES.warning;

  return (
    <div
      role={role}
      className="sg-slide-down flex items-center justify-between gap-4 px-4 py-2.5 border-b-2 border-[var(--sg-warning)] bg-[var(--sg-warning)]/15"
    >
      <div className="flex items-center gap-3 text-sm">
        <span className="sg-attention-ring grid h-8 w-8 flex-shrink-0 place-items-center rounded-full bg-[var(--sg-warning)]/20">
          <Icon className={cn("h-[18px] w-[18px]", iconClassName)} aria-hidden="true" />
        </span>
        <span className="flex flex-col">
          <span className="font-semibold text-[var(--sg-text)]">Your access has changed</span>
          <span className="text-[var(--sg-text-muted)]">
            Pages and buttons still follow your previous rights. Reload the page to see what you
            can do now.
          </span>
        </span>
      </div>
      {/* Dark text: white on amber is too faint in both themes. */}
      <Button
        type="button"
        size="sm"
        className="border-0 bg-[var(--sg-warning)] font-semibold text-black hover:bg-[var(--sg-warning)]/90"
        onClick={() => window.location.reload()}
      >
        <RefreshCw aria-hidden="true" />
        Reload page
      </Button>
    </div>
  );
}
