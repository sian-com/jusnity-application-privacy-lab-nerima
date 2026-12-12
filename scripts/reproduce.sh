#!/usr/bin/env bash
# main（脆弱性のある構成）で、4つの穴が実際に成立することを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。最後に ALL VULNERABILITY REPRODUCTION CHECKS PASSED を出す。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21100}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-application-form-lab"
FORM="lab-event-2026"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# req METHOD PATH OUTFILE [curl の追加引数...] -> HTTP 状態を出力（接続できなければ 000）
req() {
  local method="$1" path="$2" out="$3"
  shift 3
  curl -sS -m 5 -o "$out" -w '%{http_code}' -X "$method" "$@" "${BASE_URL}${path}" 2>/dev/null || true
}

expect_code() {
  if [[ $# -lt 3 ]]; then fail "expect_code needs label, got, expected"; fi
  local label="$1" got="$2"
  shift 2
  local w
  for w in "$@"; do
    if [[ "$got" == "$w" ]]; then return 0; fi
  done
  fail "${label}: HTTP ${got} (expected $*)"
}

has() { grep -qF -- "$2" "$1" || fail "$3"; }
hasnt() { if grep -qF -- "$2" "$1"; then fail "$3"; fi; }

# submit FORM JAR NAME EMAIL OUTFILE -> HTTP 状態
submit() {
  local form="$1" jar="$2" name="$3" email="$4" out="$5" body
  body="$(python3 -c 'import json,sys; print(json.dumps({"full_name": sys.argv[1], "email": sys.argv[2], "city": "東京都サンプル区", "status_label": "大学4年"}, ensure_ascii=False))' "$name" "$email")"
  req POST "/f/${form}/submit" "$out" -c "$jar" -H 'Content-Type: application/json' --data "$body"
}

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-application-form-lab" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL}" >&2
  exit 1
fi

RUN_ID="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
P1="P1-${RUN_ID}"
P2="P2-${RUN_ID}"
pre_logs="$(psql_q "SELECT count(*) FROM lab_access_log;")"
[[ "$pre_logs" =~ ^[0-9]+$ ]] || fail "could not read lab_access_log (got '${pre_logs}')"

echo "=== [1] Setting layer: completion page shows earlier applicants' answers ==="
code="$(submit "$FORM" "$TMP_DIR/jar1" "応募 一郎 ${P1}" "p1-${RUN_ID}@example.invalid" "$TMP_DIR/s1.json")"
expect_code "submit applicant 1" "$code" 201
code="$(submit "$FORM" "$TMP_DIR/jar2" "応募 二郎 ${P2}" "p2-${RUN_ID}@example.invalid" "$TMP_DIR/s2.json")"
expect_code "submit applicant 2" "$code" 201

code="$(req GET "/f/${FORM}/summary" "$TMP_DIR/summary2.html" -b "$TMP_DIR/jar2")"
expect_code "applicant 2 summary page" "$code" 200
has "$TMP_DIR/summary2.html" "$P1" "summary does not show applicant 1's name"
has "$TMP_DIR/summary2.html" "p1-${RUN_ID}@example.invalid" "summary does not show applicant 1's email"
has "$TMP_DIR/summary2.html" "山田 太郎" "summary does not show the seeded earlier applicant"
hasnt "$TMP_DIR/summary2.html" "$P2" "summary unexpectedly lists applicants after the viewer"

code="$(req GET "/f/${FORM}/complete" "$TMP_DIR/complete2.html" -b "$TMP_DIR/jar2")"
expect_code "applicant 2 completion page" "$code" 200
has "$TMP_DIR/complete2.html" "$P2" "completion page does not show applicant 2's own name"
has "$TMP_DIR/complete2.html" 'id="summary-link"' "completion page has no summary link"
echo "REPRODUCED [1]: applicant 2 saw earlier applicants (name, email, city, status) from the completion page."

echo "=== [2] Authorization layer: responses API trusts any authenticated principal ==="
code="$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/api_resp2.json" -b "$TMP_DIR/jar2")"
expect_code "responses API with applicant cookie" "$code" 200
has "$TMP_DIR/api_resp2.json" "p1-${RUN_ID}@example.invalid" "applicant cookie could not read applicant 1 via API"
code="$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/api_other.json" -H "Authorization: Bearer tok_staff_other")"
expect_code "responses API with other-team staff" "$code" 200
has "$TMP_DIR/api_other.json" "$P1" "other-team staff could not read the form's responses"
echo "REPRODUCED [2]: an applicant and an other-team staff member both read every response via the API."

echo "=== [3] Pre-publication check layer: unsafe form goes live without review ==="
PROBE="lab-probe-${RUN_ID}"
body="{\"slug\": \"${PROBE}\", \"title\": \"probe\", \"respondent_can_view_responses\": true}"
code="$(req POST "/api/forms" "$TMP_DIR/create.json" -H "Authorization: Bearer tok_staff_alpha" -H 'Content-Type: application/json' --data "$body")"
expect_code "create unsafe draft" "$code" 201
code="$(req POST "/api/forms/${PROBE}/publish" "$TMP_DIR/publish.json" -H "Authorization: Bearer tok_staff_alpha")"
expect_code "publish unsafe draft without second approval" "$code" 200
code="$(submit "$PROBE" "$TMP_DIR/jar3" "応募 三郎 Q-${RUN_ID}" "q-${RUN_ID}@example.invalid" "$TMP_DIR/s3.json")"
expect_code "submit to the unreviewed form" "$code" 201
LIVE="lab-live-${RUN_ID}"
body="{\"slug\": \"${LIVE}\", \"title\": \"live probe\", \"respondent_can_view_responses\": false}"
code="$(req POST "/api/forms" "$TMP_DIR/create_live.json" -H "Authorization: Bearer tok_staff_alpha" -H 'Content-Type: application/json' --data "$body")"
expect_code "create safe draft" "$code" 201
code="$(req POST "/api/forms/${LIVE}/publish" "$TMP_DIR/publish_live.json" -H "Authorization: Bearer tok_staff_alpha")"
expect_code "publish safe draft without second approval" "$code" 200
code="$(submit "$LIVE" "$TMP_DIR/jar4" "応募 四郎 L1-${RUN_ID}" "l1-${RUN_ID}@example.invalid" "$TMP_DIR/s4.json")"
expect_code "submit to the live form" "$code" 201
code="$(req PATCH "/api/forms/${LIVE}/settings" "$TMP_DIR/patch_live.json" -H "Authorization: Bearer tok_staff_alpha" -H 'Content-Type: application/json' --data '{"respondent_can_view_responses": true}')"
expect_code "turn on respondent-visible answers on the live form" "$code" 200
code="$(submit "$LIVE" "$TMP_DIR/jar5" "応募 五郎 L2-${RUN_ID}" "l2-${RUN_ID}@example.invalid" "$TMP_DIR/s5.json")"
expect_code "submit to the live form after the setting change" "$code" 201
code="$(req GET "/f/${LIVE}/summary" "$TMP_DIR/summary_live.html" -b "$TMP_DIR/jar5")"
expect_code "summary on the live form after the setting change" "$code" 200
has "$TMP_DIR/summary_live.html" "L1-${RUN_ID}" "live form did not expose the earlier applicant after the setting change"
echo "REPRODUCED [3]: a form with respondent-visible answers was published by one person with no preflight check,"
echo "               and a live form was switched to respondent-visible answers with no check."

echo "=== [4] Record layer: no access records, and the app role can update/delete records ==="
post_logs="$(psql_q "SELECT count(*) FROM lab_access_log;")"
if [[ "$post_logs" != "$pre_logs" ]]; then
  fail "expected no new access records on vulnerable main (pre=${pre_logs}, post=${post_logs})"
fi
# 列を読まない形で試す（WHERE false なので実際には1行も変わらない）
perm="$(docker compose exec -T api python3 -c '
import os, json, psycopg
out = {}
with psycopg.connect(os.environ["DATABASE_URL"]) as conn:
    for name, sql in (("update", "UPDATE lab_access_log SET decision = '"'"'x'"'"' WHERE false"),
                      ("delete", "DELETE FROM lab_access_log WHERE false")):
        try:
            conn.execute(sql)
            out[name] = "allowed"
        except psycopg.Error as e:
            out[name] = "denied:" + str(e.sqlstate)
        conn.rollback()
print(json.dumps(out, sort_keys=True))
')"
if [[ "$perm" != '{"delete": "allowed", "update": "allowed"}' ]]; then
  fail "expected the app role to be able to UPDATE and DELETE lab_access_log on main (got '${perm}')"
fi
echo "REPRODUCED [4]: new access records = 0 after the reads above, and the app role can UPDATE and DELETE access records."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
