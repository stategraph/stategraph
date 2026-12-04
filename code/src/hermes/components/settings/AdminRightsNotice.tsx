'use client';

import { DismissibleBanner } from '@/components/ui/dismissible-banner';

/**
 * The access-rights grant that just succeeded. 'invited' is a tenant-admin invitation, whose grant
 * lands only once it is accepted. Taking rights away needs no notice: a user's API keys lose what
 * the user loses.
 */
export type AdminRightsChange = 'granted' | 'invited';

/** What to tell the viewer about the API keys a grant does not reach. */
export function getAdminRightsNoticeCopy(change: AdminRightsChange): string {
  switch (change) {
    case 'granted':
      return 'For the new rights to take effect in the CLI, the affected user must create a new API key.';
    case 'invited':
      // Accepting an invitation leaves the invitee's current session with its old rights, and a
      // key is minted with the rights of the session that creates it.
      return 'Once the invitation is accepted, the invitee must sign out and back in, then create a new API key for the tenant-admin rights to take effect in the CLI.';
  }
}

/** Information rather than a warning: a grant puts nothing at risk. */
export function AdminRightsNotice({
  change,
  onDismiss,
}: {
  change: AdminRightsChange;
  onDismiss: () => void;
}) {
  return (
    <DismissibleBanner tone="info" onDismiss={onDismiss} dismissLabel="Dismiss admin rights notice">
      {getAdminRightsNoticeCopy(change)}
    </DismissibleBanner>
  );
}
