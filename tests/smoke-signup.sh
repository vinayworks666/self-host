#!/bin/sh

set -eu

env_value() {
    grep "^$1=" .env | head -n 1 | cut -d= -f2-
}

query() {
    docker compose exec -T db psql -U supabase_admin -d postgres -Atc "$1"
}

stamp=$(date -u +%s)
email="selfhost-smoke-${stamp}@example.invalid"
gmail_base="selfhost.smoke.${stamp}@gmail.com"
gmail_nodot="selfhostsmoke${stamp}@gmail.com"
gmail_plus="selfhostsmoke${stamp}+alias@gmail.com"
gmail_googlemail="selfhostsmoke${stamp}@googlemail.com"
password="Smoke-$(openssl rand -hex 12)"
public_url=$(env_value SUPABASE_PUBLIC_URL)
anon_key=$(env_value ANON_KEY)
response=$(mktemp)
user_id=""

cleanup() {
    if [ -n "$user_id" ]; then
        query "delete from auth.users where id = '$user_id'" >/dev/null 2>&1 || true
    fi
    query "delete from auth.users where email in ('$gmail_base', '$gmail_nodot', '$gmail_plus', '$gmail_googlemail')" >/dev/null 2>&1 || true
    rm -f "$response"
}
trap cleanup EXIT

status=$(curl -sS -o "$response" -w '%{http_code}' \
    -X POST \
    -H "apikey: $anon_key" \
    -H "Authorization: Bearer $anon_key" \
    -H "Content-Type: application/json" \
    --data "{\"email\":\"$email\",\"password\":\"$password\"}" \
    "$public_url/auth/v1/signup")

case "$status" in
    200|201) ;;
    *)
        echo "Signup failed with HTTP $status" >&2
        sed -n '1,20p' "$response" >&2
        exit 1
        ;;
esac

user_id=$(query "select id from auth.users where email = '$email'")
[ -n "$user_id" ] || { echo "Signup did not create an auth user" >&2; exit 1; }

addon_count=$(query "select count(*) from public.addons where user_id = '$user_id'")
[ "$addon_count" = "2" ] || { echo "Expected 2 default addons, got $addon_count" >&2; exit 1; }

expected_catalog_url=$(env_value DEFAULT_CATALOG_URL)
actual_catalog_url=$(query "select url from public.addons where user_id = '$user_id' and name = 'Nuvio Catalog Addon'")
[ "$actual_catalog_url" = "$expected_catalog_url" ] || {
    echo "Expected catalog URL $expected_catalog_url, got $actual_catalog_url" >&2
    exit 1
}

gmail_status=$(curl -sS -o "$response" -w '%{http_code}' \
    -X POST \
    -H "apikey: $anon_key" \
    -H "Authorization: Bearer $anon_key" \
    -H "Content-Type: application/json" \
    --data "{\"email\":\"$gmail_base\",\"password\":\"$password\"}" \
    "$public_url/auth/v1/signup")

case "$gmail_status" in
    200|201) ;;
    *)
        echo "Baseline Gmail signup failed with HTTP $gmail_status" >&2
        sed -n '1,20p' "$response" >&2
        exit 1
        ;;
esac

for alias_email in "$gmail_nodot" "$gmail_plus" "$gmail_googlemail"; do
    alt_password="Alt-$(openssl rand -hex 12)"
    alias_status=$(curl -sS -o "$response" -w '%{http_code}' \
        -X POST \
        -H "apikey: $anon_key" \
        -H "Authorization: Bearer $anon_key" \
        -H "Content-Type: application/json" \
        --data "{\"email\":\"$alias_email\",\"password\":\"$alt_password\"}" \
        "$public_url/auth/v1/signup")

    case "$alias_status" in
        200|201)
            echo "Gmail alias signup should have been rejected for $alias_email (HTTP $alias_status)" >&2
            sed -n '1,20p' "$response" >&2
            exit 1
            ;;
    esac
done

gmail_count=$(query "select count(*) from auth.users where email in ('$gmail_base', '$gmail_nodot', '$gmail_plus', '$gmail_googlemail')")
[ "$gmail_count" = "1" ] || {
    echo "Expected exactly 1 Gmail user after alias signup attempts, got $gmail_count" >&2
    exit 1
}

echo "OK  signup, default addons, and Gmail alias uniqueness"
