"""教材用の応募フォームアプリ（solution：修正済みの構成）。

データはすべて架空。実在の組織・サービスのフォームや設定項目を写したものではない。
main の4つの穴を次のように直している（README の「修正の中身」を参照）。
  1. 設定層：回答者に回答の概要を見せる設定を無効にした（db/init.sql）。設定が無効なら完了画面にリンクを出さず、概要画面は 403
  2. 認可層：回答一覧 API は、フォームを所有するチームの事務局スタッフだけに許す（既定で拒否）
  3. 公開前確認層：公開と設定変更の前に設定を点検し、作成者以外の同じチームの担当者の承認を必須にした
  4. 記録層：閲覧の許可・拒否を個人情報とトークンを含めずに記録する。DB ロールは追記だけ（db/init.sql）
"""
import os
import re
import secrets
from html import escape

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE = "jusnity-application-form-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]
COOKIE_NAME = "lab_receipt"
SLUG_RE = re.compile(r"^lab-[a-z0-9-]{3,40}$")
EMAIL_RE = re.compile(r"^[A-Za-z0-9._+-]{1,64}@[A-Za-z0-9.-]{1,120}$")

# このラボのフォームはすべて個人情報（氏名・メールアドレス・居住地・在学/就業等の状況）を集める。
# 個人情報を集めるフォームでは、回答者に他の回答を見せる設定を有効にしてはいけない。
PREFLIGHT_UNSAFE_SETTING = "respondent_can_view_responses_must_be_off"

app = FastAPI(title="Lab Application Form", docs_url=None, redoc_url=None, openapi_url=None)


@app.middleware("http")
async def no_store(request: Request, call_next):
    resp = await call_next(request)
    if request.url.path != "/ready":
        resp.headers["Cache-Control"] = "no-store"
    return resp


def connect():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def err(status: int, detail: str) -> JSONResponse:
    return JSONResponse({"detail": detail}, status_code=status)


def page(title: str, body: str, status: int = 200) -> HTMLResponse:
    doc = (
        '<!doctype html><html lang="ja"><head><meta charset="utf-8">'
        f"<title>{escape(title)}</title></head><body><main>{body}</main></body></html>"
    )
    return HTMLResponse(doc, status_code=status)


def bearer_token(request: Request) -> str:
    h = request.headers.get("authorization", "")
    if h[:7].lower() == "bearer ":
        return h[7:].strip()
    return ""


def staff_by_token(conn, token: str):
    if not token:
        return None
    return conn.execute("SELECT staff_id, team FROM lab_staff WHERE api_token = %s", (token,)).fetchone()


def respondent_by_token(conn, token: str):
    if not token:
        return None
    return conn.execute(
        "SELECT response_id, form_slug, receipt_no, full_name FROM lab_responses WHERE receipt_token = %s",
        (token,),
    ).fetchone()


def get_form(conn, slug: str):
    if not SLUG_RE.match(slug):
        return None
    return conn.execute(
        "SELECT slug, title, owner_team, created_by, status, respondent_can_view_responses"
        " FROM lab_forms WHERE slug = %s",
        (slug,),
    ).fetchone()


def current_respondent(conn, request: Request, slug: str):
    me = respondent_by_token(conn, request.cookies.get(COOKIE_NAME, ""))
    if me and me["form_slug"] == slug:
        return me
    return None


def audit(conn, actor_kind: str, actor_ref, action: str, slug: str, decision: str, returned_count=None) -> None:
    """閲覧・操作の許可と拒否を記録する。氏名・メールアドレス・トークンは入れない。

    actor_ref はスタッフID（staff_alpha など）か受付番号（R-00005 など）だけ。
    form_slug は形式に合うものだけを残し、利用者が送った任意の文字列は記録しない。
    """
    conn.execute(
        "INSERT INTO lab_access_log (actor_kind, actor_ref, action, form_slug, decision, returned_count)"
        " VALUES (%s, %s, %s, %s, %s, %s)",
        (actor_kind, actor_ref, action, slug if SLUG_RE.match(slug or "") else None, decision, returned_count),
    )


def preflight(form) -> list[str]:
    reasons = []
    if form["respondent_can_view_responses"]:
        reasons.append(PREFLIGHT_UNSAFE_SETTING)
    return reasons


@app.get("/ready")
def ready():
    with connect() as conn:
        conn.execute("SELECT 1")
    return {"service": SERVICE, "variant": VARIANT, "status": "ok"}


# ---------------------------------------------------------------- 応募者側の画面


@app.get("/f/{slug}")
def form_page(slug: str):
    with connect() as conn:
        form = get_form(conn, slug)
    if not form or form["status"] != "published":
        return page("見つかりません", "<p>フォームが見つかりません。</p>", 404)
    return page(
        form["title"],
        f"<h1>{escape(form['title'])}</h1>"
        f"<p>POST /f/{escape(slug)}/submit に JSON（full_name, email, city, status_label）を送ると申込できます（教材用）。</p>",
    )


class SubmitIn(BaseModel):
    full_name: str = Field(min_length=1, max_length=60)
    email: str = Field(min_length=3, max_length=190)
    city: str = Field(min_length=1, max_length=60)
    status_label: str = Field(min_length=1, max_length=40)


@app.post("/f/{slug}/submit")
def submit(slug: str, body: SubmitIn):
    if not EMAIL_RE.match(body.email):
        return err(422, "invalid_email")
    with connect() as conn:
        form = get_form(conn, slug)
        if not form or form["status"] != "published":
            return err(404, "form_not_found")
        rid = conn.execute("SELECT nextval('lab_responses_response_id_seq') AS id").fetchone()["id"]
        receipt_no = f"R-{rid:05d}"
        token = "rcpt_" + secrets.token_hex(16)
        conn.execute(
            "INSERT INTO lab_responses (response_id, form_slug, receipt_no, receipt_token, full_name, email, city, status_label)"
            " VALUES (%s, %s, %s, %s, %s, %s, %s, %s)",
            (rid, slug, receipt_no, token, body.full_name, body.email, body.city, body.status_label),
        )
    resp = JSONResponse({"receipt_no": receipt_no, "completion_url": f"/f/{slug}/complete"}, status_code=201)
    resp.set_cookie(COOKIE_NAME, token, httponly=True, samesite="lax", path="/")
    return resp


@app.get("/f/{slug}/complete")
def complete(slug: str, request: Request):
    with connect() as conn:
        form = get_form(conn, slug)
        me = current_respondent(conn, request, slug) if form else None
    if not form or not me:
        return page("受付情報がありません", "<p>受付情報が見つかりません。</p>", 401)
    body = (
        "<h1>申込を受け付けました</h1>"
        f"<p id=\"receipt-no\">受付番号：{escape(me['receipt_no'])}</p>"
        f"<p id=\"own-name\">{escape(me['full_name'])} さんの申込を受け付けました。</p>"
    )
    if form["respondent_can_view_responses"]:
        body += f"<p><a id=\"summary-link\" href=\"/f/{escape(slug)}/summary\">これまでの回答の概要を見る</a></p>"
    return page("申込完了", body)


@app.get("/f/{slug}/summary")
def summary(slug: str, request: Request):
    with connect() as conn:
        form = get_form(conn, slug)
        me = current_respondent(conn, request, slug) if form else None
        if not form or not me:
            audit(conn, "anonymous", None, "respondent_summary", slug, "deny_unauthenticated")
            return page("受付情報がありません", "<p>受付情報が見つかりません。</p>", 401)
        if not form["respondent_can_view_responses"]:
            audit(conn, "respondent", me["receipt_no"], "respondent_summary", slug, "deny_setting_off")
            return page("表示できません", "<p>この画面は公開されていません。</p>", 403)
        rows = conn.execute(
            "SELECT receipt_no, full_name, email, city, status_label FROM lab_responses"
            " WHERE form_slug = %s AND response_id < %s ORDER BY response_id",
            (slug, me["response_id"]),
        ).fetchall()
        audit(conn, "respondent", me["receipt_no"], "respondent_summary", slug, "allow", len(rows))
    trs = "".join(
        "<tr>" + "".join(f"<td>{escape(str(r[k]))}</td>" for k in ("receipt_no", "full_name", "email", "city", "status_label")) + "</tr>"
        for r in rows
    )
    return page(
        "回答の概要",
        "<h1>これまでの回答</h1><table id=\"responses\"><tr><th>受付番号</th><th>氏名</th><th>メールアドレス</th>"
        f"<th>居住地</th><th>在学・就業等の状況</th></tr>{trs}</table>",
    )


@app.get("/api/me/response")
def my_response(request: Request):
    token = request.cookies.get(COOKIE_NAME, "") or bearer_token(request)
    with connect() as conn:
        me = (
            conn.execute(
                "SELECT form_slug, receipt_no, full_name, email, city, status_label FROM lab_responses WHERE receipt_token = %s",
                (token,),
            ).fetchone()
            if token
            else None
        )
        if not me:
            audit(conn, "anonymous", None, "own_response", "", "deny_unauthenticated")
            return err(401, "authentication_required")
        audit(conn, "respondent", me["receipt_no"], "own_response", me["form_slug"], "allow", 1)
    return {"response": me}


# ---------------------------------------------------------------- 事務局側の API


@app.get("/api/forms/{slug}/responses")
def list_responses(slug: str, request: Request):
    with connect() as conn:
        staff = staff_by_token(conn, bearer_token(request))
        if not staff:
            # 応募者の Cookie・受付トークンは事務局の資格にならない（既定で拒否）
            tok = bearer_token(request) or request.cookies.get(COOKIE_NAME, "")
            respondent = respondent_by_token(conn, tok)
            if respondent:
                audit(conn, "respondent", respondent["receipt_no"], "list_responses", slug, "deny_not_staff")
                return err(403, "forbidden")
            audit(conn, "anonymous", None, "list_responses", slug, "deny_unauthenticated")
            return err(401, "authentication_required")
        form = get_form(conn, slug)
        if not form:
            audit(conn, "staff", staff["staff_id"], "list_responses", slug, "deny_not_found")
            return err(404, "form_not_found")
        if form["owner_team"] != staff["team"]:
            audit(conn, "staff", staff["staff_id"], "list_responses", slug, "deny_other_team")
            return err(403, "forbidden")
        rows = conn.execute(
            "SELECT receipt_no, full_name, email, city, status_label, submitted_at::text AS submitted_at"
            " FROM lab_responses WHERE form_slug = %s ORDER BY response_id",
            (slug,),
        ).fetchall()
        audit(conn, "staff", staff["staff_id"], "list_responses", slug, "allow", len(rows))
    return {"form": slug, "count": len(rows), "responses": rows}


class FormCreate(BaseModel):
    slug: str
    title: str = Field(min_length=1, max_length=80)
    respondent_can_view_responses: bool = False


class SettingsPatch(BaseModel):
    respondent_can_view_responses: bool


def staff_for_form(conn, request: Request, slug: str, action: str):
    """事務局スタッフで、かつフォームの所有チームであることを確かめる。だめなら (None, None, 応答) を返す。"""
    staff = staff_by_token(conn, bearer_token(request))
    if not staff:
        audit(conn, "anonymous", None, action, slug, "deny_unauthenticated")
        return None, None, err(401, "authentication_required")
    form = get_form(conn, slug)
    if not form:
        audit(conn, "staff", staff["staff_id"], action, slug, "deny_not_found")
        return None, None, err(404, "form_not_found")
    if form["owner_team"] != staff["team"]:
        audit(conn, "staff", staff["staff_id"], action, slug, "deny_other_team")
        return None, None, err(403, "forbidden")
    return staff, form, None


@app.post("/api/forms")
def create_form(body: FormCreate, request: Request):
    if not SLUG_RE.match(body.slug):
        return err(422, "invalid_slug")
    with connect() as conn:
        staff = staff_by_token(conn, bearer_token(request))
        if not staff:
            audit(conn, "anonymous", None, "create_form", body.slug, "deny_unauthenticated")
            return err(401, "authentication_required")
        try:
            conn.execute(
                "INSERT INTO lab_forms (slug, title, owner_team, created_by, status, respondent_can_view_responses)"
                " VALUES (%s, %s, %s, %s, 'draft', %s)",
                (body.slug, body.title, staff["team"], staff["staff_id"], body.respondent_can_view_responses),
            )
        except psycopg.errors.UniqueViolation:
            return err(409, "slug_taken")
        audit(conn, "staff", staff["staff_id"], "create_form", body.slug, "allow")
    return JSONResponse({"slug": body.slug, "status": "draft"}, status_code=201)


@app.post("/api/forms/{slug}/approvals")
def approve_form(slug: str, request: Request):
    with connect() as conn:
        staff, form, denied = staff_for_form(conn, request, slug, "approve_form")
        if denied:
            return denied
        if staff["staff_id"] == form["created_by"]:
            audit(conn, "staff", staff["staff_id"], "approve_form", slug, "deny_self_approval")
            return err(403, "self_approval_not_allowed")
        conn.execute(
            "INSERT INTO lab_form_approvals (form_slug, approver) VALUES (%s, %s) ON CONFLICT DO NOTHING",
            (slug, staff["staff_id"]),
        )
        audit(conn, "staff", staff["staff_id"], "approve_form", slug, "allow")
    return JSONResponse({"slug": slug, "approved_by": staff["staff_id"]}, status_code=201)


@app.post("/api/forms/{slug}/publish")
def publish_form(slug: str, request: Request):
    with connect() as conn:
        staff, form, denied = staff_for_form(conn, request, slug, "publish_form")
        if denied:
            return denied
        if form["status"] != "draft":
            return err(409, "not_draft")
        reasons = preflight(form)
        if reasons:
            audit(conn, "staff", staff["staff_id"], "publish_form", slug, "deny_preflight")
            return JSONResponse({"detail": "preflight_failed", "reasons": reasons}, status_code=409)
        # 2人目の確認：作成者本人以外で、同じチームの担当者の承認が要る
        n = conn.execute(
            "SELECT count(*) AS n FROM lab_form_approvals a JOIN lab_staff s ON s.staff_id = a.approver"
            " WHERE a.form_slug = %s AND a.approver <> %s AND s.team = %s",
            (slug, form["created_by"], form["owner_team"]),
        ).fetchone()["n"]
        if n < 1:
            audit(conn, "staff", staff["staff_id"], "publish_form", slug, "deny_second_approval_required")
            return err(409, "second_approval_required")
        conn.execute("UPDATE lab_forms SET status = 'published' WHERE slug = %s AND status = 'draft'", (slug,))
        audit(conn, "staff", staff["staff_id"], "publish_form", slug, "allow")
    return {"slug": slug, "status": "published"}


@app.patch("/api/forms/{slug}/settings")
def patch_settings(slug: str, body: SettingsPatch, request: Request):
    with connect() as conn:
        staff, form, denied = staff_for_form(conn, request, slug, "change_settings")
        if denied:
            return denied
        # 変更後の設定にも同じ点検をかける（公開中・下書きを問わず、回答者に回答を見せる側へは変えられない）
        if preflight({**form, "respondent_can_view_responses": body.respondent_can_view_responses}):
            audit(conn, "staff", staff["staff_id"], "change_settings", slug, "deny_preflight")
            return JSONResponse({"detail": "preflight_failed", "reasons": [PREFLIGHT_UNSAFE_SETTING]}, status_code=409)
        conn.execute(
            "UPDATE lab_forms SET respondent_can_view_responses = %s WHERE slug = %s",
            (body.respondent_can_view_responses, slug),
        )
        audit(conn, "staff", staff["staff_id"], "change_settings", slug, "allow")
    return {"slug": slug, "respondent_can_view_responses": body.respondent_can_view_responses}
