#!/data/data/com.termux/files/usr/bin/bash
#
# Restore HEIC Metadata
# Version: 0.4.1
#
# Restores JPEG-compatible photographic metadata from Samsung HEIC
# originals to Google Photos-edited JPEGs.
#
# Original HEIC and edited JPEG files are NEVER modified.
#
# Output:
#   restored/<run-id>/       Restored JPEGs
#   reports/recovery_<id>/   Inventories, logs and comparisons
#
# Requirements:
#   bash, exiftool, perl (JSON::PP and Digest::SHA), sha256sum, djpeg, cjpeg
#
# FileModifyDate is handled separately from embedded EXIF/XMP dates.

set -Eeuo pipefail
shopt -s nullglob nocaseglob

VERSION="0.4.1"
WORKDIR="$HOME/storage/shared/Documents/EXIFTool"
SCRIPT_DIR="$HOME/storage/shared/Documents/Termux Scripts/EXIFTool"
REPORT_DIR="$WORKDIR/reports"
RESTORE_FILE_MODIFY_DATE=1

usage() {
    cat <<'EOF'
Restore HEIC Metadata

Usage:
  bash "Restore HEIC Metadata.sh" [option]

Options:
  --file-date       Restore filesystem FileModifyDate from original HEIC
                    (default)
  --no-file-date    Do not restore filesystem FileModifyDate
  --help            Show this help

Original and edited source files are never modified.
EOF
}

while (($#)); do
    case "$1" in
        --file-date)
            RESTORE_FILE_MODIFY_DATE=1
            ;;
        --no-file-date)
            RESTORE_FILE_MODIFY_DATE=0
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage
            exit 2
            ;;
    esac
    shift
done

die() {
    echo "ERROR: $*" >&2
    exit 1
}

for command in exiftool perl sha256sum cmp cp mv mkdir rm date awk basename sed tail cat grep head djpeg cjpeg; do
    command -v "$command" >/dev/null 2>&1 ||
        die "Required command not found: $command"
done

[[ -d "$WORKDIR" ]] || die "Working directory not found: $WORKDIR"
[[ -d "$WORKDIR/." ]] || die "Cannot access working directory."
[[ -f "$SCRIPT_DIR/Restore Samsung UTC In Place.pl" ]] || die "Required Samsung UTC helper not found."
[[ -f "$SCRIPT_DIR/Create EXIF Thumbnail.pl" ]] || die "Required EXIF thumbnail helper not found."
perl -c "$SCRIPT_DIR/Create EXIF Thumbnail.pl" >/dev/null 2>&1 || die "EXIF thumbnail helper syntax check failed."
[[ -f "$SCRIPT_DIR/Build Restore Metadata Report.sh" ]] || die "Required cumulative report builder not found."

perl -MJSON::PP -MDigest::SHA -MImage::ExifTool -e 'exit 0' 2>/dev/null ||
die "One or more required Perl modules are unavailable (JSON::PP, Digest::SHA, Image::ExifTool)."

RUN_ID="$(date '+%Y%m%d_%H%M%S')_$$"
REPORT="$REPORT_DIR/recovery_$RUN_ID"
OUTPUT="$WORKDIR/restored/$RUN_ID"

mkdir -p "$REPORT_DIR" "$WORKDIR/restored"
mkdir "$REPORT" "$OUTPUT" ||
    die "Could not create unique run directories."

EXIFTOOL_VERSION="$(exiftool -ver 2>/dev/null || echo unknown)"

cat > "$REPORT/README.txt" <<EOF
Restore HEIC Metadata
Version: $VERSION
Run: $RUN_ID
ExifTool: $EXIFTOOL_VERSION

SOURCE SAFETY
Original HEIC and edited JPEG files are not modified.
Restoration is performed on temporary copies.

METADATA POLICY
- Copy compatible EXIF, GPS, XMP and IPTC metadata from the HEIC.
- Do not copy Samsung MakerNotes or proprietary HEIC trailer structures.
- Do not copy original image orientation.
- Set restored JPEG Orientation to 1.
- Preserve edited JPEG dimensions and JPEG coding characteristics.
- Preserve the edited JPEG ICC profile.
- Remove only XMP-photoshop:Credit and
  XMP-iptcExt:DigitalSourceType.
- Preserve other edited-only metadata.
- FileModifyDate is restored from embedded creation metadata or filename.

FILEMODIFYDATE
Restore filesystem timestamp from embedded date/filename: $RESTORE_FILE_MODIFY_DATE

INTEGRITY
The JPEG coding-stream fingerprint compares coding-critical JPEG
segments and compressed scan data while excluding metadata APP
segments and comments. ICC profile and dimensions are checked
separately. This is not a decoded-pixel comparison.
EOF

echo "=================================================="
echo " Restore HEIC Metadata v$VERSION"
echo "=================================================="
echo "ExifTool: $EXIFTOOL_VERSION"
echo "Working directory: $WORKDIR"
echo "Report directory:  $REPORT"
echo "Output directory:  $OUTPUT"
echo "Restore FileModifyDate: $RESTORE_FILE_MODIFY_DATE"
echo

# --------------------------------------------------
# Helpers
# --------------------------------------------------

sha_file() {
    sha256sum "$1" | awk '{print $1}'
}

jpeg_dimensions() {
    exiftool -s3 -ImageWidth -ImageHeight "$1" 2>/dev/null |
        awk 'NR == 1 { w=$0 } NR == 2 { print w "x" $0 }'
}

icc_hash() {
    exiftool -b -ICC_Profile "$1" 2>/dev/null |
        sha256sum | awk '{print $1}'
}

# Fingerprint the JPEG coding structure and compressed scan data.
#
# Included:
#   SOF, DQT, DHT, DRI, SOS headers, entropy-coded scan bytes,
#   restart markers, APP0/JFIF, and other non-metadata markers.
#
# Excluded:
#   APP1-APP15 metadata segments and COM comments.
#
# ICC is checked independently.
#
# Supports multiple scans, including progressive JPEGs.

jpeg_fingerprint() {
    perl - "$1" <<'PERL'
use strict;
use warnings;
use Digest::SHA;

my $path = shift @ARGV or die "Missing JPEG path\n";

open my $fh, '<:raw', $path or die "Cannot open $path: $!\n";

sub read_exact {
    my ($fh, $n) = @_;
    my $data = '';
    while (length($data) < $n) {
        my $got = read($fh, my $chunk, $n - length($data));
        die "Unexpected end of JPEG\n" unless defined($got) && $got > 0;
        $data .= $chunk;
    }
    return $data;
}

sub read_byte {
    my ($fh) = @_;
    my $got = read($fh, my $byte, 1);
    return undef unless defined($got) && $got == 1;
    return $byte;
}

my $soi = read_exact($fh, 2);
die "Not a JPEG (missing SOI)\n" unless $soi eq "\xFF\xD8";

my $sha = Digest::SHA->new(256);
$sha->add("JPEG-CODING-FINGERPRINT-v1");
$sha->add($soi);

my $scan_count = 0;
my $eoi_found = 0;

while (!$eoi_found) {
    my $first = read_byte($fh);
    die "Unexpected EOF before EOI\n" unless defined $first;
    die "Invalid JPEG marker boundary\n" unless $first eq "\xFF";

    my $code = read_byte($fh);
    die "Unexpected EOF in marker\n" unless defined $code;

    # Skip marker fill bytes.
    while ($code eq "\xFF") {
        $code = read_byte($fh);
        die "Unexpected EOF in marker fill\n" unless defined $code;
    }

    die "Invalid stuffed byte outside scan\n" if $code eq "\x00";

    my $marker = ord($code);

    if ($marker == 0xD9) {
        $sha->add("\xFF\xD9");
        $eoi_found = 1;
        last;
    }

    # Standalone markers.
    if ($marker == 0xD8 || $marker == 0x01 ||
        ($marker >= 0xD0 && $marker <= 0xD7)) {
        $sha->add("\xFF" . $code);
        next;
    }

    my $length_bytes = read_exact($fh, 2);
    my $length = unpack('n', $length_bytes);

    die "Invalid JPEG segment length\n" if $length < 2;

    my $payload = read_exact($fh, $length - 2);

    if ($marker == 0xDA) {
        # Start of Scan: include marker, header and scan data.
        $sha->add("\xFF" . $code . $length_bytes . $payload);
        $scan_count++;

        while (1) {
            my $position = tell($fh);
            my $byte = read_byte($fh);

            die "Unexpected EOF inside JPEG scan\n"
                unless defined $byte;

            if ($byte ne "\xFF") {
                $sha->add($byte);
                next;
            }

            my $next = read_byte($fh);
            die "Unexpected EOF after scan FF byte\n"
                unless defined $next;

            # Stuffed FF byte or restart marker: part of scan data.
            if ($next eq "\x00" ||
                (ord($next) >= 0xD0 && ord($next) <= 0xD7)) {
                $sha->add("\xFF" . $next);
                next;
            }

            # The next marker terminates this scan.
            # Rewind so the outer marker parser handles it.
            seek($fh, $position, 0)
                or die "Cannot seek to next JPEG marker\n";
            last;
        }

        next;
    }

    # APP1-APP15 and COM are metadata/comment segments.
    # APP0/JFIF is retained in the fingerprint.
    if (($marker >= 0xE1 && $marker <= 0xEF) ||
        $marker == 0xFE) {
        next;
    }

    # Include all other coding-critical marker segments.
    $sha->add("\xFF" . $code . $length_bytes . $payload);
}

die "No JPEG scan found\n" unless $scan_count > 0;

print $sha->hexdigest, "\n";
PERL
}

inventory() {
    local source="$1"
    local destination="$2"
    local log="$3"

    exiftool -a -u -U -ee3 -G0:1:2 -s -json \
        "$source" > "$destination" 2> "$log"
}

# Resolve filesystem timestamp from the original's embedded capture/creation date,
# falling back to a timestamp encoded in its filename. Never use source mtime:
# moving the HEIC into this work directory changes that filesystem timestamp.
FILE_DATE_VALUE=""
FILE_DATE_SOURCE=""

resolve_file_modify_date() {
    local source="$1"
    local filename="$2"
    local report="$3"
    local tag value normalized

    # Prefer actual capture/creation metadata. The order is intentional.
    for tag in "DateTimeOriginal" "CreateDate" "XMP:DateCreated" "QuickTime:CreateDate" "QuickTime:MediaCreateDate"; do
        value="$(exiftool -s3 -d '%Y-%m-%d %H:%M:%S' "-$tag" "$source" 2>/dev/null | head -n1 || true)"
        [[ -n "$value" ]] || continue

        if normalized="$(date -d "$value" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" && [[ "$normalized" == "$value" ]]; then
            FILE_DATE_VALUE="$(date -d "$value" '+%Y:%m:%d %H:%M:%S')"
            FILE_DATE_SOURCE="embedded:$tag"
            {
                echo "FILEMODIFYDATE_SOURCE=$FILE_DATE_SOURCE"
                echo "FILEMODIFYDATE_VALUE=$FILE_DATE_VALUE"
            } > "$report"
            return 0
        fi
    done

    # Common Samsung/Android filename forms: YYYYMMDD_HHMMSS and
    # YYYY-MM-DD_HH-MM-SS. A date-only filename uses midnight.
    if [[ "$filename" =~ ([12][0-9]{3})([01][0-9])([0-3][0-9])[_-]?([0-2][0-9])([0-5][0-9])([0-5][0-9]) ]]; then
        value="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}"
        if normalized="$(date -d "$value" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" && [[ "$normalized" == "$value" ]]; then
            FILE_DATE_VALUE="$(date -d "$value" '+%Y:%m:%d %H:%M:%S')"
            FILE_DATE_VALUE="$normalized"
            FILE_DATE_SOURCE="filename:datetime"
            {
                echo "FILEMODIFYDATE_SOURCE=$FILE_DATE_SOURCE"
                echo "FILEMODIFYDATE_VALUE=$FILE_DATE_VALUE"
            } > "$report"
            return 0
        fi
    elif [[ "$filename" =~ ([12][0-9]{3})-([01][0-9])-([0-3][0-9])[_T]([0-2][0-9])-([0-5][0-9])-([0-5][0-9]) ]]; then
        value="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}"
        if normalized="$(date -d "$value" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" && [[ "$normalized" == "$value" ]]; then
            FILE_DATE_VALUE="$(date -d "$value" '+%Y:%m:%d %H:%M:%S')"
            FILE_DATE_SOURCE="filename:datetime"
            {
                echo "FILEMODIFYDATE_SOURCE=$FILE_DATE_SOURCE"
                echo "FILEMODIFYDATE_VALUE=$FILE_DATE_VALUE"
            } > "$report"
            return 0
        fi
    elif [[ "$filename" =~ ([12][0-9]{3})[-_]([01][0-9])[-_]([0-3][0-9]) ]]; then
        value="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} 00:00:00"
        if normalized="$(date -d "$value" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" && [[ "$normalized" == "$value" ]]; then
            FILE_DATE_VALUE="$(date -d "$value" '+%Y:%m:%d %H:%M:%S')"
            FILE_DATE_SOURCE="filename:date-only"
            {
                echo "FILEMODIFYDATE_SOURCE=$FILE_DATE_SOURCE"
                echo "FILEMODIFYDATE_VALUE=$FILE_DATE_VALUE"
            } > "$report"
            return 0
        fi
    fi

    FILE_DATE_VALUE=""
    FILE_DATE_SOURCE="unavailable"
    {
        echo "FILEMODIFYDATE_SOURCE=$FILE_DATE_SOURCE"
        echo "FILEMODIFYDATE_VALUE="
        echo "ERROR=No valid embedded creation/capture date or filename date found; source FileModifyDate was deliberately not used."
    } > "$report"
    return 1
}

compare_json() {
    local pair="$1"
    local original_json="$2"
    local restored_json="$3"
    local destination="$4"

    perl - "$pair" "$original_json" "$restored_json" \
        "$destination" <<'PERL'
use strict;
use warnings;
use JSON::PP;

my ($pair, $original_path, $restored_path, $output_path) = @ARGV;

sub load_json {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "Cannot open $path: $!\n";
    local $/;
    my $json = <$fh>;
    close $fh;
    my $data = decode_json($json);
    die "Unexpected JSON structure in $path\n"
        unless ref($data) eq 'ARRAY' && ref($data->[0]) eq 'HASH';
    return $data->[0];
}

my $original = load_json($original_path);
my $restored = load_json($restored_path);

delete $original->{SourceFile};
delete $restored->{SourceFile};

my %keys = map { $_ => 1 } (keys %$original, keys %$restored);

open my $out, '>:encoding(UTF-8)', $output_path
    or die "Cannot write $output_path: $!\n";

print $out "Pair\tClassification\tTag\tOriginalValue\tRestoredValue\n";

my $json = JSON::PP->new->canonical(1);

for my $key (sort keys %keys) {
    my $has_original = exists $original->{$key};
    my $has_restored = exists $restored->{$key};

    my ($classification, $old, $new);

    if ($has_original && $has_restored) {
        $old = $json->encode($original->{$key});
        $new = $json->encode($restored->{$key});
        $classification = ($old eq $new) ? 'Matching' : 'Changed';
    }
    elsif ($has_original) {
        $classification = 'Original-only';
        $old = $json->encode($original->{$key});
        $new = '';
    }
    else {
        $classification = 'Restored-only';
        $old = '';
        $new = $json->encode($restored->{$key});
    }

    for ($old, $new) {
        s/[\t\r\n]/ /g;
    }

    print $out join("\t", $pair, $classification, $key, $old, $new), "\n";
}

close $out;
PERL
}

# --------------------------------------------------
# Discovery and pairing
# --------------------------------------------------

originals=("$WORKDIR"/*_O*.heic)

if ((${#originals[@]} == 0)); then
    die "No *_O*.heic originals found in $WORKDIR"
fi

printf 'Pair\tStatus\tOutput\tDetails\n' > "$REPORT/results.tsv"

TOTAL=0
SUCCESS=0
FAILED=0
MISSING=0
AMBIGUOUS=0
SKIPPED=0

echo "Found ${#originals[@]} HEIC original(s)."
echo

# --------------------------------------------------
# Process each original
# --------------------------------------------------

ACTIVE_TEMP=""

cleanup_active_temp() {
    if [[ -n "$ACTIVE_TEMP" && -f "$ACTIVE_TEMP" ]]; then
        rm -f -- "$ACTIVE_TEMP"
    fi
}

trap cleanup_active_temp EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for original in "${originals[@]}"; do
    ((TOTAL+=1))

    original_base="$(basename "$original")"

    if [[ ! "$original_base" =~ ^(.+)_O([0-9]+)\.[Hh][Ee][Ii][Cc]$ ]]; then
        echo "Skipping unrecognized filename: $original_base"
        printf '%s\tSKIPPED\t\tUnrecognized filename\n' \
            "$original_base" >> "$REPORT/results.tsv"
        ((SKIPPED+=1))
        continue
    fi

    prefix="${BASH_REMATCH[1]}"
    number="${BASH_REMATCH[2]}"
    pair="${prefix}_O${number}"

    edited_matches=(
        "$WORKDIR/${prefix}_E${number}".[jJ][pP][gG]
        "$WORKDIR/${prefix}_E${number}".[jJ][pP][eE][gG]
    )

    if ((${#edited_matches[@]} == 0)); then
        echo "MISSING: $pair"
        ((MISSING+=1))
        printf '%s\tMISSING\t\tNo matching edited JPEG\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    if ((${#edited_matches[@]} > 1)); then
        echo "AMBIGUOUS: $pair (${#edited_matches[@]} edited files)"
        ((AMBIGUOUS+=1))
        printf '%s\tAMBIGUOUS\t\tMultiple edited JPEG matches\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    edited="${edited_matches[0]}"
    edited_base="$(basename "$edited")"

    echo "--------------------------------------------------"
    echo "Pair: $pair"
    echo "Original: $original_base"
    echo "Edited:   $edited_base"

    pair_report="$REPORT/$pair"
    mkdir -p "$pair_report"

    output="$OUTPUT/$edited_base"
    temp="$OUTPUT/.${edited_base}.recovery_tmp_$$.jpg"
    ACTIVE_TEMP="$temp"

    if [[ -e "$output" ]]; then
        echo "Output already exists; refusing to overwrite."
        ((FAILED+=1))
        printf '%s\tFAILED\t\tOutput already exists\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    # Record source hashes before processing.
    original_hash_before="$(sha_file "$original")"
    edited_hash_before="$(sha_file "$edited")"

    # Preserve complete metadata inventories as an audit archive.
    if ! inventory "$original" \
        "$pair_report/original.json" \
        "$pair_report/original_inventory.log"; then
        echo "Original inventory failed."
        ((FAILED+=1))
        printf '%s\tFAILED\t\tOriginal inventory failed\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    if ! inventory "$edited" \
        "$pair_report/edited_before.json" \
        "$pair_report/edited_inventory.log"; then
        echo "Edited JPEG inventory failed."
        ((FAILED+=1))
        printf '%s\tFAILED\t\tEdited inventory failed\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    # Record edited JPEG integrity baselines.
    if ! before_stream="$(jpeg_fingerprint "$edited" 2>"$pair_report/jpeg_fingerprint_before.log")"; then
        echo "Could not fingerprint the edited JPEG. Skipping."
        ((FAILED+=1))
        printf '%s\tFAILED\t\tJPEG fingerprint failed before restoration\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    before_dimensions="$(jpeg_dimensions "$edited")"
    before_icc="$(icc_hash "$edited")"

    if [[ -z "$before_dimensions" ]]; then
        echo "Could not read edited JPEG dimensions."
        ((FAILED+=1))
        printf '%s\tFAILED\t\tCould not read JPEG dimensions\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    # Work only on a temporary copy.
    if ! cp -p "$edited" "$temp"; then
        echo "Could not create temporary copy."
        ((FAILED+=1))
        printf '%s\tFAILED\t\tTemporary copy failed\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    # Confirm the temporary copy initially matches the edited source.
    if ! cmp -s "$edited" "$temp"; then
        echo "Temporary copy does not match source."
        rm -f "$temp"
        ((FAILED+=1))
        printf '%s\tFAILED\t\tTemporary copy mismatch\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    # Restore compatible metadata.
    #
    # Exclusions protect JPEG-native dimensions, orientation,
    # YCbCr positioning and Samsung MakerNotes.
    #
    # -P preserves the temporary copy's filesystem timestamp during
    # the metadata write. FileModifyDate is handled afterward.

    if ! exiftool -overwrite_original -P \
        -TagsFromFile "$original" \
        -EXIF:all \
        -GPS:all \
        -XMP:all \
        -IPTC:all \
        --MakerNotes:all \
        --IFD0:Orientation \
        --IFD0:ImageWidth \
        --IFD0:ImageHeight \
        --IFD0:YCbCrPositioning \
        --ExifIFD:ExifImageWidth \
        --ExifIFD:ExifImageHeight \
        --ExifIFD:PixelXDimension \
        --ExifIFD:PixelYDimension \
        --XMP-xmp:Toolkit \
        -IFD0:Orientation#=1 \
        -XMP-photoshop:Credit= \
        -XMP-iptcExt:DigitalSourceType= \
        "$temp" \
        > "$pair_report/restore.log" 2>&1; then

        echo "ExifTool metadata restoration failed."
        cat "$pair_report/restore.log"
        rm -f "$temp"
        ((FAILED+=1))
        printf '%s\tFAILED\t\tExifTool metadata restoration failed\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    # Restore Samsung UTC after every ExifTool write.
    utc_status="FAILED"
    trailer_status="FAILED"

    if ! perl "$SCRIPT_DIR/Restore Samsung UTC In Place.pl" \
        "$original" "$edited" "$temp" \
        > "$pair_report/samsung_utc.log" 2>&1; then

        echo "Samsung UTC restoration failed."
        cat "$pair_report/samsung_utc.log"
        rm -f "$temp"
        ((FAILED+=1))
        printf '%s\tFAILED\t\tSamsung UTC restoration failed\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    utc_status="$(sed -n 's/^UTC_STATUS=//p' "$pair_report/samsung_utc.log" | tail -n1)"
    trailer_status="$(sed -n 's/^TRAILER_STATUS=//p' "$pair_report/samsung_utc.log" | tail -n1)"

    case "$utc_status" in
        ADDED|PRESERVED|NOT_PRESENT) ;;
        *)
            echo "Invalid or missing Samsung UTC status: ${utc_status:-MISSING}"
            cat "$pair_report/samsung_utc.log"
            rm -f "$temp"
            ((FAILED+=1))
            printf '%s\tFAILED\t\tInvalid Samsung UTC helper status\n' \
                "$pair" >> "$REPORT/results.tsv"
            continue
            ;;
    esac

    case "$trailer_status" in
        CREATED|PRESERVED|NONE) ;;
        *)
            echo "Invalid or missing Samsung trailer status: ${trailer_status:-MISSING}"
            cat "$pair_report/samsung_utc.log"
            rm -f "$temp"
            ((FAILED+=1))
            printf '%s\tFAILED\t\tInvalid Samsung trailer helper status\n' \
                "$pair" >> "$REPORT/results.tsv"
            continue
            ;;
    esac

    # Restore filesystem FileModifyDate after the UTC helper's write.
    file_date_status="DISABLED"

    if ((RESTORE_FILE_MODIFY_DATE)); then
        if ! resolve_file_modify_date "$original" "$original_base" "$pair_report/file_modify_date.log"; then
            echo "No trustworthy embedded/filename date is available; refusing to copy source FileModifyDate."
            cat "$pair_report/file_modify_date.log"
            rm -f "$temp"
            ((FAILED+=1))
            printf '%s\tFAILED\t\tNo embedded or filename date available for FileModifyDate\n' \
                "$pair" >> "$REPORT/results.tsv"
            continue
        fi

        if ! exiftool -overwrite_original -P \
            "-FileModifyDate=$FILE_DATE_VALUE" \
            "$temp" \
            >> "$pair_report/file_modify_date.log" 2>&1; then

            echo "Filesystem timestamp restoration failed."
            cat "$pair_report/file_modify_date.log"
            rm -f "$temp"
            ((FAILED+=1))
            printf '%s\tFAILED\t\tFileModifyDate restoration failed\n' \
                "$pair" >> "$REPORT/results.tsv"
            continue
        fi

        restored_file_date="$(exiftool -s3 -d '%Y:%m:%d %H:%M:%S' -FileModifyDate "$temp" 2>/dev/null || true)"

        {
            echo "Resolved date source: $FILE_DATE_SOURCE"
            echo "Resolved date value: $FILE_DATE_VALUE"
            echo "Restored FileModifyDate: $restored_file_date"
        } >> "$pair_report/file_modify_date.log"

        if [[ -z "$FILE_DATE_VALUE" || "$FILE_DATE_VALUE" != "$restored_file_date" ]]; then
            echo "Filesystem timestamp verification failed."
            cat "$pair_report/file_modify_date.log"
            rm -f "$temp"
            ((FAILED+=1))
            printf '%s\tFAILED\t\tFileModifyDate verification failed\n' \
                "$pair" >> "$REPORT/results.tsv"
            continue
        fi

        file_date_status="VERIFIED"
    fi

    # --------------------------------------------------
    # Generate and verify an EXIF IFD1 thumbnail from the final restored JPEG.
    if ! perl "$SCRIPT_DIR/Create EXIF Thumbnail.pl" "$temp" \
        > "$pair_report/thumbnail.log" 2>&1; then
        echo "EXIF thumbnail generation failed."
        cat "$pair_report/thumbnail.log"
        rm -f "$temp"
        ((FAILED+=1))
        printf '%s\tFAILED\t\tEXIF thumbnail generation failed\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    thumbnail_status="$(sed -n 's/^THUMBNAIL_STATUS=//p' "$pair_report/thumbnail.log" | tail -n1)"
    thumbnail_width="$(sed -n 's/^THUMBNAIL_WIDTH=//p' "$pair_report/thumbnail.log" | tail -n1)"
    thumbnail_height="$(sed -n 's/^THUMBNAIL_HEIGHT=//p' "$pair_report/thumbnail.log" | tail -n1)"
    thumbnail_hash="$(sed -n 's/^THUMBNAIL_SHA256=//p' "$pair_report/thumbnail.log" | tail -n1)"
    thumbnail_length="$(exiftool -s3 -IFD1:ThumbnailLength "$temp" 2>/dev/null || true)"

    if [[ "$thumbnail_status" != "VERIFIED" ||
          ! "$thumbnail_width" =~ ^[0-9]+$ ||
          ! "$thumbnail_height" =~ ^[0-9]+$ ||
          ! "$thumbnail_hash" =~ ^[[:xdigit:]]{64}$ ||
          ! "$thumbnail_length" =~ ^[0-9]+$ ]] ||
       ((thumbnail_length == 0)); then
        echo "EXIF thumbnail verification failed."
        cat "$pair_report/thumbnail.log"
        echo "IFD1 ThumbnailLength: ${thumbnail_length:-MISSING}"
        rm -f "$temp"
        ((FAILED+=1))
        printf '%s\tFAILED\t\tEXIF thumbnail verification failed\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    # --------------------------------------------------
    # Verification
    # --------------------------------------------------

    verification_ok=1
    verification_reasons=()

    # Source files must remain byte-for-byte unchanged.
    original_hash_after="$(sha_file "$original")"
    edited_hash_after="$(sha_file "$edited")"

    if [[ "$original_hash_before" != "$original_hash_after" ]]; then
        verification_ok=0
        verification_reasons+=("Original HEIC changed")
    fi

    if [[ "$edited_hash_before" != "$edited_hash_after" ]]; then
        verification_ok=0
        verification_reasons+=("Edited JPEG source changed")
    fi

    # JPEG coding structure and compressed scan data.
    if ! after_stream="$(jpeg_fingerprint "$temp" 2>"$pair_report/jpeg_fingerprint_after.log")"; then
        verification_ok=0
        verification_reasons+=("Output JPEG fingerprint failed")
    elif [[ "$before_stream" != "$after_stream" ]]; then
        verification_ok=0
        verification_reasons+=("JPEG coding/scan fingerprint changed")
    fi

    # Pixel dimensions must remain unchanged.
    after_dimensions="$(jpeg_dimensions "$temp")"

    if [[ "$before_dimensions" != "$after_dimensions" ]]; then
        verification_ok=0
        verification_reasons+=("JPEG dimensions changed")
    fi

    # ICC profile must remain unchanged.
    after_icc="$(icc_hash "$temp")"

    if [[ "$before_icc" != "$after_icc" ]]; then
        verification_ok=0
        verification_reasons+=("ICC profile changed")
    fi

    # Orientation must be normalized to 1.
    orientation="$(exiftool -n -s3 -IFD0:Orientation "$temp" 2>/dev/null || true)"

    if [[ "$orientation" != "1" ]]; then
        verification_ok=0
        verification_reasons+=("Orientation is not 1")
    fi

    # The two known Google attribution fields must be absent.
    credit="$(exiftool -s3 -XMP-photoshop:Credit "$temp" 2>/dev/null || true)"
    digital_source="$(exiftool -s3 -XMP-iptcExt:DigitalSourceType "$temp" 2>/dev/null || true)"

    if [[ -n "$credit" ]]; then
        verification_ok=0
        verification_reasons+=("Google Credit field remains")
    fi

    if [[ -n "$digital_source" ]]; then
        verification_ok=0
        verification_reasons+=("DigitalSourceType field remains")
    fi

    # Verify output can still be inventoried.
    if ! inventory "$temp" \
        "$pair_report/restored.json" \
        "$pair_report/restored_inventory.log"; then
        verification_ok=0
        verification_reasons+=("Restored output inventory failed")
    fi

    # Save the original-vs-restored metadata comparison.
    if [[ -s "$pair_report/restored.json" ]]; then
        if ! compare_json "$pair" \
            "$pair_report/original.json" \
            "$pair_report/restored.json" \
            "$pair_report/metadata_comparison.tsv"; then
            verification_ok=0
            verification_reasons+=("Metadata comparison failed")
        fi
    fi

        # Compare the edited JPEG before and after restoration.
    # This distinguishes preserved fields from newly introduced fields.
    if [[ -s "$pair_report/restored.json" ]]; then
    if ! compare_json "$pair" \
        "$pair_report/edited_before.json" \
        "$pair_report/restored.json" \
        "$pair_report/edited_comparison.tsv"; then
            verification_ok=0
            verification_reasons+=("Edited-before comparison failed")
        fi
    fi

# Save integrity details for this pair.
    {
        echo "Pair: $pair"
        echo "Original: $original_base"
        echo "Edited: $edited_base"
        echo
        echo "Original SHA256 before: $original_hash_before"
        echo "Original SHA256 after:  $original_hash_after"
        echo "Edited SHA256 before:   $edited_hash_before"
        echo "Edited SHA256 after:    $edited_hash_after"
        echo
        echo "JPEG coding fingerprint before: $before_stream"
        echo "JPEG coding fingerprint after:  ${after_stream:-FAILED}"
        echo
        echo "Dimensions before: $before_dimensions"
        echo "Dimensions after:  $after_dimensions"
        echo
        echo "ICC SHA256 before: $before_icc"
        echo "ICC SHA256 after:  $after_icc"
        echo
        echo "Orientation: ${orientation:-MISSING}"
        echo "Restore FileModifyDate: $RESTORE_FILE_MODIFY_DATE"
        echo "FileModifyDate status: $file_date_status"
        echo "FileModifyDate source: ${FILE_DATE_SOURCE:-not resolved}"
        echo "FileModifyDate value: ${FILE_DATE_VALUE:-not resolved}"
        echo "Samsung UTC status: $utc_status"
        echo "Samsung trailer status: $trailer_status"
        echo "Thumbnail status: $thumbnail_status"
        echo "Thumbnail dimensions: ${thumbnail_width}x${thumbnail_height}"
        echo "Thumbnail IFD1 length: $thumbnail_length"
        echo "Thumbnail SHA256: $thumbnail_hash"
        echo
        if ((verification_ok)); then
            echo "VERIFICATION: PASSED"
        else
            echo "VERIFICATION: FAILED"
            printf 'Reason: %s\n' "${verification_reasons[@]}"
        fi
    } > "$pair_report/verification.txt"

    if ((!verification_ok)); then
        echo "VERIFICATION FAILED:"
        printf ' - %s\n' "${verification_reasons[@]}"
        rm -f "$temp"

        ((FAILED+=1))
        printf '%s\tFAILED\t\t%s\n' \
            "$pair" \
            "$(IFS='; '; echo "${verification_reasons[*]}")" \
            >> "$REPORT/results.tsv"
        continue
    fi

    # Only verified temporary copies are promoted to final output.
    if ! mv "$temp" "$output"; then
        echo "Could not move verified output into place."
        rm -f "$temp"
        ((FAILED+=1))
        printf '%s\tFAILED\t\tCould not finalize output\n' \
            "$pair" >> "$REPORT/results.tsv"
        continue
    fi

    ((SUCCESS+=1))

    # Remove the _E<number> suffix from successfully restored output names.
    # Never overwrite an existing destination.
    filename_status="suffix not found"
    output_base="${output##*/}"

    if [[ "$output_base" =~ ^(.*)_[Ee][0-9]+(\.[^.]+)$ ]]; then
        clean_base="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
        clean_output="${output%/*}/$clean_base"

        if [[ -e "$clean_output" || -L "$clean_output" ]]; then
            filename_status="rename skipped: destination already exists"
        elif mv -n -- "$output" "$clean_output"; then
            if [[ ! -e "$output" && ! -L "$output" && -f "$clean_output" ]]; then
                output="$clean_output"
                filename_status="suffix removed"
            else
                filename_status="rename skipped: safe rename not confirmed"
            fi
        else
            filename_status="rename skipped: move failed"
        fi
    fi

    echo "SUCCESS: $output"
    echo "Filename: $filename_status"

    printf '%s\tSUCCESS\t%s\tIntegrity checks passed; UTC=%s; trailer=%s; filename=%s\n' \
        "$pair" "$output" "$utc_status" "$trailer_status" "$filename_status" \
        >> "$REPORT/results.tsv"
done

# --------------------------------------------------
# Run summary
# --------------------------------------------------

{
    echo "Restore HEIC Metadata v$VERSION"
    echo "Run: $RUN_ID"
    echo
    echo "Originals discovered: $TOTAL"
    echo "Successfully restored: $SUCCESS"
    echo "Failed: $FAILED"
    echo "Missing edited JPEG: $MISSING"
    echo "Ambiguous pairs: $AMBIGUOUS"
    echo "Skipped unrecognized filenames: $SKIPPED"
    echo
    echo "Output directory: $OUTPUT"
    echo "Report directory: $REPORT"
    echo
    echo "FileModifyDate restored from embedded creation date/filename: $RESTORE_FILE_MODIFY_DATE"
    echo
    echo "A successful result means the source files remained unchanged,"
    echo "JPEG coding/scan fingerprints matched, dimensions and ICC"
    echo "profiles matched, orientation was normalized, and the two"
    echo "specified Google attribution fields were absent."
    echo "An EXIF IFD1 thumbnail was generated and verified for every successful output."
    echo
    echo "This is not a decoded-pixel comparison."
    echo "Original JSON inventories preserve the metadata audit record."
} > "$REPORT/summary.txt"

echo
echo "=================================================="
# Append the human-readable cumulative report.
REPORT_FAILED=0

if ! bash "$SCRIPT_DIR/Build Restore Metadata Report.sh" \
    "$REPORT" "$OUTPUT" "$VERSION" "$RUN_ID" \
    "$EXIFTOOL_VERSION" "$RESTORE_FILE_MODIFY_DATE"; then
    echo "ERROR: Could not append the cumulative human-readable report." >&2
    REPORT_FAILED=1
fi

echo " RESTORATION RUN COMPLETE"
echo "=================================================="
cat "$REPORT/summary.txt"
echo
echo "Pair results: $REPORT/results.tsv"
echo "=================================================="

if ((FAILED > 0 || MISSING > 0 || AMBIGUOUS > 0 || SKIPPED > 0 || REPORT_FAILED > 0)); then
    exit 1
fi

exit 0
