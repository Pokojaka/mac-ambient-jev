set -eu
root="$HOME/Library/Containers/app.mac-ambient-jev/Data/Library/Application Support/mac-ambient-jev/sessions"
for folder in "$root"/*; do
  if grep -q 'short.wav' "$folder/session.json"; then find "$folder" -name 'events*.jsonl' -exec sh -c 'echo broken > "$1"' _ {} \; ; fi
  if grep -q 'silent.wav' "$folder/session.json"; then rm -r "$folder/audio"; fi
  find "$folder" -type f
done
