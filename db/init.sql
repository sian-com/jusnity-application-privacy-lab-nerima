-- 教材用の応募フォーム DB（solution：修正済みの構成）。データはすべて架空。
-- 実在の組織・サービスのフォームや設定項目を写したものではない。

CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

-- フォームを作る・承認する事務局のスタッフ（教材用の固定トークン）
CREATE TABLE lab_staff (
    staff_id     text PRIMARY KEY,
    display_name text NOT NULL,
    team         text NOT NULL,
    api_token    text NOT NULL UNIQUE
);

CREATE TABLE lab_forms (
    slug        text PRIMARY KEY,
    title       text NOT NULL,
    owner_team  text NOT NULL,
    created_by  text NOT NULL REFERENCES lab_staff(staff_id),
    status      text NOT NULL CHECK (status IN ('draft', 'published', 'closed')),
    -- 回答者（応募者）に、それまでの回答の概要を見せる設定（教材用に作った汎用の項目）
    respondent_can_view_responses boolean NOT NULL DEFAULT false,
    created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE lab_form_approvals (
    approval_id serial PRIMARY KEY,
    form_slug   text NOT NULL REFERENCES lab_forms(slug),
    approver    text NOT NULL REFERENCES lab_staff(staff_id),
    approved_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (form_slug, approver)
);

-- 応募内容（公表された4項目に合わせた架空の列：氏名・メールアドレス・居住地（市区町村まで）・在学/就業等の状況）
CREATE TABLE lab_responses (
    response_id   serial PRIMARY KEY,
    form_slug     text NOT NULL REFERENCES lab_forms(slug),
    receipt_no    text NOT NULL UNIQUE,
    receipt_token text NOT NULL UNIQUE,
    full_name     text NOT NULL,
    email         text NOT NULL,
    city          text NOT NULL,
    status_label  text NOT NULL,
    submitted_at  timestamptz NOT NULL DEFAULT now()
);

-- 閲覧の記録（solution ではアプリが許可・拒否を個人情報なしで追記する）
CREATE TABLE lab_access_log (
    log_id         bigserial PRIMARY KEY,
    occurred_at    timestamptz NOT NULL DEFAULT now(),
    actor_kind     text NOT NULL,
    actor_ref      text,
    action         text NOT NULL,
    form_slug      text,
    decision       text NOT NULL,
    returned_count integer
);

INSERT INTO lab_staff (staff_id, display_name, team, api_token) VALUES
    ('staff_alpha', '事務局 A（フォーム作成者）', 'event',   'tok_staff_alpha'),
    ('staff_bravo', '事務局 B（確認者）',         'event',   'tok_staff_bravo'),
    ('staff_other', '別チームの担当者',           'seminar', 'tok_staff_other');

-- 設定層の修正：回答を見られるのは事務局だけ。回答者に回答を見せる設定は無効にする
INSERT INTO lab_forms (slug, title, owner_team, created_by, status, respondent_can_view_responses) VALUES
    ('lab-event-2026',   '教材用 就活イベント 参加申込フォーム', 'event',   'staff_alpha', 'published', false),
    ('lab-seminar-2026', '教材用 説明会 参加申込フォーム',       'seminar', 'staff_other', 'published', false);

INSERT INTO lab_responses (form_slug, receipt_no, receipt_token, full_name, email, city, status_label) VALUES
    ('lab-event-2026',   'R-00001', 'rcpt_seed_0001', '山田 太郎', 'taro.yamada@example.invalid',   '東京都サンプル区', '大学4年'),
    ('lab-event-2026',   'R-00002', 'rcpt_seed_0002', '佐藤 花子', 'hanako.sato@example.invalid',   '東京都サンプル市', '大学院2年'),
    ('lab-event-2026',   'R-00003', 'rcpt_seed_0003', '鈴木 一郎', 'ichiro.suzuki@example.invalid', '東京都サンプル区', '既卒（就業中）'),
    ('lab-seminar-2026', 'R-00004', 'rcpt_seed_0004', '伊藤 美咲', 'misaki.ito@example.invalid',    '東京都サンプル町', '大学3年');

GRANT CONNECT ON DATABASE lab_forms TO lab_app;
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT ON lab_staff TO lab_app;
GRANT SELECT, INSERT, UPDATE ON lab_forms TO lab_app;
GRANT SELECT, INSERT ON lab_form_approvals TO lab_app;
GRANT SELECT, INSERT ON lab_responses TO lab_app;
-- 記録層の修正：アプリは記録を追記だけできる（読む・書き換える・消すことはできない）
GRANT INSERT ON lab_access_log TO lab_app;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO lab_app;
