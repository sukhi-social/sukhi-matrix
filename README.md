# sukhi-matrix

A Matrix homeserver for sukhi. Successor to [tacchaka-matrix](https://github.com/sukhi-social/tacchaka-matrix).

- **Own database.** Not shared with sukhi-fedi.
- **sukhi is the OIDC provider.** Users sign in with their sukhi account (`@name:<domain>`).
- Goals carried over from tacchaka: pull-federation (drop old remote history, fetch on demand), throttle noisy traffic (typing/presence), cooperate with clients.
- Built on Polyjuice parts; state resolution v2 is in `sara/matrix/`.

Status: **porting.** The Client-Server API works for this server's own users, and rooms are shared with other servers (federation).
`import/` holds what is left of a verbatim snapshot of the Matrix code from sukhi-fedi
(`origin/main` @ 38f19f9141524e3bf8868f6d387bf29298b5bed1); it does not build. See [docs/MIGRATION.md](docs/MIGRATION.md).

License: AGPL-3.0-or-later.

## Development

```sh
mise install
podman run -d --rm --name sukhi-matrix-pg -e POSTGRES_PASSWORD=postgres -p 127.0.0.1:5432:5432 docker.io/library/postgres:17-alpine
mix deps.get
mix test
```

`DATABASE_URL` overrides the default local database.
