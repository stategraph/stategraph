/** Run with: npx tsx components/layout/rights-changed-banner.test.tsx */

import assert from 'node:assert/strict';
import { renderToStaticMarkup } from 'react-dom/server';
import { BANNER_TONES } from '@/components/ui/dismissible-banner';
import { RightsChangedBanner } from './rights-changed-banner';

const html = renderToStaticMarkup(<RightsChangedBanner />);

// It says what happened, why the page misleads, and what to do, in either direction of the change.
assert.match(html, /Your access has changed/);
assert.match(
  html,
  /Pages and buttons still follow your previous rights\. Reload the page to see what you\s+can do now\./,
);
// One way out, the reload: no dismiss button, since the page stays misleading until then.
const buttons = html.match(/<button\b[^>]*>.*?<\/button>/g) ?? [];
assert.equal(buttons.length, 1);
assert.match(buttons[0], /Reload page<\/button>$/);
// A polite live region: it waits for the screen reader's turn.
assert.match(html, /^<div role="status"/);
// The console's warning look: its tone and the same icon as every other warning banner.
assert.match(html, /var\(--sg-warning\)/);
assert.doesNotMatch(html, /--sg-accent/);
const WarningIcon = BANNER_TONES.warning.Icon;
const warningIconClass = renderToStaticMarkup(<WarningIcon />).match(/lucide-[a-z-]+/)?.[0];
assert.ok(warningIconClass, 'the warning icon renders a lucide class');
assert.ok(html.includes(warningIconClass), `the banner draws ${warningIconClass}`);
// The icon pulses (sg-attention-ring), and the strip slides in.
assert.match(html, /sg-attention-ring/);
assert.match(html, /sg-slide-down/);
