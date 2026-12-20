# Migration from sukhi-fedi

`import/` = unmodified Matrix code from sukhi-fedi. Port it into `lib/sukhi_matrix/` step by step, then delete `import/`.
History was not carried over (no git-filter-repo); see sukhi-fedi PRs #238, #239, #259–#274 for it.

## Decisions
- Separate DB (`SukhiMatrix.Repo`), own Oban.
- sukhi = OIDC provider; sukhi-matrix is a resource server that introspects tokens ([SUKHI_OIDC.md](SUKHI_OIDC.md)).

## Coupling to cut
| Was | Becomes |
|---|---|
| `SukhiFedi.Repo` / `AccountRepo` | `SukhiMatrix.Repo`; move migrations (`matrix_server_keys` …) |
| `Schema.Account`, `OAuth.verify_bearer/scoped_sessions/register_public_app` | OIDC login + token verification against sukhi; minimal local account mirror keyed by OIDC `sub` |
| `Web.Uploads`, `Addons.Media.create_from_upload` | own media store |
| `Views.Ids`, `Views.ActivityPub`, `Views.Matrix*` | copy the needed parts into `SukhiMatrix.Views` |
| `Web.Auth.MatrixSettingsController`, `SecurityController.reauth_ok` | settings UI stays in sukhi and calls sukhi-matrix API; re-auth check stays in sukhi (#274) |
| `Addon`, `Registry`, `RpcGate`, `Backend`, `Config.domain`, `NodeinfoController` | drop; domain via env |
| delivery Oban | Oban in sukhi-matrix DB |
| `hackney ~> 4.9` vs `polyjuice_server` `hackney ~> 1.12` | conflict goes away |

## Steps
1. ~~mix project + Repo + CI.~~ 2. ~~Port store/rules/pdu/keys.~~ 3. ~~OIDC auth~~ (sukhi-matrix side; sukhi's side is in step 6 and not started). 4. Client API: core done (below); devices and settings left. 5. Federation + pull.
6. In sukhi-fedi: remove `:matrix` addon, add OIDC provider, route `/_matrix/*` to sukhi-matrix. 7. Archive tacchaka-matrix with a pointer here.

## Step 2 notes
- The data lived in hosigraph in sukhi-fedi (`Ecto.Hosi`); here it is plain PostgreSQL (`priv/repo/migrations`). Everything goes through `SukhiMatrix.Store*` and `ServerKeys`.
- `Backend` seam dropped: `Rules` calls polyjuice and shadows sara itself (`MATRIX_SARA_BIN`).
- One-time key claims use `FOR UPDATE SKIP LOCKED` instead of `:global`.

## Step 4 notes
Served: rooms, `/sync`, `/messages`, account data, push rules, E2EE keys and to-device, typing, receipts, aliases, room directory, media.
`mix run --no-halt` listens on `PORT` (4000) behind a proxy.

- **Stream order.** Every write that takes a place in the sync stream does so under one advisory lock (`Repo.locked/1`), so places commit in order. `/sync` takes `Repo.horizon/0` first and reads up to it. All such writes go one at a time, on one node.
- **Profiles** are sukhi's (sukhi-fedi#313). The avatar is copied into the media store once. A changed name shows in rooms joined afterwards only: nothing re-sends member events.
- **Receipts are quiet.** They wake only their owner's devices; others get them with their next `/sync` answer, at most 30 s later. Typing still wakes the room.
- `auth_metadata` is sukhi's discovery document. sukhi adds `registration_endpoint` and `account_management_uri` to it only while its `:matrix` addon is on: **step 6 must keep them** without the addon. Client registration stays in sukhi (`/oauth/register`).
- No rate limit here (sukhi-fedi had a global one): the proxy's job.
- **Media** is its own store: `MATRIX_S3_BUCKET` (+ `_ENDPOINT`, `_ACCESS_KEY_ID`, `_SECRET_ACCESS_KEY`, `_REGION`) or `MATRIX_MEDIA_DIR`; records in `matrix_media`. 8 MiB a file, 1 GiB a user (`SukhiMatrix.Limits`), thumbnails are the file itself. Images lose Exif and the like (JPEG, PNG, WebP; not HEIC, AVIF, TIFF or GIF). `mxc://` URIs made by sukhi-fedi do not resolve here.

Not served yet (404 `M_UNRECOGNIZED`):
| Part | Needs |
|---|---|
| devices | sukhi API to list and sign out a user's sessions |
| approving a cross-signing reset | API that sukhi's settings page calls (`AccountManagement.approve_reset/1`). Until then the first upload works, replacing keys does not |

## Open
- Plan doc says drop typing; it is ported and on, as in sukhi-fedi #269. Decide.
