import Foundation

/// What the sample computer holds when it starts: three sessions of a made-up TypeScript
/// project, written for the sample. Programs are made when a pane is first read, and their
/// screens when first shown.
///
/// - `web-app`: `agent` (an agent at work, which asks a question once it is watched), `dev` (a
///   dev server's log beside a shell) and `tests` (an agent that is done).
/// - `api`: `agent` (an agent that needs permission) and `shell`.
/// - `notes`: one shell.
@MainActor
enum SampleContent {
    enum Pane {
        case shell(opening: [String])
        case agent(@MainActor () -> SampleAgent)
        case log(process: String, title: String, lines: [String])
    }

    struct Tab {
        var label: String
        var panes: [Pane]
        /// Two panes are split `horizontal` (side by side) at this ratio.
        var ratio = 0.5
    }

    struct Session {
        var label: String
        var cwd: String
        var tabs: [Tab]
    }

    static let sessions: [Session] = [
        Session(label: "web-app", cwd: "~/code/web-app", tabs: [
            Tab(label: "agent", panes: [.agent(webAppAgent)]),
            Tab(label: "dev", panes: [.log(process: "node", title: "npm run dev", lines: devLog), .shell(opening: ["git status"])], ratio: 0.55),
            Tab(label: "tests", panes: [.agent(testsAgent)]),
        ]),
        Session(label: "api", cwd: "~/code/api", tabs: [
            Tab(label: "agent", panes: [.agent(apiAgent)]),
            Tab(label: "shell", panes: [.shell(opening: ["ls", "git log"])]),
        ]),
        Session(label: "notes", cwd: "~/notes", tabs: [
            Tab(label: "shell", panes: [.shell(opening: ["cat todo.md"])]),
        ]),
    ]

    // MARK: Agents

    typealias Step = SampleAgent.Step
    typealias Run = SampleAgent.Run

    static func header(_ cwd: String) -> String { "‹m›‹b›◆ agent‹/› ‹k›\(cwd)‹/›" }

    /// What the agents answer to what is typed, in turn.
    static let replies: [Run] = [
        Run(msg: "Working on it", steps: [
            Step(spinner: "Thinking…", seconds: 1.2, commit: []),
            Step(spinner: "Checking the code…", seconds: 1.8, commit: [
                "‹c›●‹/› Done. I made the change, and the tests",
                "  still pass.",
            ]),
        ], end: .done("Done")),
        Run(msg: "Working on it", steps: [
            Step(spinner: "Thinking…", seconds: 1.4, commit: []),
            Step(spinner: "Editing…", seconds: 1.6, commit: [
                "‹c›●‹/› That's in now. Try it in the dev server.",
            ]),
        ], end: .done("Done")),
        Run(msg: "Looking into it", steps: [
            Step(spinner: "Reading the code…", seconds: 3, commit: [
                "‹c›●‹/› I looked into it: nothing else needs to",
                "  change for that.",
            ]),
        ], end: .done("Done")),
    ]

    static func webAppAgent() -> SampleAgent {
        let cwd = "~/code/web-app"
        let transcript = [
            header(cwd),
            "",
            "‹k››‹/› ‹b›Add a due-date filter to the task list.‹/›",
            "",
            "‹c›●‹/› I'll add a ‹b›Due this week‹/› filter beside the",
            "  ones the list has.",
            "",
            "  ‹b›Plan‹/›",
            "  1. Add dueWithin() to src/lib/date.ts",
            "  2. Add the filter to TaskFilters.tsx",
            "  3. Cover both with tests",
            "",
            "‹g›●‹/› ‹b›Read‹/› src/components/TaskFilters.tsx ‹k›(84 lines)‹/›",
            "",
            "‹g›●‹/› ‹b›Edit‹/› src/lib/date.ts ‹g›+6‹/›",
            "  ‹k›41‹/› ‹g›+ export function dueWithin(‹/›",
            "  ‹k›42‹/› ‹g›+   task: Task, days: number) {‹/›",
            "  ‹k›43‹/› ‹g›+   if (!task.dueDate) return false‹/›",
            "  ‹k›44‹/› ‹g›+   const end = addDays(today(), days)‹/›",
            "  ‹k›45‹/› ‹g›+   return task.dueDate <= end‹/›",
            "  ‹k›46‹/› ‹g›+ }‹/›",
            "",
            "‹g›●‹/› ‹b›Edit‹/› src/components/TaskFilters.tsx ‹g›+2‹/› ‹r›-1‹/›",
            "  ‹k›27‹/› ‹r›- const names = ['all', 'open', 'done']‹/›",
            "  ‹k›27‹/› ‹g›+ const names = ['all', 'open', 'done',‹/›",
            "  ‹k›28‹/› ‹g›+   'week']‹/›",
            "",
        ]
        let done = "Added the due-date filter"
        let question = SampleAgent.Question(
            kind: "question", msg: "Show the filter on mobile too?",
            header: [
                "‹c›●‹/› The filter works on desktop. The mobile",
                "  layout hides the filter bar. Show it there?",
                "",
            ],
            choices: ["Yes, on both layouts", "Desktop only for now", "I'll decide later"],
            answers: [
                Run(msg: "Adding the filter to mobile", steps: [
                    Step(spinner: "Editing TaskFilters.tsx…", seconds: 1.5, commit: [
                        "‹g›●‹/› ‹b›Edit‹/› src/components/TaskFilters.tsx ‹g›+3‹/› ‹r›-2‹/›",
                    ]),
                    Step(spinner: "Running tests…", seconds: 1.5, commit: [
                        "‹g›●‹/› ‹b›Run‹/› npm test",
                        "  ‹g›✓‹/› 44 passed ‹k›(1.2s)‹/›",
                        "",
                        "‹c›●‹/› Done. ‹b›Due this week‹/› shows on both",
                        "  layouts, and all 44 tests pass.",
                    ]),
                ], end: .done(done)),
                Run(msg: "Wrapping up", steps: [
                    Step(spinner: "Wrapping up…", seconds: 2.5, commit: [
                        "‹c›●‹/› Done. The filter is on desktop; mobile",
                        "  stays as it was. All 44 tests pass.",
                    ]),
                ], end: .done(done)),
                Run(msg: "Wrapping up", steps: [
                    Step(spinner: "Wrapping up…", seconds: 2.5, commit: [
                        "‹c›●‹/› OK. The filter is in on desktop, and the",
                        "  mobile layout is unchanged for now.",
                    ]),
                ], end: .done(done)),
            ])
        let run = Run(msg: "Adding a due-date filter", elapsed: 47, steps: [
            Step(spinner: "Writing tests…", seconds: 2.5, commit: [
                "‹g›●‹/› ‹b›Write‹/› src/lib/date.test.ts ‹g›+16‹/›",
                "  ‹k› 1‹/› ‹g›+ describe('dueWithin', () => {‹/›",
                "  ‹k› 2‹/› ‹g›+   it('keeps tasks due this week', () => {‹/›",
                "  ‹k›  …‹/›",
            ]),
            Step(spinner: "Running tests…", seconds: 2, commit: [
                "‹g›●‹/› ‹b›Run‹/› npm test",
                "  ‹g›✓‹/› 44 passed ‹k›(1.3s)‹/›",
            ]),
        ], end: .ask(question))
        return SampleAgent(cwd: cwd, transcript: transcript, start: .working(run), replies: replies)
    }

    static func apiAgent() -> SampleAgent {
        let cwd = "~/code/api"
        let transcript = [
            header(cwd),
            "",
            "‹k››‹/› ‹b›Add rate limits to the /tasks routes.‹/›",
            "",
            "‹c›●‹/› I'll allow 100 requests a minute per token,",
            "  counted in a new rate_limits table.",
            "",
            "‹g›●‹/› ‹b›Edit‹/› src/routes/tasks.ts ‹g›+14‹/› ‹r›-2‹/›",
            "  ‹k›12‹/› ‹g›+ router.use(rateLimit({ perMinute: 100 }))‹/›",
            "",
            "‹g›●‹/› ‹b›Write‹/› migrations/004_rate_limits.sql ‹g›+7‹/›",
            "  ‹k› 1‹/› ‹g›+ CREATE TABLE rate_limits (‹/›",
            "  ‹k› 2‹/› ‹g›+   token_id   TEXT NOT NULL,‹/›",
            "  ‹k› 3‹/› ‹g›+   minute     INTEGER NOT NULL,‹/›",
            "  ‹k› 4‹/› ‹g›+   count      INTEGER NOT NULL,‹/›",
            "  ‹k› 5‹/› ‹g›+   PRIMARY KEY (token_id, minute)‹/›",
            "  ‹k› 6‹/› ‹g›+ );‹/›",
            "",
        ]
        let allowed = Run(msg: "Running the migration", steps: [
            Step(spinner: "Running npm run db:migrate…", seconds: 1.5, commit: [
                "‹g›●‹/› ‹b›Run‹/› npm run db:migrate",
                "  ‹g›✓‹/› 004_rate_limits.sql ‹k›(12 ms)‹/›",
            ]),
            Step(spinner: "Running tests…", seconds: 1.5, commit: [
                "‹g›●‹/› ‹b›Run‹/› npm test",
                "  ‹g›✓‹/› 31 passed ‹k›(0.9s)‹/›",
                "",
                "‹c›●‹/› Rate limits are on: 100 requests a minute",
                "  per token, then a 429 with Retry-After.",
            ]),
        ], end: .done("Added rate limits"))
        let question = SampleAgent.Question(
            kind: "permission", msg: "Run npm run db:migrate",
            header: [
                "‹y›◆‹/› ‹b›Permission needed‹/›",
                "  The agent wants to run a command:",
                "",
                "    ‹b›npm run db:migrate‹/›",
                "    ‹k›Adds the rate_limits table to the local‹/›",
                "    ‹k›database.‹/›",
                "",
            ],
            choices: ["Allow once", "Allow for this project", "Deny"],
            answers: [allowed, allowed, Run(msg: "Changing the plan", steps: [
                Step(spinner: "Changing the plan…", seconds: 2.5, commit: [
                    "‹c›●‹/› OK, I won't run it. The migration is ready",
                    "  in migrations/ for when you want it.",
                ]),
            ], end: .done("Waiting on the migration"))])
        return SampleAgent(cwd: cwd, transcript: transcript, start: .asking(question), replies: replies)
    }

    static func testsAgent() -> SampleAgent {
        let cwd = "~/code/web-app"
        let transcript = [
            header(cwd),
            "",
            "‹k››‹/› ‹b›The date tests fail around midnight. Fix them?‹/›",
            "",
            "‹c›●‹/› They build dates from the real clock, so near",
            "  midnight \"today\" moves under them. I'll pin the",
            "  clock in the test setup.",
            "",
            "‹g›●‹/› ‹b›Edit‹/› src/lib/date.test.ts ‹g›+3‹/› ‹r›-1‹/›",
            "  ‹k› 4‹/› ‹r›- const now = new Date()‹/›",
            "  ‹k› 4‹/› ‹g›+ const now = new Date('2026-03-02T09:00')‹/›",
            "  ‹k› 5‹/› ‹g›+ beforeEach(() => setClock(now))‹/›",
            "  ‹k› 6‹/› ‹g›+ afterEach(() => resetClock())‹/›",
            "",
            "‹g›●‹/› ‹b›Run‹/› npm test",
            "",
            "  ‹g›✓‹/› src/lib/date.test.ts ‹k›(12 tests)‹/›",
            "  ‹g›✓‹/› src/api/tasks.test.ts ‹k›(12 tests)‹/›",
            "  ‹g›✓‹/› src/components/TaskList.test.tsx ‹k›(18 tests)‹/›",
            "",
            "  ‹b›Tests‹/›  ‹g›42 passed‹/› ‹k›(42)‹/›",
            "  ‹b›Time‹/›   1.18s",
            "",
            "‹c›●‹/› Fixed. The date tests use a fixed clock now and",
            "  pass at any hour.",
            "",
        ]
        return SampleAgent(cwd: cwd, transcript: transcript, start: .done("Fixed the flaky date tests"), replies: replies)
    }

    // MARK: Dev server

    static let devLog = [
        "",
        "‹k›> web-app@0.4.2 dev‹/›",
        "‹k›> devserve --port 5173‹/›",
        "",
        "  ‹g›‹b›devserve‹/› ‹g›v3.1.0‹/›  ‹k›ready in‹/› ‹b›386‹/› ‹k›ms‹/›",
        "",
        "  ‹g›→‹/›  ‹b›Local:‹/›   ‹c›http://localhost:5173/‹/›",
        "  ‹g›→‹/›  ‹k›Network: use --host to expose‹/›",
        "",
        "‹k›10:42:07‹/› ‹c›‹b›[devserve]‹/› page reload ‹k›src/main.tsx‹/›",
        "‹k›10:46:31‹/› ‹c›‹b›[devserve]‹/› ‹g›hmr update‹/› ‹k›/src/lib/date.ts‹/›",
        "‹k›10:46:32‹/› ‹c›‹b›[devserve]‹/› ‹g›hmr update‹/› ‹k›/src/components/TaskFilters.tsx‹/›",
        "‹k›10:51:12‹/› ‹c›‹b›[devserve]‹/› ‹g›hmr update‹/› ‹k›/src/lib/date.test.ts‹/›",
    ]
}
