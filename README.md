# PRPro

A macOS app that tracks the GitHub pull requests you're involved in, shows their conversations, and
reviews them with your local `claude` CLI.

- Lists your own open pull requests, those requesting your review (by name or through a team), and those
  you've reviewed. It can also list every open pull request in organizations or repositories you follow,
  and any pull request you add by URL.
- Sorts them into Watching, Other and Ignored, like mailboxes. Where a pull request starts is set in
  Settings → Reviews; move it with the toolbar. Merged and closed pull requests go to the Archive.
- Marks pull requests unread when something chosen in Settings → Unread happens, with separate choices for
  Watching and Other. A repository can have its own choices (Settings → Repositories).
- Checks GitHub using personal access tokens kept in the keychain, or optionally your `gh` login (Settings → GitHub).
- Review settings (model, level, limits, a focus for the review command, automatic reviews, and what happens to a
  finished review) apply to all repositories and can be overridden per organization and per repository
  (Settings → Reviews).
- Reviews with Claude Code's `/code-review`, through a small plugin that hands the findings back to the app. Its
  instructions can be changed in Settings → Reviews. Reviews run in a checkout of the pull request's branch: where the branch
  is already checked out, or else a new worktree in the repository's `.worktrees` folder, which goes when the review does.
  They run in a tab in the [herdr](https://herdr.dev) app, where you can talk to Claude, or with `claude -p` in the
  background when herdr isn't open, where Claude can only read. Both use your existing Claude login. Repositories without a
  local clone are cloned into `~/Library/Application Support/PRPro/clones`.
- The draft appears at the end of the conversation, with Claude's text quoted below room for your own words. Post it, or
  send it as a pending review to finish on GitHub.

## Build and run

Requires macOS 15, the Xcode command-line tools, and `claude`; the herdr app is optional.

```
scripts/make-signing-identity.sh   # once, so the keychain keeps trusting the app after rebuilds
./build.sh                         # or: ./build.sh release
open build/PRPro.app
```

`scripts/make-icon.swift` redraws `Resources/AppIcon.icns`.

## Command line

```
build/PRPro.app/Contents/MacOS/PRPro --list
build/PRPro.app/Contents/MacOS/PRPro --review owner/repo#123 --level medium
```

`--review` prints the draft and the payload it would post. It never posts.
