# Coverflex

Sure connects to Coverflex's employee web API to sync meal-wallet balances and
movements. Coverflex does not publish this API for Sure, so the connection can
break if the service changes it.

Wallets use the name supplied by Coverflex, or the connection name unchanged
when the pocket has no name. The default English account name is therefore
`Coverflex Meal Wallet`, without a repeated suffix. Sync does not rename an
existing Sure account; its name can be edited in account settings.

The first sign-in may require an SMS verification code. Sure uses the password
and code only for that sign-in; it stores only the encrypted session tokens.
When an SMS code is requested while adding a connection, the password remains
in the browser's form for the retry; it is not included in the server response.
When the refresh token expires, reconnect from **Settings → Providers**.
The trusted-device registration uses `/sessions/trust-user-agent`. Reconnecting
with the same email reuses that device token; changing the email does not send
the previous user's device token. While a login SMS code is pending, repeated
submissions without that code do not request another SMS. Ordinary authenticated
GETs can renew the session and retry once; SCA challenges do not trigger login
renewal. Rotated session tokens are persisted before the retry.

The integration currently reads meal pockets (pocket `type` `meals`, as
confirmed against the live API) and requests all movements exposed by the
recent-movements endpoint on its first sync (`pagination=no`). Older records
need the separate authorization described below. Later syncs request movements
starting seven days before the last successful sync, using Coverflex's
`filters[movement_from]` date filter. An explicit sync start date takes
precedence. Stored movements are merged by ID; changes to older movements
outside the overlap are not refreshed unless an earlier sync start date is
requested. Coverflex reports amounts in euro cents and marks purchases with
`is_debit`; purchases are imported as expenses and incoming transfers (top-ups)
and refunds as inflows. Movements with status `confirmed` are imported; a
movement later reported as `cancelled` has its imported entry removed. These
values were confirmed against a live account.

## Older history

Coverflex separates recent movements from older records at
`/movements/history`. That endpoint requires Strong Customer Authentication
(SCA), independent of the login SMS challenge. In **Settings → Providers**,
open the Coverflex connection and select **Load older history**, then enter the
additional SMS code in the history verification field. Do not reuse the login
code. Pending verification expires after ten minutes.

Sure stores the pending challenge and history authorization token inside the
encrypted session blob, never the SMS code. After verification, the next sync
backfills historical movements without the incremental date cutoff and merges
them with saved movements by ID. Later history requests use the normal sync
window. If history authorization expires, recent movements continue syncing
and the settings panel asks for verification again.

To inspect the API response shape without saving a connection or trusting the
device, run:

```sh
bin/rails runner script/coverflex_api_check.rb
```

Run it from an interactive terminal. In Docker, allocate a TTY so the prompts
appear and the password is hidden, for example
`docker compose exec -it web bin/rails runner script/coverflex_api_check.rb`.
Without a running Sure stack, Podman (or Docker) can run it from a checkout
using the dev container image; no database is needed:

```sh
podman build -t sure-dev -f .devcontainer/Dockerfile .devcontainer
podman run --rm -it -v "$PWD:/workspace" -v sure-bundle:/bundle \
  -e BUNDLE_PATH=/bundle -e SECRET_KEY_BASE=probe -w /workspace sure-dev \
  bash -c "bundle install --quiet && bin/rails runner script/coverflex_api_check.rb"
```

Each step is logged with a `[coverflex]` prefix, and failures end with the
error class and message.

The script prompts for credentials and, when needed, the SMS code. It does not
print or save credentials or tokens. Its output includes pocket types,
balances, movement counts, date range, status, type and `is_debit` counts, the
response keys and a few non-identifying amount samples. The
movement endpoint is unofficial; pagination behavior should be checked against
a long-lived account before treating a capped result as complete.
