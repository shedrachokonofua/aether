-- +goose NO TRANSACTION
-- +goose Up
-- !275. Install before either HTTP projection can write an unmasked value.
-- Idempotent on retry after a ClickHouse/Goose interruption.
-- Keep empty values and the 18 exact, case-sensitive HTTP methods.
-- Return '<nonstandard>' for any other value.
CREATE FUNCTION IF NOT EXISTS mask_http_method AS (value) ->
    if(
        value = '' OR value IN (
            'GET', 'HEAD', 'POST', 'PUT', 'DELETE', 'CONNECT',
            'OPTIONS', 'TRACE', 'PATCH', 'PRI', 'PROPFIND', 'PROPPATCH',
            'MKCOL', 'COPY', 'MOVE', 'LOCK', 'UNLOCK', 'REPORT'
        ),
        value,
        '<nonstandard>'
    );

-- Keep empty values and the 5 exact HTTP protocol strings.
-- Return '<nonstandard>' for any other value.
CREATE FUNCTION IF NOT EXISTS mask_http_protocol AS (value) ->
    if(
        value = '' OR value IN (
            'HTTP/0.9', 'HTTP/1.0', 'HTTP/1.1', 'HTTP/2', 'HTTP/2.0'
        ),
        value,
        '<nonstandard>'
    );

-- Replace only secrets with '<redacted>' in URLs, host names, and user agents.
-- Normalizes invalid UTF-8 bytes with toValidUTF8() first because ClickHouse's
-- RE2 engine runs in UTF-8 mode and stops negated classes at invalid bytes
-- (which would otherwise let secrets past invalid bytes leak). Valid UTF-8
-- strings are unchanged.
-- All rules use RE2 (linear-time, no backtracking) and are idempotent:
--   (d) Non-empty query parameter values whose name (case-insensitive)
--       contains token, secret, passw, apikey, api_key, api-key, signature,
--       or credential, or equals key, sig, auth, pwd, pass, code, session,
--       or username.
--   (c) User info before '@' in an address with a scheme.
--   (b) JSON Web Tokens (header starting with eyJ, three base64url parts;
--       supports unsigned alg:none tokens when the payload also starts with eyJ).
--   (a) GitLab tokens anywhere with the 13 exact lowercase prefixes
--       (glrtr- ordered before glrt-) plus case-insensitive GR1348941,
--       followed by one or more [A-Za-z0-9_.-] characters.
CREATE FUNCTION IF NOT EXISTS mask_web_text AS (value) ->
    replaceRegexpAll(
        replaceRegexpAll(
            replaceRegexpAll(
                replaceRegexpAll(
                    toValidUTF8(value),
                    '([?&](?i:[^&#=]*(?:token|secret|passw|apikey|api_key|api-key|signature|credential)[^&#=]*|key|sig|auth|pwd|pass|code|session|username)=)[^&#]+',
                    '\\1<redacted>'
                ),
                '([A-Za-z][A-Za-z0-9+.-]*://)[^/?#\\s]+@',
                '\\1<redacted>@'
            ),
            'eyJ[A-Za-z0-9_-]+\\.(?:eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]*|[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+)',
            '<redacted>'
        ),
        '(?:(?:glpat|gloas|gldt|glrtr|glrt|glcbt|glptt|glft|glimt|glagent|glwt|glsoat|glffct)-|(?i:GR1348941))[A-Za-z0-9_.-]+',
        '<redacted>'
    );

-- Row-level rule for HTTP target fields (URL and hostname).
-- Inputs MUST be the raw method and raw protocol, not masked aliases.
-- Empty values stay empty. A request line is reliable only when raw method is
-- a non-empty known method and raw protocol is empty or a known protocol.
-- Guard against literal '<nonstandard>' inputs matching the masked output.
CREATE FUNCTION IF NOT EXISTS mask_http_target AS (method, protocol, value) ->
    if(
        value = '',
        '',
        if(
            method != ''
            AND method != '<nonstandard>'
            AND protocol != '<nonstandard>'
            AND mask_http_method(method) = method
            AND mask_http_protocol(protocol) = protocol,
            mask_web_text(value),
            '<nonstandard>'
        )
    );

-- Do not switch either projection if a pre-existing function of the same
-- name would leak an unmasked value or discard ordinary traffic.
SELECT throwIf(
    mask_http_target('GET', 'HTTP/1.1', '/path?token=test') != '/path?token=<redacted>'
    OR mask_http_target('POST', 'HTTP/2', 'example.test') != 'example.test'
    OR mask_http_target('', '', '/unknown') != '<nonstandard>'
    OR mask_web_text('https://name:fixture@example.test') != 'https://<redacted>@example.test',
    'unexpected masking functions'
);
