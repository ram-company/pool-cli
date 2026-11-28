#!/bin/sh
# sizes.sh FILE... : raw, gzip -9, lzfse and LZMA sizes in MB
for f in "$@"; do
  r=$(stat -f %z "$f")
  g=$(gzip -9c "$f" | wc -c)
  l=$(compression_tool -encode -a lzfse -i "$f" | wc -c)
  x=$(compression_tool -encode -a lzma -i "$f" | wc -c)
  printf "%-28s raw %7.2f  gzip %7.2f  lzfse %7.2f  lzma %7.2f MB\n" "$(basename "$f")" \
    "$(echo "$r/1048576" | bc -l)" "$(echo "$g/1048576" | bc -l)" "$(echo "$l/1048576" | bc -l)" "$(echo "$x/1048576" | bc -l)"
done
