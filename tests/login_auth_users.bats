#!/usr/bin/env bats
load test_helper

@test "user-add creates a user and user-list never leaks the hash" {
  run cmd-login-auth-user-add alice secret --displayname Alice --email alice@example.com --group admins
  [ "$status" -eq 0 ]

  run cmd-login-auth-user-list
  [ "$status" -eq 0 ]
  [[ "$output" == *"alice"* ]]
  [[ "$output" == *"Alice"* ]]
  [[ "$output" == *"alice@example.com"* ]]
  [[ "$output" == *"admins"* ]]
  [[ "$output" != *"argon2"* ]]

  grep -q 'argon2id' "$(fn-login-auth-users-file)"
}

@test "user-add rejects a duplicate username" {
  cmd-login-auth-user-add alice secret
  run cmd-login-auth-user-add alice other
  [ "$status" -ne 0 ]
  [[ "$output" == *"already exists"* ]]
}

@test "user-passwd replaces the stored hash" {
  cmd-login-auth-user-add alice secret
  local before after
  before="$(yq eval -r '.users.alice.password' "$(fn-login-auth-users-file)")"

  run cmd-login-auth-user-passwd alice newsecret
  [ "$status" -eq 0 ]
  after="$(yq eval -r '.users.alice.password' "$(fn-login-auth-users-file)")"
  [ "$before" != "$after" ]
}

@test "user-passwd fails for an unknown user" {
  run cmd-login-auth-user-passwd nobody secret
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not exist"* ]]
}

@test "user-remove deletes the user and is tolerant when missing" {
  cmd-login-auth-user-add alice secret
  run cmd-login-auth-user-remove alice
  [ "$status" -eq 0 ]
  run fn-login-auth-user-exists alice
  [ "$status" -ne 0 ]

  run cmd-login-auth-user-remove alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"does not exist"* ]]
}

@test "user-add stores multiple groups as a list" {
  cmd-login-auth-user-add bob secret --group admins --group ops
  local groups
  groups="$(yq eval -r '.users.bob.groups | join(",")' "$(fn-login-auth-users-file)")"
  [ "$groups" == "admins,ops" ]
}

@test "user-list marks the built-in admin user" {
  cmd-login-auth-init --parent-domain example.com
  run cmd-login-auth-user-list
  [ "$status" -eq 0 ]
  [[ "$output" == *$'admin\tAdministrator\t\tadmin\t(built-in)'* ]]
}

@test "user-remove admin fails and leaves users.yml unchanged" {
  cmd-login-auth-init --parent-domain example.com
  local users before
  users="$(fn-login-auth-users-file)"
  before="$(cat "$users")"

  run cmd-login-auth-user-remove admin
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot be removed"* ]]
  [ "$(cat "$users")" == "$before" ]
}

@test "user-add admin is a duplicate error once the built-in exists" {
  cmd-login-auth-init --parent-domain example.com
  run cmd-login-auth-user-add admin other
  [ "$status" -ne 0 ]
  [[ "$output" == *"already exists"* ]]
}

@test "user-add admin is allowed when the admin user does not exist" {
  cmd-login-auth-init --parent-domain example.com
  fn-login-auth-user-delete admin

  run cmd-login-auth-user-add admin secret --displayname Administrator --group admin
  [ "$status" -eq 0 ]
  fn-login-auth-user-exists admin
}

@test "user-group-add fails for an unknown user without touching users.yml" {
  cmd-login-auth-user-add alice secret
  local users before
  users="$(fn-login-auth-users-file)"
  before="$(cat "$users")"

  run cmd-login-auth-user-group-add nobody devs
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not exist"* ]]
  [ "$(cat "$users")" == "$before" ]
}

@test "user-group-add and user-group-remove reject invalid group names" {
  cmd-login-auth-user-add alice secret
  local users before
  users="$(fn-login-auth-users-file)"
  before="$(cat "$users")"

  run cmd-login-auth-user-group-add alice 'devs:ops'
  [ "$status" -ne 0 ]
  [[ "$output" == *"Invalid group name"* ]]
  [ "$(cat "$users")" == "$before" ]

  run cmd-login-auth-user-group-remove alice 'two words'
  [ "$status" -ne 0 ]
  [[ "$output" == *"Invalid group name"* ]]
  [ "$(cat "$users")" == "$before" ]
}

@test "user-group-add and user-group-remove round-trip with sorted unique groups" {
  cmd-login-auth-user-add bob secret --group ops

  run cmd-login-auth-user-group-add bob admins
  [ "$status" -eq 0 ]
  cmd-login-auth-user-group-add bob devs

  run cmd-login-auth-user-group-add bob admins
  [ "$status" -eq 0 ]
  [[ "$output" == *"already in group"* ]]
  [ "$(yq eval -r '.users.bob.groups | join(",")' "$(fn-login-auth-users-file)")" == "admins,devs,ops" ]

  run cmd-login-auth-user-group-remove bob admins
  [ "$status" -eq 0 ]
  [ "$(yq eval -r '.users.bob.groups | join(",")' "$(fn-login-auth-users-file)")" == "devs,ops" ]

  run cmd-login-auth-user-group-remove bob admins
  [ "$status" -eq 0 ]
  [[ "$output" == *"not in group"* ]]
  [ "$(yq eval -r '.users.bob.groups | join(",")' "$(fn-login-auth-users-file)")" == "devs,ops" ]
}

@test "user-list reflects group additions and removals" {
  cmd-login-auth-user-add alice secret
  cmd-login-auth-user-group-add alice devs

  run cmd-login-auth-user-list
  [ "$status" -eq 0 ]
  [[ "$output" == *"devs"* ]]

  cmd-login-auth-user-group-remove alice devs
  run cmd-login-auth-user-list
  [ "$status" -eq 0 ]
  [[ "$output" != *"devs"* ]]
}

@test "group changes preserve users.yml mode and inode" {
  cmd-login-auth-user-add alice secret
  local users mode inode
  users="$(fn-login-auth-users-file)"
  chmod 0640 "$users"
  mode="$(stat -c '%a' "$users")"
  inode="$(stat -c '%i' "$users")"

  cmd-login-auth-user-group-add alice devs
  [ "$(stat -c '%a' "$users")" == "$mode" ]
  [ "$(stat -c '%i' "$users")" == "$inode" ]

  cmd-login-auth-user-group-remove alice devs
  [ "$(stat -c '%a' "$users")" == "$mode" ]
  [ "$(stat -c '%i' "$users")" == "$inode" ]
}

@test "auth-portal restarts only when group membership changes" {
  cmd-login-auth-user-add alice secret
  : >"$TMP/restarts"
  fn-login-auth-restart-auth-portal() { printf 'restart\n' >>"$TMP/restarts"; }

  cmd-login-auth-user-group-add alice devs
  [ "$(wc -l <"$TMP/restarts")" -eq 1 ]

  : >"$TMP/restarts"
  cmd-login-auth-user-group-add alice devs
  [ ! -s "$TMP/restarts" ]

  cmd-login-auth-user-group-remove alice devs
  [ "$(wc -l <"$TMP/restarts")" -eq 1 ]

  : >"$TMP/restarts"
  cmd-login-auth-user-group-remove alice devs
  [ ! -s "$TMP/restarts" ]
}

@test "user-group-remove admin admin is refused and leaves users.yml unchanged" {
  cmd-login-auth-init --parent-domain example.com
  local users before
  users="$(fn-login-auth-users-file)"
  before="$(cat "$users")"

  run cmd-login-auth-user-group-remove admin admin
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot be removed"* ]]
  [ "$(cat "$users")" == "$before" ]
}

@test "other group changes on admin are allowed and re-adding admin is a no-op" {
  cmd-login-auth-init --parent-domain example.com

  run cmd-login-auth-user-group-add admin admin
  [ "$status" -eq 0 ]
  [[ "$output" == *"already in group"* ]]

  cmd-login-auth-user-group-add admin admins
  [ "$(yq eval -r '.users.admin.groups | join(",")' "$(fn-login-auth-users-file)")" == "admin,admins" ]

  cmd-login-auth-user-group-remove admin admins
  [ "$(yq eval -r '.users.admin.groups | join(",")' "$(fn-login-auth-users-file)")" == "admin" ]
}

@test "user commands keep users.yml group-readable for the container" {
  cmd-login-auth-init --parent-domain example.com
  local users
  users="$(fn-login-auth-users-file)"
  chmod 0600 "$users"

  cmd-login-auth-user-add alice secret

  [ "$(stat -c '%a' "$users")" == "640" ]
  [ "$(stat -c '%g' "$users")" == "$LOGIN_AUTH_AUTHELIA_GID" ]
}
