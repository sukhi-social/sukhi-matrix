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

Later (client API): sukhi-matrix lists and signs out a user's devices, which
are sukhi tokens, so sukhi needs an API for that.

## What sukhi tells sukhi-matrix

When a Matrix device is signed out (its tokens revoked), sukhi calls, after
revoking:

    DELETE /_sukhi/v1/users/{username}/devices/{device_id}

with HTTP Basic, the same client ID and secret. sukhi-matrix then drops the
device's keys and waiting messages, and others stop encrypting to it.
Calling it twice is fine. **sukhi does not call it yet.**

## sukhi-matrix settings

`SUKHI_ISSUER` (sukhi's `https://<domain>/`), `SUKHI_CLIENT_ID`, `SUKHI_CLIENT_SECRET`.
