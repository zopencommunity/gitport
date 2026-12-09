# IBM-037 vs IBM-1047 Working Tree Encoding — Line Terminator Analysis

**Date:** Dec 8, 2026
**Context:** IMS case (Jakob Truong) — DBB build failures with `EDC5003I Truncation of a record` when using OEF git 2.56 with `zos-working-tree-encoding=IBM-037`
**Repro locations:** `/tmp/ims_test/sm37` (IBM-037) and `/tmp/ims_test/sm1047` (IBM-1047)

---

## Summary

With a clean UTF-8 blob in the repository (correct storage format when using
`zos-working-tree-encoding`), git's checkout (smudge) conversion produces correct
EBCDIC characters for **both** IBM-037 and IBM-1047 — but writes **different
line terminator bytes**:

| Attribute      | Characters                    | Line ending written | `wc -l` | DBB result |
|----------------|-------------------------------|---------------------|---------|------------|
| `IBM-1047`     | proper EBCDIC (344 304 311 331 = `UDIR`) | **0x15 (NEL)** | 2 | ✅ records split correctly |
| `IBM-037`      | proper EBCDIC (same)          | **0x25 (LF)**       | 0       | ❌ not recognized as a line break → whole file = one record → truncation |

On z/OS USS, the standard line separator expected by tools (Java/DBB, `wc`,
record I/O) is **0x15 (NEL)**. Byte 0x25 is not treated as a newline by DBB, so
the entire file becomes a single record longer than the target dataset's LRECL
(80 for MAC libraries), producing:

```
BGZTK0004E Failed to copy ... to ZDBB.HMK1500.PI10000.MACOCO(BPEFREEM).
The actual cause is //DD:SYS00011: fwrite() failed;
EDC5003I Truncation of a record occurred during an I/O operation.
```

This explains the full symptom chain observed by IMS:

- Why the build "works with 1047, fails with 037"
- Why the working-tree files show `wc -l` = 0 (no 0x0A; 0x25 not counted)
- Why `git clone`/`checkout` never error (bytes are written fine — it is the
  record *structure* downstream tools cannot parse)
- Why 111 of 112 DBB copy tasks can succeed while specific files fail

---

## Reproduction

```bash
export _BPXK_AUTOCVT=OFF
export PATH=/path/to/gitport/git/bin-wrappers:$PATH

# Clean UTF-8 source, exactly like the repo blob format
printf 'UDIR    TITLE ''CREATE DIRECTORY CONTROL BLOCKS''\n         DFSCPYRT,PUT AS FIRST CSECT\n' > src.ascii

for enc in IBM-037 IBM-1047; do
  mkdir sm${enc#IBM-} && cd sm${enc#IBM-}
  git init -q && git config user.email t@t.com && git config user.name T
  printf '*.asm zos-working-tree-encoding=%s\n' $enc > .gitattributes
  git add .gitattributes && git commit -qm attrs
  # Insert clean blob directly, bypassing the clean filter
  blob=$(git hash-object -w ../src.ascii)
  git update-index --add --cacheinfo 100644,$blob,test.asm
  git checkout -q -- test.asm
  echo "=== $enc smudge result ==="
  od -An -c test.asm | head -4     # 037: '%' (0x25) line ends; 1047: 025 (0x15)
  ls -T test.asm                   # both tagged correctly
  wc -l < test.asm                 # 037: 0 lines; 1047: 2 lines
  cd ..
done
```

### Observed output

IBM-037 (line terminator = `%` = 0x25):
```
 344 304 311 331   @   @   @   @ 343 311 343 323 305   @ 303 331
 305 301 343 305   @ 304 311 331 305 303 343 326 331 350   @ 303
 326 325 343 331 326 323   @ 302 323 326 303 322 342   %   @   @
t IBM-037     T=on  ...  bytes: 83, lines(0x0A): 0
```

IBM-1047 (line terminator = `025` = 0x15 NEL):
```
 344 304 311 331   @   @   @   @ 343 311 343 323 305   @ 303 331
 305 301 343 305   @ 304 311 331 305 303 343 326 331 350   @ 303
 326 325 343 331 326 323   @ 302 323 326 303 322 342 025   @   @
t IBM-1047    T=on  ...  bytes: 83, lines(0x0A): 2
```

Both files contain identical, correct EBCDIC characters. The **only** byte that
differs is the line terminator: 0x25 (037) vs 0x15 (1047).

---

## Additional findings from the case debugging

1. **Repo storage is correct.** The base branch blob (`git show
   V15.6_BASE_imsdbb:<file>`) is clean UTF-8 with `0x0A` line endings — the
   expected format when `zos-working-tree-encoding` is in use (repo stores
   UTF-8, working tree gets EBCDIC).

2. **Some working-tree files were found half-converted** (ASCII letters with
   0x25 line delimiters, `wc -l` = 0) — these were files checked out during the
   broken 037 experiments and re-committed. They need restoring from the base
   branch:
   ```bash
   git checkout V15.6_BASE_imsdbb -- <file>
   ```

3. **Files without a `zos-working-tree-encoding` attribute** are checked out
   tagged `ISO8859-1` (bytes unchanged). If DBB then reads an EBCDIC file by its
   ISO8859-1 tag, the EBCDIC LF byte (0x25) is read as a literal `%` character →
   lines concatenate → same truncation error. (Verified with old git 2.49 too —
   not a regression; longstanding z/OS git design.)

4. **Not a git version regression.** The ISO8859-1 default tagging and the
   round-trip behavior were verified identical on zopen git 2.49.0 — the IMS
   issues stem from attribute/encoding configuration, not the 2.53 → 2.56
   upgrade.

---

## Recommendation for IMS

**Use `IBM-1047`, not IBM-037.** IBM-1047 is the z/OS Unix standard codepage —
OEF/zopen tooling, USS editors, and DBB are all built around it. IBM-037's LF
mapping (0x25) is fundamentally incompatible with USS line-oriented tooling.

```gitattributes
*.mac  zos-working-tree-encoding=IBM-1047
*.asm  zos-working-tree-encoding=IBM-1047
*.plx  zos-working-tree-encoding=IBM-1047
```

Then a one-time renormalize (blobs may have been touched during the 037
experiments):

```bash
git add --renormalize .
git commit -m "switch working tree encoding to IBM-1047"
```

## Follow-up for gitport

When `zos-working-tree-encoding=IBM-037` is requested, the LF → 0x25 mapping
breaks every downstream z/OS tool. Options:

1. Map LF → 0x15 (NEL) for 037 as well, to match the USS convention, or
2. At minimum, document that IBM-037 is not recommended for
   `zos-working-tree-encoding` on USS and steer users to IBM-1047.

---

## The Fix (implemented in `git/convert.c`)

The port already treats **0x15 (NEL)** as the EBCDIC newline everywhere
(`is_ebcdic_newline` in `git-compat-util.h` — used by `gather_stats`,
`crlf_to_git`, `crlf_to_worktree`, `find_next_newline`). The mismatch is purely
in the codepage conversion: iconv's IBM-1047 table maps LF ↔ 0x15 (consistent
with the port), but iconv's IBM-037 table maps LF ↔ 0x25 (inconsistent with
everything else on USS).

The fix translates newlines around the iconv conversion **only for IBM-037**,
so IBM-037 working-tree files behave exactly like IBM-1047 files:

- **Smudge** (`encode_to_worktree`, UTF-8 → IBM-037): after conversion,
  replace 0x25 → 0x15 so the working tree gets NEL line separators
- **Clean** (`encode_to_git`, IBM-037 → UTF-8): before conversion, replace
  0x15 → 0x25 (a mutable copy of src) so iconv recognizes the newlines and
  round-trips them to LF

The swap is safe because in the IBM-037 table 0x25 = LF and 0x15 = NEL — both
control characters, neither collides with a printable character ('%' is 0x6C
in 037).

### Code changes (all in `git/convert.c`, guarded by `#ifdef __MVS__`)

**1. Helper + `encode_to_git` locals** (before the existing
`encode_to_git` function):

```c
/*
 * IBM-037 line-terminator compatibility (z/OS).
 *
 * iconv's IBM-037 table maps LF <-> 0x25, but z/OS USS tooling (and this
 * port, via is_ebcdic_newline) treats 0x15 (NEL) as the EBCDIC line
 * separator -- which is what IBM-1047's iconv table produces. Working-tree
 * files converted to IBM-037 with 0x25 line endings are not recognized as
 * line-oriented text by USS tools (DBB, Java, wc, record I/O), causing
 * record truncation errors downstream.
 *
 * Fix: translate newlines around the iconv conversion for IBM-037 so the
 * working tree always uses 0x15 (NEL), consistent with IBM-1047 behavior.
 */
#ifdef __MVS__
static int is_ibm037(const char *enc)
{
	return enc && (!strcasecmp(enc, "IBM-037") || !strcasecmp(enc, "IBM037") ||
		       !strcasecmp(enc, "CP037") || !strcmp(enc, "037") ||
		       !strcasecmp(enc, "IBM-037//TRANSLIT"));
}
#endif

static int encode_to_git(const char *path, const char *src, size_t src_len,
			 struct strbuf *buf, const char *enc,
			 enum convert_crlf_action attr_action, int conv_flags)
{
	char *dst;
	size_t dst_len;
	int die_on_error = conv_flags & CONV_WRITE_OBJECT;
#ifdef __MVS__
	char *src_copy = NULL;
#endif
	/* ... existing body ... */
```

**2. In `encode_to_git`** — normalize 0x15 → 0x25 before the conversion
(insert after the `utf8_ccsid == 819` check, before
`dst = reencode_string_len(...)`):

```c
#ifdef __MVS__
	/*
	 * IBM-037: the working tree uses 0x15 (NEL) line separators (see
	 * is_ibm037 comment above), but iconv's IBM-037 table expects 0x25
	 * for LF. Normalize 0x15 -> 0x25 before converting so newlines
	 * round-trip through the codepage conversion.
	 */
	if (is_ibm037(enc)) {
		size_t i;
		src_copy = xmalloc(src_len ? src_len : 1);
		memcpy(src_copy, src, src_len);
		for (i = 0; i < src_len; i++)
			if ((unsigned char)src_copy[i] == 0x15)
				src_copy[i] = 0x25;
		src = src_copy;
	}
#endif

	dst = reencode_string_len(src, src_len, default_encoding, enc,
				  &dst_len);
```

and free the copy before the round-trip check (after the `if (!dst)` error
block, before `trace_encoding("destination", ...)`):

```c
#ifdef __MVS__
	free(src_copy);
#endif
	trace_encoding("destination", path, default_encoding, dst, dst_len);
```

**3. In `encode_to_worktree`** — normalize 0x25 → 0x15 after the conversion
(insert after the `if (!dst) { ... return -1; }` block, before
`strbuf_attach`):

```c
#ifdef __MVS__
	/*
	 * IBM-037: iconv maps LF to 0x25, but USS tooling expects 0x15 (NEL).
	 * Translate line endings so IBM-037 working-tree files behave like
	 * IBM-1047 files. (In the 037 table 0x25 is LF and 0x15 is NEL; neither
	 * collides with a printable character, so the swap is safe.)
	 */
	if (is_ibm037(enc)) {
		size_t i;
		for (i = 0; i < dst_len; i++)
			if ((unsigned char)dst[i] == 0x25)
				dst[i] = 0x15;
	}
#endif

	strbuf_attach(buf, dst, dst_len, dst_len + 1);
	return 1;
}
```

### Verification (run after rebuild)

```bash
export _BPXK_AUTOCVT=OFF
# clean UTF-8 blob -> checkout with each attribute:
#   IBM-037:  od must now show 025 (0x15) line ends, wc -l = 2  (was: '%'/0x25, 0)
#   IBM-1047: unchanged behavior (025, wc -l = 2)
# then re-add the checked-out file: blob hash must be identical to the
# original (round trip), and git status must be clean.
```

Use the repro from the top of this document (`/tmp/ims_test/sm37`,
`/tmp/ims_test/sm1047`) as the before/after test case. Also verify against a
real z/OS-side consumer (DBB copy, or `iconv -f IBM-037 -t ISO8859-1` on the
checked-out file) to confirm records split correctly.

### Notes

- The change is deliberately scoped to `IBM-037`/`IBM037`/`CP037`/`037` (and
  its `//TRANSLIT` variant) so no other codepage's behavior changes.
- The same fix should be reflected in `stable-patches/convert.c.patch` so it
  is applied on fresh builds (the edits above are against the patched source
  tree in `gitport/git`).
- IMS case impact: with this fix, `zos-working-tree-encoding=IBM-037` becomes
  usable as-is — no attribute change or renormalize needed on their side;
  existing clean UTF-8 blobs round-trip unchanged.

### Upgrade note for existing IBM-037 working trees

Working trees checked out by git versions **before** this fix contain LF as
`0x25` (iconv's raw IBM-037 output). Those bytes are indistinguishable from
a genuine NEL character, so after upgrading, reading such a file converts
its line endings to `U+0085` and the file shows up as modified. git now
prints a warning when it encounters `0x25` bytes in an IBM-037 file.

Recovery (repository blobs are unaffected — only the working tree and
possibly a staged index entry are):

- **Ordinary files, nothing staged yet**: restore both the index entry and
  the working-tree file from a known-clean state:
  ```bash
  git checkout HEAD -- <file>
  ```
  Note that `git checkout -- <file>` (without `HEAD`) is **not** sufficient
  once `git add` has run: the staged index entry already holds the converted
  `U+0085` content, and checking out from it would re-create the legacy
  byte layout.
- **Unresolved conflict files tracked by rerere**: recreate the conflict so
  rerere parses the markers on properly split lines:
  ```bash
  git checkout -m -- <file>
  ```
  Otherwise the collapsed line structure can hide conflict markers and
  rerere may record the unresolved file as a resolution (rerere warns in
  this situation as well).

A data migration is not possible because the two byte meanings cannot be
told apart, so git **rejects ambiguous input on the staging paths**: `git add`
and `git add --renormalize` of an IBM-037 file containing `0x25` fail with
`fatal: ... ambiguous between a legacy (pre-NEL-fix) line ending and a
genuine NEL character ...`. Read-only paths (`git status`, `git diff`) only
warn, so the situation stays visible without blocking inspection.

Repositories that genuinely use NEL characters in IBM-037 files can opt in
explicitly:

```bash
git config core.ibm037allow025 true   # accept 0x25 as NEL (with a warning)
```

rerere likewise refuses to process an ambiguous conflicted file (error
instead of a possible bogus resolution recording); the same config opts in.
