# Migration from sukhi-fedi

`import/` = unmodified Matrix code from sukhi-fedi. Port it into `lib/sukhi_matrix/` step by step, then delete `import/`.
History was not carried over (no git-filter-repo); see sukhi-fedi PRs #238, #239, #259–#274 for it.

## Decisions
- Separate DB (`SukhiMatrix.Repo`), own Oban.
- sukhi = OIDC provider; sukhi-matrix is a relying party.

## Coupling to cut
| Was | Becomes |
|---|---|
| `SukhiFedi.Repo` / `AccountRepo` | `SukhiMatrix.Repo`; move migrations (`matrix_server_keys` …) |
| `Schema.Account`, `OAuth.verify_bearer/scoped_sessions/register_public_app` | OIDC login + token verification against sukhi; minimal local account mirror keyed by OIDC `sub` |
| `Web.Uploads`, `Addons.Media.create_from_upload` | own media store, or call sukhi's upload API (open) |
| `Views.Ids`, `Views.ActivityPub`, `Views.Matrix*` | copy the needed parts into `SukhiMatrix.Views` |
| `Web.Auth.MatrixSettingsController`, `SecurityController.reauth_ok` | settings UI stays in sukhi and calls sukhi-matrix API; re-auth check stays in sukhi (#274) |
| `Addon`, `Registry`, `RpcGate`, `Backend`, `Config.domain`, `NodeinfoController` | drop; domain via env |
| delivery Oban | Oban in sukhi-matrix DB |
| `hackney ~> 4.9` vs `polyjuice_server` `hackney ~> 1.12` | conflict goes away |

## Steps
1. mix project + Repo + CI. 2. Port store/rules/pdu/keys (no sukhi deps). 3. OIDC auth. 4. Client API. 5. Federation + pull.
6. In sukhi-fedi: remove `:matrix` addon, add OIDC provider, route `/_matrix/*` to sukhi-matrix. 7. Archive tacchaka-matrix with a pointer here.

## Open
- Media: own store vs sukhi upload API.
- Plan doc says drop typing; sukhi-fedi #269 implemented typing/receipts. Decide.
