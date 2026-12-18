/** Run with: npx tsx components/settings/AdminRightsNotice.test.ts */

import assert from 'node:assert/strict';
import { getAdminRightsNoticeCopy, type AdminRightsChange } from './AdminRightsNotice';

// Only a grant has a notice, in either form: it is about the key the user creates next. Taking rights
// away has none, since a user's API keys lose what the user loses.
const changes: AdminRightsChange[] = ['granted', 'invited'];
// Every change reads differently, and each is a complete sentence.
assert.equal(new Set(changes.map((change) => getAdminRightsNoticeCopy(change))).size, changes.length);
for (const change of changes) assert.match(getAdminRightsNoticeCopy(change), /\.$/, change);

// Wording.
const grantCopy = getAdminRightsNoticeCopy('granted');
assert.match(grantCopy, /affected user must create a new API key\./);
assert.match(grantCopy, /new rights to take effect in the CLI/);

const invitationGrantCopy = getAdminRightsNoticeCopy('invited');
assert.match(invitationGrantCopy, /Once the invitation is accepted/);
assert.match(invitationGrantCopy, /the invitee must create a new API key for/);
assert.match(invitationGrantCopy, /tenant-admin rights to take effect in the CLI/);
// The invitee's browser session gets the new rights at its next request: no sign-out is needed.
assert.doesNotMatch(invitationGrantCopy, /sign out/);
