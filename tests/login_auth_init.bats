#!/usr/bin/env bats
load test_helper

@test "init writes configuration and users files" {
  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]

  local config users
  config="$(fn-login-auth-config-root)/configuration.yml"
  users="$(fn-login-auth-config-root)/users.yml"
  [ -f "$config" ]
  [ -f "$users" ]
  grep -q "theme: 'auto'" "$config"
  grep -q "domain: 'example.com'" "$config"
  grep -q "authelia_url: 'https://auth.example.com'" "$config"
  ! grep -q "default_redirection_url" "$config"
  grep -q '__placeholder__' "$users"
  grep -q 'disabled: true' "$users"
}

@test "init enables password change, password reset and the filesystem notifier" {
  cmd-login-auth-init --parent-domain example.com

  local config
  config="$(fn-login-auth-config-root)/configuration.yml"
  [ "$(yq eval -r '.authentication_backend.password_change.disable' "$config")" == "false" ]
  [ "$(yq eval -r '.authentication_backend.password_reset.disable' "$config")" == "false" ]
  [ "$(yq eval -r '.notifier.filesystem.filename' "$config")" == "/config/notification.txt" ]
  [ -n "$(yq eval -r '.identity_validation.reset_password.jwt_secret' "$config")" ]
}

@test "init backfills password options into an existing config without rotating secrets" {
  cmd-login-auth-init --parent-domain example.com

  local config jwt
  config="$(fn-login-auth-config-root)/configuration.yml"
  jwt="$(yq eval -r '.identity_validation.reset_password.jwt_secret' "$config")"

  yq eval -i 'del(.authentication_backend.password_change) | del(.authentication_backend.password_reset) | del(.notifier)' "$config"

  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]
  [ "$(yq eval -r '.authentication_backend.password_change.disable' "$config")" == "false" ]
  [ "$(yq eval -r '.authentication_backend.password_reset.disable' "$config")" == "false" ]
  [ "$(yq eval -r '.notifier.filesystem.filename' "$config")" == "/config/notification.txt" ]
  [ "$(yq eval -r '.identity_validation.reset_password.jwt_secret' "$config")" == "$jwt" ]
}

@test "init redeploys auth-portal only when the pinned image changes" {
  docker() { return 0; }
  dokku() {
    if [[ "${1:-}" == "git:from-image" ]]; then
      printf '%s\n' "${3:-}" >>"$TMP/deploys"
    fi
    _dokku_stub "$@"
  }

  cmd-login-auth-init --parent-domain example.com
  [ "$(wc -l <"$TMP/deploys")" -eq 1 ]
  [ "$(cat "$TMP/deploys")" == "$LOGIN_AUTH_AUTHELIA_IMAGE" ]

  : >"$TMP/deploys"
  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]
  [ ! -s "$TMP/deploys" ]

  fn-login-auth-global-state-write "$(fn-login-auth-global-state-read | jq '.authelia_image = "authelia/authelia:4.38.19"')"
  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP/deploys")" == "$LOGIN_AUTH_AUTHELIA_IMAGE" ]
}

@test "init is idempotent and preserves secrets" {
  cmd-login-auth-init --parent-domain example.com
  local config before
  config="$(fn-login-auth-config-root)/configuration.yml"
  before="$(cat "$config")"

  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]
  [ "$(cat "$config")" == "$before" ]
}

@test "init --force regenerates secrets" {
  cmd-login-auth-init --parent-domain example.com
  local config before
  config="$(fn-login-auth-config-root)/configuration.yml"
  before="$(cat "$config")"

  run cmd-login-auth-init --parent-domain example.com --force
  [ "$status" -eq 0 ]
  [ "$(cat "$config")" != "$before" ]
}

@test "init records global state and defaults the auth subdomain" {
  cmd-login-auth-init --parent-domain example.com
  [ "$(fn-login-auth-parent-domain)" == "example.com" ]
  [ "$(fn-login-auth-auth-subdomain)" == "auth" ]
}

@test "init requires --parent-domain on the first run" {
  run cmd-login-auth-init
  [ "$status" -ne 0 ]
  [[ "$output" == *"--parent-domain is required"* ]]
}

@test "init creates the built-in admin user with displayname and group" {
  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]

  local users
  users="$(fn-login-auth-users-file)"
  fn-login-auth-user-exists admin
  [ "$(yq eval -r '.users.admin.displayname' "$users")" == "Administrator" ]
  [ "$(yq eval -r '.users.admin.groups | join(",")' "$users")" == "admin" ]
  [ "$(yq eval -r '.users.admin.disabled' "$users")" == "false" ]
  grep -q 'argon2id' "$users"
}

@test "init generates a 32-character hex admin password and prints it once" {
  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]

  local users password hash
  users="$(fn-login-auth-users-file)"
  password="$(printf '%s\n' "$output" | sed -n 's/.*generated password (shown once): //p' | head -n1)"
  [[ "$password" =~ ^[0-9a-f]{32}$ ]]
  hash="$(yq eval -r '.users.admin.password' "$users")"

  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]
  [[ "$output" != *"$password"* ]]
  [[ "$output" == *"Keeping existing 'admin' credentials"* ]]
  [ "$(yq eval -r '.users.admin.password' "$users")" == "$hash" ]
}

@test "init --admin-password uses the supplied password without printing one" {
  dokku() {
    if [[ "$1" == "enter" ]]; then
      printf 'Digest: %s\n' "${!#}"
      return 0
    fi
    _dokku_stub "$@"
  }

  run cmd-login-auth-init --parent-domain example.com --admin-password 's3cret'
  [ "$status" -eq 0 ]
  [[ "$output" != *"generated password"* ]]
  [ "$(yq eval -r '.users.admin.password' "$(fn-login-auth-users-file)")" == "s3cret" ]
}

@test "init never overwrites existing admin credentials" {
  dokku() {
    if [[ "$1" == "enter" ]]; then
      printf 'Digest: %s\n' "${!#}"
      return 0
    fi
    _dokku_stub "$@"
  }

  cmd-login-auth-init --parent-domain example.com --admin-password first
  local before
  before="$(yq eval -r '.users.admin.password' "$(fn-login-auth-users-file)")"
  [ "$before" == "first" ]

  run cmd-login-auth-init --parent-domain example.com --admin-password second
  [ "$status" -eq 0 ]
  [[ "$output" == *"--admin-password ignored"* ]]
  [ "$(yq eval -r '.users.admin.password' "$(fn-login-auth-users-file)")" == "first" ]
}

@test "init leaves auth config writable by dokku and readable by the container group" {
  cmd-login-auth-init --parent-domain example.com

  local dir config users
  dir="$(fn-login-auth-config-root)"
  config="$dir/configuration.yml"
  users="$dir/users.yml"

  # 0640 with the container gid: dokku writes, Authelia (PUID=0 or PUID=1000) reads.
  [ "$(stat -c '%a' "$config")" == "640" ]
  [ "$(stat -c '%a' "$users")" == "640" ]
  [ "$(stat -c '%g' "$config")" == "$LOGIN_AUTH_AUTHELIA_GID" ]
  [ "$(stat -c '%g' "$users")" == "$LOGIN_AUTH_AUTHELIA_GID" ]
  # setgid keeps the container group on files created later by either side.
  [ "$(stat -c '%a' "$dir")" == "2770" ]
  [ "$(stat -c '%g' "$dir")" == "$LOGIN_AUTH_AUTHELIA_GID" ]
}

@test "init repairs a configuration.yml whose mode was tightened to 0600" {
  cmd-login-auth-init --parent-domain example.com

  local config before
  config="$(fn-login-auth-config-root)/configuration.yml"
  before="$(cat "$config")"
  chmod 0600 "$config"

  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]
  [ "$(stat -c '%a' "$config")" == "640" ]
  [ "$(stat -c '%g' "$config")" == "$LOGIN_AUTH_AUTHELIA_GID" ]
  [ "$(cat "$config")" == "$before" ]
}

@test "init --force backs up the previous configuration" {
  cmd-login-auth-init --parent-domain example.com
  local config before backups
  config="$(fn-login-auth-config-root)/configuration.yml"
  before="$(cat "$config")"

  run cmd-login-auth-init --parent-domain example.com --force
  [ "$status" -eq 0 ]
  backups=("$config".bak-*)
  [ "${#backups[@]}" -eq 1 ]
  [ "$(cat "${backups[0]}")" == "$before" ]
}

@test "init --force refuses to rotate secrets while the Authelia database exists" {
  cmd-login-auth-init --parent-domain example.com
  local config db before
  config="$(fn-login-auth-config-root)/configuration.yml"
  db="$(fn-login-auth-config-root)/db.sqlite3"
  printf 'sqlite database' >"$db"
  before="$(cat "$config")"

  run cmd-login-auth-init --parent-domain example.com --force
  [ "$status" -ne 0 ]
  [[ "$output" == *"--rotate-secrets"* ]]
  [ "$(cat "$config")" == "$before" ]
}

@test "init --force --rotate-secrets rotates secrets when the database exists" {
  cmd-login-auth-init --parent-domain example.com
  local config db before
  config="$(fn-login-auth-config-root)/configuration.yml"
  db="$(fn-login-auth-config-root)/db.sqlite3"
  printf 'sqlite database' >"$db"
  before="$(cat "$config")"

  run cmd-login-auth-init --parent-domain example.com --force --rotate-secrets
  [ "$status" -eq 0 ]
  [ "$(cat "$config")" != "$before" ]
}

@test "--rotate-secrets requires --force" {
  run cmd-login-auth-init --parent-domain example.com --rotate-secrets
  [ "$status" -ne 0 ]
  [[ "$output" == *"--rotate-secrets requires --force"* ]]
}

@test "init tolerates a no-op image redeploy and records the pinned image" {
  docker() { return 0; }
  dokku() {
    if [[ "${1:-}" == "git:from-image" ]]; then
      printf ' !     No changes detected, skipping git commit\n'
      return 1
    fi
    _dokku_stub "$@"
  }

  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]
  [ "$(fn-login-auth-global-state-read | jq -r '.authelia_image')" == "$LOGIN_AUTH_AUTHELIA_IMAGE" ]
  [[ "$output" == *"already runs the pinned image"* ]]
}

@test "init runs auth-portal as the config owner to keep the config writable" {
  local opts_file="$TMP/docker-options" expected_uid expected_gid
  expected_uid="$(fn-login-auth-config-uid)"
  expected_gid="$LOGIN_AUTH_AUTHELIA_GID"
  dokku() {
    if [[ "${1:-}" == "docker-options:add" ]]; then
      printf '%s\n' "${4:-}" >>"$opts_file"
    fi
    _dokku_stub "$@"
  }

  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]
  grep -q -- "-e PUID=$expected_uid" "$opts_file"
  grep -q -- "-e PGID=$expected_gid" "$opts_file"
}

@test "init replaces stale PUID/PGID deploy options" {
  local opts_file="$TMP/docker-options" expected_uid expected_gid
  expected_uid="$(fn-login-auth-config-uid)"
  expected_gid="$LOGIN_AUTH_AUTHELIA_GID"
  dokku() {
    case "${1:-}" in
      docker-options:report) printf '%s\n' "-e PGID=0 -e PUID=0" ;;
      docker-options:add) printf 'add %s\n' "${4:-}" >>"$opts_file" ;;
      docker-options:remove) printf 'remove %s\n' "${4:-}" >>"$opts_file" ;;
      *) _dokku_stub "$@" ;;
    esac
  }

  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -eq 0 ]
  grep -q -- "remove -e PUID=0" "$opts_file"
  grep -q -- "remove -e PGID=0" "$opts_file"
  grep -q -- "add -e PUID=$expected_uid" "$opts_file"
  grep -q -- "add -e PGID=$expected_gid" "$opts_file"
}

@test "init fails early with an actionable message when configuration.yml is not writable" {
  cmd-login-auth-init --parent-domain example.com
  local config
  config="$(fn-login-auth-config-root)/configuration.yml"
  fn-login-auth-fix-auth-config-perms() { :; }
  chmod 000 "$config"

  run cmd-login-auth-init --parent-domain example.com
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot write $config"* ]]
  [[ "$output" == *"run 'dokku login-auth:init' as root or with passwordless sudo"* ]]
  [[ "$output" != *"Permission denied"* ]]
}

@test "logging fallbacks define each missing logger independently" {
  run env REPO_ROOT="$REPO_ROOT" bash -c '
    dokku_log_info1() { :; }
    source "$REPO_ROOT/functions"
    command -v dokku_log_error >/dev/null
    dokku_log_error "fallback-ok"
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"fallback-ok"* ]]
}
