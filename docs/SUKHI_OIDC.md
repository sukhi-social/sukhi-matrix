# What sukhi has to serve

sukhi is the authorization server. Matrix clients sign in with sukhi
directly; sukhi-matrix only checks the tokens they bring.

[sukhi-fedi#299](https://github.com/sukhi-social/sukhi-fedi/pull/299) adds:

1. `GET <issuer>/.well-known/oauth-authorization-server` (RFC 8414), where
   `issuer` is exactly `SUKHI_ISSUER`, naming an `introspection_endpoint` on
   the same origin.
2. `POST /oauth/introspect` (RFC 7662) for one client:
   `OAUTH_INTROSPECTION_CLIENT_ID` / `_SECRET` in sukhi, the same values as
   `SUKHI_CLIENT_ID` / `_SECRET` here.
3. Matrix client registration at `/oauth/register`.

[sukhi-fedi#313](https://github.com/sukhi-social/sukhi-fedi/pull/313) adds
`GET <issuer>oauth/resource/users/{username}`, for the same client:
`{"username", "display_name", "avatar_url"}`, or 404. Without it nobody has a
profile here, and nothing else changes.

Not there yet: ID tokens, JWKS, `userinfo` (full OpenID Connect).
sukhi-matrix does not use them.

For `/devices`: `GET <issuer>oauth/resource/users/{username}/devices`, for the
same client, the Matrix devices the account is signed in on:
`{"username", "devices": [{"device_id", "display_name", "last_seen_ts"}]}`
(`display_name` is the app's name, `last_seen_ts` in ms; either may be missing),
or 404 for no such account.

## What sukhi asks of sukhi-matrix

Users look after their Matrix devices and keys on sukhi's settings page, which
proves that it is them. sukhi then calls sukhi-matrix, with HTTP Basic and the
same client ID and secret as above: one secret, known to the two servers, proves
each to the other. `{username}` is the localpart; `sub` is the account's ID, as in
introspection, and a name held by another account is 404.

| Call | When | Answer |
|---|---|---|
| `GET /_sukhi/v1/users/{username}?sub=` | the page is shown | `{"user_id", "device_names": {device_id: name}, "reset_until": ms or null}` |
| `POST /_sukhi/v1/users/{username}/cross_signing_reset`, `{"sub"}` | the user approved new cross-signing keys | `{"reset_until": ms}`. Good for one replacement, 10 minutes |
| `DELETE /_sukhi/v1/users/{username}/devices/{device_id}` | a device was signed out (its tokens revoked), after revoking | `{}`. The device's keys, name and waiting messages go, and others stop encrypting to it. Calling it twice is fine |

These paths are for sukhi alone. The proxy need not pass `/_sukhi/` from outside;
sukhi can reach this server's port directly.

## sukhi-matrix settings

`SUKHI_ISSUER` (sukhi's `https://<domain>/`), `SUKHI_CLIENT_ID`, `SUKHI_CLIENT_SECRET`.
