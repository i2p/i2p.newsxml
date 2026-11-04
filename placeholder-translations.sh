#!/bin/sh
#
# placeholder-translations.sh - back-fill missing release announcements into
# the translated and platform specific I2P news feeds.
#
# data/entries.html is the default English feed and the source of truth. It is
# never modified. Every other feed (the translations and the per-platform /
# per-branch feeds) is compared against it, and when a release announcement is
# missing, the English <article> block is copied over verbatim - same
# id/UUID/title/body, matching the convention that translations already reuse
# the English UUID - and inserted at the position that keeps the feed ordered
# newest-first by its "published" date.
#
# A release is identified by the X.Y.Z version embedded in the <article> title,
# since titles are not uniform ("I2P 2.14.1 Release", "2.10.0 Release",
# "New Release I2P 2.5.0", "I2P 2.4.0 Release with ..."). A feed is considered
# to already have a release if any of its articles carries that version, or the
# same id, so the script is idempotent and safe to re-run.
#
# Example usage:
#   ./placeholder-translations.sh                 # all feeds, all missing releases
#   ./placeholder-translations.sh -n              # report only, change nothing
#   ./placeholder-translations.sh -T              # translations only
#   ./placeholder-translations.sh -P -L           # newest release into mac/win feeds only
#   ./placeholder-translations.sh data/translations/entries.ar.html
#
# POSIX sh only, no bashisms.

usage() {
    cat <<'USAGE'
usage: ./placeholder-translations.sh [options] [feed ...]

Back-fill missing release announcements from data/entries.html into the
translated and platform specific news feeds. data/entries.html itself is
never modified.

options:
  -n, --dry-run       show what is missing, do not write anything
  -L, --latest-only   only look at the newest release in the default feed
  -T, --translations  only process data/translations/entries.*.html
  -P, --platforms     only process data/<os>/<branch>/entries.html
  -h, --help          show this help

With no feed arguments, every existing translated feed is processed along with
data/mac/stable, data/mac/beta, data/mac-arm64/stable, data/mac-arm64/beta,
data/win/stable and data/win/beta entries.html (whichever are present).
USAGE
}

DRY=0
LATEST_ONLY=0
WANT_TRANSLATIONS=1
WANT_PLATFORMS=1
FEEDS=""

while [ $# -gt 0 ]; do
    case "$1" in
        -n | --dry-run)     DRY=1 ;;
        -L | --latest-only) LATEST_ONLY=1 ;;
        -T | --translations | --translations-only) WANT_TRANSLATIONS=1; WANT_PLATFORMS=0 ;;
        -P | --platforms | --platforms-only)       WANT_TRANSLATIONS=0; WANT_PLATFORMS=1 ;;
        -h | --help)        usage; exit 0 ;;
        -*)                 echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)                  FEEDS="$FEEDS $1" ;;
    esac
    shift
done

# Run from the repository root so the relative paths below work no matter where
# the script is invoked from. Any feeds passed in are made absolute first, so
# they keep resolving against the caller's directory.
FEEDS_ABS=""
for f in $FEEDS; do
    case "$f" in
        /*) FEEDS_ABS="$FEEDS_ABS $f" ;;
        *)  FEEDS_ABS="$FEEDS_ABS $(pwd)/$f" ;;
    esac
done
cd -- "$(dirname -- "$0")" || exit 1
FEEDS="$FEEDS_ABS"
# the repo root, so the per-feed summaries can print tidy relative paths
ROOT=$(pwd)

DEFAULT=data/entries.html
TRANSLATIONS_DIR=data/translations
I2P_OSS="mac mac-arm64 win"
I2P_BRANCHES="stable beta"

if [ ! -f "$DEFAULT" ]; then
    echo "$DEFAULT not found, run this from the i2p.newsxml repo root" >&2
    exit 1
fi

TMPD=$(mktemp -d) || exit 1
trap 'rm -rf "$TMPD"' EXIT HUP INT TERM
mkdir -p "$TMPD/blocks" || exit 1

# ---------------------------------------------------------------------------
# The parsing itself is done in awk: an <article> block spans many lines and
# feeds are inconsistent about newlines between blocks (some translations glue
# "</article><article ...>" together), so we slurp the file and splice at exact
# character offsets instead of trying to be line-oriented.
#
# LC_ALL=C keeps the byte offsets consistent for the UTF-8 translation feeds -
# we only ever match ASCII markers, so working bytewise is both safe and
# portable across gawk/mawk.
# ---------------------------------------------------------------------------
cat > "$TMPD/pt.awk" <<'AWK'
# MODE=scan  - walk the default feed, pick one release article per version and
#              write each <article> block to DIR/<version>.txt, printing a
#              "version<TAB>published<TAB>id" manifest to stdout.
# MODE=fill  - splice the missing blocks read from MAN into the feed on stdin.

function attr(s, name,    key, i, rest, j) {
    # value of name="..." inside a start tag
    key = name "=\""
    i = index(s, key)
    if (i == 0)
        return ""
    rest = substr(s, i + length(key))
    j = index(rest, "\"")
    if (j == 0)
        return ""
    return substr(rest, 1, j - 1)
}

function version(title) {
    if (match(title, /[0-9]+\.[0-9]+\.[0-9]+/))
        return substr(title, RSTART, RLENGTH)
    return ""
}

function isrelease(title) {
    # "I2P 2.8.0 Release" is the announcement, "Local site access fails in
    # 2.8.0" is not, so prefer titles that actually announce a release.
    return (tolower(title) ~ /releas/ ? 1 : 0)
}

function walk(s,    i, j, k, base, pos, tag) {
    # Fills the global W* arrays with one entry per <article> element,
    # in document order. WSTART is the offset of the "<" in the source string.
    WN = 0
    base = 1
    while ((i = index(s, "<article")) > 0) {
        pos = base + i - 1
        s = substr(s, i)
        j = index(s, ">")
        k = index(s, "</article>")
        if (j == 0 || k == 0)
            break
        tag = substr(s, 1, j)
        WN++
        WSTART[WN] = pos
        WBLOCK[WN] = substr(s, 1, k + 9)
        WID[WN] = attr(tag, "id")
        WPUB[WN] = attr(tag, "published")
        WTITLE[WN] = attr(tag, "title")
        base = pos + k + 9
        s = substr(s, k + 10)
    }
    return WN
}

BEGIN {
    NC = 0
    if (MODE == "fill") {
        while ((getline line < MAN) > 0) {
            split(line, f, "\t")
            NC++
            CV[NC] = f[1]
            CP[NC] = f[2]
            CID[NC] = f[3]
        }
        close(MAN)
    }
}

{ S = S $0 "\n" }

END {
    walk(S)

    if (MODE == "scan") {
        for (a = 1; a <= WN; a++) {
            v = version(WTITLE[a])
            if (v == "" || WPUB[a] == "")
                continue
            take = 0
            if (!(v in BESTPUB))
                take = 1
            else if (isrelease(WTITLE[a]) && !BESTREL[v])
                take = 1
            else if (isrelease(WTITLE[a]) == BESTREL[v] && WPUB[a] > BESTPUB[v])
                take = 1
            if (take) {
                BESTPUB[v] = WPUB[a]
                BESTID[v] = WID[a]
                BESTREL[v] = isrelease(WTITLE[a])
                BESTBLK[v] = WBLOCK[a]
            }
        }
        for (v in BESTPUB) {
            fn = DIR "/" v ".txt"
            printf "%s", BESTBLK[v] > fn
            close(fn)
            printf "%s\t%s\t%s\n", v, BESTPUB[v], BESTID[v]
        }
        exit
    }

    # MODE == "fill"
    for (a = 1; a <= WN; a++) {
        v = version(WTITLE[a])
        if (v != "")
            HAVEV[v] = 1
        if (WID[a] != "")
            HAVEID[WID[a]] = 1
    }

    # Where to put a release newer than everything in the feed: just before the
    # closing </div>, so the wrapper and trailing structure stay untouched.
    endpos = length(S) + 1
    p = 1
    while ((i = index(substr(S, p), "</div>")) > 0) {
        endpos = p + i - 1
        p = endpos + 1
    }

    NADD = 0
    for (c = 1; c <= NC; c++) {
        v = CV[c]
        if (v in HAVEV || CID[c] in HAVEID)
            continue
        if (!(v in BESTBLKHERE)) {
            bn = DIR "/" v ".txt"
            blk = ""
            while ((getline line < bn) > 0)
                blk = (blk == "" ? line : blk "\n" line)
            close(bn)
            BESTBLKHERE[v] = blk
        }
        blk = BESTBLKHERE[v]

        # first existing entry older than this release
        pos = 0
        for (a = 1; a <= WN; a++) {
            if (WPUB[a] == "")
                continue
            if (WPUB[a] < CP[c]) {
                pos = WSTART[a]
                break
            }
        }
        if (pos == 0)
            pos = endpos

        lead = ""
        if (INS[pos] == "" && pos > 1 && substr(S, pos - 1, 1) != "\n")
            lead = "\n"
        INS[pos] = INS[pos] lead blk "\n"
        NADD++
        printf "ADDED\t%s\t%s\n", v, CP[c]
    }

    if (NADD == 0)
        exit

    # Splice in ascending offset order. Every insertion point is either an
    # <article> offset or the closing </div>, so walking the document order
    # gives us that without sorting.
    out = ""
    prev = 1
    for (a = 1; a <= WN; a++) {
        pos = WSTART[a]
        if (pos in INS) {
            out = out substr(S, prev, pos - prev) INS[pos]
            prev = pos
        }
    }
    if (endpos in INS) {
        out = out substr(S, prev, endpos - prev) INS[endpos]
        prev = endpos
    }
    out = out substr(S, prev)

    # The slurp above appends a newline; drop it if the file had none.
    if (ENDNL == 0)
        out = substr(out, 1, length(out) - 1)

    printf "%s", out > OUT
    close(OUT)
}
AWK

# ---------------------------------------------------------------------------
# 1. what the default feed has
# ---------------------------------------------------------------------------
LC_ALL=C awk -v MODE=scan -v DIR="$TMPD/blocks" -f "$TMPD/pt.awk" "$DEFAULT" \
    > "$TMPD/all.tsv" || exit 1

# newest first by published date
LC_ALL=C sort -k2,2r -k1,1 "$TMPD/all.tsv" > "$TMPD/releases.tsv" || exit 1

TOTAL=$(wc -l < "$TMPD/releases.tsv" | tr -d ' ')
if [ "$TOTAL" = "0" ]; then
    echo "no release announcements found in $DEFAULT" >&2
    exit 1
fi

LATEST=$(head -n 1 "$TMPD/releases.tsv" | cut -f1)
LATEST_DATE=$(head -n 1 "$TMPD/releases.tsv" | cut -f2)
echo "default feed $DEFAULT: $TOTAL releases, latest is I2P $LATEST ($LATEST_DATE)"

CANDIDATES="$TMPD/releases.tsv"
if [ "$LATEST_ONLY" -eq 1 ]; then
    CANDIDATES="$TMPD/latest.tsv"
    head -n 1 "$TMPD/releases.tsv" > "$CANDIDATES" || exit 1
fi

# ---------------------------------------------------------------------------
# 2. which feeds to check
# ---------------------------------------------------------------------------
if [ -z "$FEEDS" ]; then
    if [ "$WANT_TRANSLATIONS" -eq 1 ]; then
        for f in "$TRANSLATIONS_DIR"/entries.*.html; do
            [ -f "$f" ] || continue
            FEEDS="$FEEDS $f"
        done
    fi
    if [ "$WANT_PLATFORMS" -eq 1 ]; then
        for os in $I2P_OSS; do
            for branch in $I2P_BRANCHES; do
                f="data/$os/$branch/entries.html"
                [ -f "$f" ] || continue
                FEEDS="$FEEDS $f"
            done
        done
    fi
fi

# ---------------------------------------------------------------------------
# 3. back-fill each one
# ---------------------------------------------------------------------------
NFED=0
NTOUCHED=0
NGRANDED=0

for feed in $FEEDS; do
    case "$feed" in
        "$DEFAULT") echo "skipping $DEFAULT (source of truth, never modified)" ; continue ;;
    esac
    if [ ! -f "$feed" ]; then
        echo "$disp: not found, skipped" >&2
        continue
    fi

    NFED=$((NFED + 1))
    # tidy display name, relative to the repo root
    disp=${feed#"$ROOT/"}
    OUT="$TMPD/out.html"
    rm -f "$OUT"

    # does the file end with a newline? command substitution eats it if so
    if [ -n "$(tail -c 1 "$feed")" ]; then ENDNL=0; else ENDNL=1; fi

    LC_ALL=C awk -v MODE=fill -v MAN="$CANDIDATES" -v DIR="$TMPD/blocks" \
        -v OUT="$OUT" -v ENDNL="$ENDNL" -f "$TMPD/pt.awk" "$feed" \
        > "$TMPD/report" || exit 1

    if [ ! -s "$TMPD/report" ]; then
        echo "$disp: up to date"
        continue
    fi

    NGRANDED=$((NGRANDED + $(wc -l < "$TMPD/report" | tr -d ' ')))

    if [ "$DRY" -eq 1 ]; then
        echo "$disp: missing$(sed -e 's/^ADDED\t/ /' -e 's/\t/ (published /' -e 's/$/)/' "$TMPD/report" | tr -s '\n' ' ')"
        continue
    fi

    if [ ! -f "$OUT" ]; then
        echo "$disp: FAILED to build the updated feed" >&2
        exit 1
    fi

    # cat into the target keeps its permissions and inode
    cat "$OUT" > "$feed" || exit 1
    NTOUCHED=$((NTOUCHED + 1))
    echo "$disp: added$(sed -e 's/^ADDED\t/ /' -e 's/\t/ (published /' -e 's/$/)/' "$TMPD/report" | tr -s '\n' ' ')"
done

echo
if [ "$DRY" -eq 1 ]; then
    echo "dry run: $NFED feed(s) checked, $NGRANDED release announcement(s) missing, nothing written"
else
    echo "done: $NFED feed(s) checked, $NTOUCHED updated, $NGRANDED release announcement(s) back-filled"
    if [ "$NTOUCHED" -gt 0 ]; then
        echo "run ./validate_html.sh and regenerate the feeds with ./news.sh"
    fi
fi
