# swift-nio-ssh, with our changes

Upstream: https://github.com/apple/swift-nio-ssh, tag `0.15.5`, commit
`e5c5ca7f3a57d8a5361e8c773c9ef98d8db3ca7e`, Apache-2.0 (`LICENSE.txt`). Here are its `NIOSSH` target
and that target's tests, with the patches in `patches/` applied in order. `Package.swift` and this file
are ours; the examples and the benchmarks are left out.

| Patch | From | Upstream commit | Why | Goes when |
|---|---|---|---|---|
| `0001-hold-messages-during-rekey` | [#273](https://github.com/apple/swift-nio-ssh/pull/273), open | `f1a781868902ba5e6e292a54b3d987d0872b2d14` | Without it, new keys during output end the connection | it is merged |
| `0002-mlkem768x25519` | [#235](https://github.com/apple/swift-nio-ssh/pull/235), open | `6baa1197336d3aa28ff986e79494c62e8fd1bc19` | A key exchange that a recording made today doesn't give away later (iOS 26 and later) | it is merged |
| `0003-direct-streamlocal-channel` | ours, with a test | not offered yet | A channel to a Unix socket: Rex listens on one | upstream has the channel type |
| `0004-window-size-setting` | ours, with tests | not offered yet | A smaller window, so that a pane's flood doesn't hold up a key | upstream has a setting |
| `0005-bound-waiting-reads` | ours, with a test | not offered yet | The window counts bytes and not messages: a computer could fill the memory with empty ones | upstream bounds them |
| `0006-bound-close` | ours, with tests | not offered yet | A channel whose close the computer never answered stayed until the connection's end | upstream bounds the wait |
| `0007-bound-reads-of-changing-type` | ours, with tests | not offered yet | Tiny messages of alternating types never join (0005), so they could still fill the memory | upstream bounds them |
| `0008-change-notices` | ours | never offered | The licence asks for a notice in each changed file (Apache-2.0 §4b) | the patches do |

`scripts/check-nio-ssh.sh` takes upstream at that commit, applies the patches and compares the result
with this folder: run it after any change here. `scripts/check-nio-ssh.sh --news` lists newer
releases, security advisories and patches that upstream has merged; a weekly job runs it
(`.github/workflows/ssh-library.yml`).

To move to a newer release: put the new tag and commit here and in the script, apply the patches to
the new files (drop the ones upstream has), run its tests (`swift test --package-path Packages/NIOSSH`),
the ones of `Packages/RexSSH`, and `scripts/ssh-check.sh`. A package target that is new goes into
`scripts/release.xcconfig`.

Keep `0008-change-notices` last. A patch that changes another file of theirs adds its line there: the
check fails without it.
