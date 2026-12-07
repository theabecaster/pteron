import Foundation

/// What the sample computer holds when it starts: three sessions of a made-up TypeScript
/// project, written for the sample. Programs are made when a pane is first read, and their
/// screens when first shown.
///
/// - `web-app`: `filters` (an agent at work, which asks a question once it is watched), `dev`
///   (a dev server's log beside a shell) and `tests` (an agent that is done);
/// - `api`: `auth` (an agent that needs permission) and `shell`;
/// - `notes`: one shell.
///
/// Every line it writes keeps to `width` cells, so nothing wraps in a pane of the folded Duo
/// or in half of an iPad beside the sidebar.
@MainActor
enum SampleContent {
    /// The widest any authored line may be, in cells. `SampleProgramTests` checks them all.
    nonisolated static let width = 42

    enum Pane {
        case shell(opening: [String])
        case agent(@MainActor () -> SampleAgent)
        case log(process: String, title: String, lines: [String])
    }

    struct Tab {
        var label: String
        var panes: [Pane]
        /// Two panes are split `horizontal` (side by side) at this ratio. Even, so each half
        /// keeps a legible grid on an iPad beside the sidebar (`SplitGeometry.legible`).
        var ratio = 0.5
    }

    struct Session {
        var label: String
        var cwd: String
        var tabs: [Tab]
    }

    static let sessions: [Session] = [
        Session(label: "web-app", cwd: "~/code/web-app", tabs: [
            Tab(label: "filters", panes: [.agent(webAppAgent)]),
            Tab(label: "dev", panes: [.log(process: "node", title: "npm run dev", lines: devLog),
                                      .shell(opening: ["git log", "git status"])]),
            Tab(label: "tests", panes: [.agent(testsAgent)]),
        ]),
        Session(label: "api", cwd: "~/code/api", tabs: [
            Tab(label: "auth", panes: [.agent(apiAgent)]),
            Tab(label: "shell", panes: [.shell(opening: ["git log", "npm test"])]),
        ]),
        Session(label: "notes", cwd: "~/notes", tabs: [
            Tab(label: "shell", panes: [.shell(opening: ["ls", "cat todo.md"])]),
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
                "‹c›●‹/› Done. I made the change, and the",
                "  tests still pass.",
            ]),
        ], end: .done("Done")),
        Run(msg: "Working on it", steps: [
            Step(spinner: "Thinking…", seconds: 1.4, commit: []),
            Step(spinner: "Editing…", seconds: 1.6, commit: [
                "‹c›●‹/› That's in now. Try it in the dev",
                "  server.",
            ]),
        ], end: .done("Done")),
        Run(msg: "Looking into it", steps: [
            Step(spinner: "Reading the code…", seconds: 3, commit: [
                "‹c›●‹/› I looked into it: nothing else",
                "  needs to change for that.",
            ]),
        ], end: .done("Done")),
    ]

    static func webAppAgent() -> SampleAgent {
        let cwd = "~/code/web-app"
        let transcript = [
            header(cwd),
            "",
            "‹k››‹/› ‹b›Add a due-date filter to the task‹/›",
            "  ‹b›list.‹/›",
            "",
            "‹c›●‹/› I'll add a ‹b›Due this week‹/› filter beside",
            "  the ones the list has.",
            "",
            "  ‹b›Plan‹/›",
            "  1. Add dueWithin() to lib/date.ts",
            "  2. Add the filter to TaskFilters.tsx",
            "  3. Cover both with tests",
            "",
            "‹g›●‹/› ‹b›Read‹/› TaskFilters.tsx ‹k›(84 lines)‹/›",
            "",
            "‹g›●‹/› ‹b›Edit‹/› src/lib/date.ts ‹g›+6‹/›",
            "  ‹k›41‹/› ‹g›+ export function dueWithin(‹/›",
            "  ‹k›42‹/› ‹g›+   task: Task, days: number) {‹/›",
            "  ‹k›43‹/› ‹g›+   if (!task.dueDate) return‹/›",
            "  ‹k›44‹/› ‹g›+     false‹/›",
            "  ‹k›45‹/› ‹g›+   const end = addDays(today(),‹/›",
            "  ‹k›46‹/› ‹g›+     days)‹/›",
            "  ‹k›47‹/› ‹g›+   return task.dueDate <= end‹/›",
            "  ‹k›48‹/› ‹g›+ }‹/›",
            "",
            "‹g›●‹/› ‹b›Edit‹/› TaskFilters.tsx ‹g›+2‹/› ‹r›-1‹/›",
            "  ‹k›27‹/› ‹r›- const names = ['all', 'open',‹/›",
            "  ‹k›  ‹/› ‹r›-   'done']‹/›",
            "  ‹k›27‹/› ‹g›+ const names = ['all', 'open',‹/›",
            "  ‹k›28‹/› ‹g›+   'done', 'week']‹/›",
            "",
        ]
        let done = "Added the due-date filter"
        let question = SampleAgent.Question(
            kind: "question", msg: "Show the filter on mobile too?",
            header: [
                "‹c›●‹/› The filter works on desktop. The",
                "  mobile layout hides the filter bar.",
                "  Show it there?",
                "",
            ],
            choices: ["Yes, on both layouts", "Desktop only for now", "I'll decide later"],
            answers: [
                Run(msg: "Adding the filter to mobile", steps: [
                    Step(spinner: "Editing the filter…", seconds: 1.5, commit: [
                        "‹g›●‹/› ‹b›Edit‹/› TaskFilters.tsx ‹g›+3‹/› ‹r›-2‹/›",
                    ]),
                    Step(spinner: "Running tests…", seconds: 1.5, commit: [
                        "‹g›●‹/› ‹b›Run‹/› npm test",
                        "  ‹g›✓‹/› 44 passed ‹k›(1.2s)‹/›",
                        "",
                        "‹c›●‹/› Done. ‹b›Due this week‹/› shows on",
                        "  both layouts, and all 44 tests pass.",
                    ]),
                ], end: .done(done)),
                Run(msg: "Wrapping up", steps: [
                    Step(spinner: "Wrapping up…", seconds: 2.5, commit: [
                        "‹c›●‹/› Done. The filter is on desktop;",
                        "  mobile stays as it was. All 44 tests",
                        "  pass.",
                    ]),
                ], end: .done(done)),
                Run(msg: "Wrapping up", steps: [
                    Step(spinner: "Wrapping up…", seconds: 2.5, commit: [
                        "‹c›●‹/› OK. The filter is in on desktop,",
                        "  and the mobile layout is unchanged",
                        "  for now.",
                    ]),
                ], end: .done(done)),
            ])
        let run = Run(msg: "Adding a due-date filter", elapsed: 47, steps: [
            Step(spinner: "Writing tests…", seconds: 2.5, commit: [
                "‹g›●‹/› ‹b›Write‹/› src/lib/date.test.ts ‹g›+16‹/›",
                "  ‹k› 1‹/› ‹g›+ describe('dueWithin', () => {‹/›",
                "  ‹k› 2‹/› ‹g›+   it('keeps this week', () => {‹/›",
                "  ‹k›  …‹/›",
            ]),
            Step(spinner: "Running tests…", seconds: 2, commit: [
                "‹g›●‹/› ‹b›Run‹/› npm test",
                "  ‹g›✓‹/› 44 passed ‹k›(1.3s)‹/›",
            ]),
        ], end: .ask(question))
        return SampleAgent(cwd: cwd, title: "Due-date filter", transcript: transcript, start: .working(run), replies: replies)
    }

    static func apiAgent() -> SampleAgent {
        let cwd = "~/code/api"
        let transcript = [
            header(cwd),
            "",
            "‹k››‹/› ‹b›Make API tokens expire after 30‹/›",
            "  ‹b›days.‹/›",
            "",
            "‹c›●‹/› I'll give each token an expiry date,",
            "  and answer 401 once it has passed.",
            "",
            "‹g›●‹/› ‹b›Edit‹/› src/auth.ts ‹g›+5‹/›",
            "  ‹k›18‹/› ‹g›+ if (token.expiresAt < now()) {‹/›",
            "  ‹k›19‹/› ‹g›+   return res.status(401)‹/›",
            "  ‹k›20‹/› ‹g›+     .json({ error: 'expired' })‹/›",
            "  ‹k›21‹/› ‹g›+ }‹/›",
            "",
            "‹g›●‹/› ‹b›Write‹/› migrations/004_expiry.sql ‹g›+4‹/›",
            "  ‹k›1‹/› ‹g›+ ALTER TABLE tokens‹/›",
            "  ‹k›2‹/› ‹g›+   ADD COLUMN expires_at INTEGER;‹/›",
            "  ‹k›3‹/› ‹g›+ UPDATE tokens SET expires_at =‹/›",
            "  ‹k›4‹/› ‹g›+   created_at + 30 * 86400;‹/›",
            "",
        ]
        let done = "Tokens expire after 30 days"
        let allowed = Run(msg: "Running the migration", steps: [
            Step(spinner: "Migrating…", seconds: 1.5, commit: [
                "‹g›●‹/› ‹b›Run‹/› npm run db:migrate",
                "  ‹g›✓‹/› 004_expiry.sql ‹k›(9 ms)‹/›",
            ]),
            Step(spinner: "Running tests…", seconds: 1.5, commit: [
                "‹g›●‹/› ‹b›Run‹/› npm test",
                "  ‹g›✓‹/› 33 passed ‹k›(0.9s)‹/›",
                "",
                "‹c›●‹/› Tokens now expire after 30 days. An",
                "  expired one gets a 401 with",
                "  ‹b›error: 'expired'‹/›.",
            ]),
        ], end: .done(done))
        let question = SampleAgent.Question(
            kind: "permission", msg: "Run npm run db:migrate",
            header: [
                "‹y›◆‹/› ‹b›Permission needed‹/›",
                "  The agent wants to run a command:",
                "",
                "    ‹b›npm run db:migrate‹/›",
                "    ‹k›Adds expires_at to the tokens‹/›",
                "    ‹k›table in the local database.‹/›",
                "",
            ],
            choices: ["Allow once", "Allow for this project", "Deny"],
            answers: [allowed, allowed, Run(msg: "Changing the plan", steps: [
                Step(spinner: "Changing the plan…", seconds: 2.5, commit: [
                    "‹c›●‹/› OK, I won't run it. The migration",
                    "  is ready in migrations/ for when you",
                    "  want it.",
                ]),
            ], end: .done("Waiting on the migration"))])
        return SampleAgent(cwd: cwd, title: "Token expiry", transcript: transcript, start: .asking(question), replies: replies)
    }

    static func testsAgent() -> SampleAgent {
        let cwd = "~/code/web-app"
        let transcript = [
            header(cwd),
            "",
            "‹k››‹/› ‹b›The date tests fail around‹/›",
            "  ‹b›midnight. Fix them?‹/›",
            "",
            "‹g›●‹/› ‹b›Run‹/› TZ=UTC npm test -- date",
            "  ‹r›✗‹/› dueWithin › keeps this week",
            "    ‹g›Expected: true‹/›",
            "    ‹r›Received: false‹/›",
            "  ‹k›at src/lib/date.test.ts:14‹/›",
            "",
            "‹c›●‹/› They build dates from the real clock,",
            "  so near midnight \"today\" moves under",
            "  them. I'll pin the clock in the setup.",
            "",
            "‹g›●‹/› ‹b›Edit‹/› src/lib/date.test.ts ‹g›+3‹/› ‹r›-1‹/›",
            "  ‹k›4‹/› ‹r›- const now = new Date()‹/›",
            "  ‹k›4‹/› ‹g›+ const now = new Date(‹/›",
            "  ‹k› ‹/› ‹g›+   '2026-03-02T09:00')‹/›",
            "  ‹k›5‹/› ‹g›+ beforeEach(() => setClock(now))‹/›",
            "  ‹k›6‹/› ‹g›+ afterEach(() => resetClock())‹/›",
            "",
            "‹g›●‹/› ‹b›Run‹/› npm test",
            "",
        ] + testRun(SampleFiles.webAppTests, duration: "1.18s").map { "  " + $0 } + [
            "",
            "‹c›●‹/› Fixed. The date tests use a fixed",
            "  clock now and pass at any hour.",
            "",
        ]
        return SampleAgent(cwd: cwd, title: "Flaky date tests", transcript: transcript,
                           start: .done("Fixed the flaky date tests"), replies: replies)
    }

    /// A test run's report: each file with its count, then the totals.
    nonisolated static func testRun(_ files: [(path: String, tests: Int)], duration: String) -> [String] {
        let total = files.reduce(0) { $0 + $1.tests }
        return files.map { "‹g›✓‹/› \($0.path) ‹k›(\($0.tests))‹/›" } + [
            "",
            "‹b›Test Files‹/›  ‹g›\(files.count) passed‹/› ‹k›(\(files.count))‹/›",
            "‹b›     Tests‹/›  ‹g›\(total) passed‹/› ‹k›(\(total))‹/›",
            "‹b›  Duration‹/›  \(duration)",
        ]
    }

    // MARK: Dev server

    /// A request as the dev server logs it: time, method, path, status (colored by class) and
    /// how long it took.
    nonisolated static func request(_ time: String, _ method: String, _ path: String, _ status: Int, ms: Int) -> String {
        let color = switch status {
        case 200..<300: "g"
        case 300..<400: "c"
        case 400..<500: "y"
        default: "r"
        }
        let m = method.padding(toLength: 7, withPad: " ", startingAt: 0)
        let p = path.padding(toLength: 14, withPad: " ", startingAt: 0)
        let t = String(repeating: " ", count: max(0, 3 - String(ms).count)) + "\(ms)"
        return "‹k›\(time)‹/› ‹b›\(m)‹/›\(p) ‹\(color)›\(status)‹/› ‹k›\(t)ms‹/›"
    }

    /// A hot update of `file`, as the dev server logs it.
    nonisolated static func hmr(_ time: String, _ file: String, reload: Bool = false) -> String {
        "‹k›\(time)‹/› ‹c›‹b›[hmr]‹/› \(reload ? "page reload" : "‹g›update‹/›") ‹k›\(file)‹/›"
    }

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
        hmr("10:42:07", "main.tsx", reload: true),
        request("10:42:08", "GET", "/", 200, ms: 4),
        request("10:42:09", "GET", "/api/me", 200, ms: 18),
        request("10:42:09", "GET", "/api/tasks", 200, ms: 42),
        request("10:42:09", "GET", "/api/tags", 304, ms: 3),
        request("10:42:10", "GET", "/favicon.ico", 404, ms: 1),
        request("10:44:52", "POST", "/api/tasks", 201, ms: 37),
        request("10:45:03", "PATCH", "/api/tasks/42", 200, ms: 22),
        hmr("10:46:31", "lib/date.ts"),
        hmr("10:46:32", "TaskFilters.tsx"),
        request("10:46:33", "GET", "/api/tasks", 200, ms: 39),
        "‹k›10:47:55‹/› ‹y›‹b›warn‹/› ‹y›Each child in a list needs‹/›",
        "         ‹y›a unique \"key\" prop.‹/›",
        "         ‹k›at TaskFilters.tsx:31‹/›",
        hmr("10:48:20", "TaskFilters.tsx"),
        request("10:48:21", "GET", "/api/tasks", 200, ms: 35),
        request("10:49:02", "PATCH", "/api/tasks/17", 200, ms: 19),
        request("10:49:40", "DELETE", "/api/tasks/9", 204, ms: 15),
        hmr("10:51:12", "TaskList.tsx"),
        request("10:51:13", "GET", "/api/tasks", 200, ms: 38),
        "‹k›10:52:30‹/› ‹g›✓‹/› types checked ‹k›(0 errors)‹/›",
    ]
}
