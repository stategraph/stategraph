// The rights-change contract: fetchAPICore compares the capabilities fingerprint of every response
// with the one of the whoami the console loaded, and calls the registered handler when they differ
// -- on a 403 too, the answer to an action the user just lost. A response without the header (an
// endpoint that needs no session) says nothing about the rights.
import assert from 'node:assert';
import {
  CAPS_FINGERPRINT_HEADER,
  checkAuthWithCapsFingerprint,
  setCapsChangedHandler,
  whoami,
} from './client';

type FetchImpl = typeof fetch;

function answer(status: number, fingerprint: string | null): void {
  const headers: Record<string, string> = { 'Content-Type': 'application/json' };
  if (fingerprint !== null) headers[CAPS_FINGERPRINT_HEADER] = fingerprint;
  (globalThis as { fetch: FetchImpl }).fetch = async () =>
    new Response(JSON.stringify({ id: 'user' }), { status, headers });
}

async function request(): Promise<void> {
  try {
    await whoami();
  } catch {
    // a 403 throws the API error; only the handler matters here
  }
}

async function run() {
  // checkAuthWithCapsFingerprint gives the fingerprint the whoami response carried.
  answer(200, 'loaded');
  const signedIn = await checkAuthWithCapsFingerprint();
  assert.equal(signedIn?.capsFingerprint, 'loaded');
  answer(200, null);
  assert.equal((await checkAuthWithCapsFingerprint())?.capsFingerprint, null);

  let fired = 0;
  setCapsChangedHandler({ loaded: 'loaded', onChange: () => (fired += 1) });

  // The same fingerprint: the rights did not change.
  answer(200, 'loaded');
  await request();
  assert.equal(fired, 0, 'the loaded fingerprint must not fire the handler');

  // No header: nothing is known about the rights.
  answer(200, null);
  await request();
  assert.equal(fired, 0, 'a response without the header must not fire the handler');

  // Another fingerprint fires the handler, once per response that carries it.
  answer(200, 'changed');
  await request();
  assert.equal(fired, 1, 'another fingerprint should fire the handler');

  // A 403 carries the fingerprint of the rights that refused the request.
  fired = 0;
  answer(403, 'changed');
  await request();
  assert.equal(fired, 1, 'another fingerprint on a 403 should fire the handler');

  // A cleared handler is not called.
  fired = 0;
  setCapsChangedHandler(null);
  answer(200, 'changed');
  await request();
  assert.equal(fired, 0, 'a cleared handler must not be invoked');

  console.log(
    'ok - caps-fingerprint: only a fingerprint other than the loaded one fires the handler, 403 included',
  );
}

run()
  .then(() => process.exit(0))
  .catch((e) => {
    console.error(e);
    process.exit(1);
  });
