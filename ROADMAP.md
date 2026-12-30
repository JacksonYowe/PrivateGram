# Roadmap

Ideas for the iPhone app, in build order. Written 30 December 2026 from a code audit, an inventory
of everything that depends on Instagram's page, and research into similar apps. The Status section
says what is built; the rest is the original plan. "Check first" marks something that must be tried on a phone before building on it.

Ground rule: change how the page looks and behaves on the phone; never add automated requests,
clicks or polling. Test against saved or made-up pages where possible, not a live account.

## Status, 31 December 2026

**Built:** "+" menu, photo story editor, reel maker with your own music, voice message permission,
the section 1 fixes, expiry date with reminder and `tools/renew.sh`, Following-only feed, reels from
chats playing once, app lock.

**What the look-only test found:**
- The phone website offers "Your story" but accepts **one picture, no video**. So music goes on
  reels, not stories.
- Its own editor has text, drawing and stickers. Its text tool contains @-mention code, so a real tag
  may be possible there. Not tried by posting.
- iPhones load only a chosen video's size until it plays, which left Instagram's uploader waiting
  forever. `UploadViewController.videoFix` gets it past that.

**Built after that:**
- **Mac Follower Insights:** it was on GitHub all along (version 1.3), just missing from this checkout.
  Merged, with unfollowing switched off (`unfollowEnabled`). The installed Mac app has not been
  replaced, so its unfollow button still works until it is.
- **Keeping your place:** Home is set aside in its own web view while you're on another tab, at most
  two at once. This overrides section 4's "no second web view": going back in history always
  reloaded the feed. Dropped when memory runs low or after 30 minutes.
- **Feature check** (section 5): 13 checks, `Sources/Health.swift`.
- **Hiding suggested posts and ads:** about two thirds of posts seen in testing were suggestions.
  Hidden posts must keep 1px of height, or Instagram's list stops drawing further down. No ad was
  ever seen in testing, so the "Sponsored" rule is untested.

## Top priority: post like the real app

Goal: stories, music, posts, Reels and voice messages without leaving PrivateGram.

**How it works.** Make the story natively on the phone, then hand the finished file to Instagram's
own upload page. The person taps Instagram's real buttons; the app never taps or posts for them.

### Step 0. Test before building (decides everything below)

A throwaway Debug screen: a second web view on the same login, with an ordinary iPhone Safari user
agent and without the Mac disguise, tracker blocking still on. It is the same switch Safari makes
with "Request Desktop Website". Look only; post nothing. Record:

1. Does "Your story" / "+" appear, or the "get the app" wall?
2. Does its file button accept video, or only photos? (Reports conflict.)
3. Which tools come after choosing a file (Close Friends, text, mentions)?

Stop if Instagram shows a security check.

### Step 1. "+" button and create menu

Native menu: Story, Post, Reel. Post and Reel open the uploader the desktop site already has.
Story opens the story screen from Step 0, full screen, and closes back to where you were.

### Step 2. Story composer

- 1080 x 1920 canvas: camera or photo library, pinch and drag, text styles, emoji, drawing
  (PencilKit), filters (Core Image).
- Export with AVFoundation: H.264 and AAC, up to 60 seconds. Photos without music stay JPEG.
- Hand-over: `webView(_:runOpenPanelWith:initiatedByFrame:)` (iOS 18.4+, confirmed in the SDK)
  returns the finished file when the person taps Instagram's upload button. On older iOS, save to
  Photos and pick it by hand.
- Delete the temporary file afterwards. Strip location from photos and videos.

### Step 3. Music

- Songs come from Files: your own audio or royalty-free tracks. Pick the part to use, set the
  volume, fade in and out. A photo plus a song becomes a 15 second video.
- An optional song label with title and artist, drawn into the picture.
- If the story page refuses video, stories get no music, but the same editor can still make a Reel
  with music, because the desktop site takes video there.

Honest limits:
- Not Instagram's music library, and the label can't be tapped. No website route to either was found.
- Apple Music and Spotify songs can't be used (copy protection and their terms).
- Instagram may mute or block a video if it recognises a commercial song.

### Step 4. Voice messages

The desktop site is reported to support recording these, but the app refuses the microphone every
time (`requestMediaCapturePermissionFor`). Allow it only on Instagram's own page inside an open
chat, ask each time, and never allow the camera with it. Update the README's promise to match. Try calls
only after this works; the tracker blocker may stop them.

### Optional: the real app for library music

Only for people who also keep Instagram installed: save the story to Photos and open Instagram,
then add the tappable song there. Off by default, because that app tracks you.

### Not doing

- Unofficial Instagram logins or upload tools: they pose as Meta's app and put the account at risk.
- Meta's publishing API: needs a professional account, which generally can't be private, and has no
  library music.
- Interactive polls, questions and links: no website support found, and drawn ones wouldn't work.

## 1. Fix things that do the wrong thing

| Problem | Where | Fix |
| --- | --- | --- |
| Double-tapping an already-liked reel can like something else | `Skin.swift` `likeCurrentReel`, `\|\| svgs[0]` | Remove the fallback. Only accept a Like button inside the reel on screen, and show the heart only if one was pressed. |
| Old messages alert twice; badge clears by itself | `Skin.badgeJS`, `Alerts.update` | Believe an increase at once. Believe a drop to zero only after it holds for three reads a few seconds apart. |
| First unread count after launch can be dropped | `Skin.swift` `scan` posts badges before nav | Keep the latest counts natively and apply them when sign-in is recognised. |
| Background check reads once, at 12 seconds | `BackgroundCheck.Checker` | Read every 2 seconds until the answer is stable, stop by 22 seconds, and honour an early cancel. Check first: does the page draw with no window? |
| Tab bar can vanish and stay gone | `handleSkinMessage`, 1.2 s delay | Cancel the pending hide when the bar is found again. |
| Leaving the app twice within 25 s cuts instant alerts short | `SceneDelegate` grace timer | Cancel the old timer in `endGrace`. |
| Offline taps do nothing | `didFailProvisionalNavigation` | Short "Can't reach Instagram" banner when there is a page to go back to. |
| VoiceOver can't tell the selected tab or unread count | `SkinTabBar` | `.selected` trait, unread count as the value, and a "New post" action on Home. |
| README says the app makes no requests of its own | `README.md` | Name the two exceptions: search avatars and background checks. |

Done when: each fix has a test page or a unit test that fails before and passes after.

## 2. Recover the Mac's Follower Insights source

The installed Mac app has this feature but its source is in neither checkout, so the next Mac
rebuild would delete it. Restore `MacSources/Insights.swift` and its edits from the November 2026
session log, build, compare with the installed app, then commit. Keep unfollowing switched off.

## 3. Painless weekly renewal

A free Apple account signs the app for 7 days.

- In the app: read the expiry date from `embedded.mobileprovision`, show it in the Privacy panel,
  and schedule a local notification two days before.
- On the Mac: one `tools/renew.sh` that builds Release, checks the new expiry date really moved,
  installs, and retries dropped connections. It must keep Xcode's real error message.
- Only then try running it on a schedule. An earlier scheduled job for another app mostly failed
  at "couldn't get a profile from Apple" and threw away the reason, so find that reason first.

## 4. Keep your place, use less battery

- Every tab tap reloads the whole site. If the tab's page is already in `backForwardList`, use
  `webView.go(to:)`; otherwise load as now. Check first: does it bring back the scroll position?
  If not, drop this idea rather than keep a second web view, which costs far more memory.
- `scan` runs every second and up to four times a second while scrolling, reading every button on
  every screen. Run the "View archive" relabel only on your own profile, slow the fallback to 4 s,
  and stop while the page is hidden. Measure CPU before and after in Instruments.

## 5. Tell me when something breaks

About 45 details depend on Instagram's page, and only a handful report a failure.

- Give each feature a small check (unread count, activity dot, Like, Share, Share profile, inbox
  list, search), run only on the screen where it should exist.
- Three misses in a row marks it broken; one success clears it. Failures stay on the phone.
- Privacy panel gets a "Working / Not working" list, plus a dot when something new breaks.
- Also warn if Instagram is not in English, because most of these checks read English labels.

## 6. A calmer feed

- **Following feed:** a "Following only" switch that opens Home at `/?variant=following`. Check
  first: does it still load, and does it already leave out suggested posts? Another project hit a
  loading loop on this address, so fall back to normal Home if it doesn't settle in 8 seconds.
- **Reels from chats play once:** a reel opened from a chat gets a back arrow to that chat and
  doesn't scroll on to more reels. Remember the chat path in `Skin.swift`, lock the reels scroller.
- **Hide suggested posts and ads:** last, because it needs text matching and will break most often.
  Must be covered by the check in section 5.

## 7. App lock

Optional Face ID with the phone passcode as backup (`.deviceOwnerAuthentication`), asked for after
a chosen time away. Reuse the existing app-switcher cover and keep it up until unlocked. Needs
`NSFaceIDUsageDescription`. It hides the screen; it doesn't encrypt the stored login.

## Later, if wanted

- `privategram://` links plus a Shortcut, so Instagram links from other apps open here.
- Home or lock screen widget showing the last known unread count.

### Parked: the real Instagram app running at home

Not now (30 December 2026). An idea only; nothing below has been tested.

- **Why:** the only route found to Instagram's music library, real @ mentions, polls and link
  stickers, without Meta's app on the main phone.
- **How:** Instagram runs on a phone at home. PrivateGram sends it the photo or video over a private
  VPN, then shows its screen so the person can finish and post the story themselves.
- **Virtual phone on a server:** possible, but Instagram may spot it as fake, the app may not run
  well on a PC processor, and it could be slow. Never disguise it as a real phone.
- **Real Android phone plugged into the server:** the better version if this is picked up again.
- **iPad:** can't be remote-controlled well enough by another app. Fine used by hand: AirDrop the
  story to it and post from there. A "Send to iPad" button in the story composer would help.
- **Costs:** a new login on the account, some delay, sound needs streaming too, and it stops when the
  home internet does.
- **Look at it again if:** the website story test (Step 0) fails, or music and mentions are missed
  often enough to be worth it.

## Decided against

- Follow, like, unfollow or message automation, and more frequent checking: risks the account.
- Hidden story views, read-receipt blocking, deleted-message logs: tampers with Instagram's
  requests and overrides what other people chose.
- Instant push: Apple doesn't allow it on a free account.
- "Open in Instagram" buttons everywhere: they need Meta's app installed, which this app exists to
  avoid. The one optional exception is library music, above.

## Who builds what

Most sections edit `Skin.swift` and `BrowserViewController.swift`, so build them one at a time.

| Work | Model |
| --- | --- |
| Lists, docs, log digging (2, README) | Haiku |
| Clearly specified changes (1, 3, 7) | Sonnet |
| Story composer, music editor and create menu (posting steps 1 to 3) | Sonnet |
| Judgement calls and anything on the live page (posting steps 0 and 4; sections 4, 5, 6) | Opus |
| Review of every change before it is committed | Opus |
