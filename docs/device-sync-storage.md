# Measuring device sync storage

Use a synthetic, idle database opened read-only. These queries report only
aggregate byte counts. They require no keys and create no tables. They can
still scan large blobs and hold a WAL snapshot, so keep them off the poll,
launch and UI paths.

```sql
PRAGMA page_size;
PRAGMA page_count;
PRAGMA freelist_count;

SELECT phase, collection, count(*) AS rows,
       sum(length(body)) AS envelope_bytes,
       sum(coalesce(length(payload), 0)) AS decoded_bytes
FROM records GROUP BY phase, collection;

SELECT a.collection, count(*) AS matching_pairs,
       sum(length(a.body) + coalesce(length(a.payload), 0)) AS shared_bytes
FROM records AS a JOIN records AS b
  ON b.phase = 1 AND b.collection = a.collection AND b.owner = a.owner
 AND b.bucket = a.bucket AND b.key = a.key
WHERE a.phase = 0 AND a.dirty = 0
  AND a.head = b.head AND a.generation = b.generation
  AND a.digest_entry = b.digest_entry
  AND a.body = b.body AND a.payload IS b.payload
GROUP BY a.collection;
```

The last sum estimates bytes a shared immutable blob could avoid today.
It omits reference overhead, indexes, SQLite page layout and WAL space.
Free pages are reusable. Only a rebuild can reliably return them to the
filesystem in a database without auto-vacuum.

Keep separate staged (0), visible (1) and writer (2) references. Staging
can advance across pages and incomplete heads while readers retain the
last complete snapshot. A future migration could share identical bytes,
detach on changes including payload rereads, and collect orphaned blobs
transactionally. Test interrupted drains, rollback, base resets, locked
keys and downgrade with the old store intact before enabling it.

A null payload already has meaning for unreadable records. Rebuilding
payloads requires the right key generation and decoder, and some readers
query decoded JSON directly. Preserve those semantics before considering
lazy decoding. Never vacuum automatically on reconnect. Measure free
pages first and budget space for a second database and journal during
offline maintenance.
