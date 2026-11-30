#!/usr/bin/env bash
# Use a disposable test database with a synthetic card and two distinct test buyers.
set -euo pipefail
: "${TEST_DATABASE_URL:?Database URL for a migrated test project required}"
: "${TEST_CARD:?Synthetic listing UUID required}"
: "${TEST_BUYER_A:?First test buyer UUID required}"
: "${TEST_BUYER_B:?Second test buyer UUID required}"
[[ "$TEST_BUYER_A" != "$TEST_BUYER_B" ]] || exit 2
results=$(mktemp -d)
trap 'rm -rf "$results"' EXIT
reserve() {
  psql "$TEST_DATABASE_URL" -XqAt -v ON_ERROR_STOP=1 -v buyer="$1" -v card="$TEST_CARD" <<'SQL'
begin;
set local role authenticated;
select set_config('request.jwt.claim.sub', :'buyer', true) as jwt_subject \gset
select public.start_checkout(array[:'card'::uuid],gen_random_uuid());
select pg_sleep(0.3);
commit;
SQL
}
reserve "$TEST_BUYER_A" >"$results/a" 2>"$results/a.err" & first=$!
reserve "$TEST_BUYER_B" >"$results/b" 2>"$results/b.err" & second=$!
one=0; two=0
wait "$first" || one=$?
wait "$second" || two=$?
if [[ $one -eq 0 && $two -ne 0 ]]; then
  winner=a; loser=b; buyer=$TEST_BUYER_A
elif [[ $two -eq 0 && $one -ne 0 ]]; then
  winner=b; loser=a; buyer=$TEST_BUYER_B
else
  echo 'Expected exactly one accepted reservation.' >&2
  cat "$results/"*.err >&2
  exit 1
fi
order_id=$(head -n 1 "$results/$winner")
psql "$TEST_DATABASE_URL" -XqAt -v ON_ERROR_STOP=1 -v buyer="$buyer" -v order_id="$order_id" <<'SQL'
begin;
set local role authenticated;
select set_config('request.jwt.claim.sub', :'buyer', true) as jwt_subject \gset
select public.mock_checkout(:'order_id'::uuid,'cancelled');
commit;
SQL
grep -qi 'reserverat' "$results/$loser.err"
echo 'OK: one reservation, one conflict, synthetic card released.'
