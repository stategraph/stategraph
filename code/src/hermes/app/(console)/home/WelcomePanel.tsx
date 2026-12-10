"use client";

import { ArrowRight, BookOpen, LifeBuoy } from "lucide-react";
import { useSetupProgress } from "@/contexts";
import { DeepLink } from "@/components/navigation";
import { SlackIcon } from "@/components/ui/brand-icons";
import { trackSlackLinkClicked } from "@/lib/analytics";
import {
  HELP_DOCS_HREF,
  HELP_SLACK_HREF,
  HELP_SUPPORT_HREF,
  ORCHESTRATION_SETUP_HREF,
  SETUP_COPY,
  orchestrationStatus,
  stateStatus,
  type HomeLayout,
} from "@/lib/getting-started/setup-progress";

const COPY = SETUP_COPY.help;

const TITLE = "Welcome to Stategraph";

const ROW =
  "flex items-center gap-2 rounded-md border border-[var(--sg-border)] bg-[var(--sg-bg-1)] px-4 py-3 text-sm font-medium text-[var(--sg-accent)] transition-colors hover:bg-[var(--sg-bg-2)]";

const CHIP =
  "inline-flex items-center gap-2 rounded-md border border-[var(--sg-border)] bg-[var(--sg-bg-1)] px-3 py-2 text-sm font-medium text-[var(--sg-accent)] transition-colors hover:bg-[var(--sg-bg-2)]";

/** The welcome card at the top of Home. `setup` leads into the setup until either product is
 *  done, then shows as `compact`. */
export function WelcomePanel({ variant }: { variant: HomeLayout["welcome"] }) {
  const progress = useSetupProgress();
  if (variant === "compact") return <CompactWelcome />;
  if (progress.isLoading) return null;

  // A tenant that only wants one product is not nagged about the other. Get started in the
  // sidebar and the Done steps still lead to the second one.
  const orchestration = orchestrationStatus(progress);
  if (orchestration === "done" || stateStatus(progress) === "done") return <CompactWelcome />;

  const lead =
    orchestration === "started"
      ? "The Stategraph app is installed. Finish the setup: pick a repository and open your first pull request."
      : "New to Stategraph? Set up Orchestration first: install the app, pick a repository, open a pull request. Or set up Infrastructure as a Database from the same page.";
  const action = orchestration === "started" ? "Continue setup" : "Get started";

  return (
    <section className="flex items-center gap-6 rounded-[var(--sg-card-radius)] border border-[var(--sg-accent)]/20 bg-[var(--sg-accent-bg)] p-6 sm:p-8">
      <div className="min-w-0 flex-1 space-y-4">
        <div className="space-y-2">
          <h2 className="text-2xl font-semibold text-[var(--sg-text)] sm:text-3xl">{TITLE}</h2>
          <p className="max-w-prose text-base text-[var(--sg-text-muted)]">{lead}</p>
        </div>
        <div className="grid gap-2">
          <DeepLink href={ORCHESTRATION_SETUP_HREF} className={ROW}>
            <ArrowRight className="h-4 w-4" />
            {action}
          </DeepLink>
          <a href={HELP_DOCS_HREF} target="_blank" rel="noopener noreferrer" className={ROW}>
            <BookOpen className="h-4 w-4" />
            {COPY.docs}
          </a>
          <a
            href={HELP_SLACK_HREF}
            target="_blank"
            rel="noopener noreferrer"
            className={ROW}
            onClick={() => trackSlackLinkClicked("home_welcome_setup")}
          >
            <SlackIcon className="h-4 w-4" />
            {COPY.slack}
          </a>
        </div>
      </div>
      {/* eslint-disable-next-line @next/next/no-img-element */}
      <img
        src="/logos/stategraph_logo_symbol_blue.svg"
        alt=""
        aria-hidden="true"
        className="hidden h-40 w-40 shrink-0 opacity-70 lg:block"
      />
    </section>
  );
}

function CompactWelcome() {
  return (
    <section className="flex flex-col gap-4 rounded-[var(--sg-card-radius)] border border-[var(--sg-accent)]/20 bg-[var(--sg-accent-bg)] px-6 py-4 sm:flex-row sm:items-center sm:justify-between">
      <h2 className="text-lg font-semibold text-[var(--sg-text)]">{TITLE}</h2>
      <nav aria-label={COPY.label} className="flex flex-wrap gap-2">
        <a href={HELP_DOCS_HREF} target="_blank" rel="noopener noreferrer" className={CHIP}>
          <BookOpen className="h-4 w-4" />
          {COPY.docs}
        </a>
        <a
          href={HELP_SLACK_HREF}
          target="_blank"
          rel="noopener noreferrer"
          className={CHIP}
          onClick={() => trackSlackLinkClicked("home_welcome")}
        >
          <SlackIcon className="h-4 w-4" />
          {COPY.slack}
        </a>
        <DeepLink href={HELP_SUPPORT_HREF} className={CHIP}>
          <LifeBuoy className="h-4 w-4" />
          {COPY.support}
        </DeepLink>
      </nav>
    </section>
  );
}
