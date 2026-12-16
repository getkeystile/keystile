# Screenshots

`log-light.png` and `log-dark.png` show a vault's Log tab in the Web UI, for
the README and the website's home page: 1180 by 642 at 2x, in English, without
the scrollbar. Take them again when the Web UI changes how that page looks.

1. Start a server on an empty data directory, with throwaway passwords:

   ```sh
   nix build --out-link /tmp/ks
   printf 'demo-master-password\n' > mp; printf 'demo-owner-password\n' > op
   /tmp/ks/bin/keystile init --data-dir data --email owner@example.com \
     --master-password-file mp --owner-password-file op --no-input
   /tmp/ks/bin/keystile server --data-dir data --master-password-file mp \
     --listen 127.0.0.1:14331 --no-proxy
   ```

2. With the Web API, create the vault `main`, the credentials
   `OPENAI_API_KEY`, `STRIPE_KEY` and `GITHUB_TOKEN` (any value), the
   services `openai`, `stripe` and `github` for `api.openai.com`,
   `api.stripe.com` and `api.github.com`, and the agents `bot` and
   `ci-runner` with access to `main`.
3. Write the five rows of the log into the database, with the ID of `main`
   (`SELECT id FROM vaults`):

   ```sql
   INSERT INTO request_logs (time, vault_id, agent_name, session_id, session_label, method, scheme, host, port, path, service_name, decision, credential_keys, status, upstream_status, error, duration_ms, request_bytes, response_bytes) VALUES
   ('2026-12-15T04:32:44.000000Z', :v, 'ci-runner', NULL, 'nightly', 'CONNECT', 'https', 'example.com', 443, '', NULL, 'denied', '[]', 403, NULL, 'no service of vault main matches example.com', 1, 0, 0),
   ('2026-12-15T04:33:05.000000Z', :v, 'bot', NULL, 'fix-login', 'POST', 'https', 'api.github.com', 443, '/repos/acme/app/issues/7', 'github', 'injected', '["GITHUB_TOKEN"]', 201, 201, NULL, 312, 840, 2210),
   ('2026-12-15T04:33:12.000000Z', :v, 'bot', NULL, 'fix-login', 'CONNECT', 'https', 'gist.github.com', 443, '', NULL, 'denied', '[]', 403, NULL, 'no service of vault main matches gist.github.com', 1, 0, 0),
   ('2026-12-15T04:34:01.000000Z', :v, 'ci-runner', NULL, 'nightly', 'GET', 'https', 'api.stripe.com', 443, '/v1/balance', 'stripe', 'injected', '["STRIPE_KEY"]', 200, 200, NULL, 204, 0, 512),
   ('2026-12-15T04:34:07.000000Z', :v, 'bot', NULL, 'fix-login', 'POST', 'https', 'api.openai.com', 443, '/v1/responses', 'openai', 'injected', '["OPENAI_API_KEY"]', 200, 200, NULL, 1830, 1204, 4096);
   ```

4. Log in with Playwright, with a viewport of 1180 by 642,
   `deviceScaleFactor: 2` and the locale `en-US`. Open
   `/theme/light?next=/vaults/main/log`, add the style
   `html { scrollbar-width: none }` (with the scrollbar, a row wraps), and take
   `log-light.png`; then the same with `/theme/dark` for `log-dark.png`.
5. Stop the server, and delete the data directory and the password files.
