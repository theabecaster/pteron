#if DEBUG
import RexKit
import SwiftUI

/// `-answerDemo <state>` (testing, screenshots; docs/debug-args.md): Last Answer over the tab on
/// screen, answered from below in the place of the computer's Beacon, so it runs over the sample
/// computer (`-sample web-app/filters`).
struct LastAnswerAtLaunch: ViewModifier {
    @Environment(WindowModel.self) private var appWindow
    @State private var opened = false

    func body(content: Content) -> some View {
        let state = UserDefaults.standard.string(forKey: "answerDemo")
        // Nothing is read without the argument.
        let server = state == nil || opened ? nil : appWindow.current.flatMap { $0.server.synced ? $0.server : nil }
        content.onChange(of: server?.id, initial: true) { _, _ in
            guard let server, let state, let target = appWindow.palette.currentTarget(), let block = target.blockID else { return }
            opened = true
            let place = AnswerPlace(session: target.sessionID, block: block, record: "demo", at: "demo", app: "claude")
            let parts = LastAnswerDemo.parts(state, tab: AllowTab(session: target.sessionID, block: block))
            appWindow.answers.present(server, place, parts, agent: FrontProgram(pid: 4242, name: "claude"))
            if state == "allowing" { appWindow.answers.shown?.allow() }
        }
    }
}

enum LastAnswerDemo {
    @MainActor
    static func parts(_ state: String, tab: AllowTab? = nil) -> LastAnswer.Parts {
        LastAnswer.Parts(
            isAllowed: { state != "ask" && state != "allowing" },
            ask: { _ in state == "failed" ? nil : .success(["text": text, "cut": state == "cut"]) },
            allow: { _, opened in
                if let tab { opened(tab) }
                try? await Task.sleep(for: .seconds(state == "allowing" ? 600 : 2))
                return .allowed(note: nil)
            },
            standing: { _ in state == "moved" ? .moved : .same },
            connection: { 0 })
    }

    static let text = """
    ## Filters stay in the address now

    The filter bar reads its state from the address, so a **shared link opens the same list**. Nothing else on the page changed.

    What I did:

    1. Moved the state out of `FilterBar` into `useFilters()`.
    2. Wrote the chosen filters to the query, in a fixed order:
       - an empty set removes the parameter
       - unknown names are ignored
    3. Added two tests.

    ```ts
    export function useFilters() {
      const [query, setQuery] = useQuery()
      const active = parse(query.get("filter")).filter((name) => KNOWN.includes(name) && !HIDDEN.has(name))

      return { active, toggle: (name: string) => setQuery(write(active, name)) }
    }
    ```

    | File | Lines |
    |---|---|
    | `src/filters/useFilters.ts` | +31 |
    | `src/filters/FilterBar.tsx` | -12 |

    > The back button now steps through filters. If you'd rather keep one step for the page, it is one word in `setQuery`.

    All 48 tests pass. The format is described in [the query guide](https://example.com/guides/query?from=filters), and the page runs at http://localhost:5173/list.

    ![How the bar looks](https://example.com/bar.png)
    """
}
#endif
