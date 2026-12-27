#!/usr/bin/env bash
# Clones the application and the database of a Coolify environment for a pull request, or removes the clone.
set -euo pipefail
shopt -s inherit_errexit

: "${COOLIFY_URL:?}" "${COOLIFY_TOKEN:?}" "${COOLIFY_PROJECT_UUID:?}" "${COOLIFY_DESTINATION_UUID:?}" "${PREVIEW_DOMAIN:?}"
[[ ${PR_NUMBER:?} =~ ^[0-9]+$ ]] || { echo "Invalid pull request number" >&2; exit 1; }

preview="preview-$PR_NUMBER"
# Renamed to $preview once complete, so an interrupted setup is never mistaken for a preview.
setup="$preview-setup"
project="projects/$COOLIFY_PROJECT_UUID"
source_environment=${COOLIFY_SOURCE_ENVIRONMENT:-preview}

# Usage: api <method> <path> [body]
api() {
	local response options=(--fail-with-body)
	# Only reads are retried: a repeated clone would create a second resource.
	# Without --fail-with-body, since the body of a failed attempt would precede the retried one.
	[[ $1 == GET ]] && options=(--fail --retry 5)
	[[ ${3:-} ]] && options+=(--json "$3")
	response=$(curl --silent --show-error --max-time 60 --request "$1" \
		--header "Authorization: Bearer $COOLIFY_TOKEN" --header 'Accept: application/json' \
		"${options[@]}" "${COOLIFY_URL%/}/api/v1/$2") || { echo "$1 $2 failed: $response" >&2; return 1; }
	printf '%s\n' "$response"
}

# Usage: wait_for <path> <jq filter> <success pattern> <failure pattern>
wait_for() {
	local value
	for _ in {1..180}; do
		value=$(api GET "$1" | jq -r "$2")
		[[ $value =~ ^($3)$ ]] && return
		[[ $value =~ ^($4)$ ]] && break
		sleep "${POLL_SECONDS:-10}"
	done
	echo "$1 ended as '$value'" >&2
	return 1
}

environments() {
	api GET "$project/environments" | jq -r '.[].name'
}

remove() {
	local existing environment paths path
	existing=$(environments)
	# Clones are in the source environment until they are moved.
	for environment in "$source_environment" "$setup" "$preview"; do
		grep -qxF -- "$environment" <<<"$existing" || continue
		paths=$(api GET "$project/$environment" | jq -r --arg name "-$preview-" '
			(.applications[] | .kind = "applications"), (.postgresqls[] | .kind = "databases")
			| select(.name | contains($name)) | "\(.kind)/\(.uuid)"')
		for path in $paths; do
			# Docker cleanup is server-wide and would also prune images of other environments.
			api DELETE "$path?delete_volumes=true&docker_cleanup=false" >/dev/null
		done
		[[ $environment == "$source_environment" ]] || api DELETE "$project/environments/$environment" >/dev/null
	done
}

# Usage: clone <applications|databases> <source json> <copy volumes>; prints the uuid of the clone.
clone() {
	local uuid
	uuid=$(api POST "$1/$(jq -r .uuid <<<"$2")/clone" "$(jq --arg destination "$COOLIFY_DESTINATION_UUID" \
		--arg old "-$source_environment-" --arg new "-$preview-" --argjson volumes "$3" \
		'{destination_uuid: $destination, name: (.name | split($old) | join($new)), clone_volumes: $volumes}' <<<"$2")" | jq -er .uuid)
	api POST "$1/$uuid/move" "$(jq -n --arg environment "$environment" '{environment_uuid: $environment}')" >/dev/null
	echo "$uuid"
}

create() {
	local source application database environment application_uuid database_uuid password backup backups previous latest dump import replacements variables settings
	local replace='def replace: reduce $replacements[] as [$old, $new] (.; split($old) | join($new));'
	source=$(api GET "$project/$source_environment" | jq --arg name "-$source_environment-" '
		map_values(if type == "array" then map(select(.name | test("-preview-[0-9]+-") | not)) else . end)
		| if (.applications | length) == 1 and (.postgresqls | length) == 1
			and (.redis + .mysqls + .mariadbs + .mongodbs + .services | length) == 0
			and all((.applications + .postgresqls)[]; .name | contains($name))
		then . else error("Expected one application and one PostgreSQL database, named like craft\($name)application") end')
	application=$(jq '.applications[0]' <<<"$source")
	database=$(jq '.postgresqls[0]' <<<"$source")

	trap 'echo "Setup failed, removing $preview" >&2; remove || true; exit 1' EXIT
	environment=$(api POST "$project/environments" "$(jq -n --arg name "$setup" '{name: $name}')" | jq -er .uuid)

	# Coolify stops the source while it copies the volumes, then deploys it again.
	application_uuid=$(clone applications "$application" true)
	# Volumes of the database are not copied, since Coolify does not report when it is safe to start on them.
	database_uuid=$(clone databases "$database" false)
	password=$(openssl rand -hex 24)
	echo "::add-mask::$password"
	api PATCH "databases/$database_uuid" "$(jq -n --arg password "$password" '{postgres_password: $password}')" >/dev/null
	# The clone inherits the backup schedules.
	backups=$(api GET "databases/$database_uuid/backups" | jq -r '.[].uuid')
	for backup in $backups; do
		api DELETE "databases/$database_uuid/backups/$backup" >/dev/null
	done

	# Old and new text, e.g. app.preview.example.com becomes app-preview-1.preview.example.com.
	# Longest text first, since a domain can be part of another one.
	replacements=$(jq --argjson database "$database" --arg uuid "$database_uuid" --arg password "$password" \
		--arg suffix "-$preview.$PREVIEW_DOMAIN" '
		[.fqdn // empty | split(",")[] | capture("://(?<host>[^/:]+)").host | [., split(".")[0] + $suffix]]
		+ [[$database.uuid, $uuid], [($database.internal_db_url | capture("://[^:]*:(?<old>[^@]+)@").old), $password]]
		| sort_by(-(.[0] | length))' <<<"$application")
	variables=$(api GET "applications/$application_uuid/envs" |
		jq --argjson replacements "$replacements" --arg uuid "$database_uuid" --arg password "$password" "$replace"'
			[.[] | select((.is_preview | not) and .value) | {key, value, new: (.value | replace)} | select(.new != .value) | {key, value: .new}]
			| . as $variables | if all($uuid, $password; . as $text | any($variables[]; .value | contains($text))) then {data: $variables}
			else error("The variables lack the host or password of the database, so the preview would use the source") end')
	api PATCH "applications/$application_uuid/envs/bulk" "$variables" >/dev/null
	# This workflow deploys, so Coolify must not deploy on its own, nor stay on a pinned commit.
	# Labels that Coolify does not manage would keep routing the domains of the source.
	settings=$(jq --argjson replacements "$replacements" --arg branch "$PR_BRANCH" "$replace"'
		(.fqdn // "" | replace) as $domains | {git_branch: $branch, git_commit_sha: "HEAD", domains: $domains, noindex_domains: ($domains | split(",")),
			is_auto_deploy_enabled: false, is_preview_deployments_enabled: false, is_container_label_readonly_enabled: true}' <<<"$application")
	api PATCH "applications/$application_uuid" "$settings" >/dev/null

	# A fresh backup matches the files.
	backups="databases/$(jq -r .uuid <<<"$database")/backups"
	backup=$(api GET "$backups" | jq -er '.[0].uuid') || { echo "The database has no backup schedule" >&2; return 1; }
	latest='.executions | max_by(.created_at)'
	previous=$(api GET "$backups/$backup/executions" | jq -r "$latest | .uuid")
	api PATCH "$backups/$backup" '{"backup_now": true}' >/dev/null
	wait_for "$backups/$backup/executions" "$latest | if .uuid == \"$previous\" then \"waiting\" else .status end" success failed
	dump=$(api GET "$backups/$backup/executions" | jq -er '.executions | map(select(.status == "success")) | max_by(.created_at) | .filename')

	api POST "databases/$database_uuid/start" >/dev/null
	wait_for "databases/$database_uuid" .status running:healthy ''
	import=$(api POST "databases/$database_uuid/imports" "$(jq -n --arg path "$dump" '{source: "server", path: $path}')" | jq -er .id)
	wait_for "databases/$database_uuid/imports/$import" .status finished 'error|killed|cancelled|closed'

	api PATCH "$project/environments/$environment" "$(jq -n --arg name "$preview" '{name: $name}')" >/dev/null
	trap - EXIT
}

deploy() {
	local existing application deployment urls
	# Coolify rejects other names, but only halfway through the setup.
	[[ ${PR_BRANCH:?} =~ ^[a-zA-Z0-9/_.-]+$ ]] || { echo "Coolify does not support the branch name $PR_BRANCH" >&2; exit 1; }
	existing=$(environments)
	if ! grep -qxF -- "$preview" <<<"$existing"; then
		remove
		create
	fi

	application=$(api GET "$project/$preview" | jq -e '.applications[0]')
	deployment=$(api POST "applications/$(jq -r .uuid <<<"$application")/start" | jq -er .deployment_uuid)
	# Repeated on every run, so a failed attempt is made up for.
	urls=$(jq -r '.fqdn // empty | split(",")[] | "- " + sub(":[0-9]+$"; "")' <<<"$application")
	gh pr comment "$PR_NUMBER" --edit-last --create-if-none --body "Preview, available once the first deployment finishes:

$urls"
	wait_for "deployments/$deployment" .status 'finished|skipped' 'failed|cancelled-by-user'
}

case ${1:-} in
	deploy | remove) "$1" ;;
	*) echo "Usage: $0 deploy|remove" >&2; exit 1 ;;
esac
