#!/usr/bin/env bash
#
# burn-audio-cd.sh -- burn a CUE sheet (BIN/WAV/FLAC/MP3 sides) to a Red Book
# audio CD that plays in standalone CD players.
#
# Why this exists: a raw .bin is headerless, so nothing in the file says
# "44.1 kHz, 16-bit, stereo, little-endian". cdrecord assumes *big-endian* for
# headerless audio input, while riptape writes *little-endian* -- burn the .bin
# directly and every sample comes out byte-swapped, which sounds like loud
# digital static. This script splits each side into per-track WAV files first.
# A WAV header states the rate, width, channel count and byte order explicitly,
# so no tool downstream has to guess.
#
# Usage: ./burn-audio-cd.sh [options] <album.cue>
# Example: ./burn-audio-cd.sh -d /dev/sr0 -s 4 -y ripped/album.cue
#
set -euo pipefail

DEVICE=""          # empty: pick the drive holding a blank CD automatically
SPEED=8
NO_BURN=0
KEEP=0
ASSUME_YES=0
BLANK=0
OUTDIR=""
WORK=""

usage() {
    cat <<'EOF'
Usage: burn-audio-cd.sh [options] <album.cue>
Example: burn-audio-cd.sh -d /dev/sr0 -s 4 -y ripped/album.cue

Converts every AUDIO track in the cue to CD-DA WAV (44.1 kHz / 16-bit / stereo),
burns them disc-at-once as an audio CD, then removes the temporary WAVs.

Options:
  -d DEVICE   Burner device            (default: auto -- every optical drive
                                        is checked and the one holding a
                                        blank CD-R/CD-RW is used)
  -s SPEED    Write speed              (default: 8 -- low speed reads back
                                        more reliably in old players)
  -o DIR      Write WAVs to DIR and keep them (implies -k)
  -n          Convert only, do not burn (implies -k). Use this to audition
              the WAVs before spending a disc.
  -B          Blank a CD-RW before writing
  -k          Keep the temporary WAVs and print their location
  -y          Do not ask for confirmation before burning
  -h          Show this help

Notes:
  * Burns in DAO/SAO mode, so tracks are gapless and the disc is finalized.
  * Data tracks (MODE1/MODE2) in a mixed-mode cue are skipped, not burned.
  * If the cue has PERFORMER/TITLE/SONGWRITER/COMPOSER/ARRANGER/MESSAGE
    lines (album- and/or track-level), or an album CATALOG (UPC/EAN) or
    per-track ISRC code, that data is burned to the disc as CD-TEXT
    (CATALOG and ISRC are written to the Q sub-channel regardless of
    CD-TEXT support). Needs a CD-TEXT capable burner and drive to read the
    rest back; discs still play fine without either.
  * Before converting, every optical drive is listed with the disc it holds,
    and the burn is refused unless the chosen drive holds a blank CD-R or
    CD-RW (or, with -B, any CD-RW). The disc is checked again just before
    writing, in case it was swapped during conversion.
  * Use CD-R, not CD-RW -- many standalone players cannot read CD-RW.
EOF
}

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
    if [[ -n "$WORK" && -d "$WORK" ]]; then
        if (( KEEP )); then
            log "WAVs kept in: $WORK"
        else
            rm -rf -- "$WORK"
        fi
    fi
}
trap cleanup EXIT

while getopts ":d:s:o:nBkyh" opt; do
    case $opt in
        d) DEVICE=$OPTARG ;;
        s) SPEED=$OPTARG ;;
        o) OUTDIR=$OPTARG; KEEP=1 ;;
        n) NO_BURN=1; KEEP=1 ;;
        B) BLANK=1 ;;
        k) KEEP=1 ;;
        y) ASSUME_YES=1 ;;
        h) usage; exit 0 ;;
        :) die "option -$OPTARG requires an argument" ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

[[ $# -eq 1 ]] || { usage >&2; exit 2; }
CUE=$1
[[ -f $CUE ]] || die "no such cue sheet: $CUE"
CUEDIR=$(cd -- "$(dirname -- "$CUE")" && pwd)

command -v ffmpeg  >/dev/null || die "ffmpeg is required"
command -v ffprobe >/dev/null || die "ffprobe is required (ships with ffmpeg)"
if (( ! NO_BURN )); then
    command -v cdrdao >/dev/null || die "need cdrdao to burn (apt install cdrdao)"
fi

# ------------------------------------------------------------ find a drive --
# udev's cdrom_id probes every optical drive and the disc in it whenever media
# changes, and publishes the result as ID_CDROM_* properties. Reading those
# needs no root and does not spin the drive up the way cdrecord -minfo would.
list_drives() {
    local s
    for s in /sys/class/block/sr*; do
        [[ -e $s ]] && printf '/dev/%s\n' "${s##*/}"
    done
}

prop() { sed -n "s/^$2=//p" <<<"$1"; }

drive_model() {
    local sys="/sys/class/block/$(basename -- "$(readlink -f -- "$1")")/device"
    local v="" m=""
    [[ -r $sys/vendor ]] && v=$(<"$sys/vendor")
    [[ -r $sys/model  ]] && m=$(<"$sys/model")
    v="$v $m"
    printf '%s' "$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/[[:space:]]\{2,\}/ /g' <<<"$v")"
}

# Print a short description of the disc in drive $1; succeed only if this burn
# can go onto it: a blank CD-R/CD-RW, or any CD-RW when -B will erase it first.
check_media() {
    local dev=$1 props state kind
    props=$(udevadm info --query=property --name="$dev" 2>/dev/null) \
        || { printf 'no udev information'; return 1; }
    [[ $(prop "$props" ID_CDROM_CD_R) == 1 ]] \
        || { printf 'drive cannot write CDs'; return 1; }
    [[ $(prop "$props" ID_CDROM_MEDIA) == 1 ]] \
        || { printf 'no disc'; return 1; }

    if   [[ $(prop "$props" ID_CDROM_MEDIA_CD_R)  == 1 ]]; then kind=CD-R
    elif [[ $(prop "$props" ID_CDROM_MEDIA_CD_RW) == 1 ]]; then kind=CD-RW
    elif [[ $(prop "$props" ID_CDROM_MEDIA_CD)    == 1 ]]; then kind="pressed CD"
    elif grep -q '^ID_CDROM_MEDIA_DVD' <<<"$props";        then kind=DVD
    elif grep -q '^ID_CDROM_MEDIA_BD'  <<<"$props";        then kind=Blu-ray
    else kind="unknown disc"
    fi
    # Pressed CDs report no state at all; treat that as written.
    state=$(prop "$props" ID_CDROM_MEDIA_STATE)
    state=${state:-complete}

    case $kind:$state in
        CD-R:blank|CD-RW:blank)
            printf 'blank %s' "$kind"; return 0 ;;
        CD-RW:*)
            if (( BLANK )); then
                printf '%s (%s) -- will be erased by -B' "$kind" "$state"; return 0
            fi
            printf '%s, %s -- not blank (use -B to erase it)' "$kind" "$state"; return 1 ;;
        DVD:blank|Blu-ray:blank)
            printf 'blank %s -- audio CDs need CD-R media' "$kind"; return 1 ;;
        *)
            printf '%s, %s -- not blank' "$kind" "$state"; return 1 ;;
    esac
}

# List every drive and its disc, then settle DEVICE on one holding usable media.
select_drive() {
    local drives=() usable=() d desc mark
    if ! command -v udevadm >/dev/null; then
        warn "udevadm not found -- cannot check drives for a blank disc"
        DEVICE=${DEVICE:-/dev/sr0}
        return 0
    fi
    # Let udev finish probing a disc that was only just inserted.
    udevadm settle --timeout=10 2>/dev/null || true

    mapfile -t drives < <(list_drives)
    (( ${#drives[@]} > 0 )) || die "no optical drives found (no /dev/sr* devices)"

    log "Found ${#drives[@]} optical drive(s):"
    for d in "${drives[@]}"; do
        if desc=$(check_media "$d"); then
            usable+=("$d"); mark='*'
        else
            mark=' '
        fi
        printf '  %s %-9s %-32s %s\n' "$mark" "$d" "$(drive_model "$d")" "$desc"
    done

    if [[ -n $DEVICE ]]; then
        [[ -e $DEVICE ]] || die "no such device: $DEVICE"
        if ! desc=$(check_media "$DEVICE"); then
            if (( ${#usable[@]} )); then
                die "$DEVICE cannot take this burn ($desc); try -d ${usable[0]}"
            fi
            die "$DEVICE cannot take this burn ($desc) -- insert a blank CD-R"
        fi
        log "Using $DEVICE: $desc"
        return 0
    fi

    case ${#usable[@]} in
        0) die "no drive holds a blank CD-R -- insert one and run again (or -d to pick a drive)" ;;
        1) DEVICE=${usable[0]} ;;
        *) DEVICE=${usable[0]}
           warn "${#usable[@]} drives hold usable discs; using $DEVICE (-d picks another)" ;;
    esac
    log "Using $DEVICE: $(check_media "$DEVICE")"
}

if (( ! NO_BURN )); then
    select_drive
fi

# ---------------------------------------------------------------- parse cue --
# Flatten the cue into tab-separated records so bash never has to tokenize a
# filename containing spaces. FILE lines carry the name in quotes; TRACK and
# INDEX lines are positional.
parse_cue() {
    awk '
    /^[[:space:]]*FILE[[:space:]]/ {
        if (match($0, /"[^"]*"/)) {
            fname = substr($0, RSTART + 1, RLENGTH - 2)
            rest  = substr($0, RSTART + RLENGTH)
        } else {                       # unquoted filename: no spaces allowed
            sub(/^[[:space:]]*FILE[[:space:]]+/, "")
            fname = $1
            rest  = substr($0, length($1) + 1)
        }
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", rest)
        if (rest == "") rest = "BINARY"
        print "FILE\t" fname "\t" toupper(rest)
        next
    }
    /^[[:space:]]*TRACK[[:space:]]/ { print "TRACK\t" $2 "\t" toupper($3); in_track = 1; next }
    /^[[:space:]]*INDEX[[:space:]]/ { print "INDEX\t" $2 "\t" $3; next }
    # PERFORMER/TITLE above the first TRACK line describe the album; the same
    # keywords inside a TRACK block describe that one track.
    /^[[:space:]]*PERFORMER[[:space:]]/ {
        val = ""
        if (match($0, /"[^"]*"/)) val = substr($0, RSTART + 1, RLENGTH - 2)
        print (in_track ? "TPERF" : "APERF") "\t" val
        next
    }
    /^[[:space:]]*TITLE[[:space:]]/ {
        val = ""
        if (match($0, /"[^"]*"/)) val = substr($0, RSTART + 1, RLENGTH - 2)
        print (in_track ? "TTITLE" : "ATITLE") "\t" val
        next
    }
    /^[[:space:]]*SONGWRITER[[:space:]]/ {
        val = ""
        if (match($0, /"[^"]*"/)) val = substr($0, RSTART + 1, RLENGTH - 2)
        print (in_track ? "TSONGWRITER" : "ASONGWRITER") "\t" val
        next
    }
    /^[[:space:]]*COMPOSER[[:space:]]/ {
        val = ""
        if (match($0, /"[^"]*"/)) val = substr($0, RSTART + 1, RLENGTH - 2)
        print (in_track ? "TCOMPOSER" : "ACOMPOSER") "\t" val
        next
    }
    /^[[:space:]]*ARRANGER[[:space:]]/ {
        val = ""
        if (match($0, /"[^"]*"/)) val = substr($0, RSTART + 1, RLENGTH - 2)
        print (in_track ? "TARRANGER" : "AARRANGER") "\t" val
        next
    }
    /^[[:space:]]*MESSAGE[[:space:]]/ {
        val = ""
        if (match($0, /"[^"]*"/)) val = substr($0, RSTART + 1, RLENGTH - 2)
        print (in_track ? "TMESSAGE" : "AMESSAGE") "\t" val
        next
    }
    # ISRC and CATALOG codes are bare (no quotes). ISRC is only ever valid
    # inside a TRACK block; CATALOG (the album UPC/EAN) only above one.
    /^[[:space:]]*ISRC[[:space:]]/    { print "TISRC\t" $2; next }
    /^[[:space:]]*CATALOG[[:space:]]/ { print "ACATALOG\t" $2; next }
    ' "$1"
}

T_FILE=(); T_FTYPE=(); T_NUM=(); T_TYPE=(); T_I0=(); T_I1=(); T_TITLE=(); T_PERF=()
T_ISRC=(); T_SONGWRITER=(); T_COMPOSER=(); T_ARRANGER=(); T_MESSAGE=()
n=0
cur_file=""; cur_ftype=""
ALBUM_TITLE=""; ALBUM_PERFORMER=""; ALBUM_SONGWRITER=""
ALBUM_COMPOSER=""; ALBUM_ARRANGER=""; ALBUM_MESSAGE=""; ALBUM_CATALOG=""
while IFS=$'\t' read -r kind a b; do
    case $kind in
        FILE)
            cur_file=$a; cur_ftype=$b
            ;;
        TRACK)
            [[ -n $cur_file ]] || die "cue has a TRACK before any FILE line"
            n=$((n + 1))
            T_FILE[n]=$cur_file; T_FTYPE[n]=$cur_ftype
            T_NUM[n]=$a;         T_TYPE[n]=$b
            T_I0[n]="";          T_I1[n]=""
            T_TITLE[n]="";       T_PERF[n]=""
            T_ISRC[n]="";        T_SONGWRITER[n]=""
            T_COMPOSER[n]="";    T_ARRANGER[n]=""
            T_MESSAGE[n]=""
            ;;
        INDEX)
            (( n > 0 )) || continue
            case $a in
                00) T_I0[n]=$b ;;
                01) T_I1[n]=$b ;;
            esac
            ;;
        ATITLE)      ALBUM_TITLE=$a ;;
        APERF)       ALBUM_PERFORMER=$a ;;
        ASONGWRITER) ALBUM_SONGWRITER=$a ;;
        ACOMPOSER)   ALBUM_COMPOSER=$a ;;
        AARRANGER)   ALBUM_ARRANGER=$a ;;
        AMESSAGE)    ALBUM_MESSAGE=$a ;;
        ACATALOG)    ALBUM_CATALOG=$a ;;
        TTITLE)      (( n > 0 )) && T_TITLE[n]=$a ;;
        TPERF)       (( n > 0 )) && T_PERF[n]=$a ;;
        TSONGWRITER) (( n > 0 )) && T_SONGWRITER[n]=$a ;;
        TCOMPOSER)   (( n > 0 )) && T_COMPOSER[n]=$a ;;
        TARRANGER)   (( n > 0 )) && T_ARRANGER[n]=$a ;;
        TMESSAGE)    (( n > 0 )) && T_MESSAGE[n]=$a ;;
        TISRC)       (( n > 0 )) && T_ISRC[n]=$a ;;
    esac
done < <(parse_cue "$CUE")

(( n > 0 )) || die "no tracks found in $CUE"

# ------------------------------------------------------------ time helpers --
# CUE time is MM:SS:FF at 75 frames/sec. One frame is exactly one CD sector
# (2352 bytes of CD-DA), so frame counts convert to byte offsets with no
# rounding at all -- that is why raw sides are cut with dd rather than by time.
msf_to_frames() {
    local m s f
    IFS=: read -r m s f <<<"$1"
    printf '%d' $(( 10#${m:-0} * 4500 + 10#${s:-0} * 75 + 10#${f:-0} ))
}
frames_to_hms() {
    awk -v t="$1" 'BEGIN { printf "%d:%05.2f", int(t/75/60), (t/75)%60 }'
}

# ------------------------------------------------------------ plan the disc --
# Assign explicitly rather than `declare -a`: a declared-but-never-assigned
# array still counts as unset under `set -u`, which trips on ${#P_SRC[@]} when
# a cue turns out to hold no audio tracks at all.
P_SRC=(); P_RAW=(); P_START=(); P_LEN=(); P_NUM=(); P_TITLE=(); P_PERF=()
P_ISRC=(); P_SONGWRITER=(); P_COMPOSER=(); P_ARRANGER=(); P_MESSAGE=()
P_FRAMES=()
total_frames=0
skipped_data=0

for ((i = 1; i <= n; i++)); do
    if [[ ${T_TYPE[i]} != AUDIO ]]; then
        warn "skipping track ${T_NUM[i]} (${T_TYPE[i]}) -- data tracks are not burned"
        skipped_data=$((skipped_data + 1))
        continue
    fi

    src="$CUEDIR/${T_FILE[i]}"
    [[ -f $src ]] || die "cue references a missing file: ${T_FILE[i]}"

    # Byte order comes from the cue's FILE type: BINARY is little-endian,
    # MOTOROLA is big-endian. Everything else is a self-describing container.
    case ${T_FTYPE[i]} in
        BINARY)   raw=s16le ;;
        MOTOROLA) raw=s16be ;;
        *)        raw=""    ;;
    esac

    start=$(msf_to_frames "${T_I1[i]:-00:00:00}")

    # The track ends where the next track in the *same* file begins. Prefer that
    # track's INDEX 00 when present: audio between INDEX 00 and INDEX 01 is the
    # next track's pregap (riptape encodes trimmed silence there), so dropping it
    # keeps the trimmed gap off the disc.
    len=""
    if (( i < n )) && [[ ${T_FILE[i+1]} == "${T_FILE[i]}" ]]; then
        nxt=$(msf_to_frames "${T_I0[i+1]:-${T_I1[i+1]:-00:00:00}}")
        (( nxt > start )) || die "track ${T_NUM[i+1]} starts at or before track ${T_NUM[i]}"
        len=$((nxt - start))
    else
        # Last track of this file: run to EOF. Raw sides are sector-padded, so
        # the byte size divides evenly into frames.
        bytes=$(stat -c%s "$src")
        if [[ -n $raw ]]; then
            len=$((bytes / 2352 - start))
            (( len > 0 )) || die "track ${T_NUM[i]} starts past the end of ${T_FILE[i]}"
        fi
    fi

    P_SRC+=("$src"); P_RAW+=("$raw"); P_START+=("$start")
    P_LEN+=("${len:-}"); P_NUM+=("${T_NUM[i]}")
    P_TITLE+=("${T_TITLE[i]}"); P_PERF+=("${T_PERF[i]}")
    P_ISRC+=("${T_ISRC[i]}"); P_SONGWRITER+=("${T_SONGWRITER[i]}")
    P_COMPOSER+=("${T_COMPOSER[i]}"); P_ARRANGER+=("${T_ARRANGER[i]}")
    P_MESSAGE+=("${T_MESSAGE[i]}")
done

count=${#P_SRC[@]}
(( count > 0 )) || die "cue contains no audio tracks -- nothing to burn"
(( count <= 99 )) || die "an audio CD holds at most 99 tracks (cue has $count)"

# ------------------------------------------------------------------ convert --
if [[ -n $OUTDIR ]]; then
    mkdir -p -- "$OUTDIR"
    WORK=$(cd -- "$OUTDIR" && pwd)
else
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/burncd.XXXXXXXX")
fi

log "Converting $count audio track(s) to CD-DA WAV ..."
# -map_metadata -1 and -bitexact keep ffmpeg from appending a LIST/encoder chunk,
# so each file is a canonical 44-byte-header WAV. Some older burners and players
# mishandle unexpected RIFF chunks; there is no upside to carrying them here.
FFCOMMON=(-map_metadata -1 -bitexact -ar 44100 -ac 2 -c:a pcm_s16le -y)
WAVS=()
for ((k = 0; k < count; k++)); do
    out=$(printf '%s/track%02d.wav' "$WORK" $((k + 1)))
    src=${P_SRC[k]}; raw=${P_RAW[k]}; start=${P_START[k]}; len=${P_LEN[k]}

    if [[ -n $raw ]]; then
        # Exact sector arithmetic, then let ffmpeg attach a real WAV header.
        dd if="$src" bs=2352 skip="$start" ${len:+count="$len"} status=none \
          | ffmpeg -v error -f "$raw" -ar 44100 -ac 2 -i - "${FFCOMMON[@]}" "$out"
    else
        # Compressed/containered side: seek on the output so the cut is
        # sample-accurate, and force the Red Book rate/width/channel count.
        ss=$(awk -v f="$start" 'BEGIN { printf "%.6f", f/75 }')
        if [[ -n $len ]]; then
            tt=$(awk -v f="$len" 'BEGIN { printf "%.6f", f/75 }')
            ffmpeg -v error -i "$src" -ss "$ss" -t "$tt" "${FFCOMMON[@]}" "$out"
        else
            ffmpeg -v error -i "$src" -ss "$ss" "${FFCOMMON[@]}" "$out"
        fi
    fi

    [[ -s $out ]] || die "conversion produced an empty file for track ${P_NUM[k]}"

    # Trust the produced header, not the plan: this is what actually gets burned.
    # ffprobe emits these keys in its own order, so match on the key names.
    probe=$(ffprobe -v error -select_streams a:0 \
        -show_entries stream=sample_rate,channels,sample_fmt,duration_ts \
        -of default=nw=1 "$out")
    rate=$(sed -n 's/^sample_rate=//p'  <<<"$probe")
    ch=$(  sed -n 's/^channels=//p'     <<<"$probe")
    fmt=$( sed -n 's/^sample_fmt=//p'   <<<"$probe")
    samples=$(sed -n 's/^duration_ts=//p' <<<"$probe")
    [[ $rate == 44100 && $ch == 2 && $fmt == s16 ]] \
        || die "track ${P_NUM[k]} came out as ${rate}Hz/${ch}ch/${fmt}, not 44100/2/s16"

    # 44100 samples/sec over 75 frames/sec = 588 samples per CD sector. A
    # partial last sector is padded with silence on the disc, so round up.
    frames=$(( (samples + 587) / 588 ))
    total_frames=$((total_frames + frames))
    WAVS+=("$out"); P_FRAMES+=("$frames")
    title_suffix=""
    [[ -n ${P_TITLE[k]} ]] && title_suffix=" -- ${P_TITLE[k]}"
    printf '    %02d  %8s  %s%s\n' "$((k + 1))" "$(frames_to_hms "$frames")" \
        "$(basename -- "$src")" "$title_suffix"
done

log "Total running time: $(frames_to_hms "$total_frames") in $count track(s)"
(( skipped_data == 0 )) || warn "$skipped_data data track(s) were skipped; track numbers on the disc will not match the cue"

# ---------------------------------------------------------------- toc file --
# cdrdao burns from its own TOC format: one FILE per track (no joining), plus
# optional CD_TEXT blocks, ISRC codes and an album CATALOG. Track numbers are
# sequential because data tracks were dropped.
toc_str() {   # quote a value for a TOC string: drop ", escape backslashes
    local s=${1//\"/}
    printf '"%s"' "${s//\\/\\\\}"
}

# Which CD-TEXT fields are used anywhere? A field that appears at all is
# written for the album and for every track (empty where missing): CD-TEXT
# readers expect each pack type to cover the whole disc.
TEXT_FIELDS=()
for f in TITLE PERFORMER SONGWRITER COMPOSER ARRANGER MESSAGE; do
    case $f in
        TITLE)      a=$ALBUM_TITLE;      ref='P_TITLE' ;;
        PERFORMER)  a=$ALBUM_PERFORMER;  ref='P_PERF' ;;
        SONGWRITER) a=$ALBUM_SONGWRITER; ref='P_SONGWRITER' ;;
        COMPOSER)   a=$ALBUM_COMPOSER;   ref='P_COMPOSER' ;;
        ARRANGER)   a=$ALBUM_ARRANGER;   ref='P_ARRANGER' ;;
        MESSAGE)    a=$ALBUM_MESSAGE;    ref='P_MESSAGE' ;;
    esac
    used=0; [[ -n $a ]] && used=1
    declare -n arr=$ref
    for ((k = 0; k < count; k++)); do [[ -n ${arr[k]} ]] && used=1; done
    unset -n arr
    (( used )) && TEXT_FIELDS+=("$f")
done

HAVE_CODES=0
[[ -n $ALBUM_CATALOG ]] && HAVE_CODES=1
for ((k = 0; k < count; k++)); do [[ -n ${P_ISRC[k]} ]] && HAVE_CODES=1; done

# Value of CD-TEXT field $1 for the album (track index $2 empty) or a track.
text_value() {
    local f=$1 k=${2:-}
    if [[ -z $k ]]; then
        case $f in
            TITLE) printf '%s' "$ALBUM_TITLE" ;;          PERFORMER) printf '%s' "$ALBUM_PERFORMER" ;;
            SONGWRITER) printf '%s' "$ALBUM_SONGWRITER" ;; COMPOSER) printf '%s' "$ALBUM_COMPOSER" ;;
            ARRANGER) printf '%s' "$ALBUM_ARRANGER" ;;     MESSAGE) printf '%s' "$ALBUM_MESSAGE" ;;
        esac
    else
        case $f in
            TITLE) printf '%s' "${P_TITLE[k]}" ;;           PERFORMER) printf '%s' "${P_PERF[k]}" ;;
            SONGWRITER) printf '%s' "${P_SONGWRITER[k]}" ;; COMPOSER) printf '%s' "${P_COMPOSER[k]}" ;;
            ARRANGER) printf '%s' "${P_ARRANGER[k]}" ;;     MESSAGE) printf '%s' "${P_MESSAGE[k]}" ;;
        esac
    fi
}

TOC="$WORK/burn.toc"
{
    printf 'CD_DA\n\n'
    # CATALOG is the album's 13-digit UPC/EAN; it goes in the Q sub-channel.
    [[ -n $ALBUM_CATALOG ]] && printf 'CATALOG "%s"\n\n' "$ALBUM_CATALOG"
    if (( ${#TEXT_FIELDS[@]} )); then
        printf 'CD_TEXT {\n  LANGUAGE_MAP { 0 : EN }\n  LANGUAGE 0 {\n'
        for f in "${TEXT_FIELDS[@]}"; do
            printf '    %s %s\n' "$f" "$(toc_str "$(text_value "$f")")"
        done
        printf '  }\n}\n\n'
    fi
    for ((k = 0; k < count; k++)); do
        printf 'TRACK AUDIO\n'
        [[ -n ${P_ISRC[k]} ]] && printf 'ISRC "%s"\n' "${P_ISRC[k]}"
        if (( ${#TEXT_FIELDS[@]} )); then
            printf 'CD_TEXT {\n  LANGUAGE 0 {\n'
            for f in "${TEXT_FIELDS[@]}"; do
                printf '    %s %s\n' "$f" "$(toc_str "$(text_value "$f" "$k")")"
            done
            printf '  }\n}\n'
        fi
        # FILE "<wav>" 0 -- whole file from its start. cdrdao reads the WAV
        # header and pads a partial last sector with silence.
        printf 'FILE %s 0\n\n' "$(toc_str "${WAVS[k]}")"
    done
} > "$TOC"

# Parse the TOC now, so a malformed one fails before the confirmation prompt
# rather than after the disc is committed.
if command -v cdrdao >/dev/null; then
    cdrdao show-toc "$TOC" >/dev/null 2>"$WORK/toc-check.log" \
        || { KEEP=1; cat "$WORK/toc-check.log" >&2; die "cdrdao rejected the generated TOC: $TOC"; }
fi

(( ${#TEXT_FIELDS[@]} )) && log "CD-TEXT (${TEXT_FIELDS[*]}) found in cue sheet -- will write it to the disc"
(( HAVE_CODES ))         && log "ISRC/CATALOG codes found in cue sheet -- will write them to the disc"

# 80-minute media holds 360000 frames. Overburning past that needs a compliant
# drive and blank, and standalone players often mistrack the tail.
if (( total_frames > 360000 )); then
    warn "running time exceeds 80 minutes -- this will not fit on standard media"
elif (( total_frames > 333000 )); then
    warn "running time exceeds 74 minutes -- needs 80-minute media"
fi

if (( NO_BURN )); then
    log "Conversion only (-n). Audition these, then burn without -n."
    exit 0
fi

# --------------------------------------------------------------------- burn --
if [[ ! -w $DEVICE ]]; then
    warn "$DEVICE is not writable by $(id -un); if the burn fails, add yourself"
    warn "to the cdrom group:  sudo usermod -aG cdrom $(id -un)   (then re-login)"
fi

if (( ! ASSUME_YES )); then
    printf '\n'
    log "About to burn $count track(s) to $DEVICE at ${SPEED}x. This erases nothing"
    log "but consumes a blank disc. Use CD-R, not CD-RW."
    # Prefer the terminal so a piped stdin does not silently answer for the
    # user; with no terminal at all the read fails and the default (no) stands.
    reply=""
    # /dev/tty can exist yet fail to open (no controlling terminal), so probe it
    # in a subshell where the failure message goes nowhere.
    if ( : </dev/tty ) 2>/dev/null; then
        read -r -p "Proceed? [y/N] " reply </dev/tty || reply=""
    else
        read -r -p "Proceed? [y/N] " reply || reply=""
    fi
    [[ $reply == [yY]* ]] || { log "Aborted; nothing was written. (-y skips this prompt.)"; exit 0; }
fi

# The conversion can take a while; make sure nobody swapped the disc meanwhile.
if command -v udevadm >/dev/null; then
    udevadm settle --timeout=10 2>/dev/null || true
    desc=$(check_media "$DEVICE") || die "$DEVICE no longer holds a usable disc ($desc); nothing was written"
fi

if (( BLANK )); then
    log "Blanking disc ..."
    cdrdao blank --device "$DEVICE" --blank-mode minimal || die "blanking failed"
fi

log "Burning (disc-at-once) ..."
# cdrdao always writes disc-at-once: gapless tracks and a finalized,
# player-readable TOC. It needs no locked memory (unlike wodim, whose
# mlockall() fails under a normal user's 8 MiB RLIMIT_MEMLOCK) and asks the
# drive for its write modes instead of guessing (wodim wrongly reports "Drive
# does not support SAO recording" on some newer drives).
# --eject   tray out on success, which also confirms the write completed
# -n        skip cdrdao's 10-second "last chance to abort" pause; we asked above
if ! cdrdao write --device "$DEVICE" --speed "$SPEED" --eject -n "$TOC"; then
    # Hold on to the converted WAVs so a retry does not repeat the conversion.
    # cdrdao refuses to start on a disc it cannot fully write, so many failures
    # leave the disc untouched -- check before throwing it away.
    KEEP=1
    warn "if the disc reports 0 capacity after an aborted run, eject and reinsert it"
    die "burn failed -- check the disc with: cdrdao disk-info --device $DEVICE; retry with: cdrdao write --device $DEVICE --speed $SPEED --eject $TOC"
fi

log "Done. Verify by reinserting the disc: it should show Track01.cda, Track02.cda, ..."
log "If it mounts as a data volume instead, the burn mode was wrong."
