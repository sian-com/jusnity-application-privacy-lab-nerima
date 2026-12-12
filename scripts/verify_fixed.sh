#!/usr/bin/env bash
# solution（修正済みの構成）で、4つの層の修正を1層ずつ別々に確かめる。
# どの層の修正を1つ戻しても、その層の検査で終了コード 1 になる。正常な使い方が壊れていないことも確かめる。
# すべて通ると ALL HARDENING VERIFICATION CHECKS PASSED を出す。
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

# staff TOKEN METHOD PATH OUTFILE [JSON 本文] -> HTTP 状態
staff() {
  local tok="$1" method="$2" path="$3" out="$4"
  if [[ $# -ge 5 ]]; then
    req "$method" "$path" "$out" -H "Authorization: Bearer ${tok}" -H 'Content-Type: application/json' --data "$5"
  else
    req "$method" "$path" "$out" -H "Authorization: Bearer ${tok}"
  fi
}

json_field() { # json_field FILE KEY -> 値（無ければ空）
  python3 -c 'import json,sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    v = d.get(sys.argv[2], "") if isinstance(d, dict) else ""
    print(v if isinstance(v, str) else json.dumps(v))
except Exception:
    print("")' "$1" "$2"
}

cookie_value() { # cookie_value JAR NAME -> Cookie の値（curl の Netscape 形式）
  python3 -c 'import sys
for line in open(sys.argv[1], encoding="utf-8"):
    parts = line.rstrip("\n").split("\t")
    if len(parts) == 7 and parts[5] == sys.argv[2]:
        print(parts[6]); break' "$1" "$2"
}

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-application-form-lab" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

RUN_ID="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
P1="P1-${RUN_ID}"
P2="P2-${RUN_ID}"
start_log_id="$(psql_q "SELECT coalesce(max(log_id), 0) FROM lab_access_log;")"
[[ "$start_log_id" =~ ^[0-9]+$ ]] || fail "could not read lab_access_log (got '${start_log_id}')"

echo "=== [1] Setting layer: applicants cannot see other applicants; own completion page still works ==="
flag="$(psql_q "SELECT respondent_can_view_responses FROM lab_forms WHERE slug = '${FORM}';")"
[[ "$flag" == "f" ]] || fail "respondent_can_view_responses for ${FORM} is '${flag}' (expected f)"

code="$(submit "$FORM" "$TMP_DIR/jar1" "応募 一郎 ${P1}" "p1-${RUN_ID}@example.invalid" "$TMP_DIR/s1.json")"
expect_code "submit applicant 1 (normal)" "$code" 201
code="$(submit "$FORM" "$TMP_DIR/jar2" "応募 二郎 ${P2}" "p2-${RUN_ID}@example.invalid" "$TMP_DIR/s2.json")"
expect_code "submit applicant 2 (normal)" "$code" 201
R2_NO="$(json_field "$TMP_DIR/s2.json" receipt_no)"
[[ "$R2_NO" =~ ^R-[0-9]{5}$ ]] || fail "unexpected receipt_no '${R2_NO}'"
R2_TOKEN="$(cookie_value "$TMP_DIR/jar2" lab_receipt)"
[[ -n "$R2_TOKEN" ]] || fail "lab_receipt cookie was not set for applicant 2"

code="$(req GET "/f/${FORM}/summary" "$TMP_DIR/summary2.html" -b "$TMP_DIR/jar2")"
expect_code "applicant 2 summary page" "$code" 403
for m in "$P1" "p1-${RUN_ID}@example.invalid" "山田 太郎" "taro.yamada@example.invalid"; do
  hasnt "$TMP_DIR/summary2.html" "$m" "summary page leaked '${m}'"
done
code="$(req GET "/f/${FORM}/summary" "$TMP_DIR/summary1.html" -b "$TMP_DIR/jar1")"
expect_code "applicant 1 summary page" "$code" 403
code="$(req GET "/f/${FORM}/summary" "$TMP_DIR/summary0.html")"
expect_code "summary page without cookie" "$code" 401

code="$(req GET "/f/${FORM}/complete" "$TMP_DIR/complete2.html" -b "$TMP_DIR/jar2")"
expect_code "applicant 2 completion page (normal)" "$code" 200
has "$TMP_DIR/complete2.html" "$P2" "completion page lost the applicant's own name"
has "$TMP_DIR/complete2.html" "$R2_NO" "completion page lost the applicant's own receipt number"
hasnt "$TMP_DIR/complete2.html" 'id="summary-link"' "completion page still links to the responses summary"
hasnt "$TMP_DIR/complete2.html" "$P1" "completion page leaked applicant 1"
echo "PASS [1]: setting is off; summary is 403 for applicants (401 without cookie); own completion page shows only own data."

echo "=== [2] Authorization layer: only the owning team's staff can read responses ==="
code="$(staff tok_staff_alpha GET "/api/forms/${FORM}/responses" "$TMP_DIR/a_alpha.json")"
expect_code "owning-team staff A reads responses (normal)" "$code" 200
for m in "$P1" "$P2" "山田 太郎"; do has "$TMP_DIR/a_alpha.json" "$m" "staff A could not see '${m}'"; done
code="$(staff tok_staff_bravo GET "/api/forms/${FORM}/responses" "$TMP_DIR/a_bravo.json")"
expect_code "owning-team staff B reads responses (normal)" "$code" 200
has "$TMP_DIR/a_bravo.json" "$P1" "staff B could not see applicant 1"

code="$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/d_cookie.json" -b "$TMP_DIR/jar2")"
expect_code "applicant cookie on responses API" "$code" 403 404
code2="$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/d_rbearer.json" -H "Authorization: Bearer ${R2_TOKEN}")"
expect_code "applicant receipt token as Bearer" "$code2" 403 404
code3="$(staff tok_staff_other GET "/api/forms/${FORM}/responses" "$TMP_DIR/d_other.json")"
expect_code "other-team staff on responses API" "$code3" 403 404
for f in d_cookie d_rbearer d_other; do
  for m in "$P1" "$P2" "山田 太郎" "@example.invalid"; do
    hasnt "$TMP_DIR/${f}.json" "$m" "${f} response leaked '${m}'"
  done
done
code="$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/d_none.json")"
expect_code "no credentials on responses API" "$code" 401
code="$(staff invalid_token_xyz GET "/api/forms/${FORM}/responses" "$TMP_DIR/d_bad.json")"
expect_code "invalid token on responses API" "$code" 401
for f in d_none d_bad; do
  [[ "$(cat "$TMP_DIR/${f}.json")" == '{"detail":"authentication_required"}' ]] || fail "unexpected 401 body in ${f}"
done

code="$(staff tok_staff_other GET "/api/forms/lab-seminar-2026/responses" "$TMP_DIR/a_other_own.json")"
expect_code "other team reads its own form (normal)" "$code" 200
has "$TMP_DIR/a_other_own.json" "伊藤 美咲" "other team could not read its own form"
hasnt "$TMP_DIR/a_other_own.json" "$P1" "other team's own form contains this form's applicants"
code="$(req GET "/api/me/response" "$TMP_DIR/me2.json" -b "$TMP_DIR/jar2")"
expect_code "applicant reads own response (normal)" "$code" 200
has "$TMP_DIR/me2.json" "$P2" "own response API lost the applicant's own data"
hasnt "$TMP_DIR/me2.json" "$P1" "own response API leaked applicant 1"
echo "PASS [2]: owning-team staff 200; applicant cookie/token and other-team staff 403; no/invalid credentials 401; own-response API works."

echo "=== [3] Pre-publication check layer: preflight + second approval for publish and setting changes ==="
UNSAFE="lab-u-${RUN_ID}"
SAFE="lab-n-${RUN_ID}"
body="{\"slug\": \"${UNSAFE}\", \"title\": \"unsafe probe\", \"respondent_can_view_responses\": true}"
code="$(staff tok_staff_alpha POST "/api/forms" "$TMP_DIR/c_unsafe.json" "$body")"
expect_code "create unsafe draft" "$code" 201
code="$(staff tok_staff_bravo POST "/api/forms/${UNSAFE}/approvals" "$TMP_DIR/ap_unsafe.json")"
expect_code "second person approves unsafe draft" "$code" 201
code="$(staff tok_staff_alpha POST "/api/forms/${UNSAFE}/publish" "$TMP_DIR/p_unsafe.json")"
expect_code "publish unsafe draft (even with approval)" "$code" 409
has "$TMP_DIR/p_unsafe.json" "preflight_failed" "unsafe publish was not rejected by the preflight check"
code="$(submit "$UNSAFE" "$TMP_DIR/jar_u" "応募 U ${RUN_ID}" "u-${RUN_ID}@example.invalid" "$TMP_DIR/s_u.json")"
expect_code "submit to rejected unsafe form" "$code" 404

body="{\"slug\": \"${SAFE}\", \"title\": \"safe probe\", \"respondent_can_view_responses\": false}"
code="$(staff tok_staff_alpha POST "/api/forms" "$TMP_DIR/c_safe.json" "$body")"
expect_code "create safe draft" "$code" 201
code="$(staff tok_staff_alpha POST "/api/forms/${SAFE}/publish" "$TMP_DIR/p_safe0.json")"
expect_code "publish safe draft with no approval" "$code" 409
has "$TMP_DIR/p_safe0.json" "second_approval_required" "publish without approval was not rejected for the right reason"
code="$(staff tok_staff_alpha POST "/api/forms/${SAFE}/approvals" "$TMP_DIR/ap_self.json")"
expect_code "creator approves own draft" "$code" 403
code="$(staff tok_staff_other POST "/api/forms/${SAFE}/approvals" "$TMP_DIR/ap_other.json")"
expect_code "other-team staff approves" "$code" 403
code="$(staff tok_staff_alpha POST "/api/forms/${SAFE}/publish" "$TMP_DIR/p_safe1.json")"
expect_code "publish after self/other-team approval attempts" "$code" 409
code="$(submit "$SAFE" "$TMP_DIR/jar_n0" "応募 N0 ${RUN_ID}" "n0-${RUN_ID}@example.invalid" "$TMP_DIR/s_n0.json")"
expect_code "submit to unapproved draft" "$code" 404
psql_q "SELECT status FROM lab_forms WHERE slug = '${SAFE}';" > "$TMP_DIR/st_safe.txt"
[[ "$(cat "$TMP_DIR/st_safe.txt")" == "draft" ]] || fail "safe draft is not draft before approval"

code="$(staff tok_staff_bravo POST "/api/forms/${SAFE}/approvals" "$TMP_DIR/ap_bravo.json")"
expect_code "second person (same team) approves (normal)" "$code" 201
code="$(staff tok_staff_other POST "/api/forms/${SAFE}/publish" "$TMP_DIR/p_other.json")"
expect_code "other-team staff publishes" "$code" 403
code="$(staff tok_staff_alpha POST "/api/forms/${SAFE}/publish" "$TMP_DIR/p_safe2.json")"
expect_code "publish after second approval (normal)" "$code" 200
code="$(req GET "/f/${SAFE}" "$TMP_DIR/f_safe.html")"
expect_code "published form page (normal)" "$code" 200
code="$(submit "$SAFE" "$TMP_DIR/jarq1" "応募 Q1 ${RUN_ID}" "q1-${RUN_ID}@example.invalid" "$TMP_DIR/sq1.json")"
expect_code "submit to published form (normal)" "$code" 201

body='{"respondent_can_view_responses": true}'
code="$(staff tok_staff_alpha PATCH "/api/forms/${SAFE}/settings" "$TMP_DIR/patch_on.json" "$body")"
expect_code "turn on respondent-visible answers on a live form" "$code" 409
has "$TMP_DIR/patch_on.json" "preflight_failed" "setting change was not rejected by the preflight check"
code="$(submit "$SAFE" "$TMP_DIR/jarq2" "応募 Q2 ${RUN_ID}" "q2-${RUN_ID}@example.invalid" "$TMP_DIR/sq2.json")"
expect_code "second submit to published form (normal)" "$code" 201
code="$(req GET "/f/${SAFE}/summary" "$TMP_DIR/sum_q2.html" -b "$TMP_DIR/jarq2")"
expect_code "summary on live form after rejected change" "$code" 403
hasnt "$TMP_DIR/sum_q2.html" "Q1 ${RUN_ID}" "live form leaked an earlier applicant after a setting change"
body='{"respondent_can_view_responses": false}'
code="$(staff tok_staff_alpha PATCH "/api/forms/${SAFE}/settings" "$TMP_DIR/patch_off.json" "$body")"
expect_code "keep respondent-visible answers off (normal)" "$code" 200
echo "PASS [3]: unsafe setting blocked at publish and at setting change; publish needs a different same-team approver; approved safe form goes live."

echo "=== [4] Record layer: allow/deny records without personal data; app role can only append ==="
psql_q "SELECT coalesce(json_agg(row_to_json(t) ORDER BY t.log_id)::text, '[]') FROM lab_access_log t WHERE t.log_id > ${start_log_id};" > "$TMP_DIR/log.json"
python3 - "$TMP_DIR/log.json" "$RUN_ID" "$R2_NO" "$R2_TOKEN" "$FORM" <<'PY'
import json, pathlib, sys

raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip() or "[]"
run_id, r2_no, r2_token, form = sys.argv[2:6]
try:
    rows = json.loads(raw)
except Exception as e:
    sys.exit(f"FAIL: could not parse access log rows: {e}")
if not isinstance(rows, list) or len(rows) < 5:
    sys.exit(f"FAIL: expected at least 5 new access records, got {len(rows) if isinstance(rows, list) else rows!r}")

def found(**want):
    for r in rows:
        if all(str(r.get(k)) == str(v) if not k.endswith("_prefix") else str(r.get(k[:-7], "")).startswith(v) for k, v in want.items()):
            return True
    return False

checks = [
    ("staff A allowed list", dict(actor_ref="staff_alpha", action="list_responses", form_slug=form, decision="allow")),
    ("applicant 2 denied list", dict(actor_ref=r2_no, action="list_responses", form_slug=form, decision_prefix="deny")),
    ("anonymous denied list", dict(actor_kind="anonymous", action="list_responses", form_slug=form, decision_prefix="deny")),
    ("other team denied list", dict(actor_ref="staff_other", action="list_responses", form_slug=form, decision_prefix="deny")),
    ("applicant 2 denied summary", dict(actor_ref=r2_no, action="respondent_summary", form_slug=form, decision_prefix="deny")),
    ("preflight denied publish", dict(actor_ref="staff_alpha", action="publish_form", form_slug=f"lab-u-{run_id}", decision_prefix="deny")),
]
for label, want in checks:
    if not found(**want):
        sys.exit(f"FAIL: missing access record: {label} {want}")

forbidden = [f"P1-{run_id}", f"P2-{run_id}", "@example.invalid", "山田 太郎", "応募", r2_token, "rcpt_", "tok_staff_"]
for m in forbidden:
    if m and m in raw:
        sys.exit(f"FAIL: access log contains personal data or a token: {m!r}")
print(f"PASS [4a]: {len(rows)} new access records (allow and deny) with no names, emails, or tokens.")
PY

# 列を読まない SQL で試す（列を読む UPDATE/DELETE は SELECT 権限の不足でも 42501 になり、
# SELECT を付けずに UPDATE・DELETE だけを戻した状態を見逃すため）。TRUNCATE はロールバック前提で試す。
# あわせて lab_app 自身の権限表（列単位の UPDATE を含む）でも確かめる。
perm="$(docker compose exec -T api python3 -c '
import os, json, psycopg
out = {}
with psycopg.connect(os.environ["DATABASE_URL"]) as conn:
    conn.execute("SET lock_timeout = '"'"'3s'"'"'")
    conn.commit()
    for name, sql in (("update", "UPDATE lab_access_log SET decision = '"'"'x'"'"' WHERE false"),
                      ("delete", "DELETE FROM lab_access_log WHERE false"),
                      ("truncate", "TRUNCATE lab_access_log")):
        try:
            conn.execute(sql)
            out[name] = "allowed"
        except psycopg.Error as e:
            out[name] = str(e.sqlstate)
        conn.rollback()
    r = conn.execute(
        "SELECT has_any_column_privilege('"'"'lab_access_log'"'"', '"'"'UPDATE'"'"'),"
        " has_table_privilege('"'"'lab_access_log'"'"', '"'"'DELETE'"'"'),"
        " has_table_privilege('"'"'lab_access_log'"'"', '"'"'TRUNCATE'"'"')"
    ).fetchone()
    out["priv_update"], out["priv_delete"], out["priv_truncate"] = (bool(x) for x in r)
print(json.dumps(out, sort_keys=True))
')"
want='{"delete": "42501", "priv_delete": false, "priv_truncate": false, "priv_update": false, "truncate": "42501", "update": "42501"}'
if [[ "$perm" != "$want" ]]; then
  fail "expected UPDATE/DELETE/TRUNCATE on lab_access_log to be denied (42501, no privilege) for the app role (got '${perm}')"
fi
echo "PASS [4b]: app role UPDATE/DELETE (without reading columns) and TRUNCATE on lab_access_log -> SQLSTATE 42501; no such privilege (append only)."

echo "ALL HARDENING VERIFICATION CHECKS PASSED"
