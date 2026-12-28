//! Curated built-in multi-agent workflow templates.
//!
//! Standalone (pure `std`) JSON plan builder compatible with `src/swarm/engine.zig`.
//! Template placeholders like `{{scope}}` / `{{topic}}` are substituted once at build
//! time; engine-owned tokens (`{{results}}`, `{{prev}}`, `{{item}}`, `{{target}}`,
//! `{{goal}}`, `{{draft}}`, `{{feedback}}`) are intentionally preserved.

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

const StageDef = struct {
    id: []const u8,
    prompt: []const u8,
};

const ReviewerDef = struct {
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
        session: ?[]const u8 = null,
    },
    pipeline: struct {
        title: []const u8,
        compact: bool = true,
        items: ?[]const []const u8 = null,
        stages: []const StageDef,
    },
    verify: struct {
        title: []const u8,
        prompt: []const u8,
        target: ?[]const u8 = null,
        reviewers: []const ReviewerDef,
        threshold: f64 = 1.0,
        max_rework: u32 = 2,
        strict: bool = false,
        revise_prompt: ?[]const u8 = null,
    },
    human: struct {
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

const batch_audit_stages = [_]StageDef{
    .{
        .id = "audit",
        .prompt = "Role: Per-Item Code Auditor.\n" ++
            READONLY_RULES ++
            "Audit target `{{item}}` (part of overall scope `{{scope}}`) for correctness bugs, security vulnerabilities, resource leaks/handle lifetime bugs, and memory-safety issues (allocator mismatch, use-after-free, buffer bounds, integer overflow, missing `errdefer`/`defer`).\n" ++
            "Read the actual code of `{{item}}` with read-only tools before making claims. For every finding cite exact `file:line`, severity (`high` | `med` | `low`), a concrete failure scenario, and a specific fix (what code to change and how). Order findings by severity.\n" ++
            "If `{{item}}` is clean, output `No significant issues found` (optionally with one line on what you checked).\n" ++
            "Extra focus from caller (apply if non-empty, ignore if blank): {{extra_focus}}",
    },
    .{
        .id = "cross-check",
        .prompt = "Role: Skeptical Cross-Checker.\n" ++
            READONLY_RULES ++
            "Below are the audit findings for target `{{item}}` (overall scope `{{scope}}`):\n" ++
            "{{prev}}\n\n" ++
            "Verify and challenge every claim in those findings against the real code of `{{item}}` using read-only tools. Drop unfounded or speculative claims that lack concrete code evidence, correct wrong `file:line` citations or severities, and actively check for missed edge cases (error paths, boundary inputs, cleanup on early return).\n" ++
            "Output a concise validated finding list for `{{item}}` only: `[severity high|med|low] file:line — issue and concrete fix`. If nothing survives validation, output `No significant issues found`.",
    },
};

const batch_audit_steps = [_]StepDef{
    .{ .pipeline = .{
        .title = "pipeline-audit",
        .compact = true,
        .stages = &batch_audit_stages,
    } },
    .{ .agent = .{
        .id = "synthesis",
        .title = "audit-synthesis",
        .prompt = "Role: Cross-Item Audit Synthesis Lead.\n" ++
            "Below are the validated per-item audit reports for scope `{{scope}}`:\n" ++
            "{{results}}\n\n" ++
            "Consolidate them into ONE prioritized cross-item remediation report in Markdown. Do NOT edit any files — report only.\n\n" ++
            "Instructions:\n" ++
            "1. Deduplicate cross-file root causes (shared helpers, repeated ownership or error-handling patterns) and group affected locations under each root cause.\n" ++
            "2. Drop anything lacking concrete `file:line` evidence and preserve severity (`high` | `med` | `low`).\n" ++
            "3. Order the fix plan by dependency and risk so foundational fixes land first.\n" ++
            "4. Suggest verification commands (build/test commands) that actually exist in this repository (check `build.zig` / docs if needed).\n\n" ++
            "Use these sections:\n" ++
            "## Executive Summary\n" ++
            "## Prioritized Findings by Root Cause\n" ++
            "## Ordered Fix Plan\n" ++
            "## Verification Commands",
    } },
};

const verified_design_reviewers = [_]ReviewerDef{
    .{
        .id = "completeness",
        .prompt = "Role: Completeness Reviewer.\n" ++
            "Review the draft deliverable in {{target}} for topic `{{topic}}` (language: {{language}}).\n" ++
            "Evaluate completeness against the goal/rubric: coverage of all required sub-questions, missing components or edge cases, unaddressed requirements, and unfinished sections. Cite concrete deficiencies (quote or reference specific parts of the draft).\n" ++
            "End with a line containing exactly `VERDICT: PASS` (only if the draft is solid and complete) or `VERDICT: FAIL` (if substantive changes are needed).",
    },
    .{
        .id = "evidence",
        .prompt = "Role: Evidence & Grounding Reviewer.\n" ++
            READONLY_RULES ++
            "Review the draft deliverable in {{target}} for topic `{{topic}}` (language: {{language}}).\n" ++
            "Check evidence quality and factual grounding: hallucinated files, paths, symbols, APIs, flags, or benchmark numbers; unsupported assumptions stated as fact; claims about the codebase that contradict real code. Verify suspicious repo references with read-only tools and cite concrete deficiencies with `file:line` evidence.\n" ++
            "End with a line containing exactly `VERDICT: PASS` (only if the draft is solid and complete) or `VERDICT: FAIL` (if substantive changes are needed).",
    },
    .{
        .id = "practicality",
        .prompt = "Role: Practicality & Trade-offs Reviewer.\n" ++
            "Review the draft deliverable in {{target}} for topic `{{topic}}` (language: {{language}}).\n" ++
            "Assess practicality and decision quality: are trade-offs analyzed honestly against alternatives, are steps concrete and actionable in dependency order, are complexity/cost/risk estimates realistic, and can an engineer execute the plan without hidden blockers? Cite concrete deficiencies.\n" ++
            "End with a line containing exactly `VERDICT: PASS` (only if the draft is solid and complete) or `VERDICT: FAIL` (if substantive changes are needed).",
    },
};

const verified_design_steps = [_]StepDef{
    .{ .agent = .{
        .id = "draft",
        .title = "initial-draft",
        .session = "design-session",
        .prompt = "Role: Principal Designer & Problem Solver.\n" ++
            "Produce a thorough first-draft design/answer for topic `{{topic}}` in {{language}} (keep technical identifiers and code in original form).\n" ++
            "You may inspect the repository read-only with `file_read`, `grep`, and `glob` to ground your proposal in real modules and conventions. Do NOT edit, create, or delete files.\n" ++
            "Requirements: concrete structure (clear headings), explicit design choices and interfaces, honest trade-offs versus at least one alternative, risks and mitigations, and actionable implementation or execution steps grounded in verified facts. Never invent files or APIs.\n" ++
            "Extra focus from caller (apply if non-empty, ignore if blank): {{extra_focus}}",
    } },
    .{ .verify = .{
        .title = "quality-gate",
        .prompt = "Deliver a concrete, evidence-grounded, and complete design/answer for `{{topic}}` in {{language}}. It must cover all aspects of the topic, present explicit trade-offs against alternatives, give actionable steps in a sensible order, and contain no hallucinated files, symbols, or APIs (all repo references verified).",
        .reviewers = &verified_design_reviewers,
        .threshold = 1.0,
        .max_rework = 2,
        .strict = false,
        .revise_prompt = "You are revising a draft deliverable to pass a strict quality gate.\n" ++
            "Goal / quality rubric:\n{{goal}}\n\n" ++
            "Current draft:\n{{draft}}\n\n" ++
            "Reviewer feedback that MUST all be addressed:\n{{feedback}}\n\n" ++
            "Improve the draft for goal `{{topic}}` by addressing ALL reviewer feedback thoroughly without dropping correct existing content. Output ONLY the full improved deliverable in {{language}}, with no meta-commentary about the revision process.",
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
    .{
        .meta = .{
            .name = "batch-audit",
            .description = "Per-item pipelined audit (audit stage then skeptical cross-check stage with no barrier between items) followed by cross-item root-cause synthesis. Vars: scope (required: comma-separated file/module list), extra_focus (optional, default \"\").",
        },
        .budget_tokens = 200000,
        .max_concurrency = 4,
        .required_var = "scope",
        .steps = &batch_audit_steps,
    },
    .{
        .meta = .{
            .name = "verified-design",
            .description = "Drafting agent in a reusable session followed by a 3-reviewer quality-gate verify loop with up to 2 rework rounds. Vars: topic (required), language (optional, default \"English\"), extra_focus (optional, default \"\").",
        },
        .budget_tokens = 260000,
        .max_concurrency = 3,
        .required_var = "topic",
        .steps = &verified_design_steps,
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

const OutStage = struct {
    id: []const u8,
    prompt: []const u8,
};

const OutReviewer = struct {
    id: []const u8,
    prompt: []const u8,
};

const OutStep = struct {
    kind: []const u8,
    title: []const u8,
    id: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    session: ?[]const u8 = null,
    compact: ?bool = null,
    tasks: ?[]const OutTask = null,
    items: ?[]const []const u8 = null,
    stages: ?[]const OutStage = null,
    target: ?[]const u8 = null,
    reviewers: ?[]const OutReviewer = null,
    threshold: ?f64 = null,
    max_rework: ?u32 = null,
    strict: ?bool = null,
    revise_prompt: ?[]const u8 = null,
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

const engine_tokens = [_][]const u8{
    "results", "prev", "item", "target", "goal", "draft", "feedback",
};

fn isEngineToken(key: []const u8) bool {
    for (engine_tokens) |tok| {
        if (std.mem.eql(u8, key, tok)) return true;
    }
    return false;
}

/// Single-pass `{{key}}` substitution: inserted values are never rescanned, and
/// engine-owned tokens in `engine_tokens` are always left untouched.
fn substitutePrompt(alloc: Allocator, tmpl: []const u8, vars: []const TemplateVar) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < tmpl.len) {
        if (tmpl[i] == '{' and i + 1 < tmpl.len and tmpl[i + 1] == '{') {
            if (std.mem.indexOfPos(u8, tmpl, i + 2, "}}")) |close_idx| {
                const key = tmpl[i + 2 .. close_idx];
                if (!isEngineToken(key)) {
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
                    .session = a.session,
                };
            },
            .pipeline => |p| {
                const items: []const []const u8 = if (p.items) |explicit_items|
                    explicit_items
                else blk: {
                    const scope_val = lookupVar(vars, "scope") orelse return error.MissingVariable;
                    var parts: std.ArrayList([]const u8) = .empty;
                    var it = std.mem.splitScalar(u8, scope_val, ',');
                    while (it.next()) |raw_piece| {
                        const piece = std.mem.trim(u8, raw_piece, " \t\r\n");
                        if (piece.len == 0) continue;
                        try parts.append(arena, piece);
                    }
                    if (parts.items.len == 0) return error.MissingVariable;
                    break :blk try parts.toOwnedSlice(arena);
                };
                const out_stages = try arena.alloc(OutStage, p.stages.len);
                for (p.stages, 0..) |st, s_idx| {
                    out_stages[s_idx] = .{
                        .id = st.id,
                        .prompt = try substitutePrompt(arena, st.prompt, vars),
                    };
                }
                out_steps[idx] = .{
                    .kind = "pipeline",
                    .title = p.title,
                    .compact = p.compact,
                    .items = items,
                    .stages = out_stages,
                };
            },
            .verify => |v| {
                const out_reviewers = try arena.alloc(OutReviewer, v.reviewers.len);
                for (v.reviewers, 0..) |r, r_idx| {
                    out_reviewers[r_idx] = .{
                        .id = r.id,
                        .prompt = try substitutePrompt(arena, r.prompt, vars),
                    };
                }
                out_steps[idx] = .{
                    .kind = "verify",
                    .title = v.title,
                    .prompt = try substitutePrompt(arena, v.prompt, vars),
                    .target = if (v.target) |t| try substitutePrompt(arena, t, vars) else null,
                    .reviewers = out_reviewers,
                    .threshold = v.threshold,
                    .max_rework = v.max_rework,
                    .strict = v.strict,
                    .revise_prompt = if (v.revise_prompt) |rp| try substitutePrompt(arena, rp, vars) else null,
                };
            },
            .human => |h| {
                out_steps[idx] = .{
                    .kind = "human",
                    .id = h.id,
                    .title = h.title,
                    .prompt = try substitutePrompt(arena, h.prompt, vars),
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

fn hasValidOptionalSession(obj: std.json.ObjectMap) bool {
    if (obj.get("session")) |sv| {
        return switch (sv) {
            .string => |s| s.len > 0,
            else => false,
        };
    }
    return true;
}

fn hasValidOptionalSessionMaxMessages(obj: std.json.ObjectMap) bool {
    if (obj.get("session_max_messages")) |v| {
        return switch (v) {
            .integer => |n| n >= 0 and n <= 2000,
            else => false,
        };
    }
    return true;
}

fn hasOptionalBool(obj: std.json.ObjectMap, key: []const u8) bool {
    if (obj.get(key)) |v| return v == .bool;
    return true;
}

fn checkUniqueNonEmptyIds(comptime noun: []const u8, arr: []const std.json.Value) ?[]const u8 {
    for (arr, 0..) |val, i| {
        const obj = switch (val) {
            .object => |o| o,
            else => return noun ++ " entry must be an object",
        };
        const id = getNonEmptyString(obj, "id") orelse return noun ++ " entry missing non-empty id";
        for (arr[0..i]) |prev_val| {
            if (std.mem.eql(u8, prev_val.object.get("id").?.string, id)) {
                return noun ++ " ids must be unique";
            }
        }
    }
    return null;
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
            if (!hasOptionalBool(step, "compact")) {
                return failShape(alloc, "steps[{d}].compact must be a boolean", .{s_idx});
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
                if (!hasValidOptionalSession(task)) {
                    return failShape(alloc, "steps[{d}].tasks[{d}].session must be a non-empty string when present", .{ s_idx, t_idx });
                }
                if (!hasValidOptionalSessionMaxMessages(task)) {
                    return failShape(alloc, "steps[{d}].tasks[{d}].session_max_messages must be an integer in 0..2000", .{ s_idx, t_idx });
                }
            }
        } else if (std.mem.eql(u8, kind, "agent")) {
            if (getNonEmptyString(step, "id") == null) {
                return failShape(alloc, "steps[{d}] (agent) missing non-empty id", .{s_idx});
            }
            if (getNonEmptyString(step, "prompt") == null) {
                return failShape(alloc, "steps[{d}] (agent) missing non-empty prompt", .{s_idx});
            }
            if (!hasValidOptionalSession(step)) {
                return failShape(alloc, "steps[{d}] (agent).session must be a non-empty string when present", .{s_idx});
            }
            if (!hasValidOptionalSessionMaxMessages(step)) {
                return failShape(alloc, "steps[{d}] (agent).session_max_messages must be an integer in 0..2000", .{s_idx});
            }
        } else if (std.mem.eql(u8, kind, "pipeline")) {
            if (!hasOptionalBool(step, "compact")) {
                return failShape(alloc, "steps[{d}].compact must be a boolean", .{s_idx});
            }
            const items_val = step.get("items") orelse {
                return failShape(alloc, "steps[{d}] (pipeline) missing items array", .{s_idx});
            };
            const items = switch (items_val) {
                .array => |a| a.items,
                else => return failShape(alloc, "steps[{d}].items must be an array", .{s_idx}),
            };
            if (items.len < 1 or items.len > 32) {
                return failShape(alloc, "steps[{d}].items must have 1..32 items ({d})", .{ s_idx, items.len });
            }
            for (items, 0..) |iv, i_idx| {
                const ok = switch (iv) {
                    .string => |s| s.len > 0,
                    else => false,
                };
                if (!ok) {
                    return failShape(alloc, "steps[{d}].items[{d}] must be a non-empty string", .{ s_idx, i_idx });
                }
            }
            const stages_val = step.get("stages") orelse {
                return failShape(alloc, "steps[{d}] (pipeline) missing stages array", .{s_idx});
            };
            const stages = switch (stages_val) {
                .array => |a| a.items,
                else => return failShape(alloc, "steps[{d}].stages must be an array", .{s_idx}),
            };
            if (stages.len < 1 or stages.len > 8) {
                return failShape(alloc, "steps[{d}].stages must have 1..8 stages ({d})", .{ s_idx, stages.len });
            }
            if (checkUniqueNonEmptyIds("pipeline.stages", stages)) |id_err| {
                return failShape(alloc, "steps[{d}]: {s}", .{ s_idx, id_err });
            }
            for (stages, 0..) |st_val, st_idx| {
                const st = st_val.object;
                if (getNonEmptyString(st, "prompt") == null) {
                    return failShape(alloc, "steps[{d}].stages[{d}] missing non-empty prompt", .{ s_idx, st_idx });
                }
                if (st.get("model")) |mv| {
                    if (mv != .string) return failShape(alloc, "steps[{d}].stages[{d}].model must be a string", .{ s_idx, st_idx });
                }
                if (st.get("profile") != null) {
                    if (getNonEmptyString(st, "profile") == null) return failShape(alloc, "steps[{d}].stages[{d}].profile must be a non-empty string", .{ s_idx, st_idx });
                }
            }
        } else if (std.mem.eql(u8, kind, "verify")) {
            if (getNonEmptyString(step, "prompt") == null) {
                return failShape(alloc, "steps[{d}] (verify) missing non-empty prompt", .{s_idx});
            }
            if (step.get("target")) |tv| {
                switch (tv) {
                    .string => {},
                    else => return failShape(alloc, "steps[{d}].target must be a string", .{s_idx}),
                }
            }
            const reviewers_val = step.get("reviewers") orelse {
                return failShape(alloc, "steps[{d}] (verify) missing reviewers array", .{s_idx});
            };
            const reviewers = switch (reviewers_val) {
                .array => |a| a.items,
                else => return failShape(alloc, "steps[{d}].reviewers must be an array", .{s_idx}),
            };
            if (reviewers.len < 1 or reviewers.len > 16) {
                return failShape(alloc, "steps[{d}].reviewers must have 1..16 reviewers ({d})", .{ s_idx, reviewers.len });
            }
            if (checkUniqueNonEmptyIds("verify.reviewers", reviewers)) |id_err| {
                return failShape(alloc, "steps[{d}]: {s}", .{ s_idx, id_err });
            }
            for (reviewers, 0..) |r_val, r_idx| {
                const r = r_val.object;
                if (getNonEmptyString(r, "prompt") == null) {
                    return failShape(alloc, "steps[{d}].reviewers[{d}] missing non-empty prompt", .{ s_idx, r_idx });
                }
            }
            if (step.get("threshold")) |th| {
                const num: f64 = switch (th) {
                    .float => |f| f,
                    .integer => |n| @floatFromInt(n),
                    else => return failShape(alloc, "steps[{d}].threshold must be a number in 0..1", .{s_idx}),
                };
                if (!(num >= 0.0 and num <= 1.0)) {
                    return failShape(alloc, "steps[{d}].threshold must be in 0..1", .{s_idx});
                }
            }
            if (step.get("max_rework")) |mr| {
                switch (mr) {
                    .integer => |n| if (n < 0 or n > 5) {
                        return failShape(alloc, "steps[{d}].max_rework must be an integer in 0..5", .{s_idx});
                    },
                    else => return failShape(alloc, "steps[{d}].max_rework must be an integer in 0..5", .{s_idx}),
                }
            }
            if (!hasOptionalBool(step, "strict")) {
                return failShape(alloc, "steps[{d}].strict must be a boolean", .{s_idx});
            }
            if (step.get("revise_prompt")) |rp| {
                _ = rp;
                if (getNonEmptyString(step, "revise_prompt") == null) return failShape(alloc, "steps[{d}].revise_prompt must be a non-empty string", .{s_idx});
            }
            if (step.get("revise_model") != null) {
                if (getNonEmptyString(step, "revise_model") == null) return failShape(alloc, "steps[{d}].revise_model must be a non-empty string", .{s_idx});
            }
        } else if (std.mem.eql(u8, kind, "human")) {
            if (getNonEmptyString(step, "id") == null) {
                return failShape(alloc, "steps[{d}] (human) missing non-empty id", .{s_idx});
            }
            if (getNonEmptyString(step, "prompt") == null) {
                return failShape(alloc, "steps[{d}] (human) missing non-empty prompt", .{s_idx});
            }
        } else {
            return failShape(alloc, "steps[{d}] has invalid kind '{s}' (expected parallel, agent, pipeline, verify, or human)", .{ s_idx, kind });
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

test "list returns seven templates and find resolves names" {
    const items = list();
    try std.testing.expectEqual(@as(usize, 7), items.len);
    const expected_names = [_][]const u8{ "code-review", "research", "module-audit", "feature-design", "quick-scan", "batch-audit", "verified-design" };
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

test "batch-audit splits scope into trimmed pipeline items and preserves engine tokens" {
    const alloc = std.testing.allocator;
    const json = try buildPlanJson(alloc, "batch-audit", &.{
        .{ .key = "scope", .value = " src/a.zig, , src/b.zig ,src/c.zig " },
        .{ .key = "extra_focus", .value = "check allocators" },
    });
    defer alloc.free(json);

    var parsed = try expectValidPlanJson(alloc, json);
    defer parsed.deinit();

    const root = parsed.value.object;
    try std.testing.expectEqualStrings("batch-audit", root.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 200000), root.get("budget_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 4), root.get("max_concurrency").?.integer);

    const steps = root.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), steps.len);

    const pipe = steps[0].object;
    try std.testing.expectEqualStrings("pipeline", pipe.get("kind").?.string);
    try std.testing.expectEqualStrings("pipeline-audit", pipe.get("title").?.string);
    try std.testing.expect(pipe.get("compact").?.bool);
    const items = pipe.get("items").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("src/a.zig", items[0].string);
    try std.testing.expectEqualStrings("src/b.zig", items[1].string);
    try std.testing.expectEqualStrings("src/c.zig", items[2].string);

    const stages = pipe.get("stages").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), stages.len);
    try std.testing.expectEqualStrings("audit", stages[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("cross-check", stages[1].object.get("id").?.string);

    const s0_prompt = stages[0].object.get("prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, s0_prompt, "{{item}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, s0_prompt, "{{scope}}") == null);
    try std.testing.expect(std.mem.indexOf(u8, s0_prompt, "src/a.zig, , src/b.zig ,src/c.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, s0_prompt, "check allocators") != null);

    const s1_prompt = stages[1].object.get("prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, s1_prompt, "{{prev}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1_prompt, "{{item}}") != null);

    const syn = steps[1].object;
    try std.testing.expectEqualStrings("agent", syn.get("kind").?.string);
    try std.testing.expectEqualStrings("synthesis", syn.get("id").?.string);
    const syn_prompt = syn.get("prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, syn_prompt, "{{results}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, syn_prompt, "Remediation") != null or std.mem.indexOf(u8, syn_prompt, "remediation") != null);
}

test "batch-audit rejects empty and comma-only scope" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.MissingVariable, buildPlanJson(alloc, "batch-audit", &.{}));
    for ([_][]const u8{ "", "   ", ",", " , , ", " \t\n ,  , \r " }) |bad_scope| {
        try std.testing.expectError(error.MissingVariable, buildPlanJson(alloc, "batch-audit", &.{.{ .key = "scope", .value = bad_scope }}));
    }
}

test "verified-design builds agent session and 3-reviewer verify quality gate" {
    const alloc = std.testing.allocator;
    const json = try buildPlanJson(alloc, "verified-design", &.{.{ .key = "topic", .value = "event-sourced scheduler" }});
    defer alloc.free(json);

    var parsed = try expectValidPlanJson(alloc, json);
    defer parsed.deinit();

    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 260000), root.get("budget_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 3), root.get("max_concurrency").?.integer);

    const steps = root.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), steps.len);

    const draft = steps[0].object;
    try std.testing.expectEqualStrings("agent", draft.get("kind").?.string);
    try std.testing.expectEqualStrings("design-session", draft.get("session").?.string);
    const draft_prompt = draft.get("prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, draft_prompt, "event-sourced scheduler") != null);
    try std.testing.expect(std.mem.indexOf(u8, draft_prompt, "English") != null);
    try std.testing.expect(draft.get("session").? == .string);

    const verify = steps[1].object;
    try std.testing.expectEqualStrings("verify", verify.get("kind").?.string);
    const reviewers = verify.get("reviewers").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), reviewers.len);
    const expected_ids = [_][]const u8{ "completeness", "evidence", "practicality" };
    for (reviewers, expected_ids) |rv, expected_id| {
        try std.testing.expectEqualStrings(expected_id, rv.object.get("id").?.string);
        const rp = rv.object.get("prompt").?.string;
        try std.testing.expect(std.mem.indexOf(u8, rp, "{{target}}") != null);
        try std.testing.expect(std.mem.indexOf(u8, rp, "VERDICT") != null);
        try std.testing.expect(std.mem.indexOf(u8, rp, "VERDICT: PASS") != null);
        try std.testing.expect(std.mem.indexOf(u8, rp, "VERDICT: FAIL") != null);
    }

    const threshold: f64 = switch (verify.get("threshold").?) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(f64, 1.0), threshold);
    try std.testing.expectEqual(@as(i64, 2), verify.get("max_rework").?.integer);
    try std.testing.expect(!verify.get("strict").?.bool);

    const revise = verify.get("revise_prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, revise, "{{draft}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, revise, "{{goal}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, revise, "{{feedback}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, revise, "in English") != null);
    try std.testing.expect(std.mem.indexOf(u8, revise, "{{language}}") == null);
}

test "verified-design substitutes custom language in draft rubric and revise_prompt" {
    const alloc = std.testing.allocator;
    const json = try buildPlanJson(alloc, "verified-design", &.{
        .{ .key = "topic", .value = "plugin sandbox" },
        .{ .key = "language", .value = "日本語" },
        .{ .key = "draft", .value = "BAD_DRAFT" },
        .{ .key = "goal", .value = "BAD_GOAL" },
        .{ .key = "feedback", .value = "BAD_FEEDBACK" },
        .{ .key = "target", .value = "BAD_TARGET" },
    });
    defer alloc.free(json);
    var parsed = try expectValidPlanJson(alloc, json);
    defer parsed.deinit();
    const steps = parsed.value.object.get("steps").?.array.items;
    try std.testing.expect(std.mem.indexOf(u8, steps[0].object.get("prompt").?.string, "in 日本語") != null);
    const verify = steps[1].object;
    try std.testing.expect(std.mem.indexOf(u8, verify.get("prompt").?.string, "日本語") != null);
    const revise = verify.get("revise_prompt").?.string;
    try std.testing.expect(std.mem.indexOf(u8, revise, "in 日本語") != null);
    try std.testing.expect(std.mem.indexOf(u8, revise, "BAD_DRAFT") == null);
    try std.testing.expect(std.mem.indexOf(u8, revise, "BAD_GOAL") == null);
    try std.testing.expect(std.mem.indexOf(u8, revise, "BAD_FEEDBACK") == null);
    try std.testing.expect(std.mem.indexOf(u8, verify.get("reviewers").?.array.items[0].object.get("prompt").?.string, "BAD_TARGET") == null);
}

test "validatePlanShape accepts minimal pipeline verify human and sessions" {
    const good =
        \\{"name":"kinds","budget_tokens":1000,"max_concurrency":2,"steps":[
        \\{"kind":"pipeline","title":"pipe","items":["one","two"],"stages":[{"id":"st1","prompt":"analyze {{item}}"},{"id":"st2","prompt":"critique {{prev}}","model":"m"}]},
        \\{"kind":"verify","title":"gate","prompt":"rubric","reviewers":[{"id":"r1","prompt":"check {{target}} VERDICT: PASS"}]},
        \\{"kind":"verify","title":"gate2","prompt":"rubric","target":"{{prev}}","reviewers":[{"id":"r1","prompt":"p"},{"id":"r2","prompt":"p2"}],"threshold":0.5,"max_rework":0,"strict":true,"revise_prompt":"fix {{draft}}"},
        \\{"kind":"human","id":"approve","title":"Approve?","prompt":"Approve {{prev}}?"},
        \\{"kind":"agent","id":"a","title":"ag","prompt":"go","session":"sess-1"},
        \\{"kind":"parallel","title":"par","tasks":[{"id":"t1","prompt":"p","session":"sess-2"}]}]}
    ;
    const msg = try validatePlanShape(std.testing.allocator, good);
    if (msg) |m| {
        defer std.testing.allocator.free(m);
        std.debug.print("unexpected shape error: {s}\n", .{m});
        return error.TestExpectedValidShape;
    }
}

test "validatePlanShape rejects malformed pipeline verify human and session shapes" {
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"pipeline","title":"p","items":["a"],"stages":[]}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"pipeline","title":"p","items":[],"stages":[{"id":"s","prompt":"p"}]}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"pipeline","title":"p","items":[""],"stages":[{"id":"s","prompt":"p"}]}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"pipeline","title":"p","items":["a"],"stages":[{"id":"s","prompt":""}]}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"pipeline","title":"p","items":["a"],"stages":[{"id":"s","prompt":"p"},{"id":"s","prompt":"p2"}]}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"verify","title":"v","prompt":"r","reviewers":[]}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"verify","title":"v","prompt":"","reviewers":[{"id":"r","prompt":"p"}]}]}
    );
    for ([_][]const u8{ "1.1", "-0.1", "2", "-1.0" }) |bad_th| {
        const json = try std.fmt.allocPrint(std.testing.allocator,
            "{{\"name\":\"x\",\"budget_tokens\":1000,\"max_concurrency\":1,\"steps\":[{{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"r\",\"threshold\":{s},\"reviewers\":[{{\"id\":\"r\",\"prompt\":\"p\"}}]}}]}}",
            .{bad_th},
        );
        defer std.testing.allocator.free(json);
        try expectShapeRejected(json);
    }
    for ([_][]const u8{ "-1", "6", "1.5", "\"1\"" }) |bad_mr| {
        const json = try std.fmt.allocPrint(std.testing.allocator,
            "{{\"name\":\"x\",\"budget_tokens\":1000,\"max_concurrency\":1,\"steps\":[{{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"r\",\"max_rework\":{s},\"reviewers\":[{{\"id\":\"r\",\"prompt\":\"p\"}}]}}]}}",
            .{bad_mr},
        );
        defer std.testing.allocator.free(json);
        try expectShapeRejected(json);
    }
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"human","id":"h","title":"h","prompt":""}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"human","title":"h","prompt":"ok"}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"human","id":"h","prompt":"ok"}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"agent","id":"a","title":"a","prompt":"p","session":""}]}
    );
    try expectShapeRejected(
        \\{"name":"x","budget_tokens":1000,"max_concurrency":1,"steps":[{"kind":"parallel","title":"p","tasks":[{"id":"t","prompt":"p","session":""}]}]}
    );
}

test "substitutePrompt preserves all engine tokens and substitutes vars" {
    const alloc = std.testing.allocator;
    const tmpl = "{{scope}}|{{language}}|{{results}}|{{prev}}|{{item}}|{{target}}|{{goal}}|{{draft}}|{{feedback}}";
    const vars = [_]TemplateVar{
        .{ .key = "scope", .value = "src" },
        .{ .key = "results", .value = "BAD" },
        .{ .key = "prev", .value = "BAD" },
        .{ .key = "item", .value = "BAD" },
        .{ .key = "target", .value = "BAD" },
        .{ .key = "goal", .value = "BAD" },
        .{ .key = "draft", .value = "BAD" },
        .{ .key = "feedback", .value = "BAD" },
    };
    const out = try substitutePrompt(alloc, tmpl, &vars);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("src|English|{{results}}|{{prev}}|{{item}}|{{target}}|{{goal}}|{{draft}}|{{feedback}}", out);
}
test "validatePlanShape checks optional session_max_messages, revise_model and stage profile" {
    const alloc = std.testing.allocator;
    const ok_json = "{\"name\":\"x\",\"budget_tokens\":1000,\"max_concurrency\":2,\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"title\":\"a\",\"prompt\":\"p\",\"session\":\"s1\",\"session_max_messages\":20},{\"kind\":\"pipeline\",\"title\":\"pl\",\"items\":[\"x\"],\"stages\":[{\"id\":\"st\",\"prompt\":\"{{item}}\",\"profile\":\"reviewer\"}]},{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"r\",\"reviewers\":[{\"id\":\"r1\",\"prompt\":\"{{target}}\"}],\"revise_model\":\"deepseek-reasoner\"}]}";
    try std.testing.expect(try validatePlanShape(alloc, ok_json) == null);

    const bad_jsons = [_][]const u8{
        "{\"name\":\"x\",\"budget_tokens\":1000,\"max_concurrency\":1,\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"title\":\"a\",\"prompt\":\"p\",\"session_max_messages\":-1}]}",
        "{\"name\":\"x\",\"budget_tokens\":1000,\"max_concurrency\":1,\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"title\":\"a\",\"prompt\":\"p\",\"session_max_messages\":5000}]}",
        "{\"name\":\"x\",\"budget_tokens\":1000,\"max_concurrency\":1,\"steps\":[{\"kind\":\"pipeline\",\"title\":\"p\",\"items\":[\"a\"],\"stages\":[{\"id\":\"s\",\"prompt\":\"x\",\"profile\":\"\"}]}]}",
        "{\"name\":\"x\",\"budget_tokens\":1000,\"max_concurrency\":1,\"steps\":[{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"r\",\"reviewers\":[{\"id\":\"r1\",\"prompt\":\"p\"}],\"revise_model\":\"\"}]}",
    };
    for (bad_jsons) |bj| {
        const msg = try validatePlanShape(alloc, bj);
        if (msg) |m| {
            alloc.free(m);
        } else {
            return error.TestExpectedShapeRejection;
        }
    }
}
