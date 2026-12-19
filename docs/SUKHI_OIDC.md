# What sukhi has to serve

sukhi is the OpenID provider and authorization server. Matrix clients sign in
with sukhi directly; sukhi-matrix only checks the tokens they bring.

Today sukhi-fedi has OAuth 2.0 (`/oauth/authorize`, `/oauth/token`,
`/oauth/revoke`, PKCE S256, the Matrix scopes). It has to add:

1. `GET <issuer>/.well-known/openid-configuration`, where `issuer` is exactly
   `SUKHI_ISSUER`. It carries what `auth_metadata` did in sukhi-fedi
   (`Matrix.Client.auth_metadata/0`), plus `introspection_endpoint` on the
   same origin, and what OIDC Discovery requires (`jwks_uri`,
   `subject_types_supported`, `id_token_signing_alg_values_supported`).
2. `POST /oauth/introspect` (RFC 7662), client-authenticated (basic), for one
   confidential client: sukhi-matrix. Answer `{"active": false}` for unknown,
   expired or revoked tokens, app-only tokens, and suspended or remote
   accounts. Otherwise `active`, `sub` (account id), `username`, `scope`.
3. `userinfo`, ID tokens and JWKS, to be an OpenID provider and not only OAuth.
   sukhi-matrix does not use them.
4. Matrix client registration (RFC 7591): move
   `import/elixir/lib/sukhi_fedi/matrix/client_registration.ex` into sukhi and
   name it in `registration_endpoint`.

Later (client API): sukhi-matrix lists and signs out a user's devices, which
are sukhi tokens, so sukhi needs an API for that.

## sukhi-matrix settings

`SUKHI_ISSUER`, `SUKHI_CLIENT_ID`, `SUKHI_CLIENT_SECRET`.
