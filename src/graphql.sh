#!/usr/bin/env bash
# shellcheck shell=bash
#
# src/graphql.sh — thin Linear GraphQL client (curl + jq).
#
# =============================================================================
# KEYS-AT-THE-EDGES BOUNDARY (constitution Principle VI)
# =============================================================================
# This script is the ONLY component in the bridge that touches the operator's
# Linear API key. Every other src/*.sh file MUST route GraphQL traffic through
# the public functions exported here so the key never escapes this module.
#
#   - Interactive AI-invoked paths use the Linear MCP via OAuth and never
#     load LINEAR_API_KEY at all.
#   - Direct-GraphQL paths (git hooks, the seed step, the GitHub Action) call
#     graphql::query / graphql::mutate, which read LINEAR_API_KEY from .env
#     (or the existing environment) exactly once per invocation and pass it as
#     the Authorization header.
#
# Per Linear's GraphQL docs (and confirmed in
# validation/github-action-mechanics.md §2) personal API keys are sent BARE on
# the Authorization header — there is NO `Bearer` prefix.
#
# =============================================================================
# CONTRACT
# =============================================================================
# Public surface:
#
#   graphql::query  <query_string>    <variables_json>
#   graphql::mutate <mutation_string> <variables_json>
#
# Both return the full Linear response JSON (the `{ "data": {...} }` envelope)
# on stdout. Errors are surfaced as structured messages on stderr (per
# constitution Principle VIII — observable failure) and the script exits with
# a non-zero status:
#
#   exit 2 — auth / config failure (missing LINEAR_API_KEY, HTTP 401/403)
#   exit 3 — transport failure (HTTP 5xx after one retry, or curl failure)
#   exit 4 — GraphQL-level failure (HTTP 200 with errors[] populated)
#
# Rate-limit handling:
#   Linear publishes per-endpoint rate-limit headers
#   (X-RateLimit-Requests-Remaining / X-RateLimit-Requests-Limit, and the
#   complexity equivalents). When Remaining drops below 10% of Limit we emit a
#   structured warning to stderr; the bridge's reconciler aggregates these into
#   the per-run summary. We deliberately do NOT pause here — the caller owns
#   throttling policy (see contracts/linear-graphql-mutations.md §7.2).
# =============================================================================

set -euo pipefail

# Idempotent include-guard (014) — safe to source twice (e.g. when the
# hook self-heal sources install.sh, which re-sources this lib).
[[ -n "${_GRAPHQL_SH_LOADED:-}" ]] && return 0
readonly _GRAPHQL_SH_LOADED=1

# ---------------------------------------------------------------------------
# Module constants
# ---------------------------------------------------------------------------

# Linear's GraphQL endpoint. Hardcoded — there is exactly one URL and pinning
# it here keeps the test harness from accidentally hitting production.
readonly GRAPHQL_ENDPOINT="${GRAPHQL_ENDPOINT_OVERRIDE:-https://api.linear.app/graphql}"

# Single retry with a fixed 1-second backoff matches the contract
# (linear-graphql-mutations.md §4.1 — "retry once with 2s backoff" for spec
# Issues, §2.1 — "retry once with 2s backoff" for seed). 1s is sufficient for
# transient 5xx and keeps the local-hook wall-clock under FR-targeted 2s.
readonly RETRY_BACKOFF_SECONDS="${GRAPHQL_RETRY_BACKOFF:-1}"

# Threshold at which the rate-limit warning fires, expressed as the
# Remaining/Limit ratio × 100. Linear's docs flag 10% as the canonical
# self-throttle line (contracts/linear-graphql-mutations.md §7.2).
readonly RATE_LIMIT_WARN_PERCENT="${GRAPHQL_RATE_LIMIT_WARN_PERCENT:-10}"

# Curl path is configurable so unit tests can shim a mock binary onto PATH.
readonly CURL_BIN="${GRAPHQL_CURL_BIN:-curl}"

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# graphql::_log_error <message...>
#
# Emit a structured single-line error to stderr. The "spec-kit-linear: graphql"
# prefix lets log aggregators filter cleanly and matches the marker convention
# used by save_comment bodies (contracts/linear-graphql-mutations.md §4.5).
graphql::_log_error() {
    printf 'spec-kit-linear: graphql ERROR %s\n' "$*" >&2
}

# graphql::_log_warn <message...>
graphql::_log_warn() {
    printf 'spec-kit-linear: graphql WARN  %s\n' "$*" >&2
}

# graphql::_load_api_key
#
# Resolve LINEAR_API_KEY via the spec-004 cascade. Precedence:
#   1. Existing environment variable (set by CI / the GitHub Action).
#   2. The operator-local file
#      (.specify/extensions/linear/linear-operator.local.yml) — lets a
#      linked worktree authenticate without a per-worktree .env copy
#      (FR-006, issue #20). Read as a shallow `LINEAR_API_KEY: "..."`
#      scalar; the file is gitignored so the key never leaks.
#   3. .env file in the current working directory (the local dev path).
#
# The .env load is scoped — we parse out only the LINEAR_API_KEY scalar, so
# unrelated variables from .env never reach the calling environment and a
# malformed line elsewhere in the file cannot execute or abort us. The export
# has to land in *this* process, so the read is deliberately not subshelled.
#
# Exits 2 if no key can be resolved (constitution Principle VIII — never fail
# silently; surface the exact remediation).
graphql::_load_api_key() {
    if [[ -n "${LINEAR_API_KEY:-}" ]]; then
        return 0
    fi

    # Tier 2 — operator-local file. We parse only the LINEAR_API_KEY
    # scalar (top-level or under any block) with a tolerant grep+sed so we
    # don't pull the full config loader into the graphql layer. The value
    # may be quoted (single/double) or bare.
    local operator_local=".specify/extensions/linear/linear-operator.local.yml"
    if [[ -f "$operator_local" ]]; then
        local key_line
        key_line="$(grep -E '^[[:space:]]*LINEAR_API_KEY[[:space:]]*:' "$operator_local" 2>/dev/null | head -n1 || true)"
        if [[ -n "$key_line" ]]; then
            local key_val
            key_val="$(printf '%s' "$key_line" | sed -E 's/^[[:space:]]*LINEAR_API_KEY[[:space:]]*:[[:space:]]*//')"
            # Strip surrounding quotes if present.
            key_val="${key_val%$'\r'}"
            if [[ "$key_val" == \"*\" ]]; then
                key_val="${key_val#\"}"; key_val="${key_val%\"}"
            elif [[ "$key_val" == \'*\' ]]; then
                key_val="${key_val#\'}"; key_val="${key_val%\'}"
            fi
            if [[ -n "$key_val" ]]; then
                LINEAR_API_KEY="$key_val"
                export LINEAR_API_KEY
                return 0
            fi
        fi
    fi

    if [[ -f .env ]]; then
        # Read line-by-line rather than `set -a; source .env`. .env is
        # consumer-supplied: an unquoted value with a space (e.g.
        # `FOO=-i some_module`) is parsed by the shell as an assignment
        # prefix plus a command, and the resulting 127 aborts this script
        # under `set -e` before the key is ever resolved. Parsing only the
        # LINEAR_API_KEY scalar also keeps unrelated variables from leaking
        # into the calling environment, which `set -a` did not.
        local line val
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?LINEAR_API_KEY= ]] || continue
            val="${line#*=}"
            val="${val%$'\r'}"
            # Strip surrounding quotes if present.
            if [[ "$val" == \"*\" ]]; then
                val="${val#\"}"; val="${val%\"}"
            elif [[ "$val" == \'*\' ]]; then
                val="${val#\'}"; val="${val%\'}"
            fi
            if [[ -n "$val" ]]; then
                LINEAR_API_KEY="$val"
                export LINEAR_API_KEY
            fi
        done < .env
    fi

    if [[ -z "${LINEAR_API_KEY:-}" ]]; then
        graphql::_log_error \
            "LINEAR_API_KEY is not set. Add it to .env, the operator-local file (${operator_local}), or export it before running."
        exit 2
    fi
}

# graphql::_check_rate_limit <header_file>
#
# Inspect the response header file written by curl's -D flag and emit a warn
# when Remaining drops below RATE_LIMIT_WARN_PERCENT% of Limit. Linear exposes
# two relevant pairs:
#
#   X-RateLimit-Requests-Remaining / X-RateLimit-Requests-Limit
#   X-RateLimit-Complexity-Remaining / X-RateLimit-Complexity-Limit
#
# We check both, since either can throttle the bridge first. Silent on the
# happy path.
graphql::_check_rate_limit() {
    local header_file="$1"
    local pair
    for pair in "Requests" "Complexity"; do
        local remaining_header limit_header remaining limit
        remaining_header="X-RateLimit-${pair}-Remaining"
        limit_header="X-RateLimit-${pair}-Limit"

        # Headers are case-insensitive on the wire; Linear ships them in
        # canonical Title-Case form but we grep case-insensitively to be safe.
        # `awk` strips the "Header: " prefix and any trailing CR.
        remaining="$(
            grep -i "^${remaining_header}:" "$header_file" 2>/dev/null \
                | awk -F': ' '{ sub(/\r$/, "", $2); print $2 }' \
                | tail -n1
        )"
        limit="$(
            grep -i "^${limit_header}:" "$header_file" 2>/dev/null \
                | awk -F': ' '{ sub(/\r$/, "", $2); print $2 }' \
                | tail -n1
        )"

        # Skip if headers absent (older responses, mock servers, etc.).
        if [[ -z "$remaining" || -z "$limit" ]]; then
            continue
        fi
        # Skip if either value isn't a positive integer — defensive parse.
        if ! [[ "$remaining" =~ ^[0-9]+$ ]] || ! [[ "$limit" =~ ^[0-9]+$ ]]; then
            continue
        fi
        if (( limit == 0 )); then
            continue
        fi

        # Integer math only — avoid bc/awk dependencies for a hot path.
        # remaining * 100 / limit < threshold  ⇔  remaining < limit * threshold / 100
        local threshold_units
        threshold_units=$(( limit * RATE_LIMIT_WARN_PERCENT / 100 ))
        if (( remaining < threshold_units )); then
            graphql::_log_warn \
                "Linear ${pair} rate limit at ${remaining}/${limit} (<${RATE_LIMIT_WARN_PERCENT}%). Self-throttle imminent."
        fi
    done
}

# graphql::_post <body_json> <header_out_file>
#
# Single HTTP POST. Writes the response headers to <header_out_file>, prints
# the response body followed by a single line containing the HTTP status code
# to stdout. Returns curl's exit code; the caller distinguishes transport
# failure from HTTP failure by inspecting the trailing status line.
#
# Why -sS + manual status capture instead of --fail-with-body: --fail-with-body
# requires curl 7.76+ which is not on every operator's machine (older macOS
# system curls in particular). Capturing %{http_code} after the body is
# universally portable.
graphql::_post() {
    local body_json="$1"
    local header_out="$2"

    # -s   silent (no progress bar)
    # -S   but still show errors on stderr
    # -X POST
    # -D   dump response headers (rate-limit inspection)
    # -w   append HTTP status code on its own line after the body
    # --max-time   hard ceiling so a hung Linear can't hang the operator's
    #              git hook beyond the FR-targeted 2s. 30s is a generous
    #              ceiling that still respects local-hook latency budgets.
    "$CURL_BIN" \
        -sS \
        -X POST \
        -D "$header_out" \
        --max-time 30 \
        -H "Authorization: ${LINEAR_API_KEY}" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json" \
        --data "$body_json" \
        -w '\n%{http_code}\n' \
        "$GRAPHQL_ENDPOINT"
}

# graphql::_request <operation_json>
#
# Core transport. Takes a JSON object containing { query, variables } and
# returns the response body on stdout. Handles:
#   * Auth (loads LINEAR_API_KEY)
#   * Single retry on 5xx with RETRY_BACKOFF_SECONDS backoff
#   * Exit-code mapping per the module contract above
#   * Rate-limit warning surface
#   * GraphQL `errors[]` detection on 200 responses
#
# The query/mutation distinction is purely semantic to the caller — Linear's
# wire protocol is identical for both, so they share this function.
graphql::_request() {
    local operation_json="$1"

    graphql::_load_api_key

    local header_file response_raw body status_code attempt max_attempts
    header_file="$(mktemp -t spec-kit-linear-graphql.XXXXXX)"
    # Always clean up the header tempfile, even on error/exit.
    # shellcheck disable=SC2064
    # Expand $header_file now (at trap-install time) — we want THIS file,
    # not whatever $header_file happens to be when the trap fires.
    trap "rm -f '${header_file}'" RETURN

    max_attempts=2
    attempt=1
    while (( attempt <= max_attempts )); do
        # Capture combined body + status-code line. The curl invocation will
        # always succeed at the shell level (no `set -e` abort) because we
        # capture its exit status separately.
        local curl_rc=0
        response_raw="$(graphql::_post "$operation_json" "$header_file")" || curl_rc=$?

        if (( curl_rc != 0 )); then
            # Curl transport failure (network, DNS, timeout). Retry once then
            # give up — same backoff cadence as 5xx.
            if (( attempt < max_attempts )); then
                graphql::_log_warn \
                    "curl transport failure (rc=${curl_rc}); retrying in ${RETRY_BACKOFF_SECONDS}s"
                sleep "$RETRY_BACKOFF_SECONDS"
                attempt=$(( attempt + 1 ))
                continue
            fi
            graphql::_log_error \
                "curl transport failure (rc=${curl_rc}) after ${max_attempts} attempts; giving up"
            exit 3
        fi

        # Split the trailing "\nHTTP_CODE\n" off the body. The body itself may
        # contain newlines so we work from the tail backwards.
        # The format from `-w '\n%{http_code}\n'` produces:
        #   <body>\n<code>\n
        status_code="$(printf '%s' "$response_raw" | tail -n1)"
        body="$(printf '%s' "$response_raw" | sed '$d')"

        # Defensive: if status_code isn't a 3-digit number, treat as transport
        # failure so the caller doesn't get a misleading error class.
        if ! [[ "$status_code" =~ ^[0-9]{3}$ ]]; then
            if (( attempt < max_attempts )); then
                graphql::_log_warn \
                    "Unparseable HTTP status from Linear (got '${status_code}'); retrying"
                sleep "$RETRY_BACKOFF_SECONDS"
                attempt=$(( attempt + 1 ))
                continue
            fi
            graphql::_log_error \
                "Unparseable HTTP status from Linear after ${max_attempts} attempts; giving up"
            exit 3
        fi

        graphql::_check_rate_limit "$header_file"

        case "$status_code" in
            2*)
                # 2xx — body should be valid JSON; check for GraphQL errors[].
                # `jq -e` returns non-zero when the filter yields false/null,
                # which lets us cheaply test for errors[] presence.
                if printf '%s' "$body" | jq -e '.errors and (.errors | length > 0)' >/dev/null 2>&1; then
                    local errors_pretty
                    errors_pretty="$(printf '%s' "$body" | jq -c '.errors')"
                    graphql::_log_error "Linear returned GraphQL errors: ${errors_pretty}"
                    exit 4
                fi
                printf '%s' "$body"
                return 0
                ;;
            401|403)
                # Authentication / authorization. Don't retry — the key is
                # either wrong, revoked, or lacks scope; retry won't help.
                local err_summary
                err_summary="$(printf '%s' "$body" | jq -r '.errors[0].message? // .message? // "<no error message in body>"' 2>/dev/null || printf '%s' "$body")"
                graphql::_log_error \
                    "Linear auth failed (HTTP ${status_code}): ${err_summary}. Check LINEAR_API_KEY scope or rotate the key."
                exit 2
                ;;
            4*)
                # Other 4xx — bad request, validation, rate-limited (400+code).
                # Don't retry; the input is the problem.
                local err_summary
                err_summary="$(printf '%s' "$body" | jq -r '.errors[0].message? // .message? // "<no error message in body>"' 2>/dev/null || printf '%s' "$body")"
                graphql::_log_error \
                    "Linear rejected the request (HTTP ${status_code}): ${err_summary}"
                exit 2
                ;;
            5*)
                # Server-side failure. Retry once.
                if (( attempt < max_attempts )); then
                    graphql::_log_warn \
                        "Linear returned HTTP ${status_code}; retrying in ${RETRY_BACKOFF_SECONDS}s"
                    sleep "$RETRY_BACKOFF_SECONDS"
                    attempt=$(( attempt + 1 ))
                    continue
                fi
                graphql::_log_error \
                    "Linear returned HTTP ${status_code} after ${max_attempts} attempts; giving up"
                exit 3
                ;;
            *)
                # Unexpected status (1xx/3xx) — treat as transport.
                graphql::_log_error \
                    "Unexpected HTTP status from Linear: ${status_code}"
                exit 3
                ;;
        esac
    done

    # Unreachable — every branch in the loop either returns, exits, or
    # continues. This line exists so a future edit doesn't accidentally fall
    # off the end of the function with an undefined status.
    graphql::_log_error "graphql::_request fell through the retry loop (bug)"
    exit 3
}

# graphql::_validate_variables <variables_json>
#
# Verify that the supplied variables argument is well-formed JSON (or empty,
# which downstream callers treat as `{}`). Lives outside _build_operation
# because the validation MUST happen in the calling process — when callers
# invoke `$(graphql::_build_operation ...)` the body runs in a command-
# substitution subshell, and `exit 2` from inside that subshell only kills
# the subshell, leaving the outer caller free to proceed with an empty
# operation envelope into the HTTP layer. By validating in the parent shell
# first we guarantee that malformed input halts BEFORE any transport call,
# satisfying tests/unit/graphql.bats "argument validation: malformed
# variables JSON exits 2 before any HTTP call".
graphql::_validate_variables() {
    local variables="${1:-}"

    # Empty variables are normalised to `{}` by _build_operation, so they
    # need no validation here — short-circuit success.
    if [[ -z "$variables" ]]; then
        return 0
    fi

    if ! printf '%s' "$variables" | jq -e . >/dev/null 2>&1; then
        graphql::_log_error \
            "variables argument is not valid JSON: ${variables}"
        exit 2
    fi
}

# graphql::_build_operation <operation_string> <variables_json>
#
# Compose the wire-format JSON envelope. Uses jq's `--arg` for the operation
# (forces string encoding so triple-quoted GraphQL with embedded $variables
# survives untouched) and `--argjson` for variables (already valid JSON).
#
# Empty/omitted variables default to {} so callers can pass "" when their
# operation takes none. Validation of <variables_json> is the caller's
# responsibility (graphql::_validate_variables) so that a malformed value
# can `exit 2` from the parent shell rather than from this function's
# command-substitution subshell.
graphql::_build_operation() {
    local operation="$1"
    local variables="${2:-}"

    if [[ -z "$variables" ]]; then
        variables='{}'
    fi

    jq -n \
        --arg query "$operation" \
        --argjson variables "$variables" \
        '{ query: $query, variables: $variables }'
}

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

# graphql::query <query_string> <variables_json>
#
# Issue a GraphQL query. Returns the response JSON on stdout.
#
# Example:
#   graphql::query \
#     'query($team: String!) { workflowStates(filter: { team: { id: { eq: $team } } }) { nodes { id name } } }' \
#     '{"team":"abc-123"}'
graphql::query() {
    if (( $# < 1 )); then
        graphql::_log_error "graphql::query requires a query string"
        exit 2
    fi
    local query="$1"
    local variables="${2:-}"
    # Validate BEFORE the command-substitution call below so a bad payload
    # exits this shell, not just the $(...) subshell. Test contract:
    # tests/unit/graphql.bats:325.
    graphql::_validate_variables "$variables"
    local operation_json
    operation_json="$(graphql::_build_operation "$query" "$variables")"
    graphql::_request "$operation_json"
}

# graphql::mutate <mutation_string> <variables_json>
#
# Issue a GraphQL mutation. Semantically identical to graphql::query on the
# wire, but exposed as a distinct function so call sites read clearly and so
# future per-flavour middleware (e.g. mutation-only audit logging) has a hook.
#
# Example:
#   graphql::mutate \
#     'mutation($input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success } }' \
#     '{"id":"abc-123","input":{"stateId":"def-456"}}'
graphql::mutate() {
    if (( $# < 1 )); then
        graphql::_log_error "graphql::mutate requires a mutation string"
        exit 2
    fi
    local mutation="$1"
    local variables="${2:-}"
    # Validate BEFORE the command-substitution call below so a bad payload
    # exits this shell, not just the $(...) subshell. Test contract:
    # tests/unit/graphql.bats:325.
    graphql::_validate_variables "$variables"
    local operation_json
    operation_json="$(graphql::_build_operation "$mutation" "$variables")"
    graphql::_request "$operation_json"
}

# ---------------------------------------------------------------------------
# Non-fatal classified mutate (spec 005 — team-scoped / non-admin seeding)
# ---------------------------------------------------------------------------
# graphql::mutate and graphql::query EXIT on auth/4xx/GraphQL failure —
# the correct fail-closed contract for the reconcile path. The seed step's
# adopt-fallback (spec 005, FR-004/FR-006) needs to CATCH a permission or
# limit failure and re-route to the adopt-existing path rather than die.
# graphql::mutate_capture is a purely-additive, non-fatal sibling that
# classifies the outcome and hands the classification back to the caller.
#
# The API key stays inside THIS module (Principle VI — keys-at-the-edges);
# mutate_capture builds the same envelope and runs the same transport as
# the fatal path, it just translates errors into data instead of exits.

# graphql::_classify_error <http_status> <body>
#
# Map an HTTP status + response body to one of:
#   permission — 401/403, or a GraphQL error whose code/type/message
#                indicates a permission / authorization / admin gap.
#   limit      — 429, or a GraphQL error indicating a rate / usage limit.
#   graphql    — any other GraphQL errors[] on a 2xx response.
#   transport  — 5xx / unparseable / unexpected status.
# The classification is deliberately conservative: ambiguous failures
# fall through to `graphql` / `transport` (the existing fail-closed
# classes), never to `permission`/`limit`, so the seed adopt-fallback is
# only triggered by an unmistakable permission/limit signal (spec
# Assumption: ambiguous failures keep the fail-closed behaviour).
graphql::_classify_error() {
    local status="$1"
    local body="${2:-}"

    # Lower-cased haystack of the first error message + any code/type
    # fields, for keyword matching. jq is already a hard dependency.
    local needle
    needle="$(
        printf '%s' "$body" \
            | jq -r '
                [ (.errors // [])[]?
                  | (.message // ""),
                    (.extensions.code // ""),
                    (.extensions.type // ""),
                    (.extensions.userPresentableMessage // "")
                ] | join(" ")
              ' 2>/dev/null \
            | tr '[:upper:]' '[:lower:]' \
            || true
    )"

    case "$status" in
        401|403)
            printf 'permission'
            return 0
            ;;
        429)
            printf 'limit'
            return 0
            ;;
    esac

    # Keyword classification of the GraphQL error text (covers the case
    # where Linear returns HTTP 200 or 400 with a permission/limit error
    # in the errors[] body rather than the matching HTTP status).
    case "$needle" in
        *forbidden*|*"not authorized"*|*unauthorized*|*"access denied"*|*permission*|*"admin"*)
            printf 'permission'
            return 0
            ;;
        *"rate limit"*|*ratelimited*|*"limit exceeded"*|*"too many"*|*"usage limit"*)
            printf 'limit'
            return 0
            ;;
    esac

    case "$status" in
        2*) printf 'graphql' ;;   # 2xx with errors[] but no perm/limit signal
        5*) printf 'transport' ;;
        *)  printf 'transport' ;;
    esac
}

# graphql::mutate_capture <mutation_string> <variables_json>
#
# Issue a mutation WITHOUT exiting on failure. ALWAYS returns 0. Prints a
# single-line JSON envelope on stdout that the caller inspects with jq:
#
#   { "ok": true,  "class": "ok",         "response": { …full envelope… } }
#   { "ok": false, "class": "permission", "message": "…" }
#   { "ok": false, "class": "limit",      "message": "…" }
#   { "ok": false, "class": "graphql",    "message": "…" }
#   { "ok": false, "class": "transport",  "message": "…" }
#
# Implementation: we reuse the exact same auth + transport as the fatal
# path by calling graphql::mutate inside a command substitution. Because
# graphql::mutate's `exit N` only kills the $(...) subshell, the outer
# call captures the non-zero status here and re-classifies it from the
# HTTP probe rather than letting it propagate. To classify accurately we
# run a lightweight raw POST and inspect the status + body ourselves.
graphql::mutate_capture() {
    if (( $# < 1 )); then
        graphql::_log_error "graphql::mutate_capture requires a mutation string"
        printf '%s' '{"ok":false,"class":"transport","message":"missing mutation string"}'
        return 0
    fi
    local mutation="$1"
    local variables="${2:-}"

    # Malformed variables JSON — surface as transport-class (a caller bug,
    # not a permission gap), non-fatal.
    if [[ -n "$variables" ]] && ! printf '%s' "$variables" | jq -e . >/dev/null 2>&1; then
        printf '%s' '{"ok":false,"class":"transport","message":"variables argument is not valid JSON"}'
        return 0
    fi
    if [[ -z "$variables" ]]; then
        variables='{}'
    fi

    local operation_json
    operation_json="$(graphql::_build_operation "$mutation" "$variables")"

    graphql::_load_api_key

    local header_file
    header_file="$(mktemp -t spec-kit-linear-graphql.XXXXXX)"
    # shellcheck disable=SC2064
    trap "rm -f '${header_file}'" RETURN

    local response_raw curl_rc=0
    response_raw="$(graphql::_post "$operation_json" "$header_file")" || curl_rc=$?

    if (( curl_rc != 0 )); then
        jq -nc --arg msg "curl transport failure (rc=${curl_rc})" \
            '{ok:false, class:"transport", message:$msg}'
        return 0
    fi

    local status_code body
    status_code="$(printf '%s' "$response_raw" | tail -n1)"
    body="$(printf '%s' "$response_raw" | sed '$d')"

    graphql::_check_rate_limit "$header_file"

    if ! [[ "$status_code" =~ ^[0-9]{3}$ ]]; then
        jq -nc --arg msg "unparseable HTTP status from Linear ('${status_code}')" \
            '{ok:false, class:"transport", message:$msg}'
        return 0
    fi

    # 2xx with no errors[] — success.
    if [[ "$status_code" =~ ^2 ]] \
        && ! printf '%s' "$body" | jq -e '.errors and (.errors | length > 0)' >/dev/null 2>&1; then
        jq -nc --argjson resp "$body" '{ok:true, class:"ok", response:$resp}'
        return 0
    fi

    # Any failure path — classify it.
    local class
    class="$(graphql::_classify_error "$status_code" "$body")"
    local msg
    msg="$(printf '%s' "$body" | jq -r '.errors[0].message? // .message? // "<no error message>"' 2>/dev/null || printf 'HTTP %s' "$status_code")"
    jq -nc --arg class "$class" --arg msg "$msg" --arg status "$status_code" \
        '{ok:false, class:$class, message:("HTTP " + $status + ": " + $msg)}'
    return 0
}
