"""教材用の応募フォームアプリ（main：脆弱性のある構成）。

データはすべて架空。実在の組織・サービスのフォームや設定項目を写したものではない。
このブランチには次の4つの穴がある（README の「演習の手順」を参照）。
  1. 設定層：回答者に回答の概要を見せる設定が ON のまま公開され、申込完了後の画面から前の応募者の情報が見える
  2. 認可層：回答一覧 API が「認証済みか」だけを見て、事務局（フォームの所有チーム）かを確かめない
  3. 公開前確認層：フォームの公開と設定変更に、設定の点検も2人目の承認も要らない
  4. 記録層：閲覧の記録を残さず、記録のテーブルをアプリが書き換え・削除できる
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
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]
COOKIE_NAME = "lab_receipt"
SLUG_RE = re.compile(r"^lab-[a-z0-9-]{3,40}$")
EMAIL_RE = re.compile(r"^[A-Za-z0-9._+-]{1,64}@[A-Za-z0-9.-]{1,120}$")

app = FastAPI(title="Lab Application Form", docs_url=None, redoc_url=None, openapi_url=None)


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
            return page("受付情報がありません", "<p>受付情報が見つかりません。</p>", 401)
        if not form["respondent_can_view_responses"]:
            return page("表示できません", "<p>この画面は公開されていません。</p>", 403)
        # 設定が ON だと、自分より前に申し込んだ人の回答がそのまま並ぶ
        rows = conn.execute(
            "SELECT receipt_no, full_name, email, city, status_label FROM lab_responses"
            " WHERE form_slug = %s AND response_id < %s ORDER BY response_id",
            (slug, me["response_id"]),
        ).fetchall()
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
        return err(401, "authentication_required")
    return {"response": me}


# ---------------------------------------------------------------- 事務局側の API


@app.get("/api/forms/{slug}/responses")
def list_responses(slug: str, request: Request):
    with connect() as conn:
        tok = bearer_token(request)
        staff = staff_by_token(conn, tok)
        respondent = None if staff else (respondent_by_token(conn, tok) or respondent_by_token(conn, request.cookies.get(COOKIE_NAME, "")))
        if not staff and not respondent:
            return err(401, "authentication_required")
        # 認証済みかどうかだけを見ていて、事務局（フォームの所有チーム）かどうかを確かめていない
        form = get_form(conn, slug)
        if not form:
            return err(404, "form_not_found")
        rows = conn.execute(
            "SELECT receipt_no, full_name, email, city, status_label, submitted_at::text AS submitted_at"
            " FROM lab_responses WHERE form_slug = %s ORDER BY response_id",
            (slug,),
        ).fetchall()
    return {"form": slug, "count": len(rows), "responses": rows}


class FormCreate(BaseModel):
    slug: str
    title: str = Field(min_length=1, max_length=80)
    respondent_can_view_responses: bool = False


class SettingsPatch(BaseModel):
    respondent_can_view_responses: bool


@app.post("/api/forms")
def create_form(body: FormCreate, request: Request):
    if not SLUG_RE.match(body.slug):
        return err(422, "invalid_slug")
    with connect() as conn:
        staff = staff_by_token(conn, bearer_token(request))
        if not staff:
            return err(401, "authentication_required")
        try:
            conn.execute(
                "INSERT INTO lab_forms (slug, title, owner_team, created_by, status, respondent_can_view_responses)"
                " VALUES (%s, %s, %s, %s, 'draft', %s)",
                (body.slug, body.title, staff["team"], staff["staff_id"], body.respondent_can_view_responses),
            )
        except psycopg.errors.UniqueViolation:
            return err(409, "slug_taken")
    return JSONResponse({"slug": body.slug, "status": "draft"}, status_code=201)


@app.post("/api/forms/{slug}/approvals")
def approve_form(slug: str, request: Request):
    with connect() as conn:
        staff = staff_by_token(conn, bearer_token(request))
        if not staff:
            return err(401, "authentication_required")
        form = get_form(conn, slug)
        if not form:
            return err(404, "form_not_found")
        # 作成者本人の承認も、別チームの承認も、そのまま受け付ける
        conn.execute(
            "INSERT INTO lab_form_approvals (form_slug, approver) VALUES (%s, %s) ON CONFLICT DO NOTHING",
            (slug, staff["staff_id"]),
        )
    return JSONResponse({"slug": slug, "approved_by": staff["staff_id"]}, status_code=201)


@app.post("/api/forms/{slug}/publish")
def publish_form(slug: str, request: Request):
    with connect() as conn:
        staff = staff_by_token(conn, bearer_token(request))
        if not staff:
            return err(401, "authentication_required")
        form = get_form(conn, slug)
        if not form:
            return err(404, "form_not_found")
        if form["status"] != "draft":
            return err(409, "not_draft")
        # 設定の点検も、2人目の承認も確かめずに公開する
        conn.execute("UPDATE lab_forms SET status = 'published' WHERE slug = %s", (slug,))
    return {"slug": slug, "status": "published"}


@app.patch("/api/forms/{slug}/settings")
def patch_settings(slug: str, body: SettingsPatch, request: Request):
    with connect() as conn:
        staff = staff_by_token(conn, bearer_token(request))
        if not staff:
            return err(401, "authentication_required")
        form = get_form(conn, slug)
        if not form:
            return err(404, "form_not_found")
        # 公開中のフォームでも、確認なしに設定を変えられる
        conn.execute(
            "UPDATE lab_forms SET respondent_can_view_responses = %s WHERE slug = %s",
            (body.respondent_can_view_responses, slug),
        )
    return {"slug": slug, "respondent_can_view_responses": body.respondent_can_view_responses}
