# Device sync library collection

`library` is a growing collection in protocol v2. A full device writes
only its own records. Receivers use records from verified visible heads and
make their own decisions about local files. All library writes use the v2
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
| `skill/<name>` | `skill` | `hash`, `base` (hash or null), `size` in archive bytes, `parts` (number of chunks). |
| `skill/<name>/part/<hash>/<index>` | `skill_part` | `data`, with a zero-based decimal index in the identifier. |
| `skill/<name>` | `skill` | `removed: true` in place of the manifest fields. A reader displays the removal and leaves its own files intact. |
| `instructions` | `instructions` | `hash`, `base` (hash or null), `text` (UTF-8 bytes). |
| `settings` | `settings` | `values`, keyed by the allowlisted setting. Each entry contains `value`, `hash`, and `base` (hash or null). |

The first publication of a local value has a null base. Subsequent edits
name the prior version. Adoption usually preserves the incoming lineage.
A merged instruction document names the contributing peer version as its
base. Readers remember observed ancestry and up to 32 instruction
versions. An unresolved fork has no automatic winner. For settings, a
strictly longer observed branch from a unique shared ancestor wins. Equal
branches need a decision. Wall-clock time plays no role in precedence.

Disabling a scope or excluding a skill deletes its published records
using the v2 deletion envelope. A skill removed from a device that still
publishes the skill scope gets an application-level removal marker.
Previously authorized readers may retain copies.

## Skill archives

A manifest describes one archive of at most 8 MiB and at most 2,048
entries. The archive hash is SHA-256 over the whole uncompressed archive.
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
and special files are refused. The scanner ignores `.DS_Store`. Install
uses regular files with modes 0600 or 0700, and directories with mode 0700.

Read-only, linked, built-in, and excluded skills are withheld. The first
install of a name requires confirmation. A confirmed name can fast-forward
with a local backup. The reader holds a fork for a decision and can install
the selected content as a separate skill. New installations follow the
local app projection defaults. Library sync leaves native harness
configuration untouched.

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

A receiver rereads the raw settings object under the shared lock, compares
the expected local value of the one key, and replaces only that key.
Everything else in the document is preserved. Device, path, credential,
demo, and feature-authorization settings are outside the allowlist.
