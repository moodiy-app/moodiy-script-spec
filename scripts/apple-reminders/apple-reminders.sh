#!/usr/bin/env bash
#
# Moodiy Script Protocol v1: imports the entry into a list of the Reminders app.
#
# It calls the `reminders` command-line tool (https://github.com/keith/reminders-cli, built on
# EventKit), so no AppleScript is involved. Install the tool once with:
#     brew install keith/formulae/reminders-cli
#
# The title of the entry becomes the reminder; its body and its tags become the notes of the
# reminder. Reminders gives a program no way to attach a file or to set a real tag, so the
# attachments are ignored and the tags are written as #hashtags in the last line of the notes.
#
# Arguments of the step, all optional (the flow "Save to Reminders" declares them):
#   list            the list to add to; "Moodiy" when it is not given
#   source          the account (the tool calls it a source) that gets the list when it has to be
#                   created; the flow gives iCloud. The tool asks for one when there are several,
#                   and Reminders has several sources on most Macs, for example Birthdays
#   create_missing  create the list when it does not exist; true when it is not given
#   include_tags    write the tags as #hashtags into the notes; true when it is not given

# The messages use typographic quotes on purpose.
# shellcheck disable=SC1111

# Moodiy cannot pass an environment. Without a locale, bash cuts a multibyte character in two.
export LC_ALL=en_US.UTF-8
# The path of a script has no Homebrew, which is where the tool lives.
PATH=$PATH:/opt/homebrew/bin:/usr/local/bin

# The notes go to the tool as one argument, and a command line has a limit.
NOTES_LIMIT=200000

REQUEST=$(cat)

# Reads one key of the request. plutil reads JSON, so no extra tool is needed. A missing key gives
# an empty text.
field() {
    plutil -extract "$1" raw -o - - <<<"$REQUEST" 2>/dev/null
}

trim() {
    local text=$1
    text=${text#"${text%%[![:space:]]*}"}
    printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# Escapes a text for a JSON string: control characters become spaces, then the backslash and the quote.
json() {
    local text
    text=$(printf '%s' "$1" | LC_ALL=C tr '\000-\037' ' ')
    text=${text//\\/\\\\}
    printf '%s' "${text//\"/\\\"}"
}

# Ends the step with an error: the reason goes to stderr and, for the notification, into an envelope.
fail() {
    echo "$1" >&2
    echo "{\"protocol\":1,\"status\":\"error\",\"message\":\"$(json "$1")\"}"
    exit 1
}

# The tool prints its errors on stdout, so what it printed is the reason.
cli_failure() {
    local text
    text=$(trim "$(printf '%s' "$1" | tr '\n' ' ')")

    case "$text" in
        *"grant reminders access"*)
            fail "Reminders refused access to the program that runs Moodiy scripts. Allow it in System Settings > Privacy & Security > Reminders, then save the entry again. (${text:0:200})"
            ;;
        "")
            fail "The reminders command stopped with exit status $2 and said nothing. If macOS never asked for permission to use Reminders, see the detail page of this script."
            ;;
    esac

    fail "${text:0:300}"
}

if ! command -v reminders >/dev/null 2>&1; then
    fail "The reminders command was not found. Install it with: brew install keith/formulae/reminders-cli"
fi

# A request that plutil cannot read (it refuses a \u0000, for one) would otherwise look like an entry
# with nothing in it, and be skipped without a word.
if ! plutil -extract entry raw -o - - <<<"$REQUEST" >/dev/null 2>&1; then
    fail "The request could not be read."
fi

LIST=$(trim "$(field args.list)")
SOURCE=$(trim "$(field args.source)")
CREATE=$(field args.create_missing)
INCLUDE_TAGS=$(field args.include_tags)
LIST=${LIST:-Moodiy}

# Only an explicit false turns a switch off.
[ "$CREATE" = "false" ] || CREATE=true
[ "$INCLUDE_TAGS" = "false" ] || INCLUDE_TAGS=true

TITLE=$(trim "$(field entry.title)")
TITLE=${TITLE//$'\n'/ }
CONTENT=$(field entry.content)
NOTES=$CONTENT

# An entry without a title takes the first line of its body.
if [ -z "$TITLE" ]; then
    while IFS= read -r LINE; do
        LINE=$(trim "$LINE")

        if [ -n "$LINE" ]; then
            TITLE=$LINE
            break
        fi
    done <<<"$CONTENT"

    if [ "${#TITLE}" -gt 100 ]; then
        TITLE="${TITLE:0:100}…"
    elif [ "$CONTENT" = "$TITLE" ]; then
        # A body of one short line is the title already: the notes would only repeat it.
        NOTES=""
    fi
fi

# An entry with neither a title nor a body has nothing to add; its attachments are ignored.
if [ -z "$TITLE" ]; then
    echo '{"protocol":1,"status":"skipped","message":"The entry has no title and no body to add."}'
    exit 0
fi

TAGLINE=""

if [ "$INCLUDE_TAGS" = "true" ]; then
    COUNT=$(field entry.tags)

    case "$COUNT" in
        "" | *[!0-9]*) COUNT=0 ;;
    esac

    i=0

    while [ "$i" -lt "$COUNT" ]; do
        TAG=$(trim "$(field "entry.tags.$i")")
        TAG=${TAG#"${TAG%%[!#]*}"}
        TAG=$(printf '%s' "$TAG" | sed -E 's/[[:space:]]+/-/g')

        if [ -n "$TAG" ]; then
            TAGLINE="${TAGLINE:+$TAGLINE }#$TAG"
        fi

        i=$((i + 1))
    done
fi

if [ -n "$TAGLINE" ]; then
    NOTES=${NOTES:+$NOTES$'\n\n'}$TAGLINE
fi

CUT=""

if [ "${#NOTES}" -gt "$NOTES_LIMIT" ]; then
    NOTES="${NOTES:0:$NOTES_LIMIT}…"
    CUT=" The notes were cut at $NOTES_LIMIT characters."
fi

# The "--" and the "=" keep a title or a note that starts with a dash from being read as an option.
add_reminder() {
    if [ -n "$NOTES" ]; then
        reminders add --notes="$NOTES" -- "$LIST" "$TITLE" 2>&1
    else
        reminders add -- "$LIST" "$TITLE" 2>&1
    fi
}

make_list() {
    if [ -n "$1" ]; then
        reminders new-list --source="$1" -- "$LIST" 2>&1
    else
        reminders new-list -- "$LIST" 2>&1
    fi
}

# The sources that the tool listed in its answer, in one line.
sources_in() {
    printf '%s\n' "$1" | sed -n 's/^  //p' | paste -sd, - | sed 's/,/, /g'
}

# Makes the list. The tool asks for the source when there are several, and the flow gives iCloud. A
# source that does not exist is asked again without one: that makes the list when there is only one
# source, and otherwise names the sources there are.
create_list() {
    local made status
    made=$(make_list "$SOURCE")
    status=$?

    if [ "$status" -ne 0 ] && [ -n "$SOURCE" ] && [[ "$made" == "No source named"* ]]; then
        made=$(make_list "")
        status=$?

        if [ "$status" -ne 0 ] && [[ "$made" == *"Multiple sources were found"* ]]; then
            fail "Reminders has no source named “${SOURCE}”. Set the source argument to one of: $(sources_in "$made")."
        fi
    fi

    if [ "$status" -ne 0 ]; then
        if [[ "$made" == *"Multiple sources were found"* ]]; then
            fail "Reminders has more than one source, so set the source argument to one of: $(sources_in "$made")."
        fi

        cli_failure "$made" "$status"
    fi
}

OUT=$(add_reminder)
STATUS=$?

# The tool does not create a list by itself and answers that it found none of that name.
if [ "$STATUS" -ne 0 ] && [[ "$OUT" == *"No reminders list matching"* ]]; then
    if [ "$CREATE" != "true" ]; then
        fail "The Reminders list “${LIST}” does not exist, and create_missing is off."
    fi

    create_list

    # A list that was just made can take a moment to show up for the next run of the tool.
    for _ in 1 2 3; do
        OUT=$(add_reminder)
        STATUS=$?

        if [ "$STATUS" -eq 0 ] || [[ "$OUT" != *"No reminders list matching"* ]]; then
            break
        fi

        sleep 1
    done
fi

if [ "$STATUS" -ne 0 ]; then
    cli_failure "$OUT" "$STATUS"
fi

SHORT=$TITLE

if [ "${#SHORT}" -gt 60 ]; then
    SHORT="${SHORT:0:60}…"
fi

# The braces matter: in a UTF-8 locale bash 3.2 reads the bytes of a quote after $NAME as part of the name.
echo "{\"protocol\":1,\"message\":\"$(json "Added “${SHORT}” to the Reminders list “${LIST}”.${CUT}")\"}"
exit 0
