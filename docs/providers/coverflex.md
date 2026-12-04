# Coverflex

Sure connects to Coverflex's employee web API to sync meal-wallet balances and
movements. Coverflex does not publish this API for Sure, so the connection can
break if the service changes it.

The first sign-in may require an SMS verification code. Sure uses the password
and code only for that sign-in; it stores only the encrypted session tokens.
When the refresh token expires, reconnect from **Settings → Providers**.

The integration currently reads meal pockets (pocket `type` `meals`, as
confirmed against the live API) and requests each pocket's full movement
history (`pagination=no`). Coverflex reports amounts in euro cents and marks purchases with
`is_debit`; purchases are imported as expenses and incoming transfers (top-ups)
and refunds as inflows. Movements with status `confirmed` are imported; a
movement later reported as `cancelled` has its imported entry removed. These
values were confirmed against a live account.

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
