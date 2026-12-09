# Device sync library collection

`library` is a growing collection in protocol v2. A full device writes
only its own records. Receivers use records from verified visible heads and
apply shared decisions with local filesystem and settings guards. All library writes use the v2
record envelope with zlib compression (RFC 1950). The v2 record and commit
size limits also apply.

## Records

Each payload is an object with integer `v: 1`, `kind`, and `id`. The
record identifier passed to the v2 owner-key function is exactly `id`.
Unknown versions and kinds are ignored. SHA-256 values are lowercase
64-character hexadecimal strings. Bundle chunks and instruction text use
padded RFC 4648 base64.

| Identifier | Kind | Additional fields |
| --- | --- | --- |
| `skill/<name>` | `skill` | Revision fields, `size` in archive bytes, `parts` (number of chunks), and optional `modified_at` (UTC epoch seconds of the newest shared file). |
| `skill/<name>/part/<hash>/<index>` | `skill_part` | `data`, with a zero-based decimal index in the identifier. |
| `skill/<name>` | `skill` | `removed: true` in place of the manifest fields. A reader with an eligible local copy offers a removal decision. |
| `instructions` | `instructions` | Revision fields and `text` (UTF-8 bytes). |
| `settings` | `settings` | `values`, keyed by the allowlisted setting. Each entry contains `value` and revision fields. |

### Revisions and conflict decisions

Every version has `hash` and `base` (hash or null). Legacy skills and
instructions use their content hash. Legacy settings may include their
single base in the hash, as specified below. These versions continue to
decode unchanged.

A decision writes a distinct revision even when the selected content bytes
stay the same. Keep Local, Use Other Device, Keep Both for the original
skill name, and an instruction section merge all cover the observed heads.
The selected bytes travel with that revision. A peer whose current revision
is covered fast-forwards to the same version, including after a restart.
New skill names still require an install decision. Undo restores this Mac's
previous copy and suppresses reapplying that particular source version here.

A resolved revision carries `base: null`, sorted unique `parents` and
`history` arrays of lowercase digests, and optional `resolutions`
mapping a fork ID to an observed decision ID. A fork ID is the SHA-256 of
its comma-separated parents. The revision hash covers `library-v2`, NUL,
comma-separated parents, NUL, comma-separated history, NUL,
comma-separated `fork:decision` pairs sorted by fork ID, NUL, then the
canonical content bytes. Later edits carry their prior revision as the
parent, up to 96 earlier revision hashes, and up to 16 recent decisions
so an offline reader can fast-forward if it missed the decision head. Peers
that independently resolve the same parent set prefer the lexicographically
greater revision hash. This works for all three scopes and is independent of
clock skew, upload order, and device name. Unrelated forks still need a
decision. Instructions can merge disjoint sections against a retained
common ancestor.

The local journal recognizes matching legacy Keep Local dismissals and
publishes them as resolutions when it can still identify the fork.
Legacy undo and deferred installs stay local. Older application builds
cannot validate resolved revisions, so every participating device needs
the updated reader to follow decisions.

Disabling a scope or excluding a skill deletes its published records
using the v2 deletion envelope. A skill removed from a device that still
publishes the skill scope gets an application-level removal marker.
Previously authorized readers may retain copies.

## Skill archives

A manifest describes one archive of at most 8 MiB and at most 2,048
entries. The canonical content is the whole uncompressed archive. A legacy
manifest hashes those bytes directly.
Parts carry up to 384 KiB of uncompressed archive bytes each, with every
part except the last exactly that size. The resulting encrypted records
fit below the 1 MiB wire limit. The owner commits parts first, replaces
the manifest after all parts are acknowledged, then deletes obsolete
parts. Readers require a complete, hash-matching archive.

The archive is an ordered sequence with no header. Each entry contributes
a four-byte big-endian UTF-8 path length, the path bytes, a one-byte kind,
a four-byte big-endian content length, and the content bytes. Kind 0 is
a directory with zero content, kind 1 a regular file, and kind 2 a regular
file with owner-execute permission on install. Entries are ordered by
UTF-8 bytes of NFC paths. The path is relative, has at most 24 components
and 1,024 bytes, and each component has at most 255 bytes. A directory
entry precedes its descendants. The required root `SKILL.md` is a UTF-8
regular file. Absolute paths, dot segments, control characters, invalid
UTF-8, duplicate and case-fold-equivalent paths, special file modes, links,
and special files are refused. `SyncLibraryArchive.ignoredNames` is the
case-insensitive basename allowlist for omissions at any depth:
`.venv`, `venv`, `node_modules`, `__pycache__`, `.git`, `.DS_Store`,
`.pytest_cache`, `.mypy_cache`, `.ruff_cache`, `.cache`, `.tox`, and
`.nox`. The scanner skips these entries before inspecting their type or
following links. Old archives are normalized before installation. Applying
an archive preserves ignored paths already on the receiving Mac, including
paths inside a managed copy projection. Install uses regular files with
modes 0600 or 0700 and directories with mode 0700.

Linked sources and links at any other path are withheld with an informational
notice. For a nested link, the notice identifies the relative path. Managed
companion sources and deliberately excluded skills are also withheld. The
first install of a name requires confirmation. A confirmed name and an
already-present skill covered by a resolution can fast-forward with a
backup. A fork can also be kept as a separate skill. New installations
follow the local app projection defaults. Library sync leaves native
harness configuration untouched.

## Instructions

The only instruction file is the canonical `~/.agents/AGENTS.md`. The
UTF-8 shared document is at most 256 KiB and is hashed byte for byte.
The publisher omits blocks delimited by
`<!-- vibebar:local-only -->` and `<!-- /vibebar:local-only -->`.
A standalone marker pair also omits the two marker lines. Delimiters must
be paired and cannot nest. A receiver reinserts its original private
bytes at their local section and position. Received text containing either
delimiter is refused. By default the receiving device accepts instruction
records from full peers reporting macOS.

Three-way merge compares Markdown sections against the retained shared
ancestor. A section edit or deletion on one side is applied when the other
side kept that section. Overlapping changes require a per-section choice.
The canonical file is revision-checked and backed up. Project instruction
files and harness projections are outside the collection.

## Settings allowlist

Settings values are a raw enum string or a JSON boolean. The canonical value
bytes are the UTF-8 enum spelling or the ASCII `true` or `false`. With a
null base, `hash` hashes those bytes alone. Otherwise it hashes
`setting-v1`, one NUL byte, the 64 ASCII bytes of `base`, one NUL byte,
then the canonical value bytes. This lets a repeated choice occur at
different points in a chain.

| Key | Value | Why it travels |
| --- | --- | --- |
| `language` | App language enum | A presentation preference independent of the Mac's location or files. |
| `displayMode` | Display mode enum | The user's presentation choice across Macs. |
| `popoverDensity` | Density enum | The user's reading-density preference. |
| `menuBarTextEnabled` | Boolean | Controls whether the menu bar shows text. |
| `skillsShowBuiltIn` | Boolean | Controls a Skills list filter without changing installations. |
| `menuBarColorBasis` | `forecast` or `actual` | Selects the basis for menu bar quota colors. |

A receiver rereads the raw settings object under the shared lock, compares
the expected local value of the one key, and replaces only that key.
Everything else in the document is preserved. Device, path, credential,
demo, custom layouts, and feature-authorization settings are outside the
allowlist.

## Presentation

`DeviceSyncPresentation.attentionItems` provides the ordered decisions and
scope errors. The overall count is the list length and a range count is the
number of entries for that range. Rows use stable identifiers, typed
destinations and actions, and carry their local and peer device IDs.
Candidates attach per-peer file-level skill changes and modification
dates, both typed setting values, or instruction section conflicts.
Informational skill notices stay on the library item and do not create an
attention row. This Mac acknowledges a remote removal automatically when
inventory confirms the skill is already absent. With an eligible local
copy, the person can remove it here too, keep the local copy, or stop
syncing the skill. Only the explicit remove action invokes the normal
Skills uninstall, which backs up the skill before removing it and its
managed projections. The removal then publishes this Mac's marker.
Restore a removed skill from **Skills → Backups** and enable its app
projections as needed. Conflict rows distinguish copies with no known
shared ancestor and describe peer file differences relative to this Mac.
`DeviceSyncLibraryStatus` and `DeviceSyncLibraryPreview` accept synthetic
rows for UI work and testing.
