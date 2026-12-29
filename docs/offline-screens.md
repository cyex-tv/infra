# Offline screens: setup

Offline screens are the pictures and videos a channel shows in the player while it isn't live.
People upload a file, the media worker converts it, and Cloudflare R2 stores and serves it.

Until you do these steps the feature is off and nothing else changes. Plan about half an hour.
Don't put the keys into a chat or into this repo.

You will set up:
- a bucket (a storage folder at Cloudflare) named `cyex-tv-media`;
- the address `media.cyex.tv`, where viewers load the videos from;
- a rule that keeps raw uploads private;
- a key that can only use this one bucket;
- the media worker on the server.

Do them in this order. Button names are as in Cloudflare's docs in December 2026 and may have moved
a little.

## 1. Make the bucket
1. Open the Cloudflare dashboard, in the account that has `cyex.tv`, and go to **R2 object storage**.
2. Select **Create bucket**. Name: `cyex-tv-media`. Leave the location on automatic and the storage
   class on **Standard**.
3. Create it.

## 2. Keep raw uploads private
Do this before the bucket gets its address. Uploads first land in `uploads/`, not yet checked.
Finished screens are in `offline-screens/`. This rule lets the public see only the finished ones.

1. In the dashboard open the site **cyex.tv**, then **Security**, **Security rules**.
2. **Create rule**, **Custom rules**. Name: `media.cyex.tv only finished screens`.
3. Select **Edit expression** and paste:
   ```
   (http.host eq "media.cyex.tv" and (http.request.uri contains "?" or not starts_with(http.request.uri.path, "/offline-screens/")))
   ```
4. Action: **Block**. Select **Deploy**.

It only looks at `media.cyex.tv`, so no other address is affected. Addresses with a `?` are blocked because
Cloudflare would keep a second copy under each, which removing a screen doesn't clear.

## 3. Connect media.cyex.tv
1. Go back to **R2 object storage**, open `cyex-tv-media`, then **Settings**.
2. Under **Custom Domains** select **Add**, enter `media.cyex.tv`, **Continue**, **Connect Domain**.
   Cloudflare makes the DNS record itself. Don't add it to the tunnel.
3. Wait until it says **Active** (a few minutes).
4. On the same page, **Public Development URL** must be disabled. If it is on, turn it off: that
   address would go around the rule from step 2.

## 4. Allow uploads from the website
Browsers send the file straight to R2, and R2 only accepts that from websites you name.

1. In the bucket's **Settings**, under **CORS Policy**, select **Add CORS policy**.
2. On the **JSON** tab, replace everything with:
   ```json
   [
     {
       "AllowedOrigins": ["https://cyex.tv"],
       "AllowedMethods": ["PUT"],
       "AllowedHeaders": ["content-type"],
       "MaxAgeSeconds": 3600
     }
   ]
   ```
3. **Save**.

## 5. Clear forgotten uploads (recommended)
The media worker deletes uploads itself. This catches the rare one that arrives after it looked.

1. In the bucket's **Settings**, under **Object Lifecycle Rules**, select **Add rule**.
2. Name: `old uploads`. Prefix: `uploads/`. Delete objects after **1 day**.
3. **Save changes**.

Check the prefix twice. Without it the rule would delete finished screens too.

## 6. Make the key
1. On the **R2 object storage** overview, under **Account Details**, select **Manage** next to
   **API Tokens**.
2. **Create Account API token**. Name: `cyex-tv-media`.
3. Permission: **Object Read & Write**.
4. Choose to apply it to specific buckets only, and pick `cyex-tv-media`.
5. Create it. Keep the page open: the **Secret Access Key** is shown only once.

You need three things for the next step: the **Access Key ID**, the **Secret Access Key**, and the
endpoint `https://<account id>.r2.cloudflarestorage.com` (your account ID is on the R2 overview).

## 7. Fill in the files on the server
```bash
cd /srv/cyex-tv/infra/env
sudo cp media-worker.env.example media-worker.env
sudo chown root:docker media-worker.env
sudo chmod 640 media-worker.env
sudo nano media-worker.env
```

| Line in `media-worker.env` | Value |
|---|---|
| `CYEX_TV_DATABASE_URL` | copy it from `worker.env` |
| `CYEX_TV_MEDIA_S3_ENDPOINT` | the endpoint from step 6 |
| `CYEX_TV_MEDIA_S3_BUCKET` | `cyex-tv-media` |
| `CYEX_TV_MEDIA_S3_ACCESS_KEY_ID` | the Access Key ID |
| `CYEX_TV_MEDIA_S3_SECRET_ACCESS_KEY` | the Secret Access Key |
| `CYEX_TV_MEDIA_URL` | `https://media.cyex.tv` |
| `CYEX_TV_CLOUDFLARE_ZONE_ID`, `CYEX_TV_CLOUDFLARE_PURGE_TOKEN` | copy both from `worker.env` |

Then add the same five `CYEX_TV_MEDIA_...` lines to `api.env` (`sudo nano api.env`). They must be
exactly the same in both files. `api.env.example` shows them with a `#` in front; leave the `#` out.

## 8. Start it
```bash
sudo /srv/cyex-tv/infra/scripts/preflight.sh
/srv/cyex-tv/infra/scripts/deploy.sh
```
The first command names anything missing or different; fix that first. The first deploy also builds
ffmpeg, which takes some minutes. The site keeps running meanwhile. Later deploys include the media
worker by themselves, for as long as `media-worker.env` exists.

The media worker may use up to 2 cores and 2,5 GB of memory while it converts. Check with `free -h`
that the server has that to spare.

## 9. Check it
On the server:
```bash
docker ps --filter name=media-worker
docker logs --tail 20 cyex-tv-tv-media-worker-1
```
The first must say `Up`, and not `Restarting`.

From anywhere:
```bash
curl -s -o /dev/null -w '%{http_code}\n' https://media.cyex.tv/uploads/test
curl -s -o /dev/null -w '%{http_code}\n' https://media.cyex.tv/offline-screens/test
curl -s -o /dev/null -w '%{http_code}\n' "https://media.cyex.tv/offline-screens/test?x=1"
```
The first must answer `403` (blocked), the second `404` (allowed, but there is no such file) and the
third `403`. If the first or the third answers `404`, the rule from step 2 isn't working: fix that before
anyone uploads.

Then upload a short video on cyex.tv with your own account. It should go through checking and
converting to ready, within a minute or two for most files.

| What you see | Look at |
|---|---|
| Uploading isn't offered at all | `api.env` misses one of the five lines, or the deploy didn't run |
| The upload stops with an error at once | the CORS policy (step 4) |
| It stays on checking | the media worker isn't running: `docker logs cyex-tv-tv-media-worker-1` |
| It is ready but nothing shows | `media.cyex.tv` isn't Active (step 3), or the rule in step 2 has a typo |

## Switch it off
Put a `#` in front of the five `CYEX_TV_MEDIA_...` lines in `api.env`, then:
```bash
cd /srv/cyex-tv/infra
scripts/compose.sh up -d api
```
Screens stop showing and uploads close. The files stay in the bucket, and whoever kept an address can
still open it. So leave `media-worker.env` and the media worker as they are: it is the only one that
deletes screens, also those staff remove and those of people whose account is erased. To switch it on
again, remove the `#` and repeat the command.

**For good:**
1. In Cloudflare, **R2 object storage**, `cyex-tv-media`, **Settings**, **Custom Domains**: disconnect
   `media.cyex.tv`. From then on nothing in the bucket is public.
2. On the server:
   ```bash
   cd /srv/cyex-tv/infra
   scripts/compose.sh rm -sf tv-media-worker
   sudo mv env/media-worker.env env/media-worker.off.env
   ```
3. Delete the bucket: with the media worker gone, nothing else removes what people ask to have erased.

If the key may have leaked, delete it on the API Tokens page, make a new one as in step 6, and put it
in both files.

## Cost
R2 has a free tier for storage and requests, and serving files from it is free of traffic charges. A
long 4K screen takes about 50 MB in all its sizes. `docs/monitoring.md` has an optional check that
warns before the free tier runs out.

Sources: Cloudflare's docs on [custom domains](https://developers.cloudflare.com/r2/buckets/public-buckets/),
[CORS](https://developers.cloudflare.com/r2/buckets/cors/),
[lifecycle rules](https://developers.cloudflare.com/r2/buckets/object-lifecycles/),
[API tokens](https://developers.cloudflare.com/r2/api/tokens/) and
[custom rules](https://developers.cloudflare.com/waf/custom-rules/create-dashboard/).
