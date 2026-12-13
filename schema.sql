-- ==============================================================================
-- GunplaSet Cloudflare D1 Database Schema (v2.0 - Privacy & Opt-In Compliant)
-- Security Model: Zero-Tolerance, Parameterized Queries, Full Data Isolation
-- ==============================================================================

-- 1. 유저 계정, 수신 동의 감사 기록 및 익명 인구통계 테이블
--    민감 식별 정보(주민번호, 전화번호, 비밀번호 등) 원천 배제
CREATE TABLE IF NOT EXISTS users (
    user_id TEXT PRIMARY KEY,                 -- Google OAuth 고유 Sub ID
    email TEXT,                               -- 사용자 이메일 (계정 인증·동기화 및 별도 동의 시 안내용)
    country TEXT DEFAULT 'KR',                -- 국가 (KR, JP, US 등 글로벌 국가코드)
    region TEXT DEFAULT '',                   -- 세부 거주지역 (광역지자체/주)
    age_group TEXT DEFAULT '30s',             -- 연령대 ('10s'(14~19세), '20s', '30s', '40s', '50s+')
    gender TEXT DEFAULT 'U',                  -- 성별 ('M', 'F', 'U': 미선택)
    privacy_agreed_at TIMESTAMP,              -- 필수 개인정보·국외이전·만14세이상 동의 일시 (UTC)
    privacy_policy_version TEXT DEFAULT '',   -- 동의한 개인정보처리방침 버전 (예: 'v2.0')
    email_opt_in INTEGER NOT NULL DEFAULT 0,  -- 업데이트 소식 이메일 수신 동의 (0: 미동의 기본값, 1: 동의)
    email_opt_in_at TIMESTAMP,                -- 서버 기준 UTC 수신 동의 일시
    email_opt_out_at TIMESTAMP,               -- 서버 기준 UTC 수신 철회 일시
    email_consent_reconfirmed_at TIMESTAMP,   -- 2년 주기 수신 동의 재확인 일시
    supporter_note TEXT NOT NULL DEFAULT '',  -- 선택적 후원자 응원/소식지 메모 (최대 200자)
    supporter_note_updated_at TIMESTAMP,      -- 후원자 메모 최종 수정 일시
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- 2. 유저별 소장품 데이터 테이블 (1 User = 1 Compressed JSON Blob)
--    타인 접근 차단: user_id 외래키 및 JWT 토큰 본인 검증 강제
CREATE TABLE IF NOT EXISTS user_collections (
    user_id TEXT PRIMARY KEY,                 -- users.user_id 참조
    collection_data TEXT NOT NULL,            -- 소장 키트 ID, 보유상태(새것/조립중/완료), 메모, 위시리스트 JSON
    total_owned_count INTEGER DEFAULT 0,      -- 총 보유 수량 (통계 쿼리 최적화)
    wishlist_count INTEGER DEFAULT 0,         -- 총 위시리스트 수량
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    FOREIGN KEY(user_id) REFERENCES users(user_id) ON DELETE CASCADE
);

-- 3. 전 세계 건프라 빅데이터 실시간 집계 캐시 테이블 (초고속 랭킹 서빙)
CREATE TABLE IF NOT EXISTS global_kit_stats (
    kit_id TEXT PRIMARY KEY,                  -- master_kits.json 키트 ID
    owned_user_count INTEGER DEFAULT 0,       -- 해당 키트를 소장한 전 세계 총 유저 수
    wishlist_user_count INTEGER DEFAULT 0,    -- 위시리스트에 담은 전 세계 총 유저 수
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- 4. 24/7 Cloudflare Workers Cron 기반 Tier-1 레이더 오버레이 캐시 테이블 (Zero-PII 공개 읽기 전용)
CREATE TABLE IF NOT EXISTS radar_overlay_cache (
    cache_key TEXT PRIMARY KEY,               -- 예: 'tier1_overlay_v1'
    payload_json TEXT NOT NULL,               -- storeNotices[] + statusOverrides{} + generatedAt JSON
    source_health TEXT DEFAULT '',            -- 소스별 HTTP 상태/수집 건수/회로차단기 진단 JSON
    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- 성능 및 보안 색인(Index)
CREATE INDEX IF NOT EXISTS idx_users_country ON users(country);
CREATE INDEX IF NOT EXISTS idx_users_age ON users(age_group);
CREATE INDEX IF NOT EXISTS idx_users_optin ON users(email_opt_in);
CREATE INDEX IF NOT EXISTS idx_collections_owned ON user_collections(total_owned_count);
CREATE INDEX IF NOT EXISTS idx_stats_owned ON global_kit_stats(owned_user_count DESC);
CREATE INDEX IF NOT EXISTS idx_stats_wishlist ON global_kit_stats(wishlist_user_count DESC);
