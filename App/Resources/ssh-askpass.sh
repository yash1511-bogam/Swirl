#!/bin/sh
# Gives SSH what it asks for, from the pipe Swirl offers it in. ssh itself first hands its question to Swirl through another
# pipe, so that Swirl can answer with the password, or with what the person answered when the server asked for something
# else, such as a code. ssh-add only ever asks for the key's passphrase, and doesn't get that pipe.
if [ -n "$SWIRL_ASK" ]; then
  printf '%s\n%s' "${SSH_ASKPASS_PROMPT:-}" "$1" > "$SWIRL_ASK" || exit 1
fi
exec /bin/cat "$SWIRL_PIPE"
