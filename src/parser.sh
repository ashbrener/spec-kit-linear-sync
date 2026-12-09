#!/usr/bin/env bash
# shellcheck shell=bash
#
# parser.sh — markdown parser for spec-kit artifacts.
#
# Public functions (all prefixed `parser::`):
#   parser::feature_number <spec_dir>
#   parser::short_name <spec_dir>
#   parser::spec_frontmatter_value <spec_md_path> <key>
#   parser::lifecycle_phase <spec_dir> [pr_state]
#   parser::task_phases <tasks_md_path>
#   parser::tasks_in_phase <tasks_md_path> <phase_index>
#   parser::phase_estimate <tasks_md_path> <phase_index>
#   parser::spec_estimate <tasks_md_path>
#   parser::malformed_task_lines <tasks_md_path>
#   parser::clarify_sessions <spec_md_path>
#   parser::clarify_session_bullets <spec_md_path> <date>
#   parser::spec_owner_line <spec_md_path>            (010 — author attribution)
#   parser::spec_git_first_author <spec_dir>          (010)
#   parser::resolve_author <spec_dir> [<spec_md>]     (010)
#   parser::spec_h1_name <spec_md_path>               (012 — readable titles)
#
# Implements the filesystem-side parser invariants documented in
# specs/001-spec-kit-linear-bridge/data-model.md §2.3-2.4 and the
# phase-inference ladder in spec FR-012 / FR-013 / FR-014.
#
# Vocabulary follows constitution Principle VIII: canonical spec-kit
# terms only (`## Phase N: <Name>` for task groupings, lifecycle phase
# identifiers from data-model.md `workflow_state_uuids` keys).
#
# This file is a library: it does NOT enable `set -euo pipefail` on
# the calling shell. Each top-level entry-point script in `src/` is
# responsible for setting its own shell options before sourcing this
# module (Principle VIII Rule 1: observable failure surfaces stay at
# the entry point, not in every library).

# Idempotent include-guard (014) — safe to source twice (e.g. when the hook
# self-heal sources install.sh, which lazily re-sources this lib). This module
# is only ever sourced, never executed, so a bare `return` is safe.
[[ -n "${_PARSER_SH_LOADED:-}" ]] && return 0
readonly _PARSER_SH_LOADED=1

# ---------------------------------------------------------------------------
# PARSER_PHASE_HEADER_AWK — shared awk prologue defining split_phase_header().
#
# Single source of truth for the broadened task-phase header grammar
# (#34 / FR-001..FR-006). Prepended to every awk program that needs to
# recognise `## Phase N <sep> <Name>` so phase enumeration, per-phase
# task collection, and the near-miss diagnostic all agree on exactly
# which headers parse (FR-003 — no path left on the colon-only grammar).
#
# split_phase_header(line, out) populates the `out` array:
#   out["ok"]   = 1 if `line` is a parseable phase header, else 0
#   out["idx"]  = the phase ORDINAL when ok==1: a digit run verbatim, or a
#                 single letter mapped to its alphabet position (A→1 … Z→26, 013)
#   out["name"] = the trimmed phase name when ok==1 (may be "")
#
# Grammar: `^## Phase <N>` where <N> is a digit run, optionally followed
# by a separator (`:`, em-dash `—`, or hyphen `-`) and/or whitespace and
# a name. A header whose digit run is immediately followed by a non-
# separator, non-whitespace character (e.g. `## Phase 1Setup`) or whose
# number is a word (`## Phase one`) does NOT parse (out["ok"]=0) and is
# left for the near-miss diagnostic (FR-004).
#
# The em-dash (U+2014, a 3-byte UTF-8 sequence) is matched as a LITERAL
# string, never inside a bracket character class — a bracket class
# matches only ONE byte under the C/POSIX locale, which would leak the
# remaining em-dash bytes into the name (locale-fragility bug). Stripping
# it as a literal keeps the result identical across locales.
# ---------------------------------------------------------------------------
readonly PARSER_PHASE_HEADER_AWK='
    function split_phase_header(line, out,    rest, emdash, tok, pos) {
        out["ok"] = 0
        out["idx"] = ""
        out["name"] = ""
        # Must start with the literal "## Phase " prefix then a digit run
        # OR a single letter (013: letter-indexed phases like "## Phase A —").
        if (line !~ /^## Phase ([0-9]+|[A-Za-z])/) return
        rest = line
        sub(/^## Phase /, "", rest)
        # Index token → ordinal. A digit run keeps its value verbatim
        # (byte-for-byte back-compat). A SINGLE letter maps to its
        # case-insensitive alphabet position (A/a=1 … Z/z=26); a letter RUN
        # ("one", "AB") is rejected by the post-index gate below, so English
        # words and multi-letter tokens still near-miss (FR-009).
        if (match(rest, /^[0-9]+/)) {
            out["idx"] = substr(rest, 1, RLENGTH)
            rest = substr(rest, RLENGTH + 1)
        } else {
            tok = substr(rest, 1, 1)
            pos = index("ABCDEFGHIJKLMNOPQRSTUVWXYZ", toupper(tok))
            out["idx"] = pos
            rest = substr(rest, 2)
        }
        # After the index must come: end-of-line, whitespace, ":", "-",
        # or the em-dash. Anything else (e.g. "Setup" glued to the digit)
        # is NOT a phase header.
        emdash = sprintf("%c%c%c", 226, 128, 148)   # U+2014 em-dash, UTF-8
        if (rest != "" \
            && rest !~ /^[[:space:]]/ \
            && rest !~ /^:/ \
            && rest !~ /^-/ \
            && substr(rest, 1, 3) != emdash) {
            return
        }
        # Drop one leading separator (em-dash literal first, then ":" or
        # "-") plus surrounding whitespace; bare-whitespace headers have
        # no separator char and fall through to the trim alone (FR-006).
        sub(/^[[:space:]]+/, "", rest)
        if (substr(rest, 1, 3) == emdash) {
            rest = substr(rest, 4)
        } else {
            sub(/^[:-]/, "", rest)
        }
        sub(/^[[:space:]]+/, "", rest)
        sub(/[[:space:]]+$/, "", rest)
        out["name"] = rest
        out["ok"] = 1
    }
'

# ---------------------------------------------------------------------------
# parser::feature_number <spec_dir>
#
# Extracts the leading 3-digit feature number from the spec directory's
# basename (e.g. `specs/001-foo/` → `001`). Trailing slash tolerated.
# Empty output (and non-zero exit) when the basename does not start
# with `NNN-`.
# ---------------------------------------------------------------------------
parser::feature_number() {
    local spec_dir="$1"
    local base
    base="$(basename "${spec_dir%/}")"
    if [[ "$base" =~ ^([0-9]{3})- ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# parser::short_name <spec_dir>
#
# Extracts the kebab-case slug after `NNN-` from the spec directory's
# basename (e.g. `001-spec-kit-linear-bridge` →
# `spec-kit-linear-bridge`). Empty output (and non-zero exit) when the
# basename does not follow the `NNN-<slug>` shape.
# ---------------------------------------------------------------------------
parser::short_name() {
    local spec_dir="$1"
    local base
    base="$(basename "${spec_dir%/}")"
    if [[ "$base" =~ ^[0-9]{3}-(.+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# parser::_has_clarifications_section <spec_md_path>
#
# Returns 0 iff `spec.md` contains a literal `## Clarifications`
# heading followed (anywhere later in the file) by at least one
# `### Session YYYY-MM-DD` subheading.
# ---------------------------------------------------------------------------
parser::_has_clarifications_section() {
    local spec_md="$1"
    [[ -f "$spec_md" ]] || return 1
    awk '
        /^## Clarifications[[:space:]]*$/ { in_section = 1; next }
        /^## / && in_section { exit }
        in_section && /^### Session [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/ {
            found = 1
            exit
        }
        END { exit (found ? 0 : 1) }
    ' "$spec_md"
}

# ---------------------------------------------------------------------------
# parser::_has_checked_tasks <tasks_md_path>
#
# Returns 0 iff at least one `- [x]` checked task line exists in
# `tasks.md`. Case-insensitive on the `x` per common markdown variants.
# ---------------------------------------------------------------------------
parser::_has_checked_tasks() {
    local tasks_md="$1"
    [[ -f "$tasks_md" ]] || return 1
    grep -Eiq '^- \[x\] ' "$tasks_md"
}

# ---------------------------------------------------------------------------
# parser::lifecycle_phase <spec_dir> [pr_state]
#
# Infers the spec's current lifecycle phase from filesystem artifacts
# per spec FR-012 + FR-013 + data-model.md §6.1. Walks the inference
# ladder bottom-up, returning the highest-precedence phase whose
# trigger artifacts are present. Output is one of the canonical
# `workflow_state_uuids` keys:
#
#   specifying | clarifying | planning | tasking | red_team |
#   implementing | analyzing | ready_to_merge | merged
#
# Optional second arg is a caller-supplied PR state hint
# (`open` | `ready` | `merged`) emitted by `git_helpers::pr_state`;
# the parser stays decoupled from `gh`/git and never shells out.
#
# `spec.md` absent / empty → exits non-zero (caller should skip and
# warn per spec edge case §1).
# ---------------------------------------------------------------------------
parser::lifecycle_phase() {
    local spec_dir="$1"
    local pr_state="${2:-}"

    local spec_md="${spec_dir%/}/spec.md"
    local plan_md="${spec_dir%/}/plan.md"
    local tasks_md="${spec_dir%/}/tasks.md"

    if [[ ! -s "$spec_md" ]]; then
        return 1
    fi

    # PR hints short-circuit to terminal states regardless of artifact
    # ladder (FR-013, FR-014: retroactive sync lands directly).
    case "$pr_state" in
        merged)
            printf 'merged\n'
            return 0
            ;;
        open|ready|ready_for_review)
            printf 'ready_to_merge\n'
            return 0
            ;;
    esac

    # No PR signal at all (repo without feature branches, or a spec whose
    # branch was never created): fall back to the spec's own declared status.
    # `spec_status: implemented` in frontmatter is an explicit statement that
    # the work is done, so the spec should not stay pinned at `implementing`
    # forever. We deliberately return `ready_to_merge`, never `merged` — there
    # is no merge evidence here, only a completion claim.
    #
    # Gated on an EMPTY pr_state so real git evidence always wins: a spec whose
    # branch exists but is not merged keeps walking the artifact ladder below.
    if [[ -z "$pr_state" ]]; then
        local declared_status
        declared_status="$(parser::spec_frontmatter_value "$spec_md" spec_status)"
        if [[ "$declared_status" == "implemented" ]]; then
            printf 'ready_to_merge\n'
            return 0
        fi
    fi

    local has_red_team=0 has_analyze=0
    if compgen -G "${spec_dir%/}/red-team*.md" >/dev/null; then
        has_red_team=1
    fi
    if compgen -G "${spec_dir%/}/analyze*.md" >/dev/null; then
        has_analyze=1
    fi

    if [[ "$has_analyze" -eq 1 ]]; then
        printf 'analyzing\n'
        return 0
    fi

    if [[ -f "$tasks_md" ]] && parser::_has_checked_tasks "$tasks_md"; then
        printf 'implementing\n'
        return 0
    fi

    if [[ "$has_red_team" -eq 1 ]]; then
        printf 'red_team\n'
        return 0
    fi

    if [[ -f "$tasks_md" ]]; then
        printf 'tasking\n'
        return 0
    fi

    if [[ -f "$plan_md" ]]; then
        printf 'planning\n'
        return 0
    fi

    if parser::_has_clarifications_section "$spec_md"; then
        printf 'clarifying\n'
        return 0
    fi

    printf 'specifying\n'
}

# ---------------------------------------------------------------------------
# parser::spec_frontmatter_value <spec_md_path> <key>
#
# Echo the value of a top-level <key> from spec.md's YAML frontmatter, or
# nothing.
#
# Only a frontmatter block that starts on line 1 with a bare `---` is
# considered, and only a column-0 `<key>:` inside it — an indented key belongs
# to a nested mapping and is ignored. Surrounding single or double quotes, a
# trailing `# comment`, and trailing whitespace are stripped. Files with no
# frontmatter, or whose frontmatter lacks the key, echo nothing and return 0,
# so callers can treat "absent" and "empty" the same way.
#
# No YAML parser is introduced; this is the same awk style as the neighbouring
# parser helpers.
# ---------------------------------------------------------------------------
parser::spec_frontmatter_value() {
    local spec_md="$1" key="$2"
    [[ -f "$spec_md" && -n "$key" ]] || return 0
    awk -v key="$key" '
        NR == 1 { if ($0 != "---") exit; in_fm = 1; next }
        in_fm && $0 == "---" { exit }
        in_fm && index($0, key ":") == 1 {
            line = substr($0, length(key) + 2)
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]*#.*$/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line ~ /^".*"$/ || line ~ /^\x27.*\x27$/) {
                line = substr(line, 2, length(line) - 2)
            }
            if (line != "") { print line }
            exit
        }
    ' "$spec_md"
}

# ---------------------------------------------------------------------------
# parser::task_phases <tasks_md_path>
#
# Emits one line per `## Phase N <sep> <Name>` heading found in
# tasks.md, formatted `<N>\t<Name>`. The separator <sep> between the
# phase number and the name may be a colon (`:`), an em-dash (`—`), a
# hyphen (`-`), or bare whitespace (#34 / FR-001); the SAME phase number
# and trimmed name are extracted in every case, so the canonical
# spec-kit em-dash form (`## Phase 1 — Setup`) produces the identical
# result to the colon form (`## Phase 1: Setup`). Both `## Phase 1` and
# `## Phase 10` (single- and multi-digit) are accepted; the name is
# trimmed of leading/trailing whitespace and of whitespace around the
# separator (FR-006). A header with no name (`## Phase 1` or
# `## Phase 1 —`) yields the number with an empty name (FR-001 edge
# case). No output if the file is absent or has no matching headings
# (caller infers "no task phases yet").
# ---------------------------------------------------------------------------
parser::task_phases() {
    local tasks_md="$1"
    [[ -f "$tasks_md" ]] || return 0
    LC_ALL=C awk "$PARSER_PHASE_HEADER_AWK"'
        {
            split_phase_header($0, parsed)
            if (parsed["ok"] == 1) {
                printf "%s\t%s\n", parsed["idx"], parsed["name"]
            }
        }
    ' "$tasks_md"
}

# ---------------------------------------------------------------------------
# parser::tasks_in_phase <tasks_md_path> <phase_index>
#
# Emits one line per task belonging to phase `<phase_index>`, formatted
# `<TaskID>\t<checked|unchecked>\t<description>\t<estimate>`. Tasks are
# checklist items (`- [ ]` / `- [x]`) appearing between the matching
# `## Phase N <sep> <Name>` heading (any separator — colon, em-dash,
# hyphen, or whitespace, FR-001/FR-003) and the next `## ` heading. The
# matching phase number is extracted identically to parser::task_phases,
# so a phase selected by index works regardless of separator style. Task
# ID is the
# first whitespace-separated token after the checkbox; description is
# the remainder of the line (any trailing whitespace trimmed).
#
# Estimate is extracted per FR-035 — the first `[<digits>]` token
# encountered in the leading run of bracketed markers (e.g. `[P]`,
# `[US1]`) immediately following the task code. If such a token
# exists, the digits inside it become the `<estimate>` column AND the
# token is removed from `<description>`. Non-digit bracketed markers
# (`[P]`, `[US1]`) are PRESERVED in the description so the operator's
# task list keeps its spec-kit-canonical annotations. If no
# `[<digits>]` token is found within the first 5 leading bracketed
# tokens, the `<estimate>` column is empty and the description is
# untouched.
#
# If a checklist line has no recognisable task ID token, the entire
# remainder becomes the description and the ID is empty.
# ---------------------------------------------------------------------------
parser::tasks_in_phase() {
    local tasks_md="$1"
    local phase_index="$2"
    [[ -f "$tasks_md" ]] || return 0
    LC_ALL=C awk -v want="$phase_index" "$PARSER_PHASE_HEADER_AWK"'
        /^## Phase / {
            split_phase_header($0, parsed)
            if (parsed["ok"] == 1) {
                in_phase = (parsed["idx"] == want) ? 1 : 0
                next
            }
            # A "## Phase ..." line that is NOT a parseable header
            # (e.g. "## Phase one") still closes any open phase, exactly
            # as the generic "## " heading rule below would.
            in_phase = 0
            next
        }
        /^## / { in_phase = 0; next }
        in_phase && /^- \[[ xX]\][[:space:]]/ {
            # Checkbox character is line[4] (1-indexed): "- [X] ".
            box = substr($0, 4, 1)
            state = (tolower(box) == "x") ? "checked" : "unchecked"
            rest = substr($0, 7)
            sub(/^[[:space:]]+/, "", rest)
            sub(/[[:space:]]+$/, "", rest)
            id = ""
            desc = rest
            sp = index(rest, " ")
            tab_idx = index(rest, "\t")
            if (tab_idx > 0 && (sp == 0 || tab_idx < sp)) sp = tab_idx
            if (sp > 0) {
                id = substr(rest, 1, sp - 1)
                desc = substr(rest, sp + 1)
                sub(/^[[:space:]]+/, "", desc)
                sub(/[[:space:]]+$/, "", desc)
            }
            estimate = ""
            preserved = ""
            remainder = desc
            scanned = 0
            while (scanned < 5 && match(remainder, /^\[[^]]+\][[:space:]]*/)) {
                token = substr(remainder, RSTART, RLENGTH)
                inner = token
                sub(/^\[/, "", inner)
                sub(/\][[:space:]]*$/, "", inner)
                if (inner ~ /^[0-9]+$/) {
                    estimate = inner
                    remainder = substr(remainder, RLENGTH + 1)
                    desc = preserved remainder
                    break
                } else {
                    preserved = preserved token
                    remainder = substr(remainder, RLENGTH + 1)
                    scanned = scanned + 1
                }
            }
            printf "%s\t%s\t%s\t%s\n", id, state, desc, estimate
        }
    ' "$tasks_md"
}

# ---------------------------------------------------------------------------
# parser::phase_estimate <tasks_md_path> <phase_index>
#
# Emits the sum of `[N]` Fibonacci estimate markers across every task
# in the given task phase. Per FR-035, emits an EMPTY string (not "0")
# when NO task in the phase carries a marker — so the caller can
# distinguish "operator declined to estimate" from "estimated as zero
# points". Tasks without markers contribute nothing to the sum.
# ---------------------------------------------------------------------------
parser::phase_estimate() {
    local tasks_md="$1"
    local phase_index="$2"
    [[ -f "$tasks_md" ]] || return 0
    local id state desc est total=0 saw_any=0
    while IFS=$'\t' read -r id state desc est; do
        : "${id:-}${state:-}${desc:-}"
        if [[ -n "$est" ]]; then
            total=$(( total + est ))
            saw_any=1
        fi
    done < <(parser::tasks_in_phase "$tasks_md" "$phase_index")
    if (( saw_any == 1 )); then
        printf '%s\n' "$total"
    fi
}

# ---------------------------------------------------------------------------
# parser::spec_estimate <tasks_md_path>
#
# Emits the sum of `[N]` markers across every task in the entire
# tasks.md (rollup for the spec Issue per FR-035). Empty string when
# no task carries a marker.
# ---------------------------------------------------------------------------
parser::spec_estimate() {
    local tasks_md="$1"
    [[ -f "$tasks_md" ]] || return 0
    local phase_index phase_name total=0 saw_any=0 sub_total
    while IFS=$'\t' read -r phase_index phase_name; do
        : "${phase_name:-}"
        sub_total="$(parser::phase_estimate "$tasks_md" "$phase_index")"
        if [[ -n "$sub_total" ]]; then
            total=$(( total + sub_total ))
            saw_any=1
        fi
    done < <(parser::task_phases "$tasks_md")
    if (( saw_any == 1 )); then
        printf '%s\n' "$total"
    fi
}

# ---------------------------------------------------------------------------
# parser::malformed_task_lines <tasks_md_path>
#
# Emits one line per checklist task line (`- [ ]` / `- [x]`) that
# appears OUTSIDE any `## Phase N <sep> <Name>` heading (any separator —
# colon, em-dash, hyphen, or whitespace, FR-001/FR-003). Lines are
# emitted with their 1-indexed source line number first, then a tab,
# then the verbatim line — useful for warning messages per FR-024 and
# SC-007. Empty output when every task line lives under some `## Phase`.
# A `## Phase` line that is not a parseable header (e.g. `## Phase one`)
# does NOT open a phase, so tasks under it are correctly flagged.
# ---------------------------------------------------------------------------
parser::malformed_task_lines() {
    local tasks_md="$1"
    [[ -f "$tasks_md" ]] || return 0
    LC_ALL=C awk "$PARSER_PHASE_HEADER_AWK"'
        /^## Phase / {
            split_phase_header($0, parsed)
            in_phase = (parsed["ok"] == 1) ? 1 : 0
            next
        }
        /^## / { in_phase = 0; next }
        !in_phase && /^- \[[ xX]\][[:space:]]/ {
            printf "%d\t%s\n", NR, $0
        }
    ' "$tasks_md"
}

# ---------------------------------------------------------------------------
# parser::phase_header_near_misses <tasks_md_path>
#
# Emits one line per heading that LOOKS like a task-phase header
# (`^## Phase ...`) but is REJECTED by the broadened parser used by
# parser::task_phases / parser::tasks_in_phase — i.e. a `## Phase` line
# from which no phase NUMBER can be extracted (FR-004). Lines are
# emitted with their 1-indexed source line number first, then a tab,
# then the verbatim line.
#
# After #34 broadened the grammar, the canonical separators (colon,
# em-dash, hyphen, bare whitespace) ALL parse, so they are NO LONGER
# near-misses (FR-005). The residue this still flags is genuinely
# unparseable lines: a worded number (`## Phase one: Setup`), no number
# at all (`## Phase: Setup`), or a digit glued to the name with no
# separator (`## Phase 1Setup`). The caller turns a non-empty result
# into a near-miss WARNING so the 0-sub-issue case is loud rather than
# silent (#45's safety net, narrowed per FR-005).
#
# NOTE: this is a DIAGNOSTIC only. It shares split_phase_header() with
# the real parser (PARSER_PHASE_HEADER_AWK) so the set of "accepted"
# headers and the set of "near-miss" headers can never disagree
# (FR-003/FR-005).
# ---------------------------------------------------------------------------
parser::phase_header_near_misses() {
    local tasks_md="$1"
    [[ -f "$tasks_md" ]] || return 0
    LC_ALL=C awk "$PARSER_PHASE_HEADER_AWK"'
        # A line that LOOKS like a phase header — "## Phase" followed by
        # whitespace, a ":" (e.g. "## Phase: Setup"), or end-of-line —
        # but does NOT parse to a phase number+name under the broadened
        # grammar (FR-004). "## Phaseout" and similar non-headers are
        # excluded by requiring the separator/boundary after "Phase".
        /^## Phase([[:space:]:]|$)/ {
            split_phase_header($0, parsed)
            if (parsed["ok"] == 0) {
                printf "%d\t%s\n", NR, $0
            }
        }
    ' "$tasks_md"
}

# ---------------------------------------------------------------------------
# parser::clarify_sessions <spec_md_path>
#
# Emits one line per `### Session YYYY-MM-DD` subheading found under
# the `## Clarifications` section of spec.md, formatted
# `<date>\t<bullet-count>`. Bullets are counted as `- ` prefixed lines
# between this session's heading and the next `### ` or `## ` heading
# (whichever comes first). FR-008 + FR-015 source-of-truth.
# ---------------------------------------------------------------------------
parser::clarify_sessions() {
    local spec_md="$1"
    [[ -f "$spec_md" ]] || return 0
    awk '
        function flush() {
            if (current_date != "") {
                printf "%s\t%d\n", current_date, bullet_count
            }
            current_date = ""
            bullet_count = 0
        }
        /^## Clarifications[[:space:]]*$/ { in_section = 1; next }
        /^## / {
            if (in_section) { flush(); in_section = 0 }
            next
        }
        in_section && /^### Session [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/ {
            flush()
            # Extract the date token (chars 13..22 in "### Session YYYY-MM-DD").
            current_date = substr($0, 13, 10)
            bullet_count = 0
            next
        }
        in_section && current_date != "" && /^- / {
            bullet_count++
        }
        END { if (in_section) flush() }
    ' "$spec_md"
}

# ---------------------------------------------------------------------------
# parser::clarify_session_bullets <spec_md_path> <date>
#
# Emits the verbatim bullet lines (each starting with `- `) belonging
# to the `### Session <date>` subheading. Used by reconcile to build
# the body of the per-session comment posted on the spec Issue
# (FR-015). Empty output if the date heading is not found.
# ---------------------------------------------------------------------------
parser::clarify_session_bullets() {
    local spec_md="$1"
    local date="$2"
    [[ -f "$spec_md" ]] || return 0
    awk -v want="$date" '
        /^## Clarifications[[:space:]]*$/ { in_section = 1; next }
        /^## / { in_section = 0; in_session = 0; next }
        in_section && /^### Session [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/ {
            this_date = substr($0, 13, 10)
            in_session = (this_date == want) ? 1 : 0
            next
        }
        in_section && /^### / { in_session = 0; next }
        in_section && in_session && /^- / { print }
    ' "$spec_md"
}

# parser::plan_branch <spec_dir>
#
# Echo the feature branch declared in the spec's plan.md `**Branch**:` line
# (the first backtick-quoted value), or nothing when plan.md is absent, has no
# Branch line, or still carries the unfilled `[###-feature-name]` placeholder.
#
# spec-kit's plan.md records the ACTUAL branch, which can differ from the spec
# directory name (e.g. a spec authored under `014-*` whose work landed on branch
# `015-*`). The reconciler uses this for the PR-state lookup so a merged spec on
# a renamed branch is detected as merged instead of being stuck at `implementing`
# by artifact inference (issue #61). Pure — reads one file, mutates nothing.
parser::plan_branch() {
    local plan_md="${1%/}/plan.md"
    [[ -f "$plan_md" ]] || return 0

    local line
    line="$(grep -m1 -E '^\*\*Branch\*\*:' "$plan_md" 2>/dev/null || true)"
    [[ -n "$line" ]] || return 0

    # Require a backtick pair, then take the first quoted token after the label.
    case "$line" in
        *'`'*'`'*) : ;;
        *) return 0 ;;
    esac
    local br="${line#*\`}"
    br="${br%%\`*}"
    br="$(printf '%s' "$br" | tr -d '[:space:]')"

    # Ignore empties and the unfilled template placeholder `[###-feature-name]`.
    case "$br" in
        ''|'['*) return 0 ;;
    esac
    printf '%s' "$br"
}

# ---------------------------------------------------------------------------
# parser::spec_owner_line <spec_md_path>   (010 FR-001 / research D2)
#
# Echo the value of the first `**Owner:**` / `**Author:**` line in spec.md,
# trimmed. Tolerates both bold-markup placements (`**Owner:**` and
# `**Owner**:`) and an optional leading list marker. Empty when absent.
# Account-independent authorship override. Pure; reads one file. No
# gawk-isms (BSD awk safe — explicit [Oo]/[Aa] alternation, no IGNORECASE).
# ---------------------------------------------------------------------------
parser::spec_owner_line() {
    local spec_md="$1"
    [[ -f "$spec_md" ]] || return 0
    awk '
        {
            line = $0
            sub(/^[[:space:]]*[-*][[:space:]]+/, "", line)   # drop a list marker
            if (line ~ /^\*\*([Oo]wner|[Aa]uthor):?\*\*:?[[:space:]]*/) {
                val = line
                sub(/^\*\*([Oo]wner|[Aa]uthor):?\*\*:?[[:space:]]*/, "", val)
                sub(/[[:space:]]+$/, "", val)
                if (val != "") { print val; exit }
            }
        }
    ' "$spec_md"
}

# ---------------------------------------------------------------------------
# parser::spec_git_first_author <spec_dir>   (010 FR-001)
#
# Echo the email of the FIRST git author to add the spec directory, or
# empty when there is no history / the dir is untracked / not a git repo.
# Graceful: never aborts the caller (captured so SIGPIPE from head and a
# non-repo both degrade to empty). Filesystem-evident (Principle I/II) —
# attributes a spec to its originator, deterministic across clones.
# ---------------------------------------------------------------------------
parser::spec_git_first_author() {
    local spec_dir="${1%/}"
    [[ -n "$spec_dir" ]] || return 0
    local email
    email="$(git log --diff-filter=A --reverse --format='%ae' -- "$spec_dir" 2>/dev/null | head -1)" || email=""
    printf '%s' "$email"
}

# ---------------------------------------------------------------------------
# parser::resolve_author <spec_dir> [<spec_md>]   (010 FR-001 / D1 / U1)
#
# Resolve one author per spec in priority order (config-driven, default
# `owner_line git_first_add`): first source yielding a non-empty identity
# wins. Emits `<identity>\t<source>` with source ∈ {owner_line,
# git_first_add}; emits `\tunknown` (empty identity) when none resolves.
# A `Name <email>` owner value is normalized down to the bare <email>
# (analyze U1) so roster match + handle derivation receive a clean email.
# Reads the source order defensively (works without config.sh loaded).
# ---------------------------------------------------------------------------
parser::resolve_author() {
    local spec_dir="${1%/}"
    local spec_md="${2:-${spec_dir}/spec.md}"
    local order=""
    if declare -F config::attribution_source_order >/dev/null 2>&1; then
        order="$(config::attribution_source_order 2>/dev/null)" || order=""
    fi
    [[ -n "$order" ]] || order="owner_line git_first_add"

    local identity="" source="unknown" src
    for src in $order; do
        case "$src" in
            owner_line)
                identity="$(parser::spec_owner_line "$spec_md")"
                [[ -n "$identity" ]] && { source="owner_line"; break; }
                ;;
            git_first_add)
                identity="$(parser::spec_git_first_author "$spec_dir")"
                [[ -n "$identity" ]] && { source="git_first_add"; break; }
                ;;
        esac
    done

    # Normalize `Name <email>` → `email` (U1 / D2); a bare email or handle
    # passes through verbatim.
    if [[ "$identity" == *'<'*'@'*'>'* ]]; then
        identity="${identity##*<}"
        identity="${identity%%>*}"
    fi

    printf '%s\t%s' "$identity" "$source"
}

# ---------------------------------------------------------------------------
# parser::spec_h1_name <spec_md_path>   (012 — readable titles, FR-002 / D3)
#
# Echo the human feature name from the spec's first-line H1 of the form
# `# Feature Specification: <NAME>`, trimmed. Emits EMPTY when the file or
# heading is absent, the name is empty, or the name is exactly the unfilled
# `[FEATURE NAME]` placeholder (so callers fall back rather than titling an
# Issue `[FEATURE NAME]`). Pure md parse; BSD-awk-safe; graceful (no abort).
# ---------------------------------------------------------------------------
parser::spec_h1_name() {
    local spec_md="$1"
    [[ -f "$spec_md" ]] || return 0
    awk '
        /^#[[:space:]]+Feature Specification:/ {
            name = $0
            sub(/^#[[:space:]]+Feature Specification:[[:space:]]*/, "", name)
            sub(/[[:space:]]+$/, "", name)
            if (name != "" && name != "[FEATURE NAME]") { print name }
            exit
        }
    ' "$spec_md"
}

# ---------------------------------------------------------------------------
# parser::adr_records <spec_dir>   (spec 008 — ADR / decision-record mirroring)
#
# Read <spec_dir>/research.md and emit one tab-separated record per ADR:
#   <key>\t<title>\t<decision>\t<rationale>\t<alternatives>\t<source>
# with embedded tabs/newlines escaped as \t / \n (contracts/research-adr-
# grammar.md §5). Key = explicit `## D<N>/R<N>` heading id, else a title slug
# (lowercase, non-alnum→hyphen, trimmed, ≤48), with a positional `-<n>` suffix
# when two records collide on the same base key. Graceful-empty: absent or
# block-less research.md emits nothing, returns 0 (FR-007). `LC_ALL=C awk` for
# byte-stable em-dash handling across GNU/BSD (same dance as the phase parser).
# ---------------------------------------------------------------------------
# shellcheck disable=SC2016
readonly PARSER_ADR_AWK='
function trim(s) { sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function esc(s) { gsub(/\t/, "\\t", s); gsub(/\n/, "\\n", s); return s }
function slug(s,   t) {
    t = tolower(s); gsub(/[^a-z0-9]+/, "-", t);
    sub(/^-+/, "", t); sub(/-+$/, "", t); return substr(t, 1, 48)
}
function flushsub() {
    if (cur == "dec") dec = trim(curval)
    else if (cur == "rat") rat = trim(curval)
    else if (cur == "alt") alt = trim(curval)
    curval = ""; cur = ""
}
function flush() {
    flushsub()
    if (!in_block) return
    if (id != "" || has_sub) {
        rid[n] = id; rtitle[n] = title; rdec[n] = dec; rrat[n] = rat; ralt[n] = alt; n++
    }
    id = ""; title = ""; dec = ""; rat = ""; alt = ""; has_sub = 0; in_block = 0
}
function startsub(name, text) {
    if (!in_block) { in_block = 1; id = ""; title = "" }
    flushsub(); cur = name; curval = text; has_sub = 1
}
function slugsrc(i,   v, k, parts) {
    if (rtitle[i] != "") return rtitle[i]
    v = (rdec[i] != "") ? rdec[i] : ((rrat[i] != "") ? rrat[i] : ralt[i])
    split(v, parts, /[ \t\n]+/)
    for (k = 1; k <= length(parts); k++) if (parts[k] != "") return parts[k]
    return "adr"
}
BEGIN { n = 0; in_block = 0; id = ""; title = ""; dec = ""; rat = ""; alt = ""; has_sub = 0; cur = ""; curval = "" }
/^## / {
    flush(); in_block = 1
    line = $0; sub(/^##[ \t]+/, "", line)
    if (line ~ /^[DR][0-9]+[ \t]/) {
        id = line; sub(/[ \t].*$/, "", id)
        title = line; sub(/^[DR][0-9]+[ \t]+/, "", title)
        sub(/^(\xe2\x80\x94|--)[ \t]+/, "", title)
        title = trim(title)
    } else { id = ""; title = trim(line) }
    next
}
/^- \*\*Decision\*\*:/                 { t = $0; sub(/^- \*\*Decision\*\*:[ \t]*/, "", t); startsub("dec", t); next }
/^- \*\*Rationale\*\*:/                { t = $0; sub(/^- \*\*Rationale\*\*:[ \t]*/, "", t); startsub("rat", t); next }
/^- \*\*Alternatives considered\*\*:/  { t = $0; sub(/^- \*\*Alternatives considered\*\*:[ \t]*/, "", t); startsub("alt", t); next }
{
    if (cur != "") {
        if ($0 ~ /^[ \t]+[^ \t]/ || $0 ~ /^[ \t]*$/) { curval = curval "\n" trim($0) }
        else { flushsub() }
    }
}
END {
    flush()
    for (i = 0; i < n; i++) { basekey[i] = (rid[i] != "") ? rid[i] : slug(slugsrc(i)); cnt[basekey[i]]++ }
    for (i = 0; i < n; i++) {
        base = basekey[i]
        if (cnt[base] > 1) { seen[base]++; key = base "-" seen[base] } else { key = base }
        printf "%s\t%s\t%s\t%s\t%s\t%s\n", key, esc(rtitle[i]), esc(rdec[i]), esc(rrat[i]), esc(ralt[i]), "research.md"
    }
}'

parser::adr_records() {
    local research_md="${1%/}/research.md"
    [[ -f "$research_md" ]] || return 0
    LC_ALL=C awk "$PARSER_ADR_AWK" "$research_md"
}
