# nook-chatd

Nook's own chat helper. It links **WhatsApp, Telegram, Signal, Messenger, Instagram, X, LinkedIn and Slack** on this Mac and
serves them to Nook's Chats tab. Licensed under the **AGPL-3.0** (see [LICENSE](LICENSE)), separate from Nook's MIT
license, because it is built on the [mautrix](https://github.com/mautrix) bridgev2 network connectors. Why and how:
[docs/ADR-CHAT-LINKS.md](../../docs/ADR-CHAT-LINKS.md).

## How it works

- Each app runs as its own bridgev2 bridge (`networks.go`) with its own SQLite database in
  `~/Library/Application Support/Nook/ChatHelper`.
- There is no Matrix server. `LocalMatrix` (`matrix.go`) answers in its place and keeps rooms, members, messages,
  reactions and media in `chats.db` (`store.go`). You are the one local user (`@me:nook.local`), a double puppet, so
  your own messages from other devices show as yours.
- `api.go` serves the local API that Nook reads (`/v1/bridges`, login sessions, `/v1/chats`,
  messages, send, edit, delete, reactions, read/unread, pin, mute, archive, assets) and `live.go` the `/v1/ws` live line.
  `POST /v1/chats/{chat}/paginate` brings in a chat's next batch of older messages when you scroll back
  (the bridges' manual backfill), and `GET /v1/chats/{chat}/messages?before=<ms>` reads the batch before the oldest
  message Nook shows, so scrolling back has no end but the chat's start. `?ids=<id>,<id>` reads those messages
  wherever they are: the live line names the message an edit, a deletion, an emoji or a vote changed (`messageID`), so
  Nook reads it again also when it is older than the newest it reads.
  `GET /v1/chats?limit=<n>&perApp=1` lists the newest `n` chats of each linked app instead of the newest `n` of all,
  so a quiet app (LinkedIn) keeps its chats in Nook however busy another one (WhatsApp) is.
  Each chat in `/v1/chats` carries `capabilities`: what its network takes in that chat, from bridgev2's
  `GetCapabilities` (the `com.beeper.room_features` Beeper's own app reads): edits and deletions and for how long
  after sending, emoji, answers, each kind of file, polls, places, the longest text, archiving and marking unread
  (`features.go`). Nook offers only those.
- A linked account rides out a bad connection as Beeper runs these bridges (`bridgeConfig`): a reconnect shorter than
  20 s is never reported, a message sent while it reconnects waits up to 30 s for it, and an unknown error starts the
  account over by itself after about two minutes (ten times at most). `/v1/bridges` says per account whether only a
  new link mends it (`needsLogin`), and the live line sends `accounts.changed` the moment an account's state changes.
- It listens on `127.0.0.1` only, behind a token Nook makes at each start (`NOOK_CHATD_TOKEN`).
- Logins (`login.go`) use a QR code (WhatsApp, Signal), the app's own website in Nook's sign-in window (Instagram, Messenger,
  X, LinkedIn, Slack: there the step's own script finds the token in the page, served as a `special` field with
  `extractJS`), or fields Nook shows (Telegram: your phone number, the code Telegram sends, then your 2FA password if
  you set one, as on a new phone). WhatsApp (mautrix-whatsapp) asks the phone for a year of history when it is linked
  and for older messages when you scroll back to them. Telegram's connector (mautrix-telegram, with its own Go copy of gotd) needs no TDLib.
- Telegram needs an app id and hash from my.telegram.org. Nook passes the ones its build comes with (Info.plist keys
  `NookTelegramAPIID` / `NookTelegramAPIHash`) or your own from Settings as `NOOK_TELEGRAM_API_ID` /
  `NOOK_TELEGRAM_API_HASH`; without them `/v1/bridges` lists Telegram as unavailable and says why.
- It stops by itself when Nook, its parent process, is gone.

## Building

```bash
scripts/build-chatd.sh
```

Needs Homebrew's `go` and `protobuf`, and Rust (`rustup`): Signal needs libsignal's Rust library, built at the commit
the Signal connector pins. The result goes to `apps/macos/Vendor/ChatHelper/nook-chatd`; the next Nook build copies it
into `Nook.app/Contents/Helpers` and signs it (`apps/macos/Config/embed-chatd.sh`).

## Testing

```bash
cd apps/chatd && CGO_LDFLAGS="-L$(pwd)/../../.build/chatd/libsignal/target/release" go test ./...
```

## Updating the connectors

Bump the `go.mau.fi/mautrix-*` versions in `go.mod`, keep the `github.com/imroc/req/v3` replace in step with the one in
mautrix-meta's own `go.mod`, run `go mod tidy`, then `scripts/build-chatd.sh` (it rebuilds libsignal when the Signal
connector pins a new commit).
