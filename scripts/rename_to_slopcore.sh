#!/usr/bin/env bash
# One-shot project rename Sigil -> Slopcore. Idempotent: run it on a branch
# that still uses the old names before merging main into it.
#
#   ./scripts/rename_to_slopcore.sh        # rewrite the working tree (tracked files)
#   ./scripts/rename_to_slopcore.sh check  # exit 1 if any old name remains
#
# The project is "Slopcore" (repository and checkout directory: slopcore);
# everything in code uses the short prefix: slop_pkg::, slop.h, slop_hash(),
# SLOP_*, slop-linux, cl_slop.
#
# Not touched:
#   - docs/evidence/ except its README.md: recorded tool output stays as it was.
#   - names that exist outside this repository (see FROZEN below): published
#     release tags and assets, AWS instances and buckets.
#   - the OCL ID "SIGL" of the published AFIs in the host tool (SLOP_ID_SIGL).
#   - SIGILL, the signal; binary files; this script.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
mode=${1:-apply}
self=scripts/rename_to_slopcore.sh

# Longest first. Perl alternation, matched before any other rule.
export FROZEN='sigil-linux-f2-2026-10-22|sigil-soc-2026-10-22|sigil_f2_(?:linux_)?cl_dcp_[0-9a-f]+|sigil_(?:linux_evidence|evidence|programs)_2026[-0-9a-z]*|sigil_soc_top_nangate45_6_final|sigil-linux-tests[-0-9a-z]*\.log|sigil-fpga-(?:build|afi)[-0-9]*|sigil-verify|sigil-sky130|sigil-mpw|sigil-f2-playground|cl-sigil-build[0-9]*|6\.12\.114-sigil|rename_to_sigil|SIGILL|SLOP_ID_SIGL'

# Lines that deliberately keep an old name carry this marker.
keep='pre-rename'

content_files() {
  git ls-files -z | while IFS= read -r -d '' f; do
    case $f in
      "$self") continue ;;
      docs/evidence/README.md) ;;
      docs/evidence/*) continue ;;
    esac
    [ -f "$f" ] && grep -Iq . "$f" 2>/dev/null && printf '%s\0' "$f"
  done
}

old_paths() { git ls-files | grep -v '^docs/evidence/' | grep -i sigil || true; }

if [ "$mode" = check ]; then
  left=$(content_files | keep=$keep xargs -0 perl -ne '
    my $l = $_; $l =~ s/$ENV{FROZEN}//g;
    print "$ARGV:$.: $_" if $l =~ /sigil|"SIGL"|5349_?474C(?![0-9A-F])/i && $l !~ /$ENV{keep}/;
    close ARGV if eof;')
  paths=$(old_paths)
  [ -z "$left$paths" ] && { echo "rename check: clean"; exit 0; }
  printf '%s\n' "$paths" "$left" | sed '/^$/d' | head -40
  exit 1
fi

# 1) Paths.
old_paths | while IFS= read -r f; do
  new=$(sed -e 's/SIGIL/SLOP/g' -e 's/sigil/slop/g' <<<"$f")
  mkdir -p "$(dirname "$new")"
  git mv -k "$f" "$new"
done
find . \( -path ./.git -o -path ./third_party -o -path ./docs/evidence \) -prune -o \
  -depth -type d -empty -name '*sigil*' -print 2>/dev/null | xargs rmdir 2>/dev/null || true

# 2) Content.
content_files | keep=$keep xargs -0 perl -pi -e '
  next if /$ENV{keep}/;
  my @keep;
  s/($ENV{FROZEN})/push @keep, $1; "\x00$#keep\x00"/ge;
  # Repository, checkout directory, cache directory: the full name.
  s{bubblebabyboi/sigil(?![-\w])}{bubblebabyboi/slopcore}g;
  s{(~/|\$HOME/|/path/to/|~/\.cache/|\$HOME/\.cache/|git -C |make -s -C |cd |-d )sigil(?![-\w.])}{$1slopcore}g;
  s{(slopcore\.git )sigil(?![-\w])}{$1slopcore}g;
  s{(flash|using)-sigil-(on|linux)}{$1-slopcore-$2}g;       # heading anchors
  # Prose, then identifiers.
  s{HostSigil}{HostSlop}g;
  s{Sigil}{Slopcore}g;
  s{SIGIL}{SLOP}g;
  s{sigil}{slop}g;
  # Four-character ID in marchid and the OCL ID register.
  unless ($ARGV =~ m{^docs/evidence/}) {
    s{"SIGL"}{"SLOP"}g;
    s{5349_474C(?![0-9A-Fa-f])}{534C_4F50}g;
    s{0x5349474C(?![0-9A-Fa-f])}{0x534C4F50}g;
  }
  s/\x00(\d+)\x00/$keep[$1]/g;
'
echo "renamed; run '$self check' to confirm"
