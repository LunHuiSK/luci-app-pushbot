#!/bin/sh

# Normalise the Gotify priority before inserting it into a JSON number.
normalize_gotify_priority() {
	local priority="${1:-5}"

	case "$priority" in
		''|*[!0-9-]*) priority=5 ;;
	esac
	printf '%s' "$priority" | grep -Eq '^-?[0-9]+$' || priority=5
	printf '%s' "$priority"
}

# Gotify displays plain text. Prefix a timestamp followed by one blank line,
# without introducing Markdown separators or heading markers into the body.
format_gotify_message() {
	local time_text="$1"
	local message="$2"

	printf '%s\n\n%s' "$time_text" "$message"
}

# Build the Gotify request body with jq so quotes, backslashes, tabs and real
# newlines in titles/messages are escaped correctly.
build_gotify_payload() {
	local title="$1"
	local message="$2"
	local priority

	priority=$(normalize_gotify_priority "${3:-5}")
	jq -cn \
		--arg t "$title" \
		--arg m "$message" \
		--argjson p "$priority" \
		'{title:$t,message:$m,priority:$p}'
}
