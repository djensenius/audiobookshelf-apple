# Account session API source evidence

Verified against upstream 2.36.0 commit
[`96d4021a3cd45f67bf374b65abafbe5d73e926b5`](https://github.com/advplyr/audiobookshelf/tree/96d4021a3cd45f67bf374b65abafbe5d73e926b5).
This is source evidence, not a live-server invalidation test.

- [`GET /api/me/sessions` and `DELETE /api/me/sessions/:id`](https://github.com/advplyr/audiobookshelf/blob/96d4021a3cd45f67bf374b65abafbe5d73e926b5/server/routers/ApiRouter.js#L170-L175)
  are behind [bearer authentication](https://github.com/advplyr/audiobookshelf/blob/96d4021a3cd45f67bf374b65abafbe5d73e926b5/server/Server.js#L315-L320).
- The [list response and deletion handler](https://github.com/advplyr/audiobookshelf/blob/96d4021a3cd45f67bf374b65abafbe5d73e926b5/server/controllers/MeController.js#L31-L104)
  show pagination, milliseconds, nullable fields, guest behavior, ownership checks and status
  codes. `current` compares the supplied refresh token (or cookie, which takes precedence) with
  the current or previous token. A missing, stale or mismatched token can mark all rows false.
  [Device fields](https://github.com/advplyr/audiobookshelf/blob/96d4021a3cd45f67bf374b65abafbe5d73e926b5/server/utils/parsers/parseUserAgent.js#L3-L25)
  are optional and the object can be null.
- [`POST /logout?allDevices=1`](https://github.com/advplyr/audiobookshelf/blob/96d4021a3cd45f67bf374b65abafbe5d73e926b5/server/Auth.js#L474-L516)
  uses a refresh token, not bearer authentication. The [lookup and deletion](https://github.com/advplyr/audiobookshelf/blob/96d4021a3cd45f67bf374b65abafbe5d73e926b5/server/auth/TokenManager.js#L508-L525)
  include the caller's row if the token matches, but a missing or unmatched token is a no-op
  with the same success response. Do not infer revocation from HTTP success.
- [Bearer validation](https://github.com/advplyr/audiobookshelf/blob/96d4021a3cd45f67bf374b65abafbe5d73e926b5/server/auth/TokenManager.js#L273-L342)
  does not check the session row. Revoking the current session or all sessions prevents its
  refresh after deletion, but existing access tokens can remain valid until expiry (legacy
  tokens may not expire); API keys are separate. No local logout behavior is implemented here.

The [current upstream listing/deletion](https://github.com/advplyr/audiobookshelf/blob/8cbc020260670961df7e8d7f6e07ca1c80d1ba98/server/controllers/MeController.js#L31-L104)
and [logout-all lookup](https://github.com/advplyr/audiobookshelf/blob/8cbc020260670961df7e8d7f6e07ca1c80d1ba98/server/auth/TokenManager.js#L506-L523)
have the same behavior. Token rotations can race the explicit refresh token supplied by a
caller; future UI must account for this, unknown server versions, and the lack of revocation
confirmation. Live-server tests remain necessary before making stronger claims.
