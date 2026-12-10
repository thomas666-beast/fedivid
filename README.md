# FediVid

FediVid is a self-hosted, federated video platform. Every installation is an independent **instance** with its own users, videos and database. Instances (and other ActivityPub servers such as Mastodon) talk to each other over the ActivityPub protocol, so people on one server can follow, like, comment on, boost and message people on another.

It is written in **Perl** ([Mojolicious](https://mojolicious.org)) with **PostgreSQL** for data and queues, **ffmpeg** for video processing, and a **Vue** single-page frontend with two selectable themes (`standard` and `geek`). It can run directly with systemd or fully in Docker Compose.

This document is the full reference. If you only want to get running, read [Quick start](#2-quick-start-development) and [Production deployment](#8-production-deployment).

---

## Table of contents

1. [How it works at a glance](#1-how-it-works-at-a-glance)
2. [Quick start (development)](#2-quick-start-development)
3. [Project layout](#3-project-layout)
4. [Instances and configuration](#4-instances-and-configuration)
5. [Command reference](#5-command-reference)
6. [Background workers](#6-background-workers)
7. [The video pipeline](#7-the-video-pipeline)
8. [Production deployment](#8-production-deployment)
9. [Database](#9-database)
10. [HTTP API](#10-http-api)
11. [Federation in depth](#11-federation-in-depth)
12. [Security model](#12-security-model)
13. [Realtime (WebSocket)](#13-realtime-websocket)
14. [Frontend and themes](#14-frontend-and-themes)
15. [Testing](#15-testing)
16. [Operations and maintenance](#16-operations-and-maintenance)
17. [Troubleshooting](#17-troubleshooting)
18. [Known limitations](#18-known-limitations)
19. [Glossary](#19-glossary)

---

## 1. How it works at a glance

```
                           +----------------------+
   Browser (Vue SPA) ----> |  nginx / Caddy (TLS) |
                           +----------+-----------+
                                      | HTTP + WebSocket
                           +----------v-----------+      signed HTTP (ActivityPub)
                           |  hypnotoad (N procs) | <------------------------------> other servers
                           |  Mojolicious app     |
                           +----+------------+----+
                                |            |
                +---------------v--+     +---v-------------------------+
                |   PostgreSQL     |     |  uploads/ (files on disk)   |
                |  data + queues   |     |  originals, HLS, avatars    |
                |  LISTEN/NOTIFY   |     +---^-------------------------+
                +---^----------^---+         |
                    |          |             |
        +-----------+--+  +----+--------+  +-+------------+
        | transcode    |  | delivery    |  | poster       |
        | worker       |  | worker      |  | worker       |
        +--------------+  +-------------+  +--------------+
```

Key ideas:

- **One web app, three workers.** The web app answers requests quickly. Slow jobs (transcoding video, sending activities to other servers, fetching remote thumbnails) are put in the database and picked up by separate worker processes.
- **PostgreSQL is also the queue.** Workers claim rows with `SELECT ... FOR UPDATE SKIP LOCKED`, so several workers can run safely. There is no Redis or message broker to operate.
- **Realtime without polling.** Triggers and the app use PostgreSQL `LISTEN/NOTIFY`; the web processes push events to open WebSockets.
- **Federation is HTTP plus signatures.** Everything sent to another server is signed with the sender's RSA key. Everything received is verified against the sender's published public key.
- **Instances are isolated by an env file.** One file in `instances/NAME.env` fully describes an instance (domain, database, upload folder, secrets, server settings). There is no other configuration file. You can run many instances on one machine, which is also how federation is tested locally.

---

## 2. Quick start (development)

### Requirements

| Needed | Why |
|---|---|
| Perl 5.34 or newer | the code uses subroutine signatures |
| [carton](https://metacpan.org/pod/Carton) | installs the Perl dependencies from `cpanfile` into `local/` |
| PostgreSQL 13 or newer | data and job queues |
| ffmpeg and ffprobe | transcoding to HLS, thumbnails, probing |
| Node.js 18 or newer | only to build the frontend |
| OpenSSL headers, a C compiler | for `Crypt::OpenSSL::RSA` and `Crypt::Eksblowfish` |

### Steps

```bash
# 1. Perl dependencies (into ./local)
carton install

# 2. Frontend (optional for API work; needed to see the website)
(cd frontend && npm install && npm run build)

# 3. Create a dev instance, its database and a first user, then start it
perl script/instance create local --user james --run

# 4. In a second terminal: start the background workers
perl script/workers local
```

`create` prints the generated password for `james` once. Open the URL it prints (by default `http://localhost:3000`).

You do **not** need `carton exec`: `script/instance`, `script/workers`, `script/migrate` and `script/cleanup` add `local/lib/perl5` and `local/bin` themselves.

If creating the database fails (for example because the `postgres` superuser needs a password), pass its connection string:

```bash
perl script/instance create local --user james \
    --pg-admin-url postgresql://postgres:SECRET@localhost:5432/postgres
```

or set `FEDIVID_PG_ADMIN_URL` once in your shell.

To build the frontend with the geek theme instead of the standard one, see [section 14](#14-frontend-and-themes).

### Quick start with Docker

If you prefer containers, one command writes a complete Compose setup: PostgreSQL, web, workers and the frontend built with your chosen theme.

```bash
perl script/instance docker local --theme geek
cd instances/local.docker
docker compose up -d --build
docker compose run --rm web perl script/instance user local james
```

Open `http://localhost:3000`. Details are in [8.8 Docker deployment](#88-docker-deployment).

### Try federation locally

Create a second instance; it gets the next free port automatically:

```bash
perl script/instance create peer1 --user bob --run     # http://localhost:3001
perl script/workers peer1
```

Both dev instances set `FEDIVID_ALLOW_INSECURE_FETCH=1`, which lets them fetch each other over plain `http://localhost`. Then follow `@bob@localhost:3001` from the first instance.

### Fill an instance with test data

```bash
perl script/instance seed local --users 500
```

---

## 3. Project layout

```
fedivid/
├── cpanfile / cpanfile.snapshot     Perl dependencies (carton)
├── migrations.sql                   database schema, one numbered block per change
├── instances/                       one NAME.env per instance (contains secrets, not in git)
│   ├── NAME.env
│   ├── NAME.keys/                   dev: instance actor key pair
│   ├── NAME.data/                   dev: runtime data
│   ├── NAME.docker/                 docker: compose file, Dockerfile, env files (folder mode 700)
│   └── NAME.deploy/                 prod: generated systemd units and nginx config
├── lib/FediVid.pm                   application startup, environment config, routes, WebSocket hub
├── lib/FediVid/
│   ├── Controller/                  one file per area (see section 10)
│   ├── ActivityHandler.pm           what to do with each incoming ActivityPub activity
│   ├── Auth.pm                      request authentication helpers
│   ├── Delivery.pm                  sends one signed activity to one inbox
│   ├── DeliveryQueue.pm             adds rows to the deliveries queue
│   ├── InstanceKey.pm               instance actor key pair (created on first start)
│   ├── Password.pm                  bcrypt hashing and checking
│   ├── RateLimit.pm                 database-backed rate limiting
│   ├── RemoteActor.pm               fetch and cache remote actor documents
│   ├── Signature.pm                 HTTP signatures: sign, verify, digest
│   ├── Transcoder.pm / VideoProbe.pm  ffmpeg and ffprobe wrappers
│   ├── URLGuard.pm                  blocks outbound requests to private addresses
│   ├── WebFinger.pm                 resolve user@host handles
│   └── WorkerHeartbeat.pm           worker liveness records
├── script/
│   ├── fedivid                      the app entry point (morbo / hypnotoad start this)
│   ├── instance                     create, run, stop, reload, seed, list instances
│   ├── workers                      supervisor for the three workers
│   ├── transcode_worker.pl  delivery_worker.pl  poster_worker.pl
│   ├── migrate                      apply migrations to one instance
│   ├── cleanup                      delete old rows and orphaned files (dry run unless --apply)
│   └── seed.pl                      generate test data
├── frontend/                        Vue app; `npm run build` writes frontend/dist
│   ├── theme.config.json            build-time theme choice: "standard" or "geek"
│   ├── vite.config.js               dev server, proxy, theme selection
│   └── src/
│       ├── style.css                design tokens, base styles, components
│       └── themes/
│           ├── standard.css         no overrides
│           └── geek.css             terminal theme
├── t/                               tests (Test::Mojo); t/lib/TestDB.pm sets test defaults
└── uploads/                         (dev) user files, one folder per instance
```

---

## 4. Instances and configuration

### 4.1 What an instance is

An instance is a running copy of FediVid with its own domain, database and upload folder. Its whole description is one env file: `instances/NAME.env`. Names match `[a-z][a-z0-9_]{0,23}`.

### 4.2 Where configuration comes from

Configuration comes **only from environment variables**. There is no JSON or other config file.

1. The scripts read `instances/NAME.env` and put its values in the environment before starting anything, so the env file wins over a value already set in your shell.
2. `lib/FediVid.pm` reads the variables and applies defaults for the ones that are optional.
3. If `FEDIVID_BASE_URL` is unset it becomes `SCHEME://DOMAIN`.

The app stops at startup with a clear message when a required value is missing:

- Always: `FEDIVID_DATABASE_URL`.
- In production: also `FEDIVID_SESSION_SECRET` and `FEDIVID_ADMIN_SECRET`.

The env file format is one `KEY=value` per line. Values may be wrapped in double quotes (use `\"`, `\\`, `\$`, `` \` `` for those characters) or single quotes. Lines starting with `#` are comments. Inline comments after a value are **not** supported.

### 4.3 Variable reference

| Variable | Meaning |
|---|---|
| `MOJO_MODE` | `development` or `production`. Development shows detailed error pages and applies migrations automatically at startup. Production does neither. |
| `FEDIVID_INSTANCE_NAME` | Site name (top bar, titles, feeds). |
| `FEDIVID_INSTANCE_DESCRIPTION` | One line on the about page. |
| `FEDIVID_INSTANCE_CONTACT` | Admin contact shown on the about page. |
| `FEDIVID_INSTANCE_RULES` | Rules, separated by `\|`. |
| `FEDIVID_INSTANCE_CATEGORIES` | Suggested upload categories, separated by `\|`. |
| `FEDIVID_INSTANCE_BANNER` | Optional banner image URL for the login page. |
| `FEDIVID_SCHEME` | `http` (dev) or `https` (production). |
| `FEDIVID_DOMAIN` | Public host, with a port if it is not the default (`localhost:3000`). This is part of every actor ID, so **it must never change** after other servers know you. |
| `FEDIVID_BASE_URL` | Full origin, normally `SCHEME://DOMAIN`. Used in every link and ID. |
| `FEDIVID_LISTEN` | Local address the app binds to, e.g. `http://127.0.0.1:3000`. Several addresses may be given, separated by commas (hypnotoad). |
| `FEDIVID_DATABASE_URL` | PostgreSQL connection string. **Required.** |
| `FEDIVID_UPLOAD_DIR` | Folder for originals, HLS output, avatars, remote posters. |
| `FEDIVID_INSTANCE_KEY_DIR` | Folder holding the instance actor key pair. Created if missing. |
| `FEDIVID_SESSION_SECRET` | Secret that signs session cookies. **Required in production.** |
| `FEDIVID_ADMIN_SECRET` | Token for admin actions (sent as `X-Admin-Token`). **Required in production.** |
| `FEDIVID_ALLOW_SIGNUP` | `1` open signup, `0` invite-only. |
| `FEDIVID_KNOWN_INSTANCES` | Comma-separated list of peer instances (for example `localhost:3001,localhost:3002` in local development). |
| `FEDIVID_ALLOW_INSECURE_FETCH` | `1` allows `http://` and private addresses for outbound fetches. **Development only.** |
| `FEDIVID_RATE_LIMIT_DISABLED` | `1` turns off rate limits. Tests and development only. |
| `FEDIVID_DISABLE_DELIVERY` | `1` makes the transcode worker skip queuing deliveries. |
| `FEDIVID_WS_ALLOWED_ORIGINS` | Extra origins allowed to open the WebSocket (comma separated), e.g. a Vite dev server. |
| `FEDIVID_REDIS_URL` | Accepted by the config loader; the core described here does not use it. |
| `FEDIVID_INSTANCES_DIR` | Where scripts look for `NAME.env` (default `instances/`). |
| `FEDIVID_PG_ADMIN_URL` | Superuser connection used only by `instance create`. |

**hypnotoad settings** (used in production; `instance create --env prod` writes them for you):

| Variable | Meaning | Default |
|---|---|---|
| `FEDIVID_PID_FILE` | hypnotoad PID file. Must be unique per instance. | `/tmp/fedivid-hypnotoad.pid` (prod instances get `/srv/fedivid/NAME/hypnotoad.pid`) |
| `FEDIVID_WORKERS` | Number of web worker processes. | `4` |
| `FEDIVID_HEARTBEAT_TIMEOUT` | Seconds before an unresponsive web worker is restarted. | `30` |
| `FEDIVID_PROXY` | `1` trusts `X-Forwarded-*` headers from the reverse proxy. | `1` |

Development instances do not get these variables; morbo is used instead.

### 4.4 Development and production side by side

| | Development | Production |
|---|---|---|
| Scheme and domain | `http`, `localhost:PORT` | `https`, your domain |
| Web server | morbo (reloads when code changes) | hypnotoad (`FEDIVID_WORKERS` processes) |
| Migrations | automatic at start | manual: `perl script/migrate NAME` |
| Error pages | detailed | generic |
| Insecure fetch | allowed | **off** |
| Database role | `fedivid` / `fedivid` | `fedivid_NAME` with a random password |
| Uploads | `uploads/NAME` | `/srv/fedivid/NAME/uploads` |
| hypnotoad variables | not written | `FEDIVID_PID_FILE`, `FEDIVID_WORKERS`, `FEDIVID_HEARTBEAT_TIMEOUT`, `FEDIVID_PROXY` |
| Open signup | on | off |
| Secrets | random | random, never reused |


In Docker, the env file uses container paths (`/data/uploads`, `/data/keys`), database host `db`, the listen address `http://0.0.0.0:3000` and, for production, the PID file `/tmp/hypnotoad.pid`; the published host port is set in `docker-compose.yml`.

---

## 5. Command reference

All commands run from the project root. Add `--help` to any of them.

### 5.1 `perl script/instance`

| Command | What it does |
|---|---|
| `create NAME [options]` | Writes `instances/NAME.env` (mode 600), creates the Postgres role and database, creates folders, applies migrations, optionally creates a user and seed data, and for production writes deploy files. |
| `run NAME` | Dev: starts morbo watching `lib`, `script` and `migrations.sql` only (uploads never trigger a restart). Production: starts hypnotoad in the foreground. |
| `stop NAME` | Stops a production hypnotoad. |
| `reload NAME` | Zero-downtime restart of a production hypnotoad (new code, old requests finish first). |
| `seed NAME [args]` | Runs `seed.pl` against that instance. Refuses production instances. |
| `user NAME USERNAME [--password P]` | Creates a user in an existing instance (a password is generated and shown once if you give none). Also works inside Docker. |
| `docker NAME [options]` | Writes `instances/NAME.docker/` with `docker-compose.yml`, `Dockerfile`, `Dockerfile.dockerignore`, `NAME.env` and `db.env`. Starts nothing unless you pass `--up`. See [8.8](#88-docker-deployment). |
| `list` | Table of all instances with mode, URL, port, database. |

Important `create` options:

| Option | Meaning |
|---|---|
| `--env dev\|prod` | Default `dev`. |
| `--domain HOST` | Required for `prod`. |
| `--port N` | Default: next free port from 3000 (read from the other env files). |
| `--workers N` | Production only: number of hypnotoad web processes (default 4). |
| `--signup 0\|1` | Open signup (dev 1, prod 0). |
| `--user NAME` / `--password P` | Create a first user; a password is generated if not given and shown once. |
| `--seed N` | Dev only: also create N test users. |
| `--run` | Start the web server when finished. |
| `--db-name/--db-user/--db-pass/--db-host/--db-port` | Database naming. Defaults: `fedivid_NAME`; dev role `fedivid`/`fedivid`; prod role `fedivid_NAME` with a random password. |
| `--pg-admin-url URL` | Superuser connection used to create the role and database. |
| `--no-db`, `--no-migrate`, `--no-deploy` | Skip a step. |
| `--force` | Replace an existing env file. **Creates new secrets and logs everyone out.** |
| `--dry-run` | Show the env file (secrets masked) and the plan; write nothing. |

If database creation fails, the command prints the exact SQL to run as a Postgres superuser; run it, then repeat the command with `--no-db --force`.

Options for `docker`:

| Option | Meaning |
|---|---|
| `--env dev\|prod` | Default `dev`. `prod` needs `--domain`. |
| `--theme NAME` | Frontend theme baked into the image. Default: `frontend/theme.config.json`, then `standard`. Unknown names are rejected. |
| `--port N` | **Host** port (default: next free one; the container always listens on 3000). |
| `--bind IP` | Host address to publish on (default `127.0.0.1`; use `0.0.0.0` to expose directly). |
| `--workers N`, `--signup 0\|1`, `--title`, `--description`, `--contact`, `--rules`, `--categories`, `--banner`, `--admin-secret` | Same as for `create`. |
| `--db-name`, `--db-user`, `--db-pass` | Database naming; the password is random unless given. |
| `--up` | Run `docker compose up -d --build` when done. |
| `--force` | Replace an existing setup with **new secrets**. See the warnings in 8.8. |
| `--dry-run` | Show the plan and the masked env file; write nothing. |

### 5.2 `perl script/workers NAME`

Runs the transcode, delivery and poster workers and keeps them running. See [section 6](#6-background-workers).

| Option | Meaning |
|---|---|
| `--only transcode,delivery,poster` | Run only some workers. |
| `--verbose` | Pass `--verbose` to the workers. |

### 5.3 `perl script/migrate [NAME] [--status]`

Applies pending migrations from `migrations.sql`. `--status` shows the current and latest version and changes nothing. Without a name it uses the current environment.

### 5.4 `perl script/cleanup [NAME] [options]`

**Dry run by default**: it only reports what it would delete. Options:

| Option | Meaning |
|---|---|
| `--apply` | Really delete. There is no `--dry-run` flag; leaving out `--apply` is the dry run. |
| `--min-age-hours N` | Only touch files and folders older than N hours (default 24). |
| `--max-delete N` | Refuse to delete more than N files or folders (default 1000). |

See [Operations](#16-operations-and-maintenance).

### 5.5 `perl script/seed.pl`

Creates test users, videos, likes, comments, follows and notifications in bulk. Options: `--users N` (default 10000), `--password P` (default `1234pass`), `--reset` (truncate first). All seeded users share one RSA key, and actor URLs point at `http://localhost:3000`. It is for development performance testing only.

### 5.6 `script/fedivid`

The app entry point. Normally started by `instance run`. Directly: `perl script/fedivid daemon`, or any Mojolicious command (`routes`, `eval`, ...) with the instance variables set.

---

## 6. Background workers

`perl script/workers NAME` starts three processes and supervises them:

- **Live output.** Each line is shown with a `[name]` prefix.
- **Automatic restart.** A worker that exits is restarted after 2 seconds; if it keeps dying within a minute the wait doubles up to 60 seconds. A worker that ran a minute or more starts again at 2 seconds.
- **Clean shutdown.** Ctrl+C or SIGTERM stops every worker and its children (for example ffmpeg) by signalling each worker's whole process group; anything still alive after 15 seconds is killed.

All workers write a heartbeat row (table `worker_heartbeats`) so the admin page can show whether they are alive. In production the generated systemd unit `fedivid-NAME-workers` runs this supervisor.

### 6.1 Transcode worker (`transcode_worker.pl`)

1. At startup it puts videos stuck in `processing` for more than 30 minutes back to `pending` (and checks again every 5 minutes while idle).
2. It claims the oldest `pending` video (transaction, `FOR UPDATE SKIP LOCKED`), marks it `processing`.
3. It runs the transcoder: HLS playlists and segments plus `poster.jpg` in `UPLOAD_DIR/USER/hls/VIDEO_ID/`.
4. On success: `transcode_status = ready`, `hls_dir` set. On failure: `failed`.
5. Unless `FEDIVID_DISABLE_DELIVERY` is set, it finds the stored `Create` activity of that video in `outbox_activities` and queues one delivery per accepted follower inbox.

### 6.2 Delivery worker (`delivery_worker.pl`)

Sends queued activities to other servers.

1. Claims one due row from `deliveries` (`completed_at IS NULL`, `scheduled_at <= now`, `attempts < 5`) and pushes its `scheduled_at` 300 seconds forward. That is a **lease**: if the worker dies, the row becomes visible again after 5 minutes.
2. Loads the sender's private key. No key or invalid JSON: the row is closed with an explanation in `last_error`.
3. Calls `FediVid::Delivery::deliver`, which signs and POSTs the activity.
4. Success: `completed_at` set. Failure: `attempts + 1`, `last_error` saved, retry after `30 * 2^attempts` seconds (capped at one hour). After 5 attempts the row is closed as failed.

Failed deliveries are listed in the admin API (`/api/admin/failures`, `/api/admin/failure-rows`).

### 6.3 Poster worker (`poster_worker.pl`)

Remote videos arrive without a local thumbnail. For each `remote_videos` row with `poster_path IS NULL` the worker tries several URL patterns derived from the video's `object_id` (our own `.../hls/poster.jpg` layout, extension-stripped variants, PeerTube's `/preview.jpg`). Each candidate is checked by `URLGuard`, limited to 5 MB, must start with the JPEG signature, and is saved to `UPLOAD_DIR/remote-posters/ID.jpg`. The row is claimed first with `poster_path = ''` (meaning claimed or failed) and replaced by the real path on success.

---

## 7. The video pipeline

```
upload ──> videos row (pending) ──> transcode worker ──> ready ──> Create queued ──> delivery worker ──> followers
              │                          │
              │                          └─ failed (visible in admin)
              └─ Create activity stored in outbox_activities
```

1. **Upload.** `POST /users/:username/videos` (multipart). The size limit is 500 MiB (`max_request_size`). The original is stored under the upload folder; the row gets `transcode_status = pending` and an `activity_id` like `BASE/users/NAME/videos/FILE.mp4`. The matching `Create` activity is saved to `outbox_activities`.
2. **Transcode.** The worker produces `master.m3u8`, segments and `poster.jpg`. Progress is pushed to the owner's browser as a `video.status` WebSocket event.
3. **Playback.** The player uses HLS: `/users/NAME/videos/ID/hls/master.m3u8`. The original file is served by `/users/NAME/videos/FILENAME`.
4. **Federation.** After `ready`, one delivery per accepted follower is queued. Remote servers show the video with its HLS URL and poster.
5. **Editing and deleting.** Changes go through `PATCH`/`DELETE /api/users/:username/videos/:id` and are sent to followers as update or delete activities.

Statuses: `pending` → `processing` → `ready` or `failed`. A video is only listed with HLS and poster URLs when it is `ready`.

---

## 8. Production deployment

The path below assumes a Linux server with systemd, nginx and PostgreSQL. Replace `video` with your instance name and `video.example.org` with your domain.

### 8.1 Prepare the server

```bash
sudo adduser --system --group --home /srv/fedivid fedivid
sudo apt install postgresql nginx ffmpeg build-essential libssl-dev   # package names vary by distribution
```

Get the code to a place the `fedivid` user can read, for example `/opt/fedivid`, run `carton install --deployment` there, and build the frontend (`npm ci && npm run build` inside `frontend/`; choose the theme as described in [section 14](#14-frontend-and-themes)).

Point your DNS name at the server and open ports 80 and 443.

### 8.2 Create the instance

Run as the `fedivid` user so the env file and folders are owned correctly:

```bash
sudo -u fedivid perl script/instance create video --env prod \
    --domain video.example.org \
    --contact you@example.org \
    --user james \
    --workers 4 \
    --pg-admin-url postgresql://postgres:SECRET@localhost:5432/postgres
```

This writes `instances/video.env` (including the hypnotoad variables) and `instances/video.deploy/` (two systemd units and an nginx file) and prints the next commands. Choose the domain carefully: it becomes part of every user ID on the network.

### 8.3 Services and nginx

```bash
sudo cp instances/video.deploy/*.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now fedivid-video fedivid-video-workers

sudo cp instances/video.deploy/nginx-video.conf /etc/nginx/conf.d/
# get a certificate (for example with certbot) so the paths in the file exist, then:
sudo nginx -t && sudo systemctl reload nginx
```

The nginx file provides: HTTP to HTTPS redirect, TLS, `client_max_body_size 500m`, request streaming for uploads, WebSocket upgrade, and `X-Forwarded-Proto` (the app trusts it because `FEDIVID_PROXY=1`).

### 8.4 Check it

```bash
curl -s https://video.example.org/health
curl -s -H 'Accept: application/activity+json' https://video.example.org/actor
curl -s 'https://video.example.org/.well-known/webfinger?resource=acct:james@video.example.org'
```

All three must answer with JSON. Then search for your user from a Mastodon account.

### 8.5 Updating

```bash
git pull
carton install --deployment
(cd frontend && npm ci && npm run build)                # FV_THEME=geek npm run build for the geek theme
sudo -u fedivid perl script/migrate video --status      # what is pending?
# take a database backup, then:
sudo -u fedivid perl script/migrate video
sudo systemctl reload fedivid-video                      # hypnotoad zero-downtime restart
sudo systemctl restart fedivid-video-workers
```

### 8.6 Backups

Back up three things:

- the database: `pg_dump -Fc fedivid_video > video.dump`
- the upload folder (`/srv/fedivid/video/uploads`)
- the **instance key directory** and the env file. Losing the env file loses the session secret (everyone is logged out) and the admin token; losing a user's key in the database breaks their federation identity.

Test a restore at least once.

### 8.7 Production checklist

- `MOJO_MODE=production`, HTTPS, a real `FEDIVID_SESSION_SECRET` and `FEDIVID_ADMIN_SECRET` (the app refuses to start without them).
- Each instance has its own `FEDIVID_LISTEN` port and its own `FEDIVID_PID_FILE`.
- `FEDIVID_ALLOW_INSECURE_FETCH` and `FEDIVID_RATE_LIMIT_DISABLED` are **not** set.
- `instances/*.env` mode 600, readable only by the service user, not in git.
- PostgreSQL listens only on localhost (or a private network).
- Disk space monitored: videos and HLS output grow quickly.
- `cleanup` scheduled (see section 16).

### 8.8 Docker deployment

`perl script/instance docker NAME` generates everything needed to run one instance in containers, including its own PostgreSQL. It works for `--env dev` and `--env prod`.

```bash
perl script/instance docker video --env prod --domain video.example.org --theme geek
cd instances/video.docker
docker compose up -d --build
docker compose run --rm web perl script/instance user video james
docker compose logs -f
```

**What is generated** in `instances/NAME.docker/` (the folder is mode 700 because it holds secrets):

| File | Purpose |
|---|---|
| `docker-compose.yml` | Services `db`, `migrate`, `web`, `workers`; volumes `db` and `data`. |
| `Dockerfile` | Multi-stage build: Node builds the frontend with `FV_THEME`, then a Perl image with ffmpeg and carton holds the app. One image serves web, workers and migrations. |
| `Dockerfile.dockerignore` | Keeps `.git`, `instances`, `local`, `uploads`, `node_modules` and `t` out of the image. |
| `NAME.env` | The normal instance env file with container values: database host `db`, uploads in `/data/uploads`, keys in `/data/keys`, listening on `0.0.0.0:3000`. |
| `db.env` | Postgres user, password and database name. The postgres image creates the role and database itself, so `--pg-admin-url` is not needed. |

**How it starts:**

1. `db` becomes healthy (`pg_isready`).
2. `migrate` runs `perl script/migrate NAME` once and exits.
3. `web` (`perl script/instance run NAME`) and `workers` (`perl script/workers NAME`) start after `migrate` succeeded. `web` has a `/health` check.

The web service publishes `BIND:PORT:3000` (default `127.0.0.1`), so in production put nginx or Caddy with TLS in front and proxy to that port, as in section 8.3. Uploads, HLS output and the instance keys live in the `data` volume; the database lives in the `db` volume.

**Theme.** The theme is a build argument (`FV_THEME` in `docker-compose.yml`), so it is fixed in the image. To change it, edit that value and run `docker compose up -d --build`.

**Day-to-day commands** (run in `instances/NAME.docker/`):

| Task | Command |
|---|---|
| Update the app | `git pull`, then `docker compose up -d --build` (`migrate` runs again first) |
| Zero-downtime web restart | `docker compose exec web perl script/instance reload NAME` (production) |
| Create a user | `docker compose run --rm web perl script/instance user NAME USERNAME` |
| Run cleanup | `docker compose run --rm web perl script/cleanup NAME --apply` |
| Database backup | `docker compose exec db pg_dump -U DBUSER -Fc DBNAME > backup.dump` |
| Stop, keep data | `docker compose down` |
| Stop and **delete all data** | `docker compose down -v` |

**Warnings.**

- Do not rerun `perl script/instance docker NAME --force` against a running setup. It creates new secrets and a new database password, which will not match the existing `db` volume. Run `docker compose down -v` first (this deletes the data), or edit the compose file by hand.
- `NAME.env` is readable by every user inside its folder (mode 0644) so the container user can read it; the folder itself is mode 700. Do not loosen the folder permissions or commit the folder.
- Back up the `data` volume as well as the database; losing it loses the uploads and the instance key.
- The base images (`node`, `perl`, `postgres`) are pinned in the generated Dockerfile and compose file; change the tags there if you need other versions.

---

## 9. Database

The schema is `migrations.sql`: numbered blocks, each with `-- N up` and `-- N down`. `script/migrate` applies pending blocks; in development the app does so at startup. Never edit a block that has been applied anywhere; add a new one.

| Table | Purpose |
|---|---|
| `users` | Local accounts: username, bcrypt `password_hash`, `private_key_pem` and `public_key_pem` (the user's federation identity), `avatar_path`, `disabled_at`, and a session counter used to revoke sessions. |
| `activities` | Raw log of activities received in a user's inbox. |
| `outbox_activities` | Activities this instance published for a user (served at `/users/:u/outbox`, last 50). Unique `activity_id`. |
| `remote_actors` | Cache of fetched remote actor documents and public keys (24 hour TTL). |
| `followers` | Remote accounts following a local user (`remote_inbox`, `accepted`). |
| `following` | Remote accounts a local user follows. |
| `videos` | Local videos: file path, size, duration, dimensions, `transcode_status`, `hls_dir`, `tags`, `activity_id`. Tags have a GIN index. |
| `remote_videos` | Videos seen from followed remote accounts, with `poster_path` and `poster_url`. |
| `likes` | Remote likes on local videos (unique per video and actor). |
| `comments` | Comments on local and remote videos: `video_actor`, `author_actor`, `is_remote`. |
| `announces` | Boosts (Announce), local and remote. |
| `messages` | Direct messages between local and remote actors; `hidden_by_sender/recipient`; an insert trigger sends a `messages` notification. |
| `notifications` | Per-user notifications with `seen_at`. |
| `deliveries` | Outgoing activity queue (see 6.2). |
| `rate_limits` | Counters for rate limiting (`key`, `window_start`, `count`). |
| `worker_heartbeats` | Last-seen time and processed count per worker. |
| `mojo_migrations` | Migration bookkeeping (created by Mojo::Pg). |

Notes:

- Deleting a user cascades to their rows through foreign keys.
- Timestamps are `TIMESTAMPTZ`. Counts shown on cards (likes, comments) are computed per request.
- The `deliveries` table has partial indexes for pending rows and for recent failures, so the worker and the admin page stay fast.

---

## 10. HTTP API

All API routes live under `/api`. Unknown `/api/*` paths return JSON `404` (never the website). Responses are JSON unless stated.

### 10.1 Health and instance

| Method and path | Purpose |
|---|---|
| `GET /health` | Liveness: status, service name (`fedivid`), mode, domain. |
| `GET /api/instance` | Basic instance info. |
| `GET /api/instance/about` | Name, description, contact, rules, user and video counts (disabled users excluded), signup flag, six featured videos. |

### 10.2 Sessions and accounts

| Method and path | Purpose |
|---|---|
| `POST /api/sessions` | Log in. |
| `GET /api/sessions/me` | The logged-in user. |
| `DELETE /api/sessions` | Log out. |
| `POST /api/users` | Create a user (admin token header, or open signup when enabled). Without a valid token and with signup closed the answer is `403`. |
| `POST /api/users/:username/password` | Change password. JSON `current_password`, `new_password`. Only the account owner. Rate limited. On success all other sessions are revoked and a fresh one is issued. |
| `DELETE /api/users/:username` | Delete the account. |
| `GET /api/users/:username/profile` | Public profile. |
| `GET /api/users/:username/followers` | Followers list. |
| `POST/DELETE /api/users/:username/avatar`, `GET /users/:username/avatar` | Upload, remove, read the avatar. |
| `GET /api/remote-actors/*handle` | Look up a remote account (`user@host`). |

### 10.3 Videos

| Method and path | Purpose |
|---|---|
| `GET /api/users/:username/videos` | A user's videos. |
| `GET /api/users/:username/videos/:id` | One video. |
| `PATCH /api/users/:username/videos/:id` | Edit title, description, tags (owner). |
| `DELETE /api/users/:username/videos/:id` | Delete (owner). |
| `POST/DELETE /api/users/:username/videos/:id/like`, `GET .../like` | Like, unlike, like status. |
| `GET /api/users/:username/timeline` | Home timeline (own and followed). Auth required. Cursor pagination. |
| `GET /api/timeline/local` | Public local timeline; optional `tag`, `cursor`, `limit`. |
| `GET /api/timeline/federated` | Local plus remote videos from followed servers. |
| `GET /api/remote-videos/:id` | A remote video. |
| `GET /remote-posters/:id.jpg` | Locally cached remote thumbnail. |
| `POST /users/:username/videos` | Upload (multipart). |
| `GET /users/:username/videos/:id/hls/*file` | HLS playlist and segments. |
| `GET /users/:username/videos/*filename` | The original file. |

Timelines return `{ totalItems, nextCursor, items }`; pass `nextCursor` back as `cursor`. The cursor is `published_at,id`. `limit` defaults to 50, maximum 100.

### 10.4 Social

| Method and path | Purpose |
|---|---|
| `GET/POST/DELETE /api/users/:username/following` | List, follow, unfollow. |
| `GET/POST /api/users/:username/announces`, `DELETE .../announces/:id` or by object | Boosts. |
| `GET/POST /api/users/:username/videos/:id/comments`, `DELETE .../:comment_id` | Comments on local videos. |
| `GET/POST /api/remote-videos/:id/comments`, `DELETE .../:comment_id` | Comments on remote videos. |
| `GET /api/users/:username/notifications`, `POST .../notifications/seen` | Notifications. |
| `GET /api/search` | Search. |

### 10.5 Messages

| Method and path | Purpose |
|---|---|
| `POST /api/messages` | Send a direct message (local or remote recipient). |
| `GET /api/messages/inbox` | Inbox. |
| `GET /api/messages/conversations` | Conversation list with unread counts. |
| `GET /api/messages/thread/:username` | One conversation. |
| `POST /api/messages/thread/:username/read` | Mark read. |
| `DELETE /api/messages/thread/:username`, `DELETE /api/messages/:id` | Hide a conversation or message for yourself. |

### 10.6 Admin (token required)

Send `X-Admin-Token: <FEDIVID_ADMIN_SECRET>`.

| Path | Purpose |
|---|---|
| `GET /api/admin/users`, `DELETE /api/admin/users/:username` | List and delete users. |
| `POST /api/admin/users/:username/disable` and `/enable` | Disable (hidden, cannot log in) or restore. |
| `GET /api/admin/health`, `/api/admin/workers` | Health and worker heartbeats. |
| `GET /api/admin/tables`, `/api/admin/table/:name` | Read-only table browser. |
| `GET /api/admin/failures`, `/api/admin/failure-rows` | Failed deliveries. |

### 10.7 Feeds and the website

`GET /feed.xml` (instance RSS), `GET /users/:username/feed.xml` (per user). Every other path is served by the single-page app: existing files from `frontend/dist`, otherwise `index.html` (sent with no-cache headers because the asset names change on every build).

### 10.8 WebSocket

`GET /api/ws` and `/api/ws/messages`. See [section 13](#13-realtime-websocket).

---

## 11. Federation in depth

### 11.1 Identities

| Thing | URL |
|---|---|
| A user | `BASE/users/NAME` (type `Person`) |
| Its inbox, outbox | `BASE/users/NAME/inbox`, `.../outbox` |
| Followers, following | `BASE/users/NAME/followers`, `.../following` |
| Its key | `BASE/users/NAME#main-key` |
| The instance actor | `BASE/actor` (type `Application`, key `BASE/actor#main-key`) |

`GET /users/NAME` returns the actor JSON for federation clients (`Accept: application/activity+json` or `*/*`), and the website when the client explicitly prefers HTML.

### 11.2 WebFinger

`GET /.well-known/webfinger?resource=acct:NAME@DOMAIN` returns a JRD pointing to the actor URL. It also accepts an actor URL as the resource, matches names case-insensitively, hides disabled users, and answers for the instance actor (`acct:DOMAIN@DOMAIN` points to `BASE/actor`). That last one is what lets other servers accept the instance actor's signatures.

To find a remote account (`user@host`), the app asks that host's WebFinger endpoint, then fetches the actor URL it returns.

### 11.3 HTTP signatures

Every POST between servers carries a signature so the receiver knows who sent it and that the body was not changed.

**Signing (outgoing).** `Signature::sign_request` sets:

- `Date` (current time)
- `Host`
- `Digest: SHA-256=<base64 of the body>` (only when there is a body)
- `Signature: keyId="...",algorithm="rsa-sha256",headers="(request-target) host date [digest]",signature="..."`, and also the same value as `Authorization: Signature ...` for older code.

The signed text is the listed headers, one per line (`(request-target): post /users/alice/inbox`, `host: ...`, ...), signed with RSA-SHA256.

**Verifying (incoming).** `Actor::inbox` does the following in order:

1. 404 if the target user does not exist.
2. Rate limit per IP (60 requests per 60 seconds per IP, unless disabled).
3. Read the `keyId` from the signature (`Signature` header, or `Authorization: Signature`). Missing: `401 missing_signature`.
4. Fetch the actor behind the key (cache first): `cannot_fetch_actor` on failure.
5. Verify the signature against the actor's public key: `invalid_signature` on failure. The verifier requires `(request-target)` and `date` to be signed, requires `digest` to be signed when there is a body, and rejects a `Date` more than 15 minutes off.
6. Verify the `Digest` header matches the body: `invalid_digest`.
7. Require `body.actor` to equal the actor that owns the key: `actor_mismatch`. This stops a valid key holder from impersonating someone else.
8. Store the raw activity in `activities` and hand it to `ActivityHandler`.
9. Answer `202 {"status":"accepted"}`. A rejected activity is logged but still gets `202`.

### 11.4 Fetching remote actors (`RemoteActor`)

- Cached in `remote_actors` for 24 hours (5 minutes when a refresh is requested).
- The fetched document's `id` must equal the URL it was fetched from, and it must contain a public key. A cache entry whose ID does not match is thrown away.
- Responses are limited to 1 MiB; the network request goes through `URLGuard` (below).
- When the instance key exists, the request is **signed** as the instance actor. Some servers (Mastodon with authorized fetch, GoToSocial) answer only signed requests, so unsigned fetching would silently fail against them. Without a configured key the fetch is sent unsigned.

### 11.5 What happens when something arrives

`ActivityHandler` reacts to the activity type. In short:

| Activity | Effect |
|---|---|
| `Follow` of a local user | A `followers` row (accepted) and a queued `Accept` back to the follower's inbox. A notification is created. |
| `Accept` of our `Follow` | The matching `following` row becomes accepted. |
| `Like` of a local video | A `likes` row and a notification. |
| `Create` of a note replying to a video | A `comments` row (remote), with the video actor recorded so counts include remote comments. |
| `Create` of a video from someone we follow | A `remote_videos` row (the poster worker fetches its thumbnail). |
| `Update` of a remote video | Title and description of the stored `remote_videos` row are replaced (only when the sender owns it). |
| `Announce` | An `announces` row and a notification. |
| Direct message | A `messages` row with `is_remote`. |
| `Delete` | Removes the matching object, only when the sender is its author. |

A queued `Accept` appears in `deliveries`, **not** in the public outbox, because accepts are not public content.

### 11.6 Sending (`Delivery`, the deliveries queue)

Any action that must reach another server inserts a row into `deliveries` (`DeliveryQueue::enqueue`). The delivery worker signs with the **sender's** user key (`BASE/users/NAME#main-key`) and POSTs. Retries and the lease are described in 6.2.

### 11.7 Outbound request safety (`URLGuard`)

Every fetch to a URL that a remote party controls (actors, WebFinger, posters) goes through `check_url`. It refuses non-HTTPS URLs and private, loopback and link-local addresses unless `FEDIVID_ALLOW_INSECURE_FETCH=1`. This prevents server-side request forgery. The shared HTTP client also identifies itself (`FediVid/0.1 (+BASE_URL)`), uses a 5 second connect and 20 second request timeout, and caps response size at 5 MiB. It does not follow redirects.

---

## 12. Security model

| Area | What is done |
|---|---|
| Passwords | bcrypt, cost 12. Characters above U+00FF are UTF-8 encoded before hashing so emoji and CJK passwords work; plain Latin-1 passwords hash exactly as before. Unknown usernames get a dummy hash check so timing does not reveal which accounts exist. |
| Sessions | Signed cookie sessions, signed with `FEDIVID_SESSION_SECRET`. `Secure` on HTTPS, `SameSite=Lax`. A per-user session counter lets the server revoke every older session (used by password change). The app refuses to start in production without the session and admin secrets. |
| Admin | One secret token (`X-Admin-Token`), set per instance. |
| Rate limiting | Database counters per key (login, password change, inbox per IP). |
| Federation input | Signature, digest, date window, actor ownership, response size and URL checks before anything is stored. |
| Federation output | Private addresses and plain HTTP blocked outside development. |
| WebSocket | Origin must be the site (or listed in `FEDIVID_WS_ALLOWED_ORIGINS`); at most 10 connections per user per process. |
| Uploads | 500 MiB request limit; files are validated by `ffprobe` before transcoding; HLS paths are read through a fixed route (no directory listing). |
| Files and keys | `instances/*.env` and private keys are mode 600/700. The users' private keys are in the database: protect and back up the database accordingly. |
| Disabled users | Excluded from timelines, counts, WebFinger and the public lists. |
| Error pages | Detailed exception pages only in development. |

What this does **not** do: it is not a content-moderation system (no reports queue, no domain blocks), and there is no built-in email.

---

## 13. Realtime (WebSocket)

Browsers open `/api/ws`. The server checks the origin, authenticates with the session, then sends `{"type":"hello"}`.

The app keeps one PostgreSQL `LISTEN` connection per process and listens to three channels:

| Channel | Pushed event |
|---|---|
| `messages` (sent by a database trigger on insert) | `{type:"message", id, sender, body, created_at}` to the recipient |
| `video_status` | `{type:"video.status", video_id, username, transcode_status}` to the owner |
| `notifications` | `{type:"notification", id}` to the user |

The client may send `{"type":"ping"}`, which is answered with `{"type":"pong"}`. The inactivity timeout is 120 seconds, so clients should ping regularly. Because hypnotoad runs several processes, every process receives each NOTIFY and delivers it to the sockets it holds.

---

## 14. Frontend and themes

### 14.1 Overview

- Vue 3 single-page app in `frontend/`, styled with Tailwind CSS v4; `npm run build` produces `frontend/dist`, which the Perl app serves.
- Large numbers are formatted by `src/utils/format.js`: `fmtCount` for likes and boosts (K/M), `fmtBadge` for unread badges (shows `99+` above 99).
- The video card (`VideoPreviewCard.vue`) keeps like state from the server's `liked` flag, updates counts optimistically and rolls back if the request fails. It looks up the session only when the user acts.
- Avatars fall back to initials when `has_avatar` is false.
- The poster image falls back to a play icon if it fails to load.
- Remote users appear as `@user@host` and link to `/remote/user@host`; local users link to `/users/name`.
- The top bar (`App.vue`) refreshes the session only when it can have changed (no session yet, or after leaving the login page); expiry is also detected through the realtime `unauthorized` event. The user menu closes on navigation, on outside click and on Escape, and the bottom navigation on mobile is also shown to signed-out visitors.

### 14.2 Design tokens and light/dark mode

`src/style.css` defines every color once as a CSS variable (`--fv-page`, `--fv-surface`, `--fv-elevated`, `--fv-hover`, `--fv-line`, `--fv-ink`, `--fv-brand`, ...). Dark values are the default; `html:not(.dark)` swaps them for light mode, so components should use the variables (or the matching Tailwind utilities such as `bg-surface`, `text-ink`, `border-line`) instead of hardcoded colors. The dark/light toggle in the top bar works in every theme.

Helper classes available to all pages: `.btn`, `.btn-primary`, `.btn-ghost`, `.btn-danger`, `.btn-sm`, `.card`, `.card-lift`, `.badge` (+ `-success`, `-warning`, `-danger`, `-accent`), `.empty`, `.loading`, `.skeleton`, `.muted`, `.mono`, `.error`, `.stack`, `.row`, `.row-between`, `.sr-only`.

### 14.3 Choosing a theme at build time

Two themes exist:

| Theme | Look |
|---|---|
| `standard` | The default violet design. |
| `geek` | Terminal style: monospace font, phosphor green on near-black (dark) or paper and dark green ink (light), sharp corners, `~/name_` blinking cursor in the brand, markdown-style headings, `[tag]` badges, optional scanlines. |

The theme is chosen when the frontend is built; only the chosen theme's CSS ends up in `frontend/dist`. Order of precedence:

1. The `FV_THEME` environment variable (shell or `frontend/.env.local`).
2. `frontend/theme.config.json`.
3. `standard`.

```json
{
  "theme": "geek"
}
```

```bash
cd frontend
npm run build                    # uses theme.config.json
FV_THEME=geek npm run build      # one-off override
FV_THEME=geek npm run dev        # preview with hot reload (restart after changing the setting)
```

An unknown theme name stops the build with an error that lists the valid names. In Docker the theme is passed with `instance docker NAME --theme NAME` and baked into the image (see 8.8). The built page carries `<html data-theme="...">`, so CSS and scripts can react to the theme.

`src/main.js` loads the theme after the base styles:

```js
import './style.css'
import '@theme'
```

`@theme` is an alias set in `vite.config.js` that points to `src/themes/<theme>.css`.

**Adding a theme:** create `src/themes/<name>.css` (override the `--fv-*` variables for dark and light, then add details) and add the name to the `THEMES` list in `vite.config.js`. A build contains one theme, so all instances that share one `frontend/dist` share its theme.

### 14.4 Development server

`npm run dev` serves the app on port 5173 and proxies `/api` (with WebSocket), `/users` and `/.well-known` to `VITE_BACKEND_URL` (default `http://localhost:3000`). Add `http://localhost:5173` to `FEDIVID_WS_ALLOWED_ORIGINS` in the instance env file so the WebSocket is accepted.

---

## 15. Testing

```bash
FEDIVID_DATABASE_URL=postgresql://fedivid:fedivid@localhost:5432/fedivid_test \
    carton exec -- prove -lr t/
```

(`carton exec` is optional when `local/` is in place; `prove -lr t/` alone also works with the URL set.) Run one file with `prove -lr t/12_keys.t`.

- Use a **separate test database**; the helper `t/lib/TestDB.pm` (`setup_test_db`) prepares it.
- Because the app is configured from the environment only, `t/lib/TestDB.pm` sets test defaults at load time (`MOJO_MODE`, `FEDIVID_ADMIN_SECRET=test-admin-token`, `FEDIVID_SESSION_SECRET`, `FEDIVID_SCHEME`, `FEDIVID_DOMAIN`, `FEDIVID_BASE_URL=http://localhost:3000`, `FEDIVID_ALLOW_SIGNUP`, `FEDIVID_KNOWN_INSTANCES`) using `//=`, so a value you set yourself still wins. Every test must `use TestDB`; a test that boots the app without it will get `403` from admin routes.
- Tests use `Test::Mojo`. Set `FEDIVID_RATE_LIMIT_DISABLED=1` inside a test where needed.
- Outbound HTTP is replaced by a fake user agent (`$t->app->ua(FakeUA->new)`) so nothing reaches the network.
- To test signed inbox requests, build the request with an **absolute URL** before calling `sign_request` (the signature covers the `Host` header, which must already be known):

```perl
my $url = $t->ua->server->url->clone->path('/users/alice/inbox');
my $tx  = $t->ua->build_tx(POST => $url);
$tx->req->body($json);
sign_request($tx->req, $key_id, $private_pem);
$t->ua->start($tx);
```

- Activities that cause outgoing traffic are **queued**, so assert on the `deliveries` table (inbox URL, activity type, attempts) rather than expecting an immediate request.
- The cleanup test (`t/47_cleanup.t`) runs `script/cleanup` as a child process. The script is a dry run unless `--apply` is given and only touches files and folders older than 24 hours, so the test backdates its artifacts with `utime` (two days) before running it.

---

## 16. Operations and maintenance

### Logs and health

- Web: journald (`journalctl -u fedivid-video -f`) in production; the terminal in development.
- Workers: `journalctl -u fedivid-video-workers -f`; lines carry `[transcode]`, `[delivery]`, `[poster]` prefixes.
- `GET /health` for monitoring. `GET /api/admin/workers` shows worker heartbeats; a stale heartbeat means a worker is stuck or dead.

### Cleanup

```bash
perl script/cleanup video              # dry run: shows what would be deleted
perl script/cleanup video --apply      # delete
```

It removes completed deliveries older than 7 days, rate-limit rows older than an hour, seen notifications older than 30 days, remote actors not refreshed in 30 days, and orphaned files and HLS folders older than 24 hours (`--min-age-hours`). Safeguards: it keeps avatars, originals and remote posters that the database references, never touches the HLS folder of a video that still has a row, skips file cleanup if the stored paths do not match the upload folder, and refuses to delete more than 1000 items without `--max-delete`.

Schedule it weekly (cron or a systemd timer) after you have read a dry run once.

### Disk

HLS output multiplies storage per video. Watch the upload folder and consider a separate volume.

### Key rotation

A user's actor key rotation is handled by refetching: servers that fail to verify a signature refresh the actor document once and retry. To rotate the instance actor key, stop the services, delete `instance_private.pem` and `instance_public.pem` in the key directory, start again (new keys are generated), and expect remote caches to refresh within a day.

### Disabling a user

`POST /api/admin/users/NAME/disable` hides the user everywhere and blocks login without deleting data; `/enable` restores them.

---

## 17. Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `FEDIVID_DATABASE_URL is not set` | The app is configured only from the environment. Start it through `script/instance run NAME`, or export the variables from the instance env file. |
| `FEDIVID_SESSION_SECRET is required in production` / `FEDIVID_ADMIN_SECRET is required in production` | Set them in the instance env file (`instance create` generates both). |
| Test: `POST /api/users` returns `403` | The admin secret is not set in the test environment. Make sure the test does `use TestDB` (it sets `FEDIVID_ADMIN_SECRET=test-admin-token`). |
| `"X" is not exported by the FediVid::Signature module` | A file expects a newer `Signature.pm`. Deploy the matching version; it must export `sign_request`, `verify_request`, `verify_digest`, `signature_key_id`. |
| `Statement unlikely to be reached ... exec()` | A Perl warning: code follows an `exec`. Write `exec(@cmd) or do { warn ...; POSIX::_exit(127) };`. |
| Test: signed request returns `401` and `invalid_signature` | The request was signed with a relative URL, so the `Host` header was empty at signing time. Sign an absolute URL. |
| Test: outbox is empty after a Follow | By design: the `Accept` is queued in `deliveries`, not published in the outbox. |
| `Unknown option: dry-run` from `cleanup` | There is no such flag. `cleanup` is a dry run by default; add `--apply` to delete. |
| `cleanup` finds nothing to delete | It only touches files and folders older than 24 hours (`--min-age-hours`). |
| Everyone logged out after an update | `FEDIVID_SESSION_SECRET` changed, or the env file was regenerated with `--force`. |
| Two production instances fight over the server | They share a port or a PID file. Give each its own `FEDIVID_LISTEN` and `FEDIVID_PID_FILE`. |
| `Unknown theme "x"` when building the frontend | Use `standard` or `geek` in `theme.config.json` or `FV_THEME`. |
| Light mode looks half dark | A component still uses hardcoded dark colors. Switch it to the `--fv-*` variables or the matching Tailwind utilities. |
| Remote servers cannot find or follow your users | Domain/scheme mismatch (`FEDIVID_DOMAIN`, `FEDIVID_BASE_URL`), TLS not valid, or `/.well-known/webfinger` blocked by the proxy. Test the three `curl` commands in 8.4 from outside. |
| Mastodon shows your users but no videos or comments | Deliveries failing: check `/api/admin/failures` and the delivery worker log. A server that is down is retried 5 times over several minutes only. |
| Videos stay `pending` | The transcode worker is not running. Start `perl script/workers NAME` or check the service. |
| Videos end `failed` | Run the worker with `--verbose`; check ffmpeg is installed and the file is a valid video. |
| `Could not create the database` | The Postgres admin connection failed. Pass `--pg-admin-url`, or run the printed SQL by hand and use `--no-db --force`. |
| `instances/NAME.env: ignored (not KEY=value)` | A line in the env file is malformed (for example pasted markdown). Remove it. |
| morbo restarts on every upload | Only happens when something other than `instance run` starts morbo with the default watch directory. Use `perl script/instance run NAME`. |
| WebSocket closes with 4403 / 4401 | Origin not allowed (set `FEDIVID_WS_ALLOWED_ORIGINS` for dev servers) or not logged in. |
| Docker: build fails at `carton install --deployment` | `cpanfile.snapshot` is missing or out of date. Run `carton install` locally, commit the snapshot and rebuild. |
| Docker: build fails at `npm ci` | `frontend/package-lock.json` is missing or does not match `package.json`. |
| Docker: `web` cannot connect to the database after `--force` | The new password does not match the existing `db` volume. Run `docker compose down -v` (deletes data) and start again. |
| Docker: the site opens but shows the old theme | The theme is baked into the image. Edit `FV_THEME` in `docker-compose.yml` and run `docker compose up -d --build`. |
| Docker: `Permission denied` reading the env file | The `NAME.docker/` folder or its files had their permissions changed. Keep the folder 700 and the files 644. |
| Docker: `web` restarts with "Hypnotoad server already running" | The PID file survived in the container's filesystem. The generated compose file puts `/tmp` on a tmpfs to prevent this; keep the `tmpfs` entry. |

---

## 18. Known limitations

- Deliveries give up after 5 attempts (about 8 minutes of retrying). A remote server that is down longer loses the delivery. A longer schedule is recommended before wide federation.
- `410 Gone` from a remote inbox is treated like any other failure rather than ending delivery and removing the follower.
- Signed fetches cover actor lookups. Other remote fetches (remote objects, the poster worker) are sent unsigned, so servers that require signed GETs for everything may refuse them.
- No moderation tooling (reports, domain blocks) and no email.
- The remote poster worker guesses thumbnail URLs from conventions; remotes that use other layouts show a placeholder.
- Redis is accepted in configuration but not used by the features described here.
- The frontend theme is fixed per build, not per instance or per user.
- A generated Docker setup is one instance per Compose project (its own database, volumes and port). Several instances need several `docker` runs.
- Pages with their own hardcoded colors do not follow the light/dark and theme variables until they are moved to the `--fv-*` tokens.

---

## 19. Glossary

| Term | Meaning |
|---|---|
| ActivityPub | The W3C protocol servers use to exchange activities (follow, like, create, ...). |
| Actor | An account on the network, identified by a URL, with an inbox, an outbox and a public key. |
| Inbox / outbox | Where an actor receives activities / the list of what it published. |
| Activity | A JSON message such as `Follow`, `Like`, `Create`, `Accept`, `Announce`. |
| Instance actor | A server-level account (`/actor`) that signs the server's own requests. |
| WebFinger | A lookup that turns `user@host` into an actor URL. |
| HTTP signature | A header proving who sent a request and that it was not altered. |
| Authorized fetch | A server setting that answers GET requests only when they are signed. |
| HLS | HTTP Live Streaming: a playlist plus small video segments, played by the browser in adaptive quality. |
| Lease | A temporary claim on a queue row that expires if the worker dies. |
| Hypnotoad / morbo | Mojolicious production server / development server with auto-reload. |
| Boost | Sharing someone else's video to your followers (`Announce`). |
| Design token | A named CSS variable (`--fv-*`) for a color or shadow that changes with light/dark mode and theme. |
