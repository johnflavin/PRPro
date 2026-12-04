# PRPro

A macOS app that tracks the GitHub pull requests you're involved in, shows their conversations, and
reviews them with your local `claude` CLI.

- Lists your own open pull requests, those requesting your review (by name or through a team), and those
  you've reviewed. It can also list every open pull request in organizations or repositories you follow,
  and any pull request you add by URL.
- Sorts them into Watching, Other and Ignored, like mailboxes. Where a pull request starts is set in
  Settings → Reviews; move it with the toolbar. Merged and closed pull requests go to the Archive.
- Marks pull requests with new activity from others as unread.
- Checks GitHub using personal access tokens kept in the keychain, or optionally your `gh` login (Settings → GitHub).
- Review settings (model, limits, instructions, automatic reviews, and what happens to a finished review)
  apply to all repositories and can be overridden per organization and per repository (Settings → Reviews).
- Runs reviews with `claude -p`, using your existing Claude login (subscription, not API billing).
- Discuss a draft with the Claude session that wrote it, in the app or in a terminal. Claude can revise the
  draft either way; in a terminal it does so by editing the draft's `draft.json`, which the app watches.
- Reviews in a temporary worktree of your existing local clone; repositories without one are cloned
  into `~/Library/Application Support/PRPro/clones`.
- The agent can only read the checkout. The PR's own `.claude` settings, hooks, and MCP servers are ignored.
- Review instructions come from a scope preset (what to look for) and a voice preset (how to write).
  Any preset can be duplicated and edited.

## Build and run

Requires macOS 15, the Xcode command-line tools, and `claude`.

```
scripts/make-signing-identity.sh   # once, so the keychain keeps trusting the app after rebuilds
./build.sh                         # or: ./build.sh release
open build/PRPro.app
```

## Command line

```
build/PRPro.app/Contents/MacOS/PRPro --list
build/PRPro.app/Contents/MacOS/PRPro --review owner/repo#123 --model sonnet
```

`--review` prints the draft and the payload it would post. It never posts.
