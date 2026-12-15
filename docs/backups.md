# Backups

The live database is backed up every night at 02:00 Manila time by
`.github/workflows/backup.yml`. Each backup is a `pg_dump` of the `public`,
`private`, `auth` and `storage` schemas, checked to be readable, encrypted
with [age](https://age-encryption.org), and kept as a workflow artifact for
30 days.

The repository is public, so backups are only ever stored encrypted. The
public key they are encrypted to is `supabase/backup-recipient.txt`. The
private key that opens them is **not** in this repository: it is on the
owner's Mac at `~/.config/health-platform/backup-key.txt` and should also be
kept in a password manager. Lose it and every backup is unreadable.

The files in Storage (x-rays, photos, documents) are backed up by a second
job in the same workflow: `scripts/backup-storage.sh` lists every bucket,
downloads every object with the service role key, and the job tars them as
`<bucket>/<path>`, encrypts the tar to the same age key, and keeps it as a
separate artifact (`health-platform-storage-<time>`) for 30 days. If its
secrets are not set the job is skipped with a warning and only the database
is backed up.

## Setting it up

Once, add the database connection as a repository secret. Use the **session
pooler** string from the Supabase dashboard (Connect → Session pooler); the
direct host is IPv6-only and GitHub's runners cannot reach it.

```bash
gh secret set DATABASE_URL -R kdgbduyu28/health-platform-be
```

For the Storage files, add the project URL and the service role key
(Dashboard → Project Settings → API keys → `service_role`). The key bypasses
row-level security, so keep it nowhere but this secret:

```bash
gh secret set SUPABASE_URL -R kdgbduyu28/health-platform-be   # https://<ref>.supabase.co
gh secret set SUPABASE_SERVICE_ROLE_KEY -R kdgbduyu28/health-platform-be
```

Then run the workflow once by hand (Actions → Database backup → Run
workflow) and check it goes green.

GitHub emails the repository owner when a scheduled run fails.

## Restoring

1. Download the backup you want (Actions → Database backup → a run →
   Artifacts) and unzip it, giving `health-platform-<time>.dump.age`.
2. Decrypt it:

   ```bash
   age --decrypt -i ~/.config/health-platform/backup-key.txt \
     -o health-platform.dump health-platform-<time>.dump.age
   ```

3. Look before restoring anything:

   ```bash
   pg_restore --list health-platform.dump | less
   ```

4. Restore. Into a fresh Supabase project (the safe choice: the live one is
   left alone until you have checked the restored copy), apply this
   repository's migrations first, then the data:

   ```bash
   pg_restore --data-only --no-owner --disable-triggers \
     --schema=public --schema=private \
     -d "<new project's connection string>" health-platform.dump
   ```

   Expect a duplicate-key error for `clinic_types`: the migrations already
   fill that lookup table with the same rows, so it is harmless. Any other
   error is not.

   The `auth` schema holds the accounts (and their password hashes);
   restore its `users` and `identities` tables the same way with
   `--schema=auth --table=users --table=identities`, before the `public`
   data, so the profiles find their accounts.

   To pull back a single table (a clinic's appointments deleted by mistake,
   say), restore into a scratch database and copy the rows you need across,
   rather than restoring over the live data.

5. Storage files: download the `health-platform-storage-<time>` artifact,
   decrypt and unpack it:

   ```bash
   age --decrypt -i ~/.config/health-platform/backup-key.txt \
     -o storage.tar health-platform-storage-<time>.tar.age
   mkdir storage && tar -C storage -xf storage.tar
   ```

   Each top-level folder is a bucket. Create the buckets in the new project
   (the migrations do this), then upload each folder back, for example
   with the Supabase CLI against the linked project:

   ```bash
   supabase storage cp -r --experimental storage/<bucket> ss:///<bucket>
   ```

   The `storage.objects` rows in the dump are not needed for this: the
   upload creates them.

6. Delete the decrypted `.dump` file when you are done: it holds every
   patient's records in the clear. The same goes for `storage.tar` and the
   unpacked `storage` folder.
