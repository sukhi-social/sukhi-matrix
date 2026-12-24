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
1. ~~mix project + Repo + CI.~~ 2. ~~Port store/rules/pdu/keys.~~ 3. ~~OIDC auth~~ (sukhi-matrix side; sukhi's side is in step 6 and not started). 4. Client API: core done (below); devices and settings left. 5. Federation (below): signing and keys, Server-Server API, receiving and sending events, joins, invites, remote names; pull is begun (`Backfill`).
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

## Step 5 notes: federation
Code is under `lib/sukhi_matrix/federation/`. A request from another server is `Auth` (X-Matrix, `RemoteKeys`) then `Server`; an event goes `Check` (ID, signature, hash) then, in the room's process, `Receive`; our events go out by `Outbox` and the Oban worker `Sender` (queue `federation`).

- **Transport seam.** Every request to another server is signed and handed to `Federation.Transport` (`:federation_transport`): `Http` (well-known, 8448, no private addresses, no redirects) or `Loopback` (a function call into a handler registered for the destination; tests use it, and virtual servers in one process can). The receiving side verifies the signature the same way whatever carried the request. There is no "the other server is us" shortcut.
- **Our own name.** Federation code takes `me` as an argument and gets it from `Federation.Self`; jobs carry `origin`. See "Before virtual servers" below.
- **Graph.** `matrix_events.kind` is `timeline` (in the stream), `outlier` (only authorises others), `soft_failed`, or `history` (fetched later, not in the stream). `matrix_extremities` holds a room's forward extremities; our events follow all of them. `matrix_state_groups` holds the state after an event (`matrix_events.state_group`); a state event makes a whole new group (no deltas yet: big rooms pay in space). Rooms from before federation get a group for their newest event when their process starts; older events have none, so a server cannot ask for state at them.
- **Receiving** (`Receive`): the room's rules against the state the event's own `auth_events` make, then against the state before it (prev events' state groups; resolved if there are several), then against the current state: failing the last only is `soft_failed`. An event that fails earlier is refused and not kept. Missing auth events: `GET /event`; missing prev events: `get_missing_events` (at most 20 events per incoming one). A content hash that does not match keeps the event redacted.
- **State resolution** is the sara program (`MATRIX_SARA_BIN`, `Rules.Sara` as a Port). States that agree are not sent to it. If they do not agree and it is not running, the event is refused and a line is logged; nothing is guessed.
- **Sending**: `matrix_outbox` holds one row per PDU or EDU and destination; our event and its rows (and the Oban job) are written in one transaction with the event itself. One job per `{origin, destination}` (unique while waiting) sends in order, up to 50 PDUs and 100 EDUs a transaction, up to 20 transactions a run; a batch that was not acknowledged is sent again as it was (same transaction ID). Retried on transport errors, 5xx, 429, 404, 408 with 30 s doubling to 6 h, 20 tries (about three days); then the rows are dropped. Another 4xx drops the batch; an `error` for one event is logged only. EDUs have a time to live (typing: 30 s) and are dropped when late. A server that joins through us is told of the others, and the others of its join, by us.
- **EDUs** (`Federation.Edu`, `Federation.Keys`): taken in: `m.typing`, `m.receipt` (`m.read` only), `m.direct_to_device`, `m.device_list_update`, `m.signing_key_update`; each is checked to be about a user of the sending server, and typing and receipts for a room the user is joined to. Presence and other types are let go. Sent: typing and `m.read` receipts of our users to the servers of the room, to-device messages to remote users (one EDU a server), device list and cross-signing changes to the servers of those who share a room. `stream_id` is the time in ms and `prev_id` is always empty (no chain is kept).
- **E2EE keys of remote users**: `/keys/query` and `/keys/claim` ask the user's server (`user/keys/query`, `user/keys/claim`) every time, concurrently, 10 s; a server that fails is in `failures`. What comes back is cut to that server's users and devices asked for; the device's self-signature is not checked by us (the client does). We answer `user/keys/query` (devices, master, self-signing; no user-signing, and no device display names) and `user/keys/claim`.
- **Remote users in /sync**: their member events are state like any other; invites of ours from other servers carry `invite_room_state`. Aliases of other servers are resolved with `query/directory` (join by alias, `GET /directory/room/…`), profiles with `query/profile`.
- **Pull**: `/messages` walks the stream, then (if the room's history is visible) `history` events by `d<depth>` tokens, and when that is short `Backfill.run/3` fetches events before our oldest from the room's servers and keeps them as `history`. `Trim` (Oban cron, hourly) drops `history` older than `history_days` (default 7), and, if `message_days` is set, old timeline messages that are not extremities or state.
- **Gaps**: when `get_missing_events` does not reach the known events, `Receive` asks `/state` after the prev event (at most 5000 events, 5 gaps an event) and takes the state as the state group.

Not done (federation):
| Part | Needs |
|---|---|
| presence EDUs, `m.receipt` of `m.read.private`/threads other than data's `thread_id`, device list `prev_id` chains | not taken in / not sent; a server that missed an update learns on the next `keys/query` |
| `send_join` v1, `omit_members`, restricted joins (`allow` is not checked, so they are refused unless invited), knocking, third party invites | |
| rejected events are not kept | the spec keeps them for auth chain differences |
| notary key queries, SRV records, well-known cache | `RemoteKeys` asks the server itself; `Http` reads well-known for every request |
| `/publicRooms` of other servers, `GET /user/devices/{userId}` | |
| cached remote device lists | every `/keys/query` asks the remote; `device_lists.changed` for remote users relies on their EDUs |
| room versions 1 and 2 | refused |
| a rate limit on our incoming `/send` | the proxy's, as for clients |

## Application services (loka)
Code: `lib/sukhi_matrix/appservice.ex` and `appservice/`. loka is an application service; the bridges to outside services are loka's. sukhi-matrix has only the Application Service API's door. loka runs under another user's rootless Podman with no shared network, so both ways are over public https with the two tokens: loka to us at `https://<server>/_matrix/...` with `as_token`; us to loka at the registration's `url` with `hs_token` (`Authorization: Bearer`).

Done:
- **Registrations**: every `*.json` in `MATRIX_APPSERVICE_DIR`, read at start (a wrong one stops the start): `id`, `url`, `as_token`, `hs_token`, `sender_localpart`, `namespaces.{users,aliases,rooms}[{exclusive, regex}]`, and `server_name` (default ours; must be one `Federation.Self` answers to, so virtual servers can each have registrations). Several are allowed; ids and tokens must be unique; tokens at least 32 characters and different from each other; a namespace regex is matched against the whole ID. `url` must be https (null: nothing is sent to it); `:allow_http_appservice` (dev only, set by `MATRIX_ALLOW_HTTP_APPSERVICE=1` in `:dev`) lets it be http. Secrets stay out of the file if wanted: `MATRIX_APPSERVICE_<ID>_AS_TOKEN` / `_HS_TOKEN` (id in capitals, other characters `_`), else `as_token_file` / `hs_token_file` (a path relative to the directory, e.g. `/run/secrets/...`), else the field. `inspect/1` of a registration does not show the tokens, and none is logged.
- **In**: `SukhiMatrix.Auth.authenticate/1` asks `AppService.authenticate/1` first. An `as_token` (`Authorization: Bearer`, or `?access_token=` only with `MATRIX_APPSERVICE_QUERY_TOKEN=1`; compared in constant time against all) is never sent to sukhi's introspection; any other token goes there as before. `?user_id=` acts as that user: outside the service's `users` namespace is 403 `M_EXCLUSIVE`; in it but not registered is 403 `M_FORBIDDEN`; none is the `sender_localpart` user (made on first use). The caller is `%Auth{appservice: id, device_id: "appservice"}`, so every user endpoint (rooms, send, join, leave, invite, createRoom, profile, aliases) works as that user. `POST /register` with `m.login.application_service` makes a user in the namespace (`M_EXCLUSIVE`, `M_USER_IN_USE` if a sukhi account holds the name); nobody else can register here. Only `user_id` is answered (no token, no device: always `inhibit_login`). `PUT /profile/{user}/displayname|avatar_url` works for the service's own user (stored in `matrix_appservice_users`).
- **Exclusive names**: a sukhi account cannot sign in as a user in an exclusive user namespace or as a `sender_localpart` (403 `M_EXCLUSIVE`); nobody but the service makes an alias in an exclusive alias namespace (400 `M_EXCLUSIVE`, `createRoom` and `PUT /directory/room`).
- **Out**: an event goes to a service when its sender or the user of a member event is in the `users` namespace, a user of the namespace is joined or invited in the room, the room ID is in `rooms`, or a room alias (the alias table or `m.room.canonical_alias`) is in `aliases`. Rows are in `matrix_appservice_outbox`, written in the same transaction as the event (like the federation outbox; `Room.make` and `Federation.Receive`). One Oban job per service (queue `appservice`) sends in order, up to 100 events a `PUT {url}/_matrix/app/v1/transactions/{txnId}`, hs_token as bearer; the txnId is a hash of the batch and a batch not taken is sent again as it was. Anything but 200 is a failure: recorded in `attempts` / `last_error` and a log line (status only), retried 30 s doubling to 6 h, 20 tries; then what waits is dropped and logged. Events are client format (`Client.client_event/1`).
- **Asking**: `GET {url}/_matrix/app/v1/users/{userId}` for a user of its namespace we do not know (on profile reads and local invites), `GET .../rooms/{alias}` for an alias (on `GET /directory/room` and join by alias); 200 is believed only if the service then made it (registered the user, made the alias). `POST /_matrix/client/v1/appservice/{id}/ping` calls `POST {url}/_matrix/app/v1/ping`.
- **Calls out**: only to a registration's `url`, https only, no redirects, 5 s to connect and 15 s to answer; no private-address check (a registration is our own configuration; no other path adds a url).

- **Catching up** (a service that was down): after 20 failed tries what waited for it is dropped, and the log says `appservice <id> has not answered for days; <n> waiting rows dropped`. The service takes back what it missed itself: `GET /_matrix/client/v3/joined_rooms?user_id=<its user>` (as_token) for the rooms, then for each room `GET /rooms/{roomId}/messages?dir=f&from=$event_id&user_id=...`, reading forwards from the last event it has seen, page by page (`end` is the next token, a stream ID; no `end` is the end). **This `from=$event_id` is an extension of the spec** (the spec's `from` is a token): an event that is not in the room is 404 `M_NOT_FOUND`; `dir=b` is as it was (an event ID is no token there). The user has to be joined to the room (403 otherwise). What cannot be had back this way: an event that is `history` here (fetched from other servers, older than the room's stream; `dir=f` from it is the existing 400 `M_INVALID_PARAM`), and a room the user left or was never in; for those the service starts from `dir=b` of the stream's start or gives up.

Not done / undecided:
| Part | Note |
|---|---|
| YAML registration files | only JSON (YAML has no dependency here; `yq -o=json` converts) |
| ephemeral events, to-device messages and device lists in transactions; `/thirdparty/*`; `protocols` | not sent / not served |
| a service's event is sent when the *room* is stored here: events that other paths store without `Room.make` / `Receive.add` (`Server.invite`, `send_join` state) are not yet handed over | decide whether an invite from another server of a service's user should be |
| the regex is anchored at both ends | Synapse anchors only at the start; a registration written for it may need `.*` |
| a service's user acting on `/keys/*`, `/sendToDevice`, `/sync` | the device is the fixed `appservice`; not designed |
| `?user_id` for a user of another server name, `M_EXCLUSIVE` on joining by alias, `/register/available`, `rate_limited` | |
| exclusive namespaces of two registrations overlapping | not checked |
| the events dropped after 20 failures (about three days) | choose to keep them instead |
| a service must register its users before `?user_id` (as Synapse); only the sender is made on first use | spec's wording is looser |

What infra needs:
- A directory of registration JSON (`MATRIX_APPSERVICE_DIR`, read-only, e.g. `/etc/sukhi-matrix/appservices`) holding `loka.json` without the tokens, and the tokens as podman secrets: environment `MATRIX_APPSERVICE_LOKA_AS_TOKEN` and `MATRIX_APPSERVICE_LOKA_HS_TOKEN` (`--secret name,type=env,target=...`), or files and `as_token_file` / `hs_token_file`. The same two values go to loka (its registration file there). Make them at least 32 random characters.
- `url` is loka's public https URL. nginx in front of loka must pass `/_matrix/app/` (`/_matrix/app/v1/transactions/`, `/users/`, `/rooms/`, `/ping`) through to loka, and loka must accept the hs_token only.
- nginx in front of sukhi-matrix already passes `/_matrix/client/`; `/register` and `/appservice/{id}/ping` are under it.

## Topics (Zulip-like threads)
Code: `lib/sukhi_matrix/topics.ex` (the index), `lib/sukhi_matrix/client/topics.ex` (the API), `lib/mix/tasks/sukhi_matrix.topics.rebuild.ex`. **Unstable and not standard**: the path says `unstable`, the field is `org.sukhi.topic`; both change when it is settled. The design memo is `sukhi-matrix-topics-spec.md` (steps 1 to 3 are done here; the screen and the standard parts, below, are not).

A topic is its first message: an `m.room.message` with `org.sukhi.topic` in its content (the title). Messages that relate to it as `m.thread` are its other messages; the title is changed by an edit (`m.replace`, the title in `m.new_content`) by the sender of the first message. The title is normalised for comparing in one function, `SukhiMatrix.Topics.key/1` (NFKC, lower case, no space at either end); a blank title or one over 255 characters is no topic. Two topics may have the same title.

Done:
- **Index** `matrix_topics` (migration `20261223000001`): a row for each first message (room, root, title and normalised title, last event/stream/time/sender, count with the first message, `redacted`), and an index on the messages' `m.relates_to` event ID. Kept up to date in the same write as the event, under the stream lock: for events we make (`Room.make`) and the ones other servers send (`Federation.Receive.add`), through `Store.accept`'s `:also`; a redaction (`Store.redact`) is in its write too and makes the row of the topic again. An index that fails is not allowed to fail the event: its statements run behind a savepoint and an error is logged (the room and the module, not the event); `/sync` and `/messages` never read the index. Made again from the events: `mix sukhi_matrix.topics.rebuild [roomId]` (takes the stream lock). A redacted first message has lost its title with its content, so a rebuild has no row for it (the incremental row is `redacted`; neither is listed).
- **API** (as a user; an `as_token` with `?user_id=` too): `GET /_matrix/client/unstable/org.sukhi.topics/rooms/{roomId}/topics?from=&limit=` (limit 20, at most 100; newest message first; `next_batch` is the stream position of the last topic, for `from`) and `.../topics/{rootEventId}` (404 if none or none of it is visible). Each topic: `root_event_id`, `topic`, `last_event_id`, `last_ts`, `last_sender`, `message_count`, `senders`, `unread`. The count, senders and last message are those of the messages the reader may see (`History.visible`, as `/messages`); a topic with none is not shown. `unread`: the topic's visible messages by other users after the reader's `m.read` or `m.read.private` receipt for the whole room (the later; a private receipt is shown to no one else: not in other users' `/sync`, not sent to other servers) (no receipt: all of them); the reader's own messages (the first message or a follow-up) are not counted, so a topic only they wrote is 0. With an `as_token`, the reader is the `?user_id` user. 403 for a room one is not joined to, 400 `M_INVALID_PARAM` for a room with `m.room.encryption`, 404 for an unknown room.

Not done:
| Part | Note |
|---|---|
| the screen, moving a message (a repost with `org.sukhi.moved_from`) | memo step 4 |
| standard parts: `unsigned["m.relations"]` (`m.thread`, `m.replace`) on events, `GET /rooms/{roomId}/relations/...`, `unread_thread_notifications` in `/sync` | memo step 5. Standard clients do not see topics as threads until then |
| **TODO** a topic past a few thousand messages | keep the count, the number of senders and unread in the index; now the messages of the page's topics are read from the events table |
| an edit of a message that is not a first message, a topic in a room that is later encrypted | ignored |
| virtual servers | the index key starts with `room_id`; a server column is added before it with the rest |

Undecided (from the memo, left as it is):
- a read position for each topic (now the room's; `m.read` and `m.read.private`, whichever is later, and not the reader's own messages);
- how fine the normalisation is (full-width and half-width, spaces inside a title);
- where the screen is made; how far the standard parts go;
- how loka chooses a title.

## Threads for standard clients
Code: `lib/sukhi_matrix/relations.ex` (bundling), `client/relations.ex` (the endpoints), `store/filters.ex`, `Client.sync` (`unread_thread_notifications`). Written against the Client-Server API of spec.matrix.org (Relationships, Threading, Event replacements, Receipts). This is what Element and the like need to show a topic (`docs`, "Topics") as a thread.

Done:
- **Bundled aggregations** in `unsigned["m.relations"]` of the parent, for `/messages` (stream and history pages) and `/sync` timelines, `/relations` and `/threads` (`/event` and `/context` are not served at all yet):
  - `m.thread`: `latest_event` (the newest visible reply, with its own `m.replace`), `count`, `current_user_participated` (the root's sender or any reply's sender);
  - `m.replace`: the newest valid edit as a whole event (same sender and type, not a state event, the original not an edit, `m.new_content` present unless `m.room.encrypted`; newest by `origin_server_ts`, then larger `event_id`). The original's content is **not** replaced (the current spec says so). Not bundled with a redacted original;
  - `m.reference`: `chunk` of `{event_id}` (at most 100).
  `m.annotation` is **not** bundled: the spec says the server does not aggregate it; reactions are read from `/relations/{eventId}/m.annotation`. Only what the reader may see counts (`History.visible`); a redacted reply or edit has lost its relation and drops out; a redacted root keeps its thread (and is listed by `/threads`). Replies from other servers are the same as ours (the index is on the stored events).
- `GET /_matrix/client/v1/rooms/{roomId}/relations/{eventId}[/{relType}[/{eventType}]]`: `dir` (default `b`), `from`, `to`, `limit` (50, at most 100), `recurse` (three levels, `recursion_depth: 3` when asked). `next_batch` while there is more, `prev_batch` when `from` was given. Tokens are stream places (UUIDs, as `/sync` and `/messages` give), not the `d<depth>` ones of old history (400). 403 for a room one is not joined to, 404 for a parent that is not there or not visible.
- `GET /_matrix/client/v1/rooms/{roomId}/threads` (`include=all|participated`, `from`, `limit`): the roots, the thread written in most recently first; each has its `m.thread` bundled. Pages skip what the reader may not see.
- **Receipts** already took `thread_id` (`main`, a thread root's event ID, or none for unthreaded) and stored them apart; it is checked that the root is in the room. A thread's read position is the later of its own receipt and an unthreaded one (an unthreaded receipt covers every thread); `m.read.private` counts for the reader (and is shown to no one else). The topic's `unread` now uses this too.
- **`/sync` `unread_thread_notifications`**: when a room filter (`room.timeline`, `state`, `ephemeral` or `account_data`) has `unread_thread_notifications: true`, each joined room has `unread_thread_notifications` by thread root with `notification_count` and `highlight_count` (see "Unread counts"), and its `unread_notifications` are the main timeline's; threads with none are left out, and so is the object. The filter can be inline JSON in `?filter=` or a posted one: `POST /user/{userId}/filter` now keeps the filter (`matrix_filters`, at most 100 a user, 16 KB each; the same filter gives the same ID) and `GET` returns it. No other part of a filter is applied.
- The index of events by the event they relate to (`m.relates_to.event_id`, any type) is in migration `20261224000001`.

Differences from the spec, and not done:
| Part | Note |
|---|---|
| `/event/{eventId}`, `/context/{eventId}`, `POST /search` | not served, so no aggregation there |
| bundling only on `/messages`, `/sync` timelines, `/relations`, `/threads` | `/sync`'s `limited: false` timelines are bundled too (more than the spec asks) |
| ignored users | there is no ignore list, so none is left out |
| aggregations are read as light rows of the parents' related events (an index lookup, at most 5000 per level) | past tens of thousands of replies to one event, keep the count and the newest in an index (as for topics) |
| `m.annotation` | not bundled (spec); `/relations` has them |
| `from` / `to` tokens of `/relations` are stream places, not topological | the room's stream order is the order here as in `/messages` |
| `m.replace` for an encrypted original | accepted without looking at `m.new_content` (it is inside the ciphertext) |
| `/threads` for a root sent by an ignored user | n/a |

## Unread counts
Code: `lib/sukhi_matrix/notifications.ex` (the rows and the counting), `push_rules/match.ex` (what the rules say of an event). `unread_notifications` of each joined room in `/sync`, and `unread_thread_notifications` (above).

- An event that enters a room's stream (ours or another server's) is put to the push rules of every local user joined to the room but its sender. A yes is a row in `matrix_notifications` (migration `20261225000001`), in the event's own write; `highlight_count` is of the rows whose rule highlights (a mention). The rules are those of that moment: muting a room later does not take back what is counted.
- A row goes by a receipt (`m.read` or `m.read.private`; of the room, the main timeline or a thread), by the user's own event in the same thread (the spec: sending is having read), when the event is redacted, and when the user leaves. An index that fails does not fail the event (`Repo.guarded/3`, which the topic index uses too).
- An event is in a thread as `m.thread`, or by relating to an event that is (three steps at most).
- All conditions of the spec are known. `contains_display_name`, `contains_user_name` and `roomnotif` are left out for an event with `m.mentions`. For an encrypted event only its type and relation are seen, so a mention inside is not a highlight here: the client corrects it.
- At most 1000 rows for a user in a room (`Limits`, `notifications_per_room`), trimmed hourly.

| Not done | Note |
|---|---|
| what was unread before the migration | not counted: rows begin with the events after it |
| a push gateway (`/pushers`) | the rules are asked, but nothing is sent to phones |
| ignored users | there is no ignore list, so their messages count |
| a topic's `unread` | still every message of others after the receipt, not by push rules |

## Before virtual servers
What assumes one server name today:
- `SukhiMatrix.server_name/0`, `user_id/1`, `local_user?/1`, `federation_address/0`, `client_base_url/0` (and `Client.Directory`, `Profile`, `Media` using them); `Federation.Self` wraps `local_user?/1` and `default/0`.
- `Federation.Self.names/0`, `hosts?/1`, `signer/1`: choose by `Host`/destination. `Self.default/0` is used where a client's request has no better name (`Client.join`, `invite`, `Directory.resolve`, `Profile.get`).
- `ServerKeys`: one current key, cached in one `persistent_term`; needs a key per name.
- `Room.signer/0` and `Room.create/2` sign as the one name; `Room.submit/4` takes a signer, so only its default changes.
- Room IDs of version 12 carry no server, so "which server is this room of" is by its members; version 11 and older, by `room_id`'s domain.
- `matrix_remote_keys`, `matrix_rooms` etc. have no server column: two names in one database would share rooms. Decide whether a virtual server is a schema, a column, or a prefix.
- The key fetch asks as `me`; there is no per-name rate limit or retry state.
- Tests: `FakeServer` plays another server; two real instances in one test need the above.

## Open
- Plan doc says drop typing; it is ported and on, as in sukhi-fedi #269. Decide. (Typing is sent to other servers as it is on.)
- Should `soft_failed` events be sent to clients? They are not.
- Where to keep rejected events, and for how long.
- State groups as full copies or deltas, once a room has thousands of members.
