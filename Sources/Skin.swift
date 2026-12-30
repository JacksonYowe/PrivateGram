import UIKit
import WebKit

/// The bridge between the native Instagram-style chrome and Instagram's website.
/// Its script runs in a private JavaScript "world": it can read and click the page, but
/// Instagram's own code cannot see its variables or call it, and it never changes the page.
enum Skin {

    static let world = WKContentWorld.world(name: "privategram-skin")
    static let messageName = "skin"

    enum Tab: Int, CaseIterable {
        case home, reels, messages, search, profile
    }

    /// Which native tab a website path belongs to (nil = leave selection as is).
    /// True if `path` is `section` or anything inside it ("/reels" matches "/reels/x", not "/reelsfan/").
    static func path(_ path: String, isIn section: String) -> Bool {
        let p = path.lowercased(), s = section.lowercased()
        return p == s || p.hasPrefix(s.hasSuffix("/") ? s : s + "/")
    }

    static func isReels(_ path: String) -> Bool { Skin.path(path, isIn: "/reels") || Skin.path(path, isIn: "/reel") }

    static func tab(for path: String, profilePath: String?) -> Tab? {
        if path == "/" || path.isEmpty { return .home }
        if isReels(path) { return .reels }
        if Skin.path(path, isIn: "/direct") { return .messages }
        if Skin.path(path, isIn: "/explore") { return .search }
        if let profilePath {
            let p = (path.hasSuffix("/") ? path : path + "/").lowercased()
            if p.hasPrefix(profilePath.lowercased()) { return .profile }
        }
        return nil
    }

    /// Screens where the real app hides its tab bar (full-screen stories, open chats, login).
    static func hidesTabBar(path: String) -> Bool {
        let fullScreen = ["/direct/t", "/stories", "/accounts", "/challenge", "/create", "/live"]
        return fullScreen.contains { Skin.path(path, isIn: $0) }
    }

    /// Where each tab goes when Instagram's own nav link can't be found.
    static func fallbackPath(for tab: Tab, profilePath: String?) -> String {
        switch tab {
        case .home: return "/"
        case .reels: return "/reels/"
        case .messages: return "/direct/inbox/"
        case .search: return "/explore/"
        case .profile: return profilePath ?? "/"
        }
    }

    /// Finds Instagram's own bottom navigation bar and reports back whether you're signed in,
    /// how tall that bar is (so the native bar can sit exactly over it), your profile link and
    /// your avatar. It only reads the page: it never adds, hides, restyles or clicks anything. If Instagram changes its page so the bar can't be
    /// found, the native bar simply stays away and you get plain Instagram instead of a broken app.
    /// Reads Instagram's own unread indicators from the page: the unread-messages count on the
    /// Messages link ("Direct messaging - N new notifications") and the red dot on the
    /// Notifications heart. Numbers and a yes/no only — no names or message text.
    static let badgeJS = #"""
    (() => {
      // null = this screen doesn't show the indicator (unknown), not zero.
      let dms = document.querySelector('svg[aria-label="Messages"]') ? 0 : null;
      for (const el of document.querySelectorAll('[aria-label^="Direct messaging"]')) {
        const m = /(\d+)/.exec(el.getAttribute('aria-label') || '');
        if (m) dms = Math.max(dms || 0, parseInt(m[1], 10));
      }
      let activity = null;
      for (const a of document.querySelectorAll('a[href], [role="button"], [role="link"]')) {
        if (!a.querySelector('svg[aria-label="Notifications"]')) continue;
        if (activity === null) activity = false;
        for (const e of a.querySelectorAll('*')) {
          const r = e.getBoundingClientRect();
          if (r.width > 0 && r.width < 14 && /rgb\(255, (48|0)/.test(getComputedStyle(e).backgroundColor)) { activity = true; break; }
        }
      }
      return { dms, activity };
    })()
    """#

    /// Per-screen CSS (keys: all, home, reels, explore, inbox, direct, stories, post, other).
    static let styles: [String: String] = Restyle.css

    static let hideKey = "hideSuggested"
    /// Hide suggested posts and ads on Home. On unless switched off in the Privacy panel.
    static var hidesExtras: Bool { UserDefaults.standard.object(forKey: hideKey) as? Bool ?? true }

    static var script: String {
        let data = (try? JSONSerialization.data(withJSONObject: styles)) ?? Data("{}".utf8)
        return scriptTemplate
            .replacingOccurrences(of: "__PG_STYLES__", with: String(decoding: data, as: UTF8.self))
            .replacingOccurrences(of: "__PG_BADGES__", with: badgeJS)
            .replacingOccurrences(of: "__PG_HIDE__", with: hidesExtras ? "true" : "false")
    }

    private static let scriptTemplate = #"""
    (() => {
      if (window.top !== window || window.__pgSkin) return;
      window.__pgSkin = true;
      const post = (m) => { try { window.webkit.messageHandlers.skin.postMessage(m); } catch (_) {} };
      const sel = (href) => 'a[href="' + CSS.escape(href) + '"]';

      const MAIN = ['/', '/explore/', '/reels/', '/direct/inbox/'];
      const isFixed = (el) => { const p = getComputedStyle(el).position; return p === 'fixed' || p === 'sticky'; };

      // Instagram's nav = the fixed/sticky box that holds links to at least two main sections.
      const findNav = () => {
        for (const href of ['/explore/', '/reels/', '/direct/inbox/']) {
          for (const a of document.querySelectorAll(sel(href))) {
            for (let el = a.parentElement; el && el !== document.body; el = el.parentElement) {
              if (!isFixed(el)) continue;
              if (MAIN.filter(h => el.querySelector(sel(h))).length >= 2) return el;
              break;
            }
          }
        }
        return null;
      };

      let nav = null, last = '';
      const report = (m) => { const r = JSON.stringify(m); if (r !== last) { last = r; post(m); } };
      let lastBadges = '', lastBadgeAt = 0;
      const BADGES = () => __PG_BADGES__;

      // Is what this app relies on still there? Asked once per visit, after the page has settled,
      // and only about things that should be on this screen. Sends yes/no per feature, nothing else.
      let lastPath = '', visit = 0, myProfile = null;
      const has = (s) => !!document.querySelector(s);
      const health = () => {
        const p = location.pathname, r = {};
        const like = 'svg[aria-label="Like"], svg[aria-label="Unlike"]';
        if (p === '/') {
          const posts = has('article');
          if (!posts && !nav) return null; // signed out, or never loaded
          r.feed = posts;
          r.bar = !!nav;
          r.unread = has('svg[aria-label="Messages"]');
          r.activity = has('svg[aria-label="Notifications"]');
          if (posts) {
            r.like = has(like);
            r.share = has('svg[aria-label="Share" i], svg[aria-label="Share post" i]');
          }
        } else if (/^\/reels?\//.test(p)) {
          if (!has('video')) return null;
          r.reels = has('main[role="main"] > div:first-child > div video');
          r.like = has(like);
        } else if (/^\/direct\/inbox\/?$/.test(p)) {
          if (!has('main')) return null;
          r.inbox = has('main div[role="navigation"]');
        } else if (/^\/direct\/t\//.test(p)) {
          if (!has('[role="textbox"], textarea')) return null;
          r.chat = has('svg[aria-label="Audio call"]');
        } else if (/^\/explore\/?$/.test(p)) {
          if (!has('main')) return null;
          r.searchbox = has('[data-pg-searchbox]');
        } else if (myProfile && p.replace(/\/$/, '') === myProfile.replace(/\/$/, '')) {
          r.shareProfile = has('[data-pg-shareprofile]');
        } else return null;
        const lang = document.documentElement.lang;
        if (lang) r.english = /^en/i.test(lang);
        return r;
      };
      const healthSoon = () => {
        const mine = ++visit;
        setTimeout(() => {
          if (mine !== visit || document.hidden || !navigator.onLine || document.readyState !== 'complete' || has('[role="dialog"]')) return;
          const checks = health();
          if (checks) post({ type: 'health', checks });
        }, 9000);
      };

      // Hide suggested posts and ads on Home, going by Instagram's own label at the top of a post.
      // Done as a post is added, before it's drawn. Instagram loads more to fill the gap, so after
      // a few in a row the rest become thin bars: otherwise it would keep loading without end.
      const HIDE = __PG_HIDE__;
      const EXTRA = /^(suggested for you|sponsored|ad)$/i;
      const hiddenPosts = new Map(); // by author: Instagram removes and re-adds posts as you scroll
      const tidy = (post, isNew) => {
        if (post.hasAttribute('data-pg-hide')) return;
        const like = post.querySelector('svg[aria-label="Like"], svg[aria-label="Unlike"]');
        const labelled = [...post.querySelectorAll('span, a, div')].some(e => !e.childElementCount
          && EXTRA.test((e.textContent || '').trim())
          // Above the Like button only, so a caption or comment saying "ad" doesn't count.
          && (!like || (e.compareDocumentPosition(like) & Node.DOCUMENT_POSITION_FOLLOWING)));
        if (!labelled) return;
        const link = post.querySelector('a[href]');
        const id = link && link.getAttribute('href');
        let how = id && hiddenPosts.get(id);
        if (!isNew && scrollY > 50) {
          const r = post.getBoundingClientRect();
          if (r.height > 0 && r.top < innerHeight) return; // never pull a post from under you
        }
        if (!how) {
          let run = 0;
          for (let p = post.previousElementSibling; p && p.hasAttribute('data-pg-hide'); p = p.previousElementSibling) run++;
          how = run >= 6 ? 'bar' : 'gone';
          if (id) hiddenPosts.set(id, how);
        }
        post.setAttribute('data-pg-hide', how);
      };
      const tidyAdded = (records) => {
        if (!HIDE || location.pathname !== '/') return;
        const posts = new Map();
        for (const rec of records) for (const n of rec.addedNodes) {
          if (n.nodeType !== 1) continue;
          const around = n.closest('article');
          if (around && around !== n) { if (!posts.has(around)) posts.set(around, false); }
          else if (around) posts.set(n, true);
          else n.querySelectorAll('article').forEach(a => posts.set(a, true));
        }
        posts.forEach((isNew, post) => tidy(post, isNew));
      };
      const scan = () => {
        try {
          const b = BADGES(), key = b.dms + '/' + b.activity;
          // Repeated every few seconds even if unchanged: the app only believes a drop to zero
          // after hearing it more than once.
          if (key !== lastBadges || Date.now() - lastBadgeAt >= 2000) { lastBadges = key; lastBadgeAt = Date.now(); post({ type: 'badges', dms: b.dms, activity: b.activity }); }
        } catch (_) {}
        applyStyle();
        if (location.pathname !== lastPath) { lastPath = location.pathname; healthSoon(); }
        // Tag Instagram's own (non-working) Explore search box so the CSS can hide it; a native
        // search bar replaces it.
        const sInp = document.querySelector('input[placeholder="Search"], input[aria-label="Search input"]');
        if (sInp) {
          let p = sInp;
          for (let i = 0; i < 5 && p; i++, p = p.parentElement) {
            const r = p.getBoundingClientRect();
            if (r.width > 180 && r.height >= 30 && r.height < 70) { p.setAttribute('data-pg-searchbox', ''); break; }
          }
        }
        // On your profile: relabel "View archive" to "Share profile" (it opens a native QR sheet).
        // (Only on pages shaped like a profile; checking every button everywhere wastes battery.)
        if (/^\/[A-Za-z0-9._]+\/?$/.test(location.pathname)) for (const el of document.querySelectorAll('a[href], [role="button"], button')) {
          const t = (el.textContent || '').trim();
          if (t === 'View archive' || t === 'Share profile') {
            el.setAttribute('data-pg-shareprofile', '');
            const span = [...el.querySelectorAll('*')].find(c => c.childElementCount === 0 && c.textContent.trim() === 'View archive');
            if (span) span.textContent = 'Share profile';
            else for (const n of el.childNodes) if (n.nodeType === 3 && n.textContent.trim() === 'View archive') n.textContent = 'Share profile';
          }
        }
        if (!nav || !nav.isConnected) nav = findNav();
        if (!nav) { report({ type: 'nav', found: false }); return; }
        const rect = nav.getBoundingClientRect();
        const bottomBar = rect.width > 0 && rect.height > 0 && Math.abs(rect.bottom - innerHeight) < 4;
        // Is anything (a sheet, dialog, banner, toast) drawn on top of Instagram's bar?
        let covered = [...document.querySelectorAll('[role="dialog"]')].some(d => {
          if (d.closest('[data-pg-note]')) return false; // a note's reply card leaves the tab bar up
          const r = d.getBoundingClientRect();
          return r.width > 0 && r.height > 0 && getComputedStyle(d).visibility !== 'hidden';
        });
        // Something wide sitting over the whole bar (a sheet or banner) — all three sample points
        // must be covered, so a passing video overlay or toast while scrolling doesn't count.
        if (!covered && bottomBar) {
          covered = [0.1, 0.5, 0.9].every(fx => {
            const hit = document.elementFromPoint(rect.left + rect.width * fx, rect.top + rect.height / 2);
            return hit && !nav.contains(hit);
          });
        }
        myProfile = null;
        let profile = null, avatar = null, avatarRect = null;
        // Your profile = the nav link whose path is a single username (works in every language).
        const KNOWN = ['explore', 'reels', 'direct', 'accounts', 'create', 'stories', 'notifications', 'p', 'reel'];
        for (const link of nav.querySelectorAll('a[href]')) {
          const m = /^\/([A-Za-z0-9._]{1,30})\/?$/.exec(link.getAttribute('href') || '');
          if (m && !KNOWN.includes(m[1].toLowerCase())) { profile = link.getAttribute('href'); break; }
        }
        const img = (profile && nav.querySelector(sel(profile) + ' img')) || nav.querySelector('img[alt*="profile picture" i]');
        if (img) {
          const a = img.closest('a[href]');
          if (a && !profile) profile = a.getAttribute('href');
          if (img.complete && img.naturalWidth > 0) {
            const r = img.getBoundingClientRect();
            avatar = img.currentSrc || img.src || null;
            avatarRect = { x: r.left, y: r.top, w: r.width, h: r.height };
          }
        }
        myProfile = profile;
        report({ type: 'nav', found: true, bottomBar, covered, navHeight: Math.round(rect.height), profile, avatar, avatarRect });
      };

      // Share: Instagram's own share screen opens as normal (send to people on Instagram). A
      // "More" button is added to it that opens the iPhone's share sheet (Messages, WhatsApp,
      // AirDrop, Copy…), like the app. Only real taps count, so the page can't trigger it.
      const POST = /\/(p|reel|reels)\/([A-Za-z0-9_-]{5,64})(\/|$)/;
      let shareTarget = null;
      const SHARE_ICON = '<svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v12"/><path d="M7.5 7.5 12 3l4.5 4.5"/><path d="M7 11H5.5A1.5 1.5 0 0 0 4 12.5v7A1.5 1.5 0 0 0 5.5 21h13a1.5 1.5 0 0 0 1.5-1.5v-7a1.5 1.5 0 0 0-1.5-1.5H17"/></svg>';
      const addMoreButton = (dialog) => {
        if (dialog.querySelector('[data-pg-more]')) return;
        const b = document.createElement('div');
        b.setAttribute('data-pg-more', '');
        b.setAttribute('role', 'button');
        b.innerHTML = SHARE_ICON + '<span>More</span>';
        b.style.cssText = 'position:fixed;left:50%;bottom:96px;transform:translateX(-50%);' +
          'z-index:2147483647;display:flex;align-items:center;gap:8px;padding:12px 22px;border-radius:24px;' +
          'background:#363636;color:#fff;font:600 15px -apple-system,system-ui,sans-serif;box-shadow:0 4px 16px rgba(0,0,0,.5);cursor:pointer;';
        b.addEventListener('click', (e) => {
          if (!e.isTrusted || !shareTarget) return;
          e.preventDefault(); e.stopImmediatePropagation();
          post({ type: 'share', kind: shareTarget.kind, id: shareTarget.id });
        }, true);
        dialog.appendChild(b);
      };
      document.addEventListener('click', (e) => {
        if (!e.isTrusted) return;
        const target = e.target instanceof Element ? e.target : null;
        if (!target) return;
        // In a chat, open a tapped reel in the full-screen reels viewer, not the in-chat popup.
        if (/^\/direct\/t\//.test(location.pathname)) {
          const link = target.closest('a[href*="/reel"]');
          const m = link && /\/reels?\/([A-Za-z0-9_-]+)/.exec(link.getAttribute('href') || '');
          if (m) { e.preventDefault(); e.stopImmediatePropagation(); post({ type: 'chatReel', id: m[1] }); return; }
        }
        const button = target.closest('[role="button"], button, a, svg');
        if (!button) return;
        // "Share profile" (our relabelled "View archive"): open the native QR sheet instead.
        const btnText = (button.textContent || '').trim();
        const shareProfile = target.closest('[data-pg-shareprofile]')
          || (btnText === 'Share profile' || btnText === 'View archive' ? button : null);
        if (shareProfile) { e.preventDefault(); e.stopImmediatePropagation(); post({ type: 'shareProfile' }); return; }
        const svg = button.matches('svg') ? button : button.querySelector('svg[aria-label]');
        const label = svg ? (svg.getAttribute('aria-label') || '').toLowerCase() : '';
        if (label !== 'share' && label !== 'share post') return;
        let match = null;
        const card = button.closest('article') || button.closest('[role="dialog"]');
        if (card) for (const a of card.querySelectorAll('a[href]')) {
          const m = POST.exec(a.getAttribute('href') || ''); if (m) { match = m; break; }
        }
        if (!match) match = POST.exec(location.pathname);
        if (!match) return;
        shareTarget = { kind: match[1] === 'p' ? 'p' : 'reel', id: match[2] };
        // Wait for Instagram's share screen to appear, then add the More button to it.
        const before = new Set(document.querySelectorAll('[role="dialog"]'));
        let tries = 0;
        const look = setInterval(() => {
          const dialogs = [...document.querySelectorAll('[role="dialog"]')].filter(d => {
            const r = d.getBoundingClientRect(); return r.width > 0 && r.height > 0;
          });
          const fresh = dialogs.find(d => !before.has(d)) || dialogs[dialogs.length - 1];
          if (fresh) { addMoreButton(fresh); clearInterval(look); }
          else if (++tries > 20) clearInterval(look);
        }, 150);
      }, true);

      // Per-screen restyling so each screen looks like the iPhone app. Applied as a constructed
      // stylesheet from this private script world (no <style> tag is added to the page).
      const STYLES = __PG_STYLES__;
      const sheet = new CSSStyleSheet();
      let sheetOn = false, lastRoute = '';
      const routeOf = (p) => {
        if (p === '/') return 'home';
        if (/^\/reels?(\/|$)/.test(p)) return 'reels';
        if (/^\/explore(\/|$)/.test(p)) return 'explore';
        if (/^\/direct\/inbox\/?$/.test(p)) return 'inbox';
        if (/^\/direct(\/|$)/.test(p)) return 'direct';
        if (/^\/stories(\/|$)/.test(p)) return 'stories';
        if (/^\/p\//.test(p)) return 'post';
        return 'other';
      };
      function applyStyle() {
        const route = routeOf(location.pathname);
        if (route === lastRoute) return;
        lastRoute = route;
        try {
          sheet.replaceSync((STYLES.all || '') + '\n' + (STYLES[route] || ''));
          if (!sheetOn) { document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet]; sheetOn = true; }
        } catch (_) {}
      }

      // Sound on: Instagram's website starts every video muted. Unmute at full volume whenever a
      // video plays — unless you muted it yourself with Instagram's mute button.
      let lastRealTap = 0;
      const userMuted = new WeakSet();
      document.addEventListener('click', (e) => { if (e.isTrusted) lastRealTap = Date.now(); }, true);
      const soundOn = (v) => {
        if (!(v instanceof HTMLVideoElement) || userMuted.has(v)) return;
        if (v.muted) v.muted = false;
        if (v.volume !== 1) v.volume = 1;
      };
      document.addEventListener('play', (e) => soundOn(e.target), true);
      document.addEventListener('volumechange', (e) => {
        const v = e.target;
        if (!(v instanceof HTMLVideoElement)) return;
        if (Date.now() - lastRealTap < 800) {        // you pressed mute/unmute
          if (v.muted) userMuted.add(v); else userMuted.delete(v);
        } else if (v.muted) {
          soundOn(v);                                  // the page muted it on its own
        }
      }, true);

      // Called by the app for a reel opened from a chat: stay on that reel.
      window.__pgOneReel = () => {
        const one = new CSSStyleSheet();
        one.replaceSync('main[role="main"] > div:first-child { overflow: hidden !important; }');
        document.adoptedStyleSheets = [...document.adoptedStyleSheets, one];
      };

      let pending = false;
      // Double-tap a reel to like it (like the app). Touch events still reach this private world
      // even though the page is told it's a desktop browser. Only likes (never un-likes).
      const isReels = () => /^\/reels?(\/|$)/.test(location.pathname);
      const likeCurrentReel = (x, y) => {
        const svgs = [...document.querySelectorAll('svg[aria-label="Like"]')];
        const svg = svgs.find(sv => { const r = sv.getBoundingClientRect(); return r.top >= 0 && r.bottom <= innerHeight + 1 && r.width > 0; });
        if (!svg) return; // already liked (its label becomes "Unlike"); never reach for another reel's
        const btn = svg.closest('[role="button"], button, span, div');
        if (btn) btn.click();
        heartPop(x, y);
      };
      const heartPop = (x, y) => {
        const d = document.createElement('div');
        d.textContent = '\u2764\uFE0F';
        d.style.cssText = 'position:fixed;left:' + (x - 45) + 'px;top:' + (y - 45) + 'px;font-size:90px;z-index:2147483647;' +
          'pointer-events:none;will-change:transform,opacity;transition:transform .5s cubic-bezier(.2,.8,.3,1),opacity .5s;transform:scale(.3);opacity:0;';
        document.body.appendChild(d);
        requestAnimationFrame(() => { d.style.transform = 'scale(1)'; d.style.opacity = '1'; });
        setTimeout(() => { d.style.transform = 'scale(1.3)'; d.style.opacity = '0'; }, 420);
        setTimeout(() => d.remove(), 950);
      };
      let lastTap = 0, lastX = 0, lastY = 0;
      document.addEventListener('pointerup', (e) => {
        if (!isReels() || e.pointerType === 'mouse') return;
        const now = Date.now();
        if (now - lastTap < 320 && Math.abs(e.clientX - lastX) < 50 && Math.abs(e.clientY - lastY) < 50) {
          lastTap = 0; likeCurrentReel(e.clientX, e.clientY);
        } else { lastTap = now; lastX = e.clientX; lastY = e.clientY; }
      }, true);

      // Messages inbox: mark the reply card that opens when you tap a note, so the restyle sheet
      // can enlarge it like the rest of the inbox. Done as the card is added, before it's drawn.
      let lastNote = false;
      const noteOpen = () => !!document.querySelector('[data-pg-note]');
      const markNotes = () => {
        if (!lastNote && !/^\/direct\/inbox\/?$/.test(location.pathname)) return;
        for (const box of document.querySelectorAll('[role="dialog"] [role="textbox"]')) {
          const card = box.closest('[role="dialog"]');
          if (card.closest('[data-pg-note], [role="navigation"]')) continue;
          for (let el = card, i = 0; el && el !== document.body && i < 6; el = el.parentElement, i++) {
            if (getComputedStyle(el).position !== 'fixed') continue;
            if (el.getBoundingClientRect().width < 600) el.setAttribute('data-pg-note', '');
            break;
          }
        }
        const open = noteOpen();
        if (open !== lastNote) { lastNote = open; post({ type: 'note', open }); }
      };
      // Instagram closes that card whenever the page scrolls or resizes, which is exactly what the
      // keyboard appearing does. While a card is open those events stop here. (The app also holds
      // the page still, so nothing really moves.)
      const holdStill = (e) => {
        if (noteOpen() && (e.target === document || e.target === window || e.target === window.visualViewport)) e.stopImmediatePropagation();
      };
      for (const type of ['scroll', 'resize']) {
        addEventListener(type, holdStill, true);
        if (window.visualViewport) visualViewport.addEventListener(type, holdStill, true);
      }

      // Tapping outside the card closes it. Swallow the rest of that tap, so it doesn't also open
      // (and mark as read) whichever chat happens to be underneath.
      let closingTap = false;
      const onList = (e) => e.target instanceof Element && !!e.target.closest('main [role="navigation"]');
      addEventListener('pointerdown', (e) => { closingTap = noteOpen() && onList(e); }, true);
      addEventListener('click', (e) => {
        if (!closingTap) return;
        closingTap = false;
        if (onList(e)) { e.preventDefault(); e.stopImmediatePropagation(); }
      }, true);

      // Coming back to Home after another tab, Instagram re-measures its list and moves the page.
      // Remember the post on screen when the page was hidden, and hold it there while that settles.
      const authorOf = (post) => { const l = post.querySelector('a[href]'); return l ? l.getAttribute('href') : ''; };
      const captionOf = (post) => (post.textContent || '').replace(/[\d,.]+/g, '').slice(0, 80);
      let place = null, holding = 0;
      const letGo = () => { holding = 0; };
      for (const type of ['touchstart', 'pointerdown', 'wheel']) addEventListener(type, letGo, { capture: true, passive: true });
      document.addEventListener('visibilitychange', () => {
        letGo();
        if (location.pathname !== '/') { place = null; return; }
        if (document.hidden) {
          const post = scrollY > 50 && [...document.querySelectorAll('article')].find(a => {
            const r = a.getBoundingClientRect(); return r.height > 50 && r.bottom > 80;
          });
          place = post ? { post, author: authorOf(post), caption: captionOf(post), top: post.getBoundingClientRect().top } : null;
          return;
        }
        if (!place) return;
        const mine = holding = Date.now(), was = place;
        const hold = () => {
          if (holding !== mine || Date.now() - mine > 2500 || location.pathname !== '/') return;
          // Instagram may have rebuilt the post, so look it up again if the old one is gone.
          if (!was.post.isConnected) was.post = [...document.querySelectorAll('article')]
            .find(a => authorOf(a) === was.author && captionOf(a) === was.caption) || was.post;
          if (was.post.isConnected) {
            const off = was.post.getBoundingClientRect().top - was.top;
            if (Math.abs(off) > 1) scrollBy({ top: off, behavior: 'instant' });
          }
          requestAnimationFrame(hold);
        };
        hold();
      });

      const start = () => {
        scan();
        markNotes();
        if (HIDE && location.pathname === '/') document.querySelectorAll('article').forEach(a => tidy(a, false));
        // At most four checks a second, however busy the page is.
        new MutationObserver((records) => {
          tidyAdded(records);
          markNotes();
          if (!pending) { pending = true; setTimeout(() => { pending = false; scan(); }, 250); }
        }).observe(document.documentElement, { childList: true, subtree: true });
        addEventListener('resize', scan);
        setInterval(scan, 4000); // a safety net; page changes trigger a check straight away
      };
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, { once: true });
      else start();
    })();
    """#
}

/// Instagram-style bottom bar: five icons, no labels, avatar for Profile, black on Reels.
final class SkinTabBar: UIView {

    var onSelect: ((Skin.Tab) -> Void)?
    var onCreate: (() -> Void)?
    private(set) var selected: Skin.Tab = .home
    private var buttons: [Skin.Tab: UIButton] = [:]
    private let avatarView = UIImageView()
    private let hairline = UIView()
    private var darkMode = false

    private static let symbols: [Skin.Tab: (String, String)] = [
        .home: ("house", "house.fill"),
        .reels: ("play.rectangle", "play.rectangle.fill"),
        .messages: ("paperplane", "paperplane.fill"),
        .search: ("magnifyingglass", "magnifyingglass"),
        .profile: ("person.crop.circle", "person.crop.circle.fill"),
    ]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground

        hairline.backgroundColor = .separator
        hairline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hairline)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        for tab in Skin.Tab.allCases {
            let button = UIButton(type: .system)
            button.tag = tab.rawValue
            button.accessibilityLabel = ["Home", "Reels", "Messages", "Search", "Profile"][tab.rawValue]
            button.addTarget(self, action: #selector(tapped(_:)), for: .touchUpInside)
            if tab == .home {
                // Long-press Home = briefly show Instagram's own bar, to tap its "+" (new post).
                button.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPressedHome(_:))))
                button.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Create") { [weak self] _ in self?.onCreate?(); return true }]
            }
            buttons[tab] = button
            stack.addArrangedSubview(button)
        }

        avatarView.contentMode = .scaleAspectFill
        avatarView.clipsToBounds = true
        avatarView.layer.cornerRadius = 13
        avatarView.isHidden = true
        avatarView.isUserInteractionEnabled = false
        avatarView.translatesAutoresizingMaskIntoConstraints = false
        if let profileButton = buttons[.profile] {
            profileButton.addSubview(avatarView)
            NSLayoutConstraint.activate([
                avatarView.centerXAnchor.constraint(equalTo: profileButton.centerXAnchor),
                avatarView.centerYAnchor.constraint(equalTo: profileButton.centerYAnchor),
                avatarView.widthAnchor.constraint(equalToConstant: 26),
                avatarView.heightAnchor.constraint(equalToConstant: 26),
            ])
        }

        NSLayoutConstraint.activate([
            hairline.topAnchor.constraint(equalTo: topAnchor),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.heightAnchor.constraint(equalToConstant: 49),
        ])
        refresh()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: SkinTabBar, _) in self.refresh() }
    }

    required init?(coder: NSCoder) { fatalError() }

    func select(_ tab: Skin.Tab) {
        selected = tab
        for (key, button) in buttons {
            if key == tab { button.accessibilityTraits.insert(.selected) } else { button.accessibilityTraits.remove(.selected) }
        }
        refresh()
    }

    /// Reels is always black in the real app.
    func setDark(_ dark: Bool) {
        guard dark != darkMode else { return }
        darkMode = dark
        refresh()
    }

    /// Red unread count on the Messages tab, like the app.
    func setMessagesBadge(_ count: Int) {
        guard let button = buttons[.messages] else { return }
        button.accessibilityValue = count > 0 ? "\(count) unread" : nil
        let tag = 9_001
        var label = button.viewWithTag(tag) as? UILabel
        if count <= 0 { label?.removeFromSuperview(); return }
        if label == nil {
            let l = UILabel()
            l.tag = tag
            l.backgroundColor = UIColor(red: 1, green: 48 / 255, blue: 64 / 255, alpha: 1)
            l.textColor = .white
            l.font = .systemFont(ofSize: 11, weight: .bold)
            l.textAlignment = .center
            l.layer.cornerRadius = 9
            l.clipsToBounds = true
            l.isUserInteractionEnabled = false
            l.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(l)
            NSLayoutConstraint.activate([
                l.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 12),
                l.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: -10),
                l.heightAnchor.constraint(equalToConstant: 18),
                l.widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
            ])
            label = l
        }
        label?.text = count > 99 ? " 99+ " : count >= 10 ? " \(count) " : "\(count)"
    }

    func setAvatar(_ image: UIImage?) {
        avatarView.image = image
        avatarView.isHidden = image == nil
        refresh()
    }

    private func refresh() {
        let config = UIImage.SymbolConfiguration(pointSize: 23, weight: .regular)
        for (tab, button) in buttons {
            let isOn = tab == selected
            let image: UIImage?
            if let drawn = TabIcons.icon(tab, selected: isOn) {
                image = drawn
            } else {
                let (off, on) = Self.symbols[tab]!
                image = UIImage(systemName: isOn ? on : off, withConfiguration: config)
            }
            button.setImage(tab == .profile && !avatarView.isHidden ? nil : image, for: .normal)
            button.tintColor = .label
        }
        avatarView.layer.borderWidth = selected == .profile ? 2 : 0
        avatarView.layer.borderColor = UIColor.label.resolvedColor(with: traitCollection).cgColor
        hairline.isHidden = darkMode
    }

    @objc private func tapped(_ sender: UIButton) {
        guard let tab = Skin.Tab(rawValue: sender.tag) else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        onSelect?(tab)
    }

    @objc private func longPressedHome(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onCreate?()
    }
}

/// Instagram-style tab icons, drawn here (2pt rounded strokes on a 24pt grid; filled when
/// selected), so the bar matches the real app rather than Apple's stock symbols.
enum TabIcons {
    private static var cache: [String: UIImage] = [:]

    static func icon(_ tab: Skin.Tab, selected: Bool) -> UIImage? {
        let key = "\(tab.rawValue)-\(selected)"
        if let hit = cache[key] { return hit }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        var drawn = true
        let image = renderer.image { ctx in
            let g = ctx.cgContext
            UIColor.black.setStroke(); UIColor.black.setFill()
            g.setLineWidth(2); g.setLineCap(.round); g.setLineJoin(.round)
            switch tab {
            case .home: home(g, selected)
            case .reels: reels(g, selected)
            case .messages: plane(g, selected)
            case .search: search(g, selected)
            case .profile: drawn = false
            }
        }
        guard drawn else { return nil }
        let template = image.withRenderingMode(.alwaysTemplate)
        cache[key] = template
        return template
    }

    private static func home(_ g: CGContext, _ on: Bool) {
        let house = UIBezierPath()
        house.move(to: CGPoint(x: 3, y: 21.5)); house.addLine(to: CGPoint(x: 3, y: 10.6))
        house.addLine(to: CGPoint(x: 12, y: 2.6)); house.addLine(to: CGPoint(x: 21, y: 10.6))
        house.addLine(to: CGPoint(x: 21, y: 21.5)); house.addLine(to: CGPoint(x: 15.6, y: 21.5))
        house.addLine(to: CGPoint(x: 15.6, y: 16.9))
        house.addArc(withCenter: CGPoint(x: 12, y: 16.9), radius: 3.6, startAngle: 0, endAngle: .pi, clockwise: false)
        house.addLine(to: CGPoint(x: 8.4, y: 21.5)); house.close()
        house.lineWidth = 2; house.lineJoinStyle = .round
        if on { house.fill() }
        house.stroke()
    }

    private static func reels(_ g: CGContext, _ on: Bool) {
        let box = UIBezierPath(roundedRect: CGRect(x: 2.5, y: 2.5, width: 19, height: 19), cornerRadius: 5.5)
        box.lineWidth = 2
        let play = UIBezierPath()
        play.move(to: CGPoint(x: 9.8, y: 11.2)); play.addLine(to: CGPoint(x: 9.8, y: 18))
        play.addLine(to: CGPoint(x: 15.8, y: 14.6)); play.close()
        let stripes = UIBezierPath()
        stripes.move(to: CGPoint(x: 2.5, y: 8)); stripes.addLine(to: CGPoint(x: 21.5, y: 8))
        stripes.move(to: CGPoint(x: 8.6, y: 2.7)); stripes.addLine(to: CGPoint(x: 11.3, y: 8))
        stripes.move(to: CGPoint(x: 14.4, y: 2.7)); stripes.addLine(to: CGPoint(x: 17.1, y: 8))
        stripes.lineWidth = 2; stripes.lineCapStyle = .round
        if on {
            box.fill()
            g.setBlendMode(.clear)
            play.fill(); stripes.stroke()
            g.setBlendMode(.normal)
        } else {
            box.stroke(); stripes.stroke()
            play.lineJoinStyle = .round; play.lineWidth = 1.6; play.stroke(); play.fill()
        }
    }

    private static func plane(_ g: CGContext, _ on: Bool) {
        let body = UIBezierPath()
        body.move(to: CGPoint(x: 21.6, y: 2.6)); body.addLine(to: CGPoint(x: 2.6, y: 9.4))
        body.addLine(to: CGPoint(x: 9.6, y: 13.4)); body.addLine(to: CGPoint(x: 13.6, y: 21.4)); body.close()
        body.lineWidth = 2; body.lineJoinStyle = .round
        let fold = UIBezierPath()
        fold.move(to: CGPoint(x: 21.6, y: 2.6)); fold.addLine(to: CGPoint(x: 9.6, y: 13.4))
        fold.lineWidth = 2; fold.lineCapStyle = .round
        if on {
            body.fill(); body.stroke()
            g.setBlendMode(.clear); fold.lineWidth = 1.6; fold.stroke(); g.setBlendMode(.normal)
        } else {
            body.stroke(); fold.stroke()
        }
    }

    private static func search(_ g: CGContext, _ on: Bool) {
        let w: CGFloat = on ? 3 : 2
        let ring = UIBezierPath(ovalIn: CGRect(x: 3, y: 3, width: 15, height: 15).insetBy(dx: (w - 2) / 2, dy: (w - 2) / 2))
        ring.lineWidth = w; ring.stroke()
        let handle = UIBezierPath()
        handle.move(to: CGPoint(x: 16.2, y: 16.2)); handle.addLine(to: CGPoint(x: 21.3, y: 21.3))
        handle.lineWidth = w; handle.lineCapStyle = .round; handle.stroke()
    }
}
