# Push relay for iPhone apps

Apple delivers notifications only through its own service, and only from the maker of the app. This
small program takes the Web Push that a HybridSocial server sends for an iPhone and passes it on to
Apple.

- **Servers need no setup.** The app gives its server the relay's address when it signs in.
- **It can't read notifications.** They are encrypted for the device, and the app opens them.
- **It stores nothing** and writes no device addresses to its log.
- **Android doesn't need it.** Google and UnifiedPush take the server's Web Push directly.

You need this only if you publish your own iPhone app. One relay serves one app.

## Run it

1. In your Apple Developer account, open *Certificates, Identifiers & Profiles → Keys* and create a
   key with *Apple Push Notifications service* turned on. Download the `.p8` file and note the key's
   ID. Your Team ID is on the *Membership* page.
2. Start the relay. `--user` lets it read the key file, which only you should be able to read:

   ```bash
   chmod 600 AuthKey.p8
   docker run -d --name push-relay --restart unless-stopped \
     --user "$(id -u)" -p 127.0.0.1:8080:8080 \
     -v "$PWD/AuthKey.p8:/key.p8:ro" \
     -e APNS_KEY_FILE=/key.p8 \
     -e APNS_KEY_ID=ABCDEFGHIJ \
     -e APNS_TEAM_ID=ABCDEFGHIJ \
     -e APNS_TOPIC=com.example.app \
     -e TRUST_PROXY=true \
     ghcr.io/qfiber/hybridsocial-push-relay:latest
   ```
3. Put it behind HTTPS, which servers insist on. With Caddy that is all of:

   ```
   push.example.com {
     reverse_proxy 127.0.0.1:8080
   }
   ```
4. `curl https://push.example.com/health` answers `ok`.

| Setting | |
|---|---|
| `APNS_KEY_FILE`, `APNS_KEY_ID`, `APNS_TEAM_ID` | The key from step 1 |
| `APNS_TOPIC` | The app's bundle ID |
| `APNS_SANDBOX` | `true` for apps started from Xcode, whose device tokens work only there |
| `TRUST_PROXY` | `true` behind a proxy that sets `X-Forwarded-For`. Leave it out otherwise, or senders could get around the limit |
| `REQUESTS_PER_MINUTE` | The most one server may send, 3000 unless set |

## For the app

Subscribe with `POST /api/v1/push/subscription` as for any Web Push, with this endpoint:

```
https://push.example.com/apns/<device token in hex>/<account>
```

`<account>` is optional: up to 64 letters, digits, `-` or `_` of your choice that come back with each
notification. Use a different one for each signed-in account, to know whose keys open it.

The Notification Service Extension receives:

```json
{
  "aps": {"alert": {"title": "New notification"}, "sound": "default", "mutable-content": 1},
  "message": "<base64 of the RFC 8291 aes128gcm message>",
  "account": "<account>"
}
```

The opened message is the same JSON that browsers get: `title`, `body`, `tag` and `data` with
`type`, `actor_name`, `target_type`, `target_id` and `url`.

While an iPhone is offline, Apple keeps only the newest notification for each app. The app should
fetch `/api/v1/notifications` when it opens.

| Answer | Meaning |
|---|---|
| 201 | Apple took it |
| 410 | The device is gone; the server removes the subscription |
| 413 | Over Apple's 4 KB, which leaves about 2.9 KB for the encrypted message |
| 429, 503 | Try later, see `Retry-After` |
