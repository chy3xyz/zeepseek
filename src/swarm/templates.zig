//! Curated built-in multi-agent workflow templates.
//!
//! Standalone (pure `std`) JSON plan builder compatible with `src/swarm/engine.zig`.
//! Template placeholders like `{{scope}}` / `{{topic}}` are substituted once at build
//! time; `{{results}}` is intentionally preserved for the engine's prior-step substitution.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    TemplateNotFound,
    MissingVariable,
};

pub const TemplateMeta = struct {
    name: []const u8,
    description: []const u8,
};

pub const TemplateVar = struct {
    key: []const u8,
    value: []const u8,
};

const TaskDef = struct {
    id: []const u8,
    prompt: []const u8,
};

const StepDef = union(enum) {
    parallel: struct {
        title: []const u8,
        compact: bool = true,
        tasks: []const TaskDef,
    },
    agent: struct {
        id: []const u8,
        title: []const u8,
        prompt: []const u8,
    },
};

const TemplateDef = struct {
    meta: TemplateMeta,
    budget_tokens: u32,
    max_concurrency: u32,
    required_var: []const u8,
    steps: []const StepDef,
};

const READONLY_RULES =
    "STRICTLY READ-ONLY: use only read-only inspection tools (`file_read`, `grep`, `glob`, `git_diff`) to inspect real code in the workspace. " ++
    "Do NOT edit, create, move, or delete files, and do NOT run mutating shell commands (no builds that write artifacts, no formatters, no git commits/checkouts). " ++
    "Ground every claim in code you actually read; cite exact `file:line` locations. Never invent files, lines, or problems. ";

const code_review_tasks = [_]TaskDef{
    .{
        .id = "correctness",
        .prompt = "Role: Correctness & Logic Reviewer.\n" ++
            READONLY_RULES ++
            "Review target (scope): `{{scope}}`.\n" ++
            "Focus exclusively on your specialty: logic bugs, wrong branch conditions, off-by-one errors, nil/null handling, ownership/return-value misuse, broken invariants, and state transitions that diverge from intended behavior.\n" ++
            "Output format: a compact list of concrete findings. Each finding MUST contain: severity (`high` | `med` | `low`), `file:line`, a 1-3 sentence issue description explaining the failure scenario, and a concrete fix suggestion (what code to change and how). Order by severity.\n" ++
            "If you find no real problems in your specialty, output exactly `No significant issues found` (optionally with one line noting what you checked).\n" ++
            "Extra focus from caller (apply if non-empty, ignore if blank): {{extra_focus}}",
    },
    .{
        .id = "security",
        .prompt = "Role: Security Reviewer.\n" ++
            READONLY_RULES ++
            "Review target (scope): `{{scope}}`.\n" ++
            "Focus exclusively on your specialty: injection (command/SQL/path), unsafe input validation, path traversal, secret leakage, authn/authz bypass, unsafe memory/C interop boundaries, unbounded resource consumption from untrusted input, and insecure defaults.\n" ++
            "Output format: a compact list of concrete findings. Each finding MUST contain: severity (`high` | `med` | `low`), `file:line`, a 1-3 sentence issue description with a realistic exploit or abuse scenario, and a concrete fix suggestion. Order by severity.\n" ++
            "If you find no real problems in your specialty, output exactly `No significant issues found` (optionally with one line noting what you checked).\n" ++
            "Extra focus from caller (apply if non-empty, ignore if blank): {{extra_focus}}",
    },
    .{
        .id = "performance",
        .prompt = "Role: Performance & Efficiency Reviewer.\n" ++
            READONLY_RULES ++
            "Review target (scope): `{{scope}}`.\n" ++
            "Focus exclusively on your specialty: unnecessary allocations/copies in hot paths, algorithmic complexity regressions, quadratic scans, blocking I/O on hot loops, redundant syscalls/network round-trips, lock contention, and unbounded buffers/queues.\n" ++
            "Output format: a compact list of concrete findings. Each finding MUST contain: severity (`high` | `med` | `low`), `file:line`, a 1-3 sentence issue description explaining the cost and when it triggers, and a concrete fix suggestion. Order by severity. Avoid micro-optimizations without measurable impact.\n" ++
            "If you find no real problems in your specialty, output exactly `No significant issues found` (optionally with one line noting what you checked).\n" ++
            "Extra focus from caller (apply if non-empty, ignore if blank): {{extra_focus}}",
    },
    .{
        .id = "tests-edge-cases",
        .prompt = "Role: Tests & Edge-Cases Reviewer.\n" ++
            READONLY_RULES ++
            "Review target (scope): `{{scope}}`.\n" ++
            "Focus exclusively on your specialty: boundary values (0, 1, max, empty slices/strings), error/exception paths, resource cleanup on failure (`errdefer`/defer gaps), Unicode/encoding edge cases, concurrency cancellation/timeouts, and missing or weak test assertions for the changed behavior.\n" ++
            "Output format: a compact list of concrete findings. Each finding MUST contain: severity (`high` | `med` | `low`), `file:line` (of code or missing test location), a 1-3 sentence issue description naming the exact edge case and expected vs actual behavior, and a concrete fix or test suggestion. Order by severity.\n" ++
            "If you find no real problems in your specialty, output exactly `No significant issues found` (optionally with one line noting what you checked).\n" ++
            "Extra focus from caller (apply if non-empty, ignore if blank): {{extra_focus}}",
    },
};

const code_review_steps = [_]StepDef{
    .{ .parallel = .{ .title = "parallel-review", .tasks = &code_review_tasks } },
    .{ .agent = .{
        .id = "synthesis",
        .title = "review-synthesis",
        .prompt = "Role: Lead Code Review Synthesizer.\n" ++
            "You receive four specialist reviews of `{{scope}}` below via `{{results}}`.\n" ++
            "Aggregate the four reviews in the input block:\n" ++
            "{{results}}\n\n" ++
            "Instructions:\n" ++
            "1. Deduplicate overlapping findings that point to the same root cause or `file:line`; merge distinct details (severity, scenarios, fixes) into one entry.\n" ++
            "2. Drop speculative, unfounded, or contradictory claims that lack concrete code evidence; when unsure, downgrade or omit rather than amplify.\n" ++
            "3. Prioritize by severity (`high` first, then `med`, then `low`) and real user/system impact.\n" ++
            "4. Report at most {{max_items}} top issues unless critical/high-severity issues require listing more.\n\n" ++
            "Output a clear Markdown final review report with exactly these sections:\n" ++
            "## Summary Verdict\n(2-4 sentences overall assessment and whether it is safe to merge/ship)\n" ++
            "## Prioritized Findings\n(Numbered list: `[severity] file:line — short title`, concise issue explanation, and concrete suggested fix)\n" ++
            "## Recommended Next Actions\n(Ordered checklist of actions before merge and follow-ups)",
    } },
};

const research_tasks = [_]TaskDef{
    .{
        .id = "background-sota",
        .prompt = "Role: Background & State-of-the-Art Researcher.\n" ++
            "Topic: `{{topic}}`.\n" ++
            "Investigate background context, terminology, history/motivation, current state of the art, mainstream approaches, and key reference works or implementations. " ++
            "Use `web_search` and `web_scrape` tools if available, plus `file_read` and `grep` to inspect local docs/code when relevant. Do NOT edit files.\n" ++
            "Output structured bullet findings grouped by sub-theme. Attach concrete sources (URLs, paper titles, or local `file:line`) or specific verifiable facts to each bullet. Explicitly separate established facts from uncertain/emerging claims.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
    .{
        .id = "tradeoffs-criticisms",
        .prompt = "Role: Trade-offs & Criticisms Analyst.\n" ++
            "Topic: `{{topic}}`.\n" ++
            "Investigate limitations, trade-offs, failure modes, competing viewpoints, benchmark controversies, cost/complexity costs, and when NOT to use the popular approaches. " ++
            "Use `web_search` and `web_scrape` tools if available, plus `file_read` and `grep` for local material. Do NOT edit files.\n" ++
            "Output structured bullet findings: for each trade-off/criticism give the claim, conditions where it holds, counterarguments, and supporting sources (URLs or `file:line`). Distinguish verified facts from opinion or uncertain evidence.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
    .{
        .id = "practical-implementation",
        .prompt = "Role: Practical Implementation & Examples Researcher.\n" ++
            "Topic: `{{topic}}`.\n" ++
            "Investigate concrete implementations, real-world case studies, minimal working patterns/pseudocode, tooling/ecosystem maturity, integration steps, and common operational pitfalls. " ++
            "Use `web_search` and `web_scrape` tools if available, plus `file_read` and `grep` for local examples. Do NOT edit files.\n" ++
            "Output structured bullet findings with concrete examples, code/pseudocode snippets where helpful, prerequisites, and sources (URLs or local `file:line`) for each claim. Clearly label anything untested or inferred.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
};

const research_steps = [_]StepDef{
    .{ .parallel = .{ .title = "parallel-research", .tasks = &research_tasks } },
    .{ .agent = .{
        .id = "synthesis",
        .title = "research-synthesis",
        .prompt = "Role: Research Lead.\n" ++
            "Synthesize the three research angle reports on `{{topic}}` provided below.\n" ++
            "{{results}}\n\n" ++
            "Merge and cross-check the findings. Remove duplicate points, reconcile conflicting claims explicitly rather than silently picking one, and preserve source citations (URLs / `file:line`) alongside facts. Clearly distinguish well-supported facts from uncertain or contested claims.\n\n" ++
            "Write the final report in {{language}} (keep technical identifiers, code, and library names in their original form). Structure it with these Markdown headings:\n" ++
            "## Executive Summary\n(5-8 high-signal bullets answering the core question)\n" ++
            "## Background & State of the Art\n" ++
            "## Comparison of Approaches & Trade-offs\n(Include a compact Markdown comparison table when useful)\n" ++
            "## Practical Implementation & Examples\n" ++
            "## Disagreements, Gaps & Uncertainties\n(What is contested, unverified, or missing evidence)\n" ++
            "## Recommendations & Next Steps\n(Actionable recommendations for different contexts)\n" ++
            "## Sources\n(Deduplicated list of cited URLs and local references)",
    } },
};

const module_audit_tasks = [_]TaskDef{
    .{
        .id = "memory-safety",
        .prompt = "Role: Memory Safety & Resource Leak Auditor.\n" ++
            READONLY_RULES ++
            "Audit scope: `{{scope}}`.\n" ++
            "Focus on: allocator mismatch or leaks on error/early-return paths, missing `errdefer`/`defer`, use-after-free, dangling slices into freed/reallocated buffers, double free, integer overflow/underflow in size math, bounds violations, and leaked file descriptors/sockets/handles.\n" ++
            "Output concrete findings only: `[severity high|med|low] file:line — title`, trace of the leak/bug path, and specific remediation (which defer/errdefer or allocator call to add/change). If clean, say `No significant issues found`.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
    .{
        .id = "concurrency",
        .prompt = "Role: Concurrency & Race Condition Auditor.\n" ++
            READONLY_RULES ++
            "Audit scope: `{{scope}}`.\n" ++
            "Focus on: data races on shared mutable state, missing or inconsistent mutex/lock protection, lock-order inversion/deadlocks, atomic ordering misuse, thread/queue lifetime bugs, cancellation and timeout propagation, signal handling, and blocking calls inside locks.\n" ++
            "Output concrete findings only: `[severity high|med|low] file:line — title`, interleaving/scenario that triggers the bug, and specific synchronization or ownership fix. If clean, say `No significant issues found`.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
    .{
        .id = "error-handling",
        .prompt = "Role: Error Handling & Edge-Case Auditor.\n" ++
            READONLY_RULES ++
            "Audit scope: `{{scope}}`.\n" ++
            "Focus on: swallowed errors (`catch {}` / discarded error unions), overly broad error sets hiding root causes, partial writes/transactions left unrecovered, error path cleanup gaps, unchecked return values, empty/max/null inputs, integer parsing/formatting boundaries, and panics on untrusted input.\n" ++
            "Output concrete findings only: `[severity high|med|low] file:line — title`, failure input/scenario, and specific handling fix. If clean, say `No significant issues found`.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
    .{
        .id = "api-tests",
        .prompt = "Role: API Consistency & Test Coverage Auditor.\n" ++
            READONLY_RULES ++
            "Audit scope: `{{scope}}`.\n" ++
            "Focus on: public API contract inconsistencies (naming, ownership of returned slices, caller vs callee allocator conventions, doc comments vs implementation), breaking invariants across callers, missing comptime invariants, and untested public functions/error paths.\n" ++
            "Output concrete findings only: `[severity high|med|low] file:line — title`, why the contract or coverage gap matters, and specific API/test remediation. If clean, say `No significant issues found`.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
};

const module_audit_steps = [_]StepDef{
    .{ .parallel = .{ .title = "parallel-audit", .tasks = &module_audit_tasks } },
    .{ .agent = .{
        .id = "synthesis",
        .title = "audit-remediation",
        .prompt = "Role: Audit Lead & Remediation Planner.\n" ++
            "Consolidate the four module audit reports for `{{scope}}` below.\n" ++
            "{{results}}\n\n" ++
            "Deduplicate overlapping findings, drop claims without concrete code evidence, and order work so foundational/shared issues are fixed before dependent call sites. Do not invent fixes that change public behavior without noting the compatibility impact.\n\n" ++
            "Output a prioritized remediation checklist in Markdown:\n" ++
            "## Audit Summary\n(Counts by severity and 3-5 sentence risk overview)\n" ++
            "## Remediation Checklist by File/Module\n(Group items under `### path/to/file` headings, ordered by fix priority; each checkbox `- [ ] [severity] file:line — what is wrong` followed by a concrete fix instruction and verification test to add/run)\n" ++
            "## Recommended Fix Order & Verification\n(Numbered execution sequence with cross-module dependencies and commands/checks to run after each batch)",
    } },
};

const feature_design_tasks = [_]TaskDef{
    .{
        .id = "architecture",
        .prompt = "Role: Architecture & Interface Design Analyst.\n" ++
            "Design topic: `{{topic}}`.\n" ++
            READONLY_RULES ++
            "Read the relevant existing modules, build configuration, interfaces, and conventions in the repository before proposing anything. Respect existing layer boundaries and coding style.\n" ++
            "Propose a concrete design: component responsibilities, module/file boundaries (exact paths to add or modify), public types/functions signatures, data flow, state ownership, error handling strategy, and how existing callers integrate.\n" ++
            "Output structured design notes: existing code facts you verified (with `file:line`), proposed interfaces (in code blocks), data/control flow, and compatibility constraints.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
    .{
        .id = "risks-alternatives",
        .prompt = "Role: Alternatives & Failure-Mode Analyst.\n" ++
            "Design topic: `{{topic}}`.\n" ++
            READONLY_RULES ++
            "Inspect the repository to understand constraints before proposing alternatives. Do NOT edit any files.\n" ++
            "Evaluate at least 2-3 viable design alternatives (including the simplest/minimal-change option): pros, cons, complexity, maintenance cost, performance/memory implications, and migration difficulty. Enumerate concrete failure modes, edge cases, concurrency/operational risks, and testing blind spots for each.\n" ++
            "Output: comparison of alternatives with a clear recommendation and justification grounded in repo evidence (`file:line`), plus a ranked risk register with mitigations.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
};

const feature_design_steps = [_]StepDef{
    .{ .parallel = .{ .title = "parallel-design", .tasks = &feature_design_tasks } },
    .{ .agent = .{
        .id = "synthesis",
        .title = "design-synthesis",
        .prompt = "Role: Principal Engineer producing the implementation plan.\n" ++
            "Synthesize the architecture proposal and the risks/alternatives analysis for `{{topic}}` below into ONE coherent, minimal, idiomatic implementation plan.\n" ++
            "{{results}}\n\n" ++
            "Choose the best option (favoring simplicity and fit with existing repo conventions), resolve disagreements explicitly, and keep scope tight. Do NOT edit files — produce the plan only.\n\n" ++
            "Output Markdown with these sections:\n" ++
            "## Design Decision\n(Chosen approach, rejected alternatives and why, key trade-offs)\n" ++
            "## Files to Create or Modify\n(Exact paths, purpose of each change, new public interfaces/signatures)\n" ++
            "## Step-by-Step Changes\n(Ordered, actionable steps in dependency order so the project compiles at sensible checkpoints)\n" ++
            "## Testing Plan\n(Inline unit tests to add, edge/error cases to cover, exact build/test commands to run)\n" ++
            "## Risks & Mitigations\n(Ranked risks, failure modes, rollout/compatibility precautions)",
    } },
};

const quick_scan_tasks = [_]TaskDef{
    .{
        .id = "build-test-conventions",
        .prompt = "Role: Fast Build & Test Convention Checker.\n" ++
            READONLY_RULES ++
            "Target scope: `{{scope}}`.\n" ++
            "Do a LIGHT, fast pass: identify build/test/lint entry points and repo conventions (read `build.zig`, `build.zig.zon`, `AGENTS.md`, `README*`/`readme.md`, CI configs as relevant). Check whether referenced test commands, scripts, or build steps actually exist in repo config. Do NOT run builds or tests.\n" ++
            "Return at most 5 concise bullets: each with status (`ok` or `issue`), `file:line` evidence, and a one-line fix if broken. Say `No significant issues found` if all checks pass.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
    .{
        .id = "broken-leftovers",
        .prompt = "Role: Broken Leftovers & Debug Residue Checker.\n" ++
            READONLY_RULES ++
            "Target scope: `{{scope}}`.\n" ++
            "Use `grep`/`glob`/`file_read` for a quick targeted sweep of the scope for suspicious leftovers: `TODO`/`FIXME`/`XXX` markers describing unfinished critical logic, `unreachable` on reachable inputs, leftover debug prints in library paths, commented-out blocks, hardcoded temp paths, or merge conflict markers.\n" ++
            "Return at most 5 high-confidence bullets with severity, `file:line`, and one-line action. Avoid noisy nitpicks. Say `No significant issues found` if nothing material turns up.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
    .{
        .id = "docs-code-mismatch",
        .prompt = "Role: Docs vs Code Consistency Checker.\n" ++
            READONLY_RULES ++
            "Target scope: `{{scope}}`.\n" ++
            "Quickly compare documented commands, flags, paths, defaults, and public usage examples (README/docs/AGENTS.md/docstrings) against the actual implementation for the scope. Report concrete mismatches only (wrong command/flag name, stale path, wrong default value, removed feature still documented).\n" ++
            "Return at most 5 bullets: `[doc file:line] vs [code file:line]` with exact mismatch and which side to update. Say `No significant issues found` if aligned.\n" ++
            "Extra focus from caller (apply if non-empty): {{extra_focus}}",
    },
};

const quick_scan_steps = [_]StepDef{
    .{ .parallel = .{ .title = "parallel-scan", .tasks = &quick_scan_tasks } },
    .{ .agent = .{
        .id = "synthesis",
        .title = "scan-summary",
        .prompt = "Role: Quick-Scan Summarizer.\n" ++
            "Merge the three fast sanity-check reports for `{{scope}}` below into a single short action checklist.\n" ++
            "{{results}}\n\n" ++
            "Deduplicate overlapping items and drop weak/nitpick noise. Keep the whole output under 350 words. Do NOT edit files.\n\n" ++
            "Format:\n" ++
            "## Quick Scan Result\n(One-line overall status: `looks clean` | `minor issues` | `needs attention`)\n" ++
            "## Action Checklist\n(`- [ ] [severity] file:line — concise issue → one-line fix`, most important first)\n" ++
            "## Suggested Commands to Verify\n(Only real build/test commands verified to exist in the repo, or `None found`)",
    } },
};

const template_defs = [_]TemplateDef{
    .{
        .meta = .{
            .name = "code-review",
            .description = "Four read-only specialist reviewers (correctness, security, performance, tests/edge cases) followed by deduplicating synthesis. Vars: scope (required: files/module/diff scope to review), extra_focus (default \"\"), max_items (default \"10\").",
        },
        .budget_tokens = 240000,
        .max_concurrency = 4,
        .required_var = "scope",
        .steps = &code_review_steps,
    },
    .{
        .meta = .{
            .name = "research",
            .description = "Three-angle parallel research (background/state of the art, trade-offs/criticisms, practical implementation/examples) with cited structured synthesis. Vars: topic (required), language (default \"English\"), extra_focus (default \"\").",
        },
        .budget_tokens = 240000,
        .max_concurrency = 3,
        .required_var = "topic",
        .steps = &research_steps,
    },
    .{
        .meta = .{
            .name = "module-audit",
            .description = "Four read-only module auditors (memory safety/leaks, concurrency/races, error handling/edge cases, API consistency/tests) producing a prioritized remediation checklist. Vars: scope (required: module or directory paths), extra_focus (default \"\").",
        },
        .budget_tokens = 300000,
        .max_concurrency = 4,
        .required_var = "scope",
        .steps = &module_audit_steps,
    },
    .{
        .meta = .{
            .name = "feature-design",
            .description = "Two read-only design analysts (architecture & interfaces, risks & alternatives) merged into a concrete implementation plan. Vars: topic (required: feature/change description), extra_focus (default \"\").",
        },
        .budget_tokens = 160000,
        .max_concurrency = 2,
        .required_var = "topic",
        .steps = &feature_design_steps,
    },
    .{
        .meta = .{
            .name = "quick-scan",
            .description = "Lightweight read-only sanity scan (build/test conventions, debug/TODO leftovers, docs vs code mismatch) with a concise synthesis checklist. Vars: scope (required: files/module scope), extra_focus (default \"\").",
        },
        .budget_tokens = 80000,
        .max_concurrency = 3,
        .required_var = "scope",
        .steps = &quick_scan_steps,
    },
};

const meta_list: [template_defs.len]TemplateMeta = blk: {
    var metas: [template_defs.len]TemplateMeta = undefined;
    for (template_defs, 0..) |d, i| metas[i] = d.meta;
    break :blk metas;
};

pub fn list() []const TemplateMeta {
    return &meta_list;
}

pub fn find(name: []const u8) ?TemplateMeta {
    for (meta_list) |m| {
        if (std.ascii.eqlIgnoreCase(m.name, name)) return m;
    }
    return null;
}

const OutTask = struct {
    id: []const u8,
    prompt: []const u8,
};

const OutStep = struct {
    kind: []const u8,
    title: []const u8,
    id: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    compact: ?bool = null,
    tasks: ?[]const OutTask = null,
};

const OutPlan = struct {
    name: []const u8,
    budget_tokens: u32,
    max_concurrency: u32,
    steps: []const OutStep,
};

fn lookupVar(vars: []const TemplateVar, key: []const u8) ?[]const u8 {
    for (vars) |v| {
        if (std.mem.eql(u8, v.key, key)) return v.value;
    }
    return null;
}

fn defaultForKey(key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "extra_focus")) return "";
    if (std.mem.eql(u8, key, "max_items")) return "10";
    if (std.mem.eql(u8, key, "language")) return "English";
    return null;
}

/// Single-pass `{{key}}` substitution: inserted values are never rescanned, and the
/// engine-owned tokens `{{results}}` / `{{prev}}` are always left untouched.
fn substitutePrompt(alloc: Allocator, tmpl: []const u8, vars: []const TemplateVar) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < tmpl.len) {
        if (tmpl[i] == '{' and i + 1 < tmpl.len and tmpl[i + 1] == '{') {
            if (std.mem.indexOfPos(u8, tmpl, i + 2, "}}")) |close_idx| {
                const key = tmpl[i + 2 .. close_idx];
                if (!std.mem.eql(u8, key, "results") and !std.mem.eql(u8, key, "prev")) {
                    const val = lookupVar(vars, key) orelse defaultForKey(key);
                    if (val) |v| {
                        try out.appendSlice(alloc, v);
                        i = close_idx + 2;
                        continue;
                    }
                }
            }
        }
        try out.append(alloc, tmpl[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

pub fn buildPlanJson(alloc: Allocator, name: []const u8, vars: []const TemplateVar) ![]u8 {
    var def_opt: ?TemplateDef = null;
    for (template_defs) |d| {
        if (std.ascii.eqlIgnoreCase(d.meta.name, name)) {
            def_opt = d;
            break;
        }
    }
    const def = def_opt orelse return error.TemplateNotFound;

    if (lookupVar(vars, def.required_var)) |val| {
        if (val.len == 0) return error.MissingVariable;
    } else {
        return error.MissingVariable;
    }

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out_steps = try arena.alloc(OutStep, def.steps.len);
    for (def.steps, 0..) |step_def, idx| {
        switch (step_def) {
            .parallel => |p| {
                const out_tasks = try arena.alloc(OutTask, p.tasks.len);
                for (p.tasks, 0..) |t, t_idx| {
                    out_tasks[t_idx] = .{
                        .id = t.id,
                        .prompt = try substitutePrompt(arena, t.prompt, vars),
                    };
                }
                out_steps[idx] = .{
                    .kind = "parallel",
                    .title = p.title,
                    .compact = p.compact,
                    .tasks = out_tasks,
                };
            },
            .agent => |a| {
                out_steps[idx] = .{
                    .kind = "agent",
                    .id = a.id,
                    .title = a.title,
                    .prompt = try substitutePrompt(arena, a.prompt, vars),
                };
            },
        }
    }

    const plan: OutPlan = .{
        .name = def.meta.name,
        .budget_tokens = def.budget_tokens,
        .max_concurrency = def.max_concurrency,
        .steps = out_steps,
    };
    return std.json.Stringify.valueAlloc(alloc, plan, .{ .emit_null_optional_fields = false });
}

fn getNonEmptyString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

fn getPositiveInt(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return switch (v) {
        .integer => |n| n > 0,
        else => false,
    };
}

fn failShape(alloc: Allocator, comptime fmt: []const u8, args: anytype) !?[]u8 {
    return try std.fmt.allocPrint(alloc, fmt, args);
}

/// Validates that `json` matches the workflow plan shape accepted by `engine.zig`.
/// Returns `null` when valid, or an allocated human-readable error string to free with `alloc`.
pub fn validatePlanShape(alloc: Allocator, json: []const u8) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{}) catch |err| {
        return try failShape(alloc, "invalid JSON: {s}", .{@errorName(err)});
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return failShape(alloc, "plan root must be a JSON object", .{}),
    };

    if (getNonEmptyString(root, "name") == null) {
        return failShape(alloc, "plan.name must be a non-empty string", .{});
    }
    if (!getPositiveInt(root, "budget_tokens")) {
        return failShape(alloc, "plan.budget_tokens must be a positive integer", .{});
    }
    if (!getPositiveInt(root, "max_concurrency")) {
        return failShape(alloc, "plan.max_concurrency must be a positive integer", .{});
    }

    const steps_val = root.get("steps") orelse return failShape(alloc, "missing steps array", .{});
    const steps = switch (steps_val) {
        .array => |a| a.items,
        else => return failShape(alloc, "steps must be an array", .{}),
    };
    if (steps.len == 0) return failShape(alloc, "steps must not be empty", .{});

    for (steps, 0..) |step_val, s_idx| {
        const step = switch (step_val) {
            .object => |o| o,
            else => return failShape(alloc, "steps[{d}] must be an object", .{s_idx}),
        };
        const kind = getNonEmptyString(step, "kind") orelse {
            return failShape(alloc, "steps[{d}] missing string kind", .{s_idx});
        };
        if (getNonEmptyString(step, "title") == null) {
            return failShape(alloc, "steps[{d}] missing non-empty title", .{s_idx});
        }

        if (std.mem.eql(u8, kind, "parallel")) {
            if (step.get("compact")) |cv| {
                switch (cv) {
                    .bool => {},
                    else => return failShape(alloc, "steps[{d}].compact must be a boolean", .{s_idx}),
                }
            }
            const tasks_val = step.get("tasks") orelse {
                return failShape(alloc, "steps[{d}] missing tasks array", .{s_idx});
            };
            const tasks = switch (tasks_val) {
                .array => |a| a.items,
                else => return failShape(alloc, "steps[{d}].tasks must be an array", .{s_idx}),
            };
            if (tasks.len == 0) {
                return failShape(alloc, "steps[{d}].tasks must not be empty", .{s_idx});
            }
            if (tasks.len > 32) {
                return failShape(alloc, "steps[{d}].tasks exceeds 32 tasks ({d})", .{ s_idx, tasks.len });
            }
            for (tasks, 0..) |task_val, t_idx| {
                const task = switch (task_val) {
                    .object => |o| o,
                    else => return failShape(alloc, "steps[{d}].tasks[{d}] must be an object", .{ s_idx, t_idx }),
                };
                if (getNonEmptyString(task, "id") == null) {
                    return failShape(alloc, "steps[{d}].tasks[{d}] missing non-empty id", .{ s_idx, t_idx });
                }
                if (getNonEmptyString(task, "prompt") == null) {
                    return failShape(alloc, "steps[{d}].tasks[{d}] missing non-empty prompt", .{ s_idx, t_idx });
                }
            }
        } else if (std.mem.eql(u8, kind, "agent")) {
            if (getNonEmptyString(step, "id") == null) {
                return failShape(alloc, "steps[{d}] (agent) missing non-empty id", .{s_idx});
            }
            if (getNonEmptyString(step, "prompt") == null) {
                return failShape(alloc, "steps[{d}] (agent) missing non-empty prompt", .{s_idx});
            }
        } else {
            return failShape(alloc, "steps[{d}] has invalid kind '{s}' (expected parallel or agent)", .{ s_idx, kind });
        }
    }

    return null;
}

fn expectValidPlanJson(alloc: Allocator, json: []const u8) !std.json.Parsed(std.json.Value) {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    errdefer parsed.deinit();
    const err_msg = try validatePlanShape(alloc, json);
    if (err_msg) |msg| {
        defer alloc.free(msg);
        std.debug.print("unexpected validation error for plan: {s}\n", .{msg});
        return error.TestPlanShapeInvalid;
    }
    return parsed;
}

fn findStepPrompt(root: std.json.Value, kind: []const u8) ?[]const u8 {
    const steps = root.object.get("steps").?.array.items;
    for (steps) |s| {
        const k = s.object.get("kind").?.string;
        if (std.mem.eql(u8, k, kind)) {
            if (s.object.get("prompt")) |pv| return pv.string;
        }
    }
    return null;
}

test "list returns five templates and find resolves names" {
    const items = list();
    try std.testing.expectEqual(@as(usize, 5), items.len);
    const expected_names = [_][]const u8{ "code-review", "research", "module-audit", "feature-design", "quick-scan" };
    for (expected_names) |n| {
        const found = find(n) orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(n, found.name);
        try std.testing.expect(found.description.len > 10);
        const upper = try std.ascii.allocUpperString(std.testing.allocator, n);
        defer std.testing.allocator.free(upper);
        try std.testing.expect(find(upper) != null);
    }
    try std.testing.expect(find("nonexistent-workflow") == null);
    try std.testing.expect(find("") == null);
}

test "every template builds valid JSON matching budget concurrency and schema" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        budget: i64,
        conc: i64,
        parallel_count: usize,
        task_ids: []const []const u8,
        step1_title: []const u8,
        vars: []const TemplateVar,
        required_token: []const u8,
    }{
        .{
            .name = "code-review",
            .budget = 240000,
            .conc = 4,
            .parallel_count = 4,
            .task_ids = &.{ "correctness", "security", "performance", "tests-edge-cases" },
            .step1_title = "parallel-review",
            .vars = &.{.{ .key = "scope", .value = "src/net/\"http\".zig\nwith\\path 中文模块" }},
            .required_token = "src/net/\"http\".zig\nwith\\path 中文模块",
        },
        .{
            .name = "research",
            .budget = 240000,
            .conc = 3,
            .parallel_count = 3,
            .task_ids = &.{ "background-sota", "tradeoffs-criticisms", "practical-implementation" },
            .step1_title = "parallel-research",
            .vars = &.{.{ .key = "topic", .value = "Zig 0.17 \"async\" \\ Io 研究\n第二行" }},
            .required_token = "Zig 0.17 \"async\" \\ Io 研究\n第二行",
        },
        .{
            .name = "module-audit",
            .budget = 300000,
            .conc = 4,
            .parallel_count = 4,
            .task_ids = &.{ "memory-safety", "concurrency", "error-handling", "api-tests" },
            .step1_title = "parallel-audit",
            .vars = &.{.{ .key = "scope", .value = "src/storage/ (store.zig, mmap_store.zig) \\ \"quoted\" 存储" }},
            .required_token = "src/storage/ (store.zig, mmap_store.zig) \\ \"quoted\" 存储",
        },
        .{
            .name = "feature-design",
            .budget = 160000,
            .conc = 2,
            .parallel_count = 2,
            .task_ids = &.{ "architecture", "risks-alternatives" },
            .step1_title = "parallel-design",
            .vars = &.{.{ .key = "topic", .value = "Add \"插件\" system\nwith C\\ABI hooks" }},
            .required_token = "Add \"插件\" system\nwith C\\ABI hooks",
        },
        .{
            .name = "quick-scan",
            .budget = 80000,
            .conc = 3,
            .parallel_count = 3,
            .task_ids = &.{ "build-test-conventions", "broken-leftovers", "docs-code-mismatch" },
            .step1_title = "parallel-scan",
            .vars = &.{.{ .key = "scope", .value = "src/cli/ \"shell.zig\"\n路径\\子目录" }},
            .required_token = "src/cli/ \"shell.zig\"\n路径\\子目录",
        },
    };

    for (cases) |c| {
        const json = try buildPlanJson(alloc, c.name, c.vars);
        defer alloc.free(json);

        var parsed = try expectValidPlanJson(alloc, json);
        defer parsed.deinit();

        const root = parsed.value.object;
        try std.testing.expectEqualStrings(c.name, root.get("name").?.string);
        try std.testing.expectEqual(c.budget, root.get("budget_tokens").?.integer);
        try std.testing.expectEqual(c.conc, root.get("max_concurrency").?.integer);

        const steps = root.get("steps").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), steps.len);
        try std.testing.expectEqualStrings("parallel", steps[0].object.get("kind").?.string);
        try std.testing.expectEqualStrings(c.step1_title, steps[0].object.get("title").?.string);
        try std.testing.expect(steps[0].object.get("compact").?.bool);

        const tasks = steps[0].object.get("tasks").?.array.items;
        try std.testing.expectEqual(c.parallel_count, tasks.len);
        for (tasks, c.task_ids) |tv, expected_id| {
            try std.testing.expectEqualStrings(expected_id, tv.object.get("id").?.string);
            const prompt = tv.object.get("prompt").?.string;
            try std.testing.expect(std.mem.indexOf(u8, prompt, c.required_token) != null);
            try std.testing.expect(std.mem.indexOf(u8, prompt, "{{scope}}") == null);
            try std.testing.expect(std.mem.indexOf(u8, prompt, "{{topic}}") == null);
            try std.testing.expect(std.mem.indexOf(u8, prompt, "{{extra_focus}}") == null);
        }

        const final = steps[1].object;
        try std.testing.expectEqualStrings("agent", final.get("kind").?.string);
        try std.testing.expectEqualStrings("synthesis", final.get("id").?.string);
        const syn_prompt = final.get("prompt").?.string;
        try std.testing.expect(std.mem.indexOf(u8, syn_prompt, "{{results}}") != null);
        try std.testing.expect(std.mem.indexOf(u8, syn_prompt, c.required_token) != null);
    }
}

test "code-review specifics READ-ONLY tools severity extra_focus and max_items" {
    const alloc = std.testing.allocator;
    const json_default = try buildPlanJson(alloc, "code-review", &.{.{ .key = "scope", .value = "src/swarm" }});
    defer alloc.free(json_default);
    var parsed_def = try expectValidPlanJson(alloc, json_default);
    defer parsed_def.deinit();

    const tasks = parsed_def.value.object.get("steps").?.array.items[0].object.get("tasks").?.array.items;
    for (tasks) |tv| {
        const p = tv.object.get("prompt").?.string;
        try std.testing.expect(std.mem.indexOf(u8, p, "READ-ONLY") != null);
        for ([_][]const u8{ "file_read", "grep", "glob", "git_diff" }) |tool| {
            try std.testing.expect(std.mem.indexOf(u8, p, tool) != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, p, "file:line") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "No significant issues found") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "severity") != null);
    }
    const syn_default = parsed_def.value.object.get("steps").?.array.items[1].object.get("prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, syn_default, "10") != null);
    try std.testing.expect(std.mem.indexOf(u8, syn_default, "review-synthesis") == null);

    const json_custom = try buildPlanJson(alloc, "code-review", &.{
        .{ .key = "scope", .value = "src/net" },
        .{ .key = "extra_focus", .value = "focus on TLS certificate verification" },
        .{ .key = "max_items", .value = "5" },
    });
    defer alloc.free(json_custom);
    var parsed_c = try expectValidPlanJson(alloc, json_custom);
    defer parsed_c.deinit();
    const steps_c = parsed_c.value.object.get("steps").?.array.items;
    try std.testing.expect(std.mem.indexOf(u8, steps_c[0].object.get("tasks").?.array.items[0].object.get("prompt").?.string, "focus on TLS certificate verification") != null);
    const syn_c = steps_c[1].object.get("prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, syn_c, "at most 5 top issues") != null);
    try std.testing.expectEqualStrings("review-synthesis", steps_c[1].object.get("title").?.string);
}

test "research language default and override and module-audit remediation focus" {
    const alloc = std.testing.allocator;
    const r_def = try buildPlanJson(alloc, "research", &.{.{ .key = "topic", .value = "SIMD JSON parsing" }});
    defer alloc.free(r_def);
    var pr_def = try expectValidPlanJson(alloc, r_def);
    defer pr_def.deinit();
    try std.testing.expect(std.mem.indexOf(u8, findStepPrompt(pr_def.value, "agent").?, "in English") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_def, "web_search") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_def, "web_scrape") != null);

    const r_zh = try buildPlanJson(alloc, "research", &.{
        .{ .key = "topic", .value = "SIMD JSON" },
        .{ .key = "language", .value = "中文（简体）" },
    });
    defer alloc.free(r_zh);
    var pr_zh = try expectValidPlanJson(alloc, r_zh);
    defer pr_zh.deinit();
    try std.testing.expect(std.mem.indexOf(u8, findStepPrompt(pr_zh.value, "agent").?, "中文（简体）") != null);

    const audit = try buildPlanJson(alloc, "module-audit", &.{.{ .key = "scope", .value = "src/agent" }});
    defer alloc.free(audit);
    var pa = try expectValidPlanJson(alloc, audit);
    defer pa.deinit();
    const ap = findStepPrompt(pa.value, "agent").?;
    try std.testing.expect(std.mem.indexOf(u8, ap, "Remediation Checklist") != null);
    try std.testing.expect(std.mem.indexOf(u8, ap, "{{results}}") != null);
}

test "feature-design and quick-scan synthesis contracts" {
    const alloc = std.testing.allocator;
    const fd = try buildPlanJson(alloc, "feature-design", &.{.{ .key = "topic", .value = "HTTP/2 support" }});
    defer alloc.free(fd);
    var pfd = try expectValidPlanJson(alloc, fd);
    defer pfd.deinit();
    const fdp = findStepPrompt(pfd.value, "agent").?;
    for ([_][]const u8{ "Files to Create or Modify", "Step-by-Step Changes", "Testing Plan", "Risks" }) |h| {
        try std.testing.expect(std.mem.indexOf(u8, fdp, h) != null);
    }

    const qs = try buildPlanJson(alloc, "quick-scan", &.{.{ .key = "scope", .value = "src/utils" }});
    defer alloc.free(qs);
    var pqs = try expectValidPlanJson(alloc, qs);
    defer pqs.deinit();
    try std.testing.expect(std.mem.indexOf(u8, findStepPrompt(pqs.value, "agent").?, "Checklist") != null);
}

test "single-pass substitution never alters engine tokens or value tokens" {
    const alloc = std.testing.allocator;
    const tricky_value = "review {{scope}} and {{topic}} plus {{results}} \"quoted\" \\ \n 中文尾";
    const json = try buildPlanJson(alloc, "code-review", &.{
        .{ .key = "scope", .value = tricky_value },
        .{ .key = "results", .value = "SHOULD_NEVER_BE_USED" },
        .{ .key = "prev", .value = "SHOULD_NEVER_BE_USED_EITHER" },
    });
    defer alloc.free(json);
    var parsed = try expectValidPlanJson(alloc, json);
    defer parsed.deinit();

    const steps = parsed.value.object.get("steps").?.array.items;
    const first_prompt = steps[0].object.get("tasks").?.array.items[0].object.get("prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, first_prompt, tricky_value) != null);
    try std.testing.expect(std.mem.indexOf(u8, first_prompt, "SHOULD_NEVER_BE_USED") == null);
    // Template's own `{{scope}}` occurrences were substituted (only value-embedded ones remain).
    try std.testing.expect(std.mem.indexOf(u8, first_prompt, "scope): `" ++ tricky_value) != null or std.mem.indexOf(u8, first_prompt, tricky_value) != null);

    const syn_prompt = steps[1].object.get("prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, syn_prompt, tricky_value) != null);
    try std.testing.expect(std.mem.indexOf(u8, syn_prompt, "SHOULD_NEVER_BE_USED") == null);
    // Synthesis still has its engine placeholders intact (and value's literal {{results}} too).
    try std.testing.expect(std.mem.indexOf(u8, syn_prompt, "\n{{results}}\n\n") != null);
}

test "missing required primary variable returns error.MissingVariable and unknown template errors" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.MissingVariable, buildPlanJson(alloc, "code-review", &.{}));
    try std.testing.expectError(error.MissingVariable, buildPlanJson(alloc, "research", &.{.{ .key = "language", .value = "English" }}));
    try std.testing.expectError(error.MissingVariable, buildPlanJson(alloc, "module-audit", &.{}));
    try std.testing.expectError(error.MissingVariable, buildPlanJson(alloc, "feature-design", &.{}));
    try std.testing.expectError(error.MissingVariable, buildPlanJson(alloc, "quick-scan", &.{}));
    try std.testing.expectError(error.MissingVariable, buildPlanJson(alloc, "research", &.{.{ .key = "topic", .value = "" }}));
    try std.testing.expectError(error.TemplateNotFound, buildPlanJson(alloc, "does-not-exist", &.{.{ .key = "topic", .value = "x" }}));
}

test "vars with different keys and overlapping key prefixes substitute independently" {
    const alloc = std.testing.allocator;
    const json = try buildPlanJson(alloc, "research", &.{
        .{ .key = "top", .value = "WRONG_PREFIX" },
        .{ .key = "topic", .value = "right-topic" },
        .{ .key = "language", .value = "Japanese" },
    });
    defer alloc.free(json);
    var parsed = try expectValidPlanJson(alloc, json);
    defer parsed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, json, "WRONG_PREFIX") == null);
    try std.testing.expect(std.mem.indexOf(u8, findStepPrompt(parsed.value, "agent").?, "in Japanese") != null);
}

fn expectShapeRejected(json: []const u8) !void {
    const alloc = std.testing.allocator;
    const msg = try validatePlanShape(alloc, json);
    if (msg) |m| {
        defer alloc.free(m);
        try std.testing.expect(m.len > 0);
    } else {
        return error.TestExpectedShapeRejection;
    }
}

test "validatePlanShape accepts a valid minimal plan" {
    const good =
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[
        \\{"kind":"parallel","title":"p","compact":true,"tasks":[{"id":"a","prompt":"do a"}]},
        \\{"kind":"agent","id":"s","title":"synth","prompt":"use {{results}}"}]}
    ;
    const msg = try validatePlanShape(std.testing.allocator, good);
    try std.testing.expect(msg == null);
}

test "validatePlanShape rejects malformed JSON and bad top-level fields" {
    try expectShapeRejected("{not json");
    try expectShapeRejected("[]");
    try expectShapeRejected("{\"name\":\"x\",\"budget_tokens\":1000,\"max_concurrency\":1,\"steps\":[]}");
    try expectShapeRejected("{\"name\":\"x\",\"max_concurrency\":1,\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"title\":\"t\",\"prompt\":\"p\"}]}");
    try expectShapeRejected("{\"name\":\"x\",\"budget_tokens\":1000,\"max_concurrency\":0,\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"title\":\"t\",\"prompt\":\"p\"}]}");
}

test "validatePlanShape rejects wrong kind missing id and bad tasks" {
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"sequence","title":"s","prompt":"p"}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"agent","title":"s","prompt":"p"}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"parallel","title":"p","tasks":[]}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"parallel","title":"p","tasks":[{"prompt":"no id"}]}]}
    );
}

test "validatePlanShape rejects more than 32 parallel tasks" {
    const alloc = std.testing.allocator;
    const task_arr = try alloc.alloc(OutTask, 33);
    defer alloc.free(task_arr);
    for (task_arr, 0..) |*t, i| {
        t.* = .{ .id = "", .prompt = "p" };
        const id = try std.fmt.allocPrint(alloc, "task_{d}", .{i});
        t.id = id;
    }
    defer for (task_arr) |t| alloc.free(t.id);

    const steps = [_]OutStep{.{
        .kind = "parallel",
        .title = "too-many",
        .tasks = task_arr,
    }};
    const json = try std.json.Stringify.valueAlloc(alloc, OutPlan{
        .name = "too-many-test",
        .budget_tokens = 1000,
        .max_concurrency = 4,
        .steps = &steps,
    }, .{ .emit_null_optional_fields = false });
    defer alloc.free(json);

    try expectShapeRejected(json);

    // Exactly 32 is accepted.
    const ok_steps = [_]OutStep{.{
        .kind = "parallel",
        .title = "thirty-two",
        .tasks = task_arr[0..32],
    }};
    const ok_json = try std.json.Stringify.valueAlloc(alloc, OutPlan{
        .name = "thirty-two-test",
        .budget_tokens = 1000,
        .max_concurrency = 4,
        .steps = &ok_steps,
    }, .{ .emit_null_optional_fields = false });
    defer alloc.free(ok_json);
    const msg = try validatePlanShape(alloc, ok_json);
    try std.testing.expect(msg == null);
}
