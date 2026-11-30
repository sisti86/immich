# Resumable chunked uploads (unofficial fork)

This branch adds chunked, resumable uploads to Immich so that large videos can be backed up through reverse
proxies that limit the request body size, such as Cloudflare's free plan (100 MB per request).

It is **not** an official Immich release. It is based on Immich **v3.4.2** plus the server implementation from
the still unmerged upstream pull request [immich-app/immich#22385](https://github.com/immich-app/immich/pull/22385)
(by mertalev), with additional fixes and an Android client on top. Use it at your own risk and keep backups.

## What it does

- The server implements the IETF resumable upload protocol (RUFH) at `/api/upload`.
- The server advertises a maximum request size through the `Upload-Limit` header
  (`max-append-size`, default **50 MiB**).
- The Android app checks whether the server supports resumable uploads. If it does, the app sends each file in
  chunks smaller than that limit. After a network interruption it asks the server how much was received and
  continues from there, instead of starting over.
- Older servers, the web UI, the CLI and the iOS app keep using the regular upload endpoint. Through Cloudflare
  they are still limited to 100 MB per file.

## Changes compared to upstream PR #22385

The server code from the PR was ported to v3.4.2 and then fixed. Every fix has tests that fail on the original PR
code:

| Problem in the PR                                                                       | Effect                                                                                                                                                                                                                       |
| --------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Appends were not bounded by the declared upload length when `Upload-Length` was omitted | Quota bypass and unbounded disk usage, including from shared links                                                                                                                                                           |
| A regular upload that superseded an incomplete one wrote to a new, untracked path       | Asset marked complete while pointing to the truncated file                                                                                                                                                                   |
| Length consistency was checked after creating the asset                                 | Orphaned partial assets and wrongly charged quota                                                                                                                                                                            |
| The stale upload cleanup compared checksums by reference                                | Fully uploaded files were deleted instead of completed                                                                                                                                                                       |
| Partial assets were included in sync, access checks, search and duplicate detection     | The mobile app considered unfinished uploads as backed up ("free up space" could delete the only complete copy); trash + restore produced permanent truncated assets; the CLI `--delete-duplicates` could delete local files |
| Non-ASCII filenames (RFC 9651 display strings) were rejected                            | Files such as `città.jpg` could not be uploaded                                                                                                                                                                              |
| A `104` interim response was sent even for empty creation requests                      | HTTP clients without 1xx support treated it as the final response                                                                                                                                                            |

The resumable upload routes are also not available through shared links in this fork.

## Server installation

1. **Back up your database first.** See [Backup and restore](https://docs.immich.app/administration/backup-and-restore).
2. Replace the `immich-server` image in your `docker-compose.yml` with an image built from this branch.
   Keep the machine learning image and every other service unchanged.
3. Start the stack. A migration adds the `partial` value to the asset status enum.
4. Optional: change the chunk size in the admin configuration under `backup.upload.maxChunkSizeMiB`, using the
   [config file](https://docs.immich.app/install/config-file) or the system config API. `0` disables the limit.
   The default of 50 MiB works behind Cloudflare.

Incomplete uploads older than `backup.upload.maxAgeHours` (default 72) are removed by the nightly
"Remove stale uploads" task.

## Android app

Install the APK built from this branch. It is signed with a different key than the Play Store / F-Droid app, so
the official app has to be uninstalled first. The app re-creates its local state on the next sync, and assets that
are already on the server are not uploaded again.

## Going back to the official Immich

The migration of this fork is not part of official Immich. An official server refuses to start on a database
that contains an unknown migration. To switch back:

1. Make sure no uploads are in progress.
2. Run, in the database container (`docker exec -it immich_postgres psql -U postgres -d immich`):

   ```sql
   DELETE FROM asset WHERE status = 'partial';
   DELETE FROM kysely_migrations WHERE name = '1790289252000-AddPartialAssetStatus';
   ```

3. Start the official image, then run the "Sync quota usage" nightly task, or wait for it to run.

PostgreSQL cannot remove the `partial` enum value. Upstream's PR adds it with `IF NOT EXISTS`, so it is
compatible with a future official implementation.

This fork also lets the migration runner apply migrations out of order. Without that, the fork migration could not
be applied to databases already migrated by v3.4.2, or by later upstream releases.
