# Staying signed in

The app saves your credentials in the Apple Keychain. How long a session can remain
signed in also depends on the Audiobookshelf server: if its refresh token expires
or the session is revoked, you will need to sign in again.

## Server refresh-token lifetime

The server's `REFRESH_TOKEN_EXPIRY` environment variable sets the refresh-token
lifetime in **seconds**. The upstream defaults are 7 days in versions 2.26.0
through 2.30.0 and 30 days in versions 2.31.0 through 2.37.0. Your server may
use a different setting, and defaults in other versions may differ.

For example, a server administrator can set a five-year lifetime (1,825 days):

```yaml
services:
  audiobookshelf:
    environment:
      - REFRESH_TOKEN_EXPIRY=157680000
```

Add the variable to your existing server configuration; keep your other settings
and data volumes. With Docker Compose, apply the changed environment by running
`docker compose up -d audiobookshelf` from the Compose project, using your
service name if it differs. Other deployment methods must also restart or
recreate the server with the updated environment.

The new lifetime applies when the server issues a new refresh token. Changing
the setting does not extend an existing token immediately: the app must
successfully refresh it before it expires, or you must sign in again. A longer
lifetime helps with long periods between refreshes but does not guarantee
permanent sign-in; account changes, revocation, lost credentials, or other
server policies can still require authentication. Do not rely on the app
refreshing in the background while it is unused or offline.

When the app refreshes its tokens, the server replaces the refresh token, so a refresh whose
answer is lost can leave the app holding a token the server no longer accepts after a short
grace period (ten minutes by default in server 2.39). On iOS, the app therefore asks the system
for background time while one refresh is in progress, until the server's answer has been handled
and saving it to the Keychain has been attempted. This is a best-effort hold for the refresh that
is already running, not a background scheduler. The system may refuse or end it after about 30
seconds, the app can still be ended by the system or by you, and a failed Keychain write is
retried later but is not guaranteed. macOS holds nothing. The app already refreshes when it opens
or makes a request with an expired access token (about an hour by default), so this does not
extend the refresh-token lifetime or guarantee that you stay signed in. The cause of any
particular unexpected sign-out is not established by this change.

Longer lifetimes also make a stolen refresh token usable for longer. Choose a
duration appropriate for your security needs and protect the device and server.
In server versions 2.26.0 through 2.35.0, a refresh token may still authenticate
API requests after its session is revoked, until the token expires. Upgrade to a
maintained server version before choosing a long lifetime; versions 2.36.0 and
2.37.0 reject refresh tokens as API bearer credentials.

Signing out ends the local session and attempts to delete its saved credentials
and revoke the matching server session. If the Keychain deletion fails, the app
retries on later credential reads or attempts to restore or switch to that
connection, not on a timer. The server request can fail, for example when
offline, or use a stale token. Check and revoke the session through the server's
account controls if needed; an already-issued access token may remain usable
until it expires.

For the upstream implementation, see the token settings in
[v2.30.0](https://github.com/advplyr/audiobookshelf/blob/v2.30.0/server/auth/TokenManager.js)
and [v2.31.0](https://github.com/advplyr/audiobookshelf/blob/v2.31.0/server/auth/TokenManager.js),
and refresh and logout handling in
[v2.37.0](https://github.com/advplyr/audiobookshelf/blob/v2.37.0/server/auth/TokenManager.js).
See also bearer-token validation in
[v2.35.0](https://github.com/advplyr/audiobookshelf/blob/v2.35.0/server/auth/TokenManager.js)
and [v2.36.0](https://github.com/advplyr/audiobookshelf/blob/v2.36.0/server/auth/TokenManager.js).
