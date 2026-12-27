#if DEBUG
import Foundation
import RexKit

/// `-changesDemo <steps>` (testing, screenshots): every terminal pane has Changes, answered from
/// the replies below in the place of the computer's Beacon, so it runs over the sample computer
/// (`-sample web-app/filters`). The steps run on the pane in front, separated by `;`:
/// - `open`: the sheet with its list; `branch`: the other comparison;
/// - `file:<n>`: the list's n-th file (from 0); `close`: back to the list;
/// - `select:<from>-<to>`: those lines of the diff; `write:<text>`: the comment's text; `done`: add it;
/// - `edited`: from now on the files' lines are other ones; `add`: the button at the bottom.
@MainActor
enum ChangesDemo {
    nonisolated static var isOn: Bool { UserDefaults.standard.string(forKey: "changesDemo") != nil }
    private static var ran = false
    private static var isEdited = false
    /// The agent in every pane.
    nonisolated static let agent = AgentInstance(pid: 4242, name: "agent")

    static func run(on host: TerminalHost) {
        guard !ran, let script = UserDefaults.standard.string(forKey: "changesDemo"), let changes = host.changes else { return }
        ran = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            for step in script.split(separator: ";").map(String.init) {
                await perform(step, changes)
                try? await Task.sleep(for: .seconds(1))
            }
            NSLog("CHANGES_DEMO end")
        }
    }

    private static func perform(_ step: String, _ changes: PaneChanges) async {
        let (verb, arg) = step.firstIndex(of: ":").map { (String(step[..<$0]), String(step[step.index(after: $0)...])) } ?? (step, "")
        switch verb {
        case "open": NSLog("CHANGES_DEMO open %@", "\(changes.open())")
        case "branch": changes.model?.choose(.branch)
        case "file": if let n = Int(arg), let files = changes.model?.list?.files, files.indices.contains(n) { changes.model?.open(files[n]) }
        case "close": changes.model?.closeFile()
        case "select":
            let ends = arg.split(separator: "-").compactMap { Int($0) }
            if let first = ends.first, let last = ends.last { changes.model?.select(first...max(first, last)) }
        case "write": changes.model?.write(arg)
        case "done": changes.model?.finishComment()
        case "edited": isEdited = true
        case "add": changes.model?.handOver()
        default: NSLog("CHANGES_DEMO unknown step %@", step)
        }
    }

    // MARK: Replies, as the wire format has them (docs/changes.md)

    static func answer(_ action: String, _ args: JSONObject) async -> Result<JSONObject, HelperFailure> {
        switch action {
        case ChangeList.action:
            var o = JSONCodec.decode(list) ?? [:]
            o["scope"] = args["scope"]
            return .success(o)
        case FileDiff.action:
            let path = args.str("path") ?? ""
            let row = (JSONCodec.decode(list)?["files"] as? [Any] ?? []).lazy.compactMap { $0 as? JSONObject }.first { $0.str("path") == path }
            guard var o = row else { return .failure(HelperFailure(code: "gone", message: "")) }
            let patch = patches[path] ?? ""
            o["patch"] = isEdited ? patch.replacingOccurrences(of: "active", with: "chosen") : patch
            o["stamp"] = "demo-\(isEdited)-\(path)"
            (o["truncated"], o["inexact"]) = (false, false)
            return .success(o)
        default:
            return .failure(HelperFailure(code: "not_supported", message: ""))
        }
    }

    private static let list = #"""
    {"root":"/Users/sam/web-app","branch":"filters","base":{"name":"main"},"scope":"uncommitted","comparison":"demo","list":"demo",
     "files":[
      {"path":"public/logo.png","kind":"modified","binary":true,"added":null,"removed":null},
      {"path":"scripts/check.sh","kind":"modified","added":0,"removed":0,"old_mode":"100644","new_mode":"100755"},
      {"path":"src/filters/FilterBar.tsx","kind":"modified","added":11,"removed":4},
      {"path":"src/filters/useFilters.ts","kind":"new","added":9,"removed":0},
      {"path":"src/lib/query.ts","old_path":"src/query.ts","kind":"renamed","added":1,"removed":1},
      {"path":"src/old/Dropdown.tsx","kind":"deleted","added":0,"removed":3}],
     "total":6,"added":21,"removed":8,"next":null,"truncated":false,"untracked":true,"submodules":[]}
    """#

    private static let patches = [
        "src/filters/FilterBar.tsx": """
        @@ -1,12 +1,16 @@ import { useState } from "react"
         import { Chip } from "../ui/Chip"
        -import { useState } from "react"
        +import { useFilters } from "./useFilters"
        +import type { Filter } from "../types"
         
        -export function FilterBar() {
        -  const [active, setActive] = useState<string[]>([])
        +export function FilterBar({ filters }: { filters: Filter[] }) {
        +  const { active, toggle, clear } = useFilters()
        +  const shown = filters.filter((f) => f.count > 0 || active.includes(f.id)).sort((a, b) => b.count - a.count)
         
           return (
             <div className="filter-bar" role="toolbar">
        -      {FILTERS.map((f) => <Chip key={f} label={f} />)}
        +      {shown.map((f) => (
        +        <Chip key={f.id} label={f.label} on={active.includes(f.id)} onClick={() => toggle(f.id)} />
        +      ))}
        +      {active.length > 0 && <button onClick={clear}>Clear</button>}
             </div>
           )
         }
        @@ -30,3 +34,4 @@ export function FilterCount({ n }: { n: number }) {
           if (n === 0) return null
        +  // 0 is hidden above
           return <span className="count">{n}</span>
         }

        """,
        "src/filters/useFilters.ts": """
        @@ -0,0 +1,9 @@
        +import { useState } from "react"
        +
        +export function useFilters() {
        +  const [active, setActive] = useState<string[]>([])
        +  const toggle = (id: string) =>
        +    setActive((now) => (now.includes(id) ? now.filter((x) => x !== id) : [...now, id]))
        +
        +  return { active, toggle, clear: () => setActive([]) }
        +}

        """,
        "src/lib/query.ts": """
        @@ -1,3 +1,3 @@
        -export const pageSize = 20
        +export const pageSize = 50
         
         export type Query = { text: string; tags: string[] }

        """,
        "src/old/Dropdown.tsx": """
        @@ -1,3 +0,0 @@
        -export function Dropdown() {
        -  return null
        -}

        """,
    ]
}
#endif
