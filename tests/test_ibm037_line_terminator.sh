#!/bin/bash
#
# Test: IBM-037 line terminator compatibility (z/OS)
#
# Regression test for the IMS/DBB issue where files checked out with
# zos-working-tree-encoding=IBM-037 got 0x25 (LF in the IBM-037 iconv
# table) line terminators instead of 0x15 (NEL), the z/OS USS standard.
# USS tools (DBB, Java, wc, record I/O) do not treat 0x25 as a line
# break, so whole files became one record and failed with
# EDC5003I record truncation.
#
# The fix (convert.c): translate newlines around the iconv conversion
# for IBM-037 so the working tree always uses 0x15 (NEL), consistent
# with IBM-1047 behavior, while blobs keep clean UTF-8 with 0x0a.
#
# TAP format output

# Check if running on z/OS
if [ "$(uname)" != "OS/390" ]; then
    echo "1..0 # SKIP Not running on z/OS"
    exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GIT_BIN="${GIT_BIN:-$REPO_ROOT/git/git}"
if [ ! -x "$GIT_BIN" ]; then
    GIT_BIN="$(which git)"
fi

# The repro is byte-exact; disable auto-conversion so reads/writes are raw
export _BPXK_AUTOCVT=OFF

TEST_ROOT="$(pwd)/test_tmp_$$"
mkdir -p "$TEST_ROOT"
trap 'rm -rf "$TEST_ROOT"' EXIT

echo "TAP version 13"
echo "1..14"

TEST_NUM=0
FAIL_COUNT=0

tap_result() {
    TEST_NUM=$((TEST_NUM + 1))
    local status=$1
    local description=$2
    local diagnostic=$3

    if [ "$status" = "ok" ]; then
        echo "ok $TEST_NUM - $description"
    else
        echo "not ok $TEST_NUM - $description"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi

    if [ -n "$diagnostic" ]; then
        echo "  # $diagnostic"
    fi
}

# Helper: count occurrences of a single byte value in a file.
# Usage: count_byte <file> <hex byte e.g. 15>
count_byte() {
    od -An -tx1 "$1" | tr ' ' '\n' | grep -c "^$2\$" || true
}

# Clean UTF-8 source, exactly like the repository blob format
# (repo stores UTF-8 with 0x0a line endings; working tree gets EBCDIC).
# "UDIR" in EBCDIC (both 037 and 1047) is e4 c4 c9 d9.
printf 'UDIR    TITLE ''CREATE DIRECTORY CONTROL BLOCKS''\n         DFSCPYRT,PUT AS FIRST CSECT\n' > "$TEST_ROOT/src.ascii"

# Create a test repo with the given working-tree encoding attribute and
# check out a clean UTF-8 blob (inserted via update-index, bypassing the
# clean filter, exactly like the repo blob format).
#
# NOTE: must NOT be called via command substitution ($(...)); it cd's into
# the test repo and the caller relies on the directory change.
#
# Sets: BLOB (hash of the inserted UTF-8 blob)
setup_repo() {
    local enc="$1"
    local dir="$2"
    mkdir -p "$dir"
    cd "$dir" || exit 1
    "$GIT_BIN" init -q
    "$GIT_BIN" config user.name "Test"
    "$GIT_BIN" config user.email "test@test.com"
    printf '*.asm zos-working-tree-encoding=%s\n' "$enc" > .gitattributes
    "$GIT_BIN" add .gitattributes
    "$GIT_BIN" commit -qm attrs
    BLOB=$("$GIT_BIN" hash-object -w "$TEST_ROOT/src.ascii")
    "$GIT_BIN" update-index --add --cacheinfo 100644,"$BLOB",test.asm
    "$GIT_BIN" checkout -q -- test.asm
}

# ---------------------------------------------------------------------------
# Test 1: checkout with IBM-037 produces 0x15 (NEL) line terminators,
# not 0x25 (the broken, pre-fix behavior).
# ---------------------------------------------------------------------------
setup_repo IBM-037 "$TEST_ROOT/sm037"

NEL_COUNT=$(count_byte test.asm 15)
LF037_COUNT=$(count_byte test.asm 25)
if [ "$NEL_COUNT" = "2" ] && [ "$LF037_COUNT" = "0" ]; then
    tap_result ok "IBM-037 checkout uses 0x15 (NEL) line terminators"
else
    tap_result not_ok "IBM-037 checkout uses 0x15 (NEL) line terminators" \
        "NEL(0x15)=$NEL_COUNT (want 2), 0x25=$LF037_COUNT (want 0)"
fi

# ---------------------------------------------------------------------------
# Test 2: IBM-037 checkout content is proper EBCDIC (UDIR = e4 c4 c9 d9)
# ---------------------------------------------------------------------------
FIRST4=$(od -An -tx1 test.asm | tr -s ' ' | tr -d ' \n' | cut -c1-8)
if [ "$FIRST4" = "e4c4c9d9" ]; then
    tap_result ok "IBM-037 checkout content is correct EBCDIC"
else
    tap_result not_ok "IBM-037 checkout content is correct EBCDIC" \
        "first 4 bytes: $FIRST4 (want e4c4c9d9)"
fi

# ---------------------------------------------------------------------------
# Test 3: round trip - re-adding the IBM-037 file yields the identical blob
#
# NOTE: we do NOT assert on "wc -l" for the IBM-037-tagged file: z/OS wc is
# tag-driven, and with an IBM-037 tag it maps 0x25 (not 0x15) to newline, so
# it reports 0 lines even for a correctly fixed file. Byte-level checks in
# test 1 plus this round trip are the meaningful assertions; consumers like
# DBB/Java read raw bytes with binary mode and treat 0x15 as the separator.
# ---------------------------------------------------------------------------
"$GIT_BIN" add --renormalize test.asm
NEW_BLOB=$("$GIT_BIN" rev-parse :test.asm)
# The blob was inserted via update-index, so a staged "A" entry is expected;
# what matters is that the worktree file matches the index (no modification).
if [ "$NEW_BLOB" = "$BLOB" ] && "$GIT_BIN" diff --quiet -- test.asm; then
    tap_result ok "IBM-037 clean round-trips to the identical blob"
else
    tap_result not_ok "IBM-037 clean round-trips to the identical blob" \
        "blob: $NEW_BLOB vs $BLOB, worktree diff: $?"
fi

# ---------------------------------------------------------------------------
# Test 4: clean filter produces UTF-8 with LF (0x0a) line endings in the blob
# ---------------------------------------------------------------------------
# Append a new line in EBCDIC IBM-037 with a 0x15 (NEL) terminator, exactly
# as a z/OS editor/tool would write it into the working-tree file.
printf 'SECOND  TITLE ''NEW LINE ADDED BY TEST''\n' \
    | iconv -f ISO8859-1 -t IBM-037 | tr '\045' '\025' >> test.asm
"$GIT_BIN" add --renormalize test.asm
"$GIT_BIN" cat-file blob :test.asm > "$TEST_ROOT/roundtrip.ascii"
if [ ! -s "$TEST_ROOT/roundtrip.ascii" ]; then
    tap_result not_ok "cleaned blob is non-empty"
else
    LF_COUNT=$(count_byte "$TEST_ROOT/roundtrip.ascii" 0a)
    NEL_ASCII=$(count_byte "$TEST_ROOT/roundtrip.ascii" 15)
    if [ "$LF_COUNT" = "3" ] && [ "$NEL_ASCII" = "0" ]; then
        tap_result ok "modified IBM-037 file cleans to LF-terminated UTF-8 blob"
    else
        tap_result not_ok "modified IBM-037 file cleans to LF-terminated UTF-8 blob" \
            "0x0a=$LF_COUNT (want 3), 0x15=$NEL_ASCII (want 0)"
    fi
fi

# ---------------------------------------------------------------------------
# Test 5: IBM-1047 behavior is unchanged (0x15 NEL, identical round trip)
# ---------------------------------------------------------------------------
setup_repo IBM-1047 "$TEST_ROOT/sm1047"

NEL1047=$(count_byte test.asm 15)
"$GIT_BIN" add --renormalize test.asm
NEW_BLOB_1047=$("$GIT_BIN" rev-parse :test.asm)
if [ "$NEL1047" = "2" ] && [ "$NEW_BLOB_1047" = "$BLOB" ]; then
    tap_result ok "IBM-1047 behavior unchanged (NEL, round trip)"
else
    tap_result not_ok "IBM-1047 behavior unchanged (NEL, round trip)" \
        "NEL=$NEL1047 (want 2), blob=$NEW_BLOB_1047 vs $BLOB"
fi

# ---------------------------------------------------------------------------
# Test 6: LF and NEL (U+0085) stay distinguishable through a round trip.
# A genuine NEL character (U+0085, UTF-8 0xc2 0x85) in the blob must NOT
# silently turn into a line break: check out, verify the working-tree
# bytes, re-add, and require the identical blob back.
# ---------------------------------------------------------------------------
# Blob content: "A" U+0085 "B" LF  (LF must become 0x15, U+0085 must
# become 0x25 in the working tree -- the reversible 0x15 <-> 0x25 swap).
printf 'A\302\205B\n' > "$TEST_ROOT/nel.ascii"
setup_repo IBM-037 "$TEST_ROOT/sm037nel"
BLOB=$("$GIT_BIN" hash-object -w "$TEST_ROOT/nel.ascii")
"$GIT_BIN" update-index --add --cacheinfo 100644,"$BLOB",test.asm
"$GIT_BIN" checkout -q -- test.asm

# Expected working-tree bytes: A=C1, U+0085=25, B=C2, LF=15
NEL_WT=$(od -An -tx1 test.asm | tr -s ' ' | tr -d ' \n')
if [ "$NEL_WT" = "c125c215" ]; then
    tap_result ok "IBM-037 checkout maps LF->0x15 and U+0085->0x25 (reversible swap)"
else
    tap_result not_ok "IBM-037 checkout maps LF->0x15 and U+0085->0x25 (reversible swap)" \
        "bytes: $NEL_WT (want c125c215)"
fi

# Staging genuine NEL content requires the core.ibm037allow025 opt-in.
"$GIT_BIN" config core.ibm037allow025 true
if "$GIT_BIN" add --renormalize test.asm 2>"$TEST_ROOT/nel.err" && \
   [ "$("$GIT_BIN" rev-parse :test.asm)" = "$BLOB" ]; then
    tap_result ok "LF and U+0085 round-trip to the identical blob (no silent merge)"
else
    tap_result not_ok "LF and U+0085 round-trip to the identical blob (no silent merge)" \
        "blob: $("$GIT_BIN" rev-parse :test.asm) vs $BLOB, err: $(head -2 "$TEST_ROOT/nel.err")"
fi
"$GIT_BIN" config --unset core.ibm037allow025

# ---------------------------------------------------------------------------
# Test 8: //TRANSLIT alias of every supported spelling is recognized.
# Note: bare "037" and "037//TRANSLIT" are not valid iconv names on z/OS
# (iconv_open rejects the numeric spelling), so those cannot be exercised
# end-to-end; is_ibm037() still matches them defensively.
# ---------------------------------------------------------------------------
for alias in "IBM-037" "IBM037" "CP037"; do
    setup_repo "$alias//TRANSLIT" "$TEST_ROOT/sm037tt"
    NEL_TT=$(count_byte test.asm 15)
    "$GIT_BIN" add --renormalize test.asm
    NEW_BLOB_TT=$("$GIT_BIN" rev-parse :test.asm)
    if [ "$NEL_TT" != "2" ] || [ "$NEW_BLOB_TT" != "$BLOB" ]; then
        tap_result not_ok "//TRANSLIT aliases are recognized ($alias)" \
            "$alias//TRANSLIT: NEL=$NEL_TT (want 2), blob=$NEW_BLOB_TT vs $BLOB"
        FAILED_ALIAS=1
        break
    fi
done
if [ -z "$FAILED_ALIAS" ]; then
    tap_result ok "//TRANSLIT aliases are recognized (IBM-037, IBM037, CP037)"
fi

# ---------------------------------------------------------------------------
# Test 9: core.checkRoundtripEncoding=IBM-037 accepts files with LF and NEL.
# The re-encoded copy naturally matches the swapped source representation;
# no double swap must be applied (regression for the review finding).
# Staging genuine NEL content requires the core.ibm037allow025 opt-in.
# ---------------------------------------------------------------------------
setup_repo IBM-037 "$TEST_ROOT/sm037rt"
"$GIT_BIN" config core.checkRoundtripEncoding IBM-037
"$GIT_BIN" config core.ibm037allow025 true
BLOB_RT=$("$GIT_BIN" hash-object -w "$TEST_ROOT/nel.ascii")
"$GIT_BIN" update-index --add --cacheinfo 100644,"$BLOB_RT",test.asm
"$GIT_BIN" checkout -q -- test.asm
if "$GIT_BIN" add --renormalize test.asm 2>"$TEST_ROOT/rt.err"; then
    NEW_BLOB_RT=$("$GIT_BIN" rev-parse :test.asm)
    if [ "$NEW_BLOB_RT" = "$BLOB_RT" ]; then
        tap_result ok "checkRoundtripEncoding=IBM-037 accepts LF/NEL content"
    else
        tap_result not_ok "checkRoundtripEncoding=IBM-037 accepts LF/NEL content" \
            "blob: $NEW_BLOB_RT vs $BLOB_RT"
    fi
else
    tap_result not_ok "checkRoundtripEncoding=IBM-037 accepts LF/NEL content" \
        "git add failed: $(head -2 "$TEST_ROOT/rt.err")"
fi

# ---------------------------------------------------------------------------
# Test 10: legacy pre-fix working tree (LF stored as 0x25) warns on add.
# Pre-fix git wrote iconv's raw IBM-037 output, where LF is 0x25. Reproduce
# that byte layout with the IBM-1140 attribute (same 037-family table, not
# covered by the swap), then read the file back as IBM-037 like an
# upgraded installation would. Such 0x25 bytes are indistinguishable from
# genuine NEL characters, so the clean path converts them to U+0085 and
# must warn the user instead of silently changing blob content.
# ---------------------------------------------------------------------------
setup_repo IBM-037 "$TEST_ROOT/sm037legacy"
printf '*.asm zos-working-tree-encoding=IBM-1140\n' > .gitattributes
rm -f test.asm
"$GIT_BIN" checkout -q -- test.asm
LEGACY_025=$(count_byte test.asm 25)
printf '*.asm zos-working-tree-encoding=IBM-037\n' > .gitattributes
sleep 1; touch test.asm
if [ "$LEGACY_025" != "2" ]; then
    tap_result not_ok "legacy 0x25-line-ending file is rejected on add" \
        "legacy reproduction failed: 0x25=$LEGACY_025 (want 2)"
elif "$GIT_BIN" add --renormalize test.asm 2>"$TEST_ROOT/legacy.err"; then
    tap_result not_ok "legacy 0x25-line-ending file is rejected on add" \
        "git add unexpectedly succeeded"
elif grep -q "ambiguous between a legacy" "$TEST_ROOT/legacy.err"; then
    tap_result ok "legacy 0x25-line-ending file is rejected on add"
else
    tap_result not_ok "legacy 0x25-line-ending file is rejected on add" \
        "$(head -2 "$TEST_ROOT/legacy.err")"
fi

# ---------------------------------------------------------------------------
# Test 11: core.ibm037allow025=true accepts genuine-NEL content with a
# warning (explicit format choice for repositories that really use NEL).
# ---------------------------------------------------------------------------
"$GIT_BIN" config core.ibm037allow025 true
if "$GIT_BIN" add --renormalize test.asm 2>"$TEST_ROOT/allow.err" && \
   grep -q "ambiguous between a legacy" "$TEST_ROOT/allow.err"; then
    tap_result ok "core.ibm037allow025=true accepts 0x25 content with warning"
else
    tap_result not_ok "core.ibm037allow025=true accepts 0x25 content with warning" \
        "$(head -2 "$TEST_ROOT/allow.err")"
fi
"$GIT_BIN" config --unset core.ibm037allow025

# ---------------------------------------------------------------------------
# Test 12: restoring a legacy file from a known-clean state works.
# The repository blob is untouched by the legacy working-tree issue, so
# resetting the index entry to the clean blob and checking out writes the
# fixed 0x15 format, which round-trips to the identical blob with no
# warning and no rejection.
# ---------------------------------------------------------------------------
"$GIT_BIN" update-index --add --cacheinfo 100644,"$BLOB",test.asm
"$GIT_BIN" checkout -q -- test.asm
NEL_REFRESH=$(count_byte test.asm 15)
sleep 1; touch test.asm
if "$GIT_BIN" add --renormalize test.asm 2>"$TEST_ROOT/refresh.err" && \
   [ "$NEL_REFRESH" = "2" ] && \
   ! grep -q "contains 0x25" "$TEST_ROOT/refresh.err" && \
   [ "$("$GIT_BIN" rev-parse :test.asm)" = "$BLOB" ]; then
    tap_result ok "git checkout refreshes legacy file (0x15, clean round trip)"
else
    tap_result not_ok "git checkout refreshes legacy file (0x15, clean round trip)" \
        "NEL=$NEL_REFRESH (want 2), err: $(head -2 "$TEST_ROOT/refresh.err")"
fi

# ---------------------------------------------------------------------------
# Test 13: rerere refuses to record ambiguous IBM-037 conflict files.
# A conflicted legacy-format file (0x25 line endings) must make rerere
# error out rather than risk recording unresolved text as a resolution.
# ---------------------------------------------------------------------------
setup_repo IBM-037 "$TEST_ROOT/sm037rr"
"$GIT_BIN" config rerere.enabled true
BLOB=$("$GIT_BIN" hash-object -w "$TEST_ROOT/src.ascii")
# Stage two conflicting versions to create a real merge conflict
printf 'UDIR    TITLE '\''CONFLICT BASE'\''\n' > "$TEST_ROOT/base.ascii"
printf 'UDIR    TITLE '\''OURS'\''\n' > "$TEST_ROOT/ours.ascii"
printf 'UDIR    TITLE '\''THEIRS'\''\n' > "$TEST_ROOT/theirs.ascii"
BASE=$("$GIT_BIN" hash-object -w "$TEST_ROOT/base.ascii")
OURS=$("$GIT_BIN" hash-object -w "$TEST_ROOT/ours.ascii")
THEIRS=$("$GIT_BIN" hash-object -w "$TEST_ROOT/theirs.ascii")
"$GIT_BIN" update-index --add --cacheinfo 100644,"$BASE",test.asm
"$GIT_BIN" commit -qm base
"$GIT_BIN" update-index --add --cacheinfo 100644,"$OURS",test.asm
"$GIT_BIN" commit -qm ours
"$GIT_BIN" checkout -f -q -b theirs HEAD~1
"$GIT_BIN" update-index --add --cacheinfo 100644,"$THEIRS",test.asm
"$GIT_BIN" commit -qm theirs
"$GIT_BIN" checkout -f -q master 2>/dev/null || "$GIT_BIN" checkout -f -q main
# Corrupt the conflicted result into legacy format after the merge stops
if "$GIT_BIN" merge theirs >/dev/null 2>&1; then
    tap_result not_ok "rerere rejects ambiguous IBM-037 conflict files" \
        "merge unexpectedly succeeded without a conflict"
else
    # Rewrite the conflicted file in legacy 0x25 format (via IBM-1140 table)
    printf '*.asm zos-working-tree-encoding=IBM-1140\n' > .gitattributes
    "$GIT_BIN" checkout -m -q -- test.asm 2>/dev/null
    printf '*.asm zos-working-tree-encoding=IBM-037\n' > .gitattributes
    sleep 1; touch test.asm
    "$GIT_BIN" rerere 2>"$TEST_ROOT/rr.err"
    if grep -q "ambiguous between a legacy" "$TEST_ROOT/rr.err" && \
       [ -z "$(find .git/rr-cache -name 'postimage*' -print 2>/dev/null)" ]; then
        tap_result ok "rerere rejects ambiguous IBM-037 conflict files"
    else
        tap_result not_ok "rerere rejects ambiguous IBM-037 conflict files" \
            "$(head -2 "$TEST_ROOT/rr.err"); postimage: $(find .git/rr-cache -name 'postimage*' -print 2>/dev/null | head -1)"
    fi
fi

# ---------------------------------------------------------------------------
# Test 14: -Xrenormalize three-way merge of canonical blobs containing
# U+0085 must not die at the ambiguity gate. renormalize_buffer() runs the
# virtual smudge+clean over blob content during the merge; the 0x25 bytes
# there are genuine NEL characters written by our own smudge, so the gate
# must not apply (CONV_FROM_CANONICAL_BLOB). Divergent edits on both sides
# force a real three-way merge (no fast-forward) over the NEL line.
# ---------------------------------------------------------------------------
setup_repo IBM-037 "$TEST_ROOT/sm037x"
# Base: genuine NEL content between two lines that each side will edit
printf 'FIRST\nUNCHANGED\nA\302\205B\nUNCHANGED\nLAST\n' > "$TEST_ROOT/base-x.ascii"
BLOB_X=$("$GIT_BIN" hash-object -w "$TEST_ROOT/base-x.ascii")
"$GIT_BIN" update-index --add --cacheinfo 100644,"$BLOB_X",test.asm
"$GIT_BIN" commit -qm base
"$GIT_BIN" checkout -f -q -b side HEAD
printf 'SIDE\nUNCHANGED\nA\302\205B\nUNCHANGED\nLAST\n' > "$TEST_ROOT/side-x.ascii"
BLOB_S=$("$GIT_BIN" hash-object -w "$TEST_ROOT/side-x.ascii")
"$GIT_BIN" update-index --add --cacheinfo 100644,"$BLOB_S",test.asm
"$GIT_BIN" commit -qm side
SIDE_COMMIT=$("$GIT_BIN" rev-parse HEAD)
"$GIT_BIN" checkout -f -q -b ours HEAD~1
printf 'FIRST\nUNCHANGED\nA\302\205B\nUNCHANGED\nOURS\n' > "$TEST_ROOT/ours-x.ascii"
BLOB_O=$("$GIT_BIN" hash-object -w "$TEST_ROOT/ours-x.ascii")
"$GIT_BIN" update-index --add --cacheinfo 100644,"$BLOB_O",test.asm
"$GIT_BIN" commit -qm ours
# Sync the working tree with the index so the merge starts clean; a dirty
# worktree would stage the genuine-NEL bytes via the merge's stash path,
# which is the designed gate behavior, not what this test isolates.
"$GIT_BIN" checkout -f -q -- test.asm
printf 'SIDE\nUNCHANGED\nA\302\205B\nUNCHANGED\nOURS\n' > "$TEST_ROOT/expected-x.ascii"
EXPECTED_X=$("$GIT_BIN" hash-object "$TEST_ROOT/expected-x.ascii")
if "$GIT_BIN" merge --no-edit -X renormalize side >"$TEST_ROOT/merge.out" 2>"$TEST_ROOT/merge.err" && \
   ! grep -q "fatal:.*ambiguous between a legacy" "$TEST_ROOT/merge.err" && \
   [ "$("$GIT_BIN" rev-parse HEAD^2)" = "$SIDE_COMMIT" ] && \
   [ "$("$GIT_BIN" rev-parse HEAD:test.asm)" = "$EXPECTED_X" ]; then
    # Read-path warnings are expected here: the merged working-tree file
    # genuinely contains NEL characters (0x25), which the read paths flag.
    # What must NOT happen is the staging gate dying on the merge's own
    # virtual normalization.
    tap_result ok "-Xrenormalize merge accepts canonical U+0085 blob"
else
    tap_result not_ok "-Xrenormalize merge accepts canonical U+0085 blob" \
        "expected: $EXPECTED_X, got: $("$GIT_BIN" rev-parse HEAD:test.asm 2>/dev/null); $(grep -m1 fatal "$TEST_ROOT/merge.err" || head -2 "$TEST_ROOT/merge.err")"
fi

# ---------------------------------------------------------------------------
cd "$SCRIPT_DIR"
if [ "$FAIL_COUNT" -gt 0 ]; then
    echo "# $FAIL_COUNT test(s) failed"
    exit 1
fi
exit 0
